import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:ble_peripheral/ble_peripheral.dart' as bp;
import 'package:flutter/foundation.dart';
import 'package:universal_ble/universal_ble.dart';

import '../core/ble_constants.dart';
import '../core/chat_models.dart';
import 'permissions.dart';

/// Single service that drives BOTH sides of the pairing:
/// - [startHosting]: advertise + run a tiny GATT server (peripheral role)
///   using the `ble_peripheral` package.
/// - [startJoining]: BLE-scan for the matching advertiser + connect
///   (central role) using the `universal_ble` package.
///
/// The two packages neatly cover the two BLE roles:
///   • ble_peripheral  → GATT server + advertising (host side)
///   • universal_ble   → central scan / connect / write / notify (guest side)
class BleChatService extends ChangeNotifier {
  ChatRole? _role;
  String? _pairingCode;
  String? _peerDeviceId;

  PairingStatus _status = PairingStatus.idle;
  PairingStatus get status => _status;

  String? get pairingCode => _pairingCode;

  final List<ChatMessage> _messages = [];
  List<ChatMessage> get messages => List.unmodifiable(_messages);

  String? errorMessage;

  final _statusController = StreamController<PairingStatus>.broadcast();
  Stream<PairingStatus> get statusStream => _statusController.stream;

  final _messagesController = StreamController<ChatMessage>.broadcast();
  Stream<ChatMessage> get messagesStream => _messagesController.stream;

  StreamSubscription? _scanSub;
  StreamSubscription? _connectionSub;
  Timer? _scanTimeoutTimer;
  Timer? _advertisingConfirmTimer;
  int _scanAttempts = 0;
  static const int _maxScanAttempts = 3;
  static const Duration _perScanDuration = Duration(seconds: 20);

  // How long we give the OS to confirm advertising actually started before
  // we treat it as a silent failure. See _startHostAdvertising for why this
  // matters — startAdvertising() resolving is NOT the same as the radio
  // actually being on air.
  static const Duration _advertisingConfirmTimeout = Duration(seconds: 5);
  bool _advertisingConfirmed = false;

  void _setStatus(PairingStatus s) {
    _status = s;
    _statusController.add(s);
    notifyListeners();
  }

  void _addMessage(ChatMessage m) {
    _messages.add(m);
    _messagesController.add(m);
    notifyListeners();
  }

  String _generatePairingCode() {
    final rnd = Random();
    return List.generate(6, (_) => rnd.nextInt(10)).join();
  }

  // ---------------------------------------------------------------------
  // HOST (peripheral) ROLE  — uses `ble_peripheral`
  // ---------------------------------------------------------------------

