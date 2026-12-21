# LanDrop Protocol Specification (v1)

LanDrop uses a unified, native, bidirectional LAN protocol shared by the macOS (`Swift`) and Android (`Kotlin`) clients.

## 1. Transport & Identity

- **Transport**: TCP over TLS 1.3 (fallback TLS 1.2), default port `53317` (user-configurable).
- **Device Identity**:
  - Each installation generates a persistent UUID (`deviceId`) and a self-signed ECDSA P-256 (`prime256v1`) X.509 v3 certificate + private key.
  - **Fingerprint**: Lowercase hex SHA-256 of the DER-encoded X.509 certificate (`64` hex chars). Short display fingerprint uses the first 8 characters grouped as `XXXX-XXXX`.
- **Mutual Authentication (TOFU + Channel Binding)**:
  1. Server presents its self-signed X.509 certificate in the TLS handshake.
  2. Client extracts the server's peer certificate DER bytes and computes `serverFingerprint = SHA256(serverCertDer)`.
  3. If the server is already in the client's whitelist (matched by `deviceId` or pinned IP record), the client MUST reject the connection if `serverFingerprint` does not match the pinned fingerprint.
  4. Inside the TLS channel, the client sends a `HELLO` control frame containing:
     - `deviceId`, `deviceName`, `deviceType` (`"macos"` | `"android"`), `protocolVersion` (`1`), `listenPort`
     - `certDerBase64`: base64 DER of the client's X.509 certificate
     - `timestamp`: Unix epoch seconds
     - `signatureBase64`: ECDSA-SHA256 signature (ASN.1 DER format) using the client's private key over UTF-8 bytes of `"LANDROP-V1|" + serverFingerprint + "|" + deviceId + "|" + timestamp`.
  5. Server verifies `signatureBase64` against the public key in `certDerBase64`, checks `|now - timestamp| <= 300s`, and derives `clientFingerprint = SHA256(clientCertDer)`.

## 2. Discovery & Manual IP

1. **mDNS / Bonjour**:
   - Service type: `_landrop._tcp.`
   - TXT records:
     - `id=<deviceId>`
     - `name=<deviceName>`
     - `type=<macos|android>`
     - `fp=<first 16 hex chars of fingerprint>`
     - `ver=1`
2. **Manual IP Endpoints (Cross-Subnet / Wired Ethernet)**:
   - Clients persist manual `host:port` entries.
   - During discovery and Android Share Sheet launch, clients concurrently probe all saved manual endpoints via TLS `PING` (short connect timeout `1.8s`).
3. **QR Code Payload**:
   - JSON string encoded in QR code:
     ```json
     {
       "v": 1,
       "id": "<deviceId>",
       "name": "<deviceName>",
       "type": "macos",
       "ips": ["10.20.30.40", "192.168.1.50"],
       "port": 53317,
       "fp": "<64-hex-sha256>"
     }
     ```
   - Scanning the QR code automatically probes all listed IPs, selects the first reachable IP, adds it to Manual Endpoints, adds the peer to the local Whitelist, and sends a `PAIR_REQUEST` so the peer can accept and mutually whitelist the scanner.

## 3. Binary Framing

Every message on the TLS stream uses a 5-byte header:

```
+-----------+-----------------------+------------------------+
| Type (1B) | Length (4B big-endian)| Payload (Length bytes) |
+-----------+-----------------------+------------------------+
```

- `Type = 0x01`: UTF-8 JSON control frame (`max 4 MiB`).
- `Type = 0x02`: Raw binary file data chunk (`recommended 256 KiB`, `max 4 MiB`).

## 4. Control Frame Schemas

All JSON frames share a top-level `"type"` string field.

### 4.1 `HELLO` (Client -> Server, always first frame)
```json
{
  "type": "HELLO",
  "protocolVersion": 1,
  "deviceId": "uuid",
  "deviceName": "Workstation-Mac",
  "deviceType": "macos",
  "listenPort": 53317,
  "certDerBase64": "...",
  "timestamp": 1797568000,
  "signatureBase64": "..."
}
```

