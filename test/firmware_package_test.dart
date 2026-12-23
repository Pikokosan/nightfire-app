import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nightfire_controller/scripts/show_package.dart' show Crc32;
import 'package:nightfire_controller/usb_install/board_firmware.dart';
import 'package:nightfire_controller/usb_install/firmware_package.dart';

/// A zip with [files] stored as they are.
List<int> zip(Map<String, List<int>> files) {
  final out = BytesBuilder(), list = BytesBuilder();
  List<int> u16(int v) => [v & 255, v >> 8 & 255];
  List<int> u32(int v) => [...u16(v), ...u16(v >> 16)];
  files.forEach((name, bytes) {
    final at = out.length;
    final about = [
      ...u16(20), ...u16(0), ...u16(0), ...u32(0), //
      ...u32((Crc32()..add(bytes)).value),
      ...u32(bytes.length), ...u32(bytes.length),
      ...u16(name.length), ...u16(0),
    ];
    out.add([...u32(0x04034b50), ...about, ...utf8.encode(name), ...bytes]);
    list.add([
      ...u32(0x02014b50), ...u16(20), ...about, ...u16(0), ...u16(0), //
      ...u16(0), ...u32(0), ...u32(at), ...utf8.encode(name),
    ]);
  });
  final at = out.length;
  return [
    ...out.toBytes(), ...list.toBytes(), //
    ...u32(0x06054b50), ...u32(0),
    ...u16(files.length), ...u16(files.length),
    ...u32(list.length), ...u32(at), ...u16(0),
  ];
}

List<int> package(
  Map<String, (String, Map<String, List<int>>)> boards, {
  int format = 1,
  String kind = 'firmware',
}) => zip({
  'package.json': utf8.encode(
    jsonEncode({
      'nightfire': kind,
      'format': format,
      'name': 'Test',
      'boards': {
        for (final MapEntry(:key, :value) in boards.entries)
          key: {'version': value.$1, 'files': value.$2.keys.toList()},
      },
    }),
  ),
  for (final MapEntry(:key, :value) in boards.entries)
    for (final file in value.$2.entries) '$key/${file.key}': file.value,
});

void main() {
  test('the firmware repo\'s package is read, whole', () {
    final read = FirmwarePackage.read(
      File('test/packages/firmware.nfw').readAsBytesSync(),
    );
    expect(read.name, 'Test firmware');
    expect(read.boards.map((kind, board) => MapEntry(kind, board.version)), {
      BoardKind.radioBridge: 'usb-master-0.4.9',
      BoardKind.fieldModule: '0.3.1',
      BoardKind.audioBox: '0.2.6',
    });
    expect(
      utf8.decode(
        read.boards[BoardKind.fieldModule]!.files['field_main.mpy']!,
      ),
      '0.3.1',
    );
    expect(
      utf8.decode(read.boards[BoardKind.audioBox]!.files['mesh.mpy']!),
      'mesh' * 30,
    );
  });

  test('the audio box firmware may be one file, if it is all of it', () {
    final read = FirmwarePackage.read(
      File('test/packages/firmware_2.nfw').readAsBytesSync(),
    );
    final audio = read.boards[BoardKind.audioBox]!;
    expect(audio.version, '0.2.7');
    expect(audio.files.keys, ['audio_main.mpy']);
  });

  test('a package may hold only some boards, or ones not known here', () {
    final read = FirmwarePackage.read(
      package({
        'field': ('0.4.0', {'field_main.mpy': [1]}),
        'lights': ('1', {'x.bin': [1]}),
      }),
    );
    expect(read.boards.keys, [BoardKind.fieldModule]);
  });

  test('what isn\'t a good package is refused, saying why', () {
    void refused(List<int> bytes, String why) => expect(
      () => FirmwarePackage.read(bytes),
      throwsA(
        isA<FormatException>().having((e) => e.message, 'why', contains(why)),
      ),
      reason: why,
    );
    const field = {'field_main.mpy': [1, 2, 3]};
    refused([1, 2, 3], 'not a firmware package');
    refused(zip({'July.nfs': [1]}), 'not a firmware package');
    refused(package({'field': ('1', field)}, kind: 'x'), 'not a firmware');
    refused(package({}), 'not a firmware package');
    refused(package({'field': ('1', field)}, format: 3), 'newer version');
    refused(
      package({'field': ('1', {'audio_main.mpy': [1]})}),
      'Missing field_main.mpy',
    );
    refused(
      package({'audio': ('1', {'audio_main.mpy': [1]})}),
      'audio_main.mpy is not complete',
    );
    refused(
      package({
        'audio': ('1', {'audio_main.mpy': [1], 'mesh.mpy': [1]}),
      }),
      'Missing player_link.mpy',
    );
    refused(
      package({
        'field': ('1', {...field, 'nrf_node_config.py': [1]}),
      }),
      'own settings',
    );
    refused(
      package({
        'radio': (
          'usb-master-0.4.9',
          {'usb_master_bundle.mpy': utf8.encode('usb-master-0.4.8')},
        ),
      }),
      'not usb-master-0.4.9',
    );
    refused(package({'field': ('1', {'field_main.mpy': []})}), 'damaged');

    final good = File('test/packages/firmware.nfw').readAsBytesSync();
    refused(good.sublist(0, good.length - 40), 'damaged');
    // One byte changed anywhere in the packed files is noticed.
    for (var at = 60; at < good.length ~/ 2; at += 37) {
      final bad = Uint8List.fromList(good)..[at] ^= 0x10;
      try {
        final read = FirmwarePackage.read(bad);
        // Only in a part of the zip nothing reads, such as a file's date.
        expect(read.boards, hasLength(3), reason: '$at');
        expect(
          jsonEncode([for (final b in read.boards.values) b.files]),
          jsonEncode([
            for (final b in FirmwarePackage.read(good).boards.values) b.files,
          ]),
        );
      } on FormatException {
        // Refused.
      }
    }
  });
}
