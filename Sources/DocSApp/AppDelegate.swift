import AppKit
import DocSCore
import ApplicationServices
import QuartzCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    private struct Dock {
        let window: DockWindow
        let bar: DockBarView
        /// Идентификатор дисплея: экраны могут переставляться, а номер в массиве — нет.
        let displayID: CGDirectDisplayID?
    }

    private var docks: [Dock] = []
    private var settingsController: SettingsWindowController?
    private let reserver = ScreenReserver()
    private var reserveTimer: Timer?
    private var mouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var fullscreenDisplays = Set<CGDirectDisplayID>()
    private var trackingMenus = 0
    private var correctingWindows = false
    private var reservationScheduled = false
    private var lastFullscreenTick: CFTimeInterval = 0

    private let store = DockStore.shared
    private let prefs = Preferences.shared

    func applicationDidFinishLaunching(_ notification: Notification) {
        DockSuppressor.installSignalHandlers()
        DockSuppressor.reconcile(enabled: prefs.hideSystemDock)
        buildDocks()
        applyPreferences()
        observeWorkspace()
        observeScreens()
        startReserving()
        let accessibilityOptions = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(accessibilityOptions)
        let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .leftMouseDown, .leftMouseUp]
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: events) { [weak self] event in
            self?.mouseChanged(event)
        }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            self?.mouseChanged(event)
            return event
        }

        // Ошибка открытия: кольцо запуска снимаем сразу, ждать таймаута незачем.
        AppLauncher.onLaunchFailure = { [weak self] path in
            guard let self else { return }
            for dock in self.docks {
                dock.bar.endLaunching(forAppPath: path)
            }
        }

        NSApp.setActivationPolicy(.accessory)

        // `Doc-S --settings` — открыть настройки сразу. Удобно, когда панель
        // ещё не настроена под себя, и для скриншотов документации.
        if CommandLine.arguments.contains("--settings") {
            DispatchQueue.main.async { [weak self] in self?.showSettings() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        reserveTimer?.invalidate()
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        if let localMouseMonitor { NSEvent.removeMonitor(localMouseMonitor) }
        reserver.release()
        DockSuppressor.release()
    }

    // MARK: - Резервация места под панель

    /// SkyLight stores a single Dock rectangle; clicks request an early transfer.
    /// shortcut: asynchronous monitors cannot guarantee every app's zoom timing.
    private func startReserving() {
        if !reserver.isAvailable {
            NSLog("Doc-S: SLSSetDockRectWithOrientation недоступен, окна смогут заезжать под панель")
        }
        // Прошлый запуск мог оставить зону после аварийного завершения.
        reserver.clearAll()
        updateReservation()
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateReservation() }
        }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        reserveTimer = timer
    }

    /// Несколько событий подряд (didLaunch часто приходит вместе с didActivate)
    /// схлопываются в один проход резервации и AX-коррекции на следующем тике
    /// runloop, а не гоняют тяжёлые запросы по два-три раза.
    private func scheduleReservationUpdate() {
        guard !reservationScheduled else { return }
        reservationScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.reservationScheduled = false
            self.updateReservation()
        }
    }

    private func updateReservation() {
        let screens = NSScreen.screens
        let previous = fullscreenDisplays
        fullscreenDisplays = Set(screens.filter { reserver.isFullscreen($0) }.compactMap(ScreenReserver.displayID))
        let enteredFullscreen = fullscreenDisplays.subtracting(previous)
        for dock in docks where dock.displayID.map({ enteredFullscreen.contains($0) }) == true {
            dock.window.setFullscreenHidden(true, animated: false)
        }
        updateFullscreenVisibility()
        correctWindowInsets()
        guard let screen = ScreenReserver.activeScreen() else { return }
        reserve(on: screen)
    }

    private func reserve(on screen: NSScreen) {
        guard let id = ScreenReserver.displayID(of: screen),
              let dock = docks.first(where: { $0.displayID == id }) ?? docks.first
        else { return }
        if fullscreenDisplays.contains(id) {
            reserver.release()
            return
        }
        reserver.reserve(on: screen, height: dock.bar.preferredHeight)
    }

    private func mouseChanged(_ event: NSEvent) {
        if event.type == .leftMouseUp {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.correctWindowInsets()
            }
        }
        if event.type == .leftMouseDown,
           let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) {
            reserve(on: screen)
        }
        if !fullscreenDisplays.isEmpty {
            let now = CACurrentMediaTime()
            if event.type != .mouseMoved || now - lastFullscreenTick >= 1.0 / 30.0 {
                lastFullscreenTick = now
                updateFullscreenVisibility()
            }
        }
    }

    private func correctWindowInsets() {
        guard !correctingWindows, AXIsProcessTrusted(), NSEvent.pressedMouseButtons == 0,
              let desktopTop = NSScreen.screens.first?.frame.maxY else { return }
        let areas: [(workArea: CGRect, bottom: CGFloat)] = NSScreen.screens.compactMap { screen in
            guard let id = ScreenReserver.displayID(of: screen), !reserver.isFullscreen(screen),
                  let dock = docks.first(where: { $0.displayID == id }) else { return nil }
            let visible = screen.visibleFrame
            let frame = screen.frame
            // AppKit is bottom-up; Accessibility and CGWindow bounds are top-down.
            let area = CGRect(x: visible.minX, y: desktopTop - visible.maxY,
                              width: visible.width, height: visible.maxY - frame.minY)
            return (area, min(desktopTop - visible.minY, desktopTop - frame.minY - dock.bar.preferredHeight))
        }
        correctingWindows = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            WindowInset.correct(areas: areas)
            DispatchQueue.main.async { self?.correctingWindows = false }
        }
    }

    private func updateFullscreenVisibility() {
        let mouse = NSEvent.mouseLocation
        for dock in docks {
            let fullscreen = dock.displayID.map { fullscreenDisplays.contains($0) } ?? false
            let frame = dock.window.frame
            let atEdge = mouse.x >= frame.minX && mouse.x < frame.maxX
                && mouse.y >= frame.minY && mouse.y <= frame.minY + 1
            let keepVisible = !dock.window.fullscreenHidden
                && (frame.contains(mouse) || NSEvent.pressedMouseButtons != 0 || trackingMenus > 0)
            dock.window.setFullscreenHidden(fullscreen && !atEdge && !keepVisible, animated: true)
        }
    }

    @objc private func spaceChanged() {
        scheduleReservationUpdate()
    }

    // MARK: - Сборка

    /// Панель на каждом подключённом экране.
    private func buildDocks() {
        for dock in docks {
            dock.bar.cancelHover()
            dock.window.orderOut(nil)
        }
        docks.removeAll()
        fullscreenDisplays.removeAll()

        for screen in NSScreen.screens {
            let window = DockWindow()
            let bar = DockBarView(store: store)
            bar.autoresizingMask = [.width, .height]
            bar.onMetricsChanged = { [weak self] in
                self?.applyPreferences()
            }
            bar.onOpenSettings = { [weak self] in
                self?.showSettings()
            }
            bar.onReloadList = { [weak self] in
                self?.reloadList()
            }
            bar.onSyncWithSystemDock = { [weak self] in
                self?.syncWithSystemDock()
            }
            // Точную высоту под ширину экрана посчитает applyPreferences:
            // у разных мониторов ширина разная, а ряд может не влезть.
            window.contentView = bar
            window.setFrame(
                NSRect(
                    x: screen.frame.minX,
                    y: screen.frame.minY,
                    width: screen.frame.width,
                    height: prefs.iconSize + 24
                ),
                display: true
            )
            window.orderFrontRegardless()
            docks.append(Dock(window: window, bar: bar, displayID: ScreenReserver.displayID(of: screen)))
        }
    }

    // MARK: - Геометрия окна

    private func applyPreferences() {
        guard !docks.isEmpty else { return }

        for dock in docks {
            dock.bar.iconSize = prefs.iconSize
            dock.bar.spacing = prefs.spacing
            dock.bar.showRunningDot = prefs.runningDot
            dock.bar.panelOpacity = prefs.panelOpacity
        }
        layoutDocks()
        updateReservation()
    }

    /// Пересчитать геометрию окон под текущую раскладку. Высота панели зависит
    /// от числа рядов, а оно меняется и при запуске/закрытии приложений.
    private func layoutDocks() {
        guard !docks.isEmpty else { return }
        let screens = NSScreen.screens
        for dock in docks {
            guard let screen = screens.first(where: {
                ScreenReserver.displayID(of: $0) == dock.displayID
            }) ?? screens.first else { continue }
            let f = screen.frame
            // Сначала ширина: высота панели считается от фактической ширины.
            dock.window.setFrame(
                NSRect(x: f.minX, y: f.minY, width: f.width, height: dock.window.frame.height),
                display: false
            )
            dock.bar.needsLayout = true
            dock.bar.layoutSubtreeIfNeeded()
            let height = dock.bar.preferredHeight
            if abs(dock.window.frame.height - height) > 0.5 || dock.window.frame.width != f.width {
                dock.window.setFrame(
                    NSRect(x: f.minX, y: f.minY, width: f.width, height: height),
                    display: true
                )
            }
            if dock.window.fullscreenHidden {
                dock.bar.setFrameOrigin(NSPoint(x: 0, y: -height))
            } else {
                dock.window.orderFrontRegardless()
            }
        }
    }

    // MARK: - Наблюдатели

    private func observeWorkspace() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(spaceChanged),
                           name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        for name in [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
            NSWorkspace.didActivateApplicationNotification,
        ] {
            center.addObserver(
                self,
                selector: #selector(appStateChanged),
                name: name,
                object: nil
            )
        }
    }

    private func observeScreens() {
        NotificationCenter.default.addObserver(self, selector: #selector(menuTrackingChanged(_:)),
                                               name: NSMenu.didBeginTrackingNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(menuTrackingChanged(_:)),
                                               name: NSMenu.didEndTrackingNotification, object: nil)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    @objc private func menuTrackingChanged(_ note: Notification) {
        trackingMenus = max(0, trackingMenus + (note.name == NSMenu.didBeginTrackingNotification ? 1 : -1))
        updateFullscreenVisibility()
    }

    @objc private func appStateChanged(_ note: Notification) {
        let isLaunchOrTerminate =
            note.name == NSWorkspace.didLaunchApplicationNotification
            || note.name == NSWorkspace.didTerminateApplicationNotification

        // Состав запущенных меняют только launch/terminate. didActivate, hide
        // и unhide раскладку не меняют — не гоняем снимок процессов зря.
        if isLaunchOrTerminate {
            let changed = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let changedPath = changed?.bundleURL?.standardizedFileURL.path

            for dock in docks {
                dock.bar.invalidateLayout()
            }

            // Запуск мог добавить ряд (или закрытие убрать) — окно панели
            // должно сменить высоту вместе с раскладкой.
            let needsResize = docks.contains { dock in
                abs(dock.window.frame.height - dock.bar.preferredHeight) > 0.5
            }
            if needsResize {
                layoutDocks()
            }

            if let path = changedPath,
               note.name == NSWorkspace.didLaunchApplicationNotification {
                for dock in docks {
                    dock.bar.endLaunching(forAppPath: path)
                }
            }

            // Снимок запущенных в момент нотификации мог ещё не содержать
            // новое приложение (или ещё содержать закрытое). После ближайшего
            // пересчёта слоёв проверяем высоту ещё раз.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let needsResize = self.docks.contains { dock in
                    abs(dock.window.frame.height - dock.bar.preferredHeight) > 0.5
                }
                if needsResize {
                    self.layoutDocks()
                    self.scheduleReservationUpdate()
                }
            }
        }

        // Окна другой программы могли уехать на другой экран — переносим зону.
        scheduleReservationUpdate()
    }

    @objc private func screensChanged() {
        // Набор экранов мог поменяться — пересобираем панели.
        buildDocks()
        applyPreferences()
    }

    // MARK: - Действия

    @objc private func showSettings() {
        if settingsController == nil {
            let controller = SettingsWindowController()
            controller.onChange = { [weak self] in
                self?.applyPreferences()
            }
            settingsController = controller
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsController?.showWindow(nil)
        settingsController?.window?.makeKeyAndOrderFront(nil)
    }

    @objc private func reloadList() {
        // Никакого обхода диска: состав панели — это ровно то, что закреплено
        // в штатном доке macOS. Перечитываем dock.json (там мог появиться
        // порядок, изменённый перетаскиванием) и перерисовываем панели.
        store.load()
        for dock in docks { dock.bar.invalidateLayout() }
        applyPreferences()
    }

    /// Разовая синхронизация с системным доком: панель показывает то же, что
    /// закреплено в штатном доке. Ручные добавления в панели снимаются —
    /// единственный источник правды теперь системный док.
    @objc private func syncWithSystemDock() {
        store.syncWithSystemDock()
        for dock in docks { dock.bar.invalidateLayout() }
        applyPreferences()
    }
}
