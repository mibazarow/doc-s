import AppKit
import CoreGraphics

/// Резервирует место под панель в оконном менеджере, чтобы окна приложений
/// не заезжали под док. Использует тот же приватный вызов SkyLight, которым
/// пользуется системный Dock: `SLSSetDockRectWithOrientation`.
///
/// Система держит одну зарезервированную область на всю машину — ровно как
/// у системного дока, который тоже живёт на одном экране. Поэтому зона стоит
/// на экране активного приложения или последнего клика.
final class ScreenReserver {

    /// Четыре double в C-раскладке: x, y, ширина, высота.
    private typealias SetDockRectFn = @convention(c) (Int32, UInt32, Int32, CGRect) -> Void
    private typealias MainConnectionFn = @convention(c) () -> Int32
    private typealias CurrentSpaceFn = @convention(c) (Int32, CFString) -> UInt64
    private typealias SpaceTypeFn = @convention(c) (Int32, UInt64) -> Int32

    private let setRect: SetDockRectFn?
    private let mainConnection: MainConnectionFn?
    private let currentSpace: CurrentSpaceFn?
    private let spaceType: SpaceTypeFn?

    /// Экран, на котором сейчас зарезервировано место, высота зоны
    /// и высота visibleFrame сразу после установки — по ней ловим сброс.
    private var reserved: (display: CGDirectDisplayID, height: CGFloat, visible: CGFloat)?

    init() {
        let path = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
        guard let handle = dlopen(path, RTLD_LAZY) else {
            setRect = nil
            mainConnection = nil
            currentSpace = nil
            spaceType = nil
            return
        }
        setRect = dlsym(handle, "SLSSetDockRectWithOrientation")
            .map { unsafeBitCast($0, to: SetDockRectFn.self) }
        mainConnection = dlsym(handle, "CGSMainConnectionID")
            .map { unsafeBitCast($0, to: MainConnectionFn.self) }
        currentSpace = dlsym(handle, "SLSManagedDisplayGetCurrentSpace")
            .map { unsafeBitCast($0, to: CurrentSpaceFn.self) }
        spaceType = dlsym(handle, "SLSSpaceGetType")
            .map { unsafeBitCast($0, to: SpaceTypeFn.self) }
    }

    var isAvailable: Bool { setRect != nil && mainConnection != nil }

    func isFullscreen(_ screen: NSScreen) -> Bool {
        guard let mainConnection, let currentSpace, let spaceType,
              let id = Self.displayID(of: screen),
              let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
              let identifier = CFUUIDCreateString(nil, uuid) else { return false }
        let connection = mainConnection()
        return spaceType(connection, currentSpace(connection, identifier)) == 4
    }

    /// Держать зону высотой `height` на экране `screen`. Повторные вызовы
    /// с теми же параметрами ничего не делают.
    func reserve(on screen: NSScreen, height: CGFloat) {
        guard let setRect, let mainConnection else { return }
        guard let id = Self.displayID(of: screen), height > 0 else { return }
        guard let bounds = Self.cgBounds(of: id) else { return }

        // Система умеет сбрасывать нашу зону (Dock, смена приложения), поэтому
        // сверяемся с фактической высотой visibleFrame, а не только с кэшем.
        let actualVisible = Self.visibleHeight(of: id)
        if let reserved, reserved.display == id,
           abs(reserved.height - height) < 0.5,
           abs(reserved.visible - actualVisible) < 0.5 {
            return
        }

        // Прямоугольник задаётся в глобальных координатах CoreGraphics:
        // начало сверху, ось Y вниз, поэтому берём нижнюю полосу экрана.
        let rect = CGRect(
            x: bounds.minX,
            y: bounds.maxY - height,
            width: bounds.width,
            height: height
        )
        setRect(mainConnection(), id, 0, rect)
        reserved = (id, height, Self.visibleHeight(of: id))
    }

    /// Снять зону со всех экранов — на случай, если прошлый запуск оставил след.
    func clearAll() {
        guard let setRect, let mainConnection else { return }
        for screen in NSScreen.screens {
            guard let id = Self.displayID(of: screen),
                  let bounds = Self.cgBounds(of: id) else { continue }
            let empty = CGRect(x: bounds.minX, y: bounds.maxY, width: bounds.width, height: 0)
            setRect(mainConnection(), id, 0, empty)
        }
        reserved = nil
    }

    /// Снять резервацию.
    func release() {
        guard let setRect, let mainConnection, let current = reserved else { return }
        guard let bounds = Self.cgBounds(of: current.display) else { return }
        let empty = CGRect(x: bounds.minX, y: bounds.maxY, width: bounds.width, height: 0)
        setRect(mainConnection(), current.display, 0, empty)
        reserved = nil
    }

    // MARK: - Экран

    /// Экран, где сейчас работают: тот, на котором окно переднего приложения.
    /// Курсор не подходит — зона прыгала бы при каждом движении мыши,
    /// а `NSScreen.main` у панели без ключевого окна всегда один и тот же.
    static func activeScreen() -> NSScreen? {
        if let front = NSWorkspace.shared.frontmostApplication,
           let rect = windowBounds(of: front.processIdentifier) {
            let center = CGPoint(x: rect.midX, y: rect.midY)
            if let hit = NSScreen.screens.first(where: {
                guard let id = displayID(of: $0), let b = cgBounds(of: id) else { return false }
                return b.contains(center)
            }) {
                return hit
            }
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    /// Рамка самого большого окна процесса в координатах экрана.
    private static func windowBounds(of pid: pid_t) -> CGRect? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID)
                as? [[String: Any]] else { return nil }

        var best: CGRect?
        for entry in list {
            guard (entry[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (entry[kCGWindowLayer as String] as? Int) == 0,
                  let raw = entry[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: raw as CFDictionary)
            else { continue }
            if best == nil || rect.width * rect.height > best!.width * best!.height {
                best = rect
            }
        }
        return best
    }

    /// Высота рабочей области экрана прямо сейчас.
    private static func visibleHeight(of id: CGDirectDisplayID) -> CGFloat {
        NSScreen.screens.first { displayID(of: $0) == id }?.visibleFrame.height ?? 0
    }

    static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        return screen.deviceDescription[key] as? CGDirectDisplayID
    }

    private static func cgBounds(of id: CGDirectDisplayID) -> CGRect? {
        guard CGDisplayIsActive(id) != 0 else { return nil }
        return CGDisplayBounds(id)
    }
}
