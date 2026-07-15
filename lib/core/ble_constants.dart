/// Shared BLE identifiers and QR payload encoding for the proximity chat.
///
/// Design:
/// - The HOST device becomes a BLE peripheral: it advertises a fixed custom
///   service UUID plus a short local-name suffix containing a random
///   6-digit pairing code, and runs a tiny 2-characteristic GATT server.
/// - The QR code encodes that same pairing code (+ service UUID, as a
///   sanity check) so the GUEST device knows exactly which advertiser to
///   connect to, even if several people nearby are using the app at once.
/// - MESSAGE_CHAR: guest -> host (write)
/// - REPLY_CHAR:   host -> guest (notify)
library ble_constants;

class BleConstants {
  BleConstants._();

  /// Custom 128-bit service UUID for this app. Generate your own for a real
  /// product (e.g. `uuid.v4()` once, then hard-code it).
  static const String serviceUuid = 'b6f4a900-9a1e-4a3f-8e2a-6f1c2d4e5a10';

  static const String messageCharUuid = 'b6f4a901-9a1e-4a3f-8e2a-6f1c2d4e5a10';
  static const String replyCharUuid = 'b6f4a902-9a1e-4a3f-8e2a-6f1c2d4e5a10';

  /// Prefix used in the BLE advertised local name, e.g. "P123456".
  /// Kept to 1 char to ensure the name + 128-bit UUID fit within the
  /// 31-byte limit of a standard BLE advertisement packet.
  static const String localNamePrefix = 'P';

  static String buildLocalName(String pairingCode) =>
      '$localNamePrefix$pairingCode';

  static bool nameMatchesCode(String? localName, String pairingCode) {
    if (localName == null) return false;
    // Case-insensitive match for the pairing code within the name.
    // This is more robust than looking for the full prefix+code.
    return localName.toLowerCase().contains(pairingCode.toLowerCase());
  }
}

/// The payload we serialize into the QR code. Deliberately tiny — this is
/// meant to travel through a camera scan, not carry the message itself.
class PairingPayload {
  final String pairingCode;
  final String serviceUuid;
  final double? amount;

  const PairingPayload({
    required this.pairingCode,
    this.serviceUuid = BleConstants.serviceUuid,
    this.amount,
  });

  /// Compact, delimiter-based encoding instead of JSON to keep the QR code
  /// small and fast to scan at close range.
  /// Format: PXCHAT|<pairingCode>|<serviceUuid>|<amount>
  String encode() => 'PXCHAT|$pairingCode|$serviceUuid|${amount ?? 0.0}';

  static PairingPayload? tryDecode(String raw) {
    final parts = raw.split('|');
    if (parts.length < 3 || parts[0] != 'PXCHAT') return null;
    final code = parts[1];
    final svc = parts[2];
    if (code.length != 6 || svc != BleConstants.serviceUuid) return null;
    
    double? amount;
    if (parts.length >= 4) {
      amount = double.tryParse(parts[3]);
    }
    
    return PairingPayload(
      pairingCode: code,
      serviceUuid: svc,
      amount: amount,
    );
  }
}
