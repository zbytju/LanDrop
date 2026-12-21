import AppKit
import SwiftUI

final class StatusItemDropOverlay: NSView {
    var onFilesDropped: (([URL]) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        registerForDraggedTypes([.fileURL])
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        return .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty else {
            return false
        }
        onFilesDropped?(urls)
        return true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Let normal clicks fall through to the underlying NSStatusBarButton
        return nil
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var mainWindow: NSWindow?
    private let controller = LanDropController.shared

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Keep app alive in menu bar without cluttering Dock when closed
        NSApp.setActivationPolicy(.accessory)
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()

        setupStatusItem()
        controller.onApprovalArrived = { [weak self] in
            guard let self else { return }
            let mainVisible = self.mainWindow?.isVisible == true
            if !mainVisible && !self.popover.isShown, let button = self.statusItem.button {
                self.popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            }
        }
        controller.startAll()

        // Open main window on initial launch so the user can configure/scan immediately
        showMainWindow()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Never quit when window closes — remain resident in menu bar
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showMainWindow()
        }
        return true
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            let img = NSImage(systemSymbolName: "arrow.up.arrow.down.circle.fill", accessibilityDescription: "LanDrop")
            img?.isTemplate = true
            button.image = img
            button.action = #selector(togglePopover(_:))
            button.target = self
            button.toolTip = "LanDrop（拖拽文件到此图标可直接发送）"

            // Register drag-and-drop directly on the status bar button
            button.window?.registerForDraggedTypes([.fileURL])
            let dropView = StatusItemDropOverlay(frame: button.bounds)
            dropView.autoresizingMask = [.width, .height]
            dropView.onFilesDropped = { [weak self] urls in
                Task { @MainActor in
                    self?.stageQuickSend(urls: urls)
                }
            }
            button.addSubview(dropView)
        }

        popover = NSPopover()
        popover.behavior = .transient
        popover.contentSize = NSSize(width: 340, height: 420)
        popover.contentViewController = NSHostingController(
            rootView: MenuBarPopoverView(
                controller: controller,
                store: controller.store,
                discovery: controller.discovery,
                openMainWindow: { [weak self] in
                    self?.popover.performClose(nil)
                    self?.showMainWindow()
                },
                quitApp: {
                    NSApp.terminate(nil)
                }
            )
        )
    }

    @objc private func togglePopover(_ sender: Any?) {
        if popover.isShown {
            popover.performClose(sender)
        } else if let button = statusItem.button {
            controller.discovery.refreshNow()
            controller.refreshNetworkInterfaces()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    func showMainWindow() {
        if mainWindow == nil {
            let contentView = MainWindowView(
                controller: controller,
                store: controller.store,
                discovery: controller.discovery,
                lidMonitor: controller.lidMonitor
            )
            let hosting = NSHostingController(rootView: contentView)
            let window = NSWindow(contentViewController: hosting)
            window.title = "LanDrop"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            window.setContentSize(NSSize(width: 820, height: 580))
            window.center()
            window.isReleasedWhenClosed = false
            window.delegate = self
            self.mainWindow = window
        }
        NSApp.setActivationPolicy(.regular)
        mainWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        // Hide Dock icon again when main window is closed, staying resident in menu bar
        NSApp.setActivationPolicy(.accessory)
    }

    func stageQuickSend(urls: [URL]) {
        controller.pendingQuickSendURLs = urls
        controller.discovery.refreshNow()
        if let button = statusItem.button {
            if !popover.isShown {
                popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            }
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// Finder right-click Services -> "用 LanDrop 发送"
    @objc func sendViaLanDrop(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        if let urls = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            stageQuickSend(urls: urls)
            return
        }
        if let text = pboard.string(forType: .string), !text.isEmpty {
            if let first = controller.onlineTrustedPeers.first {
                controller.sendText(text, to: first, copyToClipboard: true)
            } else {
                showMainWindow()
                controller.showToast("未找到在线白名单设备，请在主界面选择设备发送")
            }
        }
    }
}
