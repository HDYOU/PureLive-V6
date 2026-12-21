package com.mystyle.purelive.astra

import android.app.Activity
import android.app.AlertDialog
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.widget.Toast
import java.io.File
import java.io.PrintWriter
import java.io.StringWriter

// A native player crash takes the process down before any Dart handler or log
// row can be written, so the last uncaught exception is kept on disk instead and
// offered on the next launch. Nothing is uploaded; the report stays local until
// it is read once.
object PlaybackCrash {
    private const val FILE = "playback-crash.txt"
    private var installed = false

    fun install(context: Context) {
        if (installed) return
        installed = true
        val app = context.applicationContext
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, error ->
            runCatching {
                val trace = StringWriter()
                error.printStackTrace(PrintWriter(trace))
                File(app.filesDir, FILE).writeText(
                    "thread=${thread.name}\n" + trace.toString().take(8000))
            }
            previous?.uncaughtException(thread, error)
        }
    }

    private fun take(context: Context): String? {
        val file = File(context.filesDir, FILE)
        if (!file.isFile) return null
        val text = runCatching { file.readText() }.getOrNull()
        file.delete()
        return text?.takeIf { it.isNotBlank() }
    }

    fun offer(activity: Activity) {
        val report = take(activity) ?: return
        runCatching {
            AlertDialog.Builder(activity)
                .setTitle("上次播放异常退出")
                .setMessage(report)
                .setPositiveButton("知道了", null)
                // One tap puts the whole trace on the clipboard: the dialog text
                // itself cannot be selected on every device.
                .setNeutralButton("复制日志") { _, _ ->
                    runCatching {
                        val clipboard = activity.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                        clipboard.setPrimaryClip(ClipData.newPlainText("PureLive 崩溃日志", report))
                        Toast.makeText(activity, "日志已复制", Toast.LENGTH_SHORT).show()
                    }
                }
                .show()
        }
    }
}
