# Workday Continuity — implementation status

## Strict completion rule

**Nothing is marked COMPLETE.** Source is not proof that a feature works. A requirement can be promoted to COMPLETE only after:
1. dependency resolution and Dart formatting succeed;
2. `flutter analyze` succeeds;
3. automated tests pass;
4. native release builds succeed for macOS Apple Silicon, Android and iOS;
5. the actual feature is tested on physical devices across supported OS versions;
6. security-critical code receives an independent review and its failure cases are tested.

## What has and has not been run

| Part | Written | Compiled / analyzed | Tests run |
|---|---|---|---|
| Flutter app (`lib/`, Dart), including the relay client, biometric unlock, key rotation and attachment viewer | yes | yes, Flutter 3.50.4 / Dart 3.14.4: `dart format` clean, `flutter analyze` 0 errors (15 warnings, 83 infos, all style) | yes, 134 tests pass (`flutter test`) |
| Browser extension (`browser_extension/`, TypeScript) | yes | yes, `tsc` strict, no errors | yes, 45 Node tests pass; 14 end-to-end checks pass in a real Chromium against a Node stand-in for the app's bridge (not against the Dart bridge) |
| Relay server (`relay_server/`, TypeScript) | yes | yes, `tsc` strict, no errors | yes, 45 tests pass (auth, replay, quotas, abuse, slow clients, blobs, interop vectors); real CLI started and answered a health check |
| macOS app | — | yes: debug and release builds (universal arm64 + x86_64, 54 MB); debug build launched and ran without errors | UI looked at by the owner; no automated UI tests |
| Android, iOS, Windows, Linux builds; physical phones; extension against the real Dart bridge | — | **no** (no `android/`/`ios/` folders or Android SDK yet) | **no** |

Last checked 2026-12-27. Requirement rows below still say SOURCE — NOT VERIFIED where the feature has only passed automated tests: by the rule above, that is not enough to call it complete. Where a row says "Compile" under what is required, that step is now done for macOS only.

## Requirement status