  Future<String> startHosting() async {
    _role = ChatRole.host;
    errorMessage = null;
    _advertisingConfirmed = false;
    _pairingCode = _generatePairingCode();
    _setStatus(PairingStatus.waitingForPeer);

    try {
      // Check if location services are enabled on Android (often required for BLE)
      if (Platform.isAndroid && !await ChatPermissions.isLocationServiceEnabled()) {
        errorMessage = 'Location Services (GPS) must be enabled for Bluetooth advertising to work reliably on some Android devices.';
        _setStatus(PairingStatus.error);
        return '';
      }

      // Defensive cleanup — stop any previous advertising session that wasn't
      // torn down cleanly (e.g. app was killed mid-session).
      try {
        await bp.BlePeripheral.stopAdvertising();
        await bp.BlePeripheral.clearServices();
      } catch (_) {}

      AvailabilityState state = await UniversalBle.getBluetoothAvailabilityState();
      if (state != AvailabilityState.poweredOn) {
        // This triggers the native system dialog on Android
        await UniversalBle.enableBluetooth();

        // Wait for the state to become poweredOn (up to 10 seconds)
        bool isReady = false;
        for (int i = 0; i < 20; i++) {
          await Future.delayed(const Duration(milliseconds: 500));
          state = await UniversalBle.getBluetoothAvailabilityState();
          if (state == AvailabilityState.poweredOn) {
            isReady = true;
            break;
          }
        }

        if (!isReady) {
          errorMessage = 'Bluetooth is required to start hosting. Please enable it.';
          _setStatus(PairingStatus.error);
          return '';
        }
      }

      await bp.BlePeripheral.initialize();

      // --- FIX: listen for the advertising status callback -----------------
      // `startAdvertising()` resolving successfully only means the *request*
      // was handed to the OS — it does NOT mean the radio is actually
      // broadcasting. Some Android BLE stacks silently drop or truncate the
      // advertisement (e.g. if the packet is too close to the 31-byte legacy
      // limit, or the chipset/firmware rejects it) with no Dart-visible
      // exception. This callback is the only reliable signal of real success
      // or failure, so we surface it directly as a user-facing error instead
      // of letting the guest spin for 60s and report a misleading
      // "couldn't find host" message.
      bp.BlePeripheral.setAdvertisingStatusUpdateCallback(
              (bool advertising, String? error) {
            debugPrint('ADVERTISING STATUS: advertising=$advertising error=$error');
            _advertisingConfirmTimer?.cancel();
            if (advertising) {
              _advertisingConfirmed = true;
            } else {
              _advertisingConfirmed = false;
              errorMessage = error != null
                  ? 'Failed to start advertising: $error'
                  : 'This device could not start Bluetooth advertising. It may not support peripheral/BLE-host mode.';
              _setStatus(PairingStatus.error);
            }
          });

      // Wire up write callback: fires whenever a connected central writes to
      // the MESSAGE characteristic.
      bp.BlePeripheral.setWriteRequestCallback(
              (String deviceId, String characteristicId, int offset, Uint8List? value) {
            if (characteristicId.toLowerCase() ==
                BleConstants.messageCharUuid.toLowerCase() &&
                value != null) {
              _peerDeviceId = deviceId;
              final text = utf8.decode(value);
              _addMessage(ChatMessage(text: text, fromMe: false));
              if (_status != PairingStatus.connected) {
                _setStatus(PairingStatus.connected);
              }
            }
            return bp.WriteRequestResult(value: value);
          });

      // Wire up connection state callback (Android) to detect disconnects.
      bp.BlePeripheral.setConnectionStateChangeCallback(
              (String deviceId, bool connected) {
            if (!connected && _status == PairingStatus.connected) {
              _setStatus(PairingStatus.ended);
            }
          });

      await bp.BlePeripheral.addService(
        bp.BleService(
          uuid: BleConstants.serviceUuid,
          primary: true,
          characteristics: [
            bp.BleCharacteristic(
              uuid: BleConstants.messageCharUuid,
              properties: [
                bp.CharacteristicProperties.write.index,
                bp.CharacteristicProperties.writeWithoutResponse.index,
              ],
              permissions: [bp.AttributePermissions.writeable.index],
            ),
            bp.BleCharacteristic(
              uuid: BleConstants.replyCharUuid,
              properties: [
                bp.CharacteristicProperties.read.index,
                bp.CharacteristicProperties.notify.index,
              ],
              permissions: [bp.AttributePermissions.readable.index],
              descriptors: [
                // Client Characteristic Configuration Descriptor — required
                // for notify to work on most platforms.
                bp.BleDescriptor(
                  uuid: '00002902-0000-1000-8000-00805f9b34fb',
                ),
              ],
            ),
          ],
        ),
      );

      // --- FIX: advertise WITHOUT the local name ----------------------------
      // The old packet was: Flags (3B) + Complete 128-bit Service UUID (18B)
      // + Complete Local Name "PXxxxxxx" (10B) = 31B, exactly at the legacy
      // advertising limit with zero margin. Several Android BLE stacks
      // (notably some Samsung/Xiaomi firmwares) will silently truncate or
      // reject a packet that tight instead of throwing an error, meaning the
      // service UUID — the thing the guest's ScanFilter actually matches on
      // — might never go out over the air.
      //
      // We don't need the local name for matching: the guest already learns
      // the pairing code from the QR payload, and the service UUID alone is
      // enough to find the host via ScanFilter. Dropping it frees ~10 bytes
      // and removes this failure mode entirely.
      await bp.BlePeripheral.startAdvertising(
        services: [BleConstants.serviceUuid],
      );

      // Give the OS a few seconds to confirm; if we hear nothing at all
      // (some platforms only fire the callback on failure), assume success
      // rather than blocking the host UI indefinitely.
      _advertisingConfirmTimer = Timer(_advertisingConfirmTimeout, () {
        if (!_advertisingConfirmed && _status == PairingStatus.waitingForPeer) {
          debugPrint(
              'No advertising-status callback received within timeout; proceeding optimistically.');
        }
      });
    } catch (e) {
      errorMessage = 'Failed to start hosting: $e';
      _setStatus(PairingStatus.error);
    }

    return _pairingCode!;
  }

  /// Host -> guest reply. Sends via GATT notify to the connected central.
  Future<void> hostSendReply(String text) async {
    try {
      await bp.BlePeripheral.updateCharacteristic(
        characteristicId: BleConstants.replyCharUuid,
        value: Uint8List.fromList(utf8.encode(text)),
        deviceId: _peerDeviceId,
      );
      _addMessage(ChatMessage(text: text, fromMe: true));
    } catch (e) {
      errorMessage = 'Failed to send reply: $e';
      notifyListeners();
    }
  }

