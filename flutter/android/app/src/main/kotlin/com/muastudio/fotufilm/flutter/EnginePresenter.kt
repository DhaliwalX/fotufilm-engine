package com.muastudio.fotufilm.flutter

import android.app.Activity
import android.content.pm.ActivityInfo
import android.graphics.Bitmap
import android.graphics.ColorSpace
import android.hardware.HardwareBuffer
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.Choreographer
import android.view.Display
import androidx.annotation.Keep
import androidx.annotation.RequiresApi
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.function.Consumer
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.exp
import kotlin.math.log2
import kotlin.math.pow
import kotlin.math.roundToInt
import org.json.JSONObject

/**
 * The editor's image layer on Android 14 and later: the engine develops into hardware buffers
 * lent to it (cpp/presenter.cpp), and each layer's view draws them (PhotoLayerView), in HDR when
 * the print has light above white and the screen can show it. Nothing is encoded and only frame
 * ids cross to Dart. It is what EnginePresenter.swift is on the Mac.
 *
 * Layers are `preview`, `detail` and their `.original`s. A frame the same size and scope as the
 * one on show replaces it at once; any other waits for Dart to place it (`show`).
 */
@RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
class EnginePresenter(private val activity: Activity, flutter: FlutterEngine) {
    private class Frame(
        val id: Long,
        val layer: String,
        val bitmap: Bitmap,
        val width: Int,
        val height: Int,
        val deep: Boolean,
        val scope: String,
    )

    private class Staged(val frame: Frame, val original: Frame?)

    private val main = Handler(Looper.getMainLooper())
    private val channel = MethodChannel(flutter.dartExecutor.binaryMessenger, "fotufilm/presenter")
    private val lock = Any()
    private var nextFrame = 1L

    /** Frames Dart may still place, the newest two of each layer. */
    private val frames = LinkedHashMap<Long, Frame>()
    private val shown = HashMap<String, Frame>()
    private val staged = HashMap<String, Staged>()

    // Main thread.
    private val views = HashMap<String, MutableList<PhotoLayerView>>()
    private var mix = 0f

    /** The spring that takes `mix` to `target`: its pace, 0 at rest, `mix`'s speed, and the last frame's time. */
    private var target = 0f
    private var pace = 0f
    private var speed = 0f
    private var stepped = 0L
    private var attached = false

