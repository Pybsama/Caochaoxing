// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 Pybsama.

import Foundation
import CoreGraphics
import ImageIO

/// High-speed pure on-device slider captcha solver using exact branch-and-bound over
/// 4x4 separable max-pooled integer luminance gradients (`|gx| + |gy|`), aligned with Kotlin.
public enum ChaoxingCaptchaSolver {
    private static let tileSize = 4
    private static let peakExclusionRadius = 2
    private static let maxEdgeSamples = 2_048
    private static let maxSearchBudget = 12_000_000

    public static func estimateXPosition(shadeImageData: Data, cutoutImageData: Data) -> Int? {
        guard let shadeCG = decodeCGImage(from: shadeImageData),
              let cutoutCG = decodeCGImage(from: cutoutImageData) else {
            return nil
        }

        let bgW = shadeCG.width
        let bgH = shadeCG.height
        let cutW = cutoutCG.width
        let cutH = cutoutCG.height

        guard bgW > cutW, bgH >= cutH, cutW > 8, cutH > 8 else {
            return nil
        }

        guard let bgPixels = extractRGBA(from: shadeCG),
              let cutPixels = extractRGBA(from: cutoutCG) else {
            return nil
        }

        // 1. Extract cutout alpha boundary pixels (including 1px border on tightly-cropped pieces
        //    as long as the cutout actually contains transparent pixels).
        let cutCount = cutW * cutH
        var hasTransparent = false
        for i in 0..<cutCount {
            if cutPixels[i * 4 + 3] < 128 {
                hasTransparent = true
                break
            }
        }
        guard hasTransparent else { return nil }

        var sampleOffsets: [Int] = []
        sampleOffsets.reserveCapacity(min(maxEdgeSamples, (cutW + cutH) * 4))

        for y in 0..<cutH {
            let rowStart = y * cutW
            let bgRowStart = y * bgW
            let onVerticalEdge = (y == 0 || y == cutH - 1)
            for x in 0..<cutW {
                let idx = rowStart + x
                if cutPixels[idx * 4 + 3] < 128 { continue }
                let isBoundary = onVerticalEdge
                    || x == 0
                    || x == cutW - 1
                    || cutPixels[(idx - 1) * 4 + 3] < 128
                    || cutPixels[(idx + 1) * 4 + 3] < 128
                    || cutPixels[(idx - cutW) * 4 + 3] < 128
                    || cutPixels[(idx + cutW) * 4 + 3] < 128
                if isBoundary {
                    if sampleOffsets.count >= maxEdgeSamples { return nil }
                    sampleOffsets.append(bgRowStart + x)
                }
            }
        }

        let sampleCount = sampleOffsets.count
        guard sampleCount > 0 else { return nil }

        let minX = min(20, max(0, bgW - cutW - 1))
        let maxX = bgW - cutW
        let maxY = bgH - cutH

        let candidates = (maxX - minX + 1) * (maxY + 1)
        guard candidates <= maxSearchBudget / sampleCount else { return nil }

        // 2. Fixed-point integer luminance `(77*R + 150*G + 29*B) >> 8` and `|gx| + |gy|` (cached once per pixel).
        let totalBg = bgW * bgH
        var bgGray = [Int32](repeating: 0, count: totalBg)
        bgPixels.withUnsafeBufferPointer { px in
            for i in 0..<totalBg {
                let p = i * 4
                bgGray[i] = (77 * Int32(px[p]) + 150 * Int32(px[p + 1]) + 29 * Int32(px[p + 2])) >> 8
            }
        }

        var bgGrad = [Int32](repeating: 0, count: totalBg)
        bgGray.withUnsafeBufferPointer { gray in
            bgGrad.withUnsafeMutableBufferPointer { grad in
                for y in 1..<(bgH - 1) {
                    let rowOffset = y * bgW
                    for x in 1..<(bgW - 1) {
                        let idx = rowOffset + x
                        grad[idx] = abs(gray[idx + 1] - gray[idx - 1]) + abs(gray[idx + bgW] - gray[idx - bgW])
                    }
                }
            }
        }

        var bestScoreByX = [Int32](repeating: 0, count: maxX + 1)
        var bestScore: Int32 = -1
        var bestX = minX

        // Fast 1D path for full-height strips or tiny spans.
        if maxY < tileSize || (maxX - minX) < tileSize {
            let cancelled = bgGrad.withUnsafeBufferPointer { grad -> Bool in
                sampleOffsets.withUnsafeBufferPointer { offsets -> Bool in
                    for y0 in 0...maxY {
                        if Task.isCancelled { return true }
                        let yBase = y0 * bgW
                        for x0 in minX...maxX {
                            let base = yBase + x0
                            var score: Int32 = 0
                            for i in 0..<sampleCount {
                                score &+= grad[base + offsets[i]]
                            }
                            if score > bestScoreByX[x0] { bestScoreByX[x0] = score }
                            if score > bestScore {
                                bestScore = score
                                bestX = x0
                            }
                        }
                    }
                    return false
                }
            }
            if cancelled { return nil }
            return finalizePeak(bestScore: bestScore, bestX: bestX, minX: minX, maxX: maxX, bestScoreByX: bestScoreByX)
        }

        // 3. Separable 4x4 forward max-pooling for exact admissible tile upper bounds.
        var horizMax = [Int32](repeating: 0, count: totalBg)
        bgGrad.withUnsafeBufferPointer { grad in
            horizMax.withUnsafeMutableBufferPointer { hMax in
                for y in 0..<bgH {
                    let rowOffset = y * bgW
                    for x in 0..<bgW {
                        let endX = min(bgW - 1, x + tileSize - 1)
                        var m = grad[rowOffset + x]
                        if x + 1 <= endX {
                            for k in (x + 1)...endX {
                                let v = grad[rowOffset + k]
                                if v > m { m = v }
                            }
                        }
                        hMax[rowOffset + x] = m
                    }
                }
            }
        }

        var blockMax = [Int32](repeating: 0, count: totalBg)
        horizMax.withUnsafeBufferPointer { hMax in
            blockMax.withUnsafeMutableBufferPointer { bMax in
                for y in 0..<bgH {
                    let rowOffset = y * bgW
                    let endY = min(bgH - 1, y + tileSize - 1)
                    for x in 0..<bgW {
                        var m = hMax[rowOffset + x]
                        if y + 1 <= endY {
                            for k in (y + 1)...endY {
                                let v = hMax[k * bgW + x]
                                if v > m { m = v }
                            }
                        }
                        bMax[rowOffset + x] = m
                    }
                }
            }
        }

        let tilesX = ((maxX - minX) / tileSize) + 1
        let tilesY = (maxY / tileSize) + 1
        let tileCount = tilesX * tilesY
        var tilePacked = [UInt64](repeating: 0, count: tileCount)

        let cancelledCoarse = blockMax.withUnsafeBufferPointer { bMax -> Bool in
            sampleOffsets.withUnsafeBufferPointer { offsets -> Bool in
                var tIdx = 0
                for ty in 0..<tilesY {
                    if Task.isCancelled { return true }
                    let by = ty * tileSize
                    let yBase = by * bgW
                    for tx in 0..<tilesX {
                        let bx = minX + tx * tileSize
                        let base = yBase + bx
                        var ub: Int32 = 0
                        for i in 0..<sampleCount {
                            ub &+= bMax[base + offsets[i]]
                        }
                        tilePacked[tIdx] = (UInt64(UInt32(bitPattern: max(0, ub))) << 32) | UInt64(UInt32(tIdx))
                        tIdx += 1
                    }
                }
                return false
            }
        }
        if cancelledCoarse { return nil }

        tilePacked.sort()

        let cancelledFine = bgGrad.withUnsafeBufferPointer { grad -> Bool in
            sampleOffsets.withUnsafeBufferPointer { offsets -> Bool in
                for k in stride(from: tileCount - 1, through: 0, by: -1) {
                    if Task.isCancelled { return true }
                    let packed = tilePacked[k]
                    let ub = Int32(packed >> 32)
                    if ub <= 0 { break }
                    if bestScore > 0 && Int64(ub) * 101 < Int64(bestScore) * 100 {
                        break
                    }

                    let linearTile = Int(packed & 0xFFFF_FFFF)
                    let ty = linearTile / tilesX
                    let tx = linearTile - ty * tilesX
                    let by = ty * tileSize
                    let bx = minX + tx * tileSize
                    let endY = min(maxY, by + tileSize - 1)
                    let endX = min(maxX, bx + tileSize - 1)

                    if bestScore > 0 && ub <= bestScore
                        && abs(bx - bestX) <= peakExclusionRadius
                        && abs(endX - bestX) <= peakExclusionRadius {
                        continue
                    }

                    for y0 in by...endY {
                        let yBase = y0 * bgW
                        for x0 in bx...endX {
                            let base = yBase + x0
                            var score: Int32 = 0
                            for i in 0..<sampleCount {
                                score &+= grad[base + offsets[i]]
                            }
                            if score > bestScoreByX[x0] { bestScoreByX[x0] = score }
                            if score > bestScore {
                                bestScore = score
                                bestX = x0
                            }
                        }
                    }
                }
                return false
            }
        }
        if cancelledFine { return nil }

        return finalizePeak(bestScore: bestScore, bestX: bestX, minX: minX, maxX: maxX, bestScoreByX: bestScoreByX)
    }

    private static func finalizePeak(
        bestScore: Int32,
        bestX: Int,
        minX: Int,
        maxX: Int,
        bestScoreByX: [Int32]
    ) -> Int? {
        guard bestScore > 0 else { return nil }
        var alternative: Int32 = 0
        for x in minX...maxX where abs(x - bestX) > peakExclusionRadius {
            let candidate = bestScoreByX[x]
            if candidate > alternative { alternative = candidate }
        }
        guard Int64(bestScore) * 100 > Int64(alternative) * 101 else { return nil }
        return bestX
    }

    private static func decodeCGImage(from data: Data) -> CGImage? {
        guard data.count <= 10_000_000,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0, width <= 1_024, height <= 1_024,
              width <= 524_288 / height else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private static func extractRGBA(from image: CGImage) -> [UInt8]? {
        let width = image.width
        let height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixels
    }
}
