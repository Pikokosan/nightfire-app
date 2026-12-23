import 'dart:convert';

import 'nfcp_codec.dart';

/// Wire-compatible with main/nfcp.py. Masks use BigInt to preserve cue 64.
List<int> maskBytes(BigInt mask, [int? width]) {
  if (mask <= BigInt.zero || mask.bitLength > 64) {
    throw ArgumentError('Cue mask must contain cues 1–64');
  }
  final count = width ?? (mask.bitLength + 7) ~/ 8;
  return List.generate(
    count,
    (i) => ((mask >> ((count - i - 1) * 8)) & BigInt.from(255)).toInt(),
  );
}

List<int> masterUnique(int uid, int command, [List<int> data = const []]) {
  if (uid < 0 || uid > 0xffffffff) throw ArgumentError('Invalid UID');
  final frame = encodeNfcp(0xfb, [1, ...bigEndian(uid, 4), command, ...data]);
  if (frame.length > 218) {
    throw ArgumentError('Escaped packet exceeds bridge MTU');
  }
  return frame;
}

List<int> masterBroadcast(int command, [List<int> data = const []]) =>
    encodeNfcp(0xfd, [1, command, ...data]);

List<int> scriptChunk(
  int uid,
  int id,
  int chunk,
  List<(int, BigInt)> entries,
) => masterUnique(uid, 0x71, [
  ...bigEndian(id, 2),
  chunk,
  entries.length,
  for (final entry in entries) ...[
    ...bigEndian(entry.$1, 4),
    ...maskBytes(entry.$2, 8),
  ],
]);

/// Drops the cues in [mask] from the script a module holds. The module
/// answers with `script_id(2) dropped_mask(8)`: every cue dropped so far.
List<int> scriptHold(int uid, int id, BigInt mask) =>
    masterUnique(uid, 0x7e, [...bigEndian(id, 2), ...maskBytes(mask, 8)]);

List<int> otaBegin(int uid, int transfer, String path, List<int> bytes) {
  final name = utf8.encode(path);
  if (name.isEmpty ||
      name.length > 64 ||
      path.contains('..') ||
      path.startsWith('/') ||
      path.contains('\\') ||
      path.contains('\u0000')) {
    throw ArgumentError('Use a relative module path of 1–64 UTF-8 bytes');
  }
  final checksum = bytes.fold<int>(0, (sum, byte) => (sum + byte) & 0xffffffff);
  return masterUnique(uid, 0x60, [
    ...bigEndian(transfer, 2),
    ...bigEndian(bytes.length, 4),
    ...bigEndian(checksum, 4),
    name.length,
    ...name,
  ]);
}

/// SCRIPT_START in chase mode (audio_box/design.md): the module fires
/// its cues on the audio box's SHOW_TIME instead of its own clock.
/// `script_id(2) audio_offset_ms(2, signed) unused(8) source_uid(4) track_id(2)`.
List<int> scriptStartChase(
  int uid,
  int scriptId,
  int boxUid,
  int trackId, [
  int audioOffsetMs = 0,
]) {
  if (boxUid <= 0 || boxUid > 0xffffffff) {
    throw ArgumentError('Invalid audio box UID');
  }
  if (audioOffsetMs < -32768 || audioOffsetMs > 32767) {
    throw ArgumentError('Audio offset must be -32768 to 32767 ms');
  }
  return masterUnique(uid, 0x72, [
    ...bigEndian(scriptId, 2),
    ...bigEndian(audioOffsetMs & 0xffff, 2),
    ...List.filled(8, 0),
    ...bigEndian(boxUid, 4),
    ...bigEndian(trackId, 2),
  ]);
}

/// Audio box commands. None of them can fire anything.
List<int> audioLoad(int boxUid, int trackId) =>
    masterUnique(boxUid, 0x79, bigEndian(trackId, 2));

List<int> audioPlay(int boxUid, int trackId, [int fromMs = 0]) => masterUnique(
  boxUid,
  0x7a,
  [...bigEndian(trackId, 2), ...bigEndian(fromMs, 4)],
);

List<int> audioStop(int boxUid, int trackId) =>
    masterUnique(boxUid, 0x7b, bigEndian(trackId, 2));