| # | Requirement | Status | What exists in source | Required before COMPLETE |
|---|---|---|---|---|
| 1 | No login, device identity | SOURCE — NOT VERIFIED | No account anywhere. Ed25519 device identity in Keychain/Keystore; random SQLCipher key; fails closed without SQLCipher. | Compile; verify on all three OSes. |
| 1 | Optional master passphrase, auto-lock | SOURCE — NOT VERIFIED | Argon2id (19 MiB, t=2) wraps the DB key and identity seed with AES-256-GCM; wrapped copies replace the plain ones in the OS store. Lock screen, 5-failure exponential lockout, auto-lock on idle/background, task-switcher cover on phones. | Run `key_vault_test`; measure Argon2 time on the slowest phone; test lock/unlock cycles and lifecycle events on devices. |
| 1 | Backup and recovery key | SOURCE — NOT VERIFIED | 256-bit recovery key (13 groups of 4 characters) wraps the secrets; encrypted backup file (gzip + AES-GCM, key from passphrase via Argon2id or from the recovery key); restore merges through the CRDT. | Run `backup_service_test`; restore on a clean device; test corrupted files. |
| 1 | Shared workspaces, multi-user | SOURCE — NOT VERIFIED | Pairing by signed QR; host approves after comparing a 6-digit code; guest joins the host's workspace. Membership is checked together with device trust on every sync request, so revoking a device cuts it off immediately. | Two- and three-device tests on real hardware; independent review of pairing and sync protocols. |
| 2 | Capture anything | SOURCE — NOT VERIFIED | Kinds: task, note, grocery, idea, bookmark, document, voice note, reminder, daily work log, project. Any item can be converted to another kind, edited, categorised, tagged, searched, trashed and restored. Attachments (up to 20 MB each) are stored encrypted inside the database. | Compile; try PDF/Word/Excel attachments on each OS. |
| 3 | Browser extension | BUILT AND UNIT-TESTED, NOT RUN IN A BROWSER | TypeScript MV3 extension: pairs with a one-time code, saves page / selection / link, bookmarks into folders, research references, tasks, project, tags, offline queue with idempotent retries. Chrome/Edge and Firefox builds. Safari needs an Xcode conversion (`browser_extension/README.md`). | Load unpacked in Chrome, Edge and Firefox against the running app; Safari conversion. |
| 3 | Extension voice | BUILT; FAKE RECOGNISER TESTED | The popup's Dictate button opens a dedicated page that asks for the microphone, refuses non-local recognition unless allowed, and sends the text to the app, which parses it (date, project, tags). Tested in real Chromium with a fake recogniser. | Real speech recognition in Chrome, Edge and Firefox; Dart `auto` capture tests; note that Chrome's recogniser may use a cloud service unless on-device is available. |
| 4 | Flexible categories | SOURCE — NOT VERIFIED | Work, Groceries, Ideas, Knowledge, Personal, Unsorted by default; custom categories with subcategories (`A/B`); rename moves existing items; tags; priorities; filters by kind, category, tag, state and due date. | Compile and click through. |
| 5 | Voice to text | SOURCE — NOT VERIFIED | Mic button on quick capture, the item editor and the daily log. Uses the OS recogniser, **on-device only** unless you switch on online recognition in Settings. The capture parser turns "Tomorrow, call the supplier about the delayed materials and add it to the construction project" into a task due tomorrow, linked to that project. | Test on macOS, Android and iOS; confirm offline language packs; confirm no audio leaves the device in the default setting. |
| 6 | Offline, sync, conflicts | SOURCE — NOT VERIFIED | Everything works offline. Sync is manual and goes device to device over Local Wi-Fi or Bluetooth LE, end to end encrypted. Changes merge through a CRDT (per-field last-writer-wins with hybrid logical clocks and version vectors). When two devices edit the same text at once, the newer value is kept and the other one is stored and shown as an "edit to review"; nothing is silently dropped. | Run `sync_protocol_test` and `content_item_test`; long runs with three devices, interrupted transfers, clock skew. |
| 7 | Architecture | SOURCE — NOT VERIFIED (app); TESTED (relay, extension) | Flutter, SQLite + SQLCipher, CRDT, device identities, TypeScript extension and relay. See `ARCHITECTURE.md`. | Dart verification as above. |
| 7 | Optional self-hosted sync server | RELAY TESTED; APP CLIENT NOT COMPILED | Zero-knowledge store-and-forward relay (`relay_server/`, TypeScript, no runtime dependencies) and a manual-only Dart client (`lib/relay/`). Protocol: `relay_server/docs/RELAY_PROTOCOL.md`. Hosting: `DEPLOY.md`. | Compile the Dart client; run `relay_crypto_test` (checks the shared interop vectors) and `relay_sync_test`; two real devices through a real relay over HTTPS; independent review. |

## Added in milestone 3 (all unverified in Dart)

| Feature | Status | Honest scope |
|---|---|---|
| Biometric unlock | SOURCE — NOT VERIFIED | Convenience gate only: a random token in secure storage unwraps a copy of the vault secrets after an OS biometric check. It is not a key derived from the biometric. Needs a passphrase to be set. Disabled when the passphrase is removed or the key is rotated. |
| Database key rotation | SOURCE — NOT VERIFIED | Crash-safe two-step (pending key sealed under the old key, `PRAGMA rekey`, commit; the next open finishes an interrupted rotation). Old recovery key and quick unlock are discarded. |
| Workspace key rotation | SOURCE — NOT VERIFIED | Revoking a device rotates the workspace key to a new epoch; the next relay sync removes it from the relay and raises the minimum epoch. A revoked device keeps what it already downloaded. |
| Attachment viewer | PARTLY VERIFIED | Images, text/Markdown/JSON, CSV, Word (.docx text) and Excel (.xlsx first sheet) and PDF pages (system engine on macOS, iOS and Android; first 500 pages, 20 MB), with size caps. SVG is not rendered, and on Windows/Linux neither is PDF; save a decrypted copy to open them. |

