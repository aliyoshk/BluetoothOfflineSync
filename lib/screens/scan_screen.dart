import 'dart:io';

import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../core/ble_constants.dart';
import '../core/chat_models.dart';
import '../services/ble_chat_service.dart';
import '../services/permissions.dart';
import 'chat_screen.dart';

class ScanScreen extends StatefulWidget {
  const ScanScreen({super.key});

  @override
  State<ScanScreen> createState() => _ScanScreenState();
}

class _ScanScreenState extends State<ScanScreen> with WidgetsBindingObserver {
  final _service = BleChatService();
  final MobileScannerController _cameraController = MobileScannerController();

  bool _permissionGranted = false;
  bool _handledScan = false;
  bool _navigatedToChat = false;
  bool _isChecking = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _service.addListener(_onStatusChanged);
    _requestPermission();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // If user comes back from Settings, re-check permissions automatically
    if (state == AppLifecycleState.resumed) {
      _requestPermission();
    }
  }

  Future<void> _requestPermission() async {
    setState(() => _isChecking = true);
    final granted = await ChatPermissions.ensureForJoining();
    if (mounted) {
      setState(() {
        _permissionGranted = granted;
        _isChecking = false;
      });
    }
  }

  void _onStatusChanged() {
    if (!mounted) return;
    if (_service.status == PairingStatus.connected && !_navigatedToChat) {
      _navigatedToChat = true;
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => ChatScreen(service: _service, role: ChatRole.guest),
        ),
      );
    }
    setState(() {});
  }

  Future<void> _onDetect(BarcodeCapture capture) async {
    if (_handledScan) return;
    final raw = capture.barcodes.isNotEmpty ? capture.barcodes.first.rawValue : null;
    if (raw == null) return;

    final payload = PairingPayload.tryDecode(raw);
    if (payload == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('That QR code isn\'t a valid pairing code.')),
      );
      return;
    }

    _handledScan = true;

    if (!mounted) return;

    // Show confirmation dialog for the amount
    final amount = payload.amount ?? 0.0;
    final confirm = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: const Text('Confirm Transfer'),
        content: Text('Do you want to transfer ₦${amount.toStringAsFixed(2)}?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Confirm'),
          ),
        ],
      ),
    );

    if (confirm == true) {
      // Check location services again right before joining if on Android
      if (Platform.isAndroid && !await ChatPermissions.isLocationServiceEnabled()) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Please enable Location Services (GPS) to find nearby devices.'),
              duration: Duration(seconds: 5),
            ),
          );
          setState(() {
            _handledScan = false;
          });
          _cameraController.start();
          return;
        }
      }
      await _service.startJoining(payload);
    } else {
      setState(() {
        _handledScan = false;
      });
      _cameraController.start();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _service.removeListener(_onStatusChanged);
    _cameraController.dispose();
    if (!_navigatedToChat) {
      _service.endChat();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Scan to join')),
      body: _isChecking
          ? const Center(child: CircularProgressIndicator())
          : !_permissionGranted
              ? _PermissionRequest(onRetry: _requestPermission)
              : Stack(
                  children: [
                    MobileScanner(
                      controller: _cameraController,
                      onDetect: _onDetect,
                    ),
                    if (_handledScan)
                      Positioned.fill(
                        child: Container(
                          color: Theme.of(context).scaffoldBackgroundColor,
                          child: _ConnectingState(
                              service: _service,
                              onRetry: () {
                                _service.endChat(); // Reset service state
                                setState(() => _handledScan = false);
                              }),
                        ),
                      ),
                  ],
                ),
    );
  }
}

class _PermissionRequest extends StatelessWidget {
  final VoidCallback onRetry;
  const _PermissionRequest({required this.onRetry});

  @override
  Widget build(BuildContext context) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.security, size: 64, color: Colors.blueGrey),
            const SizedBox(height: 24),
            const Text(
              'Permissions Required',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 12),
            const Text(
              'Camera and Bluetooth permissions are needed to scan the QR code and connect to your friend.',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 24),
            FilledButton.icon(
              onPressed: onRetry,
              icon: const Icon(Icons.check_circle_outline),
              label: const Text('Grant Permissions'),
            ),
            const SizedBox(height: 12),
            Text(
              'If the prompt doesn\'t appear, you may need to enable them in App Settings.',
              style: Theme.of(context).textTheme.bodySmall,
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }
}

class _ConnectingState extends StatelessWidget {
  final BleChatService service;
  final VoidCallback onRetry;
  const _ConnectingState({required this.service, required this.onRetry});

  @override
  Widget build(BuildContext context) {
    final status = service.status;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (status == PairingStatus.error) ...[
              Icon(Icons.error_outline, size: 48, color: Theme.of(context).colorScheme.error),
              const SizedBox(height: 12),
              Text(service.errorMessage ?? 'Something went wrong.', textAlign: TextAlign.center),
              const SizedBox(height: 16),
              FilledButton(onPressed: onRetry, child: const Text('Scan again')),
            ] else ...[
              const CircularProgressIndicator(),
              const SizedBox(height: 16),
              Text(status == PairingStatus.connecting ? 'Connecting…' : 'Looking for the host device…'),
            ],
          ],
        ),
      ),
    );
  }
}
