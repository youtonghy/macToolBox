import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import ToolBoxCore

final class AnnotationRendererTests: XCTestCase {
    func testRenderPreservesBaseAndAppliesAnnotationsInZOrder() throws {
        let base = try makeImage(width: 40, height: 30, color: (255, 255, 255, 255))
        let red = AnnotationStyle(
            color: AnnotationColor(red: 1, green: 0, blue: 0, alpha: 1),
            lineWidth: 8,
            opacity: 1
        )
        let blue = AnnotationStyle(
            color: AnnotationColor(red: 0, green: 0, blue: 1, alpha: 1),
            lineWidth: 8,
            opacity: 1
        )
        let document = ScreenshotDocument(
            baseImage: CGImageScreenshotSource(image: base),
            annotations: [
                ScreenshotAnnotation(payload: .line(start: CGPoint(x: 5, y: 15), end: CGPoint(x: 35, y: 15)), style: red),
                ScreenshotAnnotation(payload: .line(start: CGPoint(x: 20, y: 5), end: CGPoint(x: 20, y: 25)), style: blue),
            ]
        )

        let image = try AnnotationRenderer().render(document: document)

        XCTAssertEqual(try pixel(in: image, x: 2, y: 2), RGBA(255, 255, 255, 255))
        XCTAssertEqual(try pixel(in: image, x: 10, y: 15), RGBA(255, 0, 0, 255))
        XCTAssertEqual(try pixel(in: image, x: 20, y: 15), RGBA(0, 0, 255, 255))
    }

    func testMosaicSamplesImmutableBaseInsteadOfEarlierAnnotations() throws {
        let base = try makeSplitImage(width: 20, height: 10)
        let green = AnnotationStyle(
            color: AnnotationColor(red: 0, green: 1, blue: 0, alpha: 1),
            lineWidth: 6,
            opacity: 1
        )
        let document = ScreenshotDocument(
            baseImage: CGImageScreenshotSource(image: base),
            annotations: [
                ScreenshotAnnotation(payload: .line(start: CGPoint(x: 0, y: 5), end: CGPoint(x: 19, y: 5)), style: green),
                ScreenshotAnnotation(payload: .mosaic(rect: CGRect(x: 0, y: 0, width: 20, height: 10), blockSize: 10), style: .default),
            ]
        )

        let image = try AnnotationRenderer().render(document: document)

        XCTAssertEqual(try pixel(in: image, x: 5, y: 5), RGBA(255, 0, 0, 255))
        XCTAssertEqual(try pixel(in: image, x: 15, y: 5), RGBA(0, 0, 255, 255))
    }

    func testBandRenderingKeepsMosaicGridContinuous() throws {
        let base = try makeSplitImage(width: 20, height: 20)
        let annotation = ScreenshotAnnotation(
            payload: .mosaic(rect: CGRect(x: 0, y: 0, width: 20, height: 20), blockSize: 6),
            style: .default
        )
        let document = ScreenshotDocument(baseImage: CGImageScreenshotSource(image: base), annotations: [annotation])
        let renderer = AnnotationRenderer(maximumBandBytes: 1_000)

        let top = try renderer.renderBand(document: document, pixelRect: CGRect(x: 0, y: 0, width: 20, height: 10))
        let bottom = try renderer.renderBand(document: document, pixelRect: CGRect(x: 0, y: 10, width: 20, height: 10))

        XCTAssertEqual(try pixel(in: top, x: 2, y: 8), try pixel(in: bottom, x: 2, y: 2))
    }

    func testBandRenderingOnlyRequestsVisibleMosaicBlocks() throws {
        let source = RecordingImageSource(width: 100, height: 10_000)
        let annotation = ScreenshotAnnotation(
            payload: .mosaic(rect: CGRect(x: 0, y: 0, width: 100, height: 10_000), blockSize: 10),
            style: .default
        )
        let document = ScreenshotDocument(baseImage: source, annotations: [annotation])

        _ = try AnnotationRenderer().renderBand(
            document: document,
            pixelRect: CGRect(x: 0, y: 5_000, width: 100, height: 100)
        )

        XCTAssertEqual(source.requestCount, 2)
    }

    func testPNGExporterWritesDimensionsAndAlpha() throws {
        let base = try makeImage(width: 37, height: 19, color: (10, 20, 30, 128))
        let document = ScreenshotDocument(baseImage: CGImageScreenshotSource(image: base))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("annotation-export-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }

        try ScreenshotPNGExporter(renderer: AnnotationRenderer(maximumBandBytes: 256)).export(document: document, to: url)

        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            return XCTFail("Could not read exported PNG")
        }
        XCTAssertEqual(image.width, 37)
        XCTAssertEqual(image.height, 19)
        XCTAssertNotEqual(image.alphaInfo, .none)
        assertRGBAEqual(try pixel(in: image, x: 0, y: 0), RGBA(10, 20, 30, 128), accuracy: 1)
    }

