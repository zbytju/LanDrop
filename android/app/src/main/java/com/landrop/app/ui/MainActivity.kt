package com.landrop.app.ui

import android.Manifest
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import com.journeyapps.barcodescanner.ScanContract
import com.journeyapps.barcodescanner.ScanOptions
import com.landrop.app.controller.LanDropController
import com.landrop.app.model.*
import com.landrop.app.service.LanDropService
import com.landrop.app.ui.theme.FormatUtils
import com.landrop.app.ui.theme.LanDropTheme

class MainActivity : ComponentActivity() {

    private val notifPermLauncher = registerForActivityResult(
        ActivityResultContracts.RequestPermission()
    ) {}

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            notifPermLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
        }

        val controller = LanDropController.shared

        setContent {
            LanDropTheme {
                LanDropMainApp(controller = controller)
            }
        }
    }

    override fun onStart() {
        super.onStart()
        LanDropController.shared.setAppInForeground(true)
    }

    override fun onStop() {
        super.onStop()
        LanDropController.shared.setAppInForeground(false)
    }

    override fun onResume() {
        super.onResume()
        LanDropController.shared.discovery.refreshNow()
        LanDropController.shared.refreshLocalIps()
    }
}

private enum class AppTab(val label: String) {
    DEVICES("设备"),
    TRANSFERS("记录"),
    LOCAL("本机"),
    SETTINGS("设置")
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun LanDropMainApp(controller: LanDropController) {
    var currentTab by remember { mutableStateOf(AppTab.DEVICES) }
    val pendingApprovals by controller.pendingApprovals.collectAsState()
    val toastMsg by controller.toastMessage.collectAsState()
    val isReceiving by controller.isReceivingEnabled.collectAsState()

    val snackbarHostState = remember { SnackbarHostState() }
    LaunchedEffect(toastMsg) {
        toastMsg?.let { snackbarHostState.showSnackbar(it) }
    }

    // Pending approval modal dialog
    val activeApproval = pendingApprovals.firstOrNull()
    if (activeApproval != null) {
        AlertDialog(
            onDismissRequest = {},
            icon = { Icon(Icons.Default.VerifiedUser, contentDescription = null) },
            title = {
                Text(if (activeApproval.isPairOnly) "收到信任配对请求" else "收到来自 ${activeApproval.peerName} 的传输")
            },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text(activeApproval.fileSummary, fontWeight = FontWeight.Medium)
                    if (activeApproval.totalBytes > 0) {
                        Text("大小：${FormatUtils.formatBytes(activeApproval.totalBytes)}", style = MaterialTheme.typography.bodySmall)
                    }
                    Text(
                        "来源 IP：${activeApproval.peerHost}\n设备指纹：${activeApproval.peerFingerprint.take(8).uppercase()}",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                    if (!activeApproval.textPreview.isNullOrBlank()) {
                        Surface(
                            color = MaterialTheme.colorScheme.surfaceVariant,
                            shape = RoundedCornerShape(8.dp)
                        ) {
                            Text(
                                text = activeApproval.textPreview,
                                modifier = Modifier.padding(10.dp),
                                style = MaterialTheme.typography.bodySmall,
                                maxLines = 4,
                                overflow = TextOverflow.Ellipsis
                            )
                        }
                    }
                }
            },
            confirmButton = {
                Button(onClick = {
                    controller.resolveApproval(activeApproval.id, ApprovalChoice.ACCEPT_AND_WHITELIST)
                }) {
                    Text("接受并加入白名单")
                }
            },
            dismissButton = {
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    if (!activeApproval.isPairOnly) {
                        TextButton(onClick = {
                            controller.resolveApproval(activeApproval.id, ApprovalChoice.ACCEPT_ONCE)
                        }) {
                            Text("仅本次")
                        }
                    }
                    TextButton(onClick = {
                        controller.resolveApproval(activeApproval.id, ApprovalChoice.DECLINE)
                    }) {
                        Text("拒绝")
                    }
                }
            }
        )
    }

    Scaffold(
        topBar = {
            TopAppBar(
                title = {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text("LanDrop", fontWeight = FontWeight.Bold)
                        Spacer(Modifier.width(10.dp))
                        AssistChip(
                            onClick = { controller.toggleReceivingService() },
                            label = { Text(if (isReceiving) "接收中" else "接收关闭") },
                            leadingIcon = {
                                Box(
                                    modifier = Modifier
                                        .size(8.dp)
                                        .clip(CircleShape)
                                        .background(if (isReceiving) Color(0xFF2E7D32) else Color.Gray)
                                )
                            }
                        )
                    }
                },
                actions = {
                    IconButton(onClick = {
                        controller.discovery.refreshNow()
                        controller.refreshLocalIps()
                    }) {
                        Icon(Icons.Default.Refresh, contentDescription = "刷新")
                    }
                }
            )
        },
        snackbarHost = { SnackbarHost(snackbarHostState) },
        bottomBar = {
            NavigationBar {
                AppTab.entries.forEach { tab ->
                    NavigationBarItem(
                        selected = currentTab == tab,
                        onClick = { currentTab = tab },
                        icon = {
                            Icon(
                                when (tab) {
                                    AppTab.DEVICES -> Icons.Default.Devices
                                    AppTab.TRANSFERS -> Icons.Default.SwapVert
                                    AppTab.LOCAL -> Icons.Default.QrCode2
                                    AppTab.SETTINGS -> Icons.Default.Tune
                                },
                                contentDescription = tab.label
                            )
                        },
                        label = { Text(tab.label) }
                    )
                }
            }
        }
    ) { padding ->
        Box(modifier = Modifier.fillMaxSize().padding(padding)) {
            when (currentTab) {
                AppTab.DEVICES -> DevicesScreen(controller)
                AppTab.TRANSFERS -> TransfersScreen(controller)
                AppTab.LOCAL -> LocalScreen(controller)
                AppTab.SETTINGS -> SettingsScreen(controller)
            }
        }
    }
}

