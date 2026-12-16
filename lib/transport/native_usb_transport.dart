import 'dart:async';

import 'package:flutter/services.dart';

import 'radio_transport.dart';

/// The radio's native USB adapter: MainActivity.kt on Android and
/// windows/runner/usb_serial_channel.cpp on Windows serve the same channels.
class NativeUsbTransport implements RadioTransport {
  static const _methods = MethodChannel('com.nightfire/usb');
  static const _events = EventChannel('com.nightfire/usb_rx');
  late final Stream<Uint8List> _incoming = _events
      .receiveBroadcastStream()
      .cast<Uint8List>();

  static StreamController<void>? _attached;

  /// Android only: fires when the radio (not a field module or audio box) is
  /// plugged in while the app is running.
  static Stream<void> get radioAttached {
    final attached = _attached ??= StreamController<void>.broadcast();
    _methods.setMethodCallHandler((call) async {
      if (call.method == 'radioAttached') attached.add(null);
    });
    return attached.stream;
  }

  /// Android only: the app's private storage.
  static Future<String?> filesDir() => _methods.invokeMethod<String>('filesDir');

  /// Android only: asks where to save [text], then writes it there. False if
  /// the user cancelled.
  static Future<bool> saveText(String name, String text) async =>
      await _methods.invokeMethod<bool>('saveText', {
        'name': name,
        'text': text,
      }) ??
      false;

  /// Android only: asks for a script and copies it to a file of our own, to
  /// be deleted once read. Null if the user cancelled.
  static Future<({String path, String name})?> openScript() async {
    final file = await _methods.invokeMapMethod<String, String>('openScript');
    return file == null ? null : (path: file['path']!, name: file['name']!);
  }

  /// Android only: stops the screen timing out while the app is in front.
  static Future<void> keepScreenOn(bool on) =>
      _methods.invokeMethod<void>('keepScreenOn', on);

  @override
  Stream<Uint8List> get incoming => _incoming;

  @override
  Future<List<RadioDevice>> devices() async {
    final devices = await _methods.invokeListMethod<dynamic>('devices') ?? [];
    return devices
        .map(
          (device) =>
              RadioDevice(
                device['id'] as String,
                device['label'] as String,
                isRadio: device['radio'] == true,
              ),
        )
        .toList();
  }

  @override
  Future<void> connect(String id) => _methods.invokeMethod<void>('connect', id);

  @override
  Future<void> write(Uint8List bytes) =>
      _methods.invokeMethod<void>('write', bytes);

  @override
  Future<void> disconnect() => _methods.invokeMethod<void>('disconnect');

  @override
  Future<void> dispose() => disconnect();
}
