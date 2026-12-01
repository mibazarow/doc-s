import AppKit
import DocSCore

/// Панель дока на всю ширину экрана.
///
/// Слева — закреплённые приложения, которые сейчас не запущены (Finder всегда
/// первым). Правее — всё запущенное. У правого края, всегда прижата к нему —
/// Корзина.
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

    private let store: DockStore
    private var hoverIndex: Int?
    private var dropIndex: Int?
    private var dropTargetIndex: Int?
    private var pressedIndex: Int?
    private var mouseDownPoint: NSPoint?
    private var dragStarted = false

    /// Прямоугольники элементов на момент последней отрисовки — откуда лететь анимации.
    private var lastRects: [String: NSRect] = [:]
    /// Элементы, которые сейчас летят: их не рисуем, пока летит снимок.
    private var flyingPaths: Set<String> = []

    /// Подсказка с названием появляется через полсекунды после наведения.
    private var tooltipTimer: Timer?
    private var tooltipWindow: DockTooltipWindow?

    // MARK: - Индикатор запуска

    /// Приложения, которые сейчас запускаются: id → элемент и момент клика.
    /// Клик по иконке не всегда даёт видимый результат сразу: Chrome, PhpStorm,
    /// тяжёлые Electron-приложения грузятся секундами, и до появления окна
    /// непонятно, сработал клик или нет. Пока идёт запуск, вокруг иконки
    /// бежит кольцо, а сама иконка притушена.
    private var launching: [String: (item: DockItem, since: Date)] = [:]
    /// Кольца — слои Core Animation. Крутит их видеокарта своим ходом,
    /// с частотой экрана (60/120 Гц), и главный поток в этом не участвует.
    /// Перерисовывать панель покадрово не нужно вообще.
    private var launchRings: [String: CALayer] = [:]
    /// Таймер только для сверки с системой: запустилось ли уже приложение.
    private var launchTimer: Timer?
    /// Сколько держим индикатор без подтверждения, прежде чем погасить.
    /// Это страховка от вечного кольца, а не оценка скорости запуска:
    /// тяжёлое приложение, которое грузится дольше, всё равно появится
    /// в правой части панели само.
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
    var showRunningDot = true
    /// Прозрачность подложки, 0…1. Иконки, подписи и точка под запущенными
    /// рисуются с полной непрозрачностью при любом значении: гасится только фон.
    var panelOpacity: CGFloat = 1 { didSet { needsDisplay = true } }

    private let sidePadding: CGFloat = 7
    private let dotArea: CGFloat = 3.5
    /// Задержка перед показом названия при наведении.
    private let tooltipDelay: TimeInterval = 0.5
    /// Отступ между запущенными приложениями и корзиной у правого края.
    /// Разделительной полосы нет: корзина просто стоит последней.
    private let trashGap: CGFloat = 9

    init(store: DockStore) {
        self.store = store
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        registerForDraggedTypes([.fileURL, DockBarView.itemPasteboardType])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) не используется") }

    // MARK: - Индикатор запуска

    /// Отметить, что приложение запускается: вокруг иконки побежит кольцо.
    func beginLaunching(_ item: DockItem) {
        guard item.kind == .app, launching[item.id] == nil else { return }
        launching[item.id] = (item, Date())
        installLaunchRing(for: item)
        needsDisplay = true
        startLaunchTimer()
    }

    /// Запуск подтверждён — снимаем кольцо с приложения по пути бандла.
    func endLaunching(forAppPath path: String) {
        let id = DockItem(path: path, kind: .app).id
        guard launching.removeValue(forKey: id) != nil else { return }
        removeLaunchRing(for: id)
        if launching.isEmpty { stopLaunchTimer() }
        needsDisplay = true
    }

    // MARK: - Кольцо запуска

    /// Кольцо — слой Core Animation, а не рисунок в `draw`.
    ///
    /// Причина: покадровая перерисовка `NSView` упирается в главный поток
    /// и на глаз даёт 20–30 кадров. Слой крутит видеокарта, ровно с частотой
    /// экрана — 60, 120, сколько у монитора. Панель при этом не перерисовывается
    /// ни разу, пока приложение грузится.
    private func installLaunchRing(for item: DockItem) {
        guard launchRings[item.id] == nil, let host = layer else { return }

        let container = CALayer()
        container.masksToBounds = false

        let track = CAShapeLayer()
        track.fillColor = nil
        track.strokeColor = NSColor.white.withAlphaComponent(0.15).cgColor
        track.lineWidth = 1.5
        container.addSublayer(track)

        let arc = CAShapeLayer()
        arc.fillColor = nil
        arc.strokeColor = NSColor.white.withAlphaComponent(0.9).cgColor
        arc.lineWidth = 2
        arc.lineCap = .round
        // Дуга в четверть оборота: так вращение читается глазом,
        // полное кольцо выглядело бы просто статичным кругом.
        arc.strokeStart = 0
        arc.strokeEnd = 0.28
        container.addSublayer(arc)

        container.setValue(track, forKey: "track")
        container.setValue(arc, forKey: "arc")
        host.addSublayer(container)
        launchRings[item.id] = container

        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = -2 * Double.pi
        spin.duration = launchSpinDuration
        spin.repeatCount = .infinity
        spin.isRemovedOnCompletion = false
        container.add(spin, forKey: "spin")

        if let rect = lastRects[item.id] {
            layoutLaunchRing(for: item, around: rect)
        }
    }

    private func removeLaunchRing(for id: String) {
        launchRings.removeValue(forKey: id)?.removeFromSuperlayer()
    }

    /// Поставить кольцо вокруг иконки. Геометрию знает только `draw`:
    /// позиции считаются по фактической ширине панели и числу иконок.
    private func layoutLaunchRing(for item: DockItem, around base: NSRect) {
        guard let ring = launchRings[item.id],
              let track = ring.value(forKey: "track") as? CAShapeLayer,
              let arc = ring.value(forKey: "arc") as? CAShapeLayer
        else { return }

        let ringRect = base.insetBy(dx: -3, dy: -3)
        guard ringRect.width > 1, ringRect.height > 1 else { return }

        // Слой вращается вокруг своей середины, поэтому его bounds квадратные,
        // а position — центр иконки.
        ring.bounds = CGRect(origin: .zero, size: ringRect.size)
        ring.position = CGPoint(x: ringRect.midX, y: ringRect.midY)

        let path = CGPath(
            ellipseIn: CGRect(x: 1, y: 1, width: ringRect.width - 2, height: ringRect.height - 2),
            transform: nil
        )
        for shape in [track, arc] {
            shape.frame = ring.bounds
            shape.path = path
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
        if changed { needsDisplay = true }
        if launching.isEmpty { stopLaunchTimer() }
    }

    override var isFlipped: Bool { false }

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
    /// настроек, ширины панели или состояния приложений. `placements()` и
    /// `index(at:)` зовутся на каждом движении мыши — пересчитывать их нельзя.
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
        needsDisplay = true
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
    /// Закреплённое приложение при запуске уходит из левой части сюда.
    private func runningItems(_ snapshot: RunningSnapshot) -> [DockItem] {
        var pinnedByPath: [String: DockItem] = [:]
        var pinnedByID: [String: DockItem] = [:]
        for item in store.items where item.kind == .app {
            pinnedByPath[item.url.standardizedFileURL.path] = item
            if let id = item.bundleIdentifier { pinnedByID[id] = item }
        }

        var result: [DockItem] = []
        var seen = Set<String>()

        for app in snapshot.apps {
            guard let url = app.bundleURL, url.pathExtension == "app" else { continue }
            // Finder остаётся в левой части.
            if app.bundleIdentifier == "com.apple.finder" { continue }

            let path = url.standardizedFileURL.path
            let key = app.bundleIdentifier ?? path
            guard !seen.contains(key) else { continue }
            seen.insert(key)

            if let pinned = pinnedByPath[path] {
                result.append(pinned)
            } else if let id = app.bundleIdentifier, let pinned = pinnedByID[id] {
                result.append(pinned)
            } else {
                result.append(DockItem(path: path))
            }
        }

        return result.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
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
                let x = runningRightLimit - iconSize - CGFloat(col) * step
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

    /// Разделителя между запущенными и корзиной нет: корзина просто стоит
    /// у правого края.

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

    // MARK: - Отрисовка

    override func draw(_ dirtyRect: NSRect) {
        // Подложка. Прозрачность задаётся настройкой: при нуле подложки нет
        // совсем, на экране остаются только иконки. Гасится именно фон —
        // иконки, подписи и точка под запущенными рисуются как обычно.
        let alpha = min(max(panelOpacity, 0), 1)
        if alpha > 0.001 {
            NSColor.black.withAlphaComponent(alpha).setFill()
            NSBezierPath(rect: bounds).fill()

            // Тонкая линия сверху — часть подложки, поэтому гаснет вместе с ней.
            NSColor.white.withAlphaComponent(0.08 * alpha).setFill()
            NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
        }

        let layout = currentLayout()
        let placed = layout.placements

        var rects: [String: NSRect] = [:]
        for entry in placed {
            rects[entry.slot.item.id] = entry.rect
        }
        lastRects = rects

        // Подсветка приложения, в которое упадёт перетаскиваемый файл.
        if let target = dropTargetIndex, target < placed.count {
            let r = placed[target].rect.insetBy(dx: -4, dy: -4)
            NSColor.controlAccentColor.withAlphaComponent(0.28).setFill()
            NSBezierPath(roundedRect: r, xRadius: 7, yRadius: 7).fill()
        }

        for entry in placed where !flyingPaths.contains(entry.slot.item.id) {
            drawItem(entry, running: layout.running)
        }

        if let drop = dropIndex {
            drawDropIndicator(at: drop)
        }
    }

    private func drawItem(_ entry: Placed, running: RunningSnapshot) {
        let base = entry.rect
        let item = entry.slot.item
        let image = item.icon
        let isLaunching = launching[item.id] != nil
        if item.exists || item.kind == .trash {
            image.draw(in: base, from: .zero, operation: .sourceOver,
                       fraction: isLaunching ? 0.5 : 1.0)
        } else {
            NSGraphicsContext.saveGraphicsState()
            image.draw(in: base, from: .zero, operation: .sourceOver, fraction: 0.35)
            NSGraphicsContext.restoreGraphicsState()
        }

        if isLaunching {
            // Само кольцо — слой, он крутится сам. Здесь только ставим его
            // на место: позиции иконок знает лишь этот метод.
            layoutLaunchRing(for: item, around: base)
        } else if showRunningDot, item.kind == .app, running.contains(item) {
            let d: CGFloat = 2.5
            let dot = NSRect(x: base.midX - d / 2, y: 1, width: d, height: d)
            NSColor.white.withAlphaComponent(0.85).setFill()
            NSBezierPath(ovalIn: dot).fill()
        }
    }

    private func drawDropIndicator(at index: Int) {
        let pinned = placements().filter { $0.slot.pinned && $0.slot.item.kind == .app }
        let x: CGFloat
        let y: CGFloat
        if pinned.isEmpty {
            x = sidePadding
            y = dotArea + 2
        } else if index >= pinned.count {
            let last = pinned[pinned.count - 1].rect
            x = last.maxX + spacing / 2
            y = last.minY
        } else {
            let target = pinned[index].rect
            x = target.minX - spacing / 2
            y = target.minY
        }
        NSColor.controlAccentColor.setFill()
        NSRect(x: x - 1, y: y, width: 2, height: iconSize).fill()
    }

    // MARK: - Анимация переезда

    /// Плавно переносит иконку со старого места на новое: приложение запустили
    /// или закрыли, и оно меняет сторону. Без этого иконка просто исчезает
    /// в одном месте и появляется в другом.
    func animateMove(forAppPath path: String) {
        let id = DockItem(path: path, kind: .app).id
        guard let from = lastRects[id] else { return }
        guard let to = placements().first(where: { $0.slot.item.id == id })?.rect else { return }
        guard abs(from.minX - to.minX) > 1 else { return }

        let image = DockItem(path: path, kind: .app).icon
        let flying = NSImageView(frame: from)
        flying.image = image
        flying.imageScaling = .scaleProportionallyUpOrDown
        flying.wantsLayer = true
        addSubview(flying)

        flyingPaths.insert(id)
        needsDisplay = true

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.32
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            flying.animator().frame = to
        } completionHandler: { [weak self] in
            guard let self else { return }
            flying.removeFromSuperview()
            self.flyingPaths.remove(id)
            self.needsDisplay = true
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
    }

    /// Название показывается через полсекунды после наведения, а не сразу.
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

    private func buildTrashMenu(for item: DockItem) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let count = item.trashCount
        let open = NSMenuItem(title: "Открыть корзину", action: #selector(menuOpenPath(_:)), keyEquivalent: "")
        open.target = self
        open.representedObject = item.path
        menu.addItem(open)

        let empty = NSMenuItem(title: "Очистить корзину", action: #selector(menuEmptyTrash), keyEquivalent: "")
        empty.target = self
        empty.isEnabled = count > 0
        menu.addItem(empty)

        if count > 0 {
            menu.addItem(.separator())
            for entry in folderEntries(of: item, limit: 20) {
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

    @objc private func menuEmptyTrash() {
        let trash = DockItem.trash()
        guard trash.trashCount > 0 else { return }

        let alert = NSAlert()
        alert.messageText = "Очистить корзину?"
        alert.informativeText = "Объекты (\(trash.trashCount)) будут удалены безвозвратно."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Очистить")
        alert.addButton(withTitle: "Отмена")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        AppLauncher.emptyTrash(trash)
        needsDisplay = true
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
                    dropTargetIndex = idx
                    dropIndex = nil
                    needsDisplay = true
                }
                return
            }
        }

        dropTargetIndex = nil
        let newIndex = insertionIndex(for: point)
        if dropIndex != newIndex {
            dropIndex = newIndex
            needsDisplay = true
        }
    }

    private func clearDropState() {
        guard dropIndex != nil || dropTargetIndex != nil else { return }
        dropIndex = nil
        dropTargetIndex = nil
        needsDisplay = true
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { clearDropState() }
        let point = convert(sender.draggingLocation, from: nil)

        // Перетаскивание внутри дока.
        if let raw = sender.draggingPasteboard.string(forType: DockBarView.itemPasteboardType) {
            guard let from = store.items.firstIndex(where: { $0.id == raw }) else { return false }
            let target = insertionIndex(for: point)
            let to = min(target, store.items.count - 1)
            store.move(from: from, to: to)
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
}
