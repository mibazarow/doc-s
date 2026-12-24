import AppKit
import DocSCore
import QuartzCore

/// Подложка панели на NSVisualEffectView: клики должны проходить мимо неё
/// к самой панели, иначе мышь и drag&drop достаются подложке, а не DockBarView.
private final class BackgroundEffectView: NSVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Панель дока на всю ширину экрана.
///
/// Слева — закреплённые приложения, которые сейчас не запущены (Finder всегда
/// первым). Правее — всё запущенное. У правого края, всегда прижата к нему —
/// Корзина.
///
/// Иконки — отдельные слои Core Animation: при любом изменении раскладки
/// (запуск, закрытие, закрепление, перестановка) все сдвинувшиеся иконки
/// одновременно переезжают на новые места (FLIP), а не только одна.
final class DockBarView: NSView, NSDraggingSource {

    static let itemPasteboardType = NSPasteboard.PasteboardType("com.mb.docs.dockitem")

    /// Слот панели: приложение и сторона, к которой оно относится.
    private struct Slot {
        let item: DockItem
        let pinned: Bool
    }

    private struct Placed {
        let slot: Slot
        let rect: NSRect
    }

    private enum HighlightStyle {
        case none
        case hover
        case pressed
        case dropTarget
    }

    /// Визуал одного элемента панели: контейнер-слой, внутри подсветка,
    /// иконка, точка запущенного приложения, кольцо запуска и бейдж корзины.
    private final class ItemVisual {
        let container = CALayer()
        let highlight = CALayer()
        let icon = CALayer()
        let dot = CALayer()
        let badge = CALayer()

        var item: DockItem
        var rect: NSRect
        var iconKey: String
        var badgeValue = 0
        var pendingRemoval = false
        var cachedExists = true
        var cachedRunning = false

        var appliedScale: CGFloat = 1
        var appliedIconOpacity: Float = 1
        var appliedDotOpacity: Float = 0
        var appliedHighlightOpacity: Float = 0
        var appliedHighlightStyle: HighlightStyle = .none
        var appliedBadgeOpacity: Float = 0

        init(item: DockItem, rect: NSRect) {
            self.item = item
            self.rect = rect
            self.iconKey = ItemVisual.iconKey(for: item)

            container.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            container.position = CGPoint(x: rect.midX, y: rect.midY)
            container.bounds = CGRect(origin: .zero, size: rect.size)
            container.masksToBounds = false

            highlight.cornerRadius = 7
            highlight.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
            highlight.opacity = 0
            container.addSublayer(highlight)

            icon.contentsGravity = .resizeAspect
            icon.minificationFilter = .trilinear
            icon.magnificationFilter = .linear
            container.addSublayer(icon)

            dot.backgroundColor = NSColor.white.withAlphaComponent(0.85).cgColor
            dot.cornerRadius = 1.25
            dot.opacity = 0
            container.addSublayer(dot)

            badge.backgroundColor = NSColor.clear.cgColor
            badge.contentsGravity = .resizeAspect
            badge.opacity = 0
            badge.zPosition = 10
            container.addSublayer(badge)
        }

        static func iconKey(for item: DockItem) -> String {
            if item.kind == .trash {
                return "trash:\(item.trashCount > 0 ? "full" : "empty")"
            }
            return item.path
        }

        /// Геометрия подложек внутри контейнера. Модельные значения меняются
        /// без неявных анимаций — анимации запускает сам DockBarView.
        func applyGeometry(iconSize: CGFloat, scale: CGFloat, badgeCount: Int) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let size = iconSize
            container.bounds = CGRect(x: 0, y: 0, width: size, height: size)
            icon.frame = container.bounds
            icon.contentsScale = scale
            highlight.frame = CGRect(x: -4, y: -4, width: size + 8, height: size + 8)
            let d: CGFloat = 2.5
            dot.bounds = CGRect(x: 0, y: 0, width: d, height: d)
            // Точка под иконкой, как и раньше: на 2,75 pt ниже её нижнего края.
            dot.position = CGPoint(x: size / 2, y: -2.75)
            updateBadge(count: badgeCount, iconSize: size, scale: scale)
            CATransaction.commit()
        }

        private func updateBadge(count: Int, iconSize: CGFloat, scale: CGFloat) {
            guard count > 0 else {
                badgeValue = 0
                badge.contents = nil
                return
            }
            if badgeValue == count, badge.contents != nil {
                positionBadge(iconSize: iconSize)
                return
            }
            badgeValue = count
            let image = ItemVisual.badgeImage(count: count)
            badge.contents = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
            badge.contentsScale = scale
            badge.bounds = CGRect(origin: .zero, size: image.size)
            positionBadge(iconSize: iconSize)
        }

        private func positionBadge(iconSize: CGFloat) {
            guard badge.bounds.width > 0 else { return }
            badge.position = CGPoint(x: iconSize - 3, y: iconSize - 3)
        }

        private static var badgeImages: [Int: NSImage] = [:]

