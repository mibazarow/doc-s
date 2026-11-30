import AppKit
import DocSCore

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
        reserver.release()
        DockSuppressor.release()
    }

    // MARK: - Резервация места под панель

    /// Держит зону под панелью на экране, где сейчас работают, чтобы окна
    /// приложений не заезжали под док. Система позволяет зарезервировать
    /// место только на одном экране, поэтому зона следует за курсором.
    private func startReserving() {
        guard reserver.isAvailable else {
            NSLog("Doc-S: SLSSetDockRectWithOrientation недоступен, окна смогут заезжать под панель")
            return
        }
        // Прошлый запуск мог оставить зону после аварийного завершения.
        reserver.clearAll()
        updateReservation()
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateReservation() }
        }
        RunLoop.main.add(timer, forMode: .common)
        reserveTimer = timer
    }

    private func updateReservation() {
        guard let screen = ScreenReserver.activeScreen() else { return }
        guard let id = ScreenReserver.displayID(of: screen),
              let dock = docks.first(where: { $0.displayID == id }) ?? docks.first
        else { return }
        reserver.reserve(on: screen, height: dock.bar.preferredHeight)
    }

    // MARK: - Сборка

    /// Панель на каждом подключённом экране.
    private func buildDocks() {
        for dock in docks {
            dock.window.orderOut(nil)
        }
        docks.removeAll()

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
            dock.bar.needsDisplay = true
        }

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
            dock.window.setFrame(
                NSRect(x: f.minX, y: f.minY, width: f.width, height: height),
                display: true
            )
            dock.window.orderFrontRegardless()
        }
    }

    // MARK: - Наблюдатели

    private func observeWorkspace() {
        let center = NSWorkspace.shared.notificationCenter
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
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    @objc private func appStateChanged(_ note: Notification) {
        // Сначала сбрасываем раскладку: новые позиции нужны и анимации,
        // и перерисовке. Старые позиции для анимации берутся из lastRects.
        let changed = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        let changedPath = changed?.bundleURL?.standardizedFileURL.path

        for dock in docks {
            dock.bar.invalidateLayout()
        }

        if let path = changedPath,
           note.name == NSWorkspace.didLaunchApplicationNotification
            || note.name == NSWorkspace.didTerminateApplicationNotification {
            for dock in docks {
                dock.bar.animateMove(forAppPath: path)
                if note.name == NSWorkspace.didLaunchApplicationNotification {
                    dock.bar.endLaunching(forAppPath: path)
                }
            }
        }

        // Окна другой программы могли уехать на другой экран — переносим зону.
        updateReservation()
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
        for dock in docks { dock.bar.needsDisplay = true }
        applyPreferences()
    }

    /// Разовая синхронизация с системным доком: панель показывает то же, что
    /// закреплено в штатном доке. Ручные добавления в панели снимаются —
    /// единственный источник правды теперь системный док.
    @objc private func syncWithSystemDock() {
        store.syncWithSystemDock()
        for dock in docks { dock.bar.needsDisplay = true }
        applyPreferences()
    }
}
