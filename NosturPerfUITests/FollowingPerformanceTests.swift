import XCTest

final class FollowingPerformanceTests: XCTestCase {
    @MainActor
    func testQuick() {
        let timing = XCTOSSignpostMetric(subsystem: "nostur.com.NosturPerf",
                                         category: "Navigation", name: "NextUnread")
        measureFollowing(arguments: ["-benchmarkQuick", "-benchmarkMixed", "-benchmarkUnread"],
                         timing: timing, expected: "Verified 48 imports", quick: true) { app in
            let counter = app.buttons["benchmark.unread"]
            counter.tap()
            XCTAssertTrue(counter.wait(for: \.label, toEqual: "1", timeout: 4))
            self.dragFeed(app, count: 4, velocity: 1400)
        }
    }

    @MainActor
    func testNextUnread() {
        let timing = XCTOSSignpostMetric(subsystem: "nostur.com.NosturPerf",
                                         category: "Navigation", name: "NextUnread")
        measureFollowing(arguments: ["-benchmarkUnread"], timing: timing, expected: "Verified 8 unread") { app in
            let counter = app.buttons["benchmark.unread"]
            for remaining in (12...19).reversed() {
                counter.tap()
                XCTAssertTrue(counter.wait(for: \.label, toEqual: String(remaining), timeout: 4),
                              "Expected \(remaining) unread after tapping, got \(counter.label)")
            }
        }
    }

    @MainActor
    func testFollowingDuringImports() {
        scroll(arguments: [])
    }

    @MainActor
    func testMediaDuringImports() {
        scroll(arguments: ["-benchmarkMedia"])
    }

    @MainActor
    func testMixedDuringImports() {
        scroll(arguments: ["-benchmarkMixed"])
    }

    @MainActor
    private func scroll(arguments: [String]) {
        measureFollowing(arguments: arguments, timing: XCTOSSignpostMetric.scrollingAndDecelerationMetric,
                         expected: "Verified 48 imports") { app in
            self.dragFeed(app, count: 8, velocity: 850)
        }
    }

    @MainActor
    private func dragFeed(_ app: XCUIApplication, count: Int, velocity: XCUIGestureVelocity) {
        let origin = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
        for _ in 0..<count {
            origin.press(forDuration: 0.05, thenDragTo: end, withVelocity: velocity, thenHoldForDuration: 0)
        }
    }

    @MainActor
    private func measureFollowing(arguments: [String], timing: XCTMetric, expected: String, quick: Bool = false,
                                  actions: @escaping (XCUIApplication) -> Void) {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = arguments
        let options = XCTMeasureOptions()
        options.iterationCount = quick ? 1 : 5
        options.invocationOptions = [.manuallyStart, .manuallyStop]
        var metrics: [XCTMetric] = [
            timing, XCTHitchMetric(application: app),
            XCTCPUMetric(application: app), XCTMemoryMetric(application: app)
        ]
        if quick { metrics.append(XCTOSSignpostMetric.scrollingAndDecelerationMetric) }
        measure(metrics: metrics, options: options) {
            app.launch()
            let status = app.buttons["benchmark.status"]
            XCTAssertTrue(status.wait(for: \.label, toEqual: "Ready", timeout: 30),
                          "Following setup failed: \(status.label)")
            let process = ProcessInfo.processInfo
            XCTAssertFalse(process.isLowPowerModeEnabled, "Disable Low Power Mode")
            XCTAssertEqual(process.thermalState, .nominal, "Let the phone cool and retry")
            startMeasuring()
            actions(app)
            stopMeasuring()
            status.tap()
            XCTAssertTrue(status.wait(for: \.label, toEqual: expected, timeout: 12),
                          "Invalid workload: \(status.label)")
            XCTAssertEqual(process.thermalState, .nominal, "Thermal state changed during test")
            app.terminate()
        }
    }
}
