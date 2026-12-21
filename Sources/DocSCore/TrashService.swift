import Foundation

/// Один объект в корзине пользователя.
public struct TrashEntry: Identifiable, Hashable {
    public var id: String { name }
    /// Имя файла или папки внутри корзины.
    public let name: String
    /// Полный путь внутри `~/.Trash`.
    public let path: String
    public let addedDate: Date?
    /// Имя, которое объект носил до попадания в корзину (может отличаться
    /// при совпадении имён — тогда macOS переименовывает его вида «файл 2.txt»).
    public let originalName: String?
    /// Исходное место по записи Put Back в `.DS_Store` корзины.
    public let originalPath: String?

    public var url: URL { URL(fileURLWithPath: path) }
}

public enum TrashServiceError: LocalizedError, Equatable {
    /// Нет Full Disk Access: macOS не даёт читать `~/.Trash` без него.
    case accessDenied
    case originUnknown(String)
    case originalFolderMissing(String)
    case destinationExists(String)
    case notFound(String)
    case operationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .accessDenied:
            return "Doc-S нет доступа к корзине. Разрешите приложению «Полный доступ к диску» "
                + "в «Системные настройки → Конфиденциальность и безопасность»."
        case .originUnknown(let name):
            return "Не удалось определить исходное место объекта «\(name)»."
        case .originalFolderMissing(let path):
            return "Исходная папка «\(path)» больше не существует."
        case .destinationExists(let path):
            return "По исходному пути уже есть объект: \(path)."
        case .notFound(let name):
            return "Объект «\(name)» уже отсутствует в корзине."
        case .operationFailed(let reason):
            return reason
        }
    }
}

/// Работа с корзиной: список, восстановление на исходное место, очистка.
///
/// Исходное место берётся из записи Put Back, которую macOS (Finder и
/// `FileManager.trashItem`) хранит в `~/.Trash/.DS_Store` под ключами `ptbL`
/// (папка от корня) и `ptbN` (исходное имя).
public struct TrashService {

    public static let shared = TrashService()

    public let folder: URL

    public init(folder: URL? = nil) {
        if let folder {
            self.folder = folder
        } else {
            self.folder = FileManager.default.urls(for: .trashDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")
        }
    }

    /// Содержимое корзины, новые сверху. Служебный `.DS_Store` и AppleDouble
    /// `._*` не показываются, как и в Finder.
    public func entries() throws -> [TrashEntry] {
        let fm = FileManager.default
        let urls: [URL]
        do {
            urls = try fm.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: [.addedToDirectoryDateKey],
                options: []
            )
        } catch {
            if Self.isAccessDenied(error) { throw TrashServiceError.accessDenied }
            throw TrashServiceError.operationFailed(error.localizedDescription)
        }

        let shown = urls.filter {
            let name = $0.lastPathComponent
            return name != ".DS_Store" && !name.hasPrefix("._")
        }
        let origins = PutBackReader.origins(in: folder, names: Set(shown.map { $0.lastPathComponent }))

        let result: [TrashEntry] = shown.map { url in
            let name = url.lastPathComponent
            let added = try? url.resourceValues(forKeys: [.addedToDirectoryDateKey])
                .addedToDirectoryDate
            let origin = origins[name]
            return TrashEntry(
                name: name,
                path: url.path,
                addedDate: added,
                originalName: origin?.name ?? name,
                originalPath: origin?.path
            )
        }
        return result.sorted { lhs, rhs in
            let l = lhs.addedDate ?? .distantPast
            let r = rhs.addedDate ?? .distantPast
            if l != r { return l > r }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    /// Вернуть объект из корзины. Без `destinationDirectory` — на исходное
    /// место из Put Back; с ней — в указанную папку (для случаев, когда
    /// исходное место неизвестно или занято).
    @discardableResult
    public func restore(name: String, toDirectory destinationDirectory: URL? = nil) throws -> URL {
        let fm = FileManager.default
        let source = folder.appendingPathComponent(name)
        guard fm.fileExists(atPath: source.path) else {
            throw TrashServiceError.notFound(name)
        }

        let entries: [TrashEntry]
        do {
            entries = try self.entries()
        } catch let error as TrashServiceError {
            throw error
        } catch {
            throw TrashServiceError.operationFailed(error.localizedDescription)
        }
        guard let entry = entries.first(where: { $0.name == name }) else {
            throw TrashServiceError.notFound(name)
        }

        let target: URL
        if let destinationDirectory {
            target = destinationDirectory.appendingPathComponent(entry.originalName ?? name)
        } else {
            guard let origin = entry.originalPath else {
                throw TrashServiceError.originUnknown(name)
            }
            target = URL(fileURLWithPath: origin)
            let parent = target.deletingLastPathComponent()
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: parent.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                throw TrashServiceError.originalFolderMissing(parent.path)
            }
        }

        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: target.path, isDirectory: &isDirectory) {
            throw TrashServiceError.destinationExists(target.path)
        }

        do {
            try fm.moveItem(at: source, to: target)
        } catch {
            throw TrashServiceError.operationFailed(error.localizedDescription)
        }
        DockItem.invalidateTrashCache()
        return target
    }

