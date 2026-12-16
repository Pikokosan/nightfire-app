import 'dart:io';

import '../transport/native_usb_transport.dart';

/// The app's own folder called [name], created if needed. Null where the app
/// has nowhere to keep files.
Future<Directory?> appFolder(String name) async {
  final base = Platform.isAndroid
      ? await NativeUsbTransport.filesDir()
      : Platform.isWindows
      ? Platform.environment['APPDATA']
      : null;
  if (base == null) return null;
  return Directory(Platform.isWindows ? '$base/Nightfire/$name' : '$base/$name')
      .create(recursive: true);
}