## Not implemented, on purpose

- **PDF preview on Windows and Linux.** No system PDF engine is wired up there.
- **Automatic or background sync.** The requirements say manual only; the relay is also manual.
- **Safari build.** Needs Xcode conversion (`browser_extension/README.md`).

## Security notes and limits

- The pairing, session, sync and extension-bridge protocols are application code written for this project. They have **not** been independently reviewed. Do not describe them as production-secure.
- The extension bridge is HTTP on `127.0.0.1`, off by default, desktop only. It rejects any request whose `Origin` is not a browser-extension origin, checks the `Host` header (DNS rebinding), and needs a bearer token obtained with a one-time 8-digit code (two minutes, five attempts). Tokens are stored as SHA-256 hashes and can be revoked in Settings. Other programs running as the same user can still talk to a loopback port, which is why it is opt-in.
- The extension keeps its token in `chrome.storage.local`, which is not encrypted by the browser.
- Dart cannot reliably wipe strings or copies of secrets from memory.
- Locking closes the database and discards the screens, but text typed and not yet saved (for example in the daily log) is lost.
- Auto-lock counts pointer and hardware-keyboard activity. Typing only on a phone's on-screen keyboard without touching the screen for the whole timeout can lock the app.
- Database encryption does not protect against a compromised or unlocked OS, screenshots, clipboard history, crash dumps, decrypted exports or physical access.
- A QR code is a short-lived bearer secret. Compare the six-digit code on both screens before approving.
- The relay cannot read content but can see metadata (device ids, workspace ids, envelope sizes, timing) and can delete or withhold data. Run it behind HTTPS.
- Nobody can promise "no security bugs". The loop and resource audit is in `SECURITY.md`; an independent review is still needed.
- Do not use this prototype for sensitive real-world information until the verification above has been done.

## Tests that exist

Dart (`flutter test`, never run): `hlc_test`, `content_item_test` (merge convergence, conflicts, hostile input), `capture_parser_test`, `key_vault_test`, `content_repository_test` (including "the file is not plain SQLite"), `backup_service_test`, `sync_protocol_test` (two encrypted databases synced in memory, revoked and non-member devices, attachments), `extension_bridge_test` (real loopback HTTP: origin, host, pairing, tokens, idempotency, revocation), plus the three original tests.

TypeScript (`cd browser_extension && npm install && npm test`, run and passing): capture building and URL cleaning, pairing client, port discovery, queue behaviour offline / revoked / refused items / concurrency, service flows, dictation. `npm run e2e` drives a real Chromium.

TypeScript relay (`cd relay_server && npm install && npm test`, run and passing): signatures, replay, clock skew, enrollment, membership, quotas, epochs, blobs, abuse, slow clients, interop vectors.

New Dart tests, never run: `test/relay/*` (crypto vectors, full relay sync against an in-memory relay), `test/security/quick_unlock_test`, `test/security/key_rotation_test`, `test/viewer/attachment_preview_test`, and the `auto` capture tests in `extension_bridge_test`.

## Verification run, 2026-12-26 (Node 22.21, macOS, isolated copy)

