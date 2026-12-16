import 'dart:convert';

/// How a show uses the audio box: as its script says, or as set in the app
/// and kept with the saved show.
class ShowAudio {
  const ShowAudio({this.on = false, this.file, this.delayMs = 0, this.boxUid});

  /// The show follows the music instead of the app's clock.
  final bool on;

  /// The music's file on the audio box. Null until a valid name is entered.
  final String? file;

  int? get track => file == null ? null : trackOf(file!);

  /// How long after the music each cue fires; negative is earlier. Null while
  /// what is entered isn't a valid number.
  final int? delayMs;

  /// The box to use when there is more than one.
  final int? boxUid;

  static const maxDelayMs = 30000;

  /// The file name [text] means, or null if the box can't play such a file:
  /// 7 is 007.wav and Finale is Finale.wav.
  static String? fileNamed(String text) {
    final name = text.trim();
    if (RegExp(r'^\d{1,3}$').hasMatch(name)) {
      return '${name.padLeft(3, '0')}.wav';
    }
    if (name.startsWith('.') ||
        name.contains(RegExp(r'[\\/:*?"<>|\x00-\x1f]'))) {
      return null;
    }
    if (name.toLowerCase().endsWith('.wav')) return name;
    return name.isEmpty || name.contains('.') ? null : '$name.wav';
  }

  /// The number the radio carries for a file, since it has no room for the
  /// name: 1-999 for a name that is just that number, else 1000-65535 from a
  /// CRC of the name with A-Z in lower case. The audio box's player has the
  /// same rule (track_id in its player_main.py): change both or neither.
  static int trackOf(String file) {
    final raw = [
      for (final byte in utf8.encode(file))
        byte >= 0x41 && byte <= 0x5a ? byte + 0x20 : byte,
    ];
    final number = RegExp(
      r'^(\d{1,3})\.wav$',
      caseSensitive: false,
    ).firstMatch(file);
    final value = number == null ? 0 : int.parse(number.group(1)!);
    return value > 0 ? value : 1000 + _crc32(raw) % 64536;
  }

  static int _crc32(List<int> bytes) {
    var crc = 0xffffffff;
    for (final byte in bytes) {
      crc ^= byte;
      for (var bit = 0; bit < 8; bit++) {
        crc = crc.isOdd ? (crc >> 1) ^ 0xedb88320 : crc >> 1;
      }
    }
    return crc ^ 0xffffffff;
  }

  static int? parseDelay(String text) {
    final value = int.tryParse(text.trim());
    return value == null || value.abs() > maxDelayMs ? null : value;
  }

  ShowAudio copyWith({
    bool? on,
    String? Function()? file,
    int? Function()? delayMs,
    int? boxUid,
  }) => ShowAudio(
    on: on ?? this.on,
    file: file == null ? this.file : file(),
    delayMs: delayMs == null ? this.delayMs : delayMs(),
    boxUid: boxUid ?? this.boxUid,
  );

  Map<String, Object?> toJson() => {
    'on': on,
    'file': file,
    'delayMs': delayMs,
    'boxUid': boxUid,
  };

  static ShowAudio fromJson(Map<String, dynamic> json) => ShowAudio(
    on: json['on'] as bool,
    file: json['file'] as String?,
    delayMs: json['delayMs'] as int?,
    boxUid: json['boxUid'] as int?,
  );
}