    /// Очистить корзину целиком, включая скрытые служебные файлы.
    /// Возвращает количество удалённых видимых объектов.
    @discardableResult
    public func empty() throws -> Int {
        let fm = FileManager.default
        let visibleCount: Int
        do {
            visibleCount = try entries().count
        } catch let error as TrashServiceError {
            if case .accessDenied = error { throw error }
            visibleCount = 0
        } catch {
            visibleCount = 0
        }

        let names: [String]
        do {
            names = try fm.contentsOfDirectory(atPath: folder.path)
        } catch {
            if Self.isAccessDenied(error) { throw TrashServiceError.accessDenied }
            throw TrashServiceError.operationFailed(error.localizedDescription)
        }

        var failures: [String] = []
        for name in names {
            let url = folder.appendingPathComponent(name)
            do {
                try fm.removeItem(at: url)
            } catch {
                // Служебный .DS_Store не должен считать очистку неудачной.
                if name != ".DS_Store" {
                    failures.append("\(name): \(error.localizedDescription)")
                }
            }
        }
        DockItem.invalidateTrashCache()
        if !failures.isEmpty {
            throw TrashServiceError.operationFailed(failures.joined(separator: "\n"))
        }
        return visibleCount
    }

    private static func isAccessDenied(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain,
           ns.code == Int(EPERM) || ns.code == Int(EACCES) {
            return true
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain,
           underlying.code == Int(EPERM) || underlying.code == Int(EACCES) {
            return true
        }
        return false
    }
}

// MARK: - Put Back из ~/.Trash/.DS_Store

/// Чтение записей `ptbL`/`ptbN` из `.DS_Store` корзины.
///
/// Формат `.DS_Store` недокументирован Apple, но стабилен годами: заголовок
/// `Bud1`, buddy-аллокатор с таблицей адресов блоков и B-дерево записей
/// (имя в UTF-16BE, четырёхбуквенный код, тип и значение). Каждое чтение
/// ограничено своим блоком; повреждённый файл просто не даёт исходных путей,
/// а не ломает список корзины.
private enum PutBackReader {

    struct Origin {
        let path: String
        let name: String
    }

    static func origins(in trash: URL, names: Set<String>) -> [String: Origin] {
        guard !names.isEmpty else { return [:] }
        let storeURL = trash.appendingPathComponent(".DS_Store")
        guard let data = try? Data(contentsOf: storeURL), !data.isEmpty else { return [:] }

        var folders: [String: String] = [:]
        var originalNames: [String: String] = [:]
        guard let records = try? DSStoreFile(data: data).records() else { return [:] }
        for record in records where names.contains(record.name) {
            guard record.code == "ptbL" || record.code == "ptbN",
                  case .ustr(let text) = record.value else { continue }
            if record.code == "ptbL" {
                folders[record.name] = text
            } else {
                originalNames[record.name] = text
            }
        }

        var result: [String: Origin] = [:]
        for (name, folder) in folders {
            guard let originalName = originalNames[name],
                  !folder.hasPrefix("/"),
                  folder.isEmpty || folder.hasSuffix("/") else { continue }
            let path = resolvePutBackPath(folder: folder, name: originalName)
            result[name] = Origin(path: path, name: originalName)
        }
        return result
    }

    /// `/System/Volumes/Data/Users/...` → `/Users/...` по списку firmlinks
    /// самой macOS; остальные пути как есть.
    static func resolvePutBackPath(folder: String, name: String) -> String {
        let absolute = "/" + folder + name
        let dataPrefix = "/System/Volumes/Data/"
        guard absolute.hasPrefix(dataPrefix) else { return absolute }
        let onData = String(absolute.dropFirst(dataPrefix.count))
        if let link = firmlinks.first(where: {
            onData == $0.onData || onData.hasPrefix($0.onData + "/")
        }) {
            return link.path + onData.dropFirst(link.onData.count)
        }
        return absolute
    }

    private static let firmlinks: [(path: String, onData: String)] = {
        guard let text = try? String(contentsOfFile: "/usr/share/firmlinks", encoding: .utf8) else {
            return []
        }
        return text.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "\t")
            guard fields.count == 2 else { return nil }
            return (String(fields[0]), String(fields[1]))
        }.sorted { $0.onData.count > $1.onData.count }
    }()
}

private struct DSStoreFile {

    enum Value {
        case ustr(String)
        case other
    }

    struct Record {
        let name: String
        let code: String
        let value: Value
    }

    private struct Corrupt: Error {}

    private struct Block {
        let bytes: [UInt8]
        let start: Int
        let end: Int

        func slice(_ offset: Int, _ count: Int) throws -> ArraySlice<UInt8> {
            let from = start + offset
            guard offset >= 0, count >= 0, from + count <= end else { throw Corrupt() }
            return bytes[from..<from + count]
        }

        func u8(_ offset: Int) throws -> UInt8 {
            try slice(offset, 1).first!
        }

