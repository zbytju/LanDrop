package com.landrop.app.model

import android.os.Build

enum class DeviceType(val wireValue: String, val displayLabel: String) {
    MACOS("macos", "Mac"),
    ANDROID("android", "Android"),
    UNKNOWN("unknown", "设备");

    companion object {
        fun fromWire(value: String?): DeviceType =
            entries.firstOrNull { it.wireValue.equals(value, ignoreCase = true) } ?: UNKNOWN
    }
}

enum class DiscoverySource {
    MDNS, MANUAL_IP, QR_CODE, INCOMING
}

data class TrustedDevice(
    val id: String,
    val originalName: String,
    val customAlias: String? = null,
    val deviceType: DeviceType = DeviceType.UNKNOWN,
    val fingerprint: String,
    val lastHost: String? = null,
    val lastPort: Int = 53317,
    val autoReceive: Boolean = true,
    val notifyOnOnline: Boolean = false,
    val addedAt: Long = System.currentTimeMillis(),
    val lastSeenAt: Long = System.currentTimeMillis()
) {
    val displayName: String
        get() = customAlias?.trim()?.takeIf { it.isNotEmpty() } ?: originalName

    val shortFingerprint: String
        get() {
            val p = fingerprint.take(8).uppercase()
            return if (p.length == 8) "${p.substring(0, 4)}-${p.substring(4, 8)}" else p
        }
}

data class ManualEndpoint(
    val host: String,
    val port: Int = 53317,
    val label: String? = null,
    val lastKnownDeviceId: String? = null,
    val lastKnownName: String? = null,
    val addedAt: Long = System.currentTimeMillis()
) {
    val id: String get() = "$host:$port"
}

data class DiscoveredPeer(
    val deviceId: String,
    val deviceName: String,
    val deviceType: DeviceType,
    val host: String,
    val port: Int,
    val fingerprint: String? = null,
    val source: DiscoverySource = DiscoverySource.MDNS,
    val isOnline: Boolean = true,
    val acceptingTransfers: Boolean = true,
    val clipboardEnabled: Boolean = true,
    val lastSeen: Long = System.currentTimeMillis(),
    val viaRelay: Boolean = false
) {
    val id: String get() = deviceId
}

enum class TransferDirection { SEND, RECEIVE }
enum class TransferKind { FILES, TEXT }
enum class TransferStatus {
    PREPARING, WAITING_APPROVAL, IN_PROGRESS, PAUSED, COMPLETED, FAILED, CANCELLED, DECLINED
}

data class TransferFileSnapshot(
    val itemId: String,
    val fileName: String,
    val relativePath: String,
    val size: Long,
    val transferredBytes: Long = 0L,
    val sha256: String? = null,
    val localUri: String? = null,
    val savedDisplayPath: String? = null
)

data class TransferRecord(
    val id: String,
    val direction: TransferDirection,
    val kind: TransferKind,
    val peerDeviceId: String,
    val peerName: String,
    val peerHost: String,
    val peerPort: Int,
    val peerFingerprint: String? = null,
    val items: List<TransferFileSnapshot> = emptyList(),
    val textPreview: String? = null,
    val totalBytes: Long = 0L,
    val transferredBytes: Long = 0L,
    val status: TransferStatus = TransferStatus.PREPARING,
    val errorMessage: String? = null,
    val startedAt: Long = System.currentTimeMillis(),
    val finishedAt: Long? = null,
    val speedBytesPerSec: Double = 0.0
) {
    val progress: Float
        get() = when {
            totalBytes <= 0L -> if (status == TransferStatus.COMPLETED) 1f else 0f
            else -> (transferredBytes.toFloat() / totalBytes.toFloat()).coerceIn(0f, 1f)
        }

    val summaryTitle: String
        get() = when {
            kind == TransferKind.TEXT -> textPreview ?: "文本内容"
            items.size == 1 -> items.first().fileName
            items.isNotEmpty() -> "${items.first().fileName} 等 ${items.size} 项"
            else -> "文件传输"
        }
}

data class AppSettings(
    val deviceName: String = "${Build.MANUFACTURER} ${Build.MODEL}".trim(),
    val listenPort: Int = 53317,
    val autoReceiveFromWhitelist: Boolean = true,
    val clipboardSyncEnabled: Boolean = true,
    val autoCopyReceivedText: Boolean = true,
    val silentNotifications: Boolean = true,
    val notifyOnDeviceOnline: Boolean = false,
    val bypassTunForLan: Boolean = true,
    val relayEnabled: Boolean = false,
    val relayHost: String = "",
    val relayPort: Int = 53319,
    val relayToken: String = ""
)

enum class ApprovalChoice {
    ACCEPT_AND_WHITELIST, ACCEPT_ONCE, DECLINE
}

data class PendingApprovalRequest(
    val id: String,
    val peerDeviceId: String,
    val peerName: String,
    val peerType: DeviceType,
    val peerFingerprint: String,
    val peerHost: String,
    val peerPort: Int,
    val kind: TransferKind,
    val isPairOnly: Boolean,
    val fileSummary: String,
    val totalBytes: Long,
    val fileCount: Int,
    val textPreview: String?,
    val respond: (ApprovalChoice) -> Unit
)

data class QrPairingPayload(
    val v: Int,
    val id: String,
    val name: String,
    val type: String,
    val ips: List<String>,
    val port: Int,
    val fp: String
)

data class PongInfo(
    val deviceId: String,
    val deviceName: String,
    val deviceType: DeviceType,
    val fingerprint: String,
    val isTrusted: Boolean,
    val acceptingTransfers: Boolean,
    val clipboardEnabled: Boolean,
    val viaRelay: Boolean = false
)
