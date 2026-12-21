package com.landrop.app.storage

import android.content.Context
import com.landrop.app.model.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

class PersistenceStore(context: Context) {
    private val baseDir = File(context.filesDir, "landrop").apply { mkdirs() }
    val partialDir = File(baseDir, "partials").apply { mkdirs() }

    private val settingsFile = File(baseDir, "settings.json")
    private val trustedFile = File(baseDir, "trusted_devices.json")
    private val manualFile = File(baseDir, "manual_endpoints.json")
    private val historyFile = File(baseDir, "transfer_history.json")

    private val _settings = MutableStateFlow(loadSettings())
    val settings: StateFlow<AppSettings> = _settings.asStateFlow()

    private val _trustedDevices = MutableStateFlow(loadTrustedDevices())
    val trustedDevices: StateFlow<List<TrustedDevice>> = _trustedDevices.asStateFlow()

    private val _manualEndpoints = MutableStateFlow(loadManualEndpoints())
    val manualEndpoints: StateFlow<List<ManualEndpoint>> = _manualEndpoints.asStateFlow()

    private val _transferHistory = MutableStateFlow(loadHistory())
    val transferHistory: StateFlow<List<TransferRecord>> = _transferHistory.asStateFlow()

    @Synchronized
    fun updateSettings(transform: (AppSettings) -> AppSettings) {
        val next = transform(_settings.value)
        _settings.value = next
        saveSettings(next)
    }

    fun trustedDevice(deviceId: String): TrustedDevice? =
        _trustedDevices.value.firstOrNull { it.id == deviceId }

    fun isTrusted(deviceId: String, fingerprint: String): Boolean {
        val dev = trustedDevice(deviceId) ?: return false
        return dev.fingerprint.equals(fingerprint, ignoreCase = true)
    }

    @Synchronized
    fun upsertTrustedDevice(
        deviceId: String,
        name: String,
        type: DeviceType,
        fingerprint: String,
        host: String?,
        port: Int
    ) {
        val now = System.currentTimeMillis()
        val list = _trustedDevices.value.toMutableList()
        val idx = list.indexOfFirst { it.id == deviceId }
        if (idx >= 0) {
            val cur = list[idx]
            list[idx] = cur.copy(
                originalName = name,
                deviceType = type,
                fingerprint = fingerprint.lowercase(),
                lastHost = host?.takeIf { it.isNotBlank() } ?: cur.lastHost,
                lastPort = if (port > 0) port else cur.lastPort,
                lastSeenAt = now
            )
        } else {
            list.add(
                0,
                TrustedDevice(
                    id = deviceId,
                    originalName = name,
                    deviceType = type,
                    fingerprint = fingerprint.lowercase(),
                    lastHost = host,
                    lastPort = if (port > 0) port else 53317,
                    autoReceive = true,
                    notifyOnOnline = false,
                    addedAt = now,
                    lastSeenAt = now
                )
            )
        }
        _trustedDevices.value = list
        saveTrustedDevices(list)
    }

    @Synchronized
    fun updateTrustedDevice(device: TrustedDevice) {
        val list = _trustedDevices.value.toMutableList()
        val idx = list.indexOfFirst { it.id == device.id }
        if (idx >= 0) {
            list[idx] = device
            _trustedDevices.value = list
            saveTrustedDevices(list)
        }
    }

    @Synchronized
    fun removeTrustedDevice(deviceId: String) {
        val list = _trustedDevices.value.filterNot { it.id == deviceId }
        _trustedDevices.value = list
        saveTrustedDevices(list)
    }

    @Synchronized
    fun addManualEndpoint(
        host: String,
        port: Int,
        label: String? = null,
        deviceId: String? = null,
        deviceName: String? = null
    ) {
        val trimmed = host.trim()
        if (trimmed.isEmpty() || port !in 1..65535) return
        val list = _manualEndpoints.value.toMutableList()
        val idx = list.indexOfFirst { it.host == trimmed && it.port == port }
        if (idx >= 0) {
            val cur = list[idx]
            list[idx] = cur.copy(
                label = label ?: cur.label,
                lastKnownDeviceId = deviceId ?: cur.lastKnownDeviceId,
                lastKnownName = deviceName ?: cur.lastKnownName
            )
        } else {
            list.add(
                0,
                ManualEndpoint(
                    host = trimmed,
                    port = port,
                    label = label,
                    lastKnownDeviceId = deviceId,
                    lastKnownName = deviceName
                )
            )
        }
        _manualEndpoints.value = list
        saveManualEndpoints(list)
    }

    @Synchronized
    fun removeManualEndpoint(id: String) {
        val list = _manualEndpoints.value.filterNot { it.id == id }
        _manualEndpoints.value = list
        saveManualEndpoints(list)
    }

    @Synchronized
    fun upsertTransfer(record: TransferRecord, persist: Boolean = true) {
        val list = _transferHistory.value.toMutableList()
        val idx = list.indexOfFirst { it.id == record.id }
        if (idx >= 0) {
            list[idx] = record
        } else {
            list.add(0, record)
            if (list.size > 200) {
                list.subList(200, list.size).clear()
            }
        }
        _transferHistory.value = list
        if (persist) {
            saveHistory(list)
        }
    }

