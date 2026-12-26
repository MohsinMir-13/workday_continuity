# Hosting the relay and installing on devices

The relay is optional. Without it, devices sync directly over Wi-Fi or Bluetooth and nothing else is needed.

**Order of work:** get Flutter running and the Dart tests green first (section 2), then host the relay (section 1) if you want it. The app compiles and runs on macOS; Android and iOS builds have not been tried yet (see `IMPLEMENTATION_STATUS.md`).

## 1. Host the relay (any small Linux server)

You need a server with Node ≥ 22.13 (or Docker), a domain name pointing at it, and ports 80 and 443 open. A 1 GB VPS is plenty.

### Option A: systemd + Caddy

```sh
# on the server
sudo useradd --system --home /var/lib/wc-relay --shell /usr/sbin/nologin wcrelay
sudo mkdir -p /opt/wc-relay && sudo chown $USER /opt/wc-relay
# copy relay_server/ here (without node_modules), then:
cd /opt/wc-relay && npm install && npm run build && npm prune --omit=dev
sudo cp deploy/wc-relay.service /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now wc-relay
# TLS: install Caddy, put deploy/Caddyfile in /etc/caddy/Caddyfile with your domain
sudo systemctl reload caddy
curl https://relay.example.com/v1/health      # {"ok":true,"v":1}
```

### Option B: Docker

```sh
cd relay_server
docker build -t wc-relay .
docker run -d --name wc-relay --restart unless-stopped \
  -p 127.0.0.1:8787:8787 -v wc-relay-data:/data wc-relay
```

Then put Caddy (or nginx) in front for HTTPS as above.

### Enrolling devices

```sh
# systemd install
sudo -u wcrelay node /opt/wc-relay/dist/main.js token create --db /var/lib/wc-relay/relay.db --hours 1 --label "my phone"
# Docker
docker exec wc-relay node dist/main.js token create --db /data/relay.db --hours 1
```

Each token works once and expires. In the app: **Settings → Relay**, enter `https://relay.example.com` and the token, then turn the relay on for a shared workspace and press **Sync via relay**. Devices must also pair directly at least once (QR) so they can exchange the workspace key; the relay never receives it.

Other commands: `device list`, `device revoke <id>`. Back up the database file (`relay.db`) if you want to keep the mailbox; it holds only ciphertext. Losing it loses nothing that the devices themselves do not hold.

Rules of thumb: keep the relay on HTTPS only (the app refuses plain HTTP except on loopback), do not expose port 8787 directly, update Node regularly, and watch disk use (each workspace has a quota).

## 2. Build the app

Prerequisites: Flutter stable (Dart ≥ 3.10), Xcode for macOS/iOS, Android Studio. If you used a sandboxed environment, allow package hosts (pub.dev, storage.googleapis.com, GitHub) first.

```sh
flutter create --platforms=android,ios,macos .
flutter pub get
dart format lib test packages
flutter analyze
flutter test                         # also checks relay_server/vectors/relay_v1.json
```

Fix what the analyzer and tests report **before** building. Then apply `PLATFORM_SETUP.md` (permissions, entitlements, `FlutterFragmentActivity`, Face ID text).

### macOS (Apple Silicon)

```sh
flutter build macos --release
open build/macos/Build/Products/Release/
```

Copy `workday_continuity.app` to Applications. For your own Mac, signing with a free personal team is enough. To give it to others you need a Developer ID and notarisation.

### Android

```sh
flutter build apk --release --split-per-abi          # or: flutter build appbundle
adb install build/app/outputs/flutter-apk/app-arm64-v8a-release.apk
```

Create your own upload key (`keytool -genkey ...`), reference it in `android/key.properties` and keep it out of git. Turn on "Install unknown apps" if you sideload.

### iOS

```sh
flutter build ios --release          # then open ios/Runner.xcworkspace in Xcode
```

In Xcode choose your team, set a bundle id, connect the phone, Product → Run. A free account's builds expire after 7 days; a paid account allows TestFlight or Ad Hoc installs.

### Browser extension

```sh
cd browser_extension && npm install && npm test && npm run build
```

- **Chrome / Edge:** `chrome://extensions` (or `edge://extensions`) → Developer mode → Load unpacked → `dist/chrome`.
- **Firefox:** `about:debugging` → This Firefox → Load Temporary Add-on → `dist/firefox/manifest.json`. For a permanent install, sign it through addons.mozilla.org.
- **Safari:** `xcrun safari-web-extension-converter dist/chrome`, then build in Xcode.

Pair it: in the desktop app **Settings → Browser extension** → switch on, Generate code; enter the code in the extension options.

## 3. Verify before you rely on it

Work through the lists at the end of `PLATFORM_SETUP.md`, plus: two devices syncing directly, the same two through the relay, a device revoked, a database key rotation, restoring a backup on a clean device.
