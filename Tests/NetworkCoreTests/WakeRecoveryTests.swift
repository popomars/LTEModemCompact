import XCTest
@testable import NetworkCore

final class WakeRecoveryTests: XCTestCase {
    func link(_ state: ModemLinkState, id: UInt64 = 1) -> WakeLink {
        WakeLink(port: ModemPort(registryID: id, name: "en7"), state: state)
    }

    func testRecordedSleepTraceAndOneShotRecovery() throws {
        let down = link(.inactive)
        var plan = try XCTUnwrap(WakeRecovery(beforeSleep: link(.ready)))
        XCTAssertEqual(plan.observe(link(.ready), elapsed: 0, busy: false), .wait)
        for second in stride(from: 2, to: 12, by: 2) {
            XCTAssertEqual(plan.observe(down, elapsed: Double(second), busy: false), .wait)
        }
        XCTAssertEqual(plan.observe(down, elapsed: 12, busy: false), .reconnect(down.port))
        XCTAssertEqual(plan.observe(down, elapsed: 14, busy: false), .stop)
        var fallback = RestartFallback()
        XCTAssertEqual(fallback.observe(nil, elapsed: 0, busy: false), .wait)
        let new = link(.inactive, id: 2)
        XCTAssertEqual(fallback.observe(new, elapsed: 8, busy: false), .wait)
        XCTAssertEqual(fallback.observe(new, elapsed: 18, busy: false), .wait)
        XCTAssertEqual(fallback.observe(new, elapsed: 20, busy: false), .restart(new.port))
        XCTAssertEqual(fallback.observe(new, elapsed: 22, busy: false), .stop)
    }

    func testNoRecoveryForUnknownStateChangedDeviceOrBusySession() throws {
        XCTAssertNil(WakeRecovery(beforeSleep: nil))
        XCTAssertNil(WakeRecovery(beforeSleep: link(.inactive)))
        XCTAssertEqual(WakeLink.classify(active: nil, hasAddress: false), .unknown)
        for (state, busy) in [(link(.inactive, id: 2), false), (link(.ready), false), (link(.inactive), true)] {
            var plan = try XCTUnwrap(WakeRecovery(beforeSleep: link(.ready)))
            _ = plan.observe(link(.inactive), elapsed: 0, busy: false)
            XCTAssertEqual(plan.observe(state, elapsed: 12, busy: busy), .stop)
            XCTAssertEqual(plan.observe(link(.inactive), elapsed: 18, busy: false), .stop)
        }
    }

    func testMissingSamplesRestartGraceAndDHCPPreventsReboot() throws {
        var plan = try XCTUnwrap(WakeRecovery(beforeSleep: link(.ready)))
        _ = plan.observe(link(.inactive), elapsed: 0, busy: false)
        _ = plan.observe(nil, elapsed: 10, busy: false)
        XCTAssertEqual(plan.observe(link(.inactive), elapsed: 12, busy: false), .wait)
        XCTAssertEqual(plan.observe(link(.addressing), elapsed: 18, busy: false), .wait)
        XCTAssertEqual(plan.observe(link(.ready), elapsed: 24, busy: false), .stop)
        for state in [ModemLinkState.ready, .addressing] {
            var fallback = RestartFallback()
            _ = fallback.observe(link(.inactive), elapsed: 0, busy: false)
            XCTAssertEqual(fallback.observe(link(state), elapsed: 20, busy: false), .stop)
            XCTAssertEqual(fallback.observe(link(.inactive), elapsed: 32, busy: false), .stop)
        }
    }

    func testDeadlineAndBusyCancelRestart() {
        for busy in [true, false] {
            var fallback = RestartFallback()
            _ = fallback.observe(link(.inactive), elapsed: 0, busy: false)
            XCTAssertEqual(fallback.observe(link(.inactive), elapsed: busy ? 22 : 46, busy: busy), .stop)
        }
    }
}
