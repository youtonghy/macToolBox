import CoreGraphics
import Foundation

/// One premultiplied sRGB colour of a mosaic palette.
struct MosaicColor: Hashable, Sendable {
    var red: UInt8
    var green: UInt8
    var blue: UInt8
    var alpha: UInt8

    fileprivate func mixed(with other: MosaicColor, weight: Int) -> MosaicColor {
        func channel(_ lhs: UInt8, _ rhs: UInt8) -> UInt8 {
            UInt8((Int(lhs) * (255 - weight) + Int(rhs) * weight + 127) / 255)
        }
        return MosaicColor(
            red: channel(red, other.red),
            green: channel(green, other.green),
            blue: channel(blue, other.blue),
            alpha: channel(alpha, other.alpha)
        )
    }

    fileprivate var sortKey: (Int, UInt8, UInt8, UInt8, UInt8) {
        (299 * Int(red) + 587 * Int(green) + 114 * Int(blue), red, green, blue, alpha)
    }
}

/// Everything a mosaic is drawn from: a random seed plus the colours that occur
/// in the covered region. Neither records where a colour was or how often it
/// occurred, so the rendered blocks cannot be traced back to the pixels they hide.
struct MosaicFill: Equatable, Sendable {
    static let maximumPaletteCount = 8
    static let maximumSamplesPerAxis = 64

    let seed: UInt64
    let palette: [MosaicColor]

    init(seed: UInt64, palette: [MosaicColor]) throws {
        guard !palette.isEmpty else { throw AnnotationError.invalidGeometry }
        self.seed = seed
        self.palette = palette
    }

    /// Point-samples `rect` on a sparse grid and keeps only the set of colours
    /// found, thinned to an even spread from darkest to lightest.
    static func sample(
        source: ScreenshotImageSource,
        rect: CGRect,
        seed: UInt64 = .random(in: .min ... .max)
    ) throws -> MosaicFill {
        guard rect.origin.x.isFinite, rect.origin.y.isFinite, rect.width.isFinite, rect.height.isFinite else {
            throw AnnotationError.invalidGeometry
        }
        let region = rect.standardized.integral.intersection(CGRect(origin: .zero, size: source.pixelSize))
        guard !region.isNull, region.width >= 1, region.height >= 1 else {
            throw AnnotationError.invalidGeometry
        }
        let height = Int(region.height)
        let columns = min(maximumSamplesPerAxis, Int(region.width))
        let rows = min(maximumSamplesPerAxis, height)
        guard let context = CGContext(
            data: nil,
            width: columns,
            height: rows,
            bitsPerComponent: 8,
            bytesPerRow: columns * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw AnnotationRenderError.contextCreationFailed
        }
        // Nearest-neighbour keeps colours that really occur instead of averages,
        // which would encode how much ink each sampled cell holds.
        context.interpolationQuality = .none
        context.setBlendMode(.copy)
        for row in 0..<rows {
            // One-pixel strips keep the read small however tall the region is.
            let sampledRow = (2 * row + 1) * height / (2 * rows)
            let strip = CGRect(x: region.minX, y: region.minY + CGFloat(sampledRow), width: region.width, height: 1)
            context.draw(try source.copyPixels(in: strip), in: CGRect(x: 0, y: row, width: columns, height: 1))
        }
        guard let data = context.data else { throw AnnotationRenderError.contextCreationFailed }
        let bytes = UnsafeRawBufferPointer(start: data, count: columns * rows * 4)
        var colors = Set<MosaicColor>()
        for offset in stride(from: 0, to: bytes.count, by: 4) {
            colors.insert(MosaicColor(
                red: bytes[offset],
                green: bytes[offset + 1],
                blue: bytes[offset + 2],
                alpha: bytes[offset + 3]
            ))
        }
        let sorted = colors.sorted { $0.sortKey < $1.sortKey }
        guard sorted.count > maximumPaletteCount else { return try MosaicFill(seed: seed, palette: sorted) }
        let palette = (0..<maximumPaletteCount).map {
            sorted[$0 * (sorted.count - 1) / (maximumPaletteCount - 1)]
        }
        return try MosaicFill(seed: seed, palette: palette)
    }

    /// The colour of one block: a random blend of two random palette entries.
    /// Depends on the seed and block index only, so bands, the scaled preview
    /// and the export agree without sharing any state.
    func color(column: Int, row: Int) -> MosaicColor {
        let columnHash = Self.mix(seed &+ UInt64(truncatingIfNeeded: column) &* Self.increment)
        let first = Self.mix(columnHash &+ UInt64(truncatingIfNeeded: row) &* Self.increment)
        let second = Self.mix(first &+ Self.increment)
        let count = UInt64(palette.count)
        return palette[Int(first % count)].mixed(with: palette[Int(second % count)], weight: Int(first >> 56))
    }

    private static let increment: UInt64 = 0x9E37_79B9_7F4A_7C15

    /// SplitMix64 finalizer.
    private static func mix(_ value: UInt64) -> UInt64 {
        var z = value
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
