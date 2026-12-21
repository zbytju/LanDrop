package com.landrop.app.network

import android.content.ClipData
import android.content.ClipboardManager
import android.content.ContentValues
import android.content.Context
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import com.landrop.app.model.*
import com.landrop.app.security.IdentityManager
import com.landrop.app.storage.PersistenceStore
import kotlinx.coroutines.*
import org.json.JSONObject
import java.io.File
import java.io.FileInputStream
import java.io.RandomAccessFile
import java.net.InetSocketAddress
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import javax.net.ssl.SSLServerSocket

class LanDropServer(
    private val context: Context,
    private val identity: IdentityManager,
    private val store: PersistenceStore,
    private val onStateChanged: (Boolean, String?) -> Unit,
    private val onRequestApproval: (PendingApprovalRequest) -> Unit,
    private val onTransferUpdated: (TransferRecord) -> Unit,
    private val onTransferFinished: (TransferRecord) -> Unit,
    private val onTextReceived: (TransferRecord, String, Boolean) -> Unit
) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private var serverSocket: SSLServerSocket? = null
    private var acceptJob: Job? = null
    private val activeSockets = ConcurrentHashMap<FramedSocket, Boolean>()

    @Volatile
    var isRunning: Boolean = false
        private set

    fun start(port: Int) {
        stop()
        acceptJob = scope.launch {
            try {
                val sslCtx = identity.makeServerSSLContext()
                val ss = sslCtx.serverSocketFactory.createServerSocket() as SSLServerSocket
                ss.reuseAddress = true
                ss.bind(InetSocketAddress(port))
                serverSocket = ss
                isRunning = true
                onStateChanged(true, null)

                while (isActive && !ss.isClosed) {
                    val clientSocket = ss.accept()
                    clientSocket.tcpNoDelay = true
                    launch {
                        val framed = FramedSocket(clientSocket)
                        activeSockets[framed] = true
                        try {
                            handleClient(framed)
                        } catch (_: Throwable) {
                        } finally {
                            activeSockets.remove(framed)
                            framed.close()
                        }
                    }
                }
            } catch (e: Throwable) {
                if (isActive) {
                    isRunning = false
                    onStateChanged(false, e.message ?: "启动监听失败")
                }
            }
        }
    }

    fun stop() {
        isRunning = false
        acceptJob?.cancel()
        acceptJob = null
        runCatching { serverSocket?.close() }
        serverSocket = null
        for (fs in activeSockets.keys) {
            fs.close()
        }
        activeSockets.clear()
        onStateChanged(false, null)
    }

    private suspend fun handleClient(framed: FramedSocket) {
        val remoteHost = framed.socket.inetAddress?.hostAddress ?: "unknown"
        val hello = framed.readJson()
        if (hello.optString("type") != "HELLO" || hello.optInt("protocolVersion", -1) != 1) {
            framed.sendJson(helloAckJson(accepted = false, isTrusted = false, error = "不支持的协议版本"))
            return
        }

        val peerDeviceId = hello.optString("deviceId")
        val peerName = hello.optString("deviceName", "Unknown Device")
        val peerType = DeviceType.fromWire(hello.optString("deviceType"))
        val peerPort = hello.optInt("listenPort", 53317)
        val certB64 = hello.optString("certDerBase64")
        val timestamp = hello.optLong("timestamp", 0L)
        val sigB64 = hello.optString("signatureBase64")

        val peerFingerprint = identity.verifyPeerHello(certB64, peerDeviceId, timestamp, sigB64)
        if (peerFingerprint == null) {
            framed.sendJson(helloAckJson(accepted = false, isTrusted = false, error = "签名验证失败"))
            return
        }

        val viaRelay = hello.optBoolean("viaRelay", false)
        val claimedHost = hello.optString("claimedHost", "").trim()
        val effectiveHost = if (viaRelay) {
            claimedHost.takeIf { NetworkInfo.isPrivateLanIPv4(it) }
        } else {
            remoteHost
        }

        val isTrusted = store.isTrusted(peerDeviceId, peerFingerprint)
        if (isTrusted) {
            store.upsertTrustedDevice(peerDeviceId, peerName, peerType, peerFingerprint, effectiveHost, peerPort)
        }
        framed.sendJson(helloAckJson(accepted = true, isTrusted = isTrusted, error = null))
        val displayHost = effectiveHost ?: remoteHost

        while (true) {
            val (frameType, payload) = framed.readFrame()
            if (frameType != FrameType.JSON) continue
            val msg = JSONObject(String(payload, Charsets.UTF_8))
            when (msg.optString("type")) {
                "PING" -> {
                    val s = store.settings.value
                    val trustedNow = store.isTrusted(peerDeviceId, peerFingerprint)
                    framed.sendJson(JSONObject().apply {
                        put("type", "PONG")
                        put("deviceId", identity.deviceId)
                        put("deviceName", s.deviceName)
                        put("deviceType", DeviceType.ANDROID.wireValue)
                        put("fingerprint", identity.fingerprint)
                        put("isTrusted", trustedNow)
                        put("acceptingTransfers", true)
                        put("clipboardEnabled", s.clipboardSyncEnabled)
                    })
                }

                "PAIR_REQUEST" -> {
                    handlePairRequest(
                        framed = framed,
                        peerDeviceId = peerDeviceId,
                        peerName = msg.optString("deviceName", peerName),
                        peerType = peerType,
                        peerFingerprint = peerFingerprint,
                        remoteHost = displayHost,
                        peerPort = msg.optInt("listenPort", peerPort)
                    )
                }

                "TEXT_PUSH" -> {
                    handleTextPush(
                        framed = framed,
                        msg = msg,
                        peerDeviceId = peerDeviceId,
                        peerName = peerName,
                        peerType = peerType,
                        peerFingerprint = peerFingerprint,
                        remoteHost = displayHost,
                        peerPort = peerPort
                    )
                }

                "TRANSFER_OFFER" -> {
                    handleTransferOffer(
                        framed = framed,
                        offer = msg,
                        peerDeviceId = peerDeviceId,
                        peerName = peerName,
                        peerType = peerType,
                        peerFingerprint = peerFingerprint,
                        remoteHost = displayHost,
                        peerPort = peerPort
                    )
                }
            }
        }
    }

    private fun helloAckJson(accepted: Boolean, isTrusted: Boolean, error: String?): JSONObject {
        val s = store.settings.value
        return JSONObject().apply {
            put("type", "HELLO_ACK")
            put("accepted", accepted)
            put("deviceId", identity.deviceId)
            put("deviceName", s.deviceName)
            put("deviceType", DeviceType.ANDROID.wireValue)
            put("fingerprint", identity.fingerprint)
            put("isTrusted", isTrusted)
            put("acceptingTransfers", true)
            put("clipboardEnabled", s.clipboardSyncEnabled)
            if (error != null) put("error", error) else put("error", JSONObject.NULL)
        }
    }

    private suspend fun handlePairRequest(
        framed: FramedSocket,
        peerDeviceId: String,
        peerName: String,
        peerType: DeviceType,
        peerFingerprint: String,
        remoteHost: String,
        peerPort: Int
    ) {
        if (store.isTrusted(peerDeviceId, peerFingerprint)) {
            framed.sendJson(JSONObject().apply {
                put("type", "PAIR_RESPONSE")
                put("accepted", true)
                put("trusted", true)
                put("reason", JSONObject.NULL)
            })
            return
        }
        val choice = requestApproval(
            id = UUID.randomUUID().toString(),
            peerDeviceId = peerDeviceId,
            peerName = peerName,
            peerType = peerType,
            peerFingerprint = peerFingerprint,
            peerHost = remoteHost,
            peerPort = peerPort,
            kind = TransferKind.FILES,
            isPairOnly = true,
            fileSummary = "请求与本机建立白名单信任",
            totalBytes = 0L,
            fileCount = 0,
            textPreview = null
        )
        if (choice != ApprovalChoice.DECLINE) {
            store.upsertTrustedDevice(peerDeviceId, peerName, peerType, peerFingerprint, remoteHost, peerPort)
            framed.sendJson(JSONObject().apply {
                put("type", "PAIR_RESPONSE")
                put("accepted", true)
                put("trusted", true)
                put("reason", JSONObject.NULL)
            })
        } else {
            framed.sendJson(JSONObject().apply {
                put("type", "PAIR_RESPONSE")
                put("accepted", false)
                put("trusted", false)
                put("reason", "对方拒绝了配对请求")
            })
        }
    }

    private suspend fun handleTextPush(
        framed: FramedSocket,
        msg: JSONObject,
        peerDeviceId: String,
        peerName: String,
        peerType: DeviceType,
        peerFingerprint: String,
        remoteHost: String,
        peerPort: Int
    ) {
        val transferId = msg.optString("transferId", UUID.randomUUID().toString())
        val text = msg.optString("text", "")
        val copyHint = msg.optBoolean("copyToClipboard", true)
        val settings = store.settings.value

        if (!settings.clipboardSyncEnabled) {
            framed.sendJson(JSONObject().apply {
                put("type", "TEXT_ACK")
                put("transferId", transferId)
                put("accepted", false)
                put("copied", false)
                put("reason", "对方已关闭剪贴板/文本互通功能")
            })
            return
        }

        val trustedDev = store.trustedDevice(peerDeviceId)
        val isTrusted = trustedDev != null && trustedDev.fingerprint.equals(peerFingerprint, ignoreCase = true)
        val autoAccept = isTrusted && settings.autoReceiveFromWhitelist && (trustedDev?.autoReceive ?: true)

        var accepted = autoAccept
        if (!autoAccept) {
            val choice = requestApproval(
                id = transferId,
                peerDeviceId = peerDeviceId,
                peerName = trustedDev?.displayName ?: peerName,
                peerType = peerType,
                peerFingerprint = peerFingerprint,
                peerHost = remoteHost,
                peerPort = peerPort,
                kind = TransferKind.TEXT,
                isPairOnly = false,
                fileSummary = "发来一段文本/链接",
                totalBytes = text.toByteArray().size.toLong(),
                fileCount = 1,
                textPreview = text.take(180)
            )
            when (choice) {
                ApprovalChoice.ACCEPT_AND_WHITELIST -> {
                    accepted = true
                    store.upsertTrustedDevice(peerDeviceId, peerName, peerType, peerFingerprint, remoteHost, peerPort)
                }
                ApprovalChoice.ACCEPT_ONCE -> accepted = true
                ApprovalChoice.DECLINE -> accepted = false
            }
        }

        if (!accepted) {
            framed.sendJson(JSONObject().apply {
                put("type", "TEXT_ACK")
                put("transferId", transferId)
                put("accepted", false)
                put("copied", false)
                put("reason", "对方拒绝接收文本")
            })
            return
        }

        val shouldCopy = settings.autoCopyReceivedText && copyHint
        if (shouldCopy) {
            Handler(Looper.getMainLooper()).post {
                val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                cm.setPrimaryClip(ClipData.newPlainText("LanDrop", text))
            }
        }

        val record = TransferRecord(
            id = transferId,
            direction = TransferDirection.RECEIVE,
            kind = TransferKind.TEXT,
            peerDeviceId = peerDeviceId,
            peerName = trustedDev?.displayName ?: peerName,
            peerHost = remoteHost,
            peerPort = peerPort,
            peerFingerprint = peerFingerprint,
            textPreview = text,
            totalBytes = text.toByteArray().size.toLong(),
            transferredBytes = text.toByteArray().size.toLong(),
            status = TransferStatus.COMPLETED,
            finishedAt = System.currentTimeMillis()
        )
        onTextReceived(record, text, shouldCopy)

        framed.sendJson(JSONObject().apply {
            put("type", "TEXT_ACK")
            put("transferId", transferId)
            put("accepted", true)
            put("copied", shouldCopy)
            put("reason", JSONObject.NULL)
        })
    }

    private suspend fun handleTransferOffer(
        framed: FramedSocket,
        offer: JSONObject,
        peerDeviceId: String,
        peerName: String,
        peerType: DeviceType,
        peerFingerprint: String,
        remoteHost: String,
        peerPort: Int
    ) {
        val transferId = offer.getString("transferId")
        val totalBytes = offer.optLong("totalBytes", 0L)
        val itemsArr = offer.getJSONArray("items")
        val items = (0 until itemsArr.length()).map { idx ->
            val obj = itemsArr.getJSONObject(idx)
            OfferItem(
                itemId = obj.getString("itemId"),
                fileName = obj.getString("fileName"),
                relativePath = obj.optString("relativePath", obj.getString("fileName")),
                size = obj.optLong("size", 0L),
                sha256 = obj.optString("sha256", ""),
                mimeType = obj.optString("mimeType", "application/octet-stream")
            )
        }

        val settings = store.settings.value
        val trustedDev = store.trustedDevice(peerDeviceId)
        val isTrusted = trustedDev != null && trustedDev.fingerprint.equals(peerFingerprint, ignoreCase = true)
        val displayPeerName = trustedDev?.displayName ?: peerName
        val autoAccept = isTrusted && settings.autoReceiveFromWhitelist && (trustedDev?.autoReceive ?: true)

        var addedToWhitelist = false
        if (!autoAccept) {
            val summary = if (items.size == 1) items[0].fileName else "${items.firstOrNull()?.fileName ?: "文件"} 等 ${items.size} 项"
            val choice = requestApproval(
                id = transferId,
                peerDeviceId = peerDeviceId,
                peerName = displayPeerName,
                peerType = peerType,
                peerFingerprint = peerFingerprint,
                peerHost = remoteHost,
                peerPort = peerPort,
                kind = TransferKind.FILES,
                isPairOnly = false,
                fileSummary = summary,
                totalBytes = totalBytes,
                fileCount = items.size,
                textPreview = null
            )
            when (choice) {
                ApprovalChoice.ACCEPT_AND_WHITELIST -> {
                    addedToWhitelist = true
                    store.upsertTrustedDevice(peerDeviceId, peerName, peerType, peerFingerprint, remoteHost, peerPort)
                }
                ApprovalChoice.ACCEPT_ONCE -> Unit
                ApprovalChoice.DECLINE -> {
                    framed.sendJson(JSONObject().apply {
                        put("type", "TRANSFER_DECISION")
                        put("transferId", transferId)
                        put("accepted", false)
                        put("addedToWhitelist", false)
                        put("resumeOffsets", JSONObject())
                        put("reason", "对方拒绝接收文件")
                    })
                    return
                }
            }
        }

        val resumeOffsetsJson = JSONObject()
        var initialBytes = 0L
        val snapshots = items.map { item ->
            val part = store.partialFile(transferId, item.itemId)
            val off = if (part.exists() && part.length() in 1..item.size) part.length() else 0L
            resumeOffsetsJson.put(item.itemId, off)
            initialBytes += off
            TransferFileSnapshot(
                itemId = item.itemId,
                fileName = item.fileName,
                relativePath = item.relativePath,
                size = item.size,
                transferredBytes = off,
                sha256 = item.sha256
            )
        }.toMutableList()

        framed.sendJson(JSONObject().apply {
            put("type", "TRANSFER_DECISION")
            put("transferId", transferId)
            put("accepted", true)
            put("addedToWhitelist", addedToWhitelist)
            put("resumeOffsets", resumeOffsetsJson)
            put("reason", JSONObject.NULL)
        })

        val startTime = System.currentTimeMillis()
        var record = TransferRecord(
            id = transferId,
            direction = TransferDirection.RECEIVE,
            kind = TransferKind.FILES,
            peerDeviceId = peerDeviceId,
            peerName = displayPeerName,
            peerHost = remoteHost,
            peerPort = peerPort,
            peerFingerprint = peerFingerprint,
            items = snapshots.toList(),
            totalBytes = totalBytes,
            transferredBytes = initialBytes,
            status = TransferStatus.IN_PROGRESS,
            startedAt = startTime
        )
        onTransferUpdated(record)

        var sessionBytes = 0L
        var lastUiUpdate = 0L

        try {
            var completedItems = 0
            while (completedItems < items.size) {
                val (fType, fPayload) = framed.readFrame()
                if (fType != FrameType.JSON) continue
                val msg = JSONObject(String(fPayload, Charsets.UTF_8))
                when (msg.optString("type")) {
                    "TRANSFER_PAUSE" -> {
                        record = record.copy(status = TransferStatus.PAUSED, errorMessage = "对方已暂停传输（已保存断点）")
                        onTransferUpdated(record)
                        return
                    }
                    "TRANSFER_CANCEL" -> {
                        record = record.copy(status = TransferStatus.CANCELLED, finishedAt = System.currentTimeMillis())
                        onTransferFinished(record)
                        return
                    }
                    "TRANSFER_COMPLETE" -> break
                    "ITEM_START" -> {
                        val itemId = msg.getString("itemId")
                        val offset = msg.optLong("offset", 0L).coerceAtLeast(0L)
                        val itemIdx = items.indexOfFirst { it.itemId == itemId }
                        if (itemIdx < 0) continue
                        val item = items[itemIdx]
                        val partFile = store.partialFile(transferId, itemId)
                        var expectedSha = item.sha256

                        RandomAccessFile(partFile, "rw").use { raf ->
                            raf.setLength(offset)
                            raf.seek(offset)
                            var written = offset

                            while (true) {
                                val (innerType, innerPayload) = framed.readFrame()
                                if (innerType == FrameType.DATA) {
                                    raf.write(innerPayload)
                                    written += innerPayload.size
                                    sessionBytes += innerPayload.size
                                    snapshots[itemIdx] = snapshots[itemIdx].copy(transferredBytes = written)

                                    val now = System.currentTimeMillis()
                                    if (now - lastUiUpdate >= 150L) {
                                        val elapsedSec = ((now - startTime).coerceAtLeast(50L)) / 1000.0
                                        record = record.copy(
                                            items = snapshots.toList(),
                                            transferredBytes = snapshots.sumOf { it.transferredBytes },
                                            speedBytesPerSec = sessionBytes / elapsedSec
                                        )
                                        onTransferUpdated(record)
                                        lastUiUpdate = now
                                    }
                                } else {
                                    val innerJson = JSONObject(String(innerPayload, Charsets.UTF_8))
                                    when (innerJson.optString("type")) {
                                        "ITEM_END" -> {
                                            val endSha = innerJson.optString("sha256", "")
                                            if (endSha.isNotEmpty()) expectedSha = endSha
                                            break
                                        }
                                        "TRANSFER_PAUSE" -> {
                                            record = record.copy(status = TransferStatus.PAUSED, errorMessage = "传输已暂停（已保留断点）")
                                            onTransferUpdated(record)
                                            return
                                        }
                                        "TRANSFER_CANCEL" -> {
                                            partFile.delete()
                                            record = record.copy(status = TransferStatus.CANCELLED, finishedAt = System.currentTimeMillis())
                                            onTransferFinished(record)
                                            return
                                        }
                                    }
                                }
                            }
                        }

                        if (expectedSha.isNotEmpty()) {
                            val computed = sha256File(partFile)
                            if (!computed.equals(expectedSha, ignoreCase = true)) {
                                partFile.delete()
                                framed.sendJson(JSONObject().apply {
                                    put("type", "ITEM_ACK")
                                    put("transferId", transferId)
                                    put("itemId", itemId)
                                    put("ok", false)
                                    put("savedName", JSONObject.NULL)
                                    put("error", "SHA-256 校验失败")
                                })
                                throw LanDropException("文件 SHA-256 校验失败")
                            }
                        }

                        // Commit to public Downloads root via MediaStore (auto-renaming collisions!)
                        val savedName = commitPartFileToDownloads(partFile, item)
                        partFile.delete()

                        snapshots[itemIdx] = snapshots[itemIdx].copy(
                            transferredBytes = item.size,
                            savedDisplayPath = "Downloads/$savedName"
                        )
                        completedItems++
                        record = record.copy(
                            items = snapshots.toList(),
                            transferredBytes = snapshots.sumOf { it.transferredBytes }
                        )

                        framed.sendJson(JSONObject().apply {
                            put("type", "ITEM_ACK")
                            put("transferId", transferId)
                            put("itemId", itemId)
                            put("ok", true)
                            put("savedName", savedName)
                            put("error", JSONObject.NULL)
                        })
                        if (completedItems < items.size) {
                            onTransferUpdated(record)
                        }
                    }
                }
            }

            val elapsedSec = ((System.currentTimeMillis() - startTime).coerceAtLeast(50L)) / 1000.0
            record = record.copy(
                status = TransferStatus.COMPLETED,
                finishedAt = System.currentTimeMillis(),
                speedBytesPerSec = sessionBytes / elapsedSec
            )
            onTransferFinished(record)
        } catch (e: Throwable) {
            record = record.copy(
                status = TransferStatus.PAUSED,
                errorMessage = "连接中断，已保留断点可续传"
            )
            onTransferUpdated(record)
            throw e
        }
    }

    private fun commitPartFileToDownloads(partFile: File, item: OfferItem): String {
        val parts = PathSanitizer.sanitizeRelativePath(item.relativePath, item.fileName)
        val subDir = if (parts.size > 1) parts.dropLast(1).joinToString("/") else ""
        val relativeDir = if (subDir.isEmpty()) {
            Environment.DIRECTORY_DOWNLOADS
        } else {
            "${Environment.DIRECTORY_DOWNLOADS}/$subDir"
        }
        val uniqueName = resolveUniqueDownloadName(relativeDir, parts.last())

        val resolver = context.contentResolver
        val values = ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, uniqueName)
            put(MediaStore.Downloads.MIME_TYPE, item.mimeType.ifBlank { "application/octet-stream" })
            put(MediaStore.Downloads.RELATIVE_PATH, relativeDir)
            put(MediaStore.Downloads.IS_PENDING, 1)
        }

        val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
            ?: throw LanDropException("无法写入系统 Downloads 目录")

        resolver.openOutputStream(uri)?.use { out ->
            FileInputStream(partFile).use { inp ->
                inp.copyTo(out, bufferSize = 256 * 1024)
            }
        } ?: throw LanDropException("无法打开 Downloads 输出流")

        val doneValues = ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }
        resolver.update(uri, doneValues, null, null)

        return if (subDir.isEmpty()) uniqueName else "$subDir/$uniqueName"
    }

    private fun resolveUniqueDownloadName(relativeDir: String, desiredName: String): String {
        val dot = desiredName.lastIndexOf('.')
        val base = if (dot > 0) desiredName.substring(0, dot) else desiredName
        val ext = if (dot > 0) desiredName.substring(dot) else ""

        var candidate = desiredName
        var index = 1
        while (downloadExists(relativeDir, candidate)) {
            candidate = "$base ($index)$ext"
            index++
        }
        return candidate
    }

    private fun downloadExists(relativeDir: String, fileName: String): Boolean {
        val normalizedRel = if (relativeDir.endsWith("/")) relativeDir else "$relativeDir/"
        val projection = arrayOf(MediaStore.Downloads._ID)
        val selection = "${MediaStore.Downloads.DISPLAY_NAME} = ? AND (${MediaStore.Downloads.RELATIVE_PATH} = ? OR ${MediaStore.Downloads.RELATIVE_PATH} = ?)"
        val args = arrayOf(fileName, relativeDir, normalizedRel)
        return runCatching {
            context.contentResolver.query(
                MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                projection,
                selection,
                args,
                null
            )?.use { it.count > 0 } ?: false
        }.getOrDefault(false)
    }

    private suspend fun requestApproval(
        id: String,
        peerDeviceId: String,
        peerName: String,
        peerType: DeviceType,
        peerFingerprint: String,
        peerHost: String,
        peerPort: Int,
        kind: TransferKind,
        isPairOnly: Boolean,
        fileSummary: String,
        totalBytes: Long,
        fileCount: Int,
        textPreview: String?
    ): ApprovalChoice {
        val deferred = CompletableDeferred<ApprovalChoice>()
        val req = PendingApprovalRequest(
            id = id,
            peerDeviceId = peerDeviceId,
            peerName = peerName,
            peerType = peerType,
            peerFingerprint = peerFingerprint,
            peerHost = peerHost,
            peerPort = peerPort,
            kind = kind,
            isPairOnly = isPairOnly,
            fileSummary = fileSummary,
            totalBytes = totalBytes,
            fileCount = fileCount,
            textPreview = textPreview,
            respond = { choice -> deferred.complete(choice) }
        )
        onRequestApproval(req)
        return withTimeoutOrNull(60_000L) { deferred.await() } ?: ApprovalChoice.DECLINE
    }

    private data class OfferItem(
        val itemId: String,
        val fileName: String,
        val relativePath: String,
        val size: Long,
        val sha256: String,
        val mimeType: String
    )

    companion object {
        fun sha256File(file: File): String {
            val md = MessageDigest.getInstance("SHA-256")
            val buf = ByteArray(256 * 1024)
            FileInputStream(file).use { fis ->
                while (true) {
                    val n = fis.read(buf)
                    if (n <= 0) break
                    md.update(buf, 0, n)
                }
            }
            return md.digest().joinToString("") { "%02x".format(it) }
        }
    }
}
