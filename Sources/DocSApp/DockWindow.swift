import AppKit
import DocSCore

/// Окно-панель дока: прижато к низу экрана, во всю ширину, поверх остальных.
///
/// Это `NSPanel` с `nonactivatingPanel`, как у системного дока: панель умеет
/// принимать клики и становиться ключевой, но не активирует своё приложение
/// и не снимает фокус с того, с чем человек работает. Обычное `NSWindow`
/// так не может: первый клик по неактивному окну система отдаёт на активацию
/// и до содержимого он не доходит — из-за этого клик по иконке пропадал.
final class DockWindow: NSPanel {

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 80),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // Окно прозрачное, фон рисует сама панель: иначе настройка прозрачности
        // подложки не сработает — система проигнорирует альфу в непрозрачном окне.
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .statusBar
        collectionBehavior = [
            .canJoinAllSpaces,
            .stationary,
            .fullScreenAuxiliary,
            .ignoresCycle,
        ]
        isMovable = false
        isMovableByWindowBackground = false
        ignoresMouseEvents = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = true
        isFloatingPanel = true
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