@Composable
private fun DevicesScreen(controller: LanDropController) {
    val context = LocalContext.current
    val peers by controller.discovery.peers.collectAsState()
    val trustedList by controller.store.trustedDevices.collectAsState()
    val manualList by controller.store.manualEndpoints.collectAsState()
    val settings by controller.store.settings.collectAsState()
    val trustedMap = remember(trustedList) { trustedList.associateBy { it.id } }

    var pendingSendPeer by remember { mutableStateOf<DiscoveredPeer?>(null) }
    var textTargetPeer by remember { mutableStateOf<DiscoveredPeer?>(null) }
    var textDraft by remember { mutableStateOf("") }
    var editingDevice by remember { mutableStateOf<TrustedDevice?>(null) }
    var aliasDraft by remember { mutableStateOf("") }

    var manualHost by remember { mutableStateOf("") }
    var manualPort by remember { mutableStateOf("53317") }
    var manualLabel by remember { mutableStateOf("") }
    var isProbing by remember { mutableStateOf(false) }
    var probeStatus by remember { mutableStateOf<String?>(null) }

    val filePicker = rememberLauncherForActivityResult(
        contract = ActivityResultContracts.OpenMultipleDocuments()
    ) { uris ->
        val peer = pendingSendPeer
        pendingSendPeer = null
        if (peer != null && uris.isNotEmpty()) {
            LanDropService.dispatchSendUris(context, uris, peer)
            controller.showToast("开始后台发送 ${uris.size} 个文件到 ${trustedMap[peer.deviceId]?.displayName ?: peer.deviceName}")
        }
    }

    val qrScanner = rememberLauncherForActivityResult(ScanContract()) { result ->
        val raw = result.contents
        if (!raw.isNullOrBlank()) {
            controller.handleScannedQr(raw) {}
        }
    }

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(16.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp)
    ) {
        // Quick action bar: Scan QR from Mac
        item {
            ElevatedCard(modifier = Modifier.fillMaxWidth()) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(14.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Icon(
                        Icons.Default.QrCodeScanner,
                        contentDescription = null,
                        tint = MaterialTheme.colorScheme.primary
                    )
                    Spacer(Modifier.width(12.dp))
                    Column(modifier = Modifier.weight(1f)) {
                        Text("扫码快速连接跨网段主机 / 中继", style = MaterialTheme.typography.titleSmall)
                        Text(
                            "扫设备二维码自动配对，或扫 Mac 中继二维码绕过无线隔离",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                    FilledTonalButton(onClick = {
                        val opts = ScanOptions().apply {
                            setCaptureActivity(PortraitCaptureActivity::class.java)
                            setPrompt("竖屏对准对方 LanDrop 二维码")
                            setBeepEnabled(false)
                            setOrientationLocked(true)
                        }
                        qrScanner.launch(opts)
                    }) {
                        Text("扫码")
                    }
                }
            }
        }

        // Online peers header
        item {
            Text(
                text = "在线设备 (${peers.size})",
                style = MaterialTheme.typography.titleMedium,
                fontWeight = FontWeight.SemiBold
            )
        }

        if (peers.isEmpty()) {
            item {
                OutlinedCard(modifier = Modifier.fillMaxWidth()) {
                    Column(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(20.dp),
                        horizontalAlignment = Alignment.CenterHorizontally
                    ) {
                        Icon(Icons.Default.WifiFind, contentDescription = null, tint = MaterialTheme.colorScheme.outline)
                        Spacer(Modifier.height(6.dp))
                        Text("正在搜索局域网与手动 IP 设备…", style = MaterialTheme.typography.bodyMedium)
                        Text(
                            "如果目标主机位于有线或跨子网环境，请扫码或在下方手动添加 IP。",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                }
            }
        } else {
            items(peers, key = { "peer_${it.deviceId}" }) { peer ->
                val trusted = trustedMap[peer.deviceId]
                ElevatedCard(modifier = Modifier.fillMaxWidth()) {
                    Column(
                        modifier = Modifier.padding(14.dp),
                        verticalArrangement = Arrangement.spacedBy(10.dp)
                    ) {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Box(
                                modifier = Modifier
                                    .size(40.dp)
                                    .clip(CircleShape)
                                    .background(MaterialTheme.colorScheme.primaryContainer),
                                contentAlignment = Alignment.Center
                            ) {
                                Icon(
                                    imageVector = when (peer.deviceType) {
                                        DeviceType.MACOS -> Icons.Default.LaptopMac
                                        DeviceType.ANDROID -> Icons.Default.Smartphone
                                        DeviceType.UNKNOWN -> Icons.Default.Devices
                                    },
                                    contentDescription = null,
                                    tint = MaterialTheme.colorScheme.onPrimaryContainer
                                )
                            }
                            Spacer(Modifier.width(12.dp))
                            Column(modifier = Modifier.weight(1f)) {
                                Row(verticalAlignment = Alignment.CenterVertically) {
                                    Text(
                                        text = trusted?.displayName ?: peer.deviceName,
                                        style = MaterialTheme.typography.titleSmall,
                                        fontWeight = FontWeight.SemiBold
                                    )
                                    if (trusted != null) {
                                        Spacer(Modifier.width(6.dp))
                                        Icon(
                                            Icons.Default.VerifiedUser,
                                            contentDescription = "白名单",
                                            modifier = Modifier.size(16.dp),
                                            tint = MaterialTheme.colorScheme.primary
                                        )
                                    }
                                }
                                val linkTag = when {
                                    peer.viaRelay -> "中继转发"
                                    peer.source == DiscoverySource.MANUAL_IP -> "IP直连"
                                    else -> "局域网"
                                }
                                Text(
                                    text = "${peer.host}:${peer.port} · $linkTag",
                                    style = MaterialTheme.typography.bodySmall,
                                    color = if (peer.viaRelay) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant
                                )
                            }
                        }

                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.spacedBy(8.dp)
                        ) {
                            Button(
                                onClick = {
                                    pendingSendPeer = peer
                                    filePicker.launch(arrayOf("*/*"))
                                },
                                modifier = Modifier.weight(1f)
                            ) {
                                Icon(Icons.AutoMirrored.Filled.Send, contentDescription = null, modifier = Modifier.size(16.dp))
                                Spacer(Modifier.width(6.dp))
                                Text("发文件")
                            }
                            if (settings.clipboardSyncEnabled) {
                                OutlinedButton(onClick = { controller.sendCurrentClipboard(peer) }) {
                                    Text("推剪贴板")
                                }
                                IconButton(onClick = {
                                    textDraft = ""
                                    textTargetPeer = peer
                                }) {
                                    Icon(Icons.Default.ChatBubbleOutline, contentDescription = "发文本")
                                }
                            }
                            if (trusted == null) {
                                OutlinedButton(onClick = { controller.sendPairRequest(peer) }) {
                                    Text("信任")
                                }
                            }
                        }
                    }
                }
            }
        }

        // Manual IP Card
        item {
            OutlinedCard(modifier = Modifier.fillMaxWidth()) {
                Column(
                    modifier = Modifier.padding(14.dp),
                    verticalArrangement = Arrangement.spacedBy(10.dp)
                ) {
                    Text("手动添加 IP 地址（跨网段 / 有线直连）", style = MaterialTheme.typography.titleSmall)
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedTextField(
                            value = manualHost,
                            onValueChange = { manualHost = it },
                            label = { Text("IP 地址") },
                            placeholder = { Text("例如 10.20.30.40") },
                            singleLine = true,
                            modifier = Modifier.weight(1f)
                        )
                        OutlinedTextField(
                            value = manualPort,
                            onValueChange = { manualPort = it },
                            label = { Text("端口") },
                            singleLine = true,
                            modifier = Modifier.width(92.dp)
                        )
                    }
                    Row(
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        OutlinedTextField(
                            value = manualLabel,
                            onValueChange = { manualLabel = it },
                            label = { Text("备注（如：办公桌面主机）") },
                            singleLine = true,
                            modifier = Modifier.weight(1f)
                        )
                        Button(
                            enabled = manualHost.isNotBlank() && !isProbing,
                            onClick = {
                                isProbing = true
                                probeStatus = "正在探测 ${manualHost.trim()}…"
                                val port = manualPort.toIntOrNull() ?: 53317
                                controller.addAndProbeManualIP(
                                    host = manualHost.trim(),
                                    port = port,
                                    label = manualLabel.trim().takeIf { it.isNotEmpty() },
                                    sendPairRequest = true
                                ) { res ->
                                    isProbing = false
                                    res.onSuccess { pong ->
                                        probeStatus = "已连通：${pong.deviceName}"
                                        manualHost = ""
                                        manualLabel = ""
                                    }.onFailure { err ->
                                        probeStatus = "已保存 IP，暂未连通：${err.message}"
                                    }
                                }
                            }
                        ) {
                            Text(if (isProbing) "探测中" else "探测添加")
                        }
                    }
                    probeStatus?.let {
                        Text(it, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.primary)
                    }

                    if (manualList.isNotEmpty()) {
                        HorizontalDivider()
                        manualList.forEach { ep ->
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                Column(modifier = Modifier.weight(1f)) {
                                    Text(
                                        ep.label ?: ep.lastKnownName ?: ep.host,
                                        style = MaterialTheme.typography.bodyMedium,
                                        fontWeight = FontWeight.Medium
                                    )
                                    Text(
                                        "${ep.host}:${ep.port}",
                                        style = MaterialTheme.typography.bodySmall,
                                        fontFamily = FontFamily.Monospace,
                                        color = MaterialTheme.colorScheme.onSurfaceVariant
                                    )
                                }
                                IconButton(onClick = { controller.store.removeManualEndpoint(ep.id) }) {
                                    Icon(Icons.Default.DeleteOutline, contentDescription = "删除")
                                }
                            }
                        }
                    }
                }
            }
        }

        // Trusted Whitelist Section
        item {
            Text(
                text = "受信任白名单设备 (${trustedList.size})",
                style = MaterialTheme.typography.titleMedium,
                fontWeight = FontWeight.SemiBold
            )
        }

        if (trustedList.isEmpty()) {
            item {
                Text(
                    text = "暂无白名单设备。首次向 Mac 发文件或扫码后，设备会自动记录到白名单，之后即可免确认自动接收。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }
        } else {
            items(trustedList, key = { "trusted_${it.id}" }) { dev ->
                OutlinedCard(modifier = Modifier.fillMaxWidth()) {
                    Column(
                        modifier = Modifier.padding(14.dp),
                        verticalArrangement = Arrangement.spacedBy(6.dp)
                    ) {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Column(modifier = Modifier.weight(1f)) {
                                Text(dev.displayName, style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
                                Text(
                                    "指纹 ${dev.shortFingerprint} · 上次 IP ${dev.lastHost ?: "未知"}:${dev.lastPort}",
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant
                                )
                            }
                            IconButton(onClick = {
                                editingDevice = dev
                                aliasDraft = dev.customAlias ?: dev.originalName
                            }) {
                                Icon(Icons.Default.Edit, contentDescription = "修改备注")
                            }
                            IconButton(onClick = { controller.store.removeTrustedDevice(dev.id) }) {
                                Icon(Icons.Default.DeleteOutline, contentDescription = "移除")
                            }
                        }
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.SpaceBetween,
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            Text("允许免确认自动接收", style = MaterialTheme.typography.bodySmall)
                            Switch(
                                checked = dev.autoReceive,
                                onCheckedChange = {
                                    controller.store.updateTrustedDevice(dev.copy(autoReceive = it))
                                }
                            )
                        }
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.SpaceBetween,
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            Text("设备上线时提醒我", style = MaterialTheme.typography.bodySmall)
                            Switch(
                                checked = dev.notifyOnOnline,
                                onCheckedChange = {
                                    controller.store.updateTrustedDevice(dev.copy(notifyOnOnline = it))
                                }
                            )
                        }
                    }
                }
            }
        }
    }

    // Compose text dialog
    val targetForText = textTargetPeer
    if (targetForText != null) {
        AlertDialog(
            onDismissRequest = { textTargetPeer = null },
            title = { Text("发送文本到 ${trustedMap[targetForText.deviceId]?.displayName ?: targetForText.deviceName}") },
            text = {
                OutlinedTextField(
                    value = textDraft,
                    onValueChange = { textDraft = it },
                    label = { Text("输入文字或链接") },
                    minLines = 3,
                    modifier = Modifier.fillMaxWidth()
                )
            },
            confirmButton = {
                Button(
                    enabled = textDraft.isNotBlank(),
                    onClick = {
                        controller.sendTextInBackground(textDraft, targetForText, copyToClipboard = true)
                        textTargetPeer = null
                    }
                ) { Text("发送") }
            },
            dismissButton = {
                TextButton(onClick = { textTargetPeer = null }) { Text("取消") }
            }
        )
    }

    // Edit alias dialog
    val devEdit = editingDevice
    if (devEdit != null) {
        AlertDialog(
            onDismissRequest = { editingDevice = null },
            title = { Text("修改设备备注名") },
            text = {
                OutlinedTextField(
                    value = aliasDraft,
                    onValueChange = { aliasDraft = it },
                    label = { Text("自定义备注") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth()
                )
            },
            confirmButton = {
                Button(onClick = {
                    controller.store.updateTrustedDevice(devEdit.copy(customAlias = aliasDraft.trim()))
                    editingDevice = null
                }) { Text("保存") }
            },
            dismissButton = {
                TextButton(onClick = { editingDevice = null }) { Text("取消") }
            }
        )
    }
}

