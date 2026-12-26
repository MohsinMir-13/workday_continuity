# Kept (formerly Workday Continuity)

Offline-first productivity workspace for macOS (Apple Silicon), Android and iOS, with a companion browser extension. There is no account and no login. Devices pair directly and sync only when you tell them to. An optional self-hosted relay (that you run yourself) can carry end-to-end encrypted changes between devices that are not on the same network.

**This is a prototype.** The Flutter app compiles with no analyzer errors, its 134 automated tests pass, and it builds and runs on macOS (debug and release, Apple Silicon and Intel). It has not been built for Android, iOS, Windows or Linux, not tested on physical phones, and its security protocols have not been independently reviewed. See `IMPLEMENTATION_STATUS.md` for exactly what was and was not verified. Do not store sensitive real-world information in it yet.

## What it does

- **Capture anything**: tasks, groceries, ideas, notes, bookmarks, documents (PDF, Word, Excel and any other file as encrypted attachments), voice notes, reminders and a daily work log. Convert any item to another type.
- **Quick capture** understands plain text and dictation: dates, times, `#tags`, priorities, links, shopping lists, and "add it to the X project".
- **Organise**: editable categories with subcategories, tags, priorities, projects, search and filters.
- **Private by default**: encrypted database (SQLCipher), random device key in Keychain/Keystore, optional master passphrase with auto-lock, recovery key, encrypted backups.
- **Share and sync without a server**: pair devices with a QR code and a six-digit comparison, then sync manually over Local Wi-Fi or Bluetooth LE. Concurrent edits are merged; clashing text edits keep both versions for you to choose.
- **Browser extension** (Chrome, Edge, Firefox; Safari via Xcode): save the current page, a selection or a link into a folder, project or task. It queues while the app is closed.

## Setup

Install a current Flutter stable SDK, then from this folder:

```sh
flutter create --platforms=android,ios,macos .
flutter pub get
dart format lib test packages/workday_local_storage/lib
flutter analyze
flutter test
flutter run -d macos
```

Fix whatever the analyzer and tests report first; the code was written without a compiler. Then follow `PLATFORM_SETUP.md` for permissions and entitlements (camera, Bluetooth, local network, **microphone and speech recognition**, file access).

The SQLCipher source is selected in `pubspec.yaml` using the `sqlite3` build hook. Do not remove it and do not add a plaintext SQLite fallback.

### Browser extension

```sh
cd browser_extension
npm install
npm test            # type-checks and runs the 45 unit tests
npm run e2e         # real Chromium end-to-end check (needs Playwright)
npm run build       # dist/chrome (Chrome and Edge) and dist/firefox
```

Load `dist/chrome` as an unpacked extension (or `dist/firefox` as a temporary add-on). In the desktop app open **Settings → Browser extension**, switch the bridge on, press *Generate code* and enter the code in the extension's options. See `browser_extension/README.md`.

### Relay server

```sh
cd relay_server && npm install && npm test && npm run build
node dist/main.js token create --db relay.db
node dist/main.js serve --db relay.db
```

Hosting, TLS and installing the apps: `DEPLOY.md`. Design: `ARCHITECTURE.md`. Threats and audit: `SECURITY.md`.

## Project layout

- `lib/domain` – item model, hybrid logical clock and merge rules, workspaces
- `lib/data` – encrypted database, repository, backup
- `lib/security` – key vault, passphrase and recovery key, pairing protocol
- `lib/sync` – transports (Wi-Fi, BLE), sync protocol, host/client sessions
- `lib/relay`, `lib/viewer` – relay client, attachment preview
- `relay_server` – TypeScript relay
- `lib/bridge` – local HTTP bridge for the browser extension
- `lib/capture`, `lib/voice` – text understanding and dictation
- `lib/features` – screens
- `browser_extension` – TypeScript extension

## Constraints

- iOS has no general Wi-Fi Direct. Local sync uses Bonjour and TCP. A phone hotspot works only if it allows client-to-client traffic.
- BLE hosts one connected device at a time.
- Biometric unlock is a convenience gate, not a cryptographic one (`SECURITY.md`). PDF preview works on macOS, iOS and Android, not on Windows or Linux.
- The relay sees metadata, not content.
- The custom pairing and sync protocols have had no independent security review.
