import AppKit

/// Хранит и применяет настройки внешнего вида дока.
final class Preferences {

    static let shared = Preferences()

    private enum Key {
        static let iconSize = "docs.iconSize"
        static let spacing = "docs.spacing"
        static let runningDot = "docs.runningDot"
        static let hideSystemDock = "docs.hideSystemDock"
    }

    private let defaults = UserDefaults.standard

    var iconSize: CGFloat {
        get {
            let v = defaults.double(forKey: Key.iconSize)
            return v > 0 ? CGFloat(v) : 23
        }
        set { defaults.set(Double(newValue), forKey: Key.iconSize) }
    }

    var spacing: CGFloat {
        get {
            let v = defaults.double(forKey: Key.spacing)
            return v > 0 ? CGFloat(v) : 5
        }
        set { defaults.set(Double(newValue), forKey: Key.spacing) }
    }

    var runningDot: Bool {
        get {
            if defaults.object(forKey: Key.runningDot) == nil { return true }
            return defaults.bool(forKey: Key.runningDot)
        }
        set { defaults.set(newValue, forKey: Key.runningDot) }
    }

    /// Скрывать системный Dock, пока работает Doc-S. По умолчанию да:
    /// две панели внизу одновременно не нужны.
    var hideSystemDock: Bool {
        get {
            if defaults.object(forKey: Key.hideSystemDock) == nil { return true }
            return defaults.bool(forKey: Key.hideSystemDock)
        }
        set { defaults.set(newValue, forKey: Key.hideSystemDock) }
    }

}
