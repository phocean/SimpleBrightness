import Foundation

/// Persisted preferences. Brightness values themselves are never stored:
/// the displays keep their own, so nothing is re-applied at launch.
enum Preferences {
    private static let syncKey = "syncEnabled"

    static var isSyncEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: syncKey) }   // false by default
        set { UserDefaults.standard.set(newValue, forKey: syncKey) }
    }

    /// 0.1.0 stored one offset for every external display: it is the starting value
    /// of any display that has no offset of its own yet.
    private static let legacyOffsetKey = "syncOffset"
    private static let offsetsKey = "syncOffsets"

    /// Offset of one external display, keyed by its stable identity
    /// (`DisplayInfo.persistentKey`), 0 by default.
    static func syncOffset(forKey key: String) -> Double {
        let saved = UserDefaults.standard.dictionary(forKey: offsetsKey)?[key] as? Double
        let value = saved ?? UserDefaults.standard.double(forKey: legacyOffsetKey)
        return value.isFinite ? value : 0   // a hand-edited NaN must not disable sync
    }

    static func setSyncOffset(_ offset: Double, forKey key: String) {
        var all = UserDefaults.standard.dictionary(forKey: offsetsKey) ?? [:]
        all[key] = offset
        UserDefaults.standard.set(all, forKey: offsetsKey)
    }

    private static let iconModeKey = "menuBarIconMode"

    static var menuBarIconMode: MenuBarIconMode {
        get { UserDefaults.standard.string(forKey: iconModeKey).flatMap(MenuBarIconMode.init(rawValue:)) ?? .always }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: iconModeKey) }
    }
}
