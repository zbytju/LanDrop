package com.landrop.app.controller

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Color
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.core.app.NotificationCompat
import com.google.zxing.BarcodeFormat
import com.google.zxing.qrcode.QRCodeWriter
import com.landrop.app.R
import com.landrop.app.model.*
import com.landrop.app.network.*
import com.landrop.app.security.IdentityManager
import com.landrop.app.service.LanDropService
import com.landrop.app.storage.PersistenceStore
import com.landrop.app.ui.MainActivity
import com.landrop.app.ui.OpenDownloadsActivity
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean

class LanDropController private constructor(private val appContext: Context) {
    val identity = IdentityManager(appContext)
    val store = PersistenceStore(appContext)
    val client = LanDropClient(appContext, identity, store)

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val notifManager = appContext.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

    private val _isReceivingEnabled = MutableStateFlow(false)
    val isReceivingEnabled: StateFlow<Boolean> = _isReceivingEnabled.asStateFlow()

    private val _isServerActive = MutableStateFlow(false)
    val isServerActive: StateFlow<Boolean> = _isServerActive.asStateFlow()

    @Volatile
    private var appInForeground = false

    private val _serverError = MutableStateFlow<String?>(null)
    val serverError: StateFlow<String?> = _serverError.asStateFlow()

    private val _pendingApprovals = MutableStateFlow<List<PendingApprovalRequest>>(emptyList())
    val pendingApprovals: StateFlow<List<PendingApprovalRequest>> = _pendingApprovals.asStateFlow()

    private val _localIps = MutableStateFlow<List<LocalIpInfo>>(emptyList())
    val localIps: StateFlow<List<LocalIpInfo>> = _localIps.asStateFlow()

    private val _toastMessage = MutableStateFlow<String?>(null)
    val toastMessage: StateFlow<String?> = _toastMessage.asStateFlow()

    private val cancelFlags = ConcurrentHashMap<String, AtomicBoolean>()
    private val activeSendCount = ConcurrentHashMap<String, Boolean>()
    private val progressNotifLock = Any()
    private val lastProgressNotifAt = HashMap<String, Long>()
    private val lastProgressNotifKey = HashMap<String, String>()
    private val lastPersistedStatus = ConcurrentHashMap<String, TransferStatus>()

    val discovery: DiscoveryManager = DiscoveryManager(
        context = appContext,
        identity = identity,
        store = store,
        client = client,
        isServerAccepting = { server.isRunning || _isReceivingEnabled.value || appInForeground },
        onTrustedDeviceOnline = { dev, peer ->
            postInfoNotification(
                title = "白名单设备已上线",
                body = "${dev.displayName} (${peer.host}) 已连接到局域网",
                silent = store.settings.value.silentNotifications
            )
        }
    )

