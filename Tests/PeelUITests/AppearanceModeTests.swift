import Foundation
import Testing
@testable import PeelUI

struct AppearanceModeTests {
    @Test func keyAndDefault() {
        #expect(AppearanceMode.key == "appearanceMode")
        #expect(AppearanceMode.defaultValue == .system)
        #expect(AppearanceMode.allCases == [.system, .light, .dark])
    }

    @Test func rawValueRoundTrip() {
        #expect(AppearanceMode.system.rawValue == "default")
        #expect(AppearanceMode.light.rawValue == "light")
        #expect(AppearanceMode.dark.rawValue == "dark")
        for mode in AppearanceMode.allCases {
            #expect(AppearanceMode.from(rawValue: mode.rawValue) == mode)
        }
    }

    @Test func unknownRawValueFallsBackToDefault() {
        #expect(AppearanceMode.from(rawValue: nil) == .system)
        #expect(AppearanceMode.from(rawValue: "") == .system)
        #expect(AppearanceMode.from(rawValue: "sepia") == .system)
    }

    @Test func resolvesAgainstSystemDarkState() {
        #expect(AppearanceMode.system.isDark(systemDark: false) == false)
        #expect(AppearanceMode.system.isDark(systemDark: true) == true)
        #expect(AppearanceMode.light.isDark(systemDark: false) == false)
        #expect(AppearanceMode.light.isDark(systemDark: true) == false)
        #expect(AppearanceMode.dark.isDark(systemDark: false) == true)
        #expect(AppearanceMode.dark.isDark(systemDark: true) == true)
    }
}
