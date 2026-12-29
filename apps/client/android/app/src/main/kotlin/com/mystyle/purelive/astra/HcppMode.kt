package com.mystyle.purelive.astra

import android.app.AlarmManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Process

/**
 * HCPP (Hybrid Composition++) is an engine-wide startup argument, not a per-view
 * mode: the embedding reads `--enable-hcpp-and-surface-control` once while it
 * initialises FlutterJNI, and the `io.flutter.embedding.android.EnableHcpp`
 * manifest entry is only a build-time default. A user-facing choice therefore
 * has to be injected into the launch Intent before the engine starts, and a real
 * process restart is required — recreating the Activity in the same process
 * keeps the already initialised engine and silently ignores the new value.
 */
object HcppMode {
    // FlutterShellArgs reads this Intent key; FlutterEngineFlags also maps it.
    private const val shellKey = "enable-hcpp-and-surface-control"
    // The embedding resolves the same engine argument from this key as well.
    private const val flagKey = "EnableHcpp"
    private const val prefsName = "FlutterSharedPreferences"
    private const val prefKey = "flutter.androidHcpp"
    private const val restartCode = 4891

    /** The value the running engine was started with, or null before it starts. */
    @Volatile
    private var started: Boolean? = null

    val running: Boolean? get() = started

    fun enabled(context: Context): Boolean = runCatching {
        context.getSharedPreferences(prefsName, Context.MODE_PRIVATE).getBoolean(prefKey, false)
    }.getOrDefault(false)

    /**
     * Seed the launch Intent. Must run before FlutterActivity.onCreate(), which is
     * where Dart and the engine start. An explicit Intent value wins: a share or
     * shortcut launch never carries these keys, so the stored choice applies.
     */
    fun apply(context: Context, intent: Intent) {
        val value = if (intent.hasExtra(shellKey)) intent.getBooleanExtra(shellKey, false)
            else enabled(context)
        if (!intent.hasExtra(shellKey)) intent.putExtra(shellKey, value)
        if (!intent.hasExtra(flagKey)) intent.putExtra(flagKey, value)
        started = value
    }

    /**
     * Restart into a new process. An alarm outlives this process, so the launcher
     * activity starts again after the old process is gone instead of sharing the
     * initialised engine.
     */
    fun restart(activity: MainActivity) {
        val launch = Intent(activity, MainActivity::class.java).apply {
            action = Intent.ACTION_MAIN
            addCategory(Intent.CATEGORY_LAUNCHER)
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK
        }
        val pending = PendingIntent.getActivity(activity, restartCode, launch,
            PendingIntent.FLAG_CANCEL_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val alarms = activity.getSystemService(Context.ALARM_SERVICE) as? AlarmManager
        if (alarms == null) {
            activity.finishAffinity()
            return
        }
        alarms.set(AlarmManager.RTC, System.currentTimeMillis() + 150L, pending)
        activity.finishAffinity()
        Process.killProcess(Process.myPid())
    }
}