  // ---------------------------------------------------------------------
  // GUEST (central) ROLE  — uses `universal_ble`
  // ---------------------------------------------------------------------

  Future<void> startJoining(PairingPayload payload) async {
    _role = ChatRole.guest;
    _pairingCode = payload.pairingCode;
    errorMessage = null;
    _scanAttempts = 0;
    _setStatus(PairingStatus.waitingForPeer);

    try {
      // Ensure any previous scan is stopped
      try {
        await UniversalBle.stopScan();
      } catch (_) {}

      AvailabilityState state = await UniversalBle.getBluetoothAvailabilityState();
      if (state != AvailabilityState.poweredOn) {
        await UniversalBle.enableBluetooth();

        // Wait for the state to become poweredOn
        bool isReady = false;
        for (int i = 0; i < 20; i++) {
          await Future.delayed(const Duration(milliseconds: 500));
          state = await UniversalBle.getBluetoothAvailabilityState();
          if (state == AvailabilityState.poweredOn) {
            isReady = true;
            break;
          }
        }

        if (!isReady) {
          errorMessage = 'Bluetooth is off. Turn it on and try again.';
          _setStatus(PairingStatus.error);
          return;
        }
      }

      // Check if location services are enabled on Android
      if (Platform.isAndroid && !await ChatPermissions.isLocationServiceEnabled()) {
        errorMessage = 'Location Services (GPS) must be enabled for Bluetooth scanning to work on this device.';
        _setStatus(PairingStatus.error);
        return;
      }

      // Small delay to ensure hardware is ready
      await Future.delayed(const Duration(milliseconds: 500));

      await _startBleScan(payload);
    } catch (e) {
      errorMessage = 'Failed to start scanning: $e';
      _setStatus(PairingStatus.error);
    }
  }

  /// Starts a BLE scan for the host device identified by [payload].
  ///
  /// Uses a service-UUID filter so that the underlying BLE stack (both Android
  /// BluetoothLeScanner and iOS CoreBluetooth) returns only devices that are
  /// actively advertising our custom service UUID.  This is far more reliable
  /// than scanning without a filter and trying to match on name/services after
  /// the fact, because:
  ///   • Android often returns empty `services` and null `name` in unfiltered
  ///     scan results (the data lives in the scan-response packet which many
  ///     phones omit without an explicit filter).
  ///   • iOS CoreBluetooth's `scanForPeripherals(withServices:)` works best
  ///     when the UUID is explicitly passed.
  ///
  /// We also keep the name-based fallback for devices that advertise the UUID
  /// only in the scan-response (e.g. some older Android peripherals). Note
  /// that since the host no longer advertises a local name (see
  /// startHosting), this fallback will rarely trigger in practice — matching
  /// is effectively service-UUID-only now, which is fine since the UUID is
  /// unique to this app.
  ///
  /// If no match is found within [_perScanDuration], the scan is restarted
  /// automatically up to [_maxScanAttempts] times before giving up.
  Future<void> _startBleScan(PairingPayload payload) async {
    // Stop any ongoing scan before (re)starting.
    try {
      await UniversalBle.stopScan();
    } catch (_) {}
    await Future.delayed(const Duration(milliseconds: 300));

    if (_status != PairingStatus.waitingForPeer) return;

    debugPrint('BLE scan attempt ${_scanAttempts + 1} of $_maxScanAttempts...');

    // Guard flag: prevents duplicate _connectTo calls if two scan results
    // arrive in the same event loop turn before the status is updated.
    bool connecting = false;

    UniversalBle.onScanResult = (BleDevice device) async {
      final name = device.name;
      final deviceId = device.deviceId;

      debugPrint(
          'BLE Scan Result: ID=$deviceId, Name=${name ?? "Unknown"}, Services=${device.services}');

      if (_status != PairingStatus.waitingForPeer || connecting) return;

      // Clean UUIDs for robust comparison (remove dashes and lowercase)
      String clean(String uuid) => uuid.replaceAll('-', '').toLowerCase();
      final targetService = clean(payload.serviceUuid);

      // Primary match: service UUID (reliable when ScanFilter is active)
      final hasMatchingService =
      device.services.any((s) => clean(s) == targetService);

      // Fallback match: advertised local name (e.g. "PXC-482913")
      final hasMatchingName =
          name != null && BleConstants.nameMatchesCode(name, payload.pairingCode);

      if (hasMatchingName || hasMatchingService) {
        connecting = true;
        debugPrint('>>> MATCH FOUND! Connecting to $deviceId (Name: $name)');
        _scanTimeoutTimer?.cancel();

        // Stop scanning before connecting to free up the BLE radio.
        try {
          await UniversalBle.stopScan();
        } catch (e) {
          debugPrint('Error stopping scan: $e');
        }

        await _connectTo(deviceId);
      }
    };

    // Use a service-UUID scan filter.  This is the key fix: on Android the
    // BluetoothLeScanner only populates ScanResult.getServiceUuids() when a
    // matching filter is active; without it, device.services is always empty
    // and device.name is often null.
    await UniversalBle.startScan(
      scanFilter: ScanFilter(withServices: [BleConstants.serviceUuid]),
    );

    // Per-attempt timeout.  If no match is found, restart the scan or give up.
    _scanTimeoutTimer?.cancel();
    _scanTimeoutTimer = Timer(_perScanDuration, () async {
      if (_status != PairingStatus.waitingForPeer) return;

      _scanAttempts++;
      if (_scanAttempts < _maxScanAttempts) {
        debugPrint(
            'Scan attempt $_scanAttempts timed out. Restarting scan...');
        // Brief pause then retry — some Android radios need a moment to reset.
        try {
          await UniversalBle.stopScan();
        } catch (_) {}
        await Future.delayed(const Duration(milliseconds: 1000));
        if (_status == PairingStatus.waitingForPeer) {
          await _startBleScan(payload);
        }
      } else {
        try {
          UniversalBle.stopScan();
        } catch (_) {}
        errorMessage =
        'Could not find the host device nearby. Ensure the host is still showing the QR code and Bluetooth is on.';
        _setStatus(PairingStatus.error);
      }
    });
  }