        func u32(_ offset: Int) throws -> UInt32 {
            try slice(offset, 4).reduce(0) { ($0 << 8) | UInt32($1) }
        }

        func u64(_ offset: Int) throws -> UInt64 {
            try slice(offset, 8).reduce(0) { ($0 << 8) | UInt64($1) }
        }

        func fourCC(_ offset: Int) throws -> String {
            String(decoding: try slice(offset, 4), as: UTF8.self)
        }

        func utf16(_ offset: Int, units: Int) throws -> String {
            let raw = Array(try slice(offset, 2 * units))
            let codeUnits = stride(from: 0, to: raw.count, by: 2).map {
                (UInt16(raw[$0]) << 8) | UInt16(raw[$0 + 1])
            }
            return String(decoding: codeUnits, as: UTF16.self)
        }

        func record(_ at: inout Int) throws -> Record {
            let nameUnits = Int(try u32(at))
            let name = try utf16(at + 4, units: nameUnits)
            at += 4 + 2 * nameUnits
            let code = try fourCC(at)
            let type = try fourCC(at + 4)
            at += 8
            let value: Value
            switch type {
            case "long":
                _ = try u32(at)
                at += 4
                value = .other
            case "shor":
                _ = try u32(at)
                at += 4
                value = .other
            case "bool":
                _ = try u8(at)
                at += 1
                value = .other
            case "type":
                _ = try fourCC(at)
                at += 4
                value = .other
            case "blob":
                let length = Int(try u32(at))
                _ = try slice(at + 4, length)
                at += 4 + length
                value = .other
            case "ustr":
                let units = Int(try u32(at))
                let text = try utf16(at + 4, units: units)
                at += 4 + 2 * units
                value = .ustr(text)
            case "comp", "dutc":
                _ = try u64(at)
                at += 8
                value = .other
            default:
                throw Corrupt()
            }
            return Record(name: name, code: code, value: value)
        }
    }

    private let bytes: [UInt8]

    init(data: Data) {
        self.bytes = [UInt8](data)
    }

    func records() throws -> [Record] {
        let file = Block(bytes: bytes, start: 0, end: bytes.count)
        guard try file.u32(0) == 1, try file.fourCC(4) == "Bud1" else { throw Corrupt() }
        let infoOffset = Int(try file.u32(8))
        let infoSize = Int(try file.u32(12))
        guard try file.u32(16) == UInt32(infoOffset) else { throw Corrupt() }
        let infoStart = 4 + infoOffset
        guard infoStart >= 0, infoStart + infoSize <= bytes.count else { throw Corrupt() }
        let info = Block(bytes: bytes, start: infoStart, end: infoStart + infoSize)

        let blockCount = Int(try info.u32(0))
        guard blockCount >= 0, blockCount < 100_000 else { throw Corrupt() }
        let addresses = try (0..<blockCount).map { try info.u32(8 + 4 * $0) }
        var at = 8 + 4 * ((blockCount + 255) / 256 * 256)
        let tocCount = Int(try info.u32(at))
        at += 4
        var toc: [String: UInt32] = [:]
        for _ in 0..<tocCount {
            let length = Int(try info.u8(at))
            let name = String(decoding: try info.slice(at + 1, length), as: UTF8.self)
            toc[name] = try info.u32(at + 1 + length)
            at += 1 + length + 4
        }
        guard let dsdb = toc["DSDB"] else { throw Corrupt() }

        func node(_ number: UInt32) throws -> Block {
            let index = Int(number)
            guard index >= 0, index < addresses.count else { throw Corrupt() }
            let address = addresses[index]
            let offset = 4 + Int(address & ~0x1F)
            let size = 1 << Int(address & 0x1F)
            guard size > 0, size <= 1 << 24, offset + size <= bytes.count else { throw Corrupt() }
            return Block(bytes: bytes, start: offset, end: offset + size)
        }

        let header = try node(dsdb)
        let root = try header.u32(0)
        let levels = Int(try header.u32(4))
        let expected = Int(try header.u32(8))
        guard levels >= 0, levels < 64, expected >= 0, expected < 100_000 else { throw Corrupt() }

        var result: [Record] = []
        result.reserveCapacity(expected)

        func walk(_ number: UInt32, depth: Int) throws {
            guard depth <= levels else { throw Corrupt() }
            let page = try node(number)
            let rightmost = try page.u32(0)
            let count = Int(try page.u32(4))
            var offset = 8
            if rightmost == 0 {
                guard depth == levels else { throw Corrupt() }
                guard count >= 0, count < 100_000 else { throw Corrupt() }
                for _ in 0..<count { result.append(try page.record(&offset)) }
                return
            }
            guard count >= 0, count < 100_000 else { throw Corrupt() }
            for _ in 0..<count {
                let child = try page.u32(offset)
                offset += 4
                try walk(child, depth: depth + 1)
                result.append(try page.record(&offset))
            }
            try walk(rightmost, depth: depth + 1)
        }

        try walk(root, depth: 0)
        guard result.count == expected else { throw Corrupt() }
        return result
    }
}
