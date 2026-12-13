import Foundation
import Testing
@testable import MacBridgeCore

@Test func settingsTextParsesLines() {
    #expect(SettingsText.lines(" a \n\nb\n") == ["a", "b"])
}
