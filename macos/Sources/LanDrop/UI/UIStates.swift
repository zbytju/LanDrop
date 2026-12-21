import Foundation

final class PopoverUIState: ObservableObject {
    @Published var showQR = false
}

final class DropTargetState: ObservableObject {
    @Published var isTargeted = false
}

final class MainNavState: ObservableObject {
    @Published var selectedTab: MainTab = .devices
}

final class DevicesTabState: ObservableObject {
    @Published var manualHost = ""
    @Published var manualPort = "53317"
    @Published var manualLabel = ""
    @Published var isProbing = false
    @Published var probeFeedback: String?
    @Published var textTargetPeer: DiscoveredPeer?
    @Published var textDraft = ""
    @Published var editingTrusted: TrustedDevice?
    @Published var aliasDraft = ""
}

final class SettingsTabState: ObservableObject {
    @Published var portInput = ""
    @Published var relayServerPortInput = ""
    @Published var relayServerTokenInput = ""
    @Published var relayClientHostInput = ""
    @Published var relayClientPortInput = ""
    @Published var relayClientTokenInput = ""
    @Published var isTestingRelay = false
    @Published var relayTestFeedback: String?
}
