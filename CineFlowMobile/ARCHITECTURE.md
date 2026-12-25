# CineFlow Universal Offline Sharing Platform — Architecture (`CFTP/1.0`)

## 1. Design Philosophy
- **Preserve existing Video Player:** `player_screen.dart`, `library_screen.dart`, `library_service.dart`, and `sub_translator.dart` remain untouched during transfer-engine rollout.
- **Zero Internet:** All discovery, pairing, and file streaming run exclusively over local Wi-Fi, Mobile Hotspot, or local LAN TCP/UDP sockets. No cloud servers, no Firebase, no external hosting.
- **One Universal Protocol (`CFTP/1.0`):** Shared by Android (`CineFlowMobile` Flutter), Windows (`CineFlow60` Python & future Flutter Windows), and future iOS/macOS clients.
- **Browser Fallback:** Existing HTTP server (`9090`) stays optional for sharing with devices that don't have CineFlow installed yet.

---

## 2. Module Layout (`c:\test\CineFlowMobile\lib\transfer\`)
| File | Responsibility |
|---|---|
| `transfer_models.dart` | Immutable data models (`PeerDevice`, `TransferItem`, `TransferStatus`, `TransferHistoryEntry`, `PairingRequest`). |
| `protocol.dart` | `CFTP/1.0` binary-framed wire protocol (`[4-byte BE length][UTF-8 JSON header]`), message constants, safe filename sanitizer, SHA-256 helpers. |
| `discovery.dart` | Zero-internet UDP broadcast beacon & listener on port `45455` (no hardcoded IPs). |
| `transfer_engine.dart` | TCP server & client (`45454`), 512 KB chunked streaming, offset-based pause/resume, cancel, retry, PIN + session-token auth, duplicate-safe naming, streaming SHA-256 verification, persisted history. |

Windows companion counterpart: `c:\test\CineFlow60\cftp_engine.py` (exact same wire format on `45454`/`45455`).

---

## 3. Wire Protocol (`CFTP/1.0`)
- **Transport:** Raw TCP on port `45454` (fallback `45456`, `45458`).
- **Framing:** Every control message is:
  - `uint32` big-endian byte length (`headerLen`, max `1 MB`)
  - UTF-8 JSON object (`{"type": "...", "id": "...", ...}`)
- **Data Stream Mode:** After `FILE_ACCEPT` returns `{"offset": N}`, sender streams raw binary bytes starting from byte offset `N` (`512 KB` chunks) until `fileSize` bytes are sent, using **zero extra base64/JSON overhead** and **constant RAM** (works cleanly for `4 GB`–`10 GB+` files).
- **Integrity Verification:** Sender computes streaming SHA-256 while sending (or before `COMPLETE`), sends `COMPLETE` with `sha256`, and receiver compares against its own streaming SHA-256 computed during disk write (`*.cfpart` temp file → atomic rename on verified match).

### Message Types
| Type | Direction | Purpose |
|---|---|---|
| `PAIR_REQ` | Sender → Receiver | `{deviceId, deviceName, platform, pin, version}` |
| `PAIR_OK` | Receiver → Sender | `{token, deviceName, platform, maxChunkBytes}` |
| `PAIR_DENY` | Receiver → Sender | `{reason}` (invalid PIN / rejected by user) |
| `FILE_OFFER` | Sender → Receiver | `{token, transferId, fileName, fileSize, sha256, mimeType}` |
| `FILE_ACCEPT` | Receiver → Sender | `{transferId, offset}` (supports resume from `*.cfpart` size) |
| `FILE_REJECT` | Receiver → Sender | `{transferId, reason}` |
| `COMPLETE` | Sender → Receiver | `{transferId, bytesSent, sha256}` |
| `VERIFIED` | Receiver → Sender | `{transferId, ok, savedPath, error?}` |
| `CANCEL` | Either | `{transferId}` |
| `ERROR` | Either | `{transferId?, message}` |

---

## 4. QR Pairing Payload
QR codes encode compact JSON (`cineflow://` or raw JSON):
```json
{
  "proto": "CFTP/1.0",
  "ip": "192.168.43.1",
  "port": 45454,
  "pin": "482910",
  "name": "RMX3870",
  "platform": "android"
}
```
No hardcoded IP addresses anywhere in client code.

---

## 5. Security & Privacy Architecture
1. **Session Auth:** Every transfer session generates a fresh **6-digit PIN** + cryptographically random **session token**. Unauthorized sockets without a valid token are immediately closed.
2. **Incoming Consent:** Receiver engine invokes an `onIncomingOffer` callback allowing UI to display sender name, file name, and size with **Accept / Reject**.
3. **Path Traversal Protection:** `sanitizeFileName()` strips `/`, `\`, `..`, null bytes, and Windows-reserved characters before touching disk.
4. **Atomic Partial Writes:** Incoming files write to `<name>.cfpart` inside the chosen receive directory and are renamed to final name **only after SHA-256 verification succeeds**.
5. **No Personal Data:** Only device display name, OS label, and transfer metadata are exchanged. No telemetry, no internet requests.

---

## 6. APK Sharing & Split APKs (Phase 7–8 Plan)
- **Share This App:** Reads installed APK source paths via Android `PackageManager` (`sourceDir` + `splitSourceDirs`), never re-signs or modifies binaries, calculates SHA-256, and transfers via `CFTP/1.0`.
- **Share Installed Apps:** Exports accessible non-protected APK / split APK bundles with package name, version, icon, and size. Clearly handles protected apps and prompts `REQUEST_INSTALL_PACKAGES` permission only when user taps **Install**.

---

## 7. Android Permissions Plan
Current manifest covers core media/network/camera/install permissions. Upcoming UI/foreground phase adds:
- `READ_MEDIA_IMAGES`, `READ_MEDIA_AUDIO` (Android 13+)
- `CHANGE_WIFI_STATE` / `NEARBY_WIFI_DEVICES` (where required)
- `FOREGROUND_SERVICE` + `FOREGROUND_SERVICE_DATA_SYNC` (reliable background `>1 GB` transfers)
- Proper release keystore signing configuration (replacing `debug` signing key before final release).
