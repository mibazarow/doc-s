import AppKit

/// Окно настроек: размер иконок, отступ, увеличение, подложка.
final class SettingsWindowController: NSWindowController {

    private let iconSizeSlider = NSSlider(value: 23, minValue: 12, maxValue: 52, target: nil, action: nil)
    private let spacingSlider = NSSlider(value: 5, minValue: 0, maxValue: 20, target: nil, action: nil)
    /// Прозрачность подложки в процентах: 100 — как было, 0 — подложки нет.
    private let opacitySlider = NSSlider(value: 100, minValue: 0, maxValue: 100, target: nil, action: nil)
    private let dotCheck = NSButton(checkboxWithTitle: "Точка под запущенными приложениями", target: nil, action: nil)
    private let hideDockCheck = NSButton(checkboxWithTitle: "Скрывать системный Dock", target: nil, action: nil)
    private let iconValue = NSTextField(labelWithString: "23")
    private let spacingValue = NSTextField(labelWithString: "5")
    private let opacityValue = NSTextField(labelWithString: "100%")

    var onChange: (() -> Void)?

    convenience init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 340),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Doc-S — настройки"
        window.center()
        self.init(window: window)
        buildUI()
        loadValues()
    }

    private func buildUI() {
        guard let content = window?.contentView else { return }

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)

        func row(_ title: String, _ control: NSView, _ value: NSTextField?) -> NSStackView {
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 12, weight: .medium)
            let line = NSStackView(views: [label, control] + (value.map { [$0] } ?? []))
            line.orientation = .horizontal
            line.spacing = 10
            control.widthAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true
            if let value {
                value.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
                value.widthAnchor.constraint(equalToConstant: 46).isActive = true
            }
            return line
        }

        iconSizeSlider.target = self
        iconSizeSlider.action = #selector(changed)
        iconSizeSlider.isContinuous = true
        spacingSlider.target = self
        spacingSlider.action = #selector(changed)
        spacingSlider.isContinuous = true
        opacitySlider.target = self
        opacitySlider.action = #selector(changed)
        opacitySlider.isContinuous = true
        dotCheck.target = self
        dotCheck.action = #selector(changed)
        hideDockCheck.target = self
        hideDockCheck.action = #selector(changed)

        stack.addArrangedSubview(row("Размер иконки", iconSizeSlider, iconValue))
        stack.addArrangedSubview(row("Отступ между иконками", spacingSlider, spacingValue))
        stack.addArrangedSubview(row("Прозрачность подложки", opacitySlider, opacityValue))
        stack.addArrangedSubview(dotCheck)
        stack.addArrangedSubview(hideDockCheck)

        let hint = NSTextField(wrappingLabelWithString:
            "Перетаскивай приложения прямо в док, чтобы добавить. "
            + "Правый клик по иконке — меню приложения.")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        hint.preferredMaxLayoutWidth = 380
        stack.addArrangedSubview(hint)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
        ])
    }

    private func loadValues() {
        let prefs = Preferences.shared
        iconSizeSlider.doubleValue = Double(prefs.iconSize)
        spacingSlider.doubleValue = Double(prefs.spacing)
        opacitySlider.doubleValue = Double(prefs.panelOpacity) * 100
        dotCheck.state = prefs.runningDot ? .on : .off
        hideDockCheck.state = prefs.hideSystemDock ? .on : .off
        iconValue.stringValue = "\(Int(prefs.iconSize))"
        spacingValue.stringValue = "\(Int(prefs.spacing))"
        opacityValue.stringValue = "\(Int((prefs.panelOpacity * 100).rounded()))%"
    }

    @objc private func changed() {
        let prefs = Preferences.shared
        prefs.iconSize = CGFloat(iconSizeSlider.doubleValue)
        prefs.spacing = CGFloat(spacingSlider.doubleValue)
        prefs.panelOpacity = CGFloat(opacitySlider.doubleValue / 100)
        prefs.runningDot = dotCheck.state == .on
        let hide = hideDockCheck.state == .on
        if prefs.hideSystemDock != hide {
            prefs.hideSystemDock = hide
            DockSuppressor.reconcile(enabled: hide)
        }
        iconValue.stringValue = "\(Int(prefs.iconSize))"
        spacingValue.stringValue = "\(Int(prefs.spacing))"
        opacityValue.stringValue = "\(Int((prefs.panelOpacity * 100).rounded()))%"
        onChange?()
    }
}
