import AppKit
import Foundation

/// Один экземпляр на пользователя.
///
/// Два Doc-S подерутся за `dock.json` и за резерв места под панель: второй
/// перезапишет список первого, а зона начнёт мигать. Берём `flock` на файл
/// в Application Support — он снимается сам, когда процесс умирает, поэтому
/// после краша блокировки не остаётся.
private func acquireSingleInstanceLock() -> Bool {
    let support = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Doc-S", isDirectory: true)
    try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)

    let lockPath = support.appendingPathComponent("Doc-S.lock").path
    let fd = open(lockPath, O_CREAT | O_RDWR, 0o644)
    guard fd >= 0 else { return true }
    if flock(fd, LOCK_EX | LOCK_NB) != 0 {
        return false
    }
    // Дескриптор не закрываем: блокировка живёт, пока жив процесс.
    return true
}

/// Работает ли Doc-S прямо сейчас. Проверяем ту же блокировку, что берём
/// при старте: если она занята — экземпляр жив. Дескриптор закрываем сразу.
private func isAlreadyRunning() -> Bool {
    let lockPath = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Doc-S/Doc-S.lock").path
    let fd = open(lockPath, O_RDWR)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    return flock(fd, LOCK_EX | LOCK_NB) != 0
}

/// `Doc-S --restore-dock` — вернуть системный Dock, не запуская панель.
/// Нужен на случай `kill -9`: такой сигнал перехватить нельзя, и настройки
/// `com.apple.dock` остаются в скрытом состоянии.
///
/// Возвращает код 1, если Doc-S уже работает: тогда док вернёт сам экземпляр,
/// а трогать `com.apple.dock` из второго процесса нельзя — получится, что
/// панель жива, а док при этом вылез.
private func restoreDockIfRequested() -> Never? {
    guard CommandLine.arguments.contains("--restore-dock") else { return nil }
    guard !isAlreadyRunning() else {
        FileHandle.standardError.write(Data(
            "Doc-S: приложение уже запущено, закрой его штатно — оно вернёт Dock само\n".utf8
        ))
        exit(1)
    }
    DockSuppressor.release()
    print("Doc-S: системный Dock возвращён")
    exit(0)
}

MainActor.assumeIsolated {
    restoreDockIfRequested()

    guard acquireSingleInstanceLock() else {
        // Уже запущено — молча выходим, второй док не нужен.
        exit(0)
    }

    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}

