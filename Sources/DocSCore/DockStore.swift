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

    /// Абсолютный путь к .app или к папке. Хранится без хвостового слеша:
    /// `/Applications/X.app/` и `/Applications/X.app` — один и тот же элемент,
    /// иначе сравнение по пути плодит дубли.
    public var path: String

    public var kind: Kind

    public init(path: String, kind: Kind = .app) {
        self.path = DockItem.normalized(path)
        self.kind = kind
    }

    /// Приводит путь к одному виду: убирает хвостовой слеш у каталогов.
    static func normalized(_ raw: String) -> String {
        guard raw.count > 1, raw.hasSuffix("/") else { return raw }
        var trimmed = raw
        while trimmed.count > 1, trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }

    /// Корзина пользователя. Единственный элемент, который панель добавляет
    /// сама: папок Загрузки, Рабочий стол и Документы в ней больше нет.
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
        path = DockItem.normalized(try container.decode(String.self, forKey: .path))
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

    /// Кэш содержимого корзины. Раньше количество считалось чтением каталога
    /// на каждой перерисовке панели; теперь результат переиспользуется, пока
    /// не изменился mtime самой папки `.Trash`.
    private static let trashCacheLock = NSLock()
    private static var trashCache: (path: String, mtime: Date?, count: Int)?

    /// Сбросить кэш корзины (например, после её очистки).
    public static func invalidateTrashCache() {
        trashCacheLock.lock()
        trashCache = nil
        trashCacheLock.unlock()
    }

    /// Сколько объектов лежит в корзине (для значка и бейджа).
    public var trashCount: Int {
        guard kind == .trash else { return 0 }
        let fm = FileManager.default
        let attributes = try? fm.attributesOfItem(atPath: path)
        let mtime = attributes?[.modificationDate] as? Date

        Self.trashCacheLock.lock()
        if let cached = Self.trashCache, cached.path == path, cached.mtime == mtime {
            Self.trashCacheLock.unlock()
            return cached.count
        }
        Self.trashCacheLock.unlock()

        let contents = (try? fm.contentsOfDirectory(atPath: path)) ?? []
        let count = contents.filter { $0 != ".DS_Store" }.count

        Self.trashCacheLock.lock()
        Self.trashCache = (path, mtime, count)
        Self.trashCacheLock.unlock()
        return count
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
    private(set) public var items: [DockItem] = []

    public init(fileURL: URL? = nil) {
        let support = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Doc-S", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        self.fileURL = fileURL ?? support.appendingPathComponent("dock.json")
        load()
    }

    public func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([DockItem].self, from: data)
        else {
            items = AppCatalog.defaultItems()
            save()
            return
        }
        // Папки из старых файлов выбрасываются, приложения без файла на диске
        // не отбрасываем здесь: keepOnlyPinnedApps решит, было ли оно
        // закреплено руками. Тогда битая иконка остаётся полупрозрачной,
        // как и обещает README, а не исчезает после перезапуска.
        items = decoded.filter { $0.kind == .app || $0.kind == .trash }
        keepOnlyPinnedApps()
        ensureTrailingItems()
        if items.isEmpty {
            items = AppCatalog.defaultItems()
        }
        // Миграция старого файла (без kind, с папками) сохраняется сразу.
        save()
    }

    /// Список приводится к виду: приложения, в конце корзина. Папки из старых
    /// файлов выбрасываются — в панели их больше нет, только приложения и корзина.
    /// Finder — всегда первым: он не выгружается и в системном доке
    /// хранится отдельной плиткой, поэтому в списке приложений его может не быть.
    private func ensureTrailingItems() {
        var apps: [DockItem] = []
        var seen = Set<String>()
        for item in items where item.kind == .app {
            guard !seen.contains(item.path) else { continue }
            seen.insert(item.path)
            apps.append(item)
        }

        if !apps.contains(where: { $0.bundleIdentifier == "com.apple.finder" }) {
            let finderPath = "/System/Library/CoreServices/Finder.app"
            if FileManager.default.fileExists(atPath: finderPath) {
                apps.insert(DockItem(path: finderPath), at: 0)
            }
        }

        // Finder всегда первый слева: выносим его в начало, остальной порядок не трогаем.
        if let finderIndex = apps.firstIndex(where: { $0.name == "Finder" }), finderIndex > 0 {
            let finder = apps.remove(at: finderIndex)
            apps.insert(finder, at: 0)
        }

        var result = apps
        if !result.contains(where: { $0.kind == .trash }) {
            result.append(DockItem.trash())
        }
        items = result
    }

    public func save() {
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    /// Приложения, которые пользователь добавил в панель руками. Хранятся
    /// отдельно от системного дока: панель показывает системный док плюс вот
    /// это, и ничего сверх — обход диска в список больше не попадает.
    private static let manualPinsKey = "docs.manualPins"

    private var manualPins: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: Self.manualPinsKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: Self.manualPinsKey) }
    }

    /// Оставляет в панели только то, что действительно закреплено: приложения
    /// из штатного дока macOS и добавленные в панель руками. Всё остальное —
    /// следы пересканирования, которое тащило весь `/System` и `/Applications`.
    private func keepOnlyPinnedApps() {
        let systemPinned = Set(AppCatalog.systemDockApps().map(\.path))
        let manual = manualPins
        var seen = Set<String>()
        var kept: [DockItem] = []
        for item in items where item.kind == .app {
            guard !seen.contains(item.path) else { continue }
            if item.exists {
                guard systemPinned.contains(item.path) || manual.contains(item.path) else { continue }
            }
            // Удалённое с диска приложение оставляем полупрозрачной иконкой,
            // пока пользователь сам не уберёт её из дока — как обещает README.
            seen.insert(item.path)
            kept.append(item)
        }
        items = kept
    }

    /// Состав панели приводится к штатному доку macOS: те же приложения и тот
    /// же порядок. Ручные добавления снимаются — источник правды один.
    public func syncWithSystemDock() {
        let pinned = AppCatalog.systemDockApps()
        guard !pinned.isEmpty else { return }
        items = pinned
        ensureTrailingItems()
        save()
    }

    public func add(_ item: DockItem) {
        guard !items.contains(where: { $0.id == item.id }) else { return }
        // Новые приложения встают перед папками.
        if item.kind == .app, let firstFolder = items.firstIndex(where: { $0.kind != .app }) {
            items.insert(item, at: firstFolder)
        } else {
            items.append(item)
        }
        if item.kind == .app {
            manualPins.insert(item.path)
        }
        save()
    }

    public func remove(id: String) {
        if let item = items.first(where: { $0.id == id }), item.kind == .app {
            manualPins.remove(item.path)
        }
        items.removeAll { $0.id == id }
        save()
    }

    public func move(from: Int, to: Int) {
        guard items.indices.contains(from) else { return }
        let item = items[from]
        // Не даём перетащить корзину/папку в середину приложений: они всегда
        // остаются в хвосте списка.
        guard item.kind == .app else { return }
        var remaining = items
        remaining.remove(at: from)
        let lastAppIndex = remaining.lastIndex(where: { $0.kind == .app }).map { $0 + 1 } ?? 0
        let clampedTo = min(max(to, 0), lastAppIndex)
        remaining.insert(item, at: clampedTo)
        items = remaining
        save()
    }
}