    private val server: LanDropServer = LanDropServer(
        context = appContext,
        identity = identity,
        store = store,
        onStateChanged = { running, err ->
            _isServerActive.value = running
            _serverError.value = err
            if (running) {
                discovery.advertiseService(store.settings.value.listenPort, store.settings.value.deviceName)
                discovery.announceOnlineNow()
            } else {
                discovery.stopAdvertising()
            }
            LanDropService.syncServiceState(appContext, _isReceivingEnabled.value, activeSendCount.isNotEmpty())
        },
        onRequestApproval = { req ->
            _pendingApprovals.value = _pendingApprovals.value + req
            postInfoNotification(
                title = "收到来自 ${req.peerName} 的请求",
                body = req.fileSummary,
                silent = false
            )
        },
        onTransferUpdated = { rec ->
            val isActive = rec.status == TransferStatus.PREPARING ||
                rec.status == TransferStatus.WAITING_APPROVAL ||
                rec.status == TransferStatus.IN_PROGRESS
            val prevStatus = lastPersistedStatus[rec.id]
            val shouldPersist = !isActive || prevStatus != rec.status
            if (shouldPersist) {
                lastPersistedStatus[rec.id] = rec.status
            }
            store.upsertTransfer(rec, persist = shouldPersist)
            if (isActive) {
                updateTransferProgressNotification(rec)
            } else {
                cancelTransferProgressNotification(rec.id)
                if (rec.status == TransferStatus.PAUSED) {
                    postInfoNotification(
                        title = "接收已暂停 <- ${rec.peerName}",
                        body = rec.errorMessage ?: "${rec.summaryTitle}（已保留断点可续传）",
                        silent = store.settings.value.silentNotifications
                    )
                }
            }
        },
        onTransferFinished = { rec ->
            lastPersistedStatus.remove(rec.id)
            store.upsertTransfer(rec, persist = true)
            cancelTransferProgressNotification(rec.id)
            if (rec.status == TransferStatus.COMPLETED) {
                val subDir = OpenDownloadsActivity.extractSubDir(rec.items.firstOrNull()?.savedDisplayPath)
                val targetLabel = if (subDir.isEmpty()) "Downloads" else "Downloads/$subDir"
                postInfoNotification(
                    title = "已接收来自 ${rec.peerName} 的文件",
                    body = "${rec.summaryTitle} · 点击打开 $targetLabel 目录",
                    silent = store.settings.value.silentNotifications,
                    contentIntent = openDownloadsPendingIntent(subDir, rec.id.hashCode())
                )
            }
        },
        onTextReceived = { rec, text, copied ->
            store.upsertTransfer(rec)
            val suffix = if (copied) "（已自动复制到剪贴板）" else ""
            postInfoNotification(
                title = "收到来自 ${rec.peerName} 的文本$suffix",
                body = text.take(120),
                silent = store.settings.value.silentNotifications
            )
        }
    )

    init {
        createNotificationChannels()
        refreshLocalIps()
    }

    fun refreshLocalIps() {
        _localIps.value = NetworkInfo.localIPv4Addresses()
    }

    fun setAppInForeground(inForeground: Boolean) {
        appInForeground = inForeground
        if (inForeground) {
            refreshLocalIps()
            if (!server.isRunning) {
                server.start(store.settings.value.listenPort)
            } else {
                discovery.announceOnlineNow()
            }
            discovery.startDiscovery()
        } else {
            if (!_isReceivingEnabled.value) {
                server.stop()
                discovery.stopAdvertising()
                if (activeSendCount.isEmpty()) {
                    discovery.stopDiscovery()
                }
            }
        }
    }

    fun startReceivingService() {
        refreshLocalIps()
        _serverError.value = null
        _isReceivingEnabled.value = true
        LanDropService.start(appContext)
        if (!server.isRunning) {
            server.start(store.settings.value.listenPort)
        } else {
            discovery.announceOnlineNow()
        }
        discovery.startDiscovery()
    }

    fun stopReceivingService() {
        _isReceivingEnabled.value = false
        if (!appInForeground) {
            server.stop()
            discovery.stopAdvertising()
        }
        LanDropService.syncServiceState(appContext, false, activeSendCount.isNotEmpty())
    }

    fun toggleReceivingService() {
        if (_isReceivingEnabled.value) stopReceivingService() else startReceivingService()
    }

    fun restartReceivingIfRunning() {
        if (server.isRunning || _isReceivingEnabled.value || appInForeground) {
            server.start(store.settings.value.listenPort)
        }
    }

    fun resolveApproval(id: String, choice: ApprovalChoice) {
        val list = _pendingApprovals.value
        val target = list.firstOrNull { it.id == id } ?: return
        _pendingApprovals.value = list.filterNot { it.id == id }
        target.respond(choice)
    }

