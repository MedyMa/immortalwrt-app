package com.medyma.immortalwrt_app

import android.os.Build
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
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
        refreshChannel?.let { RouterRefreshService.foreground(it) }
        if (networkCallback != null) return
        val manager = getSystemService(CONNECTIVITY_SERVICE) as ConnectivityManager
        try {
            val callback = object : ConnectivityManager.NetworkCallback() {
                // Snapshot the initial network before registering. A handover
                // during registration must not be mistaken for the first echo.
                private var current: Network? = manager.activeNetwork
                private var validated: Boolean? = null

                private fun signal(method: String) {
                    runOnUiThread {
                        if (networkCallback === this) refreshChannel?.invokeMethod(method, null)
                    }
                }

                override fun onAvailable(network: Network) {
                    if (network == current) return
                    current = network
                    validated = null
                    signal("network")
                }

                override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) {
                    if (network != current) return
                    val ready = capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
                    if (ready && validated == false) signal("networkReady")
                    validated = ready
                }

                override fun onLost(network: Network) {
                    if (network == current) {
                        current = null
                        validated = null
                    }
                }
            }
            networkCallback = callback
            manager.registerDefaultNetworkCallback(callback)
        } catch (_: RuntimeException) {
            networkCallback = null
            // Foreground polling can recover even if monitoring is unavailable.
        }
    }

    override fun onStop() {
        refreshChannel?.let { RouterRefreshService.background(it) }
        val callback = networkCallback
        networkCallback = null
        if (callback != null) {
            try {
                val manager = getSystemService(CONNECTIVITY_SERVICE) as ConnectivityManager
                manager.unregisterNetworkCallback(callback)
            } catch (_: IllegalArgumentException) {
                // Already unregistered by the system.
            }
        }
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
        refreshChannel?.let { RouterRefreshService.attach(it) }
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
        refreshChannel?.let { RouterRefreshService.detach(it) }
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
