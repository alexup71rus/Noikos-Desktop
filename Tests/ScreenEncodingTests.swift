import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import SuperGemDesktop

final class ScreenEncodingTests: XCTestCase {
    func testProfilesPreserveAspectRatioAndAvoidUpscaling() throws {
        let large = CGSize(width: 1440, height: 900)
        let request = try XCTUnwrap(ScreenSnapshot.pixelSize(points: large, scale: 2, purpose: .request))
        let automatic = try XCTUnwrap(ScreenSnapshot.pixelSize(points: large, scale: 2, purpose: .automatic))
        let local = try XCTUnwrap(ScreenSnapshot.pixelSize(points: large, scale: 2, purpose: .localRequest))
        XCTAssertEqual(local.width, 1440)
        XCTAssertEqual(local.height, 900)
        XCTAssertEqual(ScreenSnapshot.Purpose.localRequest.profile.jpegQuality, 0.95)
        XCTAssertEqual(request.width, 1920)
        XCTAssertEqual(request.height, 1200)
        XCTAssertEqual(automatic.width, 1280)
        XCTAssertEqual(automatic.height, 800)

        let small = try XCTUnwrap(ScreenSnapshot.pixelSize(points: CGSize(width: 240, height: 360),
                                                           scale: 2, purpose: .request))
        XCTAssertEqual(small.width, 480)
        XCTAssertEqual(small.height, 720)
    }

    func testEncodesAtRequestedDimensions() async throws {
        let image = try makeImage(width: 1600, height: 2000)
        let request = try await ScreenSnapshot.encode(image, purpose: .request)
        let automatic = try await ScreenSnapshot.encode(image, purpose: .automatic)
        try assertJPEG(request, width: 1536, height: 1920)
        try assertJPEG(automatic, width: 1024, height: 1280)
    }

    func testHigherQualityAlsoAppliesToSmallWindows() async throws {
        let image = try makeImage(width: 96, height: 96)
        let request = try await ScreenSnapshot.encode(image, purpose: .request)
        let automatic = try await ScreenSnapshot.encode(image, purpose: .automatic)
        try assertJPEG(request, width: 96, height: 96)
        try assertJPEG(automatic, width: 96, height: 96)
        XCTAssertGreaterThan(request.count, automatic.count)
    }

    func testDetailedLiveFrameFitsSocketAndKeepsQuality() async throws {
        // A non-compressible frame can exceed the Live envelope at full resolution.
        let width = 1920, height = 1080
        var state: UInt32 = 123
        var pixels = [UInt32]()
        pixels.reserveCapacity(width * height)
        for _ in 0..<(width * height) {
            state = state &* 1664525 &+ 1013904223
            pixels.append(state)
        }
        let bytes = pixels.withUnsafeBytes { Data($0) }
        let provider = try XCTUnwrap(CGDataProvider(data: bytes as CFData))
        let image = try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let result = try await ScreenSnapshot.encode(image, purpose: .live)
        XCTAssertEqual(ScreenSnapshot.Purpose.live.profile.jpegQuality, 0.95)
        XCTAssertLessThanOrEqual(result.count, ScreenCaptureDefaults.current.liveMaximumJPEGBytes)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(result as CFData, nil))
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertLessThan(decoded.width, width)
        XCTAssertGreaterThan(decoded.width, 500)
        XCTAssertEqual(Double(decoded.width) / Double(decoded.height), Double(width) / Double(height), accuracy: 0.01)
    }

    private func assertJPEG(_ data: Data, width: Int, height: Int, file: StaticString = #filePath, line: UInt = #line)
        throws {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil), file: file, line: line)
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.jpeg.identifier, file: file, line: line)
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil), file: file, line: line)
        XCTAssertEqual(image.width, width, file: file, line: line)
        XCTAssertEqual(image.height, height, file: file, line: line)
    }

    private func makeImage(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.95, green: 0.95, blue: 0.95, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(red: 0.1, green: 0.2, blue: 0.5, alpha: 1)
        for offset in stride(from: 0, to: width, by: 3) {
            context.fill(CGRect(x: offset, y: offset % 17, width: 1, height: height / 2))
        }
        return try XCTUnwrap(context.makeImage())
    }
}
