import AppKit

/// Хранит и применяет настройки внешнего вида дока.
final class Preferences {

    static let shared = Preferences()

    private enum Key {
        static let iconSize = "docs.iconSize"
        static let spacing = "docs.spacing"
        static let runningDot = "docs.runningDot"
        static let hideSystemDock = "docs.hideSystemDock"
        static let panelOpacity = "docs.panelOpacity"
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
            // Ноль — допустимое значение (ползунок 0…20), поэтому отличаем
            // его от «настройка ещё не задана» через object(forKey:).
            guard defaults.object(forKey: Key.spacing) != nil else { return 5 }
            return CGFloat(min(max(defaults.double(forKey: Key.spacing), 0), 20))
        }
        set { defaults.set(Double(min(max(newValue, 0), 20)), forKey: Key.spacing) }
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

    /// Прозрачность подложки панели, 0…1. Ноль — подложки нет совсем:
    /// на экране остаются только иконки. Иконки и подписи не затрагиваются,
    /// гасится ровно фон. По умолчанию 1 — как было до появления настройки.
    var panelOpacity: CGFloat {
        get {
            if defaults.object(forKey: Key.panelOpacity) == nil { return 1 }
            return CGFloat(min(max(defaults.double(forKey: Key.panelOpacity), 0), 1))
        }
        set { defaults.set(Double(min(max(newValue, 0), 1)), forKey: Key.panelOpacity) }
    }

}