@Composable
private fun TransfersScreen(controller: LanDropController) {
    val context = LocalContext.current
    val history by controller.store.transferHistory.collectAsState()

    Column(modifier = Modifier.fillMaxSize()) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 16.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            Text("传输记录 (${history.size})", style = MaterialTheme.typography.titleMedium, modifier = Modifier.weight(1f))
            if (history.isNotEmpty()) {
                TextButton(onClick = { controller.store.clearCompletedHistory() }) {
                    Text("清除已完成")
                }
            }
        }

        if (history.isEmpty()) {
            Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                Text("暂无传输记录", color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        } else {
            LazyColumn(
                contentPadding = PaddingValues(horizontal = 16.dp, vertical = 8.dp),
                verticalArrangement = Arrangement.spacedBy(10.dp)
            ) {
                items(history, key = { "history_${it.id}" }) { rec ->
                    ElevatedCard(modifier = Modifier.fillMaxWidth()) {
                        Column(
                            modifier = Modifier.padding(14.dp),
                            verticalArrangement = Arrangement.spacedBy(6.dp)
                        ) {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Icon(
                                    imageVector = if (rec.direction == TransferDirection.SEND) Icons.Default.Upload else Icons.Default.Download,
                                    contentDescription = null,
                                    tint = MaterialTheme.colorScheme.primary
                                )
                                Spacer(Modifier.width(8.dp))
                                Text(
                                    text = rec.summaryTitle,
                                    style = MaterialTheme.typography.titleSmall,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                    modifier = Modifier.weight(1f)
                                )
                                Text(
                                    text = when (rec.status) {
                                        TransferStatus.PREPARING -> "准备中"
                                        TransferStatus.WAITING_APPROVAL -> "等待确认"
                                        TransferStatus.IN_PROGRESS -> "传输中"
                                        TransferStatus.PAUSED -> "已暂停"
                                        TransferStatus.COMPLETED -> "已完成"
                                        TransferStatus.FAILED -> "失败"
                                        TransferStatus.CANCELLED -> "已取消"
                                        TransferStatus.DECLINED -> "已拒绝"
                                    },
                                    style = MaterialTheme.typography.labelSmall,
                                    color = MaterialTheme.colorScheme.primary
                                )
                            }

                            val meta = buildString {
                                append(if (rec.direction == TransferDirection.SEND) "发往 " else "来自 ")
                                append(rec.peerName)
                                if (rec.totalBytes > 0) {
                                    append(" · ${FormatUtils.formatBytes(rec.transferredBytes)} / ${FormatUtils.formatBytes(rec.totalBytes)}")
                                }
                                if (rec.status == TransferStatus.IN_PROGRESS && rec.speedBytesPerSec > 1) {
                                    append(" · ${FormatUtils.formatSpeed(rec.speedBytesPerSec)}")
                                }
                            }
                            Text(meta, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)

                            if (rec.status == TransferStatus.IN_PROGRESS || rec.status == TransferStatus.PAUSED) {
                                LinearProgressIndicator(
                                    progress = { rec.progress },
                                    modifier = Modifier.fillMaxWidth()
                                )
                            }

                            rec.errorMessage?.takeIf { rec.status != TransferStatus.COMPLETED }?.let {
                                Text(it, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error)
                            }

                            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                if (rec.status == TransferStatus.IN_PROGRESS && rec.direction == TransferDirection.SEND) {
                                    OutlinedButton(onClick = { controller.cancelTransfer(rec.id) }) {
                                        Text("取消")
                                    }
                                }
                                if ((rec.status == TransferStatus.FAILED || rec.status == TransferStatus.PAUSED) &&
                                    rec.direction == TransferDirection.SEND && rec.kind == TransferKind.FILES
                                ) {
                                    Button(onClick = { controller.retryOrResume(rec) }) {
                                        Text("断点续传 / 重试")
                                    }
                                }
                                if (rec.status == TransferStatus.COMPLETED &&
                                    rec.direction == TransferDirection.RECEIVE && rec.kind == TransferKind.FILES
                                ) {
                                    OutlinedButton(onClick = {
                                        val subDir = OpenDownloadsActivity.extractSubDir(rec.items.firstOrNull()?.savedDisplayPath)
                                        OpenDownloadsActivity.openDownloadDirectory(context, subDir)
                                    }) {
                                        Text("打开下载目录")
                                    }
                                }
                                if (rec.kind == TransferKind.TEXT && !rec.textPreview.isNullOrBlank()) {
                                    OutlinedButton(onClick = {
                                        val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                                        cm.setPrimaryClip(ClipData.newPlainText("LanDrop", rec.textPreview))
                                        controller.showToast("已复制到剪贴板")
                                    }) {
                                        Text("复制文本")
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun LocalScreen(controller: LanDropController) {
    val context = LocalContext.current
    val isReceiving by controller.isReceivingEnabled.collectAsState()
    val serverErr by controller.serverError.collectAsState()
    val ips by controller.localIps.collectAsState()
    val settings by controller.store.settings.collectAsState()

    val qrBitmap = remember(ips, settings.deviceName, settings.listenPort) {
        controller.generateQrBitmap(controller.buildQrPayloadJson(), 520)
    }

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(16.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp)
    ) {
        item {
            ElevatedCard(modifier = Modifier.fillMaxWidth()) {
                Row(
                    modifier = Modifier.padding(16.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text("后台接收服务", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
                        Text(
                            if (isReceiving) "正在端口 ${settings.listenPort} 等待 Mac 发来文件（也可从手机下拉控制中心磁贴一键开关）"
                            else "开启后，即使切到后台或锁屏，Mac 也能随时直连发送文件到 Downloads",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                        serverErr?.let {
                            Text(it, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error)
                        }
                    }
                    Spacer(Modifier.width(10.dp))
                    Switch(
                        checked = isReceiving,
                        onCheckedChange = {
                            if (it) controller.startReceivingService() else controller.stopReceivingService()
                        }
                    )
                }
            }
        }

        item {
            ElevatedCard(modifier = Modifier.fillMaxWidth()) {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(16.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(10.dp)
                ) {
                    Text("本机连接二维码", style = MaterialTheme.typography.titleSmall)
                    if (qrBitmap != null) {
                        Image(
                            bitmap = qrBitmap.asImageBitmap(),
                            contentDescription = "QR Code",
                            modifier = Modifier
                                .size(210.dp)
                                .clip(RoundedCornerShape(12.dp))
                        )
                    }
                    Text(
                        "设备指纹：${controller.identity.shortFingerprint}",
                        style = MaterialTheme.typography.bodySmall,
                        fontFamily = FontFamily.Monospace
                    )
                }
            }
        }

        item {
            OutlinedCard(modifier = Modifier.fillMaxWidth()) {
                Column(
                    modifier = Modifier.padding(14.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    Text("本机局域网 IP（可在 Mac 端手动添加）", style = MaterialTheme.typography.titleSmall)
                    if (ips.isEmpty()) {
                        Text("未检测到局域网 Wi-Fi IP", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    } else {
                        ips.forEach { info ->
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                Text(
                                    "${info.ip}:${settings.listenPort} (${info.interfaceName})",
                                    fontFamily = FontFamily.Monospace,
                                    modifier = Modifier.weight(1f)
                                )
                                TextButton(onClick = {
                                    val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                                    cm.setPrimaryClip(ClipData.newPlainText("LanDrop IP", info.ip))
                                    controller.showToast("已复制 ${info.ip}")
                                }) {
                                    Text("复制")
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun SettingsScreen(controller: LanDropController) {
    val context = LocalContext.current
    val settings by controller.store.settings.collectAsState()
    var nameInput by remember(settings.deviceName) { mutableStateOf(settings.deviceName) }
    var portInput by remember(settings.listenPort) { mutableStateOf(settings.listenPort.toString()) }
    var relayHostInput by remember(settings.relayHost) { mutableStateOf(settings.relayHost) }
    var relayPortInput by remember(settings.relayPort) { mutableStateOf(settings.relayPort.toString()) }
    var relayTokenInput by remember(settings.relayToken) { mutableStateOf(settings.relayToken) }
    var isTestingRelay by remember { mutableStateOf(false) }
    var relayTestStatus by remember { mutableStateOf<String?>(null) }

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        item {
            OutlinedCard(modifier = Modifier.fillMaxWidth()) {
                Column(
                    modifier = Modifier.padding(14.dp),
                    verticalArrangement = Arrangement.spacedBy(10.dp)
                ) {
                    Text("设备与端口", style = MaterialTheme.typography.titleSmall)
                    OutlinedTextField(
                        value = nameInput,
                        onValueChange = { nameInput = it },
                        label = { Text("本机显示名称") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth()
                    )
                    Row(
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        OutlinedTextField(
                            value = portInput,
                            onValueChange = { portInput = it },
                            label = { Text("监听端口（默认 53317）") },
                            singleLine = true,
                            modifier = Modifier.weight(1f)
                        )
                        Button(onClick = {
                            val p = portInput.toIntOrNull()
                            if (p != null && p in 1024..65535 && nameInput.isNotBlank()) {
                                controller.store.updateSettings {
                                    it.copy(deviceName = nameInput.trim(), listenPort = p)
                                }
                                controller.restartReceivingIfRunning()
                                controller.showToast("已保存设备名称与端口 $p")
                            } else {
                                controller.showToast("请输入有效的名称与端口 (1024-65535)")
                            }
                        }) { Text("保存") }
                    }
                }
            }
        }

        item {
            OutlinedCard(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    Text("局域网加密中继（绕过无线 AP 隔离）", style = MaterialTheme.typography.titleSmall)
                    SettingToggleRow(
                        title = "直连失败时自动通过中继转发",
                        subtitle = "当两台 Wi-Fi 设备被隔离无法直连时，自动经有线 Mac 中继透明转发端到端 TLS 密文流",
                        checked = settings.relayEnabled,
                        onCheckedChange = { v ->
                            controller.store.updateSettings { it.copy(relayEnabled = v) }
                            controller.discovery.probeManualEndpointsNow()
                        }
                    )
                    if (settings.relayEnabled) {
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            OutlinedTextField(
                                value = relayHostInput,
                                onValueChange = { relayHostInput = it },
                                label = { Text("中继主机 IP") },
                                placeholder = { Text("例如 172.23.x.x") },
                                singleLine = true,
                                modifier = Modifier.weight(1f)
                            )
                            OutlinedTextField(
                                value = relayPortInput,
                                onValueChange = { relayPortInput = it },
                                label = { Text("端口") },
                                singleLine = true,
                                modifier = Modifier.width(92.dp)
                            )
                        }
                        OutlinedTextField(
                            value = relayTokenInput,
                            onValueChange = { relayTokenInput = it },
                            label = { Text("中继口令（也可直接扫 Mac 中继二维码自动填入）") },
                            singleLine = true,
                            modifier = Modifier.fillMaxWidth()
                        )
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            Button(
                                onClick = {
                                    val h = relayHostInput.trim()
                                    val p = relayPortInput.toIntOrNull()
                                    if (h.isNotEmpty() && p != null && p in 1024..65535) {
                                        controller.store.updateSettings {
                                            it.copy(
                                                relayHost = h,
                                                relayPort = p,
                                                relayToken = relayTokenInput.trim()
                                            )
                                        }
                                        controller.discovery.probeManualEndpointsNow()
                                        controller.showToast("已保存中继配置，正在重新探测设备")
                                    } else {
                                        controller.showToast("请填写有效的中继主机 IP 和端口")
                                    }
                                },
                                modifier = Modifier.weight(1f)
                            ) { Text("保存中继配置") }

                            OutlinedButton(
                                enabled = !isTestingRelay && relayHostInput.isNotBlank(),
                                onClick = {
                                    val h = relayHostInput.trim()
                                    val p = relayPortInput.toIntOrNull() ?: 53319
                                    isTestingRelay = true
                                    relayTestStatus = "正在测试 $h:$p…"
                                    controller.testRelayConnection(h, p, relayTokenInput.trim()) { res ->
                                        isTestingRelay = false
                                        res.onSuccess {
                                            relayTestStatus = "中继连通正常（$h:$p）"
                                        }.onFailure { err ->
                                            relayTestStatus = "测试失败：${err.message}"
                                        }
                                    }
                                }
                            ) { Text(if (isTestingRelay) "测试中" else "测试连通") }
                        }
                        relayTestStatus?.let {
                            Text(
                                text = it,
                                style = MaterialTheme.typography.bodySmall,
                                color = if (it.startsWith("中继连通")) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.error
                            )
                        }
                    }
                }
            }
        }

        item {
            OutlinedCard(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("自动接收与剪贴板自定义", style = MaterialTheme.typography.titleSmall)

                    SettingToggleRow(
                        title = "白名单设备免确认自动接收",
                        subtitle = "关闭后，即使白名单设备发来文件也会弹窗确认",
                        checked = settings.autoReceiveFromWhitelist,
                        onCheckedChange = { v -> controller.store.updateSettings { it.copy(autoReceiveFromWhitelist = v) } }
                    )
                    HorizontalDivider()
                    SettingToggleRow(
                        title = "开启剪贴板 / 文本链接互通",
                        subtitle = "可随时彻底关闭；关闭后拒收一切文本与剪贴板推送",
                        checked = settings.clipboardSyncEnabled,
                        onCheckedChange = { v -> controller.store.updateSettings { it.copy(clipboardSyncEnabled = v) } }
                    )
                    HorizontalDivider()
                    SettingToggleRow(
                        title = "收到文本时自动写入手机剪贴板",
                        subtitle = "关闭后仅保存在传输记录中，不覆盖当前剪贴板",
                        checked = settings.autoCopyReceivedText,
                        enabled = settings.clipboardSyncEnabled,
                        onCheckedChange = { v -> controller.store.updateSettings { it.copy(autoCopyReceivedText = v) } }
                    )
                }
            }
        }

        item {
            OutlinedCard(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("通知与保存", style = MaterialTheme.typography.titleSmall)

                    SettingToggleRow(
                        title = "静默通知",
                        subtitle = "文件自动接收完成后仅发静默通知，不响铃打扰",
                        checked = settings.silentNotifications,
                        onCheckedChange = { v -> controller.store.updateSettings { it.copy(silentNotifications = v) } }
                    )
                    HorizontalDivider()
                    SettingToggleRow(
                        title = "白名单设备上线提醒",
                        subtitle = "当白名单设备在局域网或手动 IP 上线时发送通知",
                        checked = settings.notifyOnDeviceOnline,
                        onCheckedChange = { v -> controller.store.updateSettings { it.copy(notifyOnDeviceOnline = v) } }
                    )
                    HorizontalDivider()
                    SettingToggleRow(
                        title = "局域网连接自动绕过 VPN / TUN",
                        subtitle = "保持手机 VPN/代理正常运行，仅让本软件局域网传输直走 Wi-Fi",
                        checked = settings.bypassTunForLan,
                        onCheckedChange = { v -> controller.store.updateSettings { it.copy(bypassTunForLan = v) } }
                    )
                    HorizontalDivider()
                    val versionLabel = remember {
                        runCatching {
                            context.packageManager.getPackageInfo(context.packageName, 0).versionName
                        }.getOrNull() ?: "1.0.6"
                    }
                    Text(
                        text = "默认保存位置：系统 Downloads 根目录（同名文件自动加序号，绝不覆盖）\n当前版本：v$versionLabel",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                }
            }
        }
    }
}

@Composable
private fun SettingToggleRow(
    title: String,
    subtitle: String,
    checked: Boolean,
    enabled: Boolean = true,
    onCheckedChange: (Boolean) -> Unit
) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Column(modifier = Modifier.weight(1f)) {
            Text(title, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium)
            Text(subtitle, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        Spacer(Modifier.width(12.dp))
        Switch(checked = checked, onCheckedChange = onCheckedChange, enabled = enabled)
    }
}
