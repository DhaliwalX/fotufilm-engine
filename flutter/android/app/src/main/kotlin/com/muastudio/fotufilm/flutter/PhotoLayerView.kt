package com.muastudio.fotufilm.flutter

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Rect
import android.view.View
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory

/**
 * One of the presenter's layers on screen, placed by Flutter as a platform view. The window draws
 * the engine's buffer in its own colours: Display P3, or light above white while the window is in
 * HDR (EnginePresenter). It takes no touches: the gestures over the photograph stay Flutter's.
 */
class PhotoLayerView(context: Context, private val layer: String) : View(context) {
    private var edited: Bitmap? = null
    private var original: Bitmap? = null
    private var mix = 0f
    private val paint = Paint()
    private val place = Rect()

    /** Draws `edited` blended with `original` by `mix` (0 = edited, 1 = original), or nothing. */
    fun show(edited: Bitmap?, original: Bitmap?, mix: Float) {
        val blend = if (original == null) 0f else mix.coerceIn(0f, 1f)
        if (edited === this.edited && original === this.original && blend == this.mix) return
        this.edited = edited
        this.original = original
        this.mix = blend
        invalidate()
    }

    override fun onDraw(canvas: Canvas) {
        val edited = edited ?: return
        if (edited.isRecycled) return
        place.set(0, 0, width, height)
        // Pixels past 1.5 times their size are looked at as pixels.
        paint.isFilterBitmap = layer != "detail" || width < edited.width * 1.49
        paint.alpha = 255
        if (mix < 1f) canvas.drawBitmap(edited, null, place, paint)
        val original = original ?: return
        if (mix <= 0f || original.isRecycled) return
        paint.alpha = (mix * 255 + .5f).toInt()
        canvas.drawBitmap(original, null, place, paint)
    }
}

/** Makes the layers' views for Dart's platform view ("fotufilm/photo-layer", {layer}). */
class PhotoLayerFactory(private val presenter: EnginePresenter) :
    PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
        val layer = (args as? Map<*, *>)?.get("layer") as? String ?: "preview"
        val view = PhotoLayerView(context, layer)
        presenter.add(view, layer)
        return object : PlatformView {
            override fun getView(): View = view
            override fun dispose() = presenter.remove(view, layer)
        }
    }
}