    @Synchronized
    fun clearCompletedHistory() {
        val list = _transferHistory.value.filterNot {
            it.status == TransferStatus.COMPLETED ||
                it.status == TransferStatus.CANCELLED ||
                it.status == TransferStatus.DECLINED
        }
        _transferHistory.value = list
        saveHistory(list)
    }

    fun partialFile(transferId: String, itemId: String): File {
        val safeTid = transferId.replace("/", "_")
        val safeItem = itemId.replace("/", "_")
        return File(partialDir, "${safeTid}__${safeItem}.part")
    }

    // MARK: - JSON Serialization

    private fun loadSettings(): AppSettings {
        if (!settingsFile.exists()) return AppSettings()
        return runCatching {
            val j = JSONObject(settingsFile.readText())
            val def = AppSettings()
            AppSettings(
                deviceName = j.optString("deviceName", def.deviceName),
                listenPort = j.optInt("listenPort", def.listenPort),
                autoReceiveFromWhitelist = j.optBoolean("autoReceiveFromWhitelist", true),
                clipboardSyncEnabled = j.optBoolean("clipboardSyncEnabled", true),
                autoCopyReceivedText = j.optBoolean("autoCopyReceivedText", true),
                silentNotifications = j.optBoolean("silentNotifications", true),
                notifyOnDeviceOnline = j.optBoolean("notifyOnDeviceOnline", false),
                bypassTunForLan = j.optBoolean("bypassTunForLan", true),
                relayEnabled = j.optBoolean("relayEnabled", false),
                relayHost = j.optString("relayHost", ""),
                relayPort = j.optInt("relayPort", 53319),
                relayToken = j.optString("relayToken", "")
            )
        }.getOrDefault(AppSettings())
    }

    private fun saveSettings(s: AppSettings) {
        val j = JSONObject().apply {
            put("deviceName", s.deviceName)
            put("listenPort", s.listenPort)
            put("autoReceiveFromWhitelist", s.autoReceiveFromWhitelist)
            put("clipboardSyncEnabled", s.clipboardSyncEnabled)
            put("autoCopyReceivedText", s.autoCopyReceivedText)
            put("silentNotifications", s.silentNotifications)
            put("notifyOnDeviceOnline", s.notifyOnDeviceOnline)
            put("bypassTunForLan", s.bypassTunForLan)
            put("relayEnabled", s.relayEnabled)
            put("relayHost", s.relayHost)
            put("relayPort", s.relayPort)
            put("relayToken", s.relayToken)
        }
        writeAtomic(settingsFile, j.toString(2))
    }

    private fun loadTrustedDevices(): List<TrustedDevice> {
        if (!trustedFile.exists()) return emptyList()
        return runCatching {
            val arr = JSONArray(trustedFile.readText())
            (0 until arr.length()).map { i ->
                val j = arr.getJSONObject(i)
                TrustedDevice(
                    id = j.getString("id"),
                    originalName = j.optString("originalName", "Device"),
                    customAlias = j.optString("customAlias", "").takeIf { it.isNotEmpty() },
                    deviceType = DeviceType.fromWire(j.optString("deviceType")),
                    fingerprint = j.getString("fingerprint"),
                    lastHost = j.optString("lastHost", "").takeIf { it.isNotEmpty() },
                    lastPort = j.optInt("lastPort", 53317),
                    autoReceive = j.optBoolean("autoReceive", true),
                    notifyOnOnline = j.optBoolean("notifyOnOnline", false),
                    addedAt = j.optLong("addedAt", System.currentTimeMillis()),
                    lastSeenAt = j.optLong("lastSeenAt", System.currentTimeMillis())
                )
            }
        }.getOrDefault(emptyList())
    }

    private fun saveTrustedDevices(list: List<TrustedDevice>) {
        val arr = JSONArray()
        for (d in list) {
            arr.put(JSONObject().apply {
                put("id", d.id)
                put("originalName", d.originalName)
                put("customAlias", d.customAlias ?: "")
                put("deviceType", d.deviceType.wireValue)
                put("fingerprint", d.fingerprint)
                put("lastHost", d.lastHost ?: "")
                put("lastPort", d.lastPort)
                put("autoReceive", d.autoReceive)
                put("notifyOnOnline", d.notifyOnOnline)
                put("addedAt", d.addedAt)
                put("lastSeenAt", d.lastSeenAt)
            })
        }
        writeAtomic(trustedFile, arr.toString(2))
    }

