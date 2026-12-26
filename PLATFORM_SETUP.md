# Native platform setup required before device testing

This repository is source-first; generated `android/`, `ios/` and `macos/` Runner projects are not checked in. Generate them after installing Flutter:

```sh
flutter create --platforms=android,ios,macos .
flutter pub get
```

The local `workday_local_storage` plugin now applies Android `allowBackup=false` through its manifest merge and provides an Apple native method that marks the application-support directory excluded from device backup. Verify both behaviours in the final merged Android manifest and on physical Apple devices. These policies are source-added, not yet platform-tested.

## Android

Set the app minimum SDK to **24**. The Bluetooth LE package requires API 24+.

The app manifest needs:

```xml
<uses-permission android:name="android.permission.CAMERA" />

<uses-permission android:name="android.permission.INTERNET" />
<uses-permission android:name="android.permission.ACCESS_NETWORK_STATE" />

<uses-permission android:name="android.permission.BLUETOOTH" android:maxSdkVersion="30" />
<uses-permission android:name="android.permission.BLUETOOTH_ADMIN" android:maxSdkVersion="30" />
<uses-permission android:name="android.permission.ACCESS_FINE_LOCATION" android:maxSdkVersion="30" />
<uses-permission android:name="android.permission.BLUETOOTH_SCAN"
    android:usesPermissionFlags="neverForLocation" />
<uses-permission android:name="android.permission.BLUETOOTH_CONNECT" />
<uses-permission android:name="android.permission.BLUETOOTH_ADVERTISE" />
```

The camera and Bluetooth permissions must also be granted at runtime where required. `workday_local_storage` contributes `<application android:allowBackup="false"/>`; verify the merged manifest has backup disabled. This intentionally prevents Android cloud/device backup from copying the encrypted DB without its device-bound key. It also means the app currently has no built-in database recovery path.

Bluetooth LE must be tested on physical devices; Android emulators are not sufficient. Verify that minSdk, targetSdk and Gradle plugin versions are supported by the selected Flutter stable release.

## iOS

Add to `ios/Runner/Info.plist`:

```xml
<key>NSCameraUsageDescription</key>
<string>Workday Continuity uses the camera to scan a private device-pairing QR code.</string>
<key>NSBluetoothAlwaysUsageDescription</key>
<string>Workday Continuity uses Bluetooth to pair nearby devices and transfer encrypted workspace data.</string>
<key>NSLocalNetworkUsageDescription</key>
<string>Workday Continuity discovers and connects to your other devices on the same local network.</string>
<key>NSBonjourServices</key>
<array>
    <string>_wccsync._tcp</string>
</array>
```

The `workday_local_storage` plugin sets the application-support directory's `isExcludedFromBackup` resource value before opening the database. Verify this value on a physical iOS device and confirm that the plugin is registered in the generated Runner project. If this native call fails, database startup fails rather than silently accepting a cloud-backed directory.

iOS does not expose general-purpose Wi-Fi Direct. The local-network path uses Bonjour and TCP sockets.

## macOS

Add to `macos/Runner/Info.plist`:

```xml
<key>NSCameraUsageDescription</key>
<string>Workday Continuity uses the camera to scan a private device-pairing QR code.</string>
<key>NSBluetoothAlwaysUsageDescription</key>
<string>Workday Continuity uses Bluetooth to pair nearby devices and transfer encrypted workspace data.</string>
<key>NSLocalNetworkUsageDescription</key>
<string>Workday Continuity discovers and connects to your other devices on the same local network.</string>
<key>NSBonjourServices</key>
<array>
    <string>_wccsync._tcp</string>
</array>
```

Enable the camera, Bluetooth and network capabilities in both Debug and Release Runner entitlements:

```xml
<key>com.apple.security.device.camera</key>
<true/>
<key>com.apple.security.device.bluetooth</key>
<true/>
<key>com.apple.security.network.client</key>
<true/>
<key>com.apple.security.network.server</key>
<true/>
```

The exact entitlements and sandbox behaviour must be checked with a signed macOS app. Do not rely only on `flutter run`.

## Transport constraints

- Local Wi-Fi uses Bonjour/mDNS discovery and TCP. It is not Wi-Fi Direct.
- A phone hotspot works only if it allows client-to-client traffic. Some hotspots isolate clients.
- IPv4 addresses are currently used for LAN peer connections. IPv6-only networks are not covered yet.
- BLE uses a custom GATT service and MTU-aware fragmentation. The source currently limits an active host to one BLE central at a time.
- The package reports that the peripheral connection-state stream is Android-only; the current source uses indication subscription changes to clear the active host on Apple platforms. This fallback requires physical testing and must not be assumed reliable until verified.
- Discovery is not authentication. All pairing identities, messages and approvals must pass the signed protocol; never trust a Bluetooth MAC address, Bonjour name or IP address as identity.

