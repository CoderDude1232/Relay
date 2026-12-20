//
//  PDQHash.swift
//  Relay
//
//  Meta's PDQ perceptual hash (github.com/facebook/ThreatExchange, pdq/),
//  for the fingerprints sent with child-safety and terrorism reports. Unlike
//  SHA-256 and MD5, which match only the identical file, a resized,
//  recompressed or lightly edited copy of a photo hashes to within a small
//  Hamming distance (the relay treats 31 of 256 bits or fewer as a match).
//  Follows the reference implementation: luminance, two Jarosz box-filter
//  passes, 64×64 decimation, a 16×16 DCT, then one bit per coefficient
//  above the median. The photo is first scaled to at most 512 pixels on its
//  long side, which changes the hash very little and keeps it fast.
//

import CoreGraphics
import Foundation
import ImageIO

nonisolated enum PDQHash {
    /// Hashes below this quality (flat or nearly blank images) match too
    /// easily to mean anything; the reference recommends ignoring them.
    static let minimumQuality = 50

    /// The hash as 64 lowercase hex digits in the reference's order, and its
    /// quality (0–100), or nil if the data isn't an image.
    static func hash(imageData: Data) -> (hex: String, quality: Int)? {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 512,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return hash(image: image)
    }

    /// How much of each side the centre crops keep. Measured on photos
    /// cropped evenly around the edges: with crops on both the listed photo
    /// and the reported one, copies trimmed by up to about 15% a side land
    /// within the match distance (an 8% trim alone is ~95 bits away).
    static let cropScales: [Double] = [0.95, 0.9, 0.85, 0.8, 0.75, 0.7]

    /// The photo's hash and its centre crops' hashes (those of usable
    /// quality), or nil if it isn't an image or is near-blank.
    static func hashWithCrops(imageData: Data) -> (hex: String, crops: [String])? {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 512,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let full = hash(image: image), full.quality >= minimumQuality else { return nil }
        var crops: [String] = []
        for scale in cropScales {
            let w = Double(image.width) * scale, h = Double(image.height) * scale
            let rect = CGRect(x: (Double(image.width) - w) / 2, y: (Double(image.height) - h) / 2, width: w, height: h).integral
            guard let cropped = image.cropping(to: rect), let c = hash(image: cropped), c.quality >= minimumQuality else { continue }
            crops.append(c.hex)
        }
        return (full.hex, crops)
    }

    static func hash(image: CGImage) -> (hex: String, quality: Int)? {
        let width = image.width, height = image.height
        guard width > 0, height > 0 else { return nil }
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        var luma = [Float](repeating: 0, count: width * height)
        for i in 0..<(width * height) {
            luma[i] = 0.299 * Float(rgba[4 * i]) + 0.587 * Float(rgba[4 * i + 1]) + 0.114 * Float(rgba[4 * i + 2])
        }
        return hash(luma: luma, rows: height, cols: width)
    }

    static func hash(luma input: [Float], rows: Int, cols: Int) -> (hex: String, quality: Int) {
        var buffer = input
        var scratch = [Float](repeating: 0, count: rows * cols)
        let windowAlongRows = jaroszWindow(cols), windowAlongCols = jaroszWindow(rows)
        for _ in 0..<2 {
            for r in 0..<rows { box(buffer, &scratch, start: r * cols, count: cols, stride: 1, window: windowAlongRows) }
            for c in 0..<cols { box(scratch, &buffer, start: c, count: rows, stride: cols, window: windowAlongCols) }
        }

        var small = [Float](repeating: 0, count: 64 * 64)
        for i in 0..<64 {
            let ini = Int((Double(i) + 0.5) * Double(rows) / 64)
            for j in 0..<64 {
                let inj = Int((Double(j) + 0.5) * Double(cols) / 64)
                small[i * 64 + j] = buffer[ini * cols + inj]
            }
        }

        // Quality: how much detail survives the blur.
        var gradient = 0
        for i in 0..<63 {
            for j in 0..<64 { gradient += abs(Int((small[i * 64 + j] - small[(i + 1) * 64 + j]) * 100 / 255)) }
        }
        for i in 0..<64 {
            for j in 0..<63 { gradient += abs(Int((small[i * 64 + j] - small[i * 64 + j + 1]) * 100 / 255)) }
        }
        let quality = min(gradient / 90, 100)

        // B = D · A · Dᵀ, D the 16×64 DCT matrix without its DC row.
        var t = [Float](repeating: 0, count: 16 * 64)
        for i in 0..<16 {
            for j in 0..<64 {
                var sum: Float = 0
                for k in 0..<64 { sum += dct[i * 64 + k] * small[k * 64 + j] }
                t[i * 64 + j] = sum
            }
        }
        var b = [Float](repeating: 0, count: 256)
        for i in 0..<16 {
            for j in 0..<16 {
                var sum: Float = 0
                for k in 0..<64 { sum += t[i * 64 + k] * dct[j * 64 + k] }
                b[i * 16 + j] = sum
            }
        }
        let median = b.sorted()[127]
        var words = [UInt16](repeating: 0, count: 16)
        for k in 0..<256 where b[k] > median {
            words[k / 16] |= 1 << UInt16(k % 16)
        }
        let hex = words.reversed().map { String(format: "%04x", $0) }.joined()
        return (hex, quality)
    }

    /// Bits that differ between two hashes, or nil if either is malformed.
    static func distance(_ a: String, _ b: String) -> Int? {
        guard a.count == 64, b.count == 64 else { return nil }
        var total = 0
        var ia = a.startIndex, ib = b.startIndex
        while ia < a.endIndex {
            let na = a.index(ia, offsetBy: 16), nb = b.index(ib, offsetBy: 16)
            guard let x = UInt64(a[ia..<na], radix: 16), let y = UInt64(b[ib..<nb], radix: 16) else { return nil }
            total += (x ^ y).nonzeroBitCount
            ia = na; ib = nb
        }
        return total
    }

    private static let dct: [Float] = {
        var d = [Float](repeating: 0, count: 16 * 64)
        let scale = Float((2.0 / 64.0).squareRoot())
        for i in 0..<16 {
            for j in 0..<64 {
                d[i * 64 + j] = scale * Float(cos(Double.pi / 2 / 64 * Double(i + 1) * Double(2 * j + 1)))
            }
        }
        return d
    }()

    private static func jaroszWindow(_ dim: Int) -> Int { (dim + 2 * 64 - 1) / (2 * 64) }

    /// The reference's box1DFloat: a moving average over `window` samples,
    /// shortened at the ends.
    private static func box(_ input: [Float], _ output: inout [Float], start: Int, count: Int, stride: Int, window: Int) {
        let half = (window + 2) / 2
        let back = window - half, ahead = half - 1
        var prefix = [Float](repeating: 0, count: count + 1)
        for i in 0..<count { prefix[i + 1] = prefix[i] + input[start + i * stride] }
        for o in 0..<count {
            let lo = max(0, o - back), hi = min(count - 1, o + ahead)
            output[start + o * stride] = (prefix[hi + 1] - prefix[lo]) / Float(hi - lo + 1)
        }
    }
}
