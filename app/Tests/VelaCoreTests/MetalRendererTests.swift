import XCTest
@testable import VelaCore

final class MetalRendererTests: XCTestCase {
    func testOffscreenRenderMatchesSourcePixels() throws {
        guard let renderer = try? MetalFrameRenderer() else {
            throw XCTSkip("Metal unavailable on this host")
        }
        let texture = try renderer.makeTexture(width: 2, height: 2)
        // BGRA: red, green, blue, white
        let pixels: [UInt8] = [0, 0, 255, 255,   0, 255, 0, 255,
                               255, 0, 0, 255,     255, 255, 255, 255]
        renderer.upload(pixels, to: texture)
        let out = try renderer.renderOffscreen(texture, width: 2, height: 2)
        XCTAssertEqual(out.count, 16)
        XCTAssertEqual(Array(out[0..<4]), [0, 0, 255, 255])
    }
}