    fun addAndProbeManualIP(
        host: String,
        port: Int,
        label: String?,
        sendPairRequest: Boolean,
        onResult: (Result<PongInfo>) -> Unit
    ) {
        val trimmed = host.trim()
        store.addManualEndpoint(trimmed, port, label)
        scope.launch {
            val result = runCatching {
                val pong = discovery.probeSingleManualIP(trimmed, port)
                store.addManualEndpoint(trimmed, port, label, pong.deviceId, pong.deviceName)
                if (sendPairRequest && !pong.isTrusted) {
                    val (_, resp) = client.pairRequest(trimmed, port, pong.fingerprint)
                    if (resp.optBoolean("accepted", false)) {
                        store.upsertTrustedDevice(
                            deviceId = pong.deviceId,
                            name = pong.deviceName,
                            type = pong.deviceType,
                            fingerprint = pong.fingerprint,
                            host = trimmed,
                            port = port
                        )
                    }
                }
                pong
            }
            withContext(Dispatchers.Main) { onResult(result) }
        }
    }

    fun testRelayConnection(
        host: String,
        port: Int,
        token: String,
        onResult: (Result<Unit>) -> Unit
    ) {
        scope.launch {
            val res = runCatching {
                client.pingRelay(host, port, token, timeoutMs = 3000)
            }
            withContext(Dispatchers.Main) { onResult(res) }
        }
    }

    fun handleScannedQr(rawText: String, onComplete: (String) -> Unit) {
        scope.launch {
            val msg = runCatching {
                val j = JSONObject(rawText)
                if (j.optString("kind") == "relay") {
                    val relayName = j.optString("name", "局域网中继")
                    val relayPort = j.optInt("port", 53319)
                    val relayToken = j.optString("token", "")
                    val ipsArr = j.optJSONArray("ips") ?: JSONArray()
                    val ips = (0 until ipsArr.length()).map { ipsArr.getString(it) }
                    if (ips.isEmpty()) error("中继二维码未包含可用 IP 地址")

                    showToast("正在验证中继节点 $relayName (${ips.first()}:$relayPort)…")
                    val probes = ips.map { ip ->
                        async { ip to runCatching { client.pingRelay(ip, relayPort, relayToken, timeoutMs = 3000) } }
                    }.awaitAll()
                    val okIp = probes.firstOrNull { it.second.isSuccess }?.first
                    val chosen = okIp ?: ips.first()

                    store.updateSettings {
                        it.copy(
                            relayEnabled = true,
                            relayHost = chosen,
                            relayPort = relayPort,
                            relayToken = relayToken
                        )
                    }
                    discovery.probeManualEndpointsNow()
                    if (okIp != null) {
                        "已启用局域网中继：$relayName ($okIp:$relayPort)"
                    } else {
                        val err = probes.firstOrNull()?.second?.exceptionOrNull()?.message ?: "连接超时"
                        "已保存中继配置 ($chosen:$relayPort)，但测试未通：$err"
                    }
                } else {
                    val deviceId = j.getString("id")
                    val name = j.optString("name", "Mac")
                    val type = DeviceType.fromWire(j.optString("type"))
                    val port = j.optInt("port", 53317)
                    val fp = j.getString("fp")
                    val ipsArr = j.optJSONArray("ips") ?: JSONArray()
                    val ips = (0 until ipsArr.length()).map { ipsArr.getString(it) }
                    if (ips.isEmpty()) error("二维码中未包含可用 IP 地址")

                    showToast("正在连接 $name (${ips.first()}:$port)…")

                    // Probe all IPs in parallel with generous 3.5s timeout and keep diagnostics
                    val probeResults = ips.map { ip ->
                        async {
                            ip to runCatching {
                                client.ping(ip, port, expectedFingerprint = fp, timeoutMs = 3500)
                            }
                        }
                    }.awaitAll()

                    val successPair = probeResults.firstOrNull { it.second.isSuccess }
                    val connectedHost = successPair?.first
                    val pong = successPair?.second?.getOrNull()
                    val chosenHost = connectedHost ?: ips.first()

                    store.addManualEndpoint(chosenHost, port, label = name, deviceId = deviceId, deviceName = name)
                    store.upsertTrustedDevice(deviceId, name, type, fp, chosenHost, port)

                    if (connectedHost != null && pong != null) {
                        discovery.probeManualEndpointsNow()
                        val routeNote = if (pong.viaRelay) "（经中继连通）" else ""
                        if (pong.isTrusted) {
                            "已连接白名单设备：$name ($connectedHost:$port)$routeNote"
                        } else {
                            showToast("已连通 $name$routeNote，请在对方屏幕上点击“接受并加入白名单”…")
                            val pairRes = runCatching { client.pairRequest(connectedHost, port, fp) }
                            pairRes.fold(
                                onSuccess = { (_, resp) ->
                                    if (resp.optBoolean("accepted", false)) {
                                        "配对成功！已与 $name 互认白名单$routeNote"
                                    } else {
                                        resp.optString("reason", "对方拒绝了配对请求")
                                    }
                                },
                                onFailure = { err ->
                                    "已添加 $name ($connectedHost:$port)，等待配对超时：${err.message}"
                                }
                            )
                        }
                    } else {
                        val firstErr = probeResults.firstOrNull()?.second?.exceptionOrNull()?.message ?: "连接超时"
                        "已保存 $name ($chosenHost:$port)，但当前无法连通：$firstErr"
                    }
                }
            }.getOrElse { "无法识别二维码：${it.message}" }

            showToast(msg)
            withContext(Dispatchers.Main) { onComplete(msg) }
        }
    }

