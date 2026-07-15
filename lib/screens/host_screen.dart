import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../core/ble_constants.dart';
import '../core/chat_models.dart';
import '../services/ble_chat_service.dart';
import '../services/permissions.dart';
import 'chat_screen.dart';

class HostScreen extends StatefulWidget {
  const HostScreen({super.key});

  @override
  State<HostScreen> createState() => _HostScreenState();
}

class _HostScreenState extends State<HostScreen> with WidgetsBindingObserver {
  final _service = BleChatService();
  final _amountController = TextEditingController();
  String? _qrData;
  bool _navigatedToChat = false;
  bool _isStarting = false;
  bool _showAmountInput = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _service.addListener(_onStatusChanged);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Automatically retry when user returns to app (e.g. after enabling Bluetooth)
    if (state == AppLifecycleState.resumed && _qrData == null && !_isStarting && !_showAmountInput) {
      // We only auto-begin if we haven't reached the amount input yet
      // But actually, we should probably just let the user click "Generate"
    }
  }

  Future<void> _handleStartClick() async {
    if (_isStarting) return;
    setState(() => _isStarting = true);

    final granted = await ChatPermissions.ensureForHosting();
    if (!granted) {
      setState(() => _isStarting = false);
      return;
    }

    // Checking if Bluetooth is on will happen inside startHosting, 
    // but we can check early to show the prompt.
    setState(() {
      _isStarting = false;
      _showAmountInput = true;
    });
  }

  Future<void> _generateQR() async {
    final amount = double.tryParse(_amountController.text) ?? 0.0;
    setState(() => _isStarting = true);

    try {
      final code = await _service.startHosting();
      if (code.isNotEmpty && mounted) {
        setState(() {
          _qrData = PairingPayload(pairingCode: code, amount: amount).encode();
          _showAmountInput = false;
          _isStarting = false;
        });
      } else {
        setState(() => _isStarting = false);
      }
    } catch (e) {
      if (mounted) setState(() => _isStarting = false);
    }
  }

  void _onStatusChanged() {
    if (!mounted) return;
    if (_service.status == PairingStatus.connected && !_navigatedToChat) {
      _navigatedToChat = true;
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) =>
              ChatScreen(service: _service, role: ChatRole.host),
        ),
      );
    }
    setState(() {});
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _service.removeListener(_onStatusChanged);
    if (!_navigatedToChat) {
      _service.endChat();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Start a chat')),
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_service.errorMessage != null) ...[
                Icon(Icons.error_outline,
                    size: 48, color: Theme.of(context).colorScheme.error),
                const SizedBox(height: 12),
                Text(_service.errorMessage!, textAlign: TextAlign.center),
                const SizedBox(height: 16),
                FilledButton(
                  onPressed: _isStarting ? null : _handleStartClick,
                  child: Text(_isStarting ? 'Checking...' : 'Try again'),
                ),
              ] else if (_showAmountInput) ...[
                const Text('Enter amount to transfer',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                const SizedBox(height: 16),
                TextField(
                  controller: _amountController,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: 'Amount',
                    prefixText: '₦ ',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 24),
                FilledButton(
                  onPressed: _isStarting ? null : _generateQR,
                  child: _isStarting
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: Colors.white),
                        )
                      : const Text('Generate QR Code'),
                ),
              ] else if (_qrData == null) ...[
                const Icon(Icons.qr_code_2, size: 80, color: Colors.blue),
                const SizedBox(height: 24),
                const Text('Ready to host a chat session',
                    textAlign: TextAlign.center),
                const SizedBox(height: 24),
                FilledButton(
                  onPressed: _isStarting ? null : _handleStartClick,
                  child: Text(_isStarting ? 'Checking...' : 'Start Hosting'),
                ),
              ] else ...[
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: QrImageView(
                    data: _qrData!,
                    size: 220,
                    version: QrVersions.auto,
                  ),
                ),
                const SizedBox(height: 20),
                const Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    SizedBox(width: 10),
                    Text('Waiting for the other device to scan…'),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  'Pairing code: ${_service.pairingCode}',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
