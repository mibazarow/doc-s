import Foundation
import AppKit

/// Потокобезопасный кэш «путь → значение».
///
/// Нужен потому, что `Bundle(url:)` читает Info.plist с диска, а bundle id
/// спрашивается на каждой перерисовке панели и на каждом событии запуска
/// или закрытия приложения. Без кэша это десятки чтений с диска в секунду.
final class PathCache<Value> {

    private let lock = NSLock()
    private var storage: [String: Value] = [:]

    func value(for key: String, _ make: () -> Value?) -> Value? {
        lock.lock()
        defer { lock.unlock() }
        if let cached = storage[key] { return cached }
        guard let made = make() else { return nil }
        storage[key] = made
        return made
    }

    func remove(_ key: String) {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: key)
    }

    func store(_ value: Value, for key: String) {
        lock.lock()
        defer { lock.unlock() }
        storage[key] = value
    }

    func cached(_ key: String) -> Value? {
        lock.lock()
        defer { lock.unlock() }
        return storage[key]
    }
}

/// Поиск приложений на диске и стартовый набор для дока.
public enum AppCatalog {

    /// Bundle identifier по пути. Кэшируется: см. `PathCache`.
    private static let bundleIDs = PathCache<String>()

    public static func bundleIdentifier(forPath path: String) -> String? {
        bundleIDs.value(for: path) {
            Bundle(url: URL(fileURLWithPath: path))?.bundleIdentifier
        }
    }

    /// Похоже ли на настоящий бандл приложения. Проверка дешёвая — `stat`
    /// вместо разбора Info.plist: скан идёт по сотням путей.
    private static func isApplicationBundle(_ url: URL) -> Bool {
        FileManager.default.fileExists(
            atPath: url.appendingPathComponent("Contents/Info.plist").path
        )
    }


    /// Каталоги первого уровня, где лежат приложения.
    public static var baseRoots: [URL] {
        var roots = [
            URL(fileURLWithPath: "/Applications"),
            URL(fileURLWithPath: "/System/Applications"),
            URL(fileURLWithPath: "/System/Library/CoreServices"),
        ]
        let userApps = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
        if FileManager.default.fileExists(atPath: userApps.path) {
            roots.append(userApps)
        }
        return roots
    }

    /// Все каталоги, включая подпапки вида /Applications/Utilities.
    public static var searchRoots: [URL] {
        var roots = baseRoots
        let fm = FileManager.default
        for root in baseRoots {
            guard let entries = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for entry in entries where entry.pathExtension.isEmpty {
                let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
                if isDir { roots.append(entry) }
            }
        }
        return roots
    }

    /// Приложения в одном каталоге (без рекурсии).
    private static func apps(in root: URL) -> [DockItem] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [] }

        return entries
            .filter { $0.pathExtension == "app" }
            .filter { isApplicationBundle($0) }
            .map { DockItem(path: $0.standardizedFileURL.path) }
    }

    /// Все найденные приложения, без дублей, по алфавиту.
    public static func scan(includeSubfolders: Bool = true) -> [DockItem] {
        var seen = Set<String>()
        var result: [DockItem] = []
        let roots = includeSubfolders ? searchRoots : baseRoots

        for root in roots {
            for item in apps(in: root) where !seen.contains(item.path) {
                seen.insert(item.path)
                result.append(item)
            }
        }

        return result.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// Скан в фоне: обход диска не должен подвешивать панель.
    /// Результат приходит на главный поток.
    public static func scanInBackground(
        includeSubfolders: Bool = true,
        completion: @escaping ([DockItem]) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let items = scan(includeSubfolders: includeSubfolders)
            DispatchQueue.main.async { completion(items) }
        }
    }

    /// Имена, которые попадают в док при первом запуске.
    /// Порядок сохраняется, отсутствующие пропускаются.
    public static let starterNames = [
        "Finder",
        "Safari",
        "Google Chrome",
        "Telegram",
        "Obsidian",
        "Figma",
        "PhpStorm",
        "Harness",
        "My Android",
        "Button-S",
        "Terminal",
        "System Settings",
    ]

    /// Приложения, закреплённые в штатном доке macOS, в том порядке, в котором
    /// они там лежат. Это единственный источник состава панели: обход диска
    /// притаскивал в док весь `/System` и всё, что нашлось в подпапках.
    public static func systemDockApps() -> [DockItem] {
        guard let tiles = CFPreferencesCopyAppValue(
            "persistent-apps" as CFString,
            "com.apple.dock" as CFString
        ) as? [[String: Any]] else { return [] }

        var seen = Set<String>()
        var result: [DockItem] = []

        for tile in tiles {
            guard let tileData = tile["tile-data"] as? [String: Any],
                  let fileData = tileData["file-data"] as? [String: Any],
                  let urlString = fileData["_CFURLString"] as? String,
                  let url = URL(string: urlString), url.isFileURL
            else { continue }

            let path = url.standardizedFileURL.path
            guard path.hasSuffix(".app") else { continue }
            guard isApplicationBundle(URL(fileURLWithPath: path)) else { continue }

            let item = DockItem(path: path)
            guard !seen.contains(item.path) else { continue }
            seen.insert(item.path)
            result.append(item)
        }

        return result
    }

    /// Стартовый набор дока: фиксированный список, если приложения на месте.
    /// Папки Загрузки/Рабочий стол/Документы и Корзина добавляются всегда в конце.
    public static func defaultItems() -> [DockItem] {
        var result = systemDockApps()
        if result.isEmpty {
            let everything = scan(includeSubfolders: false)
            var byName: [String: DockItem] = [:]
            for item in everything where byName[item.name] == nil {
                byName[item.name] = item
            }
            let picked = starterNames.compactMap { byName[$0] }
            result = picked.isEmpty ? Array(everything.prefix(12)) : picked
        }
        result.append(DockItem.trash())
        return result
    }

    /// Иконка приложения по пути (для списка добавления).
    @MainActor
    public static func icon(for path: String) -> NSImage {
        let image = NSWorkspace.shared.icon(forFile: path)
        image.size = NSSize(width: 64, height: 64)
        return image
    }
}
