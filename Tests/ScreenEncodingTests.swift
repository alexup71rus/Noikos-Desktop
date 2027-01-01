import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import NoikosDesktop

final class ScreenEncodingTests: XCTestCase {
    func testProfilesPreserveAspectRatioAndAvoidUpscaling() throws {
        let large = CGSize(width: 1440, height: 900)
        let request = try XCTUnwrap(ScreenSnapshot.pixelSize(points: large, scale: 2, purpose: .request))
        let local = try XCTUnwrap(ScreenSnapshot.pixelSize(points: large, scale: 2, purpose: .localRequest))
        XCTAssertEqual(local.width, 1440)
        XCTAssertEqual(local.height, 900)
        XCTAssertEqual(ScreenSnapshot.Purpose.localRequest.profile.jpegQuality, 0.95)
        XCTAssertEqual(request.width, 1920)
        XCTAssertEqual(request.height, 1200)

        let small = try XCTUnwrap(ScreenSnapshot.pixelSize(points: CGSize(width: 240, height: 360),
                                                           scale: 2, purpose: .request))
        XCTAssertEqual(small.width, 480)
        XCTAssertEqual(small.height, 720)
    }

    func testEncodesAtRequestedDimensions() async throws {
        for (size, remoteSize, localSize) in [((1600, 2000), (1536, 1920), (1152, 1440)),
                                              ((96, 96), (96, 96), (96, 96))] {
            let image = try makeImage(width: size.0, height: size.1)
            let request = try await ScreenSnapshot.encode(image, purpose: .request)
            let local = try await ScreenSnapshot.encode(image, purpose: .localRequest)
            try assertJPEG(request, width: remoteSize.0, height: remoteSize.1)
            try assertJPEG(local, width: localSize.0, height: localSize.1)
        }
    }

    func testCommentUsesCompactJPEG() async throws {
        let image = try makeImage(width: 1600, height: 1000)
        let comment = try await ScreenSnapshot.encode(image, purpose: .comment)
        try assertJPEG(comment, width: 960, height: 600)
        XCTAssertLessThan(ScreenSnapshot.Purpose.comment.profile.jpegQuality,
                          ScreenSnapshot.Purpose.localRequest.profile.jpegQuality)
    }

    func testCommentSignatureIgnoresSmallChangesAndDetectsContentAndTargetChanges() throws {
        let original = try makeSignatureImage()
        let tinyChange = try makeSignatureImage(change: CGRect(x: 0, y: 0, width: 2, height: 2))
        let localChange = try makeSignatureImage(change: CGRect(x: 8, y: 6, width: 6, height: 4))
        let largeChange = try makeSignatureImage(change: CGRect(x: 0, y: 0, width: 20, height: 12))
        let target = ScreenFrameSignature.Target.display(1, frontWindow: 10)
        let baseline = try XCTUnwrap(ScreenFrameSignature(image: original, target: target))

        XCTAssertTrue(baseline.differs(from: nil))
        XCTAssertFalse(baseline.differs(from: baseline))
        XCTAssertFalse(try XCTUnwrap(ScreenFrameSignature(image: tinyChange, target: target)).differs(from: baseline))
        XCTAssertTrue(try XCTUnwrap(ScreenFrameSignature(image: localChange, target: target)).differs(from: baseline))
        XCTAssertTrue(try XCTUnwrap(ScreenFrameSignature(image: largeChange, target: target)).differs(from: baseline))

        for changedTarget in [ScreenFrameSignature.Target.display(2, frontWindow: 10),
                              .display(1, frontWindow: 11), .window(2, 10)] {
            let signature = try XCTUnwrap(ScreenFrameSignature(image: original, target: changedTarget))
            XCTAssertTrue(signature.differs(from: baseline))
        }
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

    private func makeSignatureImage(change: CGRect = .zero) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 64, height: 36, bitsPerComponent: 8,
                                             bytesPerRow: 64, space: CGColorSpaceCreateDeviceGray(),
                                             bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.setFillColor(gray: 0.2, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 36))
        context.setFillColor(gray: 0.8, alpha: 1)
        context.fill(change)
        return try XCTUnwrap(context.makeImage())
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