    init {
        System.loadLibrary("fotufilm_presenter")
        flutter.platformViewsController.registry
            .registerViewFactory("fotufilm/photo-layer", PhotoLayerFactory(this))
        channel.setMethodCallHandler { call, result ->
            fun id(name: String) = (call.argument<Number>(name) ?: 0).toLong()
            when (call.method) {
                "attach" -> {
                    if (!attached) attached = nativeAttach(id("engine"))
                    result.success(if (attached) mapOf("layers" to LAYERS) else null)
                }
                "show" -> result.success(show(id("frame"), id("original")))
                "stage" -> result.success(stage(id("frame"), id("original")))
                "commitStaged" -> {
                    commit(call.argument<String>("layer") ?: "", id("frame"))
                    result.success(null)
                }
                "compare" -> {
                    compare(call.argument<Boolean>("comparing") == true, id("periodMs"))
                    result.success(null)
                }
                "clear" -> {
                    clear(call.argument<String>("layer") ?: "")
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    // ── Frames ─────────────────────────────────────────────────────────────────────────────

    /** The engine's thread, from cpp/presenter.cpp. */
    @Keep
    @Suppress("unused")
    private fun present(
        layer: String, buffer: HardwareBuffer, width: Int, height: Int, deep: Boolean, info: String,
    ): Long {
        val bitmap = buffer.use { Bitmap.wrapHardwareBuffer(it, if (deep) LINEAR_P3 else DISPLAY_P3) }
            ?: return 0
        val scope = runCatching { JSONObject(info).optString("scope") }.getOrDefault("")
        val replaces: Boolean
        val frame: Frame
        synchronized(lock) {
            frame = Frame(nextFrame++, layer, bitmap, width, height, deep, scope)
            frames[frame.id] = frame
            frames.values.filter { it.layer == layer }.dropLast(2).forEach { frames.remove(it.id) }
            val current = shown[layer]
            replaces = staged[layer] == null && current != null && current.width == width &&
                current.height == height && current.scope == scope
        }
        if (replaces) main.post { show(frame.id, 0) }
        return frame.id
    }

    private fun show(id: Long, original: Long): Map<String, Int>? {
        val frame = synchronized(lock) {
            val frame = frames[id] ?: return null
            staged.remove(frame.layer)
            // A newer frame of the layer is there already.
            val current = shown[frame.layer]
            if (current != null && current.id > id && original == 0L) return size(frame)
            frames[original]?.let { shown[it.layer] = it }
            shown[frame.layer] = frame
            frame
        }
        draw(frame.layer)
        return size(frame)
    }

    /** Holds a frame of another shape back until Dart lays it out (`commit`). */
    private fun stage(id: Long, original: Long): Map<String, Int>? = synchronized(lock) {
        val frame = frames[id] ?: return null
        staged[frame.layer] = Staged(frame, frames[original])
        size(frame)
    }

    private fun commit(layer: String, id: Long) {
        synchronized(lock) {
            val pending = staged[layer]?.takeIf { it.frame.id == id } ?: return
            staged.remove(layer)
            pending.original?.let { shown[it.layer] = it }
            shown[layer] = pending.frame
        }
        draw(layer)
    }

    private fun clear(layer: String) {
        synchronized(lock) {
            staged.remove(layer)
            shown.remove(layer)
        }
        draw(layer)
    }

    private fun size(frame: Frame) = mapOf("width" to frame.width, "height" to frame.height)

    // ── Views ──────────────────────────────────────────────────────────────────────────────

    fun add(view: PhotoLayerView, layer: String) {
        views.getOrPut(layer) { mutableListOf() }.add(view)
        draw(layer)
    }

    fun remove(view: PhotoLayerView, layer: String) {
        views[layer]?.remove(view)
        updateRange()
    }

    /** Draws a layer, or the layer an `.original` is compared with. */
    private fun draw(name: String) {
        val layer = name.removeSuffix(ORIGINAL)
        val (edited, original) = synchronized(lock) { shown[layer] to shown[layer + ORIGINAL] }
        for (view in views[layer].orEmpty()) view.show(edited?.bitmap, original?.bitmap, mix)
        updateRange()
    }

    /** Springs `mix` over, as Flutter's own spring of this period does; at once for none. */
    private fun compare(on: Boolean, period: Long) {
        target = if (on) 1f else 0f
        if (period <= 0 || (pace == 0f && mix == target)) {
            pace = 0f
            speed = 0f
            blend(target)
            return
        }
        val still = pace == 0f
        pace = (2 * PI / (period / 1000.0)).toFloat()
        // One already on its way keeps its speed.
        if (still) {
            stepped = System.nanoTime()
            Choreographer.getInstance().postFrameCallback(::step)
        }
    }

    private fun step(now: Long) {
        if (pace == 0f) return
        val seconds = ((now - stepped) / 1e9f).coerceIn(0f, .05f)
        stepped = now
        // A critically damped spring, exactly, however long the frame took.
        val away = mix - target
        val pull = speed + pace * away
        val decay = exp(-pace * seconds)
        speed = (speed - pace * pull * seconds) * decay
        val next = target + (away + pull * seconds) * decay
        if (abs(next - target) < .001f && abs(speed) < .01f) {
            pace = 0f
            speed = 0f
            blend(target)
        } else {
            blend(next.coerceIn(0f, 1f))
            Choreographer.getInstance().postFrameCallback(::step)
        }
    }

    private fun blend(value: Float) {
        mix = value
        for (layer in views.keys.toList()) draw(layer)
    }

    // ── Light above white ──────────────────────────────────────────────────────────────────

    private var extended = false

    /** The screen gave no room for HDR when asked (battery saver, bright sun): not asked again
     * until the app comes back to the front. */
    private var refused = false
    private var reported = 1f
    private val settle = Runnable { settled() }
    private val ratioChanged = Consumer<Display> {
        main.removeCallbacks(settle)
        main.postDelayed(settle, SETTLE_MS)
    }
    private val display: Display? get() = activity.display

    /**
     * The window is in HDR while a layer on screen holds an HDR frame, and in wide colour
     * otherwise: a screen in HDR uses more power, and the rest of the window has no use for it.
     */
    private fun updateRange() {
        val wanted = synchronized(lock) {
            views.any { (layer, on) -> on.isNotEmpty() && shown[layer]?.deep == true }
        }
        if (wanted == extended) return
        extended = wanted
        activity.window.colorMode =
            if (wanted) ActivityInfo.COLOR_MODE_HDR else ActivityInfo.COLOR_MODE_WIDE_COLOR_GAMUT
        main.removeCallbacks(settle)
        if (wanted) main.postDelayed(settle, RAMP_MS)
    }

    /** The screen's room for HDR now it has come to rest, for the engine to develop to. */
    private fun settled() {
        if (!extended) return
        val live = display?.hdrSdrRatio ?: 1f
        refused = live < 1.02f
        report(if (refused) 1f else live)
    }

    private fun report(ratio: Float) {
        // In twentieths of a stop: a changing room light is not worth a develop.
        val stops = (log2(ratio.coerceAtLeast(1f)) * 20).roundToInt() / 20f
        val value = 2f.pow(stops)
        if (abs(value - reported) < 1e-3f) return
        reported = value
        nativeHeadroom(value)
        channel.invokeMethod("headroomChanged", null)
    }

    /** How far the screen could go, before it has been asked to. */
    private fun potential(): Float {
        val display = display ?: return 1f
        if (refused || !display.isHdr || !display.isHdrSdrRatioAvailable) return 1f
        val highest = if (Build.VERSION.SDK_INT >= 36) display.highestHdrSdrRatio else USUAL_RATIO
        return highest.coerceIn(1f, USUAL_RATIO)
    }

    fun resume() {
        display?.takeIf { it.isHdrSdrRatioAvailable }
            ?.registerHdrSdrRatioChangedListener(activity.mainExecutor, ratioChanged)
        refused = false
        if (!extended) report(potential())
    }

    fun pause() {
        main.removeCallbacks(settle)
        display?.takeIf { it.isHdrSdrRatioAvailable }?.unregisterHdrSdrRatioChangedListener(ratioChanged)
    }

    private external fun nativeAttach(engine: Long): Boolean
    private external fun nativeHeadroom(headroom: Float)

    private companion object {
        const val ORIGINAL = ".original"
        val LAYERS = listOf("preview", "preview.original", "detail", "detail.original")

        /** The ratio Android gives a window that names none of its own. */
        const val USUAL_RATIO = 5f
        const val RAMP_MS = 1500L
        const val SETTLE_MS = 400L

        val DISPLAY_P3: ColorSpace = ColorSpace.get(ColorSpace.Named.DISPLAY_P3)

        /** Display P3's primaries over linear light, which half floats carry past 1. */
        val LINEAR_P3: ColorSpace = (DISPLAY_P3 as ColorSpace.Rgb).let {
            ColorSpace.Rgb("Linear Display P3", it.primaries, it.whitePoint, 1.0)
        }
    }
}
