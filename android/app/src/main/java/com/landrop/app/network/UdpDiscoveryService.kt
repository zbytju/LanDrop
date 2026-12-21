package com.landrop.app.network

import android.util.Log
import com.landrop.app.model.DeviceType
import kotlinx.coroutines.*
import org.json.JSONObject
import java.net.*

data class UdpDiscoveredDevice(
    val deviceId: String,
    val deviceName: String,
    val deviceType: DeviceType,
    val host: String,
    val port: Int,
    val fingerprint: String
)

/**
 * Lightweight UDP LAN broadcast + multicast discovery on port 53318.
 * Works reliably on Android ROMs (MagicOS/MIUI/ColorOS) where NsdManager is flaky or blocked.
 */
class UdpDiscoveryService(
    private val getLocalAnnouncement: () -> LocalAnnouncement,
    private val onPeerDiscovered: (UdpDiscoveredDevice) -> Unit
) {
    data class LocalAnnouncement(
        val deviceId: String,
        val deviceName: String,
        val tcpPort: Int,
        val fingerprint: String,
        val isAcceptingConnections: Boolean
    )

    companion object {
        const val UDP_PORT = 53318
        const val MULTICAST_GROUP = "224.0.0.167"
        private const val TAG = "LanDropUdp"
    }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private var socket: MulticastSocket? = null
    private var listenJob: Job? = null

    @Synchronized
    fun start() {
        if (listenJob?.isActive == true) {
            sendDiscoverBroadcast()
            return
        }
        listenJob = scope.launch {
            try {
                val ms = MulticastSocket(null).apply {
                    reuseAddress = true
                    broadcast = true
                    soTimeout = 1500
                    bind(InetSocketAddress(UDP_PORT))
                }
                runCatching {
                    val group = InetAddress.getByName(MULTICAST_GROUP)
                    ms.joinGroup(group)
                }
                socket = ms

                // Send initial discover burst
                sendPacketNow(ms, "DISCOVER")

                val buf = ByteArray(2048)
                while (isActive && !ms.isClosed) {
                    try {
                        val packet = DatagramPacket(buf, buf.size)
                        ms.receive(packet)
                        val senderIp = packet.address?.hostAddress ?: continue
                        val payload = String(packet.data, 0, packet.length, Charsets.UTF_8)
                        handlePacket(ms, payload, senderIp, packet.address)
                    } catch (_: SocketTimeoutException) {
                        // normal wakeup to check isActive
                    }
                }
            } catch (e: Throwable) {
                Log.w(TAG, "UDP discovery stopped: ${e.message}")
            }
        }
    }

    @Synchronized
    fun stop() {
        listenJob?.cancel()
        listenJob = null
        runCatching { socket?.close() }
        socket = null
    }

    fun sendDiscoverBroadcast() {
        scope.launch {
            val s = socket ?: return@launch
            if (!s.isClosed) {
                sendPacketNow(s, "DISCOVER")
            }
        }
    }

    fun sendAnnounceBroadcast() {
        scope.launch {
            val s = socket ?: return@launch
            if (!s.isClosed) {
                sendPacketNow(s, "ANNOUNCE")
            }
        }
    }

    private fun handlePacket(
        ms: MulticastSocket,
        payload: String,
        senderIp: String,
        senderAddress: InetAddress
    ) {
        val json = runCatching { JSONObject(payload) }.getOrNull() ?: return
        val kind = json.optString("type")
        val devId = json.optString("id")
        val devName = json.optString("name")
        val tcpPort = json.optInt("port", 0)
        if (devId.isEmpty() || tcpPort !in 1..65535) return

        val local = getLocalAnnouncement()
        if (devId == local.deviceId) return

        val devType = DeviceType.fromWire(json.optString("deviceType"))
        val fp = json.optString("fp", "")
        val peerAccepting = json.optBoolean("accepting", true)

        if (peerAccepting) {
            onPeerDiscovered(
                UdpDiscoveredDevice(
                    deviceId = devId,
                    deviceName = devName.ifBlank { senderIp },
                    deviceType = devType,
                    host = senderIp,
                    port = tcpPort,
                    fingerprint = fp
                )
            )
        }

        if (kind == "DISCOVER" && local.isAcceptingConnections) {
            val reply = buildPacketBytes("ANNOUNCE", local)
            runCatching {
                ms.send(DatagramPacket(reply, reply.size, senderAddress, UDP_PORT))
            }
        }
    }

    private fun sendPacketNow(ms: MulticastSocket, kind: String) {
        val local = getLocalAnnouncement()
        val bytes = buildPacketBytes(kind, local)
        val targets = linkedSetOf("255.255.255.255", MULTICAST_GROUP)
        targets.addAll(subnetBroadcastAddresses())

        for (ip in targets) {
            runCatching {
                val addr = InetAddress.getByName(ip)
                ms.send(DatagramPacket(bytes, bytes.size, addr, UDP_PORT))
            }
        }
    }

    private fun buildPacketBytes(kind: String, local: LocalAnnouncement): ByteArray {
        return JSONObject().apply {
            put("type", kind)
            put("v", 1)
            put("id", local.deviceId)
            put("name", local.deviceName)
            put("deviceType", DeviceType.ANDROID.wireValue)
            put("port", local.tcpPort)
            put("fp", local.fingerprint)
            put("accepting", local.isAcceptingConnections)
        }.toString().toByteArray(Charsets.UTF_8)
    }

    private fun subnetBroadcastAddresses(): List<String> {
        val list = mutableListOf<String>()
        runCatching {
            val ifaces = NetworkInterface.getNetworkInterfaces() ?: return emptyList()
            for (ni in ifaces) {
                if (!ni.isUp || ni.isLoopback || ni.isVirtual) continue
                for (ia in ni.interfaceAddresses) {
                    val bcast = ia.broadcast
                    if (bcast is Inet4Address) {
                        bcast.hostAddress?.let { list.add(it) }
                    }
                }
            }
        }
        return list
    }
}
