import CoreGraphics
import XCTest
@testable import SimpleBrightness

final class CoalescingWriterTests: XCTestCase {
    /// Thread-safe log of the values the "hardware" received.
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Double] = []
        func append(_ value: Double) { lock.withLock { values.append(value) } }
        var all: [Double] { lock.withLock { values } }
    }

    func testOnlyTheLatestPendingValueIsWritten() {
        let log = Log()
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let writer = CoalescingWriter(minInterval: 0) { _, value in
            log.append(value)
            if value == 0.1 { started.signal(); release.wait() }
            return true
        }
        writer.submit(0.1, for: 1, generation: 1)
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
        for (index, value) in [0.2, 0.3, 0.4].enumerated() {
            writer.submit(value, for: 1, generation: index + 2)
        }
        release.signal()
        let done = expectation(description: "drained")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { done.fulfill() }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(log.all, [0.1, 0.4])
    }

    func testCancelPendingDropsQueuedWrites() {
        let log = Log()
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let writer = CoalescingWriter(minInterval: 0) { _, value in
            log.append(value)
            if value == 0.1 { started.signal(); release.wait() }
            return true
        }
        writer.submit(0.1, for: 1, generation: 1)
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
        writer.submit(0.9, for: 1, generation: 2)
        writer.cancelPending(for: 1)
        release.signal()
        let done = expectation(description: "drained")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { done.fulfill() }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(log.all, [0.1], "a write in progress completes; the queued one is dropped")
    }

    @MainActor
    func testFailureReportsItsGeneration() {
        let writer = CoalescingWriter(minInterval: 0) { _, _ in false }
        let reported = expectation(description: "failure")
        writer.onFailure = { display, generation in
            XCTAssertEqual(display, 7)
            XCTAssertEqual(generation, 42)
            reported.fulfill()
        }
        writer.submit(0.5, for: 7, generation: 42)
        wait(for: [reported], timeout: 2)
    }
}

final class KeyDecodingTests: XCTestCase {
    private func data1(key: Int, state: Int, repeat isRepeat: Bool = false) -> Int {
        (key << 16) | (state << 8) | (isRepeat ? 1 : 0)
    }

    func testBrightnessUpDown() {
        let up = BrightnessKeyTap.decode(data1: data1(key: 2, state: 0x0A))
        XCTAssertEqual(up.direction, .up)
        XCTAssertEqual(up.phase, .down)
        let down = BrightnessKeyTap.decode(data1: data1(key: 3, state: 0x0B))
        XCTAssertEqual(down.direction, .down)
        XCTAssertEqual(down.phase, .up)
    }

    func testRepeatFlag() {
        XCTAssertTrue(BrightnessKeyTap.decode(data1: data1(key: 2, state: 0x0A, repeat: true)).isRepeat)
    }

    func testOtherMediaKeysAreNotBrightness() {
        // NX_KEYTYPE_SOUND_UP = 0, NX_KEYTYPE_PLAY = 16: must be returned to macOS.
        XCTAssertNil(BrightnessKeyTap.decode(data1: data1(key: 0, state: 0x0A)).direction)
        XCTAssertNil(BrightnessKeyTap.decode(data1: data1(key: 16, state: 0x0A)).direction)
    }

    func testUnknownStateIsOther() {
        XCTAssertEqual(BrightnessKeyTap.decode(data1: data1(key: 2, state: 0x01)).phase, .other)
    }
}

final class MenuBarIconModeTests: XCTestCase {
    func testVisibility() {
        XCTAssertTrue(MenuBarIconMode.always.isVisible(hasExternalDisplay: false, revealed: false))
        XCTAssertFalse(MenuBarIconMode.externalDisplayOnly.isVisible(hasExternalDisplay: false, revealed: false))
        XCTAssertTrue(MenuBarIconMode.externalDisplayOnly.isVisible(hasExternalDisplay: true, revealed: false))
        XCTAssertTrue(MenuBarIconMode.externalDisplayOnly.isVisible(hasExternalDisplay: false, revealed: true))
        XCTAssertFalse(MenuBarIconMode.hidden.isVisible(hasExternalDisplay: true, revealed: false))
        XCTAssertTrue(MenuBarIconMode.hidden.isVisible(hasExternalDisplay: true, revealed: true))
    }
}

final class DDCProtocolTests: XCTestCase {
    func testGetVCPRequestChecksum() {
        // 0x6E ^ 0x51 ^ 0x82 ^ 0x01 ^ 0x10 = 0xAC (reference value used by DDC tools)
        XCTAssertEqual(DDCProtocol.getVCPRequest(0x10), [0x82, 0x01, 0x10, 0xAC])
    }

    func testSetVCPRequest() {
        let packet = DDCProtocol.setVCPRequest(0x10, value: 81)
        XCTAssertEqual(Array(packet.prefix(5)), [0x84, 0x03, 0x10, 0x00, 0x51])
        XCTAssertEqual(packet.last, packet.dropLast().reduce(0x6E ^ 0x51, ^))
    }

    func testParseReply() {
        // Reply captured from a Dell U2515H at 96 / 100.
        let reply: [UInt8] = [0x6E, 0x88, 0x02, 0x00, 0x10, 0x00, 0x00, 0x64, 0x00, 0x60, 0x00, 0x00]
        let parsed = DDCProtocol.parseVCPReply(reply, code: 0x10)
        XCTAssertEqual(parsed?.current, 96)
        XCTAssertEqual(parsed?.maximum, 100)
    }

    func testRejectsErrorsAndOtherCodes() {
        let unsupported: [UInt8] = [0x6E, 0x88, 0x02, 0x01, 0x10, 0x00, 0x00, 0x64, 0x00, 0x60, 0x00, 0x00]
        XCTAssertNil(DDCProtocol.parseVCPReply(unsupported, code: 0x10))
        let otherCode: [UInt8] = [0x6E, 0x88, 0x02, 0x00, 0x12, 0x00, 0x00, 0x64, 0x00, 0x60, 0x00, 0x00]
        XCTAssertNil(DDCProtocol.parseVCPReply(otherCode, code: 0x10))
        XCTAssertNil(DDCProtocol.parseVCPReply([UInt8](repeating: 0, count: 12), code: 0x10))
    }
}

@MainActor
final class SilentDisplayTests: XCTestCase {
    func testNoReconcileReadForDisplaysWithoutNotifications() {
        let rig = Rig()
        rig.backend.silent = [Rig.studio]
        rig.controller.setSyncEnabled(true, reference: nil)
        rig.controller.setBrightness(0.8, for: Rig.builtin)       // studio follows (one-way)
        XCTAssertEqual(rig.controller.value(of: Rig.studio), 0.8)
        rig.deliverEchoes()
        let readsBefore = rig.backend.reads
        rig.backend.hardware[Rig.studio] = 0.2                    // changed with its own buttons
        rig.scheduler.advance(by: 10)
        XCTAssertEqual(rig.backend.reads, readsBefore + 1, "only the built-in display is reconciled")
        XCTAssertEqual(rig.controller.value(of: Rig.studio), 0.8)
    }
}
