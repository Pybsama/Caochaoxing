// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 Pybsama.

package com.caochaoxing.android.media

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageFormat
import android.os.SystemClock
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.LuminanceSource
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.RGBLuminanceSource
import com.google.zxing.ReaderException
import com.google.zxing.common.GlobalHistogramBinarizer
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeReader
import java.nio.ByteBuffer
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

/**
 * Pure FOSS QR decoder built on ZXing (`com.google.zxing:core`).
 */
object QrCodeDecoder {
    private const val MAX_DECODE_DIMENSION = 2048

    private val fastHints: Map<DecodeHintType, Any> = mapOf(
        DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE),
        DecodeHintType.CHARACTER_SET to "UTF-8",
    )

    private val thoroughHints: Map<DecodeHintType, Any> = mapOf(
        DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE),
        DecodeHintType.TRY_HARDER to true,
        DecodeHintType.CHARACTER_SET to "UTF-8",
    )

    fun decodeFromBytes(bytes: ByteArray): List<String> {
        if (bytes.isEmpty()) return emptyList()

        var decodedBitmap: Bitmap? = null
        return try {
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
            if (bounds.outWidth <= 0 || bounds.outHeight <= 0) {
                return emptyList()
            }

            val options = BitmapFactory.Options().apply {
                inSampleSize = AndroidImageObfuscator.calculateInSampleSize(
                    width = bounds.outWidth,
                    height = bounds.outHeight,
                    maxDimension = MAX_DECODE_DIMENSION,
                )
                inPreferredConfig = Bitmap.Config.ARGB_8888
            }
            decodedBitmap = BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
                ?: return emptyList()

            listOfNotNull(decodeBitmap(decodedBitmap))
        } catch (_: Exception) {
            emptyList()
        } catch (_: OutOfMemoryError) {
            emptyList()
        } finally {
            if (decodedBitmap != null && !decodedBitmap.isRecycled) {
                decodedBitmap.recycle()
            }
        }
    }

    fun decodeBitmap(bitmap: Bitmap): String? {
        if (bitmap.isRecycled || bitmap.width <= 0 || bitmap.height <= 0) {
            return null
        }

        var workingBitmap = bitmap
        var softwareCopy: Bitmap? = null
        var scaledBitmap: Bitmap? = null

        return try {
            if (workingBitmap.config == Bitmap.Config.HARDWARE) {
                softwareCopy = workingBitmap.copy(Bitmap.Config.ARGB_8888, false) ?: return null
                workingBitmap = softwareCopy
            }
            val maxDim = maxOf(workingBitmap.width, workingBitmap.height)
            if (maxDim > MAX_DECODE_DIMENSION) {
                val scale = MAX_DECODE_DIMENSION.toFloat() / maxDim.toFloat()
                val targetW = maxOf(1, (workingBitmap.width * scale).toInt())
                val targetH = maxOf(1, (workingBitmap.height * scale).toInt())
                scaledBitmap = Bitmap.createScaledBitmap(workingBitmap, targetW, targetH, true)
                workingBitmap = scaledBitmap
            }

            val width = workingBitmap.width
            val height = workingBitmap.height
            val pixels = IntArray(width * height)
            workingBitmap.getPixels(pixels, 0, width, 0, 0, width, height)
            decodeLuminanceSource(RGBLuminanceSource(width, height, pixels))
        } catch (_: Exception) {
            null
        } catch (_: OutOfMemoryError) {
            null
        } finally {
            if (scaledBitmap != null && scaledBitmap !== softwareCopy && scaledBitmap !== bitmap && !scaledBitmap.isRecycled) {
                scaledBitmap.recycle()
            }
            if (softwareCopy != null && softwareCopy !== bitmap && !softwareCopy.isRecycled) {
                softwareCopy.recycle()
            }
        }
    }

    internal fun decodeLuminanceSource(
        source: LuminanceSource,
        reader: QRCodeReader = QRCodeReader(),
    ): String? {
        val invertedSource by lazy { source.invert() }
        val passes: List<Pair<BinaryBitmap, Map<DecodeHintType, Any>>> = listOf(
            BinaryBitmap(HybridBinarizer(source)) to fastHints,
            BinaryBitmap(HybridBinarizer(source)) to thoroughHints,
            BinaryBitmap(GlobalHistogramBinarizer(source)) to thoroughHints,
            BinaryBitmap(HybridBinarizer(invertedSource)) to thoroughHints,
            BinaryBitmap(GlobalHistogramBinarizer(invertedSource)) to thoroughHints,
        )
        for ((binaryBitmap, hints) in passes) {
            try {
                val result = reader.decode(binaryBitmap, hints)
                val text = result?.text?.takeIf { it.isNotBlank() }
                if (text != null) {
                    return text
                }
            } catch (_: ReaderException) {
                // Continue across binarizers and inverted polarity.
            } finally {
                reader.reset()
            }
        }
        return null
    }

    internal fun decodeCameraFrameFast(
        yBytes: ByteArray,
        width: Int,
        height: Int,
        frameSeq: Int,
        reader: QRCodeReader,
    ): String? {
        // 1. Fast path (~5-12ms): centered 62% ROI with normal HybridBinarizer (no TRY_HARDER).
        val cropW = (width * 62) / 100
        val cropH = (height * 62) / 100
        val left = (width - cropW) / 2
        val top = (height - cropH) / 2
        if (cropW >= 64 && cropH >= 64) {
            val roiSource = PlanarYUVLuminanceSource(yBytes, width, height, left, top, cropW, cropH, false)
            tryDecodeOnce(reader, BinaryBitmap(HybridBinarizer(roiSource)), fastHints)?.let { return it }
        }

        // 2. Full-frame fast HybridBinarizer (handles off-center QR codes).
        val fullSource = PlanarYUVLuminanceSource(yBytes, width, height, 0, 0, width, height, false)
        tryDecodeOnce(reader, BinaryBitmap(HybridBinarizer(fullSource)), fastHints)?.let { return it }

        // 3. Progressive alternating fallbacks so we never run 4 slow TRY_HARDER passes on every frame.
        return when (frameSeq and 3) {
            0 -> tryDecodeOnce(reader, BinaryBitmap(GlobalHistogramBinarizer(fullSource)), fastHints)
            1 -> tryDecodeOnce(reader, BinaryBitmap(HybridBinarizer(fullSource)), thoroughHints)
            2 -> tryDecodeOnce(reader, BinaryBitmap(HybridBinarizer(fullSource.invert())), fastHints)
            else -> tryDecodeOnce(reader, BinaryBitmap(GlobalHistogramBinarizer(fullSource.invert())), thoroughHints)
        }
    }

    private fun tryDecodeOnce(
        reader: QRCodeReader,
        bitmap: BinaryBitmap,
        hints: Map<DecodeHintType, Any>,
    ): String? = try {
        reader.decode(bitmap, hints)?.text?.takeIf { it.isNotBlank() }
    } catch (_: ReaderException) {
        null
    } finally {
        reader.reset()
    }

    internal fun extractLuminanceBytes(
        planeBuffer: ByteBuffer,
        width: Int,
        height: Int,
        rowStride: Int,
        pixelStride: Int,
        reuseBuffer: ByteArray? = null,
    ): ByteArray? {
        if (width <= 0 || height <= 0 || rowStride <= 0 || pixelStride <= 0) return null
        val totalOutputBytesLong = width.toLong() * height.toLong()
        if (totalOutputBytesLong > Int.MAX_VALUE) return null
        val requiredSize = totalOutputBytesLong.toInt()

        val readBuf = planeBuffer.asReadOnlyBuffer().apply { rewind() }
        val limit = readBuf.limit()
        val lastRequiredIndex =
            (height - 1).toLong() * rowStride.toLong() + (width - 1).toLong() * pixelStride.toLong()
        if (lastRequiredIndex >= limit.toLong()) return null

        val yBytes = if (reuseBuffer != null && reuseBuffer.size == requiredSize) {
            reuseBuffer
        } else {
            ByteArray(requiredSize)
        }
        if (pixelStride == 1 && rowStride == width) {
            readBuf.get(yBytes, 0, requiredSize)
            return yBytes
        }

        if (pixelStride == 1) {
            for (row in 0 until height) {
                readBuf.position(row * rowStride)
                readBuf.get(yBytes, row * width, width)
            }
            return yBytes
        }

        for (row in 0 until height) {
            val rowStart = row * rowStride
            val dstRowStart = row * width
            for (col in 0 until width) {
                yBytes[dstRowStart + col] = readBuf.get(rowStart + col * pixelStride)
            }
        }
        return yBytes
    }
}