### 4.2 `HELLO_ACK` (Server -> Client)
```json
{
  "type": "HELLO_ACK",
  "accepted": true,
  "deviceId": "uuid",
  "deviceName": "Desktop-Mac",
  "deviceType": "macos",
  "fingerprint": "<64-hex>",
  "isTrusted": true,
  "acceptingTransfers": true,
  "clipboardEnabled": true,
  "error": null
}
```

### 4.3 `PING` / `PONG`
- Client sends `{"type": "PING"}`.
- Server replies `{"type": "PONG", "deviceId": "...", "deviceName": "...", "deviceType": "...", "fingerprint": "...", "isTrusted": true, "acceptingTransfers": true, "clipboardEnabled": true}`.

### 4.4 `PAIR_REQUEST` / `PAIR_RESPONSE`
- Client sends `{"type": "PAIR_REQUEST", "deviceName": "...", "listenPort": 53317}`.
- Server pops up trust confirmation (or auto-accepts if already trusted) and replies:
  `{"type": "PAIR_RESPONSE", "accepted": true, "trusted": true, "reason": null}`.

### 4.5 `TRANSFER_OFFER` / `TRANSFER_DECISION` (Resumable Multi-File / Folder)
- Client sends:
  ```json
  {
    "type": "TRANSFER_OFFER",
    "transferId": "uuid",
    "totalBytes": 10485760,
    "items": [
      {
        "itemId": "0",
        "fileName": "report.pdf",
        "relativePath": "Project/report.pdf",
        "size": 10485760,
        "sha256": "<64-hex>",
        "mimeType": "application/pdf"
      }
    ]
  }
  ```
- Server checks whitelist + `autoReceiveEnabled` (global and per-device):
  - Trusted & auto-receive ON -> immediately accepts.
  - Otherwise -> prompts user ("Accept & Whitelist", "Accept Once", "Decline").
- Server replies:
  ```json
  {
    "type": "TRANSFER_DECISION",
    "transferId": "uuid",
    "accepted": true,
    "addedToWhitelist": true,
    "resumeOffsets": {
      "0": 2621440
    },
    "reason": null
  }
  ```
- For each item sequentially:
  1. Client sends `{"type": "ITEM_START", "transferId": "...", "itemId": "0", "offset": 2621440}`.
  2. Client streams `0x02` DATA frames from `offset` until `size`.
  3. Client sends `{"type": "ITEM_END", "transferId": "...", "itemId": "0", "sha256": "<64-hex>"}`.
  4. Server verifies SHA-256 of the assembled `.part` file, commits it to `Downloads` (preserving `relativePath` subdirectories for folder transfers, auto-renaming colliding top-level files/folders with `name (1).ext`), deletes `.part`, and sends:
     `{"type": "ITEM_ACK", "transferId": "...", "itemId": "0", "ok": true, "savedName": "report (1).pdf", "error": null}`.
- After all items, client sends `{"type": "TRANSFER_COMPLETE", "transferId": "..."}`.
- Either side may send `{"type": "TRANSFER_PAUSE", "transferId": "...", "reason": "LID_CLOSED"}` or `{"type": "TRANSFER_CANCEL", "transferId": "..."}` at any point. On `TRANSFER_PAUSE` or unexpected socket drop, server keeps `.part` files intact so reopening the lid or retrying resumes cleanly from exact byte offset.

### 4.6 `TEXT_PUSH` / `TEXT_ACK` (Text / URL / Clipboard)
- Client sends:
  ```json
  {
    "type": "TEXT_PUSH",
    "transferId": "uuid",
    "text": "https://example.com",
    "copyToClipboard": true
  }
  ```
- Server checks `clipboardSyncEnabled`:
  - If disabled, replies `{"type": "TEXT_ACK", "transferId": "...", "accepted": false, "copied": false, "reason": "CLIPBOARD_DISABLED"}`.
  - If enabled & trusted (or user accepts trust prompt), saves to history, copies to clipboard if `autoCopyReceivedText && copyToClipboard`, and replies `{"type": "TEXT_ACK", "transferId": "...", "accepted": true, "copied": true, "reason": null}`.