- Browser extension: `npm test` 45/45 pass. `npm run build` **was failing** (`URLSearchParams.keys` missing because `tsconfig.json` lacked `DOM.Iterable`; tests hid it because `@types/node` supplies the type). Fixed; build now produces `dist/chrome` and `dist/firefox`. `npm run e2e` not run (Playwright not installed).
- Relay server: needs Node ≥ 22.13 (`node:sqlite`). On Node 22.21, 2 of 43 tests **were failing** intermittently ("oversized bodies are refused", "size, index and id limits"): the server destroyed the socket while the client was still uploading, so clients got `EPIPE` instead of the 413. Fixed with a bounded lingering close (discard ≤ 8 MiB for ≤ 2 s, never buffered). 43/43 pass on 9 consecutive runs; `npm run build` succeeds.
- Flutter app (Flutter 3.50.4, Dart 3.14.4, host tests only): **analyzed and tested for the first time.**
  - `flutter pub get` failed: `flutter_secure_storage` 11 and `file_picker` 10 need different `win32` majors. Bumped `file_picker` to ^13.6.3 and ported `lib/platform/file_io.dart` to its static API (the plugin now writes saved bytes itself).
  - `flutter analyze`: 50 errors → 0 (the file_picker port, plus an invalid local getter in `content_repository_test`). 15 harmless warnings remain (redundant casts and null checks).
  - `flutter test`: 117/124 → **124/124 pass**, with SQLCipher built through the `sqlite3` hook. Bugs fixed:
    - Revoking a device crashed (`cannot start a transaction within a transaction` in `RelayKeyStore.onDeviceRevoked`). `EncryptedDatabase.transaction` now nests with savepoints.
    - "Remove from list" on a category did nothing visible, because categories in use by items reappeared at once. Removed categories are now remembered per workspace (local setting) until added or renamed to again.
    - Tags kept their case and a leading `#`; they are now lower-case without `#`, matching search, the extension and the tests.
    - Extension bridge and pairing returned futures un-awaited inside `try`, so async errors skipped the error response or the session cleanup.
    - Test harness: the fake relay parsed binary blob uploads as JSON. The erase test now checks the designed blanked tombstone instead of expecting the row to disappear.
  - Not done: native builds (full Xcode is not installed; Android SDK not checked), `flutter create` platform folders, devices, and the extension against the real Dart bridge.
    - Erased items no longer show in Trash as blank entries. `ContentItem.isErased` marks a deleted item with no content left; its row stores an empty search string and the Trash query skips it. Erasures that arrive by sync are hidden the same way.

### macOS debug build, 2026-12-26 (Xcode 27.3)

- `flutter build macos --debug` **was failing**: the local `workday_local_storage` plugin had no Swift package or podspec, so Xcode could not find it on iOS or macOS, and its macOS source imported `Flutter` instead of `FlutterMacOS`. Fixed. The plugin now has `Package.swift` plus a podspec for each platform.
- Added `macos/` (from `flutter create`) with the entitlements and usage strings from `PLATFORM_SETUP.md`. `ios/` and `android/` are not generated or configured yet.
- The debug app builds and launches. The UI has not been checked by anyone yet, and the debug build is unsigned.

### UI changes, 2026-12-26

- Renamed to **Kept** wherever people see it: the app (`lib/brand.dart`, `kAppName`), the macOS app name and permission prompts, and the browser extension's text and manifests. Internal identifiers keep the old name so data, backups, pairing and the extension link keep working: bundle id, Dart package, wire protocols, backup format, Bluetooth service and the extension's `app` id.
- Capture is the first tab and the app opens on it.
- On Capture, the item type is chosen from a vertical list instead of chips.
- Library shows categories as folders that open and close (subcategories nested, item counts), with items as poster cards: a coloured kind header, title, body preview, due date, tags and markers. Searching or opening Trash shows one flat grid of cards.
- Analyzer 0 errors; 124/124 Dart tests and 45/45 extension tests pass. There are no widget tests for these screens yet; checked by running the app.

### PDF preview (2026-12-26)

- Dart: preview routing and the page view tested with a fake native channel (`test/viewer`), 134/134 tests pass.
- macOS: app builds; the PDFKit drawing steps were run on a generated PDF and produce an upright page.
- iOS: the Swift file type-checks against the iOS simulator SDK. Not built or run (no `ios/` folder in the project).
- Android: Kotlin written but **not compiled** (no `android/` folder or Android SDK here).
