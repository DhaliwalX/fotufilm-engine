package com.muastudio.fotufilm.flutter

import android.content.Intent
import android.content.pm.ActivityInfo
import android.os.Build
import android.os.Bundle
import android.view.Display
import android.view.View
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.function.Consumer

/**
 * The editor (lib/) in Flutter's activity, with the engine's films unpacked before Dart starts,
 * and Android 14+ (API 34) HDR display color mode + live `Display.getHdrSdrRatio()` reporting.
 */
class MainActivity : FlutterActivity() {
    private var openedFiles: OpenedFiles? = null
    private var displayChannel: MethodChannel? = null
    private var hdrRatioListener: Consumer<Display>? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        EngineResources.prepare(this)
        super.onCreate(savedInstanceState)
        // Android outlines the whole window once a hardware key is pressed; the editor marks its
        // own focused control.
        findViewById<View>(FLUTTER_VIEW_ID)?.defaultFocusHighlightEnabled = false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            window.colorMode = ActivityInfo.COLOR_MODE_HDR
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        openedFiles = OpenedFiles(this, flutterEngine.dartExecutor.binaryMessenger)
        setupDisplayChannel(flutterEngine)
    }

    private fun currentHdrSdrRatio(): Double {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            val d = display
            if (d != null && d.isHdrSdrRatioAvailable) {
                return d.hdrSdrRatio.toDouble().coerceAtLeast(1.0)
            }
        }
        return 1.0
    }

    private fun setupDisplayChannel(flutterEngine: FlutterEngine) {
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "fotufilm/display")
        displayChannel = channel
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "headroom" -> result.success(currentHdrSdrRatio())
                else -> result.notImplemented()
            }
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            val d = display ?: return
            val listener = Consumer<Display> { updated ->
                val ratio = if (updated.isHdrSdrRatioAvailable) {
                    updated.hdrSdrRatio.toDouble().coerceAtLeast(1.0)
                } else {
                    1.0
                }
                channel.invokeMethod("headroomChanged", ratio)
            }
            hdrRatioListener = listener
            try {
                d.registerHdrSdrRatioChangedListener(mainExecutor, listener)
            } catch (_: Throwable) {
                // Gracefully ignore devices without HDR/SDR ratio support.
            }
        }
    }

    override fun onDestroy() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            hdrRatioListener?.let { listener ->
                try {
                    display?.unregisterHdrSdrRatioChangedListener(listener)
                } catch (_: Throwable) {
                }
            }
        }
        hdrRatioListener = null
        super.onDestroy()
    }

    @Deprecated("FlutterActivity is an Activity, not a ComponentActivity: no result launchers")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (openedFiles?.onActivityResult(requestCode, resultCode, data) == true) return
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
    }
}