    func testPNGExporterPreservesAsymmetricImageOrientationAcrossBands() throws {
        let base = try makeQuadrantImage(width: 12, height: 10)
        let document = ScreenshotDocument(baseImage: CGImageScreenshotSource(image: base))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("annotation-orientation-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }

        try ScreenshotPNGExporter(renderer: AnnotationRenderer(maximumBandBytes: 12 * 4 * 3))
            .export(document: document, to: url)

        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let exported = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(try pixel(in: exported, x: 1, y: 1), RGBA(255, 0, 0, 255))
        XCTAssertEqual(try pixel(in: exported, x: 10, y: 1), RGBA(0, 255, 0, 255))
        XCTAssertEqual(try pixel(in: exported, x: 1, y: 8), RGBA(0, 0, 255, 255))
        XCTAssertEqual(try pixel(in: exported, x: 10, y: 8), RGBA(255, 255, 0, 255))
    }

    func testClipboardPublishesEquivalentPNGAndTIFFRepresentations() throws {
        let base = try makeQuadrantImage(width: 12, height: 10)
        let document = ScreenshotDocument(baseImage: CGImageScreenshotSource(image: base))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("annotation-clipboard-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        try ScreenshotPNGExporter().export(document: document, to: url)
        let png = try Data(contentsOf: url)
        let pasteboard = NSPasteboard(name: .init("ToolBoxTests.\(UUID().uuidString)"))
        defer { pasteboard.clearContents() }

        try ScreenshotClipboardWriter().write(png: png, to: pasteboard)

        let writtenPNG = try XCTUnwrap(pasteboard.data(forType: .png))
        let writtenTIFF = try XCTUnwrap(pasteboard.data(forType: .tiff))
        let pngImage = try XCTUnwrap(NSBitmapImageRep(data: writtenPNG)?.cgImage)
        let tiffImage = try XCTUnwrap(NSBitmapImageRep(data: writtenTIFF)?.cgImage)
        XCTAssertEqual(pngImage.width, 12)
        XCTAssertEqual(pngImage.height, 10)
        XCTAssertEqual(tiffImage.width, 12)
        XCTAssertEqual(tiffImage.height, 10)
        XCTAssertEqual(try pixel(in: pngImage, x: 1, y: 1), try pixel(in: tiffImage, x: 1, y: 1))
        XCTAssertEqual(try pixel(in: pngImage, x: 10, y: 8), try pixel(in: tiffImage, x: 10, y: 8))
    }

    func testClipboardEncodesTIFFOnlyWhenAReaderAsksForIt() throws {
        let png = try exportedQuadrantPNG()
        let pasteboard = NSPasteboard(name: .init("ToolBoxTests.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let encodeCount = Counter()
        let writer = ScreenshotClipboardWriter(tiffEncoder: { data in
            encodeCount.increment()
            return ScreenshotClipboardWriter.tiff(fromPNG: data)
        })

        try writer.write(png: png, to: pasteboard)

        XCTAssertEqual(encodeCount.value, 0, "TIFF must not be encoded eagerly")
        XCTAssertEqual(pasteboard.data(forType: .png), png)
        XCTAssertEqual(pasteboard.types?.first, .png, "PNG should be the preferred type")
        XCTAssertTrue(pasteboard.types?.contains(.tiff) ?? false)
        XCTAssertEqual(encodeCount.value, 0)

        XCTAssertNotNil(pasteboard.data(forType: .tiff))
        XCTAssertEqual(encodeCount.value, 1)
    }

    func testClipboardWriteReplacesPreviousContents() throws {
        let png = try exportedQuadrantPNG()
        let pasteboard = NSPasteboard(name: .init("ToolBoxTests.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("previous", forType: .string)

        try ScreenshotClipboardWriter().write(png: png, to: pasteboard)

        XCTAssertNil(pasteboard.string(forType: .string))
        XCTAssertEqual(pasteboard.pasteboardItems?.count, 1)
    }

    private func exportedQuadrantPNG() throws -> Data {
        let base = try makeQuadrantImage(width: 12, height: 10)
        let document = ScreenshotDocument(baseImage: CGImageScreenshotSource(image: base))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("annotation-clipboard-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        try ScreenshotPNGExporter().export(document: document, to: url)
        return try Data(contentsOf: url)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func increment() { lock.withLock { count += 1 } }
    }

    func testExporterRequestsNoSourceBandLargerThanConfiguredLimit() throws {
        let source = RecordingImageSource(width: 100, height: 60_000)
        let document = ScreenshotDocument(baseImage: source)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("annotation-tall-export-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }

        try ScreenshotPNGExporter(renderer: AnnotationRenderer(maximumBandBytes: 16 * 1_024 * 1_024))
            .export(document: document, to: url)

        XCTAssertLessThanOrEqual(source.maximumRequestedBytes, 16 * 1_024 * 1_024)
        XCTAssertGreaterThan(source.requestCount, 1)
    }

    func testExporterRejectsInvalidDimensionsAndConfiguredTotalCap() throws {
        let invalid = ScreenshotDocument(baseImage: InvalidSizeImageSource())
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("annotation-invalid-export-\(UUID().uuidString).png")
        XCTAssertThrowsError(try ScreenshotPNGExporter().export(document: invalid, to: url)) {
            XCTAssertEqual($0 as? AnnotationRenderError, .invalidDimensions)
        }

        let tooLarge = ScreenshotDocument(baseImage: RecordingImageSource(width: 100, height: 100))
        XCTAssertThrowsError(
            try ScreenshotPNGExporter(maximumExportBytes: 1_000).export(document: tooLarge, to: url)
        ) {
            XCTAssertEqual($0 as? AnnotationRenderError, .exportTooLarge)
        }
    }

    func testSourceExportBandsMatchWholeImageExportByteForByte() throws {
        // Build a real file-backed long screenshot: 2×6 with distinct row colors.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("source-export-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ScrollCaptureStripStore(
            initialImage: try gradientRows(width: 2, height: 4),
            rootDirectory: root
        )
        try store.append(try gradientRows(width: 2, height: 2, offset: 4))
        let recorder = RecordingDelegateSource(
            inner: try store.makeImageSource()
        )
        let directory = FileManager.default.temporaryDirectory
        let wholeURL = directory.appendingPathComponent("source-export-whole-\(UUID().uuidString).png")
        let bandedURL = directory.appendingPathComponent("source-export-banded-\(UUID().uuidString).png")
        defer {
            try? FileManager.default.removeItem(at: wholeURL)
            try? FileManager.default.removeItem(at: bandedURL)
        }

        // Baseline: the pre-banding implementation — one full-image copyPixels
        // handed straight to ImageIO.
        let whole = try recorder.innerCopyPixels(in: CGRect(origin: .zero, size: recorder.pixelSize))
        let wholeDestination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            wholeURL as CFURL, UTType.png.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(wholeDestination, whole, nil)
        XCTAssertTrue(CGImageDestinationFinalize(wholeDestination))

        // bytesPerRow = 8; bandMaximumBytes = 32 → 4-row bands → 2 bands.
        try ScreenshotPNGExporter(bandMaximumBytes: 32).export(source: recorder, to: bandedURL)

        XCTAssertEqual(recorder.requestCount, 2)
        XCTAssertLessThanOrEqual(recorder.maximumRequestedBytes, 32)

        let wholeImage = try XCTUnwrap(pngImage(at: wholeURL))
        let bandedImage = try XCTUnwrap(pngImage(at: bandedURL))
        XCTAssertEqual(bandedImage.width, wholeImage.width)
        XCTAssertEqual(bandedImage.height, wholeImage.height)
        for row in 0..<wholeImage.height {
            XCTAssertEqual(
                try pngRow(image: bandedImage, row: row),
                try pngRow(image: wholeImage, row: row),
                "banded export must be byte-equivalent to the whole-image export at row \(row)"
            )
        }
    }

    private func pngImage(at url: URL) throws -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private func pngRow(image: CGImage, row: Int) throws -> [UInt8] {
        let data = try XCTUnwrap(image.dataProvider?.data)
        let bytes = try XCTUnwrap(CFDataGetBytePtr(data))
        return Array(UnsafeBufferPointer(
            start: bytes + row * image.bytesPerRow,
            count: image.width * 4
        ))
    }

    private func gradientRows(width: Int, height: Int, offset: Int = 0) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        for row in 0..<height {
            let gray = CGFloat((offset + row) % 256) / 255
            context.setFillColor(red: gray, green: gray, blue: gray, alpha: 1)
            context.fill(CGRect(x: 0, y: row, width: width, height: 1))
        }
        return try XCTUnwrap(context.makeImage())
    }

    private func makeImage(
        width: Int,
        height: Int,
        color: (UInt8, UInt8, UInt8, UInt8)
    ) throws -> CGImage {
        let context = try makeContext(width: width, height: height)
        context.setFillColor(
            red: CGFloat(color.0) / 255,
            green: CGFloat(color.1) / 255,
            blue: CGFloat(color.2) / 255,
            alpha: CGFloat(color.3) / 255
        )
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else { throw TestError.image }
        return image
    }

    private func makeSplitImage(width: Int, height: Int) throws -> CGImage {
        let context = try makeContext(width: width, height: height)
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: width / 2, y: 0, width: width / 2, height: height))
        guard let image = context.makeImage() else { throw TestError.image }
        return image
    }

    private func makeQuadrantImage(width: Int, height: Int) throws -> CGImage {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for row in 0..<height {
            for column in 0..<width {
                let color: RGBA
                switch (row < height / 2, column < width / 2) {
                case (true, true): color = RGBA(255, 0, 0, 255)
                case (true, false): color = RGBA(0, 255, 0, 255)
                case (false, true): color = RGBA(0, 0, 255, 255)
                case (false, false): color = RGBA(255, 255, 0, 255)
                }
                let offset = (row * width + column) * 4
                bytes[offset] = color.red
                bytes[offset + 1] = color.green
                bytes[offset + 2] = color.blue
                bytes[offset + 3] = color.alpha
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        return try XCTUnwrap(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
    }

    private func makeContext(width: Int, height: Int) throws -> CGContext {
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw TestError.image
        }
        return context
    }

    private func pixel(in image: CGImage, x: Int, y: Int) throws -> RGBA {
        guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else {
            throw TestError.image
        }
        let offset = y * image.bytesPerRow + x * 4
        return RGBA(bytes[offset], bytes[offset + 1], bytes[offset + 2], bytes[offset + 3])
    }

    private struct RGBA: Equatable {
        let red: UInt8
        let green: UInt8
        let blue: UInt8
        let alpha: UInt8

        init(_ red: UInt8, _ green: UInt8, _ blue: UInt8, _ alpha: UInt8) {
            self.red = red
            self.green = green
            self.blue = blue
            self.alpha = alpha
        }
    }

    private func assertRGBAEqual(_ actual: RGBA, _ expected: RGBA, accuracy: UInt8) {
        XCTAssertLessThanOrEqual(abs(Int(actual.red) - Int(expected.red)), Int(accuracy))
        XCTAssertLessThanOrEqual(abs(Int(actual.green) - Int(expected.green)), Int(accuracy))
        XCTAssertLessThanOrEqual(abs(Int(actual.blue) - Int(expected.blue)), Int(accuracy))
        XCTAssertLessThanOrEqual(abs(Int(actual.alpha) - Int(expected.alpha)), Int(accuracy))
    }

    private enum TestError: Error { case image }
}

private final class RecordingImageSource: ScreenshotImageSource, @unchecked Sendable {
    let id = UUID()
    let pixelSize: CGSize
    private(set) var maximumRequestedBytes = 0
    private(set) var requestCount = 0

    init(width: Int, height: Int) {
        pixelSize = CGSize(width: width, height: height)
    }

    func copyPixels(in rect: CGRect) throws -> CGImage {
        let width = Int(rect.width)
        let height = Int(rect.height)
        requestCount += 1
        maximumRequestedBytes = max(maximumRequestedBytes, width * height * 4)
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let image = context.makeImage() else {
            throw AnnotationError.invalidGeometry
        }
        return image
    }
}

private final class InvalidSizeImageSource: ScreenshotImageSource {
    let id = UUID()
    let pixelSize = CGSize(width: CGFloat.infinity, height: 10)

    func copyPixels(in rect: CGRect) throws -> CGImage {
        throw AnnotationError.invalidGeometry
    }
}

/// Delegates to a real file-backed source while recording the size of every
/// `copyPixels` request, so banding tests can assert bounded reads.
private final class RecordingDelegateSource: ScreenshotImageSource, @unchecked Sendable {
    let id = UUID()
    let pixelSize: CGSize
    private(set) var maximumRequestedBytes = 0
    private(set) var requestCount = 0
    private let inner: ScreenshotImageSource

    init(inner: ScreenshotImageSource) {
        self.inner = inner
        pixelSize = inner.pixelSize
    }

    func copyPixels(in rect: CGRect) throws -> CGImage {
        requestCount += 1
        maximumRequestedBytes = max(maximumRequestedBytes, Int(rect.width) * Int(rect.height) * 4)
        return try inner.copyPixels(in: rect)
    }

    func innerCopyPixels(in rect: CGRect) throws -> CGImage {
        try inner.copyPixels(in: rect)
    }
}
