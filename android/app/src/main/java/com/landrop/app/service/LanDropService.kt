package com.landrop.app.service

import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import com.landrop.app.R
import com.landrop.app.controller.LanDropController
import com.landrop.app.ui.MainActivity

class LanDropService : Service() {

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            LanDropController.shared.stopReceivingService()
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf()
            return START_NOT_STICKY
        }

        val ctrl = LanDropController.shared
        if (intent?.action == ACTION_DISPATCH_SEND) {
            val host = intent.getStringExtra(EXTRA_HOST)
            val port = intent.getIntExtra(EXTRA_PORT, 53317)
            val deviceId = intent.getStringExtra(EXTRA_DEVICE_ID) ?: ""
            val deviceName = intent.getStringExtra(EXTRA_DEVICE_NAME) ?: host ?: "Device"
            val fp = intent.getStringExtra(EXTRA_FINGERPRINT)
            val uris = mutableListOf<android.net.Uri>()
            val clip = intent.clipData
            if (clip != null) {
                for (i in 0 until clip.itemCount) {
                    clip.getItemAt(i).uri?.let { uris.add(it) }
                }
            }
            if (host != null && uris.isNotEmpty()) {
                val peer = com.landrop.app.model.DiscoveredPeer(
                    deviceId = deviceId,
                    deviceName = deviceName,
                    deviceType = com.landrop.app.model.DeviceType.UNKNOWN,
                    host = host,
                    port = port,
                    fingerprint = fp
                )
                ctrl.sendFilesInBackground(uris, peer)
            }
        }
        val port = ctrl.store.settings.value.listenPort
        val openIntent = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java).apply {
                this.flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val stopIntent = PendingIntent.getService(
            this,
            1,
            Intent(this, LanDropService::class.java).apply { action = ACTION_STOP },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val notif = NotificationCompat.Builder(this, LanDropController.CHANNEL_SERVICE)
            .setSmallIcon(R.drawable.ic_tile_landrop)
            .setContentTitle("LanDrop 后台服务运行中")
            .setContentText("端口 $port · 白名单设备可自动发送文件到本机")
            .setOngoing(true)
            .setSilent(true)
            .setContentIntent(openIntent)
            .addAction(0, "停止接收", stopIntent)
            .build()

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(
                LanDropController.FOREGROUND_NOTIF_ID,
                notif,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
            )
        } else {
            startForeground(LanDropController.FOREGROUND_NOTIF_ID, notif)
        }

        return START_STICKY
    }

    companion object {
        private const val ACTION_STOP = "com.landrop.app.ACTION_STOP_SERVICE"
        private const val ACTION_DISPATCH_SEND = "com.landrop.app.ACTION_DISPATCH_SEND"
        private const val EXTRA_HOST = "host"
        private const val EXTRA_PORT = "port"
        private const val EXTRA_DEVICE_ID = "deviceId"
        private const val EXTRA_DEVICE_NAME = "deviceName"
        private const val EXTRA_FINGERPRINT = "fingerprint"

        fun start(context: Context) {
            val intent = Intent(context, LanDropService::class.java)
            runCatching { ContextCompat.startForegroundService(context, intent) }
        }

        fun dispatchSendUris(
            context: Context,
            uris: List<android.net.Uri>,
            peer: com.landrop.app.model.DiscoveredPeer
        ) {
            if (uris.isEmpty()) return
            val intent = Intent(context, LanDropService::class.java).apply {
                action = ACTION_DISPATCH_SEND
                putExtra(EXTRA_HOST, peer.host)
                putExtra(EXTRA_PORT, peer.port)
                putExtra(EXTRA_DEVICE_ID, peer.deviceId)
                putExtra(EXTRA_DEVICE_NAME, peer.deviceName)
                putExtra(EXTRA_FINGERPRINT, peer.fingerprint)
                val clip = android.content.ClipData.newRawUri("landrop", uris.first())
                for (i in 1 until uris.size) {
                    clip.addItem(android.content.ClipData.Item(uris[i]))
                }
                clipData = clip
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            runCatching { ContextCompat.startForegroundService(context, intent) }
                .onFailure {
                    // Fallback: run directly in controller scope if OEM restricted background FGS start
                    LanDropController.shared.sendFilesInBackground(uris, peer)
                }
        }

        fun syncServiceState(context: Context, isReceiving: Boolean, hasActiveSends: Boolean) {
            if (!isReceiving && !hasActiveSends) {
                context.stopService(Intent(context, LanDropService::class.java))
            }
        }
    }
}