/**
 * Low-latency pooled CameraX [ImageAnalysis.Analyzer] decoding `YUV_420_888` luminance frames into QR codes.
 */
class QrCodeAnalyzer(
    private val onQrDetected: (String) -> Unit,
) : ImageAnalysis.Analyzer {
    private val lastAnalyzedAtMs = AtomicLong(0L)
    private val frameCounter = AtomicInteger(0)
    private val reader = QRCodeReader()
    private var reusableYBuffer: ByteArray? = null

    override fun analyze(imageProxy: ImageProxy) {
        try {
            val nowMs = SystemClock.elapsedRealtime()
            val prevMs = lastAnalyzedAtMs.get()
            if (prevMs != 0L && nowMs - prevMs < MIN_ANALYSIS_INTERVAL_MS) {
                return
            }
            if (imageProxy.format != ImageFormat.YUV_420_888 || imageProxy.planes.isEmpty()) {
                return
            }
            val width = imageProxy.width
            val height = imageProxy.height
            if (width <= 0 || height <= 0) {
                return
            }
            lastAnalyzedAtMs.set(nowMs)

            val yPlane = imageProxy.planes[0]
            val yBytes = QrCodeDecoder.extractLuminanceBytes(
                planeBuffer = yPlane.buffer,
                width = width,
                height = height,
                rowStride = yPlane.rowStride,
                pixelStride = yPlane.pixelStride,
                reuseBuffer = reusableYBuffer,
            ) ?: return
            reusableYBuffer = yBytes

            val seq = frameCounter.getAndIncrement()
            val decoded = QrCodeDecoder.decodeCameraFrameFast(
                yBytes = yBytes,
                width = width,
                height = height,
                frameSeq = seq,
                reader = reader,
            ) ?: return
            onQrDetected(decoded)
        } catch (_: Throwable) {
            // Ignore per-frame decode anomalies; valid detections are forwarded via callback.
        } finally {
            imageProxy.close()
        }
    }

    companion object {
        const val MIN_ANALYSIS_INTERVAL_MS: Long = 90L
    }
}
