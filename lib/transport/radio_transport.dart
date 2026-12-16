import 'dart:typed_data';

class RadioDevice {
  const RadioDevice(this.id, this.label, {this.isRadio = false});
  final String id;
  final String label;

  /// The board says it is the radio, not a field module or audio box. Always
  /// false where the adapter cannot tell.
  final bool isRadio;
}

abstract interface class RadioTransport {
  Stream<Uint8List> get incoming;
  Future<List<RadioDevice>> devices();
  Future<void> connect(String id);
  Future<void> write(Uint8List bytes);
  Future<void> disconnect();
  Future<void> dispose();
}
