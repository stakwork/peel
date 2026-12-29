import Foundation

/// Manual light/dark appearance preference: `system` follows the OS setting,
/// while `light` and `dark` override it. Kept per device in `UserDefaults`
/// through `@AppStorage`, like `VoiceModeSetting`.
public enum AppearanceMode: String, CaseIterable, Equatable, Sendable {
    case system = "default"
    case light = "light"
    case dark = "dark"

    public static let key = "appearanceMode"
    public static let defaultValue = AppearanceMode.system

    /// Parses a stored raw value, falling back to `defaultValue` for nil or unknown strings.
    public static func from(rawValue: String?) -> AppearanceMode {
        guard let rawValue, let mode = AppearanceMode(rawValue: rawValue) else {
            return defaultValue
        }
        return mode
    }

    /// Resolves whether dark mode is active given the OS's current dark-mode state.
    public func isDark(systemDark: Bool) -> Bool {
        switch self {
        case .system: systemDark
        case .light: false
        case .dark: true
        }
    }
}
