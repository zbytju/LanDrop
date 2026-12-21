package com.landrop.app.network

import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import android.util.Base64
import com.landrop.app.model.*
import com.landrop.app.security.IdentityManager
import com.landrop.app.storage.PersistenceStore
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.security.MessageDigest
import javax.net.ssl.SSLSocket

data class PreparedUriItem(
    val itemId: String,
    val uri: Uri,
    val fileName: String,
    val size: Long,
    val sha256: String,
    val mimeType: String
)

class LanDropClient(
    private val context: Context,
    private val identity: IdentityManager,
    private val store: PersistenceStore
) {
    private val chunkSize = 256 * 1024

    data class PeerSession(
        val framed: FramedSocket,
        val helloAck: JSONObject,
        val serverFingerprint: String,
        val viaRelay: Boolean = false
    )

    fun pingRelay(
        relayHost: String,
        relayPort: Int,
        relayToken: String,
        timeoutMs: Int = 3000
    ) {
        val host = relayHost.trim()
        if (host.isEmpty() || relayPort !in 1024..65535) {
            throw LanDropException("中继主机 IP 或端口无效")
        }
        val raw = openRawTcpSocket(host, relayPort, timeoutMs)
        raw.use { sock ->
            sock.soTimeout = timeoutMs
            val tokenPart = relayToken.trim()
            val cmd = if (tokenPart.isEmpty()) "LANDROP-RELAY-V1 PING\n" else "LANDROP-RELAY-V1 PING $tokenPart\n"
            sock.getOutputStream().write(cmd.toByteArray(Charsets.UTF_8))
            sock.getOutputStream().flush()
            val resp = readRelayLine(sock.getInputStream())
            if (!resp.startsWith("OK")) {
                throw LanDropException(parseRelayError(resp))
            }
        }
    }

    private fun openRawTcpSocket(host: String, port: Int, connectTimeoutMs: Int): Socket {
        val bypassTun = store.settings.value.bypassTunForLan
        val lanNet = if (bypassTun && NetworkInfo.isPrivateLanIPv4(host)) {
            NetworkInfo.findNonVpnLanNetwork(context)
        } else null

        if (lanNet != null) {
            runCatching {
                val raw = lanNet.socketFactory.createSocket()
                raw.tcpNoDelay = true
                raw.soTimeout = 15_000
                raw.connect(InetSocketAddress(host, port), connectTimeoutMs)
                return raw
            }
        }
        return Socket().apply {
            tcpNoDelay = true
            soTimeout = 15_000
            connect(InetSocketAddress(host, port), connectTimeoutMs)
        }
    }

    private fun openRelayRawSocket(
        relayHost: String,
        relayPort: Int,
        relayToken: String,
        targetHost: String,
        targetPort: Int,
        connectTimeoutMs: Int
    ): Socket {
        val raw = openRawTcpSocket(relayHost, relayPort, connectTimeoutMs)
        try {
            raw.soTimeout = maxOf(connectTimeoutMs, 4000)
            val tokenPart = relayToken.trim()
            val cmd = if (tokenPart.isEmpty()) {
                "LANDROP-RELAY-V1 CONNECT $targetHost $targetPort\n"
            } else {
                "LANDROP-RELAY-V1 CONNECT $targetHost $targetPort $tokenPart\n"
            }
            raw.getOutputStream().write(cmd.toByteArray(Charsets.UTF_8))
            raw.getOutputStream().flush()
            val resp = readRelayLine(raw.getInputStream())
            if (!resp.startsWith("OK")) {
                runCatching { raw.close() }
                throw LanDropException(parseRelayError(resp))
            }
            raw.soTimeout = 15_000
            return raw
        } catch (e: Throwable) {
            runCatching { raw.close() }
            throw e
        }
    }

    private fun readRelayLine(input: InputStream, maxLen: Int = 512): String {
        val baos = ByteArrayOutputStream(64)
        while (baos.size() < maxLen) {
            val b = input.read()
            if (b == -1) throw LanDropException("中继连接意外关闭")
            if (b == '\n'.code) {
                return baos.toString("UTF-8").trim()
            }
            if (b != '\r'.code) {
                baos.write(b)
            }
        }
        throw LanDropException("中继响应头过长")
    }

    private fun parseRelayError(line: String): String = when {
        line.contains("UNAUTHORIZED") -> "中继口令错误"
        line.contains("TARGET_NOT_PRIVATE_LAN") -> "中继仅允许转发局域网私有 IP"
        line.contains("TARGET_TIMEOUT") || line.contains("TARGET_UNREACHABLE") -> "中继节点无法连通目标设备"
        else -> line.replaceFirst("ERR ", "中继拒绝：")
    }

    fun connectAndHello(
        host: String,
        port: Int,
        expectedFingerprint: String?,
        connectTimeoutMs: Int = 3500
    ): PeerSession {
        var capturedFp: String? = null
        val sslCtx = identity.makeClientSSLContext(expectedFingerprint) { fp ->
            capturedFp = fp
        }
        val settings = store.settings.value
        val relayHost = settings.relayHost.trim()
        val relayEligible = settings.relayEnabled &&
            relayHost.isNotEmpty() &&
            settings.relayPort in 1024..65535 &&
            relayHost != host &&
            NetworkInfo.isPrivateLanIPv4(host)

        val directTimeout = if (relayEligible) minOf(connectTimeoutMs, 2000) else connectTimeoutMs
        var viaRelay = false
        val rawSocket: Socket = try {
            openRawTcpSocket(host, port, directTimeout)
        } catch (directErr: Throwable) {
            if (!relayEligible) throw directErr
            viaRelay = true
            openRelayRawSocket(
                relayHost = relayHost,
                relayPort = settings.relayPort,
                relayToken = settings.relayToken,
                targetHost = host,
                targetPort = port,
                connectTimeoutMs = maxOf(connectTimeoutMs, 3500)
            )
        }

        val socket: SSLSocket = try {
            (sslCtx.socketFactory.createSocket(rawSocket, host, port, true) as SSLSocket).apply {
                tcpNoDelay = true
                soTimeout = 15_000
                startHandshake()
            }
        } catch (e: Throwable) {
            runCatching { rawSocket.close() }
            throw e
        }

        val serverFp = capturedFp
            ?: throw LanDropException("未能获取对方证书指纹")

        val framed = FramedSocket(socket)
        val nowSec = System.currentTimeMillis() / 1000L
        val sig = identity.signHello(serverFp, nowSec)
        val localIp = if (viaRelay) NetworkInfo.localIPv4Addresses().firstOrNull()?.ip else null

        framed.sendJson(JSONObject().apply {
            put("type", "HELLO")
            put("protocolVersion", 1)
            put("deviceId", identity.deviceId)
            put("deviceName", settings.deviceName)
            put("deviceType", DeviceType.ANDROID.wireValue)
            put("listenPort", settings.listenPort)
            put("certDerBase64", Base64.encodeToString(identity.certDer, Base64.NO_WRAP))
            put("timestamp", nowSec)
            put("signatureBase64", sig)
            if (viaRelay) {
                put("viaRelay", true)
                if (!localIp.isNullOrBlank()) put("claimedHost", localIp)
            }
        })

        val ack = framed.readJson()
        if (!ack.optBoolean("accepted", false)) {
            framed.close()
            throw LanDropException(ack.optString("error", "对方拒绝握手"))
        }
        // Extended read timeout for file transfers & user approval prompt
        socket.soTimeout = 65_000
        return PeerSession(framed, ack, serverFp, viaRelay = viaRelay)
    }

    fun ping(host: String, port: Int, expectedFingerprint: String? = null, timeoutMs: Int = 1800): PongInfo {
        val session = connectAndHello(host, port, expectedFingerprint, timeoutMs)
        session.framed.use { f ->
            f.sendJson(JSONObject().apply { put("type", "PING") })
            val pong = f.readJson()
            return PongInfo(
                deviceId = pong.getString("deviceId"),
                deviceName = pong.optString("deviceName", host),
                deviceType = DeviceType.fromWire(pong.optString("deviceType")),
                fingerprint = pong.getString("fingerprint"),
                isTrusted = pong.optBoolean("isTrusted", false),
                acceptingTransfers = pong.optBoolean("acceptingTransfers", true),
                clipboardEnabled = pong.optBoolean("clipboardEnabled", true),
                viaRelay = session.viaRelay
            )
        }
    }

    fun pairRequest(host: String, port: Int, expectedFingerprint: String? = null): Pair<JSONObject, JSONObject> {
        val session = connectAndHello(host, port, expectedFingerprint, 5000)
        session.framed.use { f ->
            val s = store.settings.value
            f.sendJson(JSONObject().apply {
                put("type", "PAIR_REQUEST")
                put("deviceName", s.deviceName)
                put("listenPort", s.listenPort)
            })
            val resp = f.readJson()
            return session.helloAck to resp
        }
    }

    fun sendText(
        host: String,
        port: Int,
        expectedFingerprint: String?,
        transferId: String,
        text: String,
        copyToClipboard: Boolean
    ): Pair<JSONObject, JSONObject> {
        val session = connectAndHello(host, port, expectedFingerprint, 5000)
        session.framed.use { f ->
            f.sendJson(JSONObject().apply {
                put("type", "TEXT_PUSH")
                put("transferId", transferId)
                put("text", text)
                put("copyToClipboard", copyToClipboard)
            })
            val ack = f.readJson()
            return session.helloAck to ack
        }
    }

    fun prepareUris(uris: List<Uri>): List<PreparedUriItem> {
        val resolver = context.contentResolver
        return uris.mapIndexedNotNull { idx, uri ->
            val meta = queryUriMeta(uri)
            val mime = resolver.getType(uri) ?: "application/octet-stream"
            val (actualSize, sha) = hashAndMeasureUri(uri) ?: return@mapIndexedNotNull null
            PreparedUriItem(
                itemId = idx.toString(),
                uri = uri,
                fileName = meta.first,
                size = if (meta.second > 0) meta.second else actualSize,
                sha256 = sha,
                mimeType = mime
            )
        }
    }

    fun sendPreparedItems(
        host: String,
        port: Int,
        expectedFingerprint: String?,
        transferId: String,
        items: List<PreparedUriItem>,
        shouldCancel: () -> Boolean,
        onConnected: (JSONObject) -> Unit,
        onProgress: (itemId: String, itemBytes: Long, totalBytes: Long, speedBps: Double) -> Unit
    ) {
        val session = connectAndHello(host, port, expectedFingerprint, 6000)
        session.framed.use { framed ->
            onConnected(session.helloAck)

            val totalBytes = items.sumOf { it.size }
            val itemsJson = JSONArray()
            for (item in items) {
                itemsJson.put(JSONObject().apply {
                    put("itemId", item.itemId)
                    put("fileName", item.fileName)
                    put("relativePath", item.fileName)
                    put("size", item.size)
                    put("sha256", item.sha256)
                    put("mimeType", item.mimeType)
                })
            }

            framed.sendJson(JSONObject().apply {
                put("type", "TRANSFER_OFFER")
                put("transferId", transferId)
                put("totalBytes", totalBytes)
                put("items", itemsJson)
            })

            val decision = framed.readJson()
            if (!decision.optBoolean("accepted", false)) {
                throw LanDropException(decision.optString("reason", "对方拒绝接收"))
            }

            if (decision.optBoolean("addedToWhitelist", false)) {
                val ack = session.helloAck
                store.upsertTrustedDevice(
                    deviceId = ack.getString("deviceId"),
                    name = ack.optString("deviceName", host),
                    type = DeviceType.fromWire(ack.optString("deviceType")),
                    fingerprint = session.serverFingerprint,
                    host = host,
                    port = port
                )
            }

            val offsetsJson = decision.optJSONObject("resumeOffsets") ?: JSONObject()
            val itemProgress = mutableMapOf<String, Long>()
            for (it in items) {
                itemProgress[it.itemId] = offsetsJson.optLong(it.itemId, 0L).coerceIn(0L, it.size)
            }

            val startTime = System.currentTimeMillis()
            var sessionBytesSent = 0L
            var lastReport = 0L
            val buf = ByteArray(chunkSize)

            for (item in items) {
                if (shouldCancel()) {
                    framed.sendJson(JSONObject().apply {
                        put("type", "TRANSFER_CANCEL")
                        put("transferId", transferId)
                    })
                    throw LanDropException("传输已取消")
                }

                val offset = itemProgress[item.itemId] ?: 0L
                framed.sendJson(JSONObject().apply {
                    put("type", "ITEM_START")
                    put("transferId", transferId)
                    put("itemId", item.itemId)
                    put("offset", offset)
                })

                if (offset < item.size) {
                    context.contentResolver.openInputStream(item.uri)?.use { stream ->
                        var skipped = 0L
                        while (skipped < offset) {
                            val s = stream.skip(offset - skipped)
                            if (s <= 0L) {
                                val r = stream.read(buf, 0, minOf(buf.size.toLong(), offset - skipped).toInt())
                                if (r <= 0) break
                                skipped += r
                            } else {
                                skipped += s
                            }
                        }

                        var sent = offset
                        while (sent < item.size) {
                            if (shouldCancel()) {
                                framed.sendJson(JSONObject().apply {
                                    put("type", "TRANSFER_CANCEL")
                                    put("transferId", transferId)
                                })
                                throw LanDropException("传输已取消")
                            }
                            val n = stream.read(buf)
                            if (n <= 0) break
                            framed.sendDataChunk(buf, n)
                            sent += n
                            sessionBytesSent += n
                            itemProgress[item.itemId] = sent

                            val now = System.currentTimeMillis()
                            if (now - lastReport >= 120L || sent >= item.size) {
                                val elapsedSec = ((now - startTime).coerceAtLeast(50L)) / 1000.0
                                onProgress(item.itemId, sent, itemProgress.values.sum(), sessionBytesSent / elapsedSec)
                                lastReport = now
                            }
                        }
                    } ?: throw LanDropException("无法读取文件：${item.fileName}")
                }

                framed.sendJson(JSONObject().apply {
                    put("type", "ITEM_END")
                    put("transferId", transferId)
                    put("itemId", item.itemId)
                    put("sha256", item.sha256)
                })

                val ack = framed.readJson()
                if (!ack.optBoolean("ok", false)) {
                    throw LanDropException(ack.optString("error", "对方校验文件失败"))
                }
                itemProgress[item.itemId] = item.size
                val elapsedSec = ((System.currentTimeMillis() - startTime).coerceAtLeast(50L)) / 1000.0
                onProgress(item.itemId, item.size, itemProgress.values.sum(), sessionBytesSent / elapsedSec)
            }

            framed.sendJson(JSONObject().apply {
                put("type", "TRANSFER_COMPLETE")
                put("transferId", transferId)
            })
        }
    }

    private fun queryUriMeta(uri: Uri): Pair<String, Long> {
        var name = "file_${System.currentTimeMillis()}"
        var size = -1L
        runCatching {
            context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { c ->
                if (c.moveToFirst()) {
                    val nIdx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    val sIdx = c.getColumnIndex(OpenableColumns.SIZE)
                    if (nIdx >= 0 && !c.isNull(nIdx)) name = c.getString(nIdx)
                    if (sIdx >= 0 && !c.isNull(sIdx)) size = c.getLong(sIdx)
                }
            }
        }
        return name to size
    }

    private fun hashAndMeasureUri(uri: Uri): Pair<Long, String>? = runCatching {
        val md = MessageDigest.getInstance("SHA-256")
        val buf = ByteArray(256 * 1024)
        var total = 0L
        context.contentResolver.openInputStream(uri)?.use { stream ->
            while (true) {
                val n = stream.read(buf)
                if (n <= 0) break
                md.update(buf, 0, n)
                total += n
            }
        } ?: return null
        total to md.digest().joinToString("") { "%02x".format(it) }
    }.getOrNull()
}