  Future<void> _connectTo(String deviceId) async {
    await UniversalBle.stopScan();
    _setStatus(PairingStatus.connecting);
    _peerDeviceId = deviceId;

    try {
      UniversalBle.onConnectionChange =
          (String id, bool isConnected, String? error) {
        if (id != deviceId) return;
        if (isConnected) {
          _onConnected(deviceId);
        } else if (_status != PairingStatus.ended) {
          _setStatus(PairingStatus.ended);
        }
      };

      await UniversalBle.connect(deviceId);
    } catch (e) {
      errorMessage = 'Failed to connect: $e';
      _setStatus(PairingStatus.error);
    }
  }

  Future<void> _onConnected(String deviceId) async {
    try {
      await UniversalBle.discoverServices(deviceId);

      await UniversalBle.subscribeNotifications(
        deviceId,
        BleConstants.serviceUuid,
        BleConstants.replyCharUuid,
      );

      UniversalBle.onValueChange =
          (String id, String characteristicId, Uint8List value) {
        if (id != deviceId) return;
        if (characteristicId.toLowerCase() ==
            BleConstants.replyCharUuid.toLowerCase()) {
          _addMessage(ChatMessage(text: utf8.decode(value), fromMe: false));
        }
      };

      _setStatus(PairingStatus.connected);
    } catch (e) {
      errorMessage = 'Failed while setting up chat channel: $e';
      _setStatus(PairingStatus.error);
    }
  }

  Future<void> guestSendMessage(String text) async {
    if (_peerDeviceId == null) return;
    try {
      await UniversalBle.write(
        _peerDeviceId!,
        BleConstants.serviceUuid,
        BleConstants.messageCharUuid,
        Uint8List.fromList(utf8.encode(text)),
        withoutResponse: false,
      );
      _addMessage(ChatMessage(text: text, fromMe: true));
    } catch (e) {
      errorMessage = 'Failed to send message: $e';
      notifyListeners();
    }
  }

  // ---------------------------------------------------------------------
  // TEARDOWN
  // ---------------------------------------------------------------------

  /// Ends the chat and releases all BLE resources, regardless of role.
  Future<void> endChat() async {
    _scanTimeoutTimer?.cancel();
    _scanTimeoutTimer = null;
    _advertisingConfirmTimer?.cancel();
    _advertisingConfirmTimer = null;
    try {
      if (_role == ChatRole.host) {
        await bp.BlePeripheral.stopAdvertising();
        await bp.BlePeripheral.clearServices();
      } else if (_role == ChatRole.guest) {
        await UniversalBle.stopScan();
        if (_peerDeviceId != null) {
          await UniversalBle.disconnect(_peerDeviceId!);
        }
      }
    } catch (_) {
    } finally {
      _peerDeviceId = null;
      _setStatus(PairingStatus.ended);
    }
  }

  @override
  void dispose() {
    _scanTimeoutTimer?.cancel();
    _advertisingConfirmTimer?.cancel();
    _scanSub?.cancel();
    _connectionSub?.cancel();
    _statusController.close();
    _messagesController.close();
    super.dispose();
  }
}