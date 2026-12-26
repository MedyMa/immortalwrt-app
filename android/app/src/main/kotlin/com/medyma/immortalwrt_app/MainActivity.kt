package com.medyma.immortalwrt_app

import android.os.Build
import android.net.ConnectivityManager
import android.net.Network
import android.content.res.Configuration
import android.view.accessibility.AccessibilityManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var refreshChannel: MethodChannel? = null
    private var networkCallback: ConnectivityManager.NetworkCallback? = null

    override fun onStart() {
        super.onStart()
        RouterRefreshService.foreground()
        val manager = getSystemService(CONNECTIVITY_SERVICE) as ConnectivityManager
        val callback = object : ConnectivityManager.NetworkCallback() {
            private var first = manager.activeNetwork != null
            override fun onAvailable(network: Network) {
                if (!first) runOnUiThread {
                    if (networkCallback === this) refreshChannel?.invokeMethod("network", null)
                }
                first = false
            }
            override fun onLost(network: Network) {
                first = false
            }
        }
        try {
            manager.registerDefaultNetworkCallback(callback)
            networkCallback = callback
        } catch (_: RuntimeException) {
            // Foreground polling can recover even if monitoring is unavailable.
        }
    }

    override fun onStop() {
        RouterRefreshService.visible = false
        networkCallback?.let {
            val manager = getSystemService(CONNECTIVITY_SERVICE) as ConnectivityManager
            manager.unregisterNetworkCallback(it)
        }
        networkCallback = null
        super.onStop()
    }
    private var appearanceChannel: MethodChannel? = null
    private var navigationAccessibilityChannel: MethodChannel? = null
    private var accessibilityManager: AccessibilityManager? = null
    private val touchExplorationListener =
        AccessibilityManager.TouchExplorationStateChangeListener { enabled ->
            navigationAccessibilityChannel?.invokeMethod("touchExplorationChanged", enabled)
        }

    private fun appearance(): Map<String, Any?> = mapOf(
        "dark" to ((resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES),
        "accent" to if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S)
            resources.getColor(android.R.color.system_accent1_500, theme) else null
    )

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        appearanceChannel?.invokeMethod("appearanceChanged", appearance())
    }

    override fun onResume() {
        super.onResume()
        appearanceChannel?.invokeMethod("appearanceChanged", appearance())
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        refreshChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger,
            RouterRefreshService.CHANNEL)
        RouterRefreshService.interactive = refreshChannel
        refreshChannel?.setMethodCallHandler { call, result ->
            if (call.method == "schedule" || call.method == "cancel") {
                try {
                    RouterRefreshService.schedule(applicationContext, call.method == "schedule")
                    result.success(null)
                } catch (_: RuntimeException) {
                    result.error("scheduler", "Background scheduling unavailable", null)
                }
            } else result.notImplemented()
        }
        accessibilityManager = getSystemService(ACCESSIBILITY_SERVICE) as AccessibilityManager
        navigationAccessibilityChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger,
            "com.medyma.immortalwrt/navigation-accessibility")
        navigationAccessibilityChannel?.setMethodCallHandler { call, result ->
            if (call.method == "getTouchExplorationEnabled") {
                result.success(accessibilityManager?.isTouchExplorationEnabled ?: false)
            } else {
                result.notImplemented()
            }
        }
        accessibilityManager?.addTouchExplorationStateChangeListener(touchExplorationListener)
        appearanceChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger,
            "com.medyma.immortalwrt/appearance")
        appearanceChannel?.setMethodCallHandler { call, result ->
            if (call.method == "getAppearance") {
                result.success(appearance())
            } else {
                result.notImplemented()
            }
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        if (RouterRefreshService.interactive === refreshChannel) {
            RouterRefreshService.interactive = null
        }
        refreshChannel?.setMethodCallHandler(null)
        refreshChannel = null
        accessibilityManager?.removeTouchExplorationStateChangeListener(touchExplorationListener)
        navigationAccessibilityChannel?.setMethodCallHandler(null)
        navigationAccessibilityChannel = null
        accessibilityManager = null
        appearanceChannel?.setMethodCallHandler(null)
        appearanceChannel = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
