import XCTest
@testable import ModemCore

final class RecoveryTests: XCTestCase {
    final class Fixture {
        var device = USBDevice(registryID: 1, location: 2)
        let modem = VirtualModem()
        var attempts = 0
    }
    func engine(_ f: Fixture) throws -> ModemEngine {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        f.modem.usbMode = 1
        return try ModemEngine(directory: dir, discover: { [f.device] }, connect: { _ in ATSession(channel: f.modem) },
                               reenumerate: { _ in f.attempts += 1; return 1 })
    }
    func testFailedUSBReconnectCanRestartSameDeviceAndNeverResendsSMS() async throws {
        let f = Fixture(), engine = try engine(f)
        _ = await engine.poll()
        let ticket = try await engine.reconnectUSB(registryID: 1, allowFallback: true, stillOffline: { true })
        XCTAssertEqual(f.attempts, 1)
        f.device = USBDevice(registryID: 3, location: 2)
        f.modem.failReboot = true
        let result = try await engine.restartOfflineModem(registryID: 3, after: ticket, stillOffline: { true })
        XCTAssertTrue(result.contains("未确认"))
        _ = await engine.poll()
        XCTAssertEqual(f.modem.commands.filter { $0 == "AT+CFUN=1,1" }.count, 1)
        XCTAssertEqual(f.modem.payloads, 0)
        XCTAssertFalse(f.modem.commands.contains { $0.hasPrefix("AT+QCFG=\"usbnet\",") })
    }
    func testChangedIdentityLocationModeOrRecoveredLinkVetoesRestart() async throws {
        for scenario in 0..<5 {
            let f = Fixture(), engine = try engine(f)
            let ticket = try await engine.reconnectUSB(registryID: 1, allowFallback: true, stillOffline: { true })
            if scenario == 0 { f.modem.imei = String(repeating: "7", count: 15) }
            if scenario == 1 { f.device = USBDevice(registryID: 1, location: 3) }
            if scenario == 2 { f.modem.usbMode = 0 }
            if scenario == 3 { f.modem.firmware += "unknown" }
            do {
                _ = try await engine.restartOfflineModem(registryID: 1, after: ticket, stillOffline: { scenario != 4 })
                XCTFail("Must reject changed conditions")
            } catch {}
            XCTAssertFalse(f.modem.commands.contains("AT+CFUN=1,1"))
        }
    }
    func testSetupPreventsUSBRecovery() async throws {
        let f = Fixture(), engine = try engine(f)
        _ = try await engine.inspectDeviceSetup()
        do {
            _ = try await engine.reconnectUSB(registryID: 1, allowFallback: true, stillOffline: { true })
            XCTFail("Maintenance must be exclusive")
        } catch {}
        XCTAssertEqual(f.attempts, 0)
    }
}
