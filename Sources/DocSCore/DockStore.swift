import Foundation
import AppKit

/// Один элемент дока: приложение, папка или корзина.
public struct DockItem: Codable, Hashable, Identifiable {

    /// Что именно лежит в доке.
    public enum Kind: String, Codable {
        case app
        case folder
        case trash
    }

    public var id: String { "\(kind.rawValue):\(path)" }

    /// Абсолютный путь к .app или к папке.
    public var path: String

    public var kind: Kind

    public init(path: String, kind: Kind = .app) {
        self.path = path
        self.kind = kind
    }

    /// Закреплённые папки: Загрузки, Рабочий стол, Документы.
    public static func defaultFolders() -> [DockItem] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            DockItem(path: home.appendingPathComponent("Downloads").path, kind: .folder),
            DockItem(path: home.appendingPathComponent("Desktop").path, kind: .folder),
            DockItem(path: home.appendingPathComponent("Documents").path, kind: .folder),
        ]
    }

    /// Корзина пользователя.
    public static func trash() -> DockItem {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return DockItem(path: home.appendingPathComponent(".Trash").path, kind: .trash)
    }

    // Старые файлы без поля kind читаются как приложения.
    private enum CodingKeys: String, CodingKey {
        case path
        case kind
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        path = try container.decode(String.self, forKey: .path)
        kind = try container.decodeIfPresent(Kind.self, forKey: .kind) ?? .app
    }

    public var url: URL { URL(fileURLWithPath: path) }

    /// Отображаемое имя — без расширения .app.
    public var name: String {
        switch kind {
        case .app:
            return url.deletingPathExtension().lastPathComponent
        case .folder, .trash:
            return FileManager.default.displayName(atPath: path)
        }
    }

    public var bundleIdentifier: String? {
        guard kind == .app else { return nil }
        return AppCatalog.bundleIdentifier(forPath: path)
    }

    public var exists: Bool {
        FileManager.default.fileExists(atPath: path)
    }

    /// Сколько объектов лежит в корзине (для значка).
    public var trashCount: Int {
        guard kind == .trash else { return 0 }
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        return contents.filter { $0 != ".DS_Store" }.count
    }

    /// Иконки кэшируются: `NSWorkspace.icon(forFile:)` возвращает новый объект
    /// на каждый вызов, а панель спрашивает иконку на каждой перерисовке.
    private static let iconCache = PathCache<NSImage>()

    @MainActor
    public var icon: NSImage {
        let key = kind == .trash ? "trash:\(trashCount == 0 ? "empty" : "full")" : path
        if let cached = Self.iconCache.cached(key) { return cached }
        let image = makeIcon()
        image.size = NSSize(width: 128, height: 128)
        Self.iconCache.store(image, for: key)
        return image
    }

    @MainActor
    private func makeIcon() -> NSImage {
        switch kind {
        case .app, .folder:
            return NSWorkspace.shared.icon(forFile: path)
        case .trash:
            let empty = trashCount == 0
            if let image = NSImage(named: empty ? "NSTrashEmpty" : "NSTrashFull") {
                return image
            }
            return NSWorkspace.shared.icon(forFile: path)
        }
    }
}

/// Постоянный список элементов дока в ~/Library/Application Support/Doc-S/dock.json
public final class DockStore {
    public static let shared = DockStore()

    private let fileURL: URL
    private let fm = FileManager.default
    private(set) public var items: [DockItem] = []

    public init(fileURL: URL? = nil) {
        let support = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Doc-S", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        self.fileURL = fileURL ?? support.appendingPathComponent("dock.json")
        load()
    }

    public var storageURL: URL { fileURL }

    /// Приложения, папки и корзина — без служебных хвостов.
    public var apps: [DockItem] { items.filter { $0.kind == .app } }

    public func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([DockItem].self, from: data)
        else {
            items = AppCatalog.defaultItems()
            save()
            return
        }
        items = decoded.filter { $0.exists || $0.kind == .trash }
        ensureTrailingItems()
        if items.isEmpty {
            items = AppCatalog.defaultItems()
        }
        // Миграция старого файла (без kind, без папок) сохраняется сразу.
        save()
    }

    /// Папки и корзина всегда присутствуют и всегда в конце списка,
    /// Finder — всегда первым: он не выгружается и в системном доке
    /// хранится отдельной плиткой, поэтому в списке приложений его может не быть.
    private func ensureTrailingItems() {
        var apps = items.filter { $0.kind == .app }
        var folders = items.filter { $0.kind == .folder }

        if !apps.contains(where: { $0.bundleIdentifier == "com.apple.finder" }) {
            let finderPath = "/System/Library/CoreServices/Finder.app"
            if FileManager.default.fileExists(atPath: finderPath) {
                apps.insert(DockItem(path: finderPath), at: 0)
            }
        }

        for folder in DockItem.defaultFolders() where !folders.contains(where: { $0.path == folder.path }) {
            folders.append(folder)
        }
        folders = folders.filter { $0.exists }

        // Finder всегда первый слева: выносим его в начало, остальной порядок не трогаем.
        if let finderIndex = apps.firstIndex(where: { $0.name == "Finder" }), finderIndex > 0 {
            let finder = apps.remove(at: finderIndex)
            apps.insert(finder, at: 0)
        }

        var result = apps + folders
        if !result.contains(where: { $0.kind == .trash }) {
            result.append(DockItem.trash())
        }
        items = result
    }

    public func save() {
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    public func add(_ item: DockItem) {
        guard !items.contains(where: { $0.id == item.id }) else { return }
        // Новые приложения встают перед папками.
        if item.kind == .app, let firstFolder = items.firstIndex(where: { $0.kind != .app }) {
            items.insert(item, at: firstFolder)
        } else {
            items.append(item)
        }
        save()
    }

    public func remove(id: String) {
        items.removeAll { $0.id == id }
        save()
    }

    public func move(from: Int, to: Int) {
        guard items.indices.contains(from) else { return }
        let clampedTo = min(max(to, 0), items.count - 1)
        let item = items.remove(at: from)
        items.insert(item, at: clampedTo)
        save()
    }

    /// Индекс элемента по bundle identifier (для подсветки запущенных).
    public func index(ofBundle id: String?) -> Int? {
        guard let id else { return nil }
        return items.firstIndex { $0.bundleIdentifier == id }
    }
}
