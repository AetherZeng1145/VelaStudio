import XCTest
@testable import VelaCore

final class TerminalScreenTests: XCTestCase {
    func testMultibyteSplitAcrossChunks() {
        let terminal = TerminalScreen(columns: 40, maxLines: 20)
        let bytes = Array("中文".utf8)
        terminal.feed(Data(bytes[0..<1]))
        terminal.feed(Data(bytes[1..<4]))
        terminal.feed(Data(bytes[4...]))
        XCTAssertEqual(terminal.snapshot(), "中文")
    }

    func testCarriageReturnAndLineFeedDoNotDoubleUp() {
        let terminal = TerminalScreen(columns: 40, maxLines: 20)
        terminal.feed(Data("a\r\nb\r\n".utf8))
        XCTAssertEqual(terminal.snapshot(), "a\nb")
    }

    func testEraseToEndOfLine() {
        let terminal = TerminalScreen(columns: 40, maxLines: 20)
        terminal.feed(Data("abcdef\r".utf8))
        terminal.feed(Data([0x1B]) + Data("[K".utf8))
        XCTAssertEqual(terminal.snapshot(), "")
    }

    func testANSIcolorIsIgnored() {
        let terminal = TerminalScreen(columns: 40, maxLines: 20)
        terminal.feed(Data("\u{1B}[32mok\u{1B}[0m".utf8))
        XCTAssertEqual(terminal.snapshot(), "ok")
    }

    func testBackspace() {
        let terminal = TerminalScreen(columns: 40, maxLines: 20)
        terminal.feed(Data("ab\u{08}c".utf8))
        XCTAssertEqual(terminal.snapshot(), "ac")
    }
}

final class DeviceIdentityTests: XCTestCase {
    func testParseFactoryProperties() {
        let text = """
        ro.factory.did=1000000010
        ro.factory.psn=00000/DEMO10P000001
        ro.factory.key=0000000000000000
        ro.factory.mac_bt=02:00:00:10:00:01
        ro.factory.sku=BHR08WICN
        """
        let identity = DeviceIdentity.parse(properties: text)
        XCTAssertEqual(identity.did, "1000000010")
        XCTAssertEqual(identity.mac, "02:00:00:10:00:01")
        XCTAssertTrue(identity.isBindable)
        XCTAssertTrue(identity.propertiesText().contains("ro.factory.key=0000000000000000"))
    }

    func testEmptyIdentityIsNotBindable() {
        XCTAssertFalse(DeviceIdentity().isBindable)
    }

    // MARK: activation bypass

    func testSkipBindingIsOnByDefault() {
        XCTAssertTrue(DeviceIdentity().skipBinding)
    }

    func testPropertiesCarrySetupWizardOverride() {
        let text = DeviceIdentity(did: "1000000010", mac: "02:00:00:10:00:01").propertiesText()
        XCTAssertTrue(text.contains("persist.setup_wizard=1\n"))
        XCTAssertTrue(text.contains("ro.factory.did=1000000010\n"))
        XCTAssertTrue(text.contains("ro.factory.mac_bt=02:00:00:10:00:01\n"))
    }

    func testDisablingSkipBindingWritesExplicitZero() {
        var identity = DeviceIdentity.demo
        identity.skipBinding = false
        // An omitted key would leave the previous value in kvdb, so the opt-out
        // is written explicitly.
        XCTAssertTrue(identity.propertiesText().contains("persist.setup_wizard=0"))
    }

    func testEmptyIdentityStillYieldsSeedableText() {
        let text = DeviceIdentity(skipBinding: true, keepAwake: false).propertiesText()
        XCTAssertEqual(text, "persist.setup_wizard=1\npersist.screen.dimmer_timeout=5000\n")
        XCTAssertFalse(text.contains("ro.factory."))
    }

    func testMergingFillsMissingFieldsOnly() {
        let partial = DeviceIdentity(did: "42", skipBinding: false)
        let merged = partial.merging(missingFrom: .demo)
        XCTAssertEqual(merged.did, "42")
        XCTAssertEqual(merged.mac, DeviceIdentity.demo.mac)
        XCTAssertFalse(merged.skipBinding, "explicit opt-out must survive the merge")
    }

    func testKeepAwakeWritesDimmerTimeout() {
        var identity = DeviceIdentity.demo
        XCTAssertTrue(identity.propertiesText()
            .contains("persist.screen.dimmer_timeout=\(DeviceIdentity.awakeTimeout)"))
        identity.keepAwake = false
        XCTAssertTrue(identity.propertiesText()
            .contains("persist.screen.dimmer_timeout=\(DeviceIdentity.defaultTimeout)"))
    }

