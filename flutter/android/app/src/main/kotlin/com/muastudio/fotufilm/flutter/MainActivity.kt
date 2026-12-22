package com.muastudio.fotufilm.flutter

import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.view.View
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

/**
 * The editor (lib/) in Flutter's activity, with the engine's films unpacked before Dart starts,
 * and from Android 14 the photograph drawn by the window itself, in HDR where the screen has it
 * (EnginePresenter).
 */
class MainActivity : FlutterActivity() {
    private var openedFiles: OpenedFiles? = null
    private var presenter: EnginePresenter? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        EngineResources.prepare(this)
        super.onCreate(savedInstanceState)
        // Android outlines the whole window once a hardware key is pressed; the editor marks its
        // own focused control.
        findViewById<View>(FLUTTER_VIEW_ID)?.defaultFocusHighlightEnabled = false
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        openedFiles = OpenedFiles(this, flutterEngine.dartExecutor.binaryMessenger)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            presenter = EnginePresenter(this, flutterEngine)
        }
    }

    override fun onResume() {
        super.onResume()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) presenter?.resume()
    }

    override fun onPause() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) presenter?.pause()
        super.onPause()
    }

    @Deprecated("FlutterActivity is an Activity, not a ComponentActivity: no result launchers")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (openedFiles?.onActivityResult(requestCode, resultCode, data) == true) return
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
    }
}