## Required native verification

- macOS Apple Silicon: verify SQLCipher is linked, key survives restart, wrong key fails, and database/WAL files are encrypted; verify backup-exclusion attribute, Bonjour discovery, TCP bidirectional frames, Bluetooth central/peripheral modes and signed release entitlements.
- Android physical device: verify Keystore-backed secret persistence, process death, app update, reinstall, merged `allowBackup=false`, SQLCipher reopen, Bluetooth runtime permissions, GATT fragmentation, notification ordering and same-hotspot client reachability.
- iOS physical device: verify Keychain persistence/accessibility, local camera prompt, backup exclusion, SQLCipher reopen, Bluetooth central/peripheral behaviour, Bonjour discovery and local-network prompt.
- Verify background/foreground transitions, Bluetooth radio off/on, interrupted sockets, duplicate frames, MTU variation, phone hotspot client isolation, and simultaneous host/join attempts.
- Never weaken startup to fall back to plaintext SQLite when a native SQLCipher binary fails to load.

## Voice input, files and the browser bridge (added in milestone 2)

### Android (`android/app/src/main/AndroidManifest.xml`)

```xml
<uses-permission android:name="android.permission.RECORD_AUDIO" />
<queries>
    <intent><action android:name="android.speech.RecognitionService" /></intent>
    <intent>
        <action android:name="android.intent.action.VIEW" />
        <data android:scheme="https" />
    </intent>
</queries>
```

On-device dictation needs an offline speech language pack (Settings → System → Languages → Speech, wording varies). Without one the app shows an explanation and does **not** fall back to online recognition unless the user turns that on in Settings.

### iOS and macOS `Info.plist`

```xml
<key>NSMicrophoneUsageDescription</key>
<string>Workday Continuity listens while you dictate a note or task. Recognition runs on this device by default.</string>
<key>NSSpeechRecognitionUsageDescription</key>
<string>Workday Continuity converts your dictation to text, on this device by default.</string>
```

macOS entitlements (Debug and Release), in addition to the ones above:

```xml
<key>com.apple.security.device.audio-input</key>
<true/>
<key>com.apple.security.files.user-selected.read-write</key>
<true/>
```

`files.user-selected.read-write` lets the app attach files and save backups and exports. The browser bridge uses `com.apple.security.network.server`, which is already listed above.

### Verify on devices

- Dictation works in airplane mode on each OS with the default setting, and a clear message appears when no offline language pack is installed.
- Attaching a PDF, a Word file and an Excel file; exporting a decrypted copy; saving and restoring a backup.
- The browser bridge listens only on `127.0.0.1` (check with `lsof -iTCP -sTCP:LISTEN`), is off after a fresh install, and refuses requests from a normal web page.
- After setting a passphrase, the Keychain/Keystore no longer holds a readable database key.

## Biometric unlock and the relay (added in milestone 3)

### Android

`local_auth` needs a `FragmentActivity` and the biometric permission.

`android/app/src/main/AndroidManifest.xml`:

```xml
<uses-permission android:name="android.permission.USE_BIOMETRIC" />
```

`android/app/src/main/kotlin/<your/package>/MainActivity.kt`:

```kotlin
import io.flutter.embedding.android.FlutterFragmentActivity
class MainActivity : FlutterFragmentActivity()
```

The launch theme must be a `Theme.AppCompat`-derived or `Theme.MaterialComponents` theme (Flutter's default `LaunchTheme` parent `@android:style/Theme.Light.NoTitleBar` can crash the biometric dialog; switch to `Theme.AppCompat.DayNight.NoActionBar` in `styles.xml` and `values-night/styles.xml`).

### iOS (`Info.plist`)

```xml
<key>NSFaceIDUsageDescription</key>
<string>Unlock Workday Continuity with Face ID.</string>
```

### macOS

Touch ID works through `local_auth` with no extra Info.plist key. If the relay is used, the sandbox needs the outgoing-connection entitlement (Debug and Release):

```xml
<key>com.apple.security.network.client</key>
<true/>
```

### Verify on devices

- Biometric prompt appears once on the lock screen, cancelling it leaves the passphrase field usable, and a wrong finger never unlocks.
- Enrolling a new fingerprint/face in the OS does not break the app (the stored token is not tied to the enrollment). Decide whether that is acceptable for you; see `SECURITY.md`.
- Rotating the database key, then force-quitting the app during rotation, then reopening: data still opens.
- Relay: enroll with a token, sync two devices through it, revoke one, confirm it can no longer read new data.
