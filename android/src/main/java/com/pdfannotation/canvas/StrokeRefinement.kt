package com.pdfannotation.canvas

import android.graphics.Matrix
import android.os.Build
import android.view.View
import androidx.ink.brush.InputToolType
import androidx.ink.strokes.MutableStrokeInputBatch
import androidx.ink.strokes.Stroke
import androidx.ink.strokes.StrokeInput
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.roundToLong
import kotlin.math.sqrt

/** The shared geometry (ios/StrokeRefiner), reached through JNI. */
internal object StrokeRefinerNative {
    val available: Boolean = try {
        System.loadLibrary("strokerefiner")
        true
    } catch (_: Throwable) {
        false
    }

    /**
     * Points of one finished stroke, in the stroke's own coordinates, with seconds since
     * pen-down. `unit` is the length, in those coordinates, of one screen point (dp).
     * Returns null when the stroke should stay as drawn, else
     * [kind, x0, y0, t0, p0, x1, …] with kind 1 = clean shape, 2 = smoothed stroke.
     */
    @JvmStatic
    external fun refine(
        xs: FloatArray, ys: FloatArray, ts: FloatArray, pressures: FloatArray,
        unit: Float, shapes: Boolean, smooth: Boolean, linesOnly: Boolean,
    ): FloatArray?
}

/**
 * The two pen refinements iOS has: a stroke that is a line, arrow, circle, box or triangle
 * is replaced by a clean one, and every other stroke is steadied slightly. Switched by the
 * view's `iosShapeRecognition` / `iosSmoothStrokes` props (the app has one setting for all
 * of its canvases, so they are held here rather than per view).
 */
object StrokeRefinement {
    @Volatile var shapeRecognition: Boolean = false
    @Volatile var smoothStrokes: Boolean = false

    private val enabled: Boolean get() = (shapeRecognition || smoothStrokes) && StrokeRefinerNative.available

    /** On-screen pixels per pixel of `view`, which an ancestor may have scaled (a zoomed table). */
    private fun screenScale(view: View): Float {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return 1f
        val matrix = Matrix()
        view.transformMatrixToGlobal(matrix)
        val points = floatArrayOf(0f, 0f, 100f, 0f, 0f, 100f)
        matrix.mapPoints(points)
        val sx = sqrt((points[2] - points[0]) * (points[2] - points[0]) + (points[3] - points[1]) * (points[3] - points[1])) / 100f
        val sy = sqrt((points[4] - points[0]) * (points[4] - points[0]) + (points[5] - points[1]) * (points[5] - points[1])) / 100f
        val scale = sqrt(abs(sx * sy))
        return if (scale.isFinite() && scale > 0f) scale else 1f
    }

    /** The stroke refined, or the stroke itself when it is to stay as drawn. */
    fun refine(stroke: Stroke, view: View, linesOnly: Boolean = false): Stroke {
        if (!enabled) return stroke
        return try {
            refineOrThrow(stroke, view, linesOnly) ?: stroke
        } catch (_: Throwable) {
            stroke
        }
    }

    private fun refineOrThrow(stroke: Stroke, view: View, linesOnly: Boolean): Stroke? {
        val inputs = stroke.inputs
        val n = inputs.size
        if (n < 2) return null
        val xs = FloatArray(n)
        val ys = FloatArray(n)
        val ts = FloatArray(n)
        val ps = FloatArray(n)
        val input = StrokeInput()
        var hasPressure = true
        var start = 0L
        var toolType = InputToolType.STYLUS
        for (i in 0 until n) {
            inputs.populate(i, input)
            if (i == 0) {
                start = input.elapsedTimeMillis
                toolType = input.toolType
            }
            xs[i] = input.x
            ys[i] = input.y
            ts[i] = (input.elapsedTimeMillis - start) / 1000f
            if (!input.hasPressure) hasPressure = false
            ps[i] = if (input.hasPressure) input.pressure else 1f
        }

        // One screen point (dp) in the stroke's coordinates
        val density = view.resources.displayMetrics.density
        val unit = density / screenScale(view)
        val refined = StrokeRefinerNative.refine(xs, ys, ts, ps, unit, shapeRecognition, smoothStrokes, linesOnly) ?: return null
        val count = (refined.size - 1) / 4
        if (count < 2) return null

        val batch = MutableStrokeInputBatch()
        var lastTime = -1L
        var lastX = Float.NaN
        var lastY = Float.NaN
        for (i in 0 until count) {
            val x = refined[1 + i * 4]
            val y = refined[2 + i * 4]
            if (x == lastX && y == lastY) continue
            // Inputs must move forward in time
            val time = max(lastTime + 1, (refined[3 + i * 4] * 1000f).roundToLong())
            if (hasPressure) {
                batch.add(type = toolType, x = x, y = y, elapsedTimeMillis = time, pressure = refined[4 + i * 4].coerceIn(0f, 1f))
            } else {
                batch.add(type = toolType, x = x, y = y, elapsedTimeMillis = time)
            }
            lastTime = time
            lastX = x
            lastY = y
        }
        if (batch.size < 2) return null
        return Stroke(brush = stroke.brush, inputs = batch)
    }
}
