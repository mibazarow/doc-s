import Foundation
import AppKit

/// Запуск, активация и завершение приложений, папки и корзина.
@MainActor
public enum AppLauncher {

    public static func open(_ item: DockItem) {
        switch item.kind {
        case .app:
            openApp(item)
        case .folder:
            NSWorkspace.shared.open(item.url)
        case .trash:
            NSWorkspace.shared.open(item.url)
        }
    }

    /// Сообщает наружу, что запуск не удался: путь приложения.
    /// Нужен, чтобы панель сняла индикатор запуска сразу, а не ждала таймаут.
    public static var onLaunchFailure: (@MainActor (String) -> Void)?

    private static func openApp(_ item: DockItem) {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let path = item.path
        NSWorkspace.shared.openApplication(at: item.url, configuration: config) { _, error in
            guard let error else { return }
            NSLog("Doc-S: не удалось открыть \(path): \(error.localizedDescription)")
            Task { @MainActor in onLaunchFailure?(path) }
        }
    }

    /// Активировать, если запущено; иначе запустить.
    /// Запущенное приложение без окон (закрыли окно, процесс жив — так ведут
    /// себя Chrome, Slack, Preview, почти всё) на `activate` не реагирует:
    /// показывать нечего. В этом случае просим систему «открыть» приложение
    /// ещё раз — она присылает ему событие open, и оно создаёт новое окно.
    public static func activateOrOpen(_ item: DockItem) {
        guard item.kind == .app else {
            open(item)
            return
        }
        guard let app = runningApplication(for: item) else {
            open(item)
            return
        }
        if app.isHidden {
            app.unhide()
        }
        if !app.isFinishedLaunching || !hasVisibleWindow(app) {
            open(item)
        }
        app.activate(options: [.activateAllWindows])
    }

    /// Есть ли у процесса обычное окно на экране.
    private static func hasVisibleWindow(_ app: NSRunningApplication) -> Bool {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return true }
        let pid = app.processIdentifier
        return list.contains { entry in
            guard (entry[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (entry[kCGWindowLayer as String] as? Int) == 0,
                  let b = entry[kCGWindowBounds as String] as? [String: Any],
                  let w = b["Width"] as? Double, let h = b["Height"] as? Double
            else { return false }
            return w > 40 && h > 40
        }
    }

    /// Живой экземпляр приложения.
    /// Важно: у Chrome, Slack и подобных после выхода остаются helper-процессы
    /// с тем же bundle id, но с политикой .prohibited — `activate` на них
    /// ничего не делает, и клик по иконке «не работает». Их пропускаем.
    public static func runningApplication(for item: DockItem) -> NSRunningApplication? {
        guard item.kind == .app else { return nil }
        if let bundleID = item.bundleIdentifier {
            let candidates = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            if let live = candidates.first(where: { $0.activationPolicy == .regular }) {
                return live
            }
        }
        return NSWorkspace.shared.runningApplications.first {
            $0.activationPolicy == .regular
                && $0.bundleURL?.standardizedFileURL.path == item.url.standardizedFileURL.path
        }
    }

    public static func isRunning(_ item: DockItem) -> Bool {
        runningApplication(for: item) != nil
    }

    public static func hide(_ item: DockItem) {
        runningApplication(for: item)?.hide()
    }

    public static func quit(_ item: DockItem) {
        runningApplication(for: item)?.terminate()
    }

    /// Жёстко прибить приложение — как «Принудительно завершить» в системном доке.
    ///
    /// `forceTerminate()` — это просьба через LaunchServices: приложение получает
    /// SIGKILL, но только если система вообще знает о нём как о приложении. Залипшее
    /// приложение, которое не отвечает на события, сплошь и рядом остаётся жить:
    /// процесс висит, иконка не гаснет, повторный клик ничего не делает. Поэтому
    /// после `forceTerminate()` проверяем, жив ли процесс, и добиваем его сами —
    /// по pid и по всем процессам с тем же bundle id (у Chrome, Slack и подобных
    /// после родителя остаются helper-процессы с тем же идентификатором).
    ///
    /// Возвращает `true`, если после вызова не осталось ни одного живого процесса.
    @discardableResult
    public static func forceQuit(_ item: DockItem) -> Bool {
        guard item.kind == .app else { return false }

        var pids = Set<pid_t>()
        if let bundleID = item.bundleIdentifier {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) {
                pids.insert(app.processIdentifier)
            }
        }
        let path = item.url.standardizedFileURL.path
        for app in NSWorkspace.shared.runningApplications
        where app.bundleURL?.standardizedFileURL.path == path {
            pids.insert(app.processIdentifier)
        }
        pids.remove(0)
        guard !pids.isEmpty else { return true }

        if let app = runningApplication(for: item) {
            app.forceTerminate()
        }
        for pid in pids { kill(pid, SIGKILL) }

        // SIGKILL не мгновенный: ядро снимает процесс асинхронно. Даём ему долю
        // секунды, иначе панель успеет нарисовать иконку ещё живой.
        for _ in 0..<20 {
            if !pids.contains(where: isAlive) { return true }
            usleep(25_000)
        }
        // Второй заход: то, что успело перезапуститься или было пропущено.
        for pid in pids where isAlive(pid) { kill(pid, SIGKILL) }
        return !pids.contains(where: isAlive)
    }

    private static func isAlive(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0
    }

    public static func revealInFinder(_ item: DockItem) {
        switch item.kind {
        case .app:
            NSWorkspace.shared.activateFileViewerSelecting([item.url])
        case .folder, .trash:
            NSWorkspace.shared.activateFileViewerSelecting([item.url])
        }
    }

    /// Очистить корзину, вернув количество удалённых объектов.
    public static func emptyTrash(_ item: DockItem) {
        guard item.kind == .trash else { return }
        let fm = FileManager.default
        let contents = (try? fm.contentsOfDirectory(atPath: item.path)) ?? []
        for name in contents where name != ".DS_Store" {
            try? fm.removeItem(at: item.url.appendingPathComponent(name))
        }
    }
}
