import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum MainTab: String, CaseIterable, Identifiable {
    case devices = "设备与发送"
    case transfers = "传输记录"
    case network = "本机与二维码"
    case settings = "自定义设置"

    var id: String { rawValue }
    var icon: String {
        switch self {
        case .devices: return "laptopcomputer.and.iphone"
        case .transfers: return "arrow.up.arrow.down.circle"
        case .network: return "qrcode"
        case .settings: return "slider.horizontal.3"
        }
    }
}

struct MainWindowView: View {
    @ObservedObject var controller: LanDropController
    @ObservedObject var store: PersistenceStore
    @ObservedObject var discovery: DiscoveryManager
    @ObservedObject var lidMonitor: LidSleepMonitor

    @StateObject private var navState = MainNavState()

    var body: some View {
        NavigationSplitView {
            List(MainTab.allCases, selection: $navState.selectedTab) { tab in
                Label(tab.rawValue, systemImage: tab.icon)
                    .tag(tab)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 170, ideal: 190)
            .safeAreaInset(edge: .bottom) {
                sidebarStatusFooter
            }
        } detail: {
            VStack(spacing: 0) {
                if !controller.pendingApprovals.isEmpty {
                    ApprovalCardView(
                        req: controller.pendingApprovals[0],
                        onResolve: { choice in
                            controller.resolveApproval(id: controller.pendingApprovals[0].id, choice: choice)
                        }
                    )
                    .padding()
                    Divider()
                }

                if let pauseMsg = controller.pauseBannerMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "moon.zzz.fill").foregroundStyle(.orange)
                        Text(pauseMsg).font(.subheadline)
                        Spacer()
                        if controller.isManuallyPaused {
                            Button("恢复服务") { controller.toggleManualPause() }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.orange.opacity(0.12))
                    Divider()
                }

                Group {
                    switch navState.selectedTab {
                    case .devices:
                        DevicesTabView(controller: controller, store: store, discovery: discovery)
                    case .transfers:
                        TransfersTabView(controller: controller, store: store)
                    case .network:
                        LocalNetworkTabView(controller: controller, store: store)
                    case .settings:
                        SettingsTabView(controller: controller, store: store, lidMonitor: lidMonitor)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .overlay(alignment: .bottom) {
                if let toast = controller.toastMessage {
                    Text(toast)
                        .font(.callout)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.ultraThickMaterial)
                        .clipShape(Capsule())
                        .shadow(radius: 6)
                        .padding(.bottom, 18)
                }
            }
        }
        .frame(minWidth: 760, minHeight: 520)
    }

