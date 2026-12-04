// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 Pybsama.

package com.caochaoxing.core.crypto

import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/**
 * Pure JVM representation of a decoded ARGB pixel buffer (`0xAARRGGBB` per pixel).
 *
 * Enforces structural buffer invariants while leaving solver dimension/budget limits to
 * [ChaoxingCaptchaSolver.estimateXPosition] so oversized challenges degrade cleanly to `null`.
 */
data class PixelImage(
    val width: Int,
    val height: Int,
    val argbPixels: IntArray,
) {
    init {
        require(width > 0 && height > 0) {
            "Image dimensions must be positive, got ${width}x$height"
        }
        require(argbPixels.size.toLong() == width.toLong() * height.toLong()) {
            "argbPixels.size (${argbPixels.size}) must equal width * height (${width.toLong() * height.toLong()})"
        }
    }

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is PixelImage) return false
        return width == other.width &&
            height == other.height &&
            argbPixels.contentEquals(other.argbPixels)
    }

    override fun hashCode(): Int {
        var result = width
        result = 31 * result + height
        result = 31 * result + argbPixels.contentHashCode()
        return result
    }

    companion object {
        const val MAX_DIMENSION: Int = 1_024
        const val MAX_PIXELS: Int = 524_288
    }
}

/**
 * High-speed pure on-device slider captcha solver using exact branch-and-bound over
 * 4x4 separable max-pooled integer luminance gradients (`|gx| + |gy|`), aligned with Swift.
 */
object ChaoxingCaptchaSolver {
    private const val MIN_CUTOUT_DIMENSION = 8
    private const val MIN_SCAN_X = 20
    private const val ALPHA_THRESHOLD = 128
    private const val MAX_EDGE_SAMPLES = 2_048
    private const val MAX_SEARCH_BUDGET = 12_000_000L
    private const val PEAK_EXCLUSION_RADIUS = 2
    private const val TILE_SIZE = 4

