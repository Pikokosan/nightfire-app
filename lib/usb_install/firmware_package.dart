import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../protocol/bridge_codec.dart';
import '../scripts/show_package.dart' show Crc32;
import 'board_firmware.dart';

/// The firmware for one kind of board in a package.
typedef BoardFiles = ({String version, Map<String, List<int>> files});

/// A .nfw file: a zip with the firmware for every kind of board, made by
/// scripts/build/build_firmware_package.py in the firmware repo. Its
/// package.json lists the boards, their versions and their files.
class FirmwarePackage {
  const FirmwarePackage(this.name, this.boards);
  final String name;
  final Map<BoardKind, BoardFiles> boards;

  static const maxBytes = 4 * 1024 * 1024;
  static const _maxFile = 256 * 1024;
  static const _boards = {
    'radio': BoardKind.radioBridge,
    'field': BoardKind.fieldModule,
    'audio': BoardKind.audioBox,
  };
  static const _damaged = FormatException(
    'This firmware package is damaged or not complete.',
  );
  static const _other = FormatException('This is not a firmware package.');

  /// Whether [bytes] are a zip file, which no single firmware file is.
  static bool looksLike(List<int> bytes) =>
      bytes.length > 4 &&
      bytes[0] == 0x50 &&
      bytes[1] == 0x4b &&
      bytes[2] == 3 &&
      bytes[3] == 4;

  /// Reads a whole package and checks that every board's set is complete and
  /// holds nothing for another board.
  static FirmwarePackage read(List<int> source) {
    if (!looksLike(source)) throw _other;
    if (source.length > maxBytes) throw _damaged;
    final Map<String, Uint8List> files;
    try {
      files = _unzip(Uint8List.fromList(source));
    } on FormatException {
      rethrow;
    } catch (_) {
      throw _damaged; // Offsets or packed data that make no sense.
    }
    final list = files['package.json'];
    if (list == null) throw _other;
    final int format;
    final String name;
    final boards = <BoardKind, BoardFiles>{};
    try {
      final json = jsonDecode(utf8.decode(list)) as Map<String, dynamic>;
      if (json['nightfire'] != 'firmware') throw _other;
      format = json['format'] as int;
      // 2: the audio box's firmware is one file.
      if (format != 1 && format != 2) {
        throw const FormatException(
          'This firmware package needs a newer version of the app.',
        );
      }
      name = json['name'] as String;
      for (final MapEntry(:key, :value)
          in (json['boards'] as Map<String, dynamic>).entries) {
        final kind = _boards[key];
        if (kind == null) continue; // A board this app doesn't know.
        final board = value as Map<String, dynamic>;
        boards[kind] = (
          version: board['version'] as String,
          files: {
            for (final file in (board['files'] as List).cast<String>())
              file: files['$key/$file'] ?? (throw _damaged),
          },
        );
      }
    } on FormatException {
      rethrow;
    } on TypeError {
      throw _damaged;
    }
    if (boards.isEmpty) throw _other;
    boards.forEach(_check);
    return FirmwarePackage(name, boards);
  }

  static void _check(BoardKind kind, BoardFiles board) {
    final files = board.files;
    if (files.values.any((file) => file.isEmpty)) throw _damaged;
    final problems = kind == BoardKind.radioBridge
        ? [
            for (final file in files.keys)
              if (!bridgeFirmwareFiles.contains(file))
                'Not radio firmware: $file',
            if (embeddedBridgeVersion(
                  files['usb_master_bundle.mpy'] ?? const [],
                ) !=
                board.version)
              'The radio firmware is not ${board.version}',
          ]
        : [
            ...BoardFirmware.of(kind)!.fileProblems(files),
            // Every board has its own, so one from a package is wrong for it.
            if (files.keys.any(
              (file) => moduleName(file) == BoardFirmware.of(kind)!.configModule,
            ))
              'It holds a board\'s own settings',
          ];
    if (problems.isNotEmpty) {
      throw FormatException('Bad firmware package: ${problems.join('. ')}.');
    }
  }

  static Map<String, Uint8List> _unzip(Uint8List bytes) {
    final data = ByteData.sublistView(bytes);
    int u16(int at) => data.getUint16(at, Endian.little);
    int u32(int at) => data.getUint32(at, Endian.little);
    var end = bytes.length - 22;
    while (end >= 0 && u32(end) != 0x06054b50) {
      end--;
    }
    if (end < 0) throw _damaged;
    final files = <String, Uint8List>{};
    var at = u32(end + 16);
    for (var left = u16(end + 10); left > 0; left--) {
      if (u32(at) != 0x02014b50) throw _damaged;
      final method = u16(at + 10), crc = u32(at + 16);
      final packed = u32(at + 20), size = u32(at + 24), from = u32(at + 42);
      final nameEnd = at + 46 + u16(at + 28);
      final name = utf8.decode(bytes.sublist(at + 46, nameEnd));
      at = nameEnd + u16(at + 30) + u16(at + 32);
      if (name.endsWith('/')) continue;
      if (size > _maxFile || u32(from) != 0x04034b50) throw _damaged;
      final start = from + 30 + u16(from + 26) + u16(from + 28);
      final raw = Uint8List.sublistView(bytes, start, start + packed);
      final content = switch (method) {
        0 => raw,
        8 => _inflate(raw, size),
        _ => throw _damaged,
      };
      if (content.length != size || (Crc32()..add(content)).value != crc) {
        throw _damaged;
      }
      files[name] = content;
    }
    return files;
  }

  /// Stops at [size], so a small file can't unpack into a huge one.
  static Uint8List _inflate(Uint8List raw, int size) {
    final filter = RawZLibFilter.inflateFilter(raw: true)
      ..process(raw, 0, raw.length);
    final out = BytesBuilder();
    while (true) {
      final part = filter.processed();
      if (part == null || part.isEmpty) return out.takeBytes();
      out.add(part);
      if (out.length > size) throw _damaged;
    }
  }
}
