// SPDX-License-Identifier: AGPL-3.0-or-later
package space.opensocial.rarounic

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.app.ActivityCompat
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * Lightweight native Android notification bridge using AndroidX [NotificationCompat]
 * (zero third-party notification SDK bloat, works on both foreground [MainActivity]
 * and headless [RarounicUnifiedPushService] engines).
 */
object RarounicNotificationHelper {
    private const val CHANNEL = "space.opensocial.rarounic/notifications"
    const val NOTIFICATION_CHANNEL_ID = "rarounic_push_notifications"
    const val EXTRA_PUSH_PAYLOAD = "rarounic_push_payload"
    const val REQ_POST_NOTIFICATIONS = 4107

    @Volatile
    private var activeActivity: Activity? = null

    @Volatile
    private var foregroundChannel: MethodChannel? = null

    @Volatile
    private var pendingPermissionResult: MethodChannel.Result? = null

    @Volatile
    private var pendingLaunchPayload: String? = null

    fun attachActivity(activity: Activity?) {
        activeActivity = activity
    }

    fun detachActivity(activity: Activity) {
        if (activeActivity === activity) {
            activeActivity = null
        }
    }

    fun handleLaunchIntent(intent: Intent?, deliverImmediately: Boolean = false) {
        val payload = intent?.getStringExtra(EXTRA_PUSH_PAYLOAD)
        if (payload.isNullOrEmpty()) return
        intent.removeExtra(EXTRA_PUSH_PAYLOAD)
        if (deliverImmediately && foregroundChannel != null) {
            foregroundChannel?.invokeMethod("onNotificationTap", payload)
        } else {
            pendingLaunchPayload = payload
        }
    }

    fun onRequestPermissionsResult(requestCode: Int, grantResults: IntArray): Boolean {
        if (requestCode != REQ_POST_NOTIFICATIONS) return false
        val granted = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        val callback = pendingPermissionResult
        pendingPermissionResult = null
        callback?.success(granted)
        return true
    }

    fun registerChannel(
        flutterEngine: FlutterEngine,
        context: Context,
        isForeground: Boolean,
    ) {
        val appContext = context.applicationContext
        val methodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
        if (isForeground) {
            foregroundChannel = methodChannel
        }
        methodChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "ensureChannel" -> {
                    val name = call.argument<String>("name") ?: "Benachrichtigungen"
                    val desc = call.argument<String>("description") ?: ""
                    ensureChannel(appContext, name, desc)
                    result.success(true)
                }
                "areNotificationsEnabled" -> {
                    result.success(areNotificationsEnabled(appContext))
                }
                "requestPermission" -> {
                    requestPermission(appContext, result)
                }
                "showNotification" -> {
                    val id = call.argument<Int>("id") ?: 1
                    val title = call.argument<String>("title") ?: "Rarounic"
                    val body = call.argument<String>("body") ?: ""
                    val payload = call.argument<String>("payload") ?: "notifications"
                    val channelName = call.argument<String>("channelName") ?: "Benachrichtigungen"
                    val channelDesc = call.argument<String>("channelDescription") ?: ""
                    try {
                        showNotification(
                            context = appContext,
                            id = id,
                            title = title,
                            body = body,
                            payload = payload,
                            channelName = channelName,
                            channelDesc = channelDesc,
                        )
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("NOTIF_ERROR", e.message ?: "Notification failed", null)
                    }
                }
                "consumeLaunchPayload" -> {
                    val payload = pendingLaunchPayload
                    pendingLaunchPayload = null
                    result.success(payload)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun ensureChannel(context: Context, name: String, description: String) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val mgr = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                ?: return
            val channel = NotificationChannel(
                NOTIFICATION_CHANNEL_ID,
                name,
                NotificationManager.IMPORTANCE_HIGH,
            ).apply {
                this.description = description
            }
            mgr.createNotificationChannel(channel)
        }
    }

    private fun areNotificationsEnabled(context: Context): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val perm = ContextCompat.checkSelfPermission(
                context,
                Manifest.permission.POST_NOTIFICATIONS,
            )
            if (perm != PackageManager.PERMISSION_GRANTED) return false
        }
        return NotificationManagerCompat.from(context).areNotificationsEnabled()
    }

    private fun requestPermission(context: Context, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            result.success(NotificationManagerCompat.from(context).areNotificationsEnabled())
            return
        }
        val already = ContextCompat.checkSelfPermission(
            context,
            Manifest.permission.POST_NOTIFICATIONS,
        ) == PackageManager.PERMISSION_GRANTED
        if (already) {
            result.success(true)
            return
        }
        val activity = activeActivity
        if (activity == null) {
            result.success(false)
            return
        }
        pendingPermissionResult?.success(false)
        pendingPermissionResult = result
        ActivityCompat.requestPermissions(
            activity,
            arrayOf(Manifest.permission.POST_NOTIFICATIONS),
            REQ_POST_NOTIFICATIONS,
        )
    }

    @SuppressLint("MissingPermission")
    private fun showNotification(
        context: Context,
        id: Int,
        title: String,
        body: String,
        payload: String,
        channelName: String,
        channelDesc: String,
    ) {
        if (!areNotificationsEnabled(context)) return
        ensureChannel(context, channelName, channelDesc)

        val launchIntent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            putExtra(EXTRA_PUSH_PAYLOAD, payload)
        }
        val pendingFlags = PendingIntent.FLAG_UPDATE_CURRENT or
            (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0)
        val pendingIntent = PendingIntent.getActivity(
            context,
            id,
            launchIntent,
            pendingFlags,
        )

        val notification = NotificationCompat.Builder(context, NOTIFICATION_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_rarounic)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setAutoCancel(true)
            .setContentIntent(pendingIntent)
            .build()

        NotificationManagerCompat.from(context).notify(id, notification)
    }
}
