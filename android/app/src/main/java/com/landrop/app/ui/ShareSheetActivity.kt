package com.landrop.app.ui

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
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
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.landrop.app.controller.LanDropController
import com.landrop.app.model.DeviceType
import com.landrop.app.model.DiscoveredPeer
import com.landrop.app.model.DiscoverySource
import com.landrop.app.service.LanDropService
import com.landrop.app.ui.theme.LanDropTheme

class ShareSheetActivity : ComponentActivity() {

    private val sharedUris = mutableListOf<Uri>()
    private var sharedText: String? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        extractSharedPayload(intent)

        val ctrl = LanDropController.shared
        ctrl.discovery.startDiscovery()

        setContent {
            LanDropTheme {
                ShareSheetOverlay(
                    controller = ctrl,
                    uriCount = sharedUris.size,
                    sharedText = sharedText,
                    onSelectPeer = { peer ->
                        sendAndDismiss(peer)
                    },
                    onDismiss = { finish() }
                )
            }
        }
    }

    override fun onDestroy() {
        super.onDestroy()
        if (!LanDropController.shared.isReceivingEnabled.value) {
            // Keep discovery clean when sheet closes if app isn't open
        }
    }

    @Suppress("DEPRECATION")
    private fun extractSharedPayload(intent: Intent?) {
        if (intent == null) return
        when (intent.action) {
            Intent.ACTION_SEND -> {
                val streamUri: Uri? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
                } else {
                    intent.getParcelableExtra(Intent.EXTRA_STREAM)
                }
                if (streamUri != null) {
                    sharedUris.add(streamUri)
                } else {
                    sharedText = intent.getStringExtra(Intent.EXTRA_TEXT)
                }
            }
            Intent.ACTION_SEND_MULTIPLE -> {
                val list: ArrayList<Uri>? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
                } else {
                    intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM)
                }
                if (list != null) sharedUris.addAll(list)
            }
        }
        // Fallback: check clipData
        if (sharedUris.isEmpty() && sharedText == null) {
            intent.clipData?.let { clip ->
                for (i in 0 until clip.itemCount) {
                    clip.getItemAt(i).uri?.let { sharedUris.add(it) }
                }
            }
        }
    }

    private fun sendAndDismiss(peer: DiscoveredPeer) {
        val ctrl = LanDropController.shared
        val displayName = ctrl.store.trustedDevice(peer.deviceId)?.displayName ?: peer.deviceName
        val textToSend = sharedText
        if (sharedUris.isNotEmpty()) {
            // Transfer URI read grants cleanly into Foreground Service so sending survives Activity finish()
            LanDropService.dispatchSendUris(this, sharedUris, peer)
            Toast.makeText(this, "正在后台发送到 $displayName（通知栏查看进度）", Toast.LENGTH_SHORT).show()
        } else if (!textToSend.isNullOrBlank()) {
            ctrl.sendTextInBackground(textToSend, peer, copyToClipboard = true)
            Toast.makeText(this, "正在发送文本到 $displayName", Toast.LENGTH_SHORT).show()
        }
        finish()
    }
}

@Composable
private fun ShareSheetOverlay(
    controller: LanDropController,
    uriCount: Int,
    sharedText: String?,
    onSelectPeer: (DiscoveredPeer) -> Unit,
    onDismiss: () -> Unit
) {
    val peers by controller.discovery.peers.collectAsState()
    val trustedDevices by controller.store.trustedDevices.collectAsState()
    val trustedMap = remember(trustedDevices) { trustedDevices.associateBy { it.id } }

    val trustedOnline = remember(peers, trustedMap) {
        peers.filter { trustedMap.containsKey(it.deviceId) }
    }
    val otherOnline = remember(peers, trustedMap) {
        peers.filterNot { trustedMap.containsKey(it.deviceId) }
    }
    var showOtherPeers by remember { mutableStateOf(false) }

    Box(
        modifier = Modifier
            .fillMaxSize()
            .clickable(
                interactionSource = remember { MutableInteractionSource() },
                indication = null,
                onClick = onDismiss
            ),
        contentAlignment = Alignment.BottomCenter
    ) {
        Surface(
            modifier = Modifier
                .fillMaxWidth()
                .clickable(
                    interactionSource = remember { MutableInteractionSource() },
                    indication = null,
                    onClick = {}
                ),
            shape = RoundedCornerShape(topStart = 24.dp, topEnd = 24.dp),
            tonalElevation = 8.dp,
            shadowElevation = 16.dp
        ) {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .navigationBarsPadding()
                    .padding(horizontal = 20.dp, vertical = 14.dp)
            ) {
                // Drag handle
                Box(
                    modifier = Modifier
                        .align(Alignment.CenterHorizontally)
                        .width(40.dp)
                        .height(4.dp)
                        .clip(CircleShape)
                        .background(MaterialTheme.colorScheme.outlineVariant)
                )
                Spacer(Modifier.height(14.dp))

                // Header
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text(
                            text = "LanDrop 快传",
                            style = MaterialTheme.typography.titleMedium,
                            fontWeight = FontWeight.SemiBold
                        )
                        val subtitle = when {
                            uriCount > 0 -> "准备发送 $uriCount 个文件 · 点击白名单设备立即后台发送"
                            !sharedText.isNullOrBlank() -> "准备发送文本：${sharedText.take(36)}"
                            else -> "未检测到可分享内容"
                        }
                        Text(
                            text = subtitle,
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis
                        )
                    }
                    IconButton(onClick = { controller.discovery.refreshNow() }) {
                        Icon(Icons.Default.Refresh, contentDescription = "重新扫描")
                    }
                    IconButton(onClick = onDismiss) {
                        Icon(Icons.Default.Close, contentDescription = "关闭")
                    }
                }

                Spacer(Modifier.height(12.dp))

                // Whitelist online section
                Text(
                    text = "受信任的白名单设备 (${trustedOnline.size})",
                    style = MaterialTheme.typography.labelMedium,
                    color = MaterialTheme.colorScheme.primary
                )
                Spacer(Modifier.height(8.dp))

                if (trustedOnline.isEmpty()) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(14.dp))
                            .background(MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.55f))
                            .padding(16.dp),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        CircularProgressIndicator(modifier = Modifier.size(20.dp), strokeWidth = 2.dp)
                        Spacer(Modifier.width(12.dp))
                        Column {
                            Text(
                                text = "正在扫描局域网与已保存的手动 IP…",
                                style = MaterialTheme.typography.bodyMedium
                            )
                            Text(
                                text = "请确保 Mac 端已开启（未合盖暂停）且与手机网络互通",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant
                            )
                        }
                    }
                } else {
                    LazyColumn(
                        modifier = Modifier.heightIn(max = 260.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        items(trustedOnline, key = { "share_trusted_${it.deviceId}" }) { peer ->
                            val dev = trustedMap[peer.deviceId]
                            val routeLabel = when {
                                peer.viaRelay -> "中继转发"
                                peer.source == DiscoverySource.MANUAL_IP -> "IP直连"
                                else -> "局域网"
                            }
                            SharePeerRow(
                                name = dev?.displayName ?: peer.deviceName,
                                subtitle = "${peer.host}:${peer.port} · $routeLabel · 自动接收",
                                deviceType = peer.deviceType,
                                isTrusted = true,
                                onClick = { onSelectPeer(peer) }
                            )
                        }
                    }
                }

                // Expandable non-whitelist peers
                if (otherOnline.isNotEmpty()) {
                    Spacer(Modifier.height(10.dp))
                    TextButton(
                        onClick = { showOtherPeers = !showOtherPeers },
                        contentPadding = PaddingValues(horizontal = 4.dp, vertical = 0.dp)
                    ) {
                        Text("附近其他设备 (${otherOnline.size})")
                        Icon(
                            if (showOtherPeers) Icons.Default.ExpandLess else Icons.Default.ExpandMore,
                            contentDescription = null
                        )
                    }
                    if (showOtherPeers) {
                        LazyColumn(
                            modifier = Modifier.heightIn(max = 160.dp),
                            verticalArrangement = Arrangement.spacedBy(8.dp)
                        ) {
                            items(otherOnline, key = { "share_other_${it.deviceId}" }) { peer ->
                                SharePeerRow(
                                    name = peer.deviceName,
                                    subtitle = "${peer.host}:${peer.port} · 首次发送需对方弹窗确认",
                                    deviceType = peer.deviceType,
                                    isTrusted = false,
                                    onClick = { onSelectPeer(peer) }
                                )
                            }
                        }
                    }
                }

                Spacer(Modifier.height(8.dp))
            }
        }
    }
}

@Composable
private fun SharePeerRow(
    name: String,
    subtitle: String,
    deviceType: DeviceType,
    isTrusted: Boolean,
    onClick: () -> Unit
) {
    Surface(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(14.dp))
            .clickable(onClick = onClick),
        color = if (isTrusted) {
            MaterialTheme.colorScheme.primaryContainer.copy(alpha = 0.45f)
        } else {
            MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.5f)
        },
        shape = RoundedCornerShape(14.dp)
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 14.dp, vertical = 12.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            Box(
                modifier = Modifier
                    .size(42.dp)
                    .clip(CircleShape)
                    .background(
                        if (isTrusted) MaterialTheme.colorScheme.primary
                        else MaterialTheme.colorScheme.secondaryContainer
                    ),
                contentAlignment = Alignment.Center
            ) {
                Icon(
                    imageVector = when (deviceType) {
                        DeviceType.MACOS -> Icons.Default.LaptopMac
                        DeviceType.ANDROID -> Icons.Default.Smartphone
                        DeviceType.UNKNOWN -> Icons.Default.Devices
                    },
                    contentDescription = null,
                    tint = if (isTrusted) Color.White else MaterialTheme.colorScheme.onSecondaryContainer
                )
            }
            Spacer(Modifier.width(12.dp))
            Column(modifier = Modifier.weight(1f)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(
                        text = name,
                        style = MaterialTheme.typography.titleSmall,
                        fontWeight = FontWeight.SemiBold,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis
                    )
                    if (isTrusted) {
                        Spacer(Modifier.width(6.dp))
                        Icon(
                            Icons.Default.VerifiedUser,
                            contentDescription = "白名单",
                            modifier = Modifier.size(15.dp),
                            tint = MaterialTheme.colorScheme.primary
                        )
                    }
                }
                Text(
                    text = subtitle,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis
                )
            }
            Icon(
                Icons.AutoMirrored.Filled.Send,
                contentDescription = "发送",
                tint = MaterialTheme.colorScheme.primary
            )
        }
    }
}
