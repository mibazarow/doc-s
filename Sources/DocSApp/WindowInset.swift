import AppKit
import ApplicationServices

enum WindowInset {
    // AX has no universal "zoomed" flag. Only match the full work-area edges.
    static func correctedSize(window: CGRect, workArea: CGRect, bottom: CGFloat) -> CGSize? {
        guard abs(window.minX - workArea.minX) <= 3,
              abs(window.maxX - workArea.maxX) <= 3,
              abs(window.minY - workArea.minY) <= 3,
              window.maxY > bottom + 1,
              window.maxY <= workArea.maxY + 3,
              bottom - window.minY > 100 else { return nil }
        return CGSize(width: window.width, height: bottom - window.minY)
    }

    private static let appCacheLock = NSLock()
    private static var appCache: [pid_t: AXUIElement] = [:]

    private static func applicationElement(for pid: pid_t) -> AXUIElement {
        appCacheLock.lock()
        defer { appCacheLock.unlock() }
        if let cached = appCache[pid] { return cached }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        appCache[pid] = app
        return app
    }

    static func correct(areas: [(workArea: CGRect, bottom: CGFloat)]) {
        guard !areas.isEmpty,
              AXIsProcessTrusted(), CGEventSource.buttonState(.combinedSessionState, button: .left) == false,
              let visible = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return }
        var frames: [pid_t: [CGRect]] = [:]
        for entry in visible {
            guard entry[kCGWindowLayer as String] as? Int == 0,
                  let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  pid != getpid(),
                  let raw = entry[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: raw as CFDictionary) else { continue }
            frames[pid, default: []].append(rect)
        }
        // Чистим кэш AX-элементов от процессов, которых больше нет среди
        // видимых окон: pid может переиспользоваться системой.
        appCacheLock.lock()
        appCache = appCache.filter { frames[$0.key] != nil }
        appCacheLock.unlock()

        for (pid, visibleFrames) in frames {
            // Дешёвый префильтр по окнам CoreGraphics: Accessibility дёргаем
            // только для тех процессов, у которых есть окно, реально похожее
            // на развёрнутое под панель. Остальные пропускаем без AX-запросов.
            let couldNeedCorrection = areas.contains { area in
                visibleFrames.contains { frame in
                    correctedSize(window: frame, workArea: area.workArea, bottom: area.bottom) != nil
                }
            }
            guard couldNeedCorrection else { continue }

            let app = applicationElement(for: pid)
            guard let windows = value(app, kAXWindowsAttribute) as? [AXUIElement] else { continue }
            for window in windows {
                guard value(window, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
                      value(window, kAXMinimizedAttribute) as? Bool == false,
                      value(window, "AXFullScreen") as? Bool == false,
                      let position = value(window, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
                      let size = value(window, kAXSizeAttribute), CFGetTypeID(size) == AXValueGetTypeID() else { continue }
                var point = CGPoint.zero
                var dimensions = CGSize.zero
                guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
                      AXValueGetValue(size as! AXValue, .cgSize, &dimensions) else { continue }
                let rect = CGRect(origin: point, size: dimensions)
                guard visibleFrames.contains(where: { abs($0.minX - rect.minX) < 3 && abs($0.minY - rect.minY) < 3 && abs($0.width - rect.width) < 3 && abs($0.height - rect.height) < 3 }) else { continue }
                for area in areas {
                    guard var corrected = correctedSize(window: rect, workArea: area.workArea, bottom: area.bottom) else { continue }
                    var settable: DarwinBoolean = false
                    guard AXUIElementIsAttributeSettable(window, kAXSizeAttribute as CFString, &settable) == .success,
                          settable.boolValue, let newSize = AXValueCreate(.cgSize, &corrected) else { break }
                    // Fail closed on unsupported apps; never move, focus, or close a window.
                    AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, newSize)
                    break
                }
            }
        }
    }

    private static func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success else { return nil }
        return result
    }
}
