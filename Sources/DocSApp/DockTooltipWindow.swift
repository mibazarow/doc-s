import AppKit

/// Всплывающая подсказка с названием приложения.
///
/// Отдельное окно, а не рисунок внутри панели: панель высотой в одну иконку,
/// и подпись внутри неё налезала бы на сами иконки. Окно неактивирующее,
/// мышь не ловит, живёт поверх всех.
final class DockTooltipWindow: NSPanel {

    private let label = NSTextField(labelWithString: "")

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 20),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .statusBar + 1
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        ignoresMouseEvents = true
        isMovable = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = true

        let container = NSView()
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.82).cgColor
        container.layer?.cornerRadius = 6
        contentView = container

        label.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        label.textColor = .white
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Показать название над указанным прямоугольником панели.
    /// `anchor` — координаты в экранной системе (низ-лево, как у NSScreen).
    func show(name: String, above anchor: NSRect) {
        label.stringValue = name
        let width = ceil(label.intrinsicContentSize.width) + 16
        let height: CGFloat = 20
        var x = anchor.midX - width / 2
        var y = anchor.maxY + 6

        // Держим подсказку в пределах экрана, на котором стоит панель.
        if let screen = NSScreen.screens.first(where: { $0.frame.intersects(anchor) }) {
            let f = screen.visibleFrame
            x = min(max(x, f.minX + 4), f.maxX - width - 4)
            if y + height > f.maxY { y = anchor.minY - height - 6 }
        }

        setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
        orderFrontRegardless()
    }

    func hide() {
        orderOut(nil)
    }
}
