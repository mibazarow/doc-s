import AppKit

/// Всплывающая подсказка с названием приложения.
///
/// Отдельное окно, а не рисунок внутри панели: панель высотой в одну иконку,
/// и подпись внутри неё налезала бы на сами иконки. Окно неактивирующее,
/// мышь не ловит, живёт поверх всех.
final class DockTooltipWindow: NSPanel {

    private let label = NSTextField(labelWithString: "")
    private let bubble = NSVisualEffectView()
    private var hideGeneration = 0

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 22),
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

        bubble.material = .hudWindow
        bubble.blendingMode = .behindWindow
        bubble.state = .active
        bubble.appearance = NSAppearance(named: .darkAqua)
        bubble.wantsLayer = true
        bubble.layer?.cornerRadius = 10
        bubble.layer?.masksToBounds = true
        bubble.layer?.borderWidth = 1
        bubble.layer?.borderColor = NSColor.white.withAlphaComponent(0.10).cgColor
        contentView = bubble

        label.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        label.textColor = .white
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        bubble.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: 9),
            label.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -9),
            label.centerYAnchor.constraint(equalTo: bubble.centerYAnchor),
        ])
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Показать название над указанным прямоугольником панели.
    /// `anchor` — координаты в экранной системе (низ-лево, как у NSScreen).
    func show(name: String, above anchor: NSRect) {
        hideGeneration += 1
        label.stringValue = name
        let width = ceil(label.intrinsicContentSize.width) + 18
        let height: CGFloat = 22
        var x = anchor.midX - width / 2
        var y = anchor.maxY + 8

        // Держим подсказку в пределах экрана, на котором стоит панель.
        if let screen = NSScreen.screens.first(where: { $0.frame.intersects(anchor) }) {
            let f = screen.visibleFrame
            x = min(max(x, f.minX + 4), f.maxX - width - 4)
            if y + height > f.maxY { y = anchor.minY - height - 8 }
        }

        setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            alphaValue = 1
            orderFrontRegardless()
            return
        }
        alphaValue = 0
        orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = 1
        }
    }

    func hide() {
        hideGeneration += 1
        let generation = hideGeneration
        guard isVisible else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            alphaValue = 0
            orderOut(nil)
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.10
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, self.hideGeneration == generation else { return }
            self.orderOut(nil)
        })
    }
}
