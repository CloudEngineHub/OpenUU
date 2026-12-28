package ren.onekb.openuu

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.util.Log
import androidx.core.app.NotificationCompat

/**
 * Lightweight 5-minute Foreground Service keeping an active OpenUU Controller session alive
 * across temporary app switches or screen-off (Doze / OEM freezer protection).
 * Automatically stops itself and releases all partial WakeLocks at the 5-minute deadline.
 */
class ControllerKeepAliveService : Service() {

    companion object {
        private const val TAG = "OpenUUCtrlKeepAlive"
        private const val CHANNEL_ID = "openuu_controller_keepalive_channel"
        private const val NOTIF_ID = 39483
        const val KEEP_ALIVE_TIMEOUT_MS = 5 * 60 * 1000L

        const val ACTION_START = "ren.onekb.openuu.action.START_CTRL_KEEPALIVE"
        const val ACTION_STOP = "ren.onekb.openuu.action.STOP_CTRL_KEEPALIVE"
        private const val EXTRA_HOST_NAME = "extra_host_name"

        fun start(context: Context, hostName: String) {
            if (BuildConfig.OPENUU_PLAY) return
            runCatching {
                val intent = Intent(context, ControllerKeepAliveService::class.java).apply {
                    action = ACTION_START
                    putExtra(EXTRA_HOST_NAME, hostName)
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
            }.onFailure { err ->
                Log.w(TAG, "Unable to start ControllerKeepAliveService", err)
            }
        }

        fun stop(context: Context) {
            if (BuildConfig.OPENUU_PLAY) return
            runCatching {
                context.stopService(Intent(context, ControllerKeepAliveService::class.java))
            }
        }
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private val autoStopRunnable = Runnable {
        Log.i(TAG, "5-minute background keepalive window reached; stopping service")
        releaseLocks()
        stopSelf()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        ensureChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (BuildConfig.OPENUU_PLAY || intent?.action == ACTION_STOP) {
            releaseLocks()
            stopSelf()
            return START_NOT_STICKY
        }

        val hostName = intent?.getStringExtra(EXTRA_HOST_NAME)?.trim().orEmpty().ifEmpty { "Host" }
        val notif = buildNotification(hostName)
        runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(NOTIF_ID, notif, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
            } else {
                startForeground(NOTIF_ID, notif)
            }
        }.onFailure { err ->
            Log.w(TAG, "startForeground denied", err)
            stopSelf()
            return START_NOT_STICKY
        }

        acquireLocksForFiveMinutes()
        mainHandler.removeCallbacks(autoStopRunnable)
        mainHandler.postDelayed(autoStopRunnable, KEEP_ALIVE_TIMEOUT_MS + 3_000L)
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        mainHandler.removeCallbacks(autoStopRunnable)
        releaseLocks()
        super.onDestroy()
    }

    private fun acquireLocksForFiveMinutes() {
        runCatching {
            if (wakeLock?.isHeld != true) {
                val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
                wakeLock = pm?.newWakeLock(
                    PowerManager.PARTIAL_WAKE_LOCK,
                    "OpenUU::ControllerKeepAlive5Min"
                )?.apply {
                    setReferenceCounted(false)
                    acquire(KEEP_ALIVE_TIMEOUT_MS + 5_000L)
                }
            }
        }
        runCatching {
            if (wifiLock?.isHeld != true) {
                val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
                @Suppress("DEPRECATION")
                val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    WifiManager.WIFI_MODE_FULL_LOW_LATENCY
                } else {
                    WifiManager.WIFI_MODE_FULL_HIGH_PERF
                }
                wifiLock = wm?.createWifiLock(mode, "OpenUU::ControllerWifi5Min")?.apply {
                    setReferenceCounted(false)
                    acquire()
                }
            }
        }
    }

    private fun releaseLocks() {
        runCatching {
            wakeLock?.let { if (it.isHeld) it.release() }
        }
        wakeLock = null
        runCatching {
            wifiLock?.let { if (it.isHeld) it.release() }
        }
        wifiLock = null
    }

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
            val ch = NotificationChannel(
                CHANNEL_ID,
                L10n.t("reconnect.keepalive_channel"),
                NotificationManager.IMPORTANCE_LOW
            ).apply {
                setShowBadge(false)
                enableVibration(false)
                setSound(null, null)
            }
            nm.createNotificationChannel(ch)
        }
    }

    private fun buildNotification(hostName: String): Notification {
        val openIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val piFlags = PendingIntent.FLAG_UPDATE_CURRENT or
            (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0)
        val contentPi = PendingIntent.getActivity(this, 101, openIntent, piFlags)

        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_notify_sync)
            .setContentTitle(L10n.t("reconnect.keepalive_title", hostName))
            .setContentText(L10n.t("reconnect.keepalive_body"))
            .setContentIntent(contentPi)
            .setOngoing(true)
            .setSilent(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .build()
    }
}
