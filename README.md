# LanDrop — Native macOS & Android LAN File Transfer

LanDrop is a native, fast, encrypted local-network file and text transfer suite built specifically for **macOS (Swift/SwiftUI)** and **Android (Kotlin/Jetpack Compose)**.

## Key Features

- **Dual Discovery (Wi-Fi + Cross-Subnet Ethernet)**: Automatic mDNS/Bonjour discovery plus persistent **Manual IP** list with concurrent heartbeat probing (default port `53317`, configurable) and **QR Code** quick-add for cross-subnet setups.
- **Zero-Friction Whitelist (TOFU + TLS 1.3)**: First-time popup confirmation adds peers to the trusted whitelist with pinned ECDSA P-256 X.509 certificate fingerprints. Whitelisted peers auto-receive seamlessly.
- **Resumable Streaming Transfers**: End-to-end TLS 1.3 encryption, 256 KB streaming chunks, SHA-256 verification, multi-file & folder structure preservation, and automatic byte-level resume.
- **macOS Background & Clamshell Control**:
  - Menu bar resident app with Launch at Login (`SMAppService`) and App Nap prevention during transfers.
  - Dual lid/sleep monitor (`NSWorkspace` Sleep/Wake + IOKit `AppleClamshellState`): automatically pauses network listening & active transfers when a laptop lid closes and auto-resumes when opened (with an optional toggle to stay active in external-display clamshell mode).
  - Drag files/folders directly onto the menu bar icon or use Finder right-click **Services -> Send via LanDrop**.
- **Android System Share Sheet & Quick Tile**:
  - Translucent AirDrop-style bottom sheet registered on `ACTION_SEND` / `ACTION_SEND_MULTIPLE` that auto-scans LAN + probes saved Manual IPs, then hands transfers to a background foreground service on tap.
  - Background receiver toggle + Android Quick Settings Tile (`LanDrop 接收`).
- **Deep Customization**: Independent toggles for clipboard sync, auto-copy received text, global & per-device auto-receive, save path, port, silent vs. alert notifications, device aliases, and online notifications.

## Building

### macOS (`LanDrop.app`)
Requires Apple Command Line Tools (`swift` 6+, `/usr/bin/openssl`, `codesign`). No full Xcode.app installation required.

```bash
cd macos
./scripts/build-app.sh
open dist/LanDrop.app
```

### Android (`app-debug.apk` / `app-release.apk`)
Requires JDK 21 and Android SDK (`ANDROID_HOME` or `local.properties`).

```bash
cd android
# Debug build
./gradlew assembleDebug

# Signed Release build (create android/keystore.properties locally)
./gradlew assembleRelease

# Install to connected phone:
adb install -r app/build/outputs/apk/release/app-release.apk
```

Prebuilt signed Android APKs and macOS `.zip` bundles are available in **GitHub Releases**.

See [docs/PROTOCOL.md](docs/PROTOCOL.md) for the wire protocol specification.

## License

Licensed under the [MIT License](./LICENSE).
