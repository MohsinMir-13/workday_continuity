# Architecture

Three parts, one language each, chosen for the job.

| Part | Language | Why |
|---|---|---|
| App (macOS Apple Silicon, Android, iOS) | **Dart / Flutter** | One codebase for all three targets; native SQLCipher, secure storage, camera, Bluetooth and speech plugins |
| Browser extension (Chrome, Edge, Firefox; Safari by conversion) | **TypeScript**, Manifest V3 | The browser's own language; strict types for the bridge protocol |
| Optional self-hosted relay | **TypeScript on Node ≥ 22.13** | No runtime dependencies at all (built-in `node:sqlite`, `node:crypto`, `node:http`), small audit surface, same language and crypto reference as the extension |

```
 ┌────────── Device A (Flutter) ──────────┐          ┌────────── Device B ───────────┐
 │ UI  ── AppController ── AppServices    │          │          same app             │
 │          │                             │  direct  │                               │
 │ ContentRepository (CRDT merge, HLC)    │◄────────►│  Wi-Fi (Bonjour+TCP) or BLE   │
 │ EncryptedDatabase (SQLite+SQLCipher)   │  pairing │  signed QR, 6-digit compare,  │
 │ KeyVault (OS keystore, Argon2id wrap)  │  + sync  │  E2E encrypted session        │
 │ ExtensionBridge (127.0.0.1, opt-in)    │          └──────────────┬────────────────┘
 │ RelaySync (manual, optional)           │                         │ sealed envelopes
 └───────┬───────────────────┬────────────┘                         ▼
         │ loopback HTTP     │ HTTPS, signed requests        ┌─────────────┐
         ▼                   └──────────────────────────────►│ Relay (Node)│ stores only ciphertext
 Browser extension (TypeScript)                              └─────────────┘
```

## Data

- One SQLCipher database per device, random 256-bit key in Keychain/Keystore. Optional passphrase wraps the key (Argon2id, AES-256-GCM). The app refuses to run if SQLCipher is not active; there is no plaintext fallback.
- Items are field-level last-writer-wins registers stamped with hybrid logical clocks. A concurrent edit to the same text field keeps the newer value and stores the other as an "edit to review". Nothing is silently dropped.
- Local profile data and shared workspaces are separate; only shared workspaces sync.

## Sync paths

1. **Direct** (Wi-Fi / BLE): pairing, then manifest compare, item exchange and attachments over an encrypted session. Also exchanges relay workspace keys (`wskeys`).
2. **Relay** (optional): per item one envelope on the relay, keyed by an HMAC of the item id. The device pulls, merges through the same CRDT, pushes what changed, then moves attachments. It runs only when the user presses Sync. No timers, no background loop.

## Browser bridge

Desktop only, off by default, `127.0.0.1`. Needs an extension `Origin` to pair (one-time 8-digit code, 2 minutes, 5 attempts) and a bearer token afterwards (stored as a SHA-256 hash). Captures are idempotent by client id. "Auto" captures send raw text (typed or dictated) and the app parses date, project, tags and kind itself.

## Voice

In the app: OS recogniser, on-device only unless the user turns online recognition on. In the extension: a dedicated page in a tab (popups cannot prompt for the microphone); it refuses non-local recognition unless the user allows it, never auto-restarts, runs one session at a time and bounds the transcript.

## Unlock and key rotation

- Biometric quick unlock: a random token in secure storage unwraps a copy of the vault secrets after an OS biometric check. It is a convenience gate, not a key derived from the biometric. Only offered when a passphrase is set; cleared on passphrase removal and key rotation.
- Database key rotation: the new key is stored sealed under the old one before `PRAGMA rekey`; if the app dies mid-way, the next open retries with the pending key and commits. Recovery wrap and quick unlock are discarded afterwards, and a new recovery key is shown.

## Attachment viewer

Parsing happens in memory from the decrypted bytes with hard caps (text 200k chars, 500 rows × 50 columns, 5,000 zip entries, 8 MiB per XML part, declared size checked before inflating). Images are recognised by magic number, not file name. SVG is not rendered; the user can save a decrypted copy. PDFs (up to 20 MB, checked for the `%PDF-` header) are handed from memory to the operating system's own engine (PDFKit on macOS/iOS, `PdfRenderer` on Android) through the `workday_continuity/pdf` channel of `packages/workday_local_storage`; it returns PNG images of pages only, so no PDF script, link or form runs. Pages render as they scroll into view (at most 2400 px wide, the first 500 pages, eight kept in memory). On Android the bytes must briefly be a file for `PdfRenderer`: they go to the app's no-backup folder and the file is deleted as soon as it is opened. Windows and Linux have no PDF engine wired up and fall back to saving a copy.
