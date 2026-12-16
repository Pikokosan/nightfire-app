import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'script_document.dart';

/// Reads [path] as a script: a .nfs or .csv file, or the one inside a .nfsc
/// package. What it is comes from the contents; [name] is only for showing.
Future<({String name, String text, ShowPackage? package})> readScriptFile(
  String path,
  String name,
) async {
  final package = await ShowPackage.open(path);
  if (package != null) {
    return (
      name: package.script.name,
      text: await package.readScript(),
      package: package,
    );
  }
  final file = File(path);
  if (await file.length() > ScriptDocument.maxBytes) throw _tooLong;
  return (name: name, text: _text(await file.readAsBytes()), package: null);
}

const _tooLong = FormatException('Script exceeds the 1 MiB limit.');
String _text(List<int> bytes) {
  try {
    return utf8.decode(bytes);
  } on FormatException {
    throw const FormatException('This is not a show script.');
  }
}

/// A file inside a package.
class PackageEntry {
  const PackageEntry(
    this.path,
    this.deflated,
    this.crc,
    this.packedSize,
    this.size,
    this.headerAt,
  );
  final String path;
  final bool deflated;
  final int crc, packedSize, size, headerAt;

  /// The name without any folders.
  String get name => path.split('/').last;
}

/// A .nfsc file: a zip holding one show script and the music it plays. Music
/// is large, so it is only ever streamed.
class ShowPackage {
  ShowPackage._(this.path, this.script, this.music);
  final String path;
  final PackageEntry script;
  final List<PackageEntry> music;

  /// The package at [path], or null if it isn't a zip file.
  static Future<ShowPackage?> open(String path) async {
    final file = await File(path).open();
    try {
      final start = await file.read(4);
      if (start.length < 4 || start[0] != 0x50 || start[1] != 0x4b) return null;
      final entries = await _entries(file);
      bool ends(PackageEntry entry, String extension) =>
          entry.name.toLowerCase().endsWith(extension);
      var scripts = entries.where((entry) => ends(entry, '.nfs')).toList();
      if (scripts.isEmpty) {
        scripts = entries.where((entry) => ends(entry, '.csv')).toList();
      }
      if (scripts.length != 1) {
        throw FormatException(
          scripts.isEmpty
              ? 'This package has no show script in it.'
              : 'This package has more than one show script in it.',
        );
      }
      return ShowPackage._(path, scripts.single, [
        for (final entry in entries)
          if (ends(entry, '.wav')) entry,
      ]);
    } finally {
      await file.close();
    }
  }

  static const _damaged = FormatException(
    'This package is damaged or not complete.',
  );

  static Future<List<PackageEntry>> _entries(RandomAccessFile file) async {
    // The list of files is at the end, followed by at most 64 KiB of comment.
    final length = await file.length();
    final tail = min(length, 22 + 0xffff);
    await file.setPosition(length - tail);
    final end = ByteData.sublistView(await file.read(tail));
    var at = end.lengthInBytes - 22;
    while (at >= 0 && end.getUint32(at, Endian.little) != 0x06054b50) {
      at--;
    }
    if (at < 0) throw _damaged;
    final size = end.getUint32(at + 12, Endian.little);
    final from = end.getUint32(at + 16, Endian.little);
    if (from + size > length || size > 1024 * 1024) throw _damaged;
    await file.setPosition(from);
    final bytes = await file.read(size);
    final list = ByteData.sublistView(bytes);
    final entries = <PackageEntry>[];
    for (var i = 0; i + 46 <= bytes.length;) {
      if (list.getUint32(i, Endian.little) != 0x02014b50) throw _damaged;
      final flags = list.getUint16(i + 8, Endian.little);
      final method = list.getUint16(i + 10, Endian.little);
      final nameEnd = i + 46 + list.getUint16(i + 28, Endian.little);
      if (nameEnd > bytes.length) throw _damaged;
      final path = utf8
          .decode(bytes.sublist(i + 46, nameEnd), allowMalformed: true)
          .replaceAll('\\', '/');
      // Skips folders, and the "._" copies macOS adds.
      if (!path.endsWith('/') && !path.split('/').last.startsWith('.')) {
        if (flags & 1 != 0 || (method != 0 && method != 8)) {
          throw const FormatException(
            'This package is encrypted or packed in a way the app can\'t read.',
          );
        }
        entries.add(
          PackageEntry(
            path,
            method == 8,
            list.getUint32(i + 16, Endian.little),
            list.getUint32(i + 20, Endian.little),
            list.getUint32(i + 24, Endian.little),
            list.getUint32(i + 42, Endian.little),
          ),
        );
      }
      i =
          nameEnd +
          list.getUint16(i + 30, Endian.little) +
          list.getUint16(i + 32, Endian.little);
    }
    return entries;
  }

  Future<String> readScript() async {
    if (script.size > ScriptDocument.maxBytes) throw _tooLong;
    final bytes = BytesBuilder(copy: false);
    await for (final part in read(script)) {
      bytes.add(part);
    }
    return _text(bytes.takeBytes());
  }

  /// The contents of [entry]. Ends with an error if they are damaged.
  Stream<List<int>> read(PackageEntry entry) async* {
    final file = await File(path).open();
    final int from;
    try {
      await file.setPosition(entry.headerAt);
      final header = ByteData.sublistView(await file.read(30));
      if (header.lengthInBytes < 30 ||
          header.getUint32(0, Endian.little) != 0x04034b50) {
        throw _damaged;
      }
      from =
          entry.headerAt +
          30 +
          header.getUint16(26, Endian.little) +
          header.getUint16(28, Endian.little);
    } finally {
      await file.close();
    }
    Stream<List<int>> data = File(path).openRead(from, from + entry.packedSize);
    if (entry.deflated) data = data.transform(ZLibDecoder(raw: true));
    final crc = Crc32();
    var size = 0;
    await for (final part in data) {
      size += part.length;
      if (size > entry.size) throw _damaged;
      crc.add(part);
      yield part;
    }
    if (size != entry.size || crc.value != entry.crc) throw _damaged;
  }
}

/// The checksum zip files use.
class Crc32 {
  static final _table = Uint32List.fromList([
    for (var i = 0; i < 256; i++)
      Iterable<int>.generate(8)
          .fold(i, (crc, _) => crc.isOdd ? (crc >> 1) ^ 0xedb88320 : crc >> 1),
  ]);
  int _crc = 0xffffffff;
  int get value => _crc ^ 0xffffffff;
  void add(List<int> bytes) {
    var crc = _crc;
    for (var i = 0; i < bytes.length; i++) {
      crc = (crc >> 8) ^ _table[(crc ^ bytes[i]) & 0xff];
    }
    _crc = crc;
  }
}