    /**
     * Estimates the horizontal `xPosition` of [cutout] within [shade], or returns `null`
     * when the inputs are malformed, exceed the search budget, or lack a distinct peak.
     */
    fun estimateXPosition(shade: PixelImage, cutout: PixelImage): Int? {
        val bgW = shade.width
        val bgH = shade.height
        val cutW = cutout.width
        val cutH = cutout.height

        if (bgW <= cutW ||
            bgH < cutH ||
            cutW <= MIN_CUTOUT_DIMENSION ||
            cutH <= MIN_CUTOUT_DIMENSION ||
            bgW > PixelImage.MAX_DIMENSION ||
            bgH > PixelImage.MAX_DIMENSION ||
            bgW > PixelImage.MAX_PIXELS / bgH ||
            cutW > PixelImage.MAX_DIMENSION ||
            cutH > PixelImage.MAX_DIMENSION ||
            cutW > PixelImage.MAX_PIXELS / cutH
        ) {
            return null
        }

        // 1. Extract cutout alpha boundary pixels (including 1px border on tightly-cropped pieces
        //    as long as the cutout actually contains transparent pixels).
        val cutPixels = cutout.argbPixels
        var hasTransparent = false
        for (px in cutPixels) {
            if (((px ushr 24) and 0xFF) < ALPHA_THRESHOLD) {
                hasTransparent = true
                break
            }
        }
        if (!hasTransparent) {
            return null
        }

        val sampleOffsets = IntArray(MAX_EDGE_SAMPLES)
        var sampleCount = 0

        for (y in 0 until cutH) {
            val rowOffset = y * cutW
            val bgRowOffset = y * bgW
            val onVerticalEdge = (y == 0 || y == cutH - 1)
            for (x in 0 until cutW) {
                val idx = rowOffset + x
                if (((cutPixels[idx] ushr 24) and 0xFF) < ALPHA_THRESHOLD) continue

                val isBoundary = onVerticalEdge ||
                    x == 0 ||
                    x == cutW - 1 ||
                    ((cutPixels[idx - 1] ushr 24) and 0xFF) < ALPHA_THRESHOLD ||
                    ((cutPixels[idx + 1] ushr 24) and 0xFF) < ALPHA_THRESHOLD ||
                    ((cutPixels[idx - cutW] ushr 24) and 0xFF) < ALPHA_THRESHOLD ||
                    ((cutPixels[idx + cutW] ushr 24) and 0xFF) < ALPHA_THRESHOLD

                if (isBoundary) {
                    if (sampleCount >= MAX_EDGE_SAMPLES) {
                        return null
                    }
                    sampleOffsets[sampleCount] = bgRowOffset + x
                    sampleCount++
                }
            }
        }

        if (sampleCount == 0) {
            return null
        }

        val minX = min(MIN_SCAN_X, max(0, bgW - cutW - 1))
        val maxX = bgW - cutW
        val maxY = bgH - cutH

        val candidates = (maxX - minX + 1L) * (maxY + 1L)
        if (candidates > MAX_SEARCH_BUDGET / sampleCount) {
            return null
        }

        // 2. Fixed-point integer background luminance (77*R + 150*G + 29*B) >> 8 and |gx| + |gy|.
        val bgPixels = shade.argbPixels
        val totalBg = bgW * bgH
        val bgGray = IntArray(totalBg)
        for (i in 0 until totalBg) {
            val px = bgPixels[i]
            val r = (px ushr 16) and 0xFF
            val g = (px ushr 8) and 0xFF
            val b = px and 0xFF
            bgGray[i] = (77 * r + 150 * g + 29 * b) ushr 8
        }

        val bgGrad = IntArray(totalBg)
        for (y in 1 until (bgH - 1)) {
            val rowOffset = y * bgW
            for (x in 1 until (bgW - 1)) {
                val idx = rowOffset + x
                bgGrad[idx] = abs(bgGray[idx + 1] - bgGray[idx - 1]) +
                    abs(bgGray[idx + bgW] - bgGray[idx - bgW])
            }
        }

        val bestScoreByX = IntArray(maxX + 1)
        var bestScore = -1
        var bestX = minX

        // Fast 1D path when cutout height nearly equals background height (e.g. full-height strips).
        if (maxY < TILE_SIZE || (maxX - minX) < TILE_SIZE) {
            for (y0 in 0..maxY) {
                if (Thread.currentThread().isInterrupted) return null
                val yBase = y0 * bgW
                for (x0 in minX..maxX) {
                    val base = yBase + x0
                    var score = 0
                    for (i in 0 until sampleCount) {
                        score += bgGrad[base + sampleOffsets[i]]
                    }
                    if (score > bestScoreByX[x0]) bestScoreByX[x0] = score
                    if (score > bestScore) {
                        bestScore = score
                        bestX = x0
                    }
                }
            }
            return finalizePeak(bestScore, bestX, minX, maxX, bestScoreByX)
        }

        // 3. Exact branch-and-bound via separable 4x4 forward max-pooling:
        //    blockMax[y, x] = max_{dy in 0..3, dx in 0..3} bgGrad[y + dy, x + dx]
        //    guarantees sum(blockMax[by + sy, bx + sx]) >= exact score for EVERY (x0, y0) in tile [bx..bx+3, by..by+3].
        val horizMax = IntArray(totalBg)
        for (y in 0 until bgH) {
            val rowOffset = y * bgW
            for (x in 0 until bgW) {
                val endX = min(bgW - 1, x + TILE_SIZE - 1)
                var m = bgGrad[rowOffset + x]
                for (k in (x + 1)..endX) {
                    val v = bgGrad[rowOffset + k]
                    if (v > m) m = v
                }
                horizMax[rowOffset + x] = m
            }
        }
        val blockMax = IntArray(totalBg)
        for (y in 0 until bgH) {
            val rowOffset = y * bgW
            val endY = min(bgH - 1, y + TILE_SIZE - 1)
            for (x in 0 until bgW) {
                var m = horizMax[rowOffset + x]
                for (k in (y + 1)..endY) {
                    val v = horizMax[k * bgW + x]
                    if (v > m) m = v
                }
                blockMax[rowOffset + x] = m
            }
        }

        val tilesX = ((maxX - minX) / TILE_SIZE) + 1
        val tilesY = (maxY / TILE_SIZE) + 1
        val tileCount = tilesX * tilesY
        val tilePacked = LongArray(tileCount)
        var tIdx = 0

        for (ty in 0 until tilesY) {
            if (Thread.currentThread().isInterrupted) return null
            val by = ty * TILE_SIZE
            val yBase = by * bgW
            for (tx in 0 until tilesX) {
                val bx = minX + tx * TILE_SIZE
                val base = yBase + bx
                var ub = 0
                for (i in 0 until sampleCount) {
                    ub += blockMax[base + sampleOffsets[i]]
                }
                // Pack (upperBound in high 32 bits, tileIndex in low 32 bits) for zero-allocation sorting.
                tilePacked[tIdx] = (ub.toLong() shl 32) or (tIdx.toLong() and 0xFFFF_FFFFL)
                tIdx++
            }
        }

        tilePacked.sort()

        // Evaluate tiles from highest upper bound down, pruning provably suboptimal tiles.
        for (k in (tileCount - 1) downTo 0) {
            if (Thread.currentThread().isInterrupted) return null
            val packed = tilePacked[k]
            val ub = (packed ushr 32).toInt()
            if (ub <= 0) break

            // Once bestScore is known, if even ub * 1.01 <= bestScore, no remaining tile can
            // beat bestScore OR raise an alternative peak enough to violate the 1.01 uniqueness margin.
            if (bestScore > 0 && ub.toLong() * 101L < bestScore.toLong() * 100L) {
                break
            }

            val linearTile = (packed and 0xFFFF_FFFFL).toInt()
            val ty = linearTile / tilesX
            val tx = linearTile - ty * tilesX
            val by = ty * TILE_SIZE
            val bx = minX + tx * TILE_SIZE
            val endY = min(maxY, by + TILE_SIZE - 1)
            val endX = min(maxX, bx + TILE_SIZE - 1)

            // If this tile cannot beat bestScore and lies entirely inside the exclusion radius of bestX, skip it.
            if (bestScore > 0 && ub <= bestScore &&
                abs(bx - bestX) <= PEAK_EXCLUSION_RADIUS &&
                abs(endX - bestX) <= PEAK_EXCLUSION_RADIUS
            ) {
                continue
            }

            for (y0 in by..endY) {
                val yBase = y0 * bgW
                for (x0 in bx..endX) {
                    val base = yBase + x0
                    var score = 0
                    for (i in 0 until sampleCount) {
                        score += bgGrad[base + sampleOffsets[i]]
                    }
                    if (score > bestScoreByX[x0]) bestScoreByX[x0] = score
                    if (score > bestScore) {
                        bestScore = score
                        bestX = x0
                    }
                }
            }
        }

        return finalizePeak(bestScore, bestX, minX, maxX, bestScoreByX)
    }

    private fun finalizePeak(
        bestScore: Int,
        bestX: Int,
        minX: Int,
        maxX: Int,
        bestScoreByX: IntArray,
    ): Int? {
        if (bestScore <= 0) return null
        var alternative = 0
        for (x in minX..maxX) {
            if (abs(x - bestX) > PEAK_EXCLUSION_RADIUS) {
                val candidate = bestScoreByX[x]
                if (candidate > alternative) {
                    alternative = candidate
                }
            }
        }
        if (bestScore.toLong() * 100L <= alternative.toLong() * 101L) {
            return null
        }
        return bestX
    }
}