        private static func badgeImage(count: Int) -> NSImage {
            if let cached = badgeImages[count] { return cached }
            let text = "\(count)"
            let font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .bold)
            let textWidth = ceil((text as NSString).size(withAttributes: [.font: font]).width)
            let height: CGFloat = 15
            let width = max(height, textWidth + 8)
            let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
                NSColor.systemRed.setFill()
                NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: NSColor.white,
                ]
                let size = (text as NSString).size(withAttributes: attributes)
                (text as NSString).draw(
                    at: NSPoint(x: (rect.width - size.width) / 2,
                                y: (rect.height - size.height) / 2),
                    withAttributes: attributes
                )
                return true
            }
            badgeImages[count] = image
            return image
        }
    }

    private let store: DockStore

    // Визуальные слои и подложка.
    private let backgroundView = BackgroundEffectView()
    private let topGlow = CAGradientLayer()
    private let hairline = CALayer()
    private let dropLine = CALayer()
    private var itemLayers: [String: ItemVisual] = [:]
    private var reconcileScheduled = false
    private var lastLayoutWidth: CGFloat = 0

    private var hoverIndex: Int?
    private var dropIndex: Int?
    private var dropTargetIndex: Int?
    private var pressedIndex: Int?
    private var mouseDownPoint: NSPoint?
    private var dragStarted = false

    /// Подсказка с названием появляется через 0,4 с после наведения.
    private var tooltipTimer: Timer?
    private var tooltipWindow: DockTooltipWindow?

    // MARK: - Индикатор запуска

    /// Приложения, которые сейчас запускаются: id → элемент и момент клика.
    private var launching: [String: (item: DockItem, since: Date)] = [:]
    /// Кольца — слои Core Animation. Крутит их видеокарта своим ходом,
    /// с частотой экрана (60/120 Гц), и главный поток в этом не участвует.
    private var launchRings: [String: CALayer] = [:]
    /// Таймер только для сверки с системой: запустилось ли уже приложение.
    private var launchTimer: Timer?
    /// Страховка от вечного кольца, а не оценка скорости запуска.
    private let launchTimeout: TimeInterval = 30
    /// Как часто сверяться с системой, запустилось ли приложение.
    private let launchStateInterval: TimeInterval = 0.2
    /// Оборот кольца, секунды.
    private let launchSpinDuration: CFTimeInterval = 1.4

    /// Вызывается, когда нужно обновить высоту панели под настройки.
    var onMetricsChanged: (() -> Void)?
    /// Меню настроек открывает AppDelegate.
    var onOpenSettings: (() -> Void)?
    /// Общие пункты меню (правая кнопка в пустом месте панели) обслуживает
    /// AppDelegate: только он знает про все панели на всех экранах.
    var onReloadList: (() -> Void)?
    var onSyncWithSystemDock: (() -> Void)?

    // Настройки внешнего вида
    var iconSize: CGFloat = 23 { didSet { invalidateLayout() } }
    var spacing: CGFloat = 5 { didSet { invalidateLayout() } }
    var showRunningDot = true { didSet { refreshVisualStates() } }
    /// Прозрачность подложки, 0…1. Гасится только фон: иконки, точки и
    /// бейджи остаются полностью видимыми при любом значении.
    var panelOpacity: CGFloat = 1 { didSet { applyBackgroundAppearance() } }

    private let sidePadding: CGFloat = 7
    private let dotArea: CGFloat = 3.5
    /// Задержка перед показом названия при наведении.
    private let tooltipDelay: TimeInterval = 0.4
    /// Отступ между запущенными приложениями и корзиной у правого края.
    private let trashGap: CGFloat = 9

    init(store: DockStore) {
        self.store = store
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        backgroundView.material = .hudWindow
        backgroundView.blendingMode = .behindWindow
        backgroundView.state = .active
        backgroundView.appearance = NSAppearance(named: .darkAqua)
        backgroundView.wantsLayer = true
        backgroundView.layer?.masksToBounds = true
        backgroundView.autoresizingMask = [.width, .height]
        addSubview(backgroundView, positioned: .below, relativeTo: nil)

        topGlow.colors = [
            NSColor.white.withAlphaComponent(0.055).cgColor,
            NSColor.clear.cgColor,
        ]
        topGlow.startPoint = CGPoint(x: 0.5, y: 1.0)
        topGlow.endPoint = CGPoint(x: 0.5, y: 0.0)
        backgroundView.layer?.addSublayer(topGlow)

        hairline.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        backgroundView.layer?.addSublayer(hairline)

        dropLine.backgroundColor = NSColor.controlAccentColor.cgColor
        dropLine.cornerRadius = 1
        dropLine.opacity = 0
        dropLine.zPosition = 100
        layer?.addSublayer(dropLine)

        registerForDraggedTypes([.fileURL, DockBarView.itemPasteboardType])
        applyBackgroundAppearance()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) не используется") }

    override var isFlipped: Bool { false }

    // MARK: - Подложка

    private func applyBackgroundAppearance() {
        let alpha = min(max(panelOpacity, 0), 1)
        backgroundView.alphaValue = alpha
        backgroundView.isHidden = alpha <= 0.001
    }

    private func updateBackgroundGeometry() {
        if backgroundView.frame != bounds {
            backgroundView.frame = bounds
        }
        backgroundView.layer?.zPosition = -10
        let height = bounds.height
        let glowHeight = min(12, max(0, height))
        topGlow.frame = CGRect(x: 0, y: max(0, height - glowHeight),
                               width: bounds.width, height: glowHeight)
        hairline.frame = CGRect(x: 0, y: max(0, height - 1),
                                width: bounds.width, height: 1)
    }

    override func layout() {
        super.layout()
        updateBackgroundGeometry()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateBackgroundGeometry()
        if abs(lastLayoutWidth - newSize.width) > 0.5 {
            lastLayoutWidth = newSize.width
            layoutCache = nil
            scheduleReconcile()
        }
    }

    // MARK: - Индикатор запуска

    /// Отметить, что приложение запускается: вокруг иконки побежит кольцо.
    func beginLaunching(_ item: DockItem) {
        guard item.kind == .app, launching[item.id] == nil else { return }
        launching[item.id] = (item, Date())
        installLaunchRing(for: item)
        refreshVisualStates()
        startLaunchTimer()
    }

    /// Запуск подтверждён — снимаем кольцо с приложения по пути бандла.
    func endLaunching(forAppPath path: String) {
        let id = DockItem(path: path, kind: .app).id
        guard launching.removeValue(forKey: id) != nil else { return }
        removeLaunchRing(for: id)
        if launching.isEmpty { stopLaunchTimer() }
        refreshVisualStates()
    }

    // MARK: - Кольцо запуска

    /// Кольцо — слой Core Animation, а не рисунок в `draw`.
    /// Вращается вокруг центра иконки, притушенная иконка под ним.
    private func installLaunchRing(for item: DockItem) {
        guard launchRings[item.id] == nil else { return }
        if itemLayers[item.id] == nil { syncLayers() }
        guard let visual = itemLayers[item.id] else { return }

        let ringContainer = CALayer()
        ringContainer.masksToBounds = false

        let track = CAShapeLayer()
        track.fillColor = nil
        track.strokeColor = NSColor.controlAccentColor.withAlphaComponent(0.22).cgColor
        track.lineWidth = 1.5
        ringContainer.addSublayer(track)

        let arc = CAShapeLayer()
        arc.fillColor = nil
        arc.strokeColor = NSColor.controlAccentColor.withAlphaComponent(0.95).cgColor
        arc.lineWidth = 1.75
        arc.lineCap = .round
        // Дуга в четверть оборота: так вращение читается глазом,
        // полное кольцо выглядело бы просто статичным кругом.
        arc.strokeStart = 0
        arc.strokeEnd = 0.28
        ringContainer.addSublayer(arc)

        ringContainer.setValue(track, forKey: "track")
        ringContainer.setValue(arc, forKey: "arc")
        visual.container.addSublayer(ringContainer)
        launchRings[item.id] = ringContainer

        if !reduceMotion {
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = 0
            spin.toValue = -2 * Double.pi
            spin.duration = launchSpinDuration
            spin.repeatCount = .infinity
            spin.isRemovedOnCompletion = false
            ringContainer.add(spin, forKey: "spin")
        }

        layoutLaunchRing(for: item)
    }

    private func removeLaunchRing(for id: String) {
        launchRings.removeValue(forKey: id)?.removeFromSuperlayer()
    }

    /// Поставить кольцо вокруг иконки. Слой кольца — потомок контейнера
    /// иконки, поэтому переезжает вместе с ней без отдельной синхронизации.
    private func layoutLaunchRing(for item: DockItem) {
        guard let ring = launchRings[item.id],
              let visual = itemLayers[item.id],
              let track = ring.value(forKey: "track") as? CAShapeLayer,
              let arc = ring.value(forKey: "arc") as? CAShapeLayer
        else { return }

        let base = visual.container.bounds
        guard base.width > 1, base.height > 1 else { return }
        let ringSize = CGSize(width: base.width + 6, height: base.height + 6)

        ring.bounds = CGRect(origin: .zero, size: ringSize)
        ring.position = CGPoint(x: base.midX, y: base.midY)

        let path = CGPath(
            ellipseIn: CGRect(x: 1, y: 1, width: ringSize.width - 2, height: ringSize.height - 2),
            transform: nil
        )
        for shape in [track, arc] {
            shape.frame = ring.bounds
            shape.path = path
        }
    }

    /// Переставить все активные кольца (например, после смены размера иконок).
    private func layoutLaunchRings() {
        for (id, _) in launchRings {
            if let entry = launching[id] {
                layoutLaunchRing(for: entry.item)
            }
        }
    }

    private func startLaunchTimer() {
        guard launchTimer == nil else { return }
        let timer = Timer(timeInterval: launchStateInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.launchTimerFired() }
        }
        RunLoop.main.add(timer, forMode: .common)
        launchTimer = timer
    }

    private func stopLaunchTimer() {
        launchTimer?.invalidate()
        launchTimer = nil
    }

    /// Раз в 0,2 с: снять кольцо с тех, кто уже запустился или не уложился
    /// в таймаут. Событие `didLaunch` может не дойти (приложение стартует
    /// через helper, у процесса другой путь бандла), поэтому состояние
    /// проверяем и сами.
    private func launchTimerFired() {
        let now = Date()
        var changed = false
        for (id, entry) in launching {
            if AppLauncher.isRunning(entry.item) || now.timeIntervalSince(entry.since) > launchTimeout {
                launching.removeValue(forKey: id)
                removeLaunchRing(for: id)
                changed = true
            }
        }
        if changed { refreshVisualStates() }
        if launching.isEmpty { stopLaunchTimer() }
    }

    // MARK: - Данные

    /// Снимок запущенных приложений. Один обход `runningApplications` на всю
    /// раскладку вместо отдельного запроса на каждый закреплённый элемент.
    private struct RunningSnapshot {
        let apps: [NSRunningApplication]
        let paths: Set<String>
        let bundleIDs: Set<String>

        static func current() -> RunningSnapshot {
            var apps: [NSRunningApplication] = []
            var paths = Set<String>()
            var bundleIDs = Set<String>()
            for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
                apps.append(app)
                if let url = app.bundleURL { paths.insert(url.standardizedFileURL.path) }
                if let id = app.bundleIdentifier { bundleIDs.insert(id) }
            }
            return RunningSnapshot(apps: apps, paths: paths, bundleIDs: bundleIDs)
        }

        func contains(_ item: DockItem) -> Bool {
            if paths.contains(item.url.standardizedFileURL.path) { return true }
            if let id = item.bundleIdentifier { return bundleIDs.contains(id) }
            return false
        }
    }

    /// Готовая раскладка: считается один раз и живёт до изменения списка,
    /// настроек, ширины панели или состояния приложений.
    private struct Layout {
        let width: CGFloat
        let placements: [Placed]
        let rows: Int
        let running: RunningSnapshot
    }

    private var layoutCache: Layout?

    /// Сбросить кэш раскладки: список, настройки или запущенные изменились.
    func invalidateLayout() {
        layoutCache = nil
        scheduleReconcile()
    }

    /// Несколько изменений за один тик runloop (например, настройки применяются
    /// по одному полю) схлопываются в один пересчёт слоёв и одну анимацию.
    private func scheduleReconcile() {
        guard !reconcileScheduled else { return }
        reconcileScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.reconcileScheduled = false
            self.syncLayers()
        }
    }

    /// Закреплённые приложения, которые сейчас не запущены — левая часть.
    /// Finder исключение: он всегда запущен, но всегда остаётся слева и первым.
    private func idlePinnedItems(_ snapshot: RunningSnapshot) -> [DockItem] {
        var items = store.items.filter {
            $0.kind == .app && (isFinder($0) || !snapshot.contains($0))
        }
        if let finderIndex = items.firstIndex(where: { isFinder($0) }), finderIndex > 0 {
            let finder = items.remove(at: finderIndex)
            items.insert(finder, at: 0)
        }
        return items
    }

    private func isFinder(_ item: DockItem) -> Bool {
        item.bundleIdentifier == "com.apple.finder" || item.name == "Finder"
    }

    /// Правая часть у края: корзина. Папки остаются в формате `dock.json`
    /// (старые файлы), но добавить их в панель больше нельзя.
    private var trailingItems: [DockItem] {
        store.items.filter { $0.kind == .folder || $0.kind == .trash }
    }

    /// Всё запущенное — правая часть, включая закреплённое.
    /// Порядок — по алфавиту слева направо: первое по алфавиту приложение
    /// стоит левее остальных, последнее прижато к правому краю группы.
    private func runningItems(_ snapshot: RunningSnapshot) -> [DockItem] {
        var pinnedByPath: [String: DockItem] = [:]
        var pinnedByID: [String: DockItem] = [:]
        for item in store.items where item.kind == .app {
            pinnedByPath[item.url.standardizedFileURL.path] = item
            if let id = item.bundleIdentifier { pinnedByID[id] = item }
        }

        var entries: [(item: DockItem, name: String)] = []
        var seen = Set<String>()

        for app in snapshot.apps {
            guard let url = app.bundleURL, url.pathExtension == "app" else { continue }
            // Finder остаётся в левой части.
            if app.bundleIdentifier == "com.apple.finder" { continue }

            let path = url.standardizedFileURL.path
            let key = app.bundleIdentifier ?? path
            guard !seen.contains(key) else { continue }
            seen.insert(key)

            let item: DockItem
            if let pinned = pinnedByPath[path] {
                item = pinned
            } else if let id = app.bundleIdentifier, let pinned = pinnedByID[id] {
                item = pinned
            } else {
                item = DockItem(path: path)
            }
            entries.append((item, item.name))
        }

        return entries.sorted { lhs, rhs in
            let order = lhs.name.localizedStandardCompare(rhs.name)
            if order != .orderedSame { return order == .orderedAscending }
            return lhs.item.path.localizedStandardCompare(rhs.item.path) == .orderedAscending
        }.map(\.item)
    }

    /// Закреплено ли приложение (независимо от того, на какой стороне оно нарисовано).
    private func isPinned(_ item: DockItem) -> Bool {
        let path = item.url.standardizedFileURL.path
        if store.items.contains(where: { $0.url.standardizedFileURL.path == path }) { return true }
        guard let id = item.bundleIdentifier else { return false }
        return store.items.contains { $0.bundleIdentifier == id }
    }

    // MARK: - Геометрия

    private var step: CGFloat { max(iconSize + spacing, 1) }

    /// Ширина группы у правого края (корзина).
    private var trailingGroupWidth: CGFloat {
        let count = trailingItems.count
        guard count > 0 else { return 0 }
        return CGFloat(count) * step - spacing
    }

    /// Правый предел для запущенных приложений: дальше начинается корзина.
    private var runningRightLimit: CGFloat {
        let trailing = trailingGroupWidth
        guard trailing > 0 else { return bounds.maxX - sidePadding }
        return bounds.maxX - sidePadding - trailing - trashGap
    }

    /// Ширина, отведённая левой стороне.
    private var leftWidth: CGFloat {
        max(runningRightLimit - sidePadding, iconSize)
    }

    private func perRow(for width: CGFloat) -> Int {
        max(Int((width + spacing) / step), 1)
    }

    private func rowCount(for count: Int, per: Int) -> Int {
        guard count > 0 else { return 0 }
        return Int(ceil(Double(count) / Double(max(per, 1))))
    }

    /// Раскладка на текущий момент. Кэшируется по ширине панели.
    private func currentLayout() -> Layout {
        if let cached = layoutCache, abs(cached.width - bounds.width) < 0.5 {
            return cached
        }

        let snapshot = RunningSnapshot.current()
        let pinned = idlePinnedItems(snapshot)
        let running = runningItems(snapshot)
        let trailing = trailingItems
        let per = perRow(for: leftWidth)
        let totalRows = max(
            max(rowCount(for: pinned.count, per: per), rowCount(for: running.count, per: per)),
            1
        )

        var result: [Placed] = []
        if bounds.width > 0 {
            for (i, item) in pinned.enumerated() {
                let row = i / per
                let col = i % per
                let x = sidePadding + CGFloat(col) * step
                let y = dotArea + 1.5 + CGFloat(totalRows - 1 - row) * step
                result.append(Placed(
                    slot: Slot(item: item, pinned: true),
                    rect: NSRect(x: x, y: y, width: iconSize, height: iconSize)
                ))
            }

            for (i, item) in running.enumerated() {
                let row = i / per
                let col = i % per
                // Строка прижата к правому краю, а внутри строки алфавит идёт
                // слева направо: первый элемент строки — самый левый.
                let countInRow = min(per, running.count - row * per)
                let x = runningRightLimit - iconSize - CGFloat(countInRow - 1 - col) * step
                let y = dotArea + 1.5 + CGFloat(totalRows - 1 - row) * step
                result.append(Placed(
                    slot: Slot(item: item, pinned: false),
                    rect: NSRect(x: x, y: y, width: iconSize, height: iconSize)
                ))
            }

            // Папки и корзина прижаты к правому краю, порядок — как в списке.
            if !trailing.isEmpty {
                let startX = bounds.maxX - sidePadding - trailingGroupWidth
                let y = dotArea + 1.5
                for (i, item) in trailing.enumerated() {
                    let x = startX + CGFloat(i) * step
                    result.append(Placed(
                        slot: Slot(item: item, pinned: true),
                        rect: NSRect(x: x, y: y, width: iconSize, height: iconSize)
                    ))
                }
            }
        }

        let layout = Layout(
            width: bounds.width,
            placements: result,
            rows: totalRows,
            running: snapshot
        )
        layoutCache = layout
        return layout
    }

    /// Высота, которая нужна панели при текущих настройках.
    var preferredHeight: CGFloat {
        let n = CGFloat(currentLayout().rows)
        return n * iconSize + (n - 1) * spacing + dotArea + 9
    }

    private func placements() -> [Placed] {
        currentLayout().placements
    }

    private func index(at point: NSPoint) -> Int? {
        for (i, placed) in placements().enumerated()
        where placed.rect.insetBy(dx: -spacing / 2, dy: -spacing / 2).contains(point) {
            return i
        }
        return nil
    }

    /// Куда встанет перетаскиваемый элемент среди закреплённых.
    private func insertionIndex(for point: NSPoint) -> Int {
        let pinned = placements().filter { $0.slot.pinned && $0.slot.item.kind == .app }
        guard !pinned.isEmpty else { return 0 }
        for (i, placed) in pinned.enumerated() where point.x < placed.rect.midX {
            return i
        }
        return pinned.count
    }

    // MARK: - Слои, отрисовка и FLIP-анимации

    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private static let stateTiming = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)

    /// Полная синхронизация слоёв с текущей раскладкой.
    ///
    /// Для каждой иконки сравнивается старый и новый прямоугольник: если
    /// позиция или размер изменились, слой переезжает анимацией (FLIP).
    /// Новые элементы плавно появляются, исчезнувшие — гаснут и удаляются.
    private func syncLayers() {
        guard bounds.width > 0 else { return }
        let layout = currentLayout()
        let placed = layout.placements
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let reduced = reduceMotion
        let presentIDs = Set(placed.map { $0.slot.item.id })

        // Удалённые из раскладки элементы.
        for (id, visual) in itemLayers where !presentIDs.contains(id) {
            removeVisual(visual, id: id, animated: !reduced)
        }

        for entry in placed {
            let item = entry.slot.item
            let id = item.id
            let target = entry.rect

            let visual: ItemVisual
            let isNew: Bool
            if let existing = itemLayers[id] {
                visual = existing
                isNew = false
                if existing.pendingRemoval {
                    existing.pendingRemoval = false
                    existing.container.removeAllAnimations()
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    existing.container.opacity = 1
                    existing.container.transform = CATransform3DIdentity
                    CATransaction.commit()
                    existing.appliedScale = 1
                }
                existing.item = item
                existing.rect = target

                let oldPosition = existing.container.presentation()?.position ?? existing.container.position
                let newPosition = CGPoint(x: target.midX, y: target.midY)
                let oldSize = (existing.container.presentation()?.bounds.size) ?? existing.container.bounds.size
                let newSize = target.size

                let badgeCount = item.kind == .trash ? item.trashCount : 0
                visual.applyGeometry(iconSize: target.width, scale: scale, badgeCount: badgeCount)

                // Переезд — пружинкой; размер (ползунок размера иконок) — мягко.
                if hypot(oldPosition.x - newPosition.x, oldPosition.y - newPosition.y) > 0.5 {
                    if reduced {
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        visual.container.position = newPosition
                        CATransaction.commit()
                    } else {
                        animateFlip(visual, from: oldPosition, to: newPosition)
                    }
                } else {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    visual.container.position = newPosition
                    CATransaction.commit()
                }

                if abs(oldSize.width - newSize.width) > 0.5 || abs(oldSize.height - newSize.height) > 0.5,
                   !reduced {
                    animateBounds(visual.container,
                                  from: CGRect(origin: .zero, size: oldSize),
                                  to: CGRect(origin: .zero, size: newSize))
                }
            } else {
                visual = ItemVisual(item: item, rect: target)
                itemLayers[id] = visual
                layer?.addSublayer(visual.container)
                isNew = true
                let badgeCount = item.kind == .trash ? item.trashCount : 0
                visual.applyGeometry(iconSize: target.width, scale: scale, badgeCount: badgeCount)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                visual.container.position = CGPoint(x: target.midX, y: target.midY)
                visual.container.opacity = 1
                CATransaction.commit()
                if !reduced {
                    animateAppear(visual.container)
                }
            }

            let newKey = ItemVisual.iconKey(for: item)
            if isNew || visual.iconKey != newKey {
                visual.iconKey = newKey
                let image = item.icon
                let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                visual.icon.contents = cgImage
                CATransaction.commit()
            }
            // Файловые проверки — только когда раскладка реально менялась,
            // а не на каждое движение мыши между иконками.
            visual.cachedExists = item.exists || item.kind == .trash
            visual.cachedRunning = item.kind == .app && layout.running.contains(item)
        }

        layoutLaunchRings()
        applyVisualStates(layout: layout, reducedMotion: reduced)
        updateDropIndicator(animated: !reduced)
    }

    private func removeVisual(_ visual: ItemVisual, id: String, animated: Bool) {
        visual.pendingRemoval = true
        removeLaunchRing(for: id)
        guard animated else {
            visual.container.removeFromSuperlayer()
            itemLayers.removeValue(forKey: id)
            return
        }
        let fromOpacity = (visual.container.presentation()?.opacity ?? visual.container.opacity)
        let fromTransform = (visual.container.presentation()?.transform ?? visual.container.transform)
        let toTransform = CATransform3DMakeScale(0.86, 0.86, 1)

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = fromOpacity
        fade.toValue = 0
        fade.duration = 0.18
        fade.timingFunction = CAMediaTimingFunction(name: .easeIn)
        visual.container.add(fade, forKey: "remove.fade")

        let shrink = CABasicAnimation(keyPath: "transform")
        shrink.fromValue = NSValue(caTransform3D: fromTransform)
        shrink.toValue = NSValue(caTransform3D: toTransform)
        shrink.duration = 0.18
        shrink.timingFunction = CAMediaTimingFunction(name: .easeIn)
        visual.container.add(shrink, forKey: "remove.scale")

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        visual.container.opacity = 0
        visual.container.transform = toTransform
        CATransaction.commit()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self, weak visual] in
            guard let self, let visual, visual.pendingRemoval,
                  self.itemLayers[id] === visual else { return }
            visual.container.removeFromSuperlayer()
            self.itemLayers.removeValue(forKey: id)
        }
    }

    private func animateFlip(_ visual: ItemVisual, from: CGPoint, to: CGPoint) {
        let spring = CASpringAnimation(keyPath: "position")
        spring.mass = 1
        spring.stiffness = 260
        spring.damping = 26
        spring.initialVelocity = 0
        spring.fromValue = NSValue(point: from)
        spring.toValue = NSValue(point: to)
        spring.duration = min(spring.settlingDuration, 0.5)
        spring.timingFunction = Self.stateTiming
        visual.container.add(spring, forKey: "flip")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        visual.container.position = to
        CATransaction.commit()
    }

    private func animateBounds(_ layer: CALayer, from: CGRect, to: CGRect) {
        let anim = CABasicAnimation(keyPath: "bounds")
        anim.fromValue = NSValue(rect: from)
        anim.toValue = NSValue(rect: to)
        anim.duration = 0.2
        anim.timingFunction = Self.stateTiming
        layer.add(anim, forKey: "resize")
    }

    private func animateAppear(_ layer: CALayer) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = 0.2
        fade.timingFunction = Self.stateTiming
        layer.add(fade, forKey: "appear.fade")

        let pop = CASpringAnimation(keyPath: "transform")
        pop.mass = 1
        pop.stiffness = 300
        pop.damping = 26
        pop.fromValue = NSValue(caTransform3D: CATransform3DMakeScale(0.86, 0.86, 1))
        pop.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        pop.duration = min(pop.settlingDuration, 0.4)
        layer.add(pop, forKey: "appear.scale")
    }

    private func animateLayerOpacity(_ layer: CALayer, to value: Float, duration: CFTimeInterval,
                                     key: String, reduced: Bool) {
        if reduced {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.opacity = value
            CATransaction.commit()
            return
        }
        let from = layer.presentation()?.opacity ?? layer.opacity
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = from
        anim.toValue = value
        anim.duration = duration
        anim.timingFunction = Self.stateTiming
        layer.add(anim, forKey: key)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = value
        CATransaction.commit()
    }

    private func animateLayerTransform(_ layer: CALayer, to value: CATransform3D,
                                       duration: CFTimeInterval, key: String, reduced: Bool) {
        if reduced {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = value
            CATransaction.commit()
            return
        }
        let from = layer.presentation()?.transform ?? layer.transform
        let anim = CABasicAnimation(keyPath: "transform")
        anim.fromValue = NSValue(caTransform3D: from)
        anim.toValue = NSValue(caTransform3D: value)
        anim.duration = duration
        anim.timingFunction = Self.stateTiming
        layer.add(anim, forKey: key)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = value
        CATransaction.commit()
    }

    /// Применить к слоям состояние каждого элемента: подсветка ховера/нажатия,
    /// точка запущенного, притухание при запуске/битом пути, бейдж корзины.
    private func applyVisualStates(layout: Layout, reducedMotion: Bool) {
        let placed = layout.placements
        let hoveredID: String? = hoverIndex.flatMap { $0 < placed.count ? placed[$0].slot.item.id : nil }
        let pressedID: String? = pressedIndex.flatMap { $0 < placed.count ? placed[$0].slot.item.id : nil }
        let dropID: String? = dropTargetIndex.flatMap { $0 < placed.count ? placed[$0].slot.item.id : nil }

        for (id, visual) in itemLayers where !visual.pendingRemoval {
            let item = visual.item
            let isLaunching = launching[id] != nil
            let isHovered = id == hoveredID
            let isPressed = id == pressedID
            let isDropTarget = id == dropID

            let targetScale: CGFloat = isPressed ? 0.94 : (isHovered ? 1.08 : 1.0)
            if abs(visual.appliedScale - targetScale) > 0.001 {
                visual.appliedScale = targetScale
                let transform = CATransform3DMakeScale(targetScale, targetScale, 1)
                animateLayerTransform(visual.container, to: transform,
                                      duration: isPressed ? 0.09 : 0.14,
                                      key: "state.scale", reduced: reducedMotion)
            }

            let targetIconOpacity: Float = isLaunching ? 0.65
                : (visual.cachedExists ? 1.0 : 0.35)
            if abs(visual.appliedIconOpacity - targetIconOpacity) > 0.001 {
                visual.appliedIconOpacity = targetIconOpacity
                animateLayerOpacity(visual.icon, to: targetIconOpacity, duration: 0.16,
                                    key: "state.iconOpacity", reduced: reducedMotion)
            }

            let showDot = showRunningDot && visual.cachedRunning && !isLaunching
            let targetDotOpacity: Float = showDot ? 1 : 0
            if abs(visual.appliedDotOpacity - targetDotOpacity) > 0.001 {
                visual.appliedDotOpacity = targetDotOpacity
                animateLayerOpacity(visual.dot, to: targetDotOpacity, duration: 0.14,
                                    key: "state.dotOpacity", reduced: reducedMotion)
            }

            let style: HighlightStyle = isDropTarget ? .dropTarget
                : (isPressed ? .pressed : (isHovered ? .hover : .none))
            if style != visual.appliedHighlightStyle {
                visual.appliedHighlightStyle = style
                let color: NSColor
                switch style {
                case .none: color = NSColor.white.withAlphaComponent(0.10)
                case .hover: color = NSColor.white.withAlphaComponent(0.10)
                case .pressed: color = NSColor.white.withAlphaComponent(0.18)
                case .dropTarget: color = NSColor.controlAccentColor.withAlphaComponent(0.30)
                }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                visual.highlight.backgroundColor = color.cgColor
                CATransaction.commit()
            }
            let targetHighlightOpacity: Float = style == .none ? 0 : 1
            if abs(visual.appliedHighlightOpacity - targetHighlightOpacity) > 0.001 {
                visual.appliedHighlightOpacity = targetHighlightOpacity
                animateLayerOpacity(visual.highlight, to: targetHighlightOpacity, duration: 0.12,
                                    key: "state.highlight", reduced: reducedMotion)
            }

            let badgeOpacity: Float = (item.kind == .trash && visual.badgeValue > 0) ? 1 : 0
            if abs(visual.appliedBadgeOpacity - badgeOpacity) > 0.001 {
                visual.appliedBadgeOpacity = badgeOpacity
                animateLayerOpacity(visual.badge, to: badgeOpacity, duration: 0.14,
                                    key: "state.badge", reduced: reducedMotion)
            }

            visual.container.zPosition = (isHovered || isPressed || isDropTarget) ? 5 : 0
        }
    }

    private func refreshVisualStates() {
        guard bounds.width > 0 else { return }
        let layout = currentLayout()
        applyVisualStates(layout: layout, reducedMotion: reduceMotion)
    }

    private func updateDropIndicator(animated: Bool) {
        let canAnimate = animated && !reduceMotion
        guard let drop = dropIndex else {
            if dropLine.opacity != 0 {
                animateLayerOpacity(dropLine, to: 0, duration: 0.12, key: "drop.fade", reduced: !canAnimate)
            }
            return
        }
        let pinned = placements().filter { $0.slot.pinned && $0.slot.item.kind == .app }
        let x: CGFloat
        let y: CGFloat
        if pinned.isEmpty {
            x = sidePadding
            y = dotArea + 2
        } else if drop >= pinned.count {
            let last = pinned[pinned.count - 1].rect
            x = last.maxX + spacing / 2
            y = last.minY
        } else {
            let target = pinned[drop].rect
            x = target.minX - spacing / 2
            y = target.minY
        }
        let newPosition = CGPoint(x: x, y: y + iconSize / 2)
        let oldPosition = dropLine.presentation()?.position ?? dropLine.position
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dropLine.bounds = CGRect(x: 0, y: 0, width: 2, height: iconSize)
        CATransaction.commit()
        if canAnimate && dropLine.opacity > 0 && hypot(oldPosition.x - newPosition.x, oldPosition.y - newPosition.y) > 0.5 {
            let move = CABasicAnimation(keyPath: "position")
            move.fromValue = NSValue(point: oldPosition)
            move.toValue = NSValue(point: newPosition)
            move.duration = 0.12
            move.timingFunction = Self.stateTiming
            dropLine.add(move, forKey: "drop.move")
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dropLine.position = newPosition
        CATransaction.commit()
        if dropLine.opacity < 1 {
            animateLayerOpacity(dropLine, to: 1, duration: 0.12, key: "drop.fade", reduced: !canAnimate)
        }
    }

    // MARK: - Мышь

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let newHover = index(at: point)
        guard newHover != hoverIndex else { return }
        hoverIndex = newHover
        refreshVisualStates()
        hideTooltip()
        scheduleTooltip()
    }

    override func mouseExited(with event: NSEvent) {
        cancelHover()
    }

    func cancelHover() {
        hoverIndex = nil
        tooltipTimer?.invalidate()
        tooltipTimer = nil
        hideTooltip()
        refreshVisualStates()
    }

    /// Название показывается через 0,4 с после наведения, а не сразу.
    private func scheduleTooltip() {
        tooltipTimer?.invalidate()
        guard hoverIndex != nil else { return }
        let timer = Timer(timeInterval: tooltipDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.showTooltip() }
        }
        RunLoop.main.add(timer, forMode: .common)
        tooltipTimer = timer
    }

    private func showTooltip() {
        guard let idx = hoverIndex else { return }
        let placed = placements()
        guard idx < placed.count else { return }
        let item = placed[idx].slot.item

        if tooltipWindow == nil { tooltipWindow = DockTooltipWindow() }
        // Прямоугольник иконки в экранных координатах.
        let inWindow = placed[idx].rect
        let screenRect = window?.convertToScreen(convert(inWindow, to: nil)) ?? inWindow
        tooltipWindow?.show(name: item.name, above: screenRect)
    }

    private func hideTooltip() {
        tooltipWindow?.hide()
    }

    /// Первый клик по окну неактивного приложения система обычно съедает
    /// на активацию. Панель никогда не активируется, поэтому без этого
    /// клик по иконке просто пропадал.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        pressedIndex = index(at: point)
        mouseDownPoint = point
        dragStarted = false
        // Подсказка не должна висеть поверх меню, которое откроется по клику.
        tooltipTimer?.invalidate()
        tooltipTimer = nil
        hideTooltip()
        refreshVisualStates()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseDownPoint, let idx = pressedIndex else { return }
        let placed = placements()
        guard idx < placed.count, placed[idx].slot.pinned, placed[idx].slot.item.kind == .app else { return }
        let point = convert(event.locationInWindow, from: nil)
        if !dragStarted, hypot(point.x - start.x, point.y - start.y) > 3 {
            dragStarted = true
            beginDrag(for: placed[idx], with: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            pressedIndex = nil
            mouseDownPoint = nil
            dragStarted = false
            refreshVisualStates()
        }
        guard !dragStarted, let idx = pressedIndex else { return }
        let placed = placements()
        guard idx < placed.count else { return }
        let item = placed[idx].slot.item

        switch item.kind {
        case .app:
            launch(item)
        case .folder, .trash:
            // Как в системном доке: клик по папке раскрывает её содержимое.
            let menu = buildContentMenu(for: item)
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let idx = index(at: point) else {
            let menu = buildMenu(for: nil)
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        let placed = placements()
        guard idx < placed.count else { return }
        let item = placed[idx].slot.item

        if item.kind == .trash {
            let menu = buildTrashMenu(for: item)
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        } else if item.kind == .folder {
            let menu = buildFolderMenu(for: item)
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        } else {
            let menu = buildMenu(for: idx)
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        }
    }

    // MARK: - Меню папок и корзины

    /// Содержимое папки — то, что показывается по клику.
    private func buildContentMenu(for item: DockItem) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        if item.kind == .trash {
            return buildTrashMenu(for: item)
        }

        let entries = folderEntries(of: item, limit: 40)
        if entries.isEmpty {
            let empty = NSMenuItem(title: "Папка пуста", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            for entry in entries {
                let row = NSMenuItem(
                    title: entry.name,
                    action: #selector(menuOpenPath(_:)),
                    keyEquivalent: ""
                )
                row.target = self
                row.representedObject = entry.path
                row.image = AppCatalog.icon(for: entry.path)
                menu.addItem(row)
            }
        }

        menu.addItem(.separator())
        let open = NSMenuItem(title: "Открыть «\(item.name)»", action: #selector(menuOpenPath(_:)), keyEquivalent: "")
        open.target = self
        open.representedObject = item.path
        menu.addItem(open)
        return menu
    }

    /// Меню папки по правому клику: содержимое + «открыть в Finder».
    private func buildFolderMenu(for item: DockItem) -> NSMenu {
        let menu = buildContentMenu(for: item)
        menu.addItem(.separator())
        let reveal = NSMenuItem(title: "Показать в Finder", action: #selector(menuRevealPath(_:)), keyEquivalent: "")
        reveal.target = self
        reveal.representedObject = item.path
        menu.addItem(reveal)
        return menu
    }

    private func symbolImage(_ name: String) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        image?.isTemplate = true
        return image
    }

    private func makeTrashHeaderView(item: DockItem, subtitle: String) -> NSView {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 246, height: 50))

        let imageView = NSImageView(frame: NSRect(x: 12, y: 9, width: 32, height: 32))
        let icon = (item.icon.copy() as? NSImage) ?? item.icon
        icon.size = NSSize(width: 32, height: 32)
        imageView.image = icon
        imageView.imageScaling = .scaleProportionallyUpOrDown
        view.addSubview(imageView)

        let title = NSTextField(labelWithString: "Корзина")
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.frame = NSRect(x: 54, y: 25, width: 180, height: 17)
        view.addSubview(title)

        let detail = NSTextField(labelWithString: subtitle)
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        detail.frame = NSRect(x: 54, y: 7, width: 180, height: 15)
        view.addSubview(detail)
        return view
    }

    private static func objectsWord(_ count: Int) -> String {
        let mod10 = count % 10
        let mod100 = count % 100
        if mod10 == 1 && mod100 != 11 { return "объект" }
        if mod10 >= 2 && mod10 <= 4 && (mod100 < 12 || mod100 > 14) { return "объекта" }
        return "объектов"
    }

    private static func abbreviatedPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    /// Красивое меню корзины: шапка с иконкой и счётчиком, открытие,
    /// восстановление объектов из корзины и очистка.
    private func buildTrashMenu(for item: DockItem) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        var entries: [TrashEntry] = []
        var accessDenied = false
        var loadError: String?
        do {
            entries = try TrashService.shared.entries()
        } catch let error as TrashServiceError {
            if case .accessDenied = error {
                accessDenied = true
            } else {
                loadError = error.localizedDescription
            }
        } catch {
            loadError = error.localizedDescription
        }

        let subtitle: String
        if accessDenied {
            subtitle = "Нужен «Полный доступ к диску»"
        } else if let loadError {
            subtitle = loadError
        } else if entries.isEmpty {
            subtitle = "Пусто"
        } else {
            subtitle = "\(entries.count) \(Self.objectsWord(entries.count))"
        }

        let header = NSMenuItem()
        header.view = makeTrashHeaderView(item: item, subtitle: subtitle)
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        let open = NSMenuItem(title: "Открыть корзину", action: #selector(menuOpenPath(_:)), keyEquivalent: "")
        open.target = self
        open.representedObject = item.path
        open.image = symbolImage("folder")
        menu.addItem(open)

        if accessDenied {
            let grant = NSMenuItem(
                title: "Разрешить доступ к корзине…",
                action: #selector(menuOpenFullDiskAccess),
                keyEquivalent: ""
            )
            grant.target = self
            grant.image = symbolImage("gearshape")
            menu.addItem(grant)
        } else {
            let restore = NSMenuItem(title: "Восстановить из корзины", action: nil, keyEquivalent: "")
            restore.image = symbolImage("arrow.uturn.backward.circle")
            let submenu = NSMenu(title: "Восстановить из корзины")
            submenu.autoenablesItems = false

            if entries.isEmpty {
                let none = NSMenuItem(title: "Корзина пуста", action: nil, keyEquivalent: "")
                none.isEnabled = false
                submenu.addItem(none)
            } else {
                if entries.count > 1 {
                    let all = NSMenuItem(
                        title: "Восстановить всё",
                        action: #selector(menuRestoreAllTrash),
                        keyEquivalent: ""
                    )
                    all.target = self
                    all.image = symbolImage("arrow.uturn.backward")
                    submenu.addItem(all)
                    submenu.addItem(.separator())
                }
                for entry in entries.prefix(30) {
                    let row = NSMenuItem(
                        title: entry.name,
                        action: #selector(menuRestoreTrashItem(_:)),
                        keyEquivalent: ""
                    )
                    row.target = self
                    row.representedObject = entry.name
                    row.image = AppCatalog.icon(for: entry.path)
                    if let origin = entry.originalPath {
                        let folder = URL(fileURLWithPath: origin).deletingLastPathComponent().path
                        row.toolTip = "Вернуть в \(Self.abbreviatedPath(folder))"
                    } else {
                        row.toolTip = "Исходное место неизвестно — можно выбрать папку"
                    }
                    submenu.addItem(row)
                }
                if entries.count > 30 {
                    let more = NSMenuItem(
                        title: "…и ещё \(entries.count - 30)",
                        action: nil,
                        keyEquivalent: ""
                    )
                    more.isEnabled = false
                    submenu.addItem(more)
                }
            }
            restore.submenu = submenu
            restore.isEnabled = !entries.isEmpty
            menu.addItem(restore)
        }

        menu.addItem(.separator())

        let empty = NSMenuItem(title: "Очистить корзину…", action: #selector(menuEmptyTrash), keyEquivalent: "")
        empty.target = self
        empty.image = symbolImage("trash.slash")
        empty.isEnabled = !accessDenied && !entries.isEmpty
        empty.attributedTitle = NSAttributedString(
            string: "Очистить корзину…",
            attributes: [
                .font: NSFont.menuFont(ofSize: 0),
                .foregroundColor: NSColor.systemRed,
            ]
        )
        menu.addItem(empty)
        return menu
    }

    private struct FolderEntry {
        let name: String
        let path: String
    }

    private func folderEntries(of item: DockItem, limit: Int) -> [FolderEntry] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: item.path) else { return [] }
        let sorted = names.filter { $0 != ".DS_Store" }.sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
        return sorted.prefix(limit).map {
            FolderEntry(name: $0, path: item.url.appendingPathComponent($0).path)
        }
    }

    // MARK: - Меню приложения

    private func buildMenu(for slotIndex: Int?) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let placed = placements()
        if let i = slotIndex, i < placed.count {
            let slot = placed[i].slot
            let running = AppLauncher.isRunning(slot.item)

            let open = NSMenuItem(title: running ? "Активировать" : "Открыть",
                                  action: #selector(menuOpen(_:)), keyEquivalent: "")
            open.target = self
            open.tag = i
            menu.addItem(open)

            if running {
                let hide = NSMenuItem(title: "Скрыть", action: #selector(menuHide(_:)), keyEquivalent: "")
                hide.target = self
                hide.tag = i
                menu.addItem(hide)

                let quit = NSMenuItem(title: "Завершить", action: #selector(menuQuit(_:)), keyEquivalent: "")
                quit.target = self
                quit.tag = i
                menu.addItem(quit)

                let force = NSMenuItem(
                    title: "Принудительно завершить",
                    action: #selector(menuForceQuit(_:)),
                    keyEquivalent: "q"
                )
                force.keyEquivalentModifierMask = [.command, .option]
                force.target = self
                force.tag = i
                menu.addItem(force)
            }

            menu.addItem(.separator())

            let reveal = NSMenuItem(title: "Показать в Finder", action: #selector(menuReveal(_:)), keyEquivalent: "")
            reveal.target = self
            reveal.tag = i
            menu.addItem(reveal)

            if isPinned(slot.item) {
                let remove = NSMenuItem(title: "Убрать из дока", action: #selector(menuRemove(_:)), keyEquivalent: "")
                remove.target = self
                remove.tag = i
                menu.addItem(remove)
            } else {
                let pin = NSMenuItem(title: "Закрепить в доке", action: #selector(menuPin(_:)), keyEquivalent: "")
                pin.target = self
                pin.tag = i
                menu.addItem(pin)
            }

            return menu
        }

        // Правая кнопка в пустом месте панели: общее меню приложения.
        // Иконки в системном меню нет — всё живёт здесь.
        let settings = NSMenuItem(title: "Настройки…", action: #selector(menuSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)

        let add = NSMenuItem(title: "Добавить приложение…", action: #selector(menuAdd), keyEquivalent: "")
        add.target = self
        menu.addItem(add)

        let reload = NSMenuItem(title: "Обновить список", action: #selector(menuReloadList), keyEquivalent: "")
        reload.target = self
        menu.addItem(reload)

        let sync = NSMenuItem(title: "Состав как в системном доке", action: #selector(menuSyncWithSystemDock), keyEquivalent: "")
        sync.target = self
        menu.addItem(sync)

        menu.addItem(.separator())

        let suppress = NSMenuItem(title: "Скрывать системный Dock", action: #selector(menuToggleSystemDock), keyEquivalent: "")
        suppress.target = self
        suppress.state = Preferences.shared.hideSystemDock ? .on : .off
        menu.addItem(suppress)

        menu.addItem(.separator())

        let quitAll = NSMenuItem(title: "Выход из Doc-S", action: #selector(menuQuitApp), keyEquivalent: "")
        quitAll.target = self
        menu.addItem(quitAll)

        return menu
    }

    @objc private func menuOpen(_ sender: NSMenuItem) {
        let placed = placements()
        guard sender.tag < placed.count else { return }
        launch(placed[sender.tag].slot.item)
    }

    /// Клик по незапущенному приложению: показываем кольцо сразу,
    /// не дожидаясь, пока процесс реально появится в системе.
    private func launch(_ item: DockItem) {
        if !AppLauncher.isRunning(item) {
            beginLaunching(item)
        }
        AppLauncher.activateOrOpen(item)
    }

    @objc private func menuHide(_ sender: NSMenuItem) {
        let placed = placements()
        guard sender.tag < placed.count else { return }
        AppLauncher.hide(placed[sender.tag].slot.item)
    }

    @objc private func menuQuit(_ sender: NSMenuItem) {
        let placed = placements()
        guard sender.tag < placed.count else { return }
        AppLauncher.quit(placed[sender.tag].slot.item)
    }

    /// Жёсткое убивание — как «Принудительно завершить» в системном доке.
    /// Спрашиваем один раз: несохранённые данные при этом теряются без возврата.
    @objc private func menuForceQuit(_ sender: NSMenuItem) {
        let placed = placements()
        guard sender.tag < placed.count else { return }
        let item = placed[sender.tag].slot.item

        let alert = NSAlert()
        alert.messageText = "Принудительно завершить «\(item.name)»?"
        alert.informativeText = "Приложение будет убито сразу, без запроса на сохранение. "
            + "Несохранённые данные потеряются."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Завершить")
        alert.addButton(withTitle: "Отмена")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let ok = AppLauncher.forceQuit(item)
        if !ok {
            let fail = NSAlert()
            fail.messageText = "«\(item.name)» не завершилось"
            fail.informativeText = "Процесс остался жив даже после SIGKILL — "
                + "скорее всего, он защищён системой или принадлежит другому пользователю."
            fail.alertStyle = .warning
            fail.addButton(withTitle: "Ок")
            fail.runModal()
        }
        invalidateLayout()
        onMetricsChanged?()
    }

    @objc private func menuReveal(_ sender: NSMenuItem) {
        let placed = placements()
        guard sender.tag < placed.count else { return }
        AppLauncher.revealInFinder(placed[sender.tag].slot.item)
    }

    @objc private func menuRemove(_ sender: NSMenuItem) {
        let placed = placements()
        guard sender.tag < placed.count else { return }
        store.remove(id: placed[sender.tag].slot.item.id)
        invalidateLayout()
        onMetricsChanged?()
    }

    @objc private func menuPin(_ sender: NSMenuItem) {
        let placed = placements()
        guard sender.tag < placed.count else { return }
        store.add(placed[sender.tag].slot.item)
        invalidateLayout()
        onMetricsChanged?()
    }

    @objc private func menuOpenPath(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    @objc private func menuRevealPath(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    @objc private func menuOpenFullDiskAccess() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
        else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func menuRestoreTrashItem(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        restoreTrashEntry(name: name)
    }

    private func restoreTrashEntry(name: String) {
        do {
            _ = try TrashService.shared.restore(name: name)
            syncLayers()
        } catch let error as TrashServiceError {
            switch error {
            case .originUnknown, .originalFolderMissing, .destinationExists:
                promptRestoreDestination(name: name, reason: error)
            case .notFound:
                syncLayers()
                presentTrashError(error)
            default:
                presentTrashError(error)
            }
        } catch {
            presentTrashError(.operationFailed(error.localizedDescription))
        }
    }

    /// Исходное место неизвестно (Finder мог ещё не записать Put Back) или
    /// занято/папки больше нет — предлагаем выбрать папку для восстановления.
    private func promptRestoreDestination(name: String, reason: TrashServiceError) {
        let alert = NSAlert()
        alert.messageText = "Не удалось восстановить «\(name)» на исходное место"
        alert.informativeText = reason.errorDescription ?? "Выберите папку для восстановления."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Выбрать папку…")
        alert.addButton(withTitle: "Отмена")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "Восстановить сюда"
        panel.message = "Куда восстановить «\(name)»?"
        panel.directoryURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let directory = panel.url else { return }

        do {
            _ = try TrashService.shared.restore(name: name, toDirectory: directory)
            syncLayers()
        } catch let error as TrashServiceError {
            presentTrashError(error)
        } catch {
            presentTrashError(.operationFailed(error.localizedDescription))
        }
    }

    @objc private func menuRestoreAllTrash() {
        let entries: [TrashEntry]
        do {
            entries = try TrashService.shared.entries()
        } catch let error as TrashServiceError {
            presentTrashError(error)
            return
        } catch {
            presentTrashError(.operationFailed(error.localizedDescription))
            return
        }

        var restored = 0
        var unknown: [String] = []
        var failed: [String] = []
        for entry in entries {
            guard entry.originalPath != nil else {
                unknown.append(entry.name)
                continue
            }
            do {
                _ = try TrashService.shared.restore(name: entry.name)
                restored += 1
            } catch {
                failed.append(entry.name)
            }
        }
        syncLayers()

        if !unknown.isEmpty || !failed.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Восстановлено объектов: \(restored)"
            var lines: [String] = []
            if !unknown.isEmpty {
                lines.append("Исходное место неизвестно: " + unknown.joined(separator: ", "))
            }
            if !failed.isEmpty {
                lines.append("Не удалось восстановить: " + failed.joined(separator: ", "))
            }
            alert.informativeText = lines.joined(separator: "\n")
            alert.alertStyle = .informational
            alert.addButton(withTitle: "Ок")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }

    private func presentTrashError(_ error: TrashServiceError) {
        let alert = NSAlert()
        alert.messageText = "Корзина"
        alert.informativeText = error.errorDescription ?? "Не удалось выполнить операцию."
        alert.alertStyle = .warning
        if case .accessDenied = error {
            alert.addButton(withTitle: "Открыть настройки")
            alert.addButton(withTitle: "Отмена")
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn {
                menuOpenFullDiskAccess()
            }
        } else {
            alert.addButton(withTitle: "Ок")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }

    @objc private func menuEmptyTrash() {
        let entries: [TrashEntry]
        do {
            entries = try TrashService.shared.entries()
        } catch let error as TrashServiceError {
            presentTrashError(error)
            return
        } catch {
            presentTrashError(.operationFailed(error.localizedDescription))
            return
        }
        guard !entries.isEmpty else {
            syncLayers()
            return
        }

        let alert = NSAlert()
        alert.messageText = "Очистить корзину?"
        alert.informativeText = "Объекты (\(entries.count)) будут удалены безвозвратно."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Очистить")
        alert.addButton(withTitle: "Отмена")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        do {
            let trash = DockItem.trash()
            _ = try AppLauncher.emptyTrash(trash)
        } catch let error as TrashServiceError {
            presentTrashError(error)
        } catch {
            presentTrashError(.operationFailed(error.localizedDescription))
        }
        syncLayers()
    }

    @objc private func menuAdd() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK {
            for url in panel.urls {
                store.add(DockItem(path: url.standardizedFileURL.path))
            }
            invalidateLayout()
            onMetricsChanged?()
        }
    }

    @objc private func menuSettings() {
        onOpenSettings?()
    }

    @objc private func menuReloadList() {
        onReloadList?()
    }

    @objc private func menuSyncWithSystemDock() {
        onSyncWithSystemDock?()
    }

    @objc private func menuToggleSystemDock() {
        let prefs = Preferences.shared
        prefs.hideSystemDock.toggle()
        DockSuppressor.reconcile(enabled: prefs.hideSystemDock)
    }

    @objc private func menuQuitApp() {
        NSApp.terminate(nil)
    }

    // MARK: - Перетаскивание

    private func beginDrag(for placed: Placed, with event: NSEvent) {
        let item = placed.slot.item
        let pasteboardItem = NSPasteboardItem()
        pasteboardItem.setString(item.id, forType: DockBarView.itemPasteboardType)
        let draggingItem = NSDraggingItem(pasteboardWriter: pasteboardItem)
        draggingItem.setDraggingFrame(placed.rect, contents: item.icon)
        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .move
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        updateDropState(for: sender)
        return .move
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        updateDropState(for: sender)
        return .move
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        clearDropState()
    }

    /// Куда смотрит курсор при перетаскивании: иконка приложения под ним
    /// (тогда дроп откроет перетаскиваемое в этом приложении) или пустое
    /// место панели (тогда элемент добавляется в док).
    private func updateDropState(for sender: NSDraggingInfo) {
        let point = convert(sender.draggingLocation, from: nil)
        // Внутреннее перетаскивание — только смена порядка, цель не нужна.
        let isInternal = sender.draggingPasteboard
            .availableType(from: [DockBarView.itemPasteboardType]) != nil

        if !isInternal, let idx = index(at: point) {
            let placed = placements()
            if idx < placed.count, placed[idx].slot.item.kind == .app {
                if dropTargetIndex != idx || dropIndex != nil {
                    let oldTarget = dropTargetIndex
                    dropTargetIndex = idx
                    dropIndex = nil
                    refreshDropVisuals(previousTarget: oldTarget)
                }
                updateDropIndicator(animated: true)
                return
            }
        }

        let oldTarget = dropTargetIndex
        dropTargetIndex = nil
        let newIndex = insertionIndex(for: point)
        if dropIndex != newIndex {
            dropIndex = newIndex
        }
        if oldTarget != nil {
            refreshDropVisuals(previousTarget: oldTarget)
        }
        updateDropIndicator(animated: true)
    }

    private func refreshDropVisuals(previousTarget: Int?) {
        // Индексы могли сдвинуться, поэтому обновляем состояния всех иконок.
        refreshVisualStates()
    }

    private func clearDropState() {
        guard dropIndex != nil || dropTargetIndex != nil else { return }
        dropIndex = nil
        dropTargetIndex = nil
        refreshVisualStates()
        updateDropIndicator(animated: true)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { clearDropState() }
        let point = convert(sender.draggingLocation, from: nil)

        // Перетаскивание внутри дока.
        if let raw = sender.draggingPasteboard.string(forType: DockBarView.itemPasteboardType) {
            guard let from = store.items.firstIndex(where: { $0.id == raw }) else { return false }

            // Позиция считается по видимым закреплённым иконкам, а перенос
            // делается по настоящему массиву store.items: там между ними могут
            // стоять запущенные закреплённые приложения и корзина.
            let others = placements().filter {
                $0.slot.pinned && $0.slot.item.kind == .app && $0.slot.item.id != raw
            }
            var anchor: (id: String, after: Bool)?
            if let firstAfter = others.first(where: { point.x < $0.rect.midX }) {
                anchor = (firstAfter.slot.item.id, false)
            } else if let last = others.last {
                anchor = (last.slot.item.id, true)
            }

            let remaining = store.items.filter { $0.id != raw }
            var dest = 0
            if let anchor, let idx = remaining.firstIndex(where: { $0.id == anchor.id }) {
                dest = anchor.after ? idx + 1 : idx
            }
            // Корзина и папки всегда остаются в конце списка.
            if let firstNonApp = remaining.firstIndex(where: { $0.kind != .app }) {
                dest = min(dest, firstNonApp)
            }
            store.move(from: from, to: dest)
            invalidateLayout()
            onMetricsChanged?()
            return true
        }

        // Файлы из Finder.
        guard let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty else { return false }

        // Дроп на иконку приложения — открыть перетаскиваемое в нём,
        // как в системном доке. Ничего не закрепляется.
        if let idx = index(at: point) {
            let placed = placements()
            if idx < placed.count {
                let target = placed[idx].slot.item
                if target.kind == .app, target.exists {
                    open(urls, with: target)
                    return true
                }
            }
        }

        // Пустое место панели: добавляются только приложения. Папки и файлы
        // не закрепляются — в панели их нет.
        for url in urls where url.pathExtension == "app" {
            store.add(DockItem(path: url.standardizedFileURL.path, kind: .app))
        }
        invalidateLayout()
        onMetricsChanged?()
        return true
    }

    private func open(_ urls: [URL], with app: DockItem) {
        if !AppLauncher.isRunning(app) {
            beginLaunching(app)
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open(urls, withApplicationAt: app.url, configuration: config) { _, error in
            guard let error else { return }
            NSLog("Doc-S: не удалось открыть в \(app.name): \(error.localizedDescription)")
        }
    }

    // MARK: - Доступность (VoiceOver)

    override func isAccessibilityElement() -> Bool { false }

    override func accessibilityRole() -> NSAccessibility.Role? { .list }

    override func accessibilityChildren() -> [Any]? {
        placements().map { entry in
            let item = entry.slot.item
            let element = NSAccessibilityElement()
            element.setAccessibilityParent(self)
            element.setAccessibilityRole(.button)
            element.setAccessibilityLabel(item.name)
            let inWindow = convert(entry.rect, to: nil)
            let screenRect = window?.convertToScreen(inWindow) ?? inWindow
            element.setAccessibilityFrame(screenRect)
            element.setAccessibilityIdentifier(item.id)
            return element
        }
    }
}
