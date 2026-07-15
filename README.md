# Proximity Chat (BLE) — sample

QR-initiated, close-proximity chat over Bluetooth Low Energy. One device
generates a QR code (host / BLE peripheral), the other scans it (guest / BLE
central), they exchange messages directly over BLE, then either side can end
the chat and tear the connection down. No WiFi hotspot, no internet, no
account.

## Why BLE-only

WiFi-hotspot creation is Android-only (`WifiManager.LocalOnlyHotspot`) — iOS
has no API for an app to host a hotspot. BLE central *and* peripheral roles
work on both Android and iOS, so it's the only approach that behaves
identically cross-platform. See the in-app flow: host = BLE peripheral +
GATT server, guest = BLE central.

## Getting it running

This is source files only (no `flutter create` scaffolding, since that
needs the Flutter SDK/network access this sandbox doesn't have). To turn it
into a runnable project:

```bash
flutter create --org com.yourcompany proximity_chat_ble
# then copy pubspec.yaml and lib/ from this folder into the generated
# project, overwriting the defaults
cd proximity_chat_ble
flutter pub get
```

## Required manifest / plist additions

**`android/app/src/main/AndroidManifest.xml`** — inside `<manifest>`, above
`<application>`:

```xml
<uses-permission android:name="android.permission.BLUETOOTH_SCAN"
    android:usesPermissionFlags="neverForLocation" />
<uses-permission android:name="android.permission.BLUETOOTH_ADVERTISE" />
<uses-permission android:name="android.permission.BLUETOOTH_CONNECT" />
<uses-permission android:name="android.permission.ACCESS_FINE_LOCATION"
    android:maxSdkVersion="30" />
<uses-permission android:name="android.permission.CAMERA" />

<uses-feature android:name="android.hardware.bluetooth_le" android:required="true" />
```

Note: if you drop `neverForLocation` on `BLUETOOTH_SCAN`, Android treats the
scan as potentially location-derived and will also require the location
permission at runtime even on Android 12+. Since this app filters by service
UUID and doesn't need location, `neverForLocation` is the right call — just
keep the `ACCESS_FINE_LOCATION` fallback for devices below Android 12.

**`ios/Runner/Info.plist`** — inside the outer `<dict>`:

```xml
<key>NSBluetoothAlwaysUsageDescription</key>
<string>Used to discover and connect to a nearby device to chat.</string>
<key>NSBluetoothPeripheralUsageDescription</key>
<string>Used to advertise this device so a nearby phone can connect and chat.</string>
<key>NSCameraUsageDescription</key>
<string>Used to scan the pairing QR code.</string>
```

## How the pairing works

1. Host taps **Generate QR** → app picks a random 6-digit pairing code,
   starts advertising a custom BLE service UUID with local name
   `PXC-<code>`, and stands up a 2-characteristic GATT server
   (`lib/services/ble_chat_service.dart`).
2. Guest taps **Scan QR** → decodes `PXCHAT|<code>|<serviceUuid>`
   (`lib/core/ble_constants.dart`), BLE-scans filtered to that service UUID,
   and connects to the advertiser whose local name matches the code. This
   stops a stranger's device with the same app open nearby from being
   connected to by accident.
3. Guest writes to the `MESSAGE` characteristic → host receives via
   `onValueChange`. Host replies by updating the `REPLY` characteristic →
   guest receives via a `notify` subscription.
4. Either side taps the disconnect icon → `endChat()` stops
   advertising/scanning and disconnects.

## Known thing to double-check after `flutter pub get`

`universal_ble`'s exact method name for "peripheral pushes a value to a
subscribed central" has varied slightly across versions
(`UniversalBlePeripheral.notify(...)` vs `updateCharacteristic(...)` in
related packages). It's called out with a `// TODO` at
`hostSendReply()` in `ble_chat_service.dart` — check the version that
`pub get` resolves (its `example/lib/peripheral/` folder) and adjust that
one call if needed. Everything else in the app talks only to
`BleChatService`, so a mismatch there is a one-line fix, not a rewrite.

## Known BLE limitations to design around

- **Message size**: BLE MTU is small (~20–500 bytes after negotiation).
  Fine for "quick message" text; if you later want longer messages or
  attachments, add chunking.
- **iOS background advertising**: keep pairing in the foreground — iOS
  restricts custom-service BLE advertising once backgrounded.
- **One guest at a time** in this sample (`_peerDeviceId` holds a single
  connection) — matches the "close proximity, one-off chat" brief. Extending
  to multiple simultaneous guests just means keying messages/replies by
  `deviceId` instead of a single field.

## Next step

Once you've confirmed this flow works end-to-end on a real Android + iOS
device pair, this is a good point to lock the screen states (QR/host,
scanning/guest, chat, connecting, error) for the Figma pass — the four
screens in `lib/screens/` map 1:1 to what's worth designing.
