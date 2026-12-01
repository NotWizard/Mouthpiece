import AppKit
import XCTest
@testable import Mouthpiece

@MainActor
final class UICapsuleIconTests: XCTestCase {
    func testTargetUpdatesImmediatelyAndRejectsPreviousTargetsLateIcon() {
        let loader = ControlledCapsuleIconLoader()
        let model = CapsuleViewModel(iconResolver: { _ in nil }, iconLoader: loader)
        let previous = CapsuleApplicationIcon(image: NSImage(size: NSSize(width: 16, height: 16)))
        let current = CapsuleApplicationIcon(image: NSImage(size: NSSize(width: 32, height: 32)))

        model.setTarget(processIdentifier: 1, applicationName: "First editor")
        XCTAssertEqual(model.targetApplicationName, "First editor")
        XCTAssertNil(model.targetApplicationIcon)
        model.setTarget(processIdentifier: 2, applicationName: "Second editor")
        XCTAssertEqual(model.targetApplicationName, "Second editor")
        XCTAssertNil(model.targetApplicationIcon)

        loader.completions[1](current)
        XCTAssertTrue(model.targetApplicationIcon === current.image)
        loader.completions[0](previous)
        XCTAssertTrue(model.targetApplicationIcon === current.image, "Late first-target icon must not overwrite the current target")

        model.setTarget(processIdentifier: nil, applicationName: nil)
        XCTAssertNil(model.targetApplicationIcon)
        loader.completions[1](current)
        XCTAssertNil(model.targetApplicationIcon, "Clearing the target also revokes pending results")
    }

    func testExpiredIconIsIgnoredWithoutDelayingTargetIdentity() {
        let loader = ControlledCapsuleIconLoader()
        let model = CapsuleViewModel(iconResolver: { _ in nil }, iconLoader: loader, iconTimeout: .zero)
        model.setTarget(processIdentifier: 1, applicationName: "Editor")
        XCTAssertEqual(model.targetApplicationName, "Editor")
        loader.completions[0](CapsuleApplicationIcon(image: NSImage(size: NSSize(width: 16, height: 16))))
        XCTAssertNil(model.targetApplicationIcon)
    }

    func testBlockedResolversRunOffMainThreadAndHaveNoUnboundedQueue() async {
        let loader = CapsuleIconLoader(maxConcurrent: 2)
        let started = expectation(description: "Only two resolvers start")
        started.expectedFulfillmentCount = 2
        started.assertForOverFulfill = true
        let completed = expectation(description: "Only two accepted requests complete")
        completed.expectedFulfillmentCount = 2
        completed.assertForOverFulfill = true
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); release.signal() }

        for pid in 1...20 {
            loader.load(pid_t(pid), resolver: { _ in
                XCTAssertFalse(Thread.isMainThread)
                started.fulfill()
                _ = release.wait(timeout: .now() + 3)
                return nil
            }, completion: { _ in completed.fulfill() })
        }
        await fulfillment(of: [started], timeout: 1)
        // While both workers remain blocked, the MainActor can still run.
        let model = CapsuleViewModel(iconResolver: { _ in nil }, iconLoader: loader)
        model.setTarget(processIdentifier: 99, applicationName: "Still responsive")
        XCTAssertEqual(model.targetApplicationName, "Still responsive")
        XCTAssertNil(model.targetApplicationIcon)
        release.signal()
        release.signal()
        await fulfillment(of: [completed], timeout: 1)

        let resumed = expectation(description: "Returned workers release their slots")
        loader.load(100, resolver: { _ in nil }, completion: { _ in resumed.fulfill() })
        await fulfillment(of: [resumed], timeout: 1)
    }
}

@MainActor
private final class ControlledCapsuleIconLoader: CapsuleIconLoader {
    var completions: [@MainActor @Sendable (CapsuleApplicationIcon?) -> Void] = []

    override func load(_ processIdentifier: pid_t, resolver: @escaping Resolver,
                       completion: @escaping @MainActor @Sendable (CapsuleApplicationIcon?) -> Void) {
        completions.append(completion)
    }
}
