import XCTest
@testable import Nostur

final class WebPPlaybackTests: XCTestCase {
    func testVariableDelaysStayInSyncAcrossLoops() {
        // 140 ms opening frame followed by nineteen 70 ms frames.
        let delays = [0.14] + Array(repeating: 0.07, count: 19)
        for rate in [24, 30, 60, 120] {
            var clock = WebPPlaybackClock(durations: delays)
            for tick in 0...(rate * 36) {
                let ms = (tick * 1000 / rate) % 1470
                let expected = ms < 140 ? 0 : 1 + (ms - 140) / 70
                XCTAssertEqual(clock.advance(to: 500 + Double(tick) / Double(rate)), expected)
            }
        }
    }

    func testDelayedCallbacksCatchUpButPauseFreezesPlayback() {
        var clock = WebPPlaybackClock(durations: [0.10, 0.05, 0.05])
        XCTAssertEqual(clock.advance(to: 1), 0)
        XCTAssertEqual(clock.advance(to: 1.57), 2)
        clock.pause()
        XCTAssertEqual(clock.advance(to: 8.08), 2)
        XCTAssertEqual(clock.advance(to: 8.11), 0)
    }
}
