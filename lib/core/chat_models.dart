enum ChatRole { host, guest }

enum PairingStatus {
  idle,
  waitingForPeer, // host: advertising / guest: scanning
  connecting,
  connected,
  ended,
  error,
}

class ChatMessage {
  final String text;
  final bool fromMe;
  final DateTime timestamp;

  ChatMessage({required this.text, required this.fromMe, DateTime? timestamp})
      : timestamp = timestamp ?? DateTime.now();
}