    private fun loadManualEndpoints(): List<ManualEndpoint> {
        if (!manualFile.exists()) return emptyList()
        return runCatching {
            val arr = JSONArray(manualFile.readText())
            (0 until arr.length()).map { i ->
                val j = arr.getJSONObject(i)
                ManualEndpoint(
                    host = j.getString("host"),
                    port = j.optInt("port", 53317),
                    label = j.optString("label", "").takeIf { it.isNotEmpty() },
                    lastKnownDeviceId = j.optString("lastKnownDeviceId", "").takeIf { it.isNotEmpty() },
                    lastKnownName = j.optString("lastKnownName", "").takeIf { it.isNotEmpty() },
                    addedAt = j.optLong("addedAt", System.currentTimeMillis())
                )
            }
        }.getOrDefault(emptyList())
    }

    private fun saveManualEndpoints(list: List<ManualEndpoint>) {
        val arr = JSONArray()
        for (e in list) {
            arr.put(JSONObject().apply {
                put("host", e.host)
                put("port", e.port)
                put("label", e.label ?: "")
                put("lastKnownDeviceId", e.lastKnownDeviceId ?: "")
                put("lastKnownName", e.lastKnownName ?: "")
                put("addedAt", e.addedAt)
            })
        }
        writeAtomic(manualFile, arr.toString(2))
    }

    private fun loadHistory(): List<TransferRecord> {
        if (!historyFile.exists()) return emptyList()
        return runCatching {
            val arr = JSONArray(historyFile.readText())
            (0 until arr.length()).map { i ->
                val j = arr.getJSONObject(i)
                val itemsArr = j.optJSONArray("items") ?: JSONArray()
                val items = (0 until itemsArr.length()).map { k ->
                    val ij = itemsArr.getJSONObject(k)
                    TransferFileSnapshot(
                        itemId = ij.getString("itemId"),
                        fileName = ij.getString("fileName"),
                        relativePath = ij.optString("relativePath", ij.getString("fileName")),
                        size = ij.optLong("size", 0L),
                        transferredBytes = ij.optLong("transferredBytes", 0L),
                        sha256 = ij.optString("sha256", "").takeIf { it.isNotEmpty() },
                        localUri = ij.optString("localUri", "").takeIf { it.isNotEmpty() },
                        savedDisplayPath = ij.optString("savedDisplayPath", "").takeIf { it.isNotEmpty() }
                    )
                }
                TransferRecord(
                    id = j.getString("id"),
                    direction = TransferDirection.valueOf(j.optString("direction", "SEND")),
                    kind = TransferKind.valueOf(j.optString("kind", "FILES")),
                    peerDeviceId = j.optString("peerDeviceId", ""),
                    peerName = j.optString("peerName", ""),
                    peerHost = j.optString("peerHost", ""),
                    peerPort = j.optInt("peerPort", 53317),
                    peerFingerprint = j.optString("peerFingerprint", "").takeIf { it.isNotEmpty() },
                    items = items,
                    textPreview = j.optString("textPreview", "").takeIf { it.isNotEmpty() },
                    totalBytes = j.optLong("totalBytes", 0L),
                    transferredBytes = j.optLong("transferredBytes", 0L),
                    status = TransferStatus.valueOf(j.optString("status", "COMPLETED")),
                    errorMessage = j.optString("errorMessage", "").takeIf { it.isNotEmpty() },
                    startedAt = j.optLong("startedAt", System.currentTimeMillis()),
                    finishedAt = if (j.has("finishedAt") && !j.isNull("finishedAt")) j.optLong("finishedAt") else null,
                    speedBytesPerSec = j.optDouble("speedBytesPerSec", 0.0)
                )
            }
        }.getOrDefault(emptyList())
    }

    private fun saveHistory(list: List<TransferRecord>) {
        val arr = JSONArray()
        for (r in list) {
            val itemsArr = JSONArray()
            for (it in r.items) {
                itemsArr.put(JSONObject().apply {
                    put("itemId", it.itemId)
                    put("fileName", it.fileName)
                    put("relativePath", it.relativePath)
                    put("size", it.size)
                    put("transferredBytes", it.transferredBytes)
                    put("sha256", it.sha256 ?: "")
                    put("localUri", it.localUri ?: "")
                    put("savedDisplayPath", it.savedDisplayPath ?: "")
                })
            }
            arr.put(JSONObject().apply {
                put("id", r.id)
                put("direction", r.direction.name)
                put("kind", r.kind.name)
                put("peerDeviceId", r.peerDeviceId)
                put("peerName", r.peerName)
                put("peerHost", r.peerHost)
                put("peerPort", r.peerPort)
                put("peerFingerprint", r.peerFingerprint ?: "")
                put("items", itemsArr)
                put("textPreview", r.textPreview ?: "")
                put("totalBytes", r.totalBytes)
                put("transferredBytes", r.transferredBytes)
                put("status", r.status.name)
                put("errorMessage", r.errorMessage ?: "")
                put("startedAt", r.startedAt)
                if (r.finishedAt != null) put("finishedAt", r.finishedAt)
                put("speedBytesPerSec", r.speedBytesPerSec)
            })
        }
        writeAtomic(historyFile, arr.toString(2))
    }

    private fun writeAtomic(target: File, content: String) {
        val tmp = File(target.parentFile, "${target.name}.tmp")
        tmp.writeText(content)
        tmp.renameTo(target)
    }
}
