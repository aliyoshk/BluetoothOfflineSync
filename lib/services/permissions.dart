import 'dart:io';
import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:device_info_plus/device_info_plus.dart';

class ChatPermissions {
  static final _deviceInfo = DeviceInfoPlugin();

  static Future<bool> ensureForHosting() async {
    List<Permission> permissions = [];
    if (Platform.isAndroid) {
      final androidInfo = await _deviceInfo.androidInfo;
      if (androidInfo.version.sdkInt >= 31) {
        permissions = [
          Permission.bluetoothAdvertise,
          Permission.bluetoothConnect,
        ];
      } else {
        permissions = [Permission.locationWhenInUse];
      }
    } else if (Platform.isIOS) {
      permissions = [Permission.bluetooth];
    }
    return _request(permissions);
  }

  static Future<bool> ensureForJoining() async {
    List<Permission> permissions = [Permission.camera];
    if (Platform.isAndroid) {
      final androidInfo = await _deviceInfo.androidInfo;
      if (androidInfo.version.sdkInt >= 31) {
        permissions.addAll([
          Permission.bluetoothScan,
          Permission.bluetoothConnect,
        ]);
      } else {
        permissions.add(Permission.locationWhenInUse);
      }
    } else if (Platform.isIOS) {
      permissions.add(Permission.bluetooth);
    }
    return _request(permissions);
  }

  static Future<bool> isLocationServiceEnabled() async {
    if (!Platform.isAndroid) return true;
    return await Permission.location.serviceStatus.isEnabled;
  }

  static Future<bool> _request(List<Permission> permissions) async {
    if (permissions.isEmpty) return true;

    // Check if any are already permanently denied to avoid hanging
    for (var p in permissions) {
      if (await p.isPermanentlyDenied) {
        debugPrint('$p is permanently denied, opening settings');
        await openAppSettings();
        return false;
      }
    }

    // Request all at once
    final statuses = await permissions.request();
    
    bool allGranted = true;
    bool anyPermanentlyDenied = false;
    
    statuses.forEach((p, s) {
      if (!s.isGranted) {
        allGranted = false;
        debugPrint('$p was not granted: $s');
      }
      if (s.isPermanentlyDenied) {
        anyPermanentlyDenied = true;
      }
    });

    if (anyPermanentlyDenied) {
      await openAppSettings();
    }

    return allGranted;
  }
}
