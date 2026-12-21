import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct MenuBarPopoverView: View {
    @ObservedObject var controller: LanDropController
    @ObservedObject var store: PersistenceStore
    @ObservedObject var discovery: DiscoveryManager
    let openMainWindow: () -> Void
    let quitApp: () -> Void

    @StateObject private var uiState = PopoverUIState()

    var body: some View {
        VStack(spacing: 0) {
            headerSection
            Divider()

            if !controller.pendingApprovals.isEmpty {
                approvalBanner(controller.pendingApprovals[0])
                Divider()
            }

            if !controller.pendingQuickSendURLs.isEmpty {
                quickSendBanner
                Divider()
            }

            if let pauseMsg = controller.pauseBannerMessage {
                HStack(spacing: 8) {
                    Image(systemName: "moon.zzz.fill")
                        .foregroundStyle(.orange)
                    Text(pauseMsg)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.1))
                Divider()
            }

            if uiState.showQR {
                qrSection
            } else {
                deviceListSection
            }

            if let toast = controller.toastMessage {
                Divider()
                Text(toast)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.accentColor.opacity(0.08))
            }

            Divider()
            footerSection
        }
        .frame(width: 340)
    }

    private var headerSection: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusColor)
                .frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 1) {
                Text(store.settings.deviceName)
                    .font(.headline)
                    .lineLimit(1)
                Text(statusText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                controller.toggleManualPause()
            } label: {
                Image(systemName: controller.isEffectivelyPaused ? "play.circle.fill" : "pause.circle")
                    .font(.title3)
            }
            .buttonStyle(.borderless)
            .help(controller.isEffectivelyPaused ? "恢复监听" : "暂停监听")

            Button {
                discovery.refreshNow()
                controller.refreshNetworkInterfaces()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("刷新局域网与手动 IP")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var quickSendBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("待发送 \(controller.pendingQuickSendURLs.count) 个项目", systemImage: "paperclip")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                Spacer()
                Button("取消") {
                    controller.pendingQuickSendURLs = []
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
            Text("点击下方任意在线设备立即发送：\(controller.pendingQuickSendURLs.map(\.lastPathComponent).prefix(2).joined(separator: "、"))")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding(12)
        .background(Color.accentColor.opacity(0.08))
    }

    private func approvalBanner(_ req: PendingApprovalRequest) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "shield.lefthalf.filled")
                    .foregroundStyle(.blue)
                Text("来自 \(req.peerName) 的请求")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(req.peerHost)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Text(req.fileSummary + (req.totalBytes > 0 ? " (\(Formatters.bytes(req.totalBytes)))" : ""))
                .font(.caption)
                .lineLimit(2)
            if let preview = req.textPreview {
                Text(preview)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.secondary.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            HStack(spacing: 6) {
                Button("接受并加白名单") {
                    controller.resolveApproval(id: req.id, choice: .acceptAndWhitelist)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                if !req.isPairOnly {
                    Button("仅本次") {
                        controller.resolveApproval(id: req.id, choice: .acceptOnce)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Spacer()
                Button("拒绝") {
                    controller.resolveApproval(id: req.id, choice: .decline)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(12)
        .background(Color.blue.opacity(0.08))
    }

    private var deviceListSection: some View {
        ScrollView {
            LazyVStack(spacing: 6) {
                if discovery.peers.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "antenna.radiowaves.left.and.right")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                        Text(controller.isEffectivelyPaused ? "服务已暂停" : "正在搜索局域网与手动 IP 设备…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
                } else {
                    ForEach(discovery.peers) { peer in
                        PopoverPeerRow(
                            peer: peer,
                            trusted: store.trustedDevice(for: peer.deviceId),
                            hasPendingFiles: !controller.pendingQuickSendURLs.isEmpty,
                            clipboardEnabled: store.settings.clipboardSyncEnabled,
                            onTapSendFiles: {
                                if !controller.pendingQuickSendURLs.isEmpty {
                                    let urls = controller.pendingQuickSendURLs
                                    controller.pendingQuickSendURLs = []
                                    controller.sendFiles(urls, to: peer)
                                } else {
                                    pickAndSendFiles(to: peer)
                                }
                            },
                            onDropFiles: { urls in
                                controller.sendFiles(urls, to: peer)
                            },
                            onSendClipboard: {
                                controller.sendCurrentClipboard(to: peer)
                            }
                        )
                    }
                }
            }
            .padding(10)
        }
        .frame(maxHeight: 280)
    }

    private var qrSection: some View {
        VStack(spacing: 10) {
            QRCodeImageView(content: controller.qrPairingString(), size: 170)
            Text("用 Android 端 LanDrop 扫码直接添加 IP 并互认")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let first = controller.localInterfaces.first {
                Text("\(first.ip):\(store.settings.listenPort)")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.primary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity)
    }

    private var footerSection: some View {
        HStack {
            Button {
                if !uiState.showQR {
                    controller.refreshNetworkInterfaces()
                }
                uiState.showQR.toggle()
            } label: {
                Label(uiState.showQR ? "返回设备" : "本机二维码", systemImage: uiState.showQR ? "list.bullet" : "qrcode")
                    .font(.caption)
            }
            .buttonStyle(.borderless)

            Spacer()

            Button("打开主界面") {
                openMainWindow()
            }
            .buttonStyle(.borderless)
            .font(.caption)

            Button("退出") {
                quitApp()
            }
            .buttonStyle(.borderless)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    private var statusColor: Color {
        if controller.isEffectivelyPaused { return .orange }
        if controller.isServerRunning { return .green }
        return .red
    }

    private var statusText: String {
        if controller.isPausedBySystem { return "已因合盖/休眠暂停" }
        if controller.isManuallyPaused { return "已手动暂停" }
        if controller.isServerRunning {
            let ip = controller.localInterfaces.first?.ip ?? "监听中"
            return "在线 · \(ip):\(store.settings.listenPort)"
        }
        return controller.serverError ?? "未启动"
    }

    private func pickAndSendFiles(to peer: DiscoveredPeer) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.prompt = "发送到 \(store.trustedDevice(for: peer.deviceId)?.displayName ?? peer.deviceName)"
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK {
            controller.sendFiles(panel.urls, to: peer)
        }
    }
}

private struct PopoverPeerRow: View {
    let peer: DiscoveredPeer
    let trusted: TrustedDevice?
    let hasPendingFiles: Bool
    let clipboardEnabled: Bool
    let onTapSendFiles: () -> Void
    let onDropFiles: ([URL]) -> Void
    let onSendClipboard: () -> Void

    @StateObject private var dropState = DropTargetState()

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(trusted != nil ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.12))
                    .frame(width: 34, height: 34)
                Image(systemName: peer.deviceType.symbolName)
                    .foregroundStyle(trusted != nil ? Color.accentColor : .secondary)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(trusted?.displayName ?? peer.deviceName)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    if trusted != nil {
                        Image(systemName: "checkmark.shield.fill")
                            .font(.caption2)
                            .foregroundStyle(.green)
                    }
                }
                Text("\(peer.host):\(peer.port) · \(peer.source == .manualIP ? "IP直连" : "局域网")")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if clipboardEnabled && !hasPendingFiles {
                Button {
                    onSendClipboard()
                } label: {
                    Image(systemName: "doc.on.clipboard")
                }
                .buttonStyle(.borderless)
                .help("发送当前剪贴板文本")
            }

            Button(hasPendingFiles ? "发送" : "传文件") {
                onTapSendFiles()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(dropState.isTargeted ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(dropState.isTargeted ? Color.accentColor : Color.clear, lineWidth: 1.5)
        )
        .onDrop(of: [UTType.fileURL], isTargeted: $dropState.isTargeted) { providers in
            var urls: [URL] = []
            let group = DispatchGroup()
            for provider in providers {
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                        urls.append(url)
                    } else if let url = item as? URL {
                        urls.append(url)
                    }
                    group.leave()
                }
            }
            group.notify(queue: .main) {
                if !urls.isEmpty {
                    onDropFiles(urls)
                }
            }
            return true
        }
    }
}
