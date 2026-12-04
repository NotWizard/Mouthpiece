import AppKit
import XCTest
@testable import Mouthpiece

final class ControlPanelActivationTests: XCTestCase {
    @MainActor
    func testColdStartReappliesPolicyWhenVisibleWindowRegisters() {
        let application = NSApplication.shared
        let previousPolicy = application.activationPolicy()
        ControlPanelWindowAccess.updateDockPreference(false)
        XCTAssertEqual(application.activationPolicy(), .accessory)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 32, height: 32),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        defer {
            window.close()
            ControlPanelWindowAccess.updateDockPreference(true)
            application.setActivationPolicy(previousPolicy)
        }
        window.orderFrontRegardless()
        XCTAssertTrue(window.isVisible)
        ControlPanelWindowAccess.register(window)
        XCTAssertEqual(application.activationPolicy(), .regular)
    }

    func testReopenPromotesAccessoryBeforeWindowIsCreatedAndCloseRestoresIt() {
        var state = ControlPanelActivationState(showInDock: false)
        XCTAssertEqual(state.policy(panelIsVisible: false), .accessory)
        state.isPresenting = true
        XCTAssertEqual(state.policy(panelIsVisible: false), .regular)
        state.isPresenting = false
        XCTAssertEqual(state.policy(panelIsVisible: true), .regular)
        XCTAssertEqual(state.policy(panelIsVisible: false), .accessory)
    }

    func testTogglingDockPreferenceDoesNotDemoteVisibleOrOpeningDashboard() {
        var state = ControlPanelActivationState()
        XCTAssertEqual(state.policy(panelIsVisible: false), .regular)
        state.showInDock = false
        XCTAssertEqual(state.policy(panelIsVisible: true), .regular)
        XCTAssertEqual(state.policy(panelIsVisible: false), .accessory)
        state.isPresenting = true
        XCTAssertEqual(state.policy(panelIsVisible: false), .regular)
        state.isPresenting = false
        state.showInDock = true
        XCTAssertEqual(state.policy(panelIsVisible: false), .regular)
    }
}
