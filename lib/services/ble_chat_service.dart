import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:ble_peripheral/ble_peripheral.dart' as bp;
import 'package:flutter/foundation.dart';
import 'package:universal_ble/universal_ble.dart';

import '../core/ble_constants.dart';
import '../core/chat_models.dart';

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
    _pairingCode = _generatePairingCode();
    _setStatus(PairingStatus.waitingForPeer);

    try {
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

      await bp.BlePeripheral.startAdvertising(
        services: [BleConstants.serviceUuid],
        localName: BleConstants.buildLocalName(_pairingCode!),
      );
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

      // Small delay to ensure hardware is ready
      await Future.delayed(const Duration(milliseconds: 500));

      UniversalBle.onScanResult = (BleDevice device) async {
        debugPrint('--- BLE Scan Result ---');
        debugPrint('Device: ${device.name ?? "Unknown"} (${device.deviceId})');
        debugPrint('Services: ${device.services}');
        
        if (_status != PairingStatus.waitingForPeer) {
          debugPrint('Ignored: Status is not waitingForPeer (current: $_status)');
          return;
        }

        final name = device.name;
        // Search for our specific service UUID or name prefix
        final hasMatchingService = device.services.any(
          (s) => s.toLowerCase() == payload.serviceUuid.toLowerCase(),
        );
        final hasMatchingName = name != null && 
            BleConstants.nameMatchesCode(name, payload.pairingCode);

        debugPrint('Match check: Service=$hasMatchingService, Name=$hasMatchingName');

        if (hasMatchingName || hasMatchingService) {
          debugPrint('Match confirmed! Connecting to ${device.deviceId}');
          _scanTimeoutTimer?.cancel();
          await _connectTo(device.deviceId);
        }
      };

      // Filtered scan for better reliability on Android.
      // The OS handles UUID matching even when advertisement packets are fragmented.
      await UniversalBle.startScan(
        scanFilter: ScanFilter(
          withServices: [payload.serviceUuid],
        ),
      );

      // Safety timeout: stop scanning and show error if nothing found after 40s
      _scanTimeoutTimer?.cancel();
      _scanTimeoutTimer = Timer(const Duration(seconds: 40), () {
        if (_status == PairingStatus.waitingForPeer) {
          UniversalBle.stopScan();
          errorMessage = 'Could not find the host device nearby. Ensure the host is still showing the QR code and Bluetooth is on.';
          _setStatus(PairingStatus.error);
        }
      });
    } catch (e) {
      errorMessage = 'Failed to start scanning: $e';
      _setStatus(PairingStatus.error);
    }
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
    _scanSub?.cancel();
    _connectionSub?.cancel();
    _statusController.close();
    _messagesController.close();
    super.dispose();
  }
}