    fun sendPairRequest(peer: DiscoveredPeer) {
        scope.launch {
            runCatching {
                val (ack, resp) = client.pairRequest(peer.host, peer.port, peer.fingerprint)
                if (resp.optBoolean("accepted", false)) {
                    store.upsertTrustedDevice(
                        deviceId = ack.getString("deviceId"),
                        name = ack.optString("deviceName", peer.deviceName),
                        type = DeviceType.fromWire(ack.optString("deviceType")),
                        fingerprint = ack.getString("fingerprint"),
                        host = peer.host,
                        port = peer.port
                    )
                    showToast("已与 ${peer.deviceName} 建立白名单信任")
                } else {
                    showToast(resp.optString("reason", "对方拒绝了配对"))
                }
            }.onFailure {
                showToast("配对失败：${it.message}")
            }
        }
    }

    fun sendFilesInBackground(uris: List<Uri>, peer: DiscoveredPeer, existingTransferId: String? = null) {
        if (uris.isEmpty()) return
        val transferId = existingTransferId ?: UUID.randomUUID().toString().lowercase()
        val trusted = store.trustedDevice(peer.deviceId)
        val displayName = trusted?.displayName ?: peer.deviceName
        val expectedFp = trusted?.fingerprint ?: peer.fingerprint

        val cancelFlag = AtomicBoolean(false)
        cancelFlags[transferId] = cancelFlag
        activeSendCount[transferId] = true
        LanDropService.start(appContext)

        var record = TransferRecord(
            id = transferId,
            direction = TransferDirection.SEND,
            kind = TransferKind.FILES,
            peerDeviceId = peer.deviceId,
            peerName = displayName,
            peerHost = peer.host,
            peerPort = peer.port,
            peerFingerprint = expectedFp,
            items = uris.mapIndexed { idx, u ->
                TransferFileSnapshot(
                    itemId = idx.toString(),
                    fileName = "准备文件 ${idx + 1}",
                    relativePath = "file",
                    size = 0L,
                    localUri = u.toString()
                )
            },
            status = TransferStatus.PREPARING
        )
        store.upsertTransfer(record)
        updateTransferProgressNotification(record)

        scope.launch {
            try {
                val prepared = client.prepareUris(uris)
                if (prepared.isEmpty()) throw LanDropException("未找到可发送的有效文件")
                val totalBytes = prepared.sumOf { it.size }
                val snapshots = prepared.map {
                    TransferFileSnapshot(
                        itemId = it.itemId,
                        fileName = it.fileName,
                        relativePath = it.fileName,
                        size = it.size,
                        sha256 = it.sha256,
                        localUri = it.uri.toString()
                    )
                }.toMutableList()

                record = record.copy(
                    items = snapshots.toList(),
                    totalBytes = totalBytes,
                    status = TransferStatus.WAITING_APPROVAL
                )
                store.upsertTransfer(record)
                updateTransferProgressNotification(record)

                client.sendPreparedItems(
                    host = peer.host,
                    port = peer.port,
                    expectedFingerprint = expectedFp,
                    transferId = transferId,
                    items = prepared,
                    shouldCancel = { cancelFlag.get() },
                    onConnected = {
                        record = record.copy(status = TransferStatus.IN_PROGRESS)
                        store.upsertTransfer(record)
                    },
                    onProgress = { itemId, itemBytes, totalSent, speed ->
                        val idx = snapshots.indexOfFirst { it.itemId == itemId }
                        if (idx >= 0) {
                            snapshots[idx] = snapshots[idx].copy(transferredBytes = itemBytes)
                        }
                        record = record.copy(
                            items = snapshots.toList(),
                            transferredBytes = totalSent,
                            speedBytesPerSec = speed,
                            status = TransferStatus.IN_PROGRESS
                        )
                        store.upsertTransfer(record, persist = false)
                        updateTransferProgressNotification(record)
                    }
                )

                record = record.copy(
                    status = TransferStatus.COMPLETED,
                    transferredBytes = totalBytes,
                    finishedAt = System.currentTimeMillis()
                )
                store.upsertTransfer(record)
                cancelTransferProgressNotification(transferId)
                postInfoNotification(
                    title = "发送完成 -> $displayName",
                    body = record.summaryTitle,
                    silent = store.settings.value.silentNotifications
                )
            } catch (e: Throwable) {
                val cancelled = cancelFlag.get()
                record = record.copy(
                    status = if (cancelled) TransferStatus.CANCELLED else TransferStatus.FAILED,
                    errorMessage = if (cancelled) null else (e.message ?: "发送失败"),
                    finishedAt = System.currentTimeMillis()
                )
                store.upsertTransfer(record)
                cancelTransferProgressNotification(transferId)
                if (!cancelled) {
                    postInfoNotification(
                        title = "发送失败 -> $displayName",
                        body = e.message ?: "连接中断",
                        silent = false
                    )
                }
            } finally {
                cancelFlags.remove(transferId)
                activeSendCount.remove(transferId)
                LanDropService.syncServiceState(appContext, _isReceivingEnabled.value, activeSendCount.isNotEmpty())
            }
        }
    }

    fun sendTextInBackground(text: String, peer: DiscoveredPeer, copyToClipboard: Boolean = true) {
        if (text.isBlank()) return
        if (!store.settings.value.clipboardSyncEnabled) {
            showToast("你已在设置中关闭剪贴板/文本互通")
            return
        }
        val transferId = UUID.randomUUID().toString().lowercase()
        val trusted = store.trustedDevice(peer.deviceId)
        val displayName = trusted?.displayName ?: peer.deviceName
        val expectedFp = trusted?.fingerprint ?: peer.fingerprint

        scope.launch {
            runCatching {
                val (_, ack) = client.sendText(peer.host, peer.port, expectedFp, transferId, text, copyToClipboard)
                val accepted = ack.optBoolean("accepted", false)
                val copied = ack.optBoolean("copied", false)
                val reason = ack.optString("reason", "").takeIf { it.isNotEmpty() && it != "null" }
                store.upsertTransfer(
                    TransferRecord(
                        id = transferId,
                        direction = TransferDirection.SEND,
                        kind = TransferKind.TEXT,
                        peerDeviceId = peer.deviceId,
                        peerName = displayName,
                        peerHost = peer.host,
                        peerPort = peer.port,
                        peerFingerprint = expectedFp,
                        textPreview = text,
                        totalBytes = text.toByteArray().size.toLong(),
                        transferredBytes = if (accepted) text.toByteArray().size.toLong() else 0L,
                        status = if (accepted) TransferStatus.COMPLETED else TransferStatus.DECLINED,
                        errorMessage = reason,
                        finishedAt = System.currentTimeMillis()
                    )
                )
                if (accepted) {
                    showToast(if (copied) "已发送并同步到 $displayName 剪贴板" else "已发送文本到 $displayName")
                } else {
                    showToast(reason ?: "对方拒绝接收文本")
                }
            }.onFailure {
                showToast("文本发送失败：${it.message}")
            }
        }
    }

    fun sendCurrentClipboard(peer: DiscoveredPeer) {
        Handler(Looper.getMainLooper()).post {
            val cm = appContext.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            val text = cm.primaryClip?.getItemAt(0)?.coerceToText(appContext)?.toString()
            if (text.isNullOrBlank()) {
                showToast("当前剪贴板没有文本")
            } else {
                sendTextInBackground(text, peer, copyToClipboard = true)
            }
        }
    }

    fun retryOrResume(record: TransferRecord) {
        if (record.direction != TransferDirection.SEND || record.kind != TransferKind.FILES) return
        val uris = record.items.mapNotNull { it.localUri?.let { s -> Uri.parse(s) } }
        if (uris.isEmpty()) {
            showToast("找不到原始文件授权，请重新选择发送")
            return
        }
        val peer = discovery.peers.value.firstOrNull { it.deviceId == record.peerDeviceId }
            ?: DiscoveredPeer(
                deviceId = record.peerDeviceId,
                deviceName = record.peerName,
                deviceType = DeviceType.UNKNOWN,
                host = record.peerHost,
                port = record.peerPort,
                fingerprint = record.peerFingerprint,
                source = DiscoverySource.MANUAL_IP
            )
        sendFilesInBackground(uris, peer, existingTransferId = record.id)
    }

    fun cancelTransfer(id: String) {
        cancelFlags[id]?.set(true)
    }

    fun buildQrPayloadJson(): String {
        refreshLocalIps()
        val s = store.settings.value
        val ipsArr = JSONArray().apply {
            _localIps.value.forEach { put(it.ip) }
        }
        return JSONObject().apply {
            put("v", 1)
            put("id", identity.deviceId)
            put("name", s.deviceName)
            put("type", DeviceType.ANDROID.wireValue)
            put("ips", ipsArr)
            put("port", s.listenPort)
            put("fp", identity.fingerprint)
        }.toString()
    }

    fun generateQrBitmap(content: String, sizePx: Int = 512): Bitmap? = runCatching {
        val bitMatrix = QRCodeWriter().encode(content, BarcodeFormat.QR_CODE, sizePx, sizePx)
        val bmp = Bitmap.createBitmap(sizePx, sizePx, Bitmap.Config.RGB_565)
        for (x in 0 until sizePx) {
            for (y in 0 until sizePx) {
                bmp.setPixel(x, y, if (bitMatrix[x, y]) Color.BLACK else Color.WHITE)
            }
        }
        bmp
    }.getOrNull()

    fun showToast(message: String) {
        _toastMessage.value = message
        scope.launch {
            delay(3000)
            if (_toastMessage.value == message) {
                _toastMessage.value = null
            }
        }
    }

    // MARK: - Notifications

    private fun createNotificationChannels() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val serviceChannel = NotificationChannel(
                CHANNEL_SERVICE,
                "后台接收与传输服务",
                NotificationManager.IMPORTANCE_LOW
            ).apply { setShowBadge(false) }

            val silentChannel = NotificationChannel(
                CHANNEL_SILENT,
                "静默传输通知",
                NotificationManager.IMPORTANCE_LOW
            )

            val alertChannel = NotificationChannel(
                CHANNEL_ALERT,
                "传输确认与提醒",
                NotificationManager.IMPORTANCE_HIGH
            )

            notifManager.createNotificationChannels(listOf(serviceChannel, silentChannel, alertChannel))
        }
    }

    private fun openAppPendingIntent(): PendingIntent {
        val intent = Intent(appContext, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
        }
        return PendingIntent.getActivity(
            appContext, 0, intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
    }

    private fun openDownloadsPendingIntent(subDir: String, requestCode: Int): PendingIntent {
        val intent = OpenDownloadsActivity.createIntent(appContext, subDir)
        return PendingIntent.getActivity(
            appContext,
            requestCode,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
    }

    private fun updateTransferProgressNotification(record: TransferRecord) {
        val pct = (record.progress * 100).toInt().coerceIn(0, 100)
        val now = System.currentTimeMillis()
        val stateKey = "${record.status.name}:$pct"
        synchronized(progressNotifLock) {
            val prevAt = lastProgressNotifAt[record.id] ?: 0L
            val prevKey = lastProgressNotifKey[record.id]
            val statusChanged = prevKey == null || !prevKey.startsWith("${record.status.name}:")
            if (!statusChanged && (prevKey == stateKey || now - prevAt < PROGRESS_NOTIF_INTERVAL_MS)) {
                return
            }
            lastProgressNotifAt[record.id] = now
            lastProgressNotifKey[record.id] = stateKey
            val verb = if (record.direction == TransferDirection.SEND) "正在发送至" else "正在接收自"
            val notif = NotificationCompat.Builder(appContext, CHANNEL_SERVICE)
                .setSmallIcon(R.drawable.ic_tile_landrop)
                .setContentTitle("$verb ${record.peerName}")
                .setContentText("${record.summaryTitle} · $pct%")
                .setProgress(100, pct, record.totalBytes <= 0L)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setContentIntent(openAppPendingIntent())
                .build()
            runCatching { notifManager.notify(record.id.hashCode(), notif) }
        }
    }

    private fun cancelTransferProgressNotification(transferId: String) {
        synchronized(progressNotifLock) {
            lastProgressNotifAt.remove(transferId)
            lastProgressNotifKey.remove(transferId)
            lastPersistedStatus.remove(transferId)
            runCatching { notifManager.cancel(transferId.hashCode()) }
        }
    }

    fun postInfoNotification(
        title: String,
        body: String,
        silent: Boolean,
        contentIntent: PendingIntent? = null
    ) {
        val channel = if (silent) CHANNEL_SILENT else CHANNEL_ALERT
        val notif = NotificationCompat.Builder(appContext, channel)
            .setSmallIcon(R.drawable.ic_tile_landrop)
            .setContentTitle(title)
            .setContentText(body)
            .setAutoCancel(true)
            .setSilent(silent)
            .setContentIntent(contentIntent ?: openAppPendingIntent())
            .build()
        runCatching { notifManager.notify((System.currentTimeMillis() % Int.MAX_VALUE).toInt(), notif) }
    }

    companion object {
        const val CHANNEL_SERVICE = "landrop_service"
        const val CHANNEL_SILENT = "landrop_silent"
        const val CHANNEL_ALERT = "landrop_alert"
        const val FOREGROUND_NOTIF_ID = 1001
        private const val PROGRESS_NOTIF_INTERVAL_MS = 800L

        @Volatile
        private var instance: LanDropController? = null

        fun init(context: Context): LanDropController {
            return instance ?: synchronized(this) {
                instance ?: LanDropController(context.applicationContext).also { instance = it }
            }
        }

        val shared: LanDropController
            get() = instance ?: error("LanDropController not initialized")
    }
}