    func testIdentityRoundTripKeepsKeepAwake() throws {
        var identity = DeviceIdentity.demo
        identity.keepAwake = false
        let decoded = try JSONDecoder().decode(DeviceIdentity.self, from: JSONEncoder().encode(identity))
        XCTAssertFalse(decoded.keepAwake)
        XCTAssertEqual(decoded, identity)
    }

    func testDemoIdentityIsSeedable() {
        let demo = DeviceIdentity.demo
        XCTAssertTrue(demo.isBindable)
        XCTAssertTrue(demo.skipBinding)
        let parsed = DeviceIdentity.parse(properties: demo.propertiesText())
        XCTAssertEqual(parsed.did, "1000000010")
        XCTAssertEqual(parsed.mac, "02:00:00:10:00:01")
        XCTAssertTrue(parsed.skipBinding)
    }

    func testParseHonoursExplicitOptOut() {
        let parsed = DeviceIdentity.parse(properties: "ro.factory.did=1\npersist.setup_wizard=0\n")
        XCTAssertFalse(parsed.skipBinding)
    }

    func testLegacyStoredIdentityDefaultsToSkipBinding() throws {
        let legacy = #"{"did":"1","psn":"p","key":"k","mac":"m","sku":"s"}"#
        let decoded = try JSONDecoder().decode(DeviceIdentity.self, from: Data(legacy.utf8))
        XCTAssertTrue(decoded.skipBinding)
        XCTAssertEqual(decoded.did, "1")
    }

    func testSeedFingerprintTracksContent() {
        let on = DeviceIdentity.demo.propertiesText()
        var off = DeviceIdentity.demo
        off.skipBinding = false
        XCTAssertEqual(SeedFingerprint.of(on), SeedFingerprint.of(on))
        XCTAssertNotEqual(SeedFingerprint.of(on), SeedFingerprint.of(off.propertiesText()))
        XCTAssertEqual(SeedFingerprint.of(on).count, 64)
    }

    func testIdentityRoundTripKeepsFlag() throws {
        var identity = DeviceIdentity.demo
        identity.skipBinding = false
        let decoded = try JSONDecoder().decode(DeviceIdentity.self, from: JSONEncoder().encode(identity))
        XCTAssertEqual(decoded, identity)
    }
}

final class FrameImageTests: XCTestCase {
    func testImageSurvivesSourceBufferDeallocation() {
        // Regression: the old implementation let the pixel buffer die while the
        // CGImage still referenced it, crashing on the next screen update.
        var images: [CGImage] = []
        for iteration in 0..<8 {
            var pixels = [UInt8](repeating: 0, count: 336 * 480 * 4)
            pixels[0] = UInt8(iteration)
            guard let image = FrameImage.make(width: 336, height: 480, pixels: pixels) else {
                return XCTFail("image creation failed")
            }
            images.append(image)
        }
        XCTAssertEqual(images.count, 8)
        XCTAssertEqual(images.last?.width, 336)
    }

    func testRejectsShortBuffer() {
        XCTAssertNil(FrameImage.make(width: 100, height: 100, pixels: [0, 1, 2]))
    }
}

final class RotationTests: XCTestCase {
    private func profile(rotation: String) -> DeviceProfile {
        let url = URL(fileURLWithPath: "/dev/null")
        return DeviceProfile(id: "t", displayName: "t", board: "p67cn", firmwareVersion: "0",
                             displaySize: CGSize(width: 336, height: 480),
                             hardwareConfig: url, kernel: url, resource: url, norSeed: url,
                             flashState: url, machineOptions: ["display-rotation": rotation])
    }

    func testPortraitKeepsSize() async {
        let instance = Instance(id: "t", profile: profile(rotation: "0"), directory: URL(fileURLWithPath: "/tmp"))
        let session = DeviceSession(instance: instance, engineURL: URL(fileURLWithPath: "/dev/null"))
        let size = await session.displaySize
        XCTAssertEqual(size.width, 336)
        XCTAssertEqual(size.height, 480)
    }

    func testNinetySwapsAxes() async {
        let instance = Instance(id: "t", profile: profile(rotation: "90"), directory: URL(fileURLWithPath: "/tmp"))
        let session = DeviceSession(instance: instance, engineURL: URL(fileURLWithPath: "/dev/null"))
        let size = await session.displaySize
        XCTAssertEqual(size.width, 480)
        XCTAssertEqual(size.height, 336)
    }
}
