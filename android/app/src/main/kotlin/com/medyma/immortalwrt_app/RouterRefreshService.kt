package com.medyma.immortalwrt_app

import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel

class RouterRefreshService : JobService() {
    companion object {
        const val CHANNEL = "com.medyma.immortalwrt/router-refresh"
        private const val ID = 17403
        private const val INTERVAL = 15 * 60 * 1000L
        private var interactive: MethodChannel? = null
        private var visible: MethodChannel? = null
        private var active: RouterRefreshService? = null

        fun attach(channel: MethodChannel) {
            interactive = channel
        }

        fun foreground(channel: MethodChannel) {
            interactive = channel
            visible = channel
            active?.finish(interrupted = true)
        }

        fun background(channel: MethodChannel) {
            if (visible === channel) visible = null
        }

        fun detach(channel: MethodChannel) {
            // Do not let an old activity clear a newly attached engine or
            // keep a job waiting for a reply from a destroyed messenger.
            background(channel)
            active?.takeIf { it.bridge === channel }?.finish(interrupted = true)
            if (interactive === channel) interactive = null
        }

        fun schedule(context: Context, enabled: Boolean) {
            val scheduler = context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler
            if (!enabled) {
                active?.finish(interrupted = true)
                scheduler.cancel(ID)
            } else if (scheduler.getPendingJob(ID) == null) {
                val job = JobInfo.Builder(ID, ComponentName(context, RouterRefreshService::class.java))
                    .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
                    .setPeriodic(INTERVAL)
                    .build()
                check(scheduler.schedule(job) == JobScheduler.RESULT_SUCCESS)
            }
        }
    }

    private val handler = Handler(Looper.getMainLooper())
    private var task: JobParameters? = null
    private var headless: FlutterEngine? = null
    private var bridge: MethodChannel? = null
    private val deadline = Runnable { finish(interrupted = true) }

    override fun onStartJob(params: JobParameters): Boolean {
        if (visible != null || active != null) return false
        task = params
        active = this
        handler.postDelayed(deadline, 22000L)
        handler.post {
            if (task !== params) return@post
            try {
                // Reuse the suspended activity's engine when it is still alive.
                val existing = interactive
                if (existing != null) {
                    bridge = existing
                    existing.invokeMethod("refresh", null, object : MethodChannel.Result {
                        override fun success(result: Any?) = complete(params, result)
                        override fun error(code: String, message: String?, details: Any?) =
                            complete(params, null)
                        override fun notImplemented() = complete(params, null)
                    })
                } else {
                    val engine = FlutterEngine(applicationContext)
                    headless = engine
                    bridge = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL).apply {
                        setMethodCallHandler { call, reply ->
                            if (call.method == "done") {
                                reply.success(null)
                                complete(params, call.arguments)
                            } else reply.notImplemented()
                        }
                    }
                    val bundle = FlutterInjector.instance().flutterLoader().findAppBundlePath()
                    engine.dartExecutor.executeDartEntrypoint(
                        DartExecutor.DartEntrypoint(bundle, "refreshRouter")
                    )
                }
            } catch (_: RuntimeException) {
                finish(interrupted = true)
            }
        }
        return true
    }

    private fun complete(params: JobParameters, result: Any?) {
        handler.post {
            if (task !== params) return@post
            finish()
            if (result == "stop") {
                try {
                    schedule(applicationContext, false)
                } catch (_: RuntimeException) {
                    // A revoked scope is also checked before the next login.
                }
            }
        }
    }

    private fun finish(interrupted: Boolean = false, stopped: Boolean = false) {
        val current = task ?: return
        task = null
        active = null
        handler.removeCallbacks(deadline)
        val engine = headless
        val channel = bridge
        headless = null
        bridge = null
        try {
            if (engine != null) {
                try {
                    channel?.setMethodCallHandler(null)
                } finally {
                    engine.destroy()
                }
            } else if (interrupted) {
                try {
                    channel?.invokeMethod("stop", null)
                } catch (_: IllegalStateException) {
                    // The interactive engine may already have detached.
                }
            }
        } finally {
            if (!stopped) jobFinished(current, false)
        }
    }

    override fun onStopJob(params: JobParameters): Boolean {
        finish(interrupted = true, stopped = true)
        return false
    }

    override fun onDestroy() {
        finish(interrupted = true, stopped = true)
        super.onDestroy()
    }
}
