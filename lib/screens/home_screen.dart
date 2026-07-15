import 'package:flutter/material.dart';

import 'host_screen.dart';
import 'scan_screen.dart';

class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Proximity Chat (BLE)')),
      body: Padding(
        padding: const EdgeInsets.all(24),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.bluetooth_connected, size: 64),
              const SizedBox(height: 12),
              const Text(
                'Chat with someone nearby — no internet, no phone number.\n'
                'One of you generates a QR code, the other scans it.',
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 32),
              FilledButton.icon(
                icon: const Icon(Icons.qr_code_2),
                label: const Text('Generate QR (start chat)'),
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const HostScreen()),
                ),
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                icon: const Icon(Icons.qr_code_scanner),
                label: const Text('Scan QR (join chat)'),
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const ScanScreen()),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