    private var sidebarStatusFooter: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            HStack(spacing: 6) {
                Circle()
                    .fill(controller.isEffectivelyPaused ? .orange : (controller.isServerRunning ? .green : .red))
                    .frame(width: 8, height: 8)
                Text(controller.isEffectivelyPaused ? "服务暂停中" : (controller.isServerRunning ? "端口 \(store.settings.listenPort) 在线" : "离线"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let ip = controller.localInterfaces.first?.ip {
                Text(ip)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(12)
    }
}

private struct ApprovalCardView: View {
    let req: PendingApprovalRequest
    let onResolve: (ApprovalChoice) -> Void

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "shield.lefthalf.filled")
                .font(.largeTitle)
                .foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 4) {
                Text("收到来自「\(req.peerName)」的\(req.isPairOnly ? "信任配对请求" : "传输请求")")
                    .font(.headline)
                Text("\(req.fileSummary)  ·  IP: \(req.peerHost)  ·  指纹: \(req.peerFingerprint.prefix(8).uppercased())")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let text = req.textPreview {
                    Text(text)
                        .font(.caption)
                        .lineLimit(2)
                        .padding(6)
                        .background(Color.secondary.opacity(0.1))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
            }
            Spacer()
            HStack(spacing: 8) {
                Button("拒绝") { onResolve(.decline) }
                    .buttonStyle(.bordered)
                if !req.isPairOnly {
                    Button("仅本次接受") { onResolve(.acceptOnce) }
                        .buttonStyle(.bordered)
                }
                Button("接受并加入白名单") { onResolve(.acceptAndWhitelist) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
        .background(Color.blue.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

// MARK: - Devices Tab

private struct DevicesTabView: View {
    @ObservedObject var controller: LanDropController
    @ObservedObject var store: PersistenceStore
    @ObservedObject var discovery: DiscoveryManager

    @StateObject private var ui = DevicesTabState()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // Section 1: Online Peers
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("在线设备 (\(discovery.peers.count))")
                            .font(.title3.weight(.semibold))
                        Spacer()
                        Button {
                            discovery.refreshNow()
                        } label: {
                            Label("刷新扫描", systemImage: "arrow.clockwise")
                        }
                        .controlSize(.small)
                    }

                    if discovery.peers.isEmpty {
                        GroupBox {
                            VStack(spacing: 8) {
                                Image(systemName: "wifi.exclamationmark")
                                    .font(.title2)
                                    .foregroundStyle(.secondary)
                                Text("暂未发现其他在线设备")
                                    .font(.subheadline)
                                Text("如果设备在有线网等不同网段，请在下方输入对方 IP 地址添加并探测。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 20)
                        }
                    } else {
                        ForEach(discovery.peers) { peer in
                            OnlinePeerCard(
                                peer: peer,
                                trusted: store.trustedDevice(for: peer.deviceId),
                                clipboardEnabled: store.settings.clipboardSyncEnabled,
                                onSendFiles: { pickFiles(for: peer) },
                                onDropFiles: { urls in controller.sendFiles(urls, to: peer) },
                                onSendClipboard: { controller.sendCurrentClipboard(to: peer) },
                                onComposeText: {
                                    ui.textDraft = ""
                                    ui.textTargetPeer = peer
                                },
                                onPair: { controller.sendPairRequest(to: peer) }
                            )
                        }
                    }
                }

                // Section 2: Add Manual IP (Cross-Subnet Ethernet)
                GroupBox("通过 IP 地址添加设备（跨网段 / 有线直连）") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            TextField("IP 地址，例如 10.20.30.40", text: $ui.manualHost)
                                .textFieldStyle(.roundedBorder)
                            TextField("端口", text: $ui.manualPort)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 78)
                            TextField("备注（可选，如桌面主机）", text: $ui.manualLabel)
                                .textFieldStyle(.roundedBorder)
                            Button {
                                addManualIP(andPair: true)
                            } label: {
                                if ui.isProbing {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Text("探测并添加")
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(ui.manualHost.trimmingCharacters(in: .whitespaces).isEmpty || ui.isProbing)
                        }

                        if let fb = ui.probeFeedback {
                            Text(fb)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        if !store.manualEndpoints.isEmpty {
                            Divider()
                            ForEach(store.manualEndpoints) { ep in
                                HStack {
                                    Image(systemName: "network")
                                        .foregroundStyle(.secondary)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(ep.label?.isEmpty == false ? ep.label! : (ep.lastKnownName ?? ep.host))
                                            .font(.subheadline.weight(.medium))
                                        Text("\(ep.host):\(ep.port)")
                                            .font(.system(.caption, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button("删除", role: .destructive) {
                                        store.removeManualEndpoint(id: ep.id)
                                    }
                                    .buttonStyle(.borderless)
                                    .font(.caption)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                    .padding(6)
                }

                // Section 3: Trusted Whitelist Management
                GroupBox("受信任白名单设备 (\(store.trustedDevices.count))") {
                    if store.trustedDevices.isEmpty {
                        Text("暂无白名单设备。首次向对方发送文件或在收到请求时点“接受并加入白名单”即可自动记录。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        VStack(spacing: 10) {
                            ForEach(store.trustedDevices) { dev in
                                TrustedDeviceRow(
                                    device: dev,
                                    onEditAlias: {
                                        ui.editingTrusted = dev
                                        ui.aliasDraft = dev.customAlias ?? dev.originalName
                                    },
                                    onToggleAutoReceive: { enabled in
                                        var copy = dev
                                        copy.autoReceive = enabled
                                        store.updateTrustedDevice(copy)
                                    },
                                    onToggleOnlineNotify: { enabled in
                                        var copy = dev
                                        copy.notifyOnOnline = enabled
                                        store.updateTrustedDevice(copy)
                                    },
                                    onRemove: {
                                        store.removeTrustedDevice(id: dev.id)
                                    }
                                )
                                if dev.id != store.trustedDevices.last?.id {
                                    Divider()
                                }
                            }
                        }
                        .padding(6)
                    }
                }
            }
            .padding(20)
        }
        .sheet(item: $ui.textTargetPeer) { peer in
            VStack(alignment: .leading, spacing: 12) {
                Text("发送文本/链接到 \(store.trustedDevice(for: peer.deviceId)?.displayName ?? peer.deviceName)")
                    .font(.headline)
                TextEditor(text: $ui.textDraft)
                    .font(.body)
                    .frame(minHeight: 120)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
                HStack {
                    Button("粘贴剪贴板") {
                        ui.textDraft = NSPasteboard.general.string(forType: .string) ?? ui.textDraft
                    }
                    Spacer()
                    Button("取消") { ui.textTargetPeer = nil }
                    Button("发送并同步剪贴板") {
                        controller.sendText(ui.textDraft, to: peer, copyToClipboard: true)
                        ui.textTargetPeer = nil
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(ui.textDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(18)
            .frame(width: 420)
        }
        .sheet(item: $ui.editingTrusted) { dev in
            VStack(alignment: .leading, spacing: 12) {
                Text("修改设备备注名").font(.headline)
                Text("原设备名：\(dev.originalName)").font(.caption).foregroundStyle(.secondary)
                TextField("自定义备注（如：桌面主机）", text: $ui.aliasDraft)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Spacer()
                    Button("取消") { ui.editingTrusted = nil }
                    Button("保存") {
                        var copy = dev
                        copy.customAlias = ui.aliasDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        store.updateTrustedDevice(copy)
                        ui.editingTrusted = nil
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(18)
            .frame(width: 340)
        }
    }

    private func addManualIP(andPair: Bool) {
        let host = ui.manualHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = Int(ui.manualPort) ?? 53317
        let label = ui.manualLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        ui.isProbing = true
        ui.probeFeedback = "正在探测 \(host):\(port)…"
        Task {
            let res = await controller.addAndProbeManualIP(
                host: host,
                port: port,
                label: label.isEmpty ? nil : label,
                sendPairRequest: andPair
            )
            ui.isProbing = false
            switch res {
            case .success(let pong):
                ui.probeFeedback = "已连通：\(pong.deviceName)（\(pong.isTrusted ? "已在白名单" : "已保存 IP")）"
                ui.manualHost = ""
                ui.manualLabel = ""
            case .failure(let err):
                ui.probeFeedback = "已保存 IP，但当前探测未连通：\(err.localizedDescription)"
            }
        }
    }

    private func pickFiles(for peer: DiscoveredPeer) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.prompt = "发送"
        if panel.runModal() == .OK {
            controller.sendFiles(panel.urls, to: peer)
        }
    }
}

private struct OnlinePeerCard: View {
    let peer: DiscoveredPeer
    let trusted: TrustedDevice?
    let clipboardEnabled: Bool
    let onSendFiles: () -> Void
    let onDropFiles: ([URL]) -> Void
    let onSendClipboard: () -> Void
    let onComposeText: () -> Void
    let onPair: () -> Void

    @StateObject private var dropState = DropTargetState()

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(trusted != nil ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.1))
                    .frame(width: 44, height: 44)
                Image(systemName: peer.deviceType.symbolName)
                    .font(.title3)
                    .foregroundStyle(trusted != nil ? Color.accentColor : .secondary)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(trusted?.displayName ?? peer.deviceName)
                        .font(.headline)
                    if trusted != nil {
                        Label("白名单", systemImage: "checkmark.shield.fill")
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.15))
                            .foregroundStyle(.green)
                            .clipShape(Capsule())
                    }
                    Text(peer.viaRelay ? "中继转发" : (peer.source == .manualIP ? "IP直连" : "局域网"))
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(peer.viaRelay ? Color.purple.opacity(0.16) : Color.secondary.opacity(0.12))
                        .foregroundStyle(peer.viaRelay ? .purple : .primary)
                        .clipShape(Capsule())
                }
                Text("\(peer.host):\(peer.port)  ·  支持拖放文件/文件夹到此卡片直接发送")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            HStack(spacing: 6) {
                if trusted == nil {
                    Button("请求信任") { onPair() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                if clipboardEnabled {
                    Button {
                        onSendClipboard()
                    } label: {
                        Label("推剪贴板", systemImage: "doc.on.clipboard")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        onComposeText()
                    } label: {
                        Image(systemName: "text.bubble")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("输入文字/链接发送")
                }
                Button {
                    onSendFiles()
                } label: {
                    Label("发送文件", systemImage: "paperplane.fill")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(dropState.isTargeted ? Color.accentColor.opacity(0.16) : Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(dropState.isTargeted ? Color.accentColor : Color.secondary.opacity(0.15), lineWidth: dropState.isTargeted ? 2 : 1)
        )
        .onDrop(of: [UTType.fileURL], isTargeted: $dropState.isTargeted) { providers in
            var urls: [URL] = []
            let group = DispatchGroup()
            for p in providers {
                group.enter()
                p.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    if let d = item as? Data, let u = URL(dataRepresentation: d, relativeTo: nil) {
                        urls.append(u)
                    } else if let u = item as? URL {
                        urls.append(u)
                    }
                    group.leave()
                }
            }
            group.notify(queue: .main) {
                if !urls.isEmpty { onDropFiles(urls) }
            }
            return true
        }
    }
}

private struct TrustedDeviceRow: View {
    let device: TrustedDevice
    let onEditAlias: () -> Void
    let onToggleAutoReceive: (Bool) -> Void
    let onToggleOnlineNotify: (Bool) -> Void
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: device.deviceType.symbolName)
                .font(.title3)
                .foregroundStyle(Color.accentColor)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(device.displayName).font(.subheadline.weight(.semibold))
                    Button {
                        onEditAlias()
                    } label: {
                        Image(systemName: "pencil").font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .help("修改备注名")
                }
                Text("指纹 \(device.shortFingerprint) · 上次 IP: \(device.lastHost ?? "未知"):\(device.lastPort)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Toggle("自动接收", isOn: Binding(
                get: { device.autoReceive },
                set: { onToggleAutoReceive($0) }
            ))
            .toggleStyle(.checkbox)
            .controlSize(.small)

            Toggle("上线提醒", isOn: Binding(
                get: { device.notifyOnOnline },
                set: { onToggleOnlineNotify($0) }
            ))
            .toggleStyle(.checkbox)
            .controlSize(.small)

            Button("移除", role: .destructive) { onRemove() }
                .buttonStyle(.borderless)
                .font(.caption)
        }
    }
}

// MARK: - Transfers Tab

private struct TransfersTabView: View {
    @ObservedObject var controller: LanDropController
    @ObservedObject var store: PersistenceStore

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("传输记录 (\(store.transferHistory.count))")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button("清除已完成") {
                    store.clearCompletedHistory()
                }
                .controlSize(.small)
                .disabled(store.transferHistory.isEmpty)
            }
            .padding(16)

            Divider()

            if store.transferHistory.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("还没有传输记录")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(store.transferHistory) { rec in
                    TransferHistoryRow(
                        record: rec,
                        onRetry: { controller.retryOrResume(record: rec) },
                        onCancel: { controller.cancelTransfer(id: rec.id) }
                    )
                    .padding(.vertical, 4)
                }
            }
        }
    }
}

private struct TransferHistoryRow: View {
    let record: TransferRecord
    let onRetry: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: record.direction == .send ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                    .foregroundStyle(record.direction == .send ? .blue : .green)
                Text(record.summaryTitle)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                statusBadge
            }

            HStack(spacing: 10) {
                Text("\(record.direction == .send ? "发往" : "来自") \(record.peerName)")
                if record.totalBytes > 0 {
                    Text("· \(Formatters.bytes(record.transferredBytes)) / \(Formatters.bytes(record.totalBytes))")
                }
                if record.status == .inProgress && record.speedBytesPerSec > 0 {
                    Text("· \(Formatters.speed(record.speedBytesPerSec))")
                        .foregroundStyle(.blue)
                }
                Spacer()

                if record.status == .inProgress && record.direction == .send {
                    Button("取消") { onCancel() }
                        .controlSize(.mini)
                } else if (record.status == .paused || record.status == .failed) && record.direction == .send && record.kind == .files {
                    Button("断点续传 / 重试") { onRetry() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                } else if record.status == .completed {
                    if record.kind == .text, let txt = record.textPreview {
                        Button("复制文本") {
                            let pb = NSPasteboard.general
                            pb.clearContents()
                            pb.setString(txt, forType: .string)
                        }
                        .controlSize(.mini)
                    } else if let path = record.items.first?.savedPath ?? record.items.first?.localPath {
                        Button("在 Finder 中显示") {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                        }
                        .controlSize(.mini)
                        Button("打开") {
                            NSWorkspace.shared.open(URL(fileURLWithPath: path))
                        }
                        .controlSize(.mini)
                    }
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if record.status == .inProgress || record.status == .paused {
                ProgressView(value: record.progress)
                    .progressViewStyle(.linear)
            }

            if let err = record.errorMessage, record.status != .completed {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(record.status == .paused ? .orange : .red)
            }
        }
    }

    private var statusBadge: some View {
        let (label, color): (String, Color) = {
            switch record.status {
            case .preparing: return ("准备中", .secondary)
            case .waitingApproval: return ("等待确认", .orange)
            case .inProgress: return ("传输中", .blue)
            case .paused: return ("已暂停(可续传)", .orange)
            case .completed: return ("已完成", .green)
            case .failed: return ("失败", .red)
            case .cancelled: return ("已取消", .secondary)
            case .declined: return ("已拒绝", .red)
            }
        }()
        return Text(label)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.14))
            .foregroundStyle(color)
            .clipShape(Capsule())
    }
}

// MARK: - Local Network & QR Tab

private struct LocalNetworkTabView: View {
    @ObservedObject var controller: LanDropController
    @ObservedObject var store: PersistenceStore

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                VStack(spacing: 12) {
                    QRCodeImageView(content: controller.qrPairingString(), size: 220)
                    Text("用 Android 端 LanDrop 扫码快速添加本机")
                        .font(.headline)
                    Text("二维码已包含本机全部局域网/网线 IP、端口 \(store.settings.listenPort) 以及证书指纹 \(IdentityManager.shared.shortFingerprint)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 10)

                GroupBox("本机可用 IP 地址（供手动添加使用）") {
                    VStack(spacing: 8) {
                        if controller.localInterfaces.isEmpty {
                            Text("未检测到活动局域网 IP")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding()
                        } else {
                            ForEach(controller.localInterfaces) { iface in
                                HStack {
                                    Image(systemName: iface.isLikelyWired ? "cable.connector" : "wifi")
                                        .foregroundStyle(Color.accentColor)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(iface.displayLabel).font(.subheadline)
                                        Text("\(iface.ip):\(store.settings.listenPort)")
                                            .font(.system(.callout, design: .monospaced))
                                    }
                                    Spacer()
                                    Button("复制 IP") {
                                        let pb = NSPasteboard.general
                                        pb.clearContents()
                                        pb.setString(iface.ip, forType: .string)
                                        controller.showToast("已复制 \(iface.ip)")
                                    }
                                    .controlSize(.small)
                                }
                                .padding(.vertical, 4)
                            }
                        }
                    }
                    .padding(6)
                }

                HStack {
                    Button {
                        controller.refreshNetworkInterfaces()
                    } label: {
                        Label("刷新网卡 IP", systemImage: "arrow.clockwise")
                    }
                    Spacer()
                    Text("本机指纹：\(IdentityManager.shared.shortFingerprint)")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(24)
        }
    }
}

// MARK: - Settings Tab

private struct SettingsTabView: View {
    @ObservedObject var controller: LanDropController
    @ObservedObject var store: PersistenceStore
    @ObservedObject var lidMonitor: LidSleepMonitor

    @StateObject private var ui = SettingsTabState()

    var body: some View {
        Form {
            Section("基础与网络") {
                TextField("本机显示名称", text: $store.settings.deviceName)
                    .onSubmit { controller.restartServerIfNeeded() }

                HStack {
                    TextField("监听端口", text: $ui.portInput)
                        .frame(width: 100)
                    Button("应用端口") {
                        if let p = Int(ui.portInput), p >= 1024, p <= 65535 {
                            store.settings.listenPort = p
                            controller.restartServerIfNeeded()
                            controller.showToast("已切换监听端口为 \(p)")
                        } else {
                            controller.showToast("请输入 1024–65535 之间的端口号")
                        }
                    }
                    Spacer()
                    Text("默认 53317").font(.caption).foregroundStyle(.secondary)
                }

                HStack {
                    VStack(alignment: .leading) {
                        Text("默认保存目录")
                        Text(store.settings.saveDirectoryPath)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("选择目录…") { chooseSaveDirectory() }
                }

                Toggle("局域网连接自动绕过 VPN / TUN 虚拟网卡（直走物理网卡）", isOn: $store.settings.bypassTunForLan)
            }

            Section("局域网加密中继（绕过无线 AP 客户端隔离）") {
                Toggle("将本机作为局域网中继节点（适合连有线网的常驻 Mac）", isOn: Binding(
                    get: { store.settings.relayServerEnabled },
                    set: { enabled in
                        store.settings.relayServerEnabled = enabled
                        if enabled && store.settings.relayServerToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            store.settings.relayServerToken = LanDropRelayServer.generateRandomToken()
                            ui.relayServerTokenInput = store.settings.relayServerToken
                        }
                        controller.syncRelayServerState()
                    }
                ))

                if store.settings.relayServerEnabled {
                    HStack(spacing: 8) {
                        TextField("中继端口", text: $ui.relayServerPortInput)
                            .frame(width: 90)
                        TextField("中继口令", text: $ui.relayServerTokenInput)
                            .frame(width: 130)
                        Button("应用") {
                            if let p = Int(ui.relayServerPortInput), p >= 1024, p <= 65535 {
                                store.settings.relayServerPort = p
                                store.settings.relayServerToken = ui.relayServerTokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
                                controller.syncRelayServerState()
                                controller.showToast("已更新中继配置（端口 \(p)）")
                            } else {
                                controller.showToast("请输入 1024–65535 之间的端口")
                            }
                        }
                        Button("换口令") {
                            controller.regenerateRelayServerToken()
                            ui.relayServerTokenInput = store.settings.relayServerToken
                        }
                        Spacer()
                    }

                    HStack(spacing: 14) {
                        QRCodeImageView(content: controller.relayConfigQrString(), size: 120)
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(controller.isRelayServerRunning ? .green : .orange)
                                    .frame(width: 8, height: 8)
                                Text(controller.isRelayServerRunning
                                     ? "中继在线 · 端口 \(store.settings.relayServerPort)"
                                     : (controller.relayServerError ?? "中继未运行"))
                                    .font(.subheadline.weight(.medium))
                            }
                            if let primaryIp = controller.localInterfaces.first?.ip {
                                Text("地址：\(primaryIp):\(store.settings.relayServerPort)   口令：\(store.settings.relayServerToken)")
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Text("活跃转发 \(controller.relayActiveSessions) 路 · 累计转发 \(Formatters.bytes(controller.relayTotalBytes))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("用 Android 端 LanDrop「扫码」直接扫此二维码即可自动启用中继；端到端 TLS 1.3 加密，中继节点无法解密任何文件。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Divider()

                Toggle("直连失败时自动通过中继节点转发（客户端回退）", isOn: Binding(
                    get: { store.settings.relayClientEnabled },
                    set: { enabled in
                        store.settings.relayClientEnabled = enabled
                        controller.discovery.probeManualEndpointsNow()
                    }
                ))

                if store.settings.relayClientEnabled {
                    HStack(spacing: 8) {
                        TextField("中继主机 IP（如 172.23.x.x）", text: $ui.relayClientHostInput)
                        TextField("端口", text: $ui.relayClientPortInput)
                            .frame(width: 78)
                        TextField("口令", text: $ui.relayClientTokenInput)
                            .frame(width: 110)
                        Button("保存") {
                            let h = ui.relayClientHostInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            let p = Int(ui.relayClientPortInput) ?? 53319
                            guard !h.isEmpty, p >= 1024, p <= 65535 else {
                                controller.showToast("请填写有效的中继主机 IP 和端口")
                                return
                            }
                            store.settings.relayClientHost = h
                            store.settings.relayClientPort = p
                            store.settings.relayClientToken = ui.relayClientTokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            controller.discovery.probeManualEndpointsNow()
                            controller.showToast("已保存中继客户端配置，正在重新探测设备")
                        }
                        .buttonStyle(.borderedProminent)
                        Button(ui.isTestingRelay ? "测试中…" : "测试连通") {
                            let h = ui.relayClientHostInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            let p = Int(ui.relayClientPortInput) ?? 53319
                            let t = ui.relayClientTokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            ui.isTestingRelay = true
                            ui.relayTestFeedback = nil
                            Task {
                                let res = await controller.testRelayClientConnection(host: h, port: p, token: t)
                                ui.isTestingRelay = false
                                switch res {
                                case .success:
                                    ui.relayTestFeedback = "中继连通正常（\(h):\(p)）"
                                case .failure(let err):
                                    ui.relayTestFeedback = "连接失败：\(err.localizedDescription)"
                                }
                            }
                        }
                        .disabled(ui.isTestingRelay)
                    }

                    if let fb = ui.relayTestFeedback {
                        Text(fb)
                            .font(.caption)
                            .foregroundStyle(fb.hasPrefix("中继连通") ? .green : .red)
                    }
                }
            }

            Section("后台存活与笔记本合盖控制") {
                Toggle("开机自动启动（后台静默驻留状态栏）", isOn: Binding(
                    get: { store.settings.launchAtLogin },
                    set: { enabled in
                        store.settings.launchAtLogin = enabled
                        let ok = LoginItemManager.setEnabled(enabled)
                        if !ok && !LoginItemManager.isBundledApp {
                            controller.showToast("请运行打包后的 LanDrop.app 以启用系统开机自启")
                        }
                    }
                ))

                Toggle("笔记本合盖自动暂停服务，开盖自动开启", isOn: Binding(
                    get: { store.settings.pauseOnLidClose },
                    set: {
                        store.settings.pauseOnLidClose = $0
                        lidMonitor.reevaluateNow()
                    }
                ))

                Toggle("外接显示器合盖模式（Clamshell）时保持运行", isOn: Binding(
                    get: { store.settings.keepRunningWithExternalDisplay },
                    set: {
                        store.settings.keepRunningWithExternalDisplay = $0
                        lidMonitor.reevaluateNow()
                    }
                ))
                .disabled(!store.settings.pauseOnLidClose)

                Toggle("开盖/唤醒后自动从断点续传暂停中的任务", isOn: $store.settings.autoResumeOnWake)

                HStack {
                    Text("当前硬件检测状态")
                    Spacer()
                    Text("盖子：\(lidMonitor.isLidClosed ? "已合盖" : "打开/台式机")  ·  外接屏：\(lidMonitor.hasExternalDisplay ? "已连接" : "无")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("接收与剪贴板自定义") {
                Toggle("白名单设备发来文件免确认自动接收", isOn: $store.settings.autoReceiveFromWhitelist)
                Toggle("开启剪贴板 / 文本链接互通（关闭后拒收一切文本推送）", isOn: $store.settings.clipboardSyncEnabled)
                Toggle("收到文本时自动写入 Mac 剪贴板", isOn: $store.settings.autoCopyReceivedText)
                    .disabled(!store.settings.clipboardSyncEnabled)
            }

            Section("通知偏好") {
                Toggle("静默通知（接收完成不播放提示音）", isOn: $store.settings.silentNotifications)
                Toggle("所有白名单设备上线时发送通知", isOn: $store.settings.notifyOnDeviceOnline)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            ui.portInput = String(store.settings.listenPort)
            ui.relayServerPortInput = String(store.settings.relayServerPort)
            ui.relayServerTokenInput = store.settings.relayServerToken
            ui.relayClientHostInput = store.settings.relayClientHost
            ui.relayClientPortInput = String(store.settings.relayClientPort)
            ui.relayClientTokenInput = store.settings.relayClientToken
        }
    }

    private func chooseSaveDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "选择保存目录"
        if panel.runModal() == .OK, let url = panel.url {
            store.settings.saveDirectoryPath = url.path
        }
    }
}
