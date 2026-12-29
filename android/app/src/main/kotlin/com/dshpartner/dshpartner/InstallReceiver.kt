package com.dshpartner.dshpartner

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.os.Build
import android.util.Log
import androidx.core.app.NotificationCompat
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

class InstallReceiver : BroadcastReceiver() {
    companion object {
        private const val TAG = "InstallReceiver"
        private const val CHANNEL_ID = "update_install_channel"
        private const val NOTIFICATION_ID = 2001
        private const val LOG_FILE = "install_receiver.log"

        private fun logToFile(context: Context, level: String, msg: String) {
            try {
                val ts = SimpleDateFormat("yyyy-MM-dd HH:mm:ss.SSS", Locale.US).format(Date())
                val line = "[$ts] [$level] [$TAG] $msg\n"
                val dir = File(context.filesDir, "logs")
                if (!dir.exists()) dir.mkdirs()
                val file = File(dir, LOG_FILE)
                file.appendText(line)
            } catch (e: Exception) {
                Log.e(TAG, "logToFile failed: ${e.message}")
            }
        }
    }

    override fun onReceive(context: Context, intent: Intent) {
        val action = intent.action
        logToFile(context, "INFO", "onReceive: action=$action")
        Log.i(TAG, "onReceive: action=$action")

        when {
            "com.dshpartner.dshpartner.INSTALL_CALLBACK" == action -> {
                val status = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, -1)
                val msg = intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE)
                logToFile(context, "INFO", "INSTALL_CALLBACK: status=$status, msg=$msg")

                if (status == PackageInstaller.STATUS_SUCCESS) {
                    val prefs = context.getSharedPreferences("dshpartner_update", Context.MODE_PRIVATE)
                    val currentVersion = try {
                        context.packageManager.getPackageInfo(context.packageName, 0).longVersionCode
                    } catch (e: Exception) {
                        -1L
                    }
                    // commit() 而非 apply()，与 manager 一致
                    prefs.edit()
                        .putString("last_install_result", "success:$currentVersion")
                        .commit()
                    logToFile(context, "INFO", "INSTALL_CALLBACK: success, wrote last_install_result=success:$currentVersion")
                }

                if (status == PackageInstaller.STATUS_PENDING_USER_ACTION) {
                    val confirmIntent = intent.getParcelableExtra<Intent>(Intent.EXTRA_INTENT)
                    if (confirmIntent != null) {
                        confirmIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        try {
                            context.startActivity(confirmIntent)
                            logToFile(context, "INFO", "Install confirmation dialog launched")
                        } catch (e: Exception) {
                            logToFile(context, "ERROR", "Confirmation launch failed: ${e.message}")
                        }
                    }
                }
            }
            Intent.ACTION_MY_PACKAGE_REPLACED == action -> {
                logToFile(context, "INFO", "MY_PACKAGE_REPLACED received")
                bestEffortLaunch(context)
                showNotification(context)
            }
            (Intent.ACTION_PACKAGE_REPLACED == action || Intent.ACTION_PACKAGE_ADDED == action)
                    && intent.data?.schemeSpecificPart == context.packageName -> {
                logToFile(context, "INFO", "PACKAGE_REPLACED/ADDED for my package")
                bestEffortLaunch(context)
            }
        }
    }

    private fun bestEffortLaunch(context: Context) {
        try {
            val launch = context.packageManager.getLaunchIntentForPackage(context.packageName)
            if (launch != null) {
                launch.addFlags(
                    Intent.FLAG_ACTIVITY_NEW_TASK
                            or Intent.FLAG_ACTIVITY_CLEAR_TOP
                            or Intent.FLAG_ACTIVITY_SINGLE_TOP
                )
                context.startActivity(launch)
                logToFile(context, "INFO", "bestEffortLaunch: startActivity called")
            }
        } catch (e: Exception) {
            logToFile(context, "WARN", "bestEffortLaunch failed: ${e.javaClass.simpleName}: ${e.message}")
        }
    }

    private fun showNotification(context: Context) {
        try {
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val channel = NotificationChannel(
                    CHANNEL_ID,
                    "更新完成",
                    NotificationManager.IMPORTANCE_HIGH
                ).apply {
                    description = "应用更新完成后打开"
                    lockscreenVisibility = NotificationCompat.VISIBILITY_PUBLIC
                    enableVibration(true)
                }
                nm.createNotificationChannel(channel)
            }

            val launch = context.packageManager.getLaunchIntentForPackage(context.packageName)
            val contentIntent = launch?.let {
                PendingIntent.getActivity(
                    context,
                    0,
                    it.apply {
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                    },
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
                )
            }

            val notification = NotificationCompat.Builder(context, CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_stat_dsh)
                .setContentTitle("伙伴 已更新")
                .setContentText("新版本已安装完成，点击打开")
                .setAutoCancel(true)
                .setPriority(NotificationCompat.PRIORITY_HIGH)
                .setCategory(NotificationCompat.CATEGORY_STATUS)
                .setContentIntent(contentIntent)
                .setTimeoutAfter(30000)
                .build()

            nm.notify(NOTIFICATION_ID, notification)
            logToFile(context, "INFO", "Notification posted (clickable fallback)")
        } catch (e: Exception) {
            logToFile(context, "ERROR", "showNotification failed: ${e.message}")
        }
    }
}
