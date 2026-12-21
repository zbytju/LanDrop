package com.landrop.app.network

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import com.landrop.app.model.*
import com.landrop.app.security.IdentityManager
import com.landrop.app.storage.PersistenceStore
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.util.concurrent.ConcurrentHashMap

class DiscoveryManager(
    private val context: Context,
    private val identity: IdentityManager,
    private val store: PersistenceStore,
    private val client: LanDropClient,
    private val isServerAccepting: () -> Boolean,
    private val onTrustedDeviceOnline: (TrustedDevice, DiscoveredPeer) -> Unit
) {
    private val nsdManager = context.getSystemService(Context.NSD_SERVICE) as NsdManager
    private val wifiManager = context.applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private val mdnsPeers = ConcurrentHashMap<String, DiscoveredPeer>()
    private val udpPeers = ConcurrentHashMap<String, DiscoveredPeer>()
    private val manualPeers = ConcurrentHashMap<String, DiscoveredPeer>()
    private val previouslyOnlineTrusted = mutableSetOf<String>()

    private var discoveryListener: NsdManager.DiscoveryListener? = null
    private var registrationListener: NsdManager.RegistrationListener? = null
    private var multicastLock: WifiManager.MulticastLock? = null
    private var probeJob: Job? = null
    private var periodicJob: Job? = null
    private var resolveWorkerJob: Job? = null
    private val resolveQueue = Channel<NsdServiceInfo>(Channel.UNLIMITED)

    private val udpService = UdpDiscoveryService(
        getLocalAnnouncement = {
            val s = store.settings.value
            UdpDiscoveryService.LocalAnnouncement(
                deviceId = identity.deviceId,
                deviceName = s.deviceName,
                tcpPort = s.listenPort,
                fingerprint = identity.fingerprint,
                isAcceptingConnections = isServerAccepting()
            )
        },
        onPeerDiscovered = { dev ->
            udpPeers[dev.deviceId] = DiscoveredPeer(
                deviceId = dev.deviceId,
                deviceName = dev.deviceName,
                deviceType = dev.deviceType,
                host = dev.host,
                port = dev.port,
                fingerprint = dev.fingerprint.takeIf { it.isNotEmpty() },
                source = DiscoverySource.MDNS,
                isOnline = true,
                lastSeen = System.currentTimeMillis()
            )
            rebuildMergedPeers()
        }
    )

    private val _peers = MutableStateFlow<List<DiscoveredPeer>>(emptyList())
    val peers: StateFlow<List<DiscoveredPeer>> = _peers.asStateFlow()

    private val _isScanning = MutableStateFlow(false)
    val isScanning: StateFlow<Boolean> = _isScanning.asStateFlow()

    @Synchronized
    fun startDiscovery() {
        stopDiscovery()
        _isScanning.value = true
        acquireMulticastLock()
        startResolveWorker()
        startNsdBrowse()
        udpService.start()
        probeManualEndpointsNow()
        periodicJob = scope.launch {
            while (isActive) {
                delay(8_000L)
                pruneStaleUdpPeers()
                udpService.sendDiscoverBroadcast()
                probeManualEndpointsNow()
            }
        }
    }

    @Synchronized
    fun stopDiscovery() {
        _isScanning.value = false
        periodicJob?.cancel()
        periodicJob = null
        probeJob?.cancel()
        probeJob = null
        resolveWorkerJob?.cancel()
        resolveWorkerJob = null
        udpService.stop()
        discoveryListener?.let {
            runCatching { nsdManager.stopServiceDiscovery(it) }
        }
        discoveryListener = null
        releaseMulticastLock()
    }

    fun refreshNow() {
        if (discoveryListener == null) {
            startDiscovery()
        } else {
            udpService.sendDiscoverBroadcast()
            probeManualEndpointsNow()
        }
    }

    fun announceOnlineNow() {
        udpService.start()
        udpService.sendAnnounceBroadcast()
    }

    private fun pruneStaleUdpPeers() {
        val cutoff = System.currentTimeMillis() - 30_000L
        var changed = false
        val it = udpPeers.entries.iterator()
        while (it.hasNext()) {
            if (it.next().value.lastSeen < cutoff) {
                it.remove()
                changed = true
            }
        }
        if (changed) rebuildMergedPeers()
    }

    private fun startResolveWorker() {
        resolveWorkerJob?.cancel()
        resolveWorkerJob = scope.launch {
            for (info in resolveQueue) {
                resolveServiceSequentially(info)
            }
        }
    }

    @Synchronized
    fun advertiseService(port: Int, deviceName: String) {
        stopAdvertising()
        val info = NsdServiceInfo().apply {
            serviceName = deviceName.take(40)
            serviceType = "_landrop._tcp."
            setPort(port)
            setAttribute("id", identity.deviceId)
            setAttribute("name", deviceName.take(48))
            setAttribute("type", DeviceType.ANDROID.wireValue)
            setAttribute("fp", identity.fingerprint.take(16))
            setAttribute("ver", "1")
        }
        val listener = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(serviceInfo: NsdServiceInfo) {}
            override fun onRegistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {}
            override fun onServiceUnregistered(serviceInfo: NsdServiceInfo) {}
            override fun onUnregistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {}
        }
        registrationListener = listener
        runCatching {
            nsdManager.registerService(info, NsdManager.PROTOCOL_DNS_SD, listener)
        }
    }

    @Synchronized
    fun stopAdvertising() {
        registrationListener?.let {
            runCatching { nsdManager.unregisterService(it) }
        }
        registrationListener = null
    }

    private fun startNsdBrowse() {
        val listener = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(regType: String) {}

            override fun onServiceFound(serviceInfo: NsdServiceInfo) {
                if (!serviceInfo.serviceType.contains("_landrop._tcp")) return
                resolveQueue.trySend(serviceInfo)
            }

            override fun onServiceLost(serviceInfo: NsdServiceInfo) {
                val lostName = serviceInfo.serviceName
                mdnsPeers.entries.removeIf { it.value.deviceName == lostName }
                rebuildMergedPeers()
            }

            override fun onDiscoveryStopped(serviceType: String) {}
            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
                _isScanning.value = false
            }
            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {}
        }
        discoveryListener = listener
        runCatching {
            nsdManager.discoverServices("_landrop._tcp.", NsdManager.PROTOCOL_DNS_SD, listener)
        }
    }

    @Suppress("DEPRECATION")
    private suspend fun resolveServiceSequentially(serviceInfo: NsdServiceInfo) {
        val deferred = CompletableDeferred<NsdServiceInfo?>()
        runCatching {
            nsdManager.resolveService(serviceInfo, object : NsdManager.ResolveListener {
                override fun onResolveFailed(info: NsdServiceInfo, errorCode: Int) {
                    deferred.complete(null)
                }
                override fun onServiceResolved(info: NsdServiceInfo) {
                    deferred.complete(info)
                }
            })
        }.onFailure {
            deferred.complete(null)
        }

        val resolved = withTimeoutOrNull(2500L) { deferred.await() } ?: return
        val host = resolved.host?.hostAddress ?: return
        val port = resolved.port
        val attrs = resolved.attributes
        val id = attrs["id"]?.toString(Charsets.UTF_8) ?: "$host:$port"
        if (id == identity.deviceId) return
        val name = attrs["name"]?.toString(Charsets.UTF_8)?.ifBlank { resolved.serviceName } ?: resolved.serviceName
        val type = DeviceType.fromWire(attrs["type"]?.toString(Charsets.UTF_8))
        val fp = attrs["fp"]?.toString(Charsets.UTF_8)

        mdnsPeers[id] = DiscoveredPeer(
            deviceId = id,
            deviceName = name,
            deviceType = type,
            host = host,
            port = port,
            fingerprint = fp,
            source = DiscoverySource.MDNS,
            isOnline = true
        )
        rebuildMergedPeers()
    }

    fun probeManualEndpointsNow() {
        probeJob?.cancel()
        probeJob = scope.launch {
            val targets = linkedMapOf<String, Triple<String, Int, String?>>()
            for (ep in store.manualEndpoints.value) {
                val key = "${ep.host}:${ep.port}"
                val expectedFp = ep.lastKnownDeviceId?.let { store.trustedDevice(it)?.fingerprint }
                targets[key] = Triple(ep.host, ep.port, expectedFp)
            }
            for (dev in store.trustedDevices.value) {
                val host = dev.lastHost ?: continue
                val key = "$host:${dev.lastPort}"
                targets.putIfAbsent(key, Triple(host, dev.lastPort, dev.fingerprint))
            }

            val results = targets.values.map { (host, port, fp) ->
                async {
                    runCatching {
                        val pong = client.ping(host, port, fp, timeoutMs = 1800)
                        if (pong.deviceId == identity.deviceId) return@runCatching null
                        store.addManualEndpoint(host, port, deviceId = pong.deviceId, deviceName = pong.deviceName)
                        DiscoveredPeer(
                            deviceId = pong.deviceId,
                            deviceName = pong.deviceName,
                            deviceType = pong.deviceType,
                            host = host,
                            port = port,
                            fingerprint = pong.fingerprint,
                            source = DiscoverySource.MANUAL_IP,
                            isOnline = true,
                            acceptingTransfers = pong.acceptingTransfers,
                            clipboardEnabled = pong.clipboardEnabled,
                            viaRelay = pong.viaRelay
                        )
                    }.getOrNull()
                }
            }.awaitAll().filterNotNull()

            manualPeers.clear()
            for (p in results) {
                manualPeers[p.deviceId] = p
            }
            rebuildMergedPeers()
        }
    }

    suspend fun probeSingleManualIP(host: String, port: Int): PongInfo = withContext(Dispatchers.IO) {
        val pong = client.ping(host, port, expectedFingerprint = null, timeoutMs = 2500)
        manualPeers[pong.deviceId] = DiscoveredPeer(
            deviceId = pong.deviceId,
            deviceName = pong.deviceName,
            deviceType = pong.deviceType,
            host = host,
            port = port,
            fingerprint = pong.fingerprint,
            source = DiscoverySource.MANUAL_IP,
            isOnline = true,
            acceptingTransfers = pong.acceptingTransfers,
            clipboardEnabled = pong.clipboardEnabled,
            viaRelay = pong.viaRelay
        )
        rebuildMergedPeers()
        pong
    }

    @Synchronized
    private fun rebuildMergedPeers() {
        val merged = linkedMapOf<String, DiscoveredPeer>()
        merged.putAll(mdnsPeers)
        merged.putAll(udpPeers)
        merged.putAll(manualPeers)

        val sorted = merged.values.sortedWith(
            compareByDescending<DiscoveredPeer> { store.trustedDevice(it.deviceId) != null }
                .thenBy { it.deviceName.lowercase() }
        )

        val settings = store.settings.value
        val onlineTrustedNow = sorted.mapNotNull { p ->
            store.trustedDevice(p.deviceId)?.let { it.id to (it to p) }
        }.toMap()

        for ((id, pair) in onlineTrustedNow) {
            if (id !in previouslyOnlineTrusted) {
                if (settings.notifyOnDeviceOnline || pair.first.notifyOnOnline) {
                    onTrustedDeviceOnline(pair.first, pair.second)
                }
            }
        }
        previouslyOnlineTrusted.clear()
        previouslyOnlineTrusted.addAll(onlineTrustedNow.keys)

        _peers.value = sorted
    }

    private fun acquireMulticastLock() {
        runCatching {
            if (multicastLock == null) {
                multicastLock = wifiManager.createMulticastLock("LanDropMdns").apply {
                    setReferenceCounted(false)
                    acquire()
                }
            }
        }
    }

    private fun releaseMulticastLock() {
        runCatching {
            if (multicastLock?.isHeld == true) {
                multicastLock?.release()
            }
        }
        multicastLock = null
    }
}
