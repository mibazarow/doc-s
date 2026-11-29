import AppKit
import Foundation

/// Гасит системный Dock, пока работает Doc-S, и возвращает как было при выходе.
///
/// Работает через `defaults` в домене `com.apple.dock`: включённый `autohide`
/// убирает панель с экрана, а большой `autohide-delay` не даёт ей выезжать
/// при подводе курсора к нижнему краю. Исходные значения запоминаются
/// в UserDefaults, чтобы их можно было вернуть, даже если приложение упало
/// в прошлый раз.
enum DockSuppressor {

    private static let savedAutohide = "docs.systemDock.autohide.original"
    private static let savedDelay = "docs.systemDock.delay.original"
    private static let savedDelayExisted = "docs.systemDock.delay.existed"

    private static let domain = "com.apple.dock"
    private static let hiddenDelay = "1000"

    /// Заглушить системный Dock.
    static func engage() {
        let defaults = UserDefaults.standard

        // Исходные значения пишем только один раз: если прошлый запуск упал,
        // там уже лежит верное «как было до Doc-S».
        if defaults.object(forKey: savedAutohide) == nil {
            defaults.set(readInt("autohide") ?? 0, forKey: savedAutohide)
        }
        if defaults.object(forKey: savedDelayExisted) == nil {
            let delay = readString("autohide-delay")
            defaults.set(delay != nil, forKey: savedDelayExisted)
            if let delay { defaults.set(delay, forKey: savedDelay) }
        }

        write("autohide", "-int", "1")
        write("autohide-delay", "-float", hiddenDelay)
        restartDock()
    }

    /// Вернуть системный Dock в исходное состояние.
    static func release() {
        let defaults = UserDefaults.standard
        guard let autohide = defaults.object(forKey: savedAutohide) as? Int else { return }

        let delayExisted = defaults.bool(forKey: savedDelayExisted)
        let delay = defaults.string(forKey: savedDelay)

        write("autohide", "-int", String(autohide))
        if delayExisted, let delay {
            write("autohide-delay", "-float", delay)
        } else {
            _ = run("/usr/bin/defaults", ["delete", domain, "autohide-delay"])
        }

        defaults.removeObject(forKey: savedAutohide)
        defaults.removeObject(forKey: savedDelay)
        defaults.removeObject(forKey: savedDelayExisted)

        restartDock()
    }

    /// Заглушен ли системный Dock сейчас (по нашей же настройке).
    static var isEngaged: Bool {
        UserDefaults.standard.object(forKey: savedAutohide) != nil
    }

    /// Привести состояние в соответствие с настройкой.
    ///
    /// Ловит два случая, которые иначе оставляют систему без дока:
    /// прошлый запуск убит (наши ключи остались, а дока нет) и настройка
    /// «скрывать системный Dock» выключена пользователем.
    static func reconcile(enabled: Bool) {
        if enabled {
            engage()
        } else if isEngaged {
            release()
        }
    }

    // MARK: - Сигналы

    /// Перехват `SIGTERM`/`SIGINT`/`SIGHUP`: `kill`, выход из сессии и Ctrl-C
    /// не дают приложению дойти до `applicationWillTerminate`, и Dock остался
    /// бы скрытым. Источники сигналов выполняют обработчик на главной очереди,
    /// поэтому внутри можно спокойно работать с `defaults`.
    static func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                release()
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    /// Источники живут всё время работы приложения — иначе ARC их снимет
    /// и обработчики перестанут срабатывать.
    private static var signalSources: [DispatchSourceSignal] = []

    // MARK: - defaults

    private static func readInt(_ key: String) -> Int? {
        Int(run("/usr/bin/defaults", ["read", domain, key])
            .trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func readString(_ key: String) -> String? {
        let value = run("/usr/bin/defaults", ["read", domain, key])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func write(_ key: String, _ type: String, _ value: String) {
        _ = run("/usr/bin/defaults", ["write", domain, key, type, value])
    }

    /// Dock перечитывает настройки только после перезапуска процесса.
    private static func restartDock() {
        _ = run("/usr/bin/killall", ["Dock"])
    }

    @discardableResult
    private static func run(_ path: String, _ args: [String]) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            NSLog("Doc-S: не удалось выполнить \(path): \(error.localizedDescription)")
            return ""
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? ""
    }
}
