import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../settings/app_storage.dart';

/// [fire] is a cue that was sent or fired; [warning] and [error] are what the
/// operator should look at afterwards.
enum ShowLogKind { info, action, fire, warning, error }

/// "cue 4" or "cues 1–3, 7".
String cueList(Iterable<int> numbers) {
  final sorted = numbers.toSet().toList()..sort();
  final parts = <String>[];
  for (var i = 0; i < sorted.length; i++) {
    final first = sorted[i];
    while (i + 1 < sorted.length && sorted[i + 1] == sorted[i] + 1) {
      i++;
    }
    parts.add(first == sorted[i] ? '$first' : '$first–${sorted[i]}');
  }
  return '${sorted.length == 1 ? 'cue' : 'cues'} ${parts.join(', ')}';
}

class ShowLogEntry {
  const ShowLogEntry(
    this.time,
    this.kind,
    this.text, {
    this.uid,
    this.group,
    this.cue,
  });
  final DateTime time;
  final ShowLogKind kind;
  final String text;
  final int? uid, group, cue;

  bool get isProblem =>
      kind == ShowLogKind.warning || kind == ShowLogKind.error;

  String? get moduleId => uid == null
      ? null
      : '0x${uid!.toRadixString(16).padLeft(8, '0').toUpperCase()}';

  Map<String, Object?> toJson() => {
    't': time.toUtc().toIso8601String(),
    'k': kind.name,
    'm': text,
    'u': ?uid,
    'g': ?group,
    'c': ?cue,
  };

  static ShowLogEntry fromJson(Map<String, dynamic> json) => ShowLogEntry(
    DateTime.parse(json['t'] as String).toLocal(),
    ShowLogKind.values.byName(json['k'] as String),
    json['m'] as String,
    uid: json['u'] as int?,
    group: json['g'] as int?,
    cue: json['c'] as int?,
  );
}

/// What happened during one connection to the radio.
class ShowLogRecord {
  /// Also read back, to see what an interrupted log left armed.
  static const armed = 'Armed, confirmed', disarmed = 'Disarmed, confirmed';

  ShowLogRecord(this.id, this.started, {required this.demo, this.radio = ''});
  final String id;
  final DateTime started;

  /// Made on demo mode's simulated modules.
  final bool demo;
  final String radio;
  final _entries = <ShowLogEntry>[];

  /// In time order. A script's cues are only known once its modules report
  /// their fire counts, so they are added after later entries.
  List<ShowLogEntry> get entries {
    final indexed = _entries.indexed.toList()
      ..sort((a, b) {
        final order = a.$2.time.compareTo(b.$2.time);
        return order != 0 ? order : a.$1.compareTo(b.$1);
      });
    return [for (final (_, entry) in indexed) entry];
  }

  int get cues =>
      _entries.where((entry) => entry.kind == ShowLogKind.fire).length;
  int get problems => _entries.where((entry) => entry.isProblem).length;

  String get filename =>
      'nightfire-${demo ? 'DEMO-' : ''}log-'
      '${stamp(started).substring(0, 19).replaceAll(':', '').replaceAll(' ', '-')}'
      '.csv';

  /// Local time as 2026-12-16 03:44:12.345, which spreadsheets read.
  static String stamp(DateTime time) {
    final local = time.toLocal();
    String two(int value) => '$value'.padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}:${two(local.second)}.'
        '${'${local.millisecond}'.padLeft(3, '0')}';
  }

  static String _field(Object? value) {
    var text = '${value ?? ''}';
    // A spreadsheet would run text from a script file as a formula.
    if (text.startsWith(RegExp(r'[=+\-@\t\r]'))) text = "'$text";
    return text.contains(RegExp('[",\r\n]'))
        ? '"${text.replaceAll('"', '""')}"'
        : text;
  }

  /// Every row says whether it is real, so a copied row can't mislead.
  String toCsv() => [
    'Time,Modules,Type,Group,Module,Cue,Event',
    for (final entry in entries)
      [
        stamp(entry.time),
        demo ? 'DEMO' : 'Real',
        entry.kind.name,
        entry.group,
        entry.moduleId,
        entry.cue,
        entry.text,
      ].map(_field).join(','),
    '',
  ].join('\r\n');

  String _header() => jsonEncode({
    'log': 1,
    'started': started.toUtc().toIso8601String(),
    'demo': demo,
    'radio': radio,
  });

  /// Null if the file isn't a log. A last line cut short by a crash is left
  /// out; everything before it is kept.
  static ShowLogRecord? parse(String id, String text) {
    ShowLogRecord? record;
    var ended = false;
    for (final line in const LineSplitter().convert(text)) {
      try {
        final json = jsonDecode(line) as Map<String, dynamic>;
        if (record == null) {
          if (json['log'] != 1) return null;
          record = ShowLogRecord(
            id,
            DateTime.parse(json['started'] as String).toLocal(),
            demo: json['demo'] == true,
            radio: '${json['radio'] ?? ''}',
          );
        } else if (json['end'] == true) {
          ended = true;
        } else {
          record._entries.add(ShowLogEntry.fromJson(json));
        }
      } catch (_) {
        if (record == null) return null;
      }
    }
    if (!ended) record?._addInterruption();
    return record;
  }

  /// The app stopped without closing the log. That is harmless unless
  /// modules were armed, when nobody was left to see what they did.
  void _addInterruption() {
    final left = <int, ShowLogEntry>{};
    for (final entry in _entries) {
      if (entry.text == armed) left[entry.uid ?? 0] = entry;
      if (entry.text == disarmed) left.remove(entry.uid ?? 0);
    }
    if (left.isEmpty) return;
    final time = entries.last.time;
    for (final module in left.values) {
      _entries.add(
        ShowLogEntry(
          time,
          ShowLogKind.error,
          'The log stops here: the app closed before this module confirmed '
          'it was disarmed. What it fired since is unknown. Treat its cues as '
          'live.',
          uid: module.uid,
          group: module.group,
        ),
      );
    }
  }
}

/// Records arming, firing, scripts and faults, one record per connection.
/// Each entry goes to its file as it happens, so a crash or a flat battery
/// keeps everything up to that point. Nothing here can throw into the code
/// that arms and fires: a storage failure only sets [storageError].
class ShowLog extends ChangeNotifier {
  /// Without a [directory] the log lasts until the app closes.
  ShowLog([this.directory, this._enabled = true]);
  final Directory? directory;

  /// At most this many records are kept. The oldest demo goes first, so
  /// playing with the demo never pushes out a real show while a demo is left.
  static const keep = 10;

  /// Whether logs are kept at all. Saved on this device; off until turned on.
  static const enabledKey = 'show_log_enabled_v1';
  bool _enabled;
  bool get enabled => _enabled;
  set enabled(bool on) {
    if (_enabled == on) return;
    _enabled = on;
    if (on) {
      // Starts recording the connection already open, if there is one.
      if (_connection case (final demo, final radio)) {
        _start(demo: demo, radio: radio);
      }
    } else {
      final connection = _connection;
      end();
      _connection = connection;
    }
    notifyListeners();
    unawaited(_saveEnabled());
  }

  Future<void> _saveEnabled() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(enabledKey, _enabled);
    } catch (_) {}
  }

  /// The connection open now, so turning logs on can start recording it.
  (bool, String)? _connection;

  String? storageError;
  ShowLogRecord? _current;
  ShowLogRecord? get current => _saving ? _current : null;

  /// A connection on which nothing was armed, sent or fired isn't kept.
  bool _saving = false;
  final _closed = <String, ShowLogRecord>{};

  static Future<ShowLog> open() async {
    var enabled = false;
    try {
      final prefs = await SharedPreferences.getInstance();
      enabled = prefs.getBool(enabledKey) ?? false;
    } catch (_) {}
    try {
      return ShowLog(await appFolder('show_logs'), enabled);
    } catch (error) {
      return ShowLog(null, enabled)..storageError = '$error';
    }
  }

  void begin({required bool demo, String radio = ''}) {
    end();
    _connection = (demo, radio);
    if (_enabled) _start(demo: demo, radio: radio);
  }

  /// When the last record started. Each record's id is its start time, so
  /// two records begun in the same instant are kept a microsecond apart.
  static DateTime? _lastStart;

  void _start({required bool demo, required String radio}) {
    var now = DateTime.now();
    final last = _lastStart;
    if (last != null && !now.isAfter(last)) {
      now = last.add(const Duration(microseconds: 1));
    }
    _lastStart = now;
    final id =
        '${now.toUtc().toIso8601String().replaceAll(RegExp('[^0-9]'), '')}'
        '${demo ? '-demo' : ''}';
    _current = ShowLogRecord(id, now, demo: demo, radio: radio);
  }

  void end() {
    final record = _current;
    if (record != null && _saving) {
      _closed[record.id] = record;
      _write(record, [
        jsonEncode({'end': true}),
      ]);
    }
    _current = null;
    _connection = null;
    if (_saving) {
      _saving = false;
      notifyListeners();
    }
  }

  /// [keep] false is background detail: it is only saved if something worth
  /// keeping happens on the same connection.
  void add(
    ShowLogKind kind,
    String text, {
    int? uid,
    int? group,
    int? cue,
    DateTime? time,
    bool keep = true,
  }) {
    final record = _current;
    if (record == null) return;
    final entry = ShowLogEntry(
      time ?? DateTime.now(),
      kind,
      text,
      uid: uid,
      group: group,
      cue: cue,
    );
    record._entries.add(entry);
    if (_saving) {
      _write(record, [jsonEncode(entry.toJson())]);
    } else if (keep) {
      _saving = true;
      _prune();
      _write(record, [
        record._header(),
        for (final entry in record._entries) jsonEncode(entry.toJson()),
      ]);
    }
    if (_saving) notifyListeners();
  }

  File _file(String id) => File('${directory!.path}/$id.jsonl');

  void _write(ShowLogRecord record, List<String> lines) {
    if (directory == null) return;
    try {
      _file(record.id).writeAsStringSync(
        lines.map((line) => '$line\n').join(),
        mode: FileMode.append,
      );
    } catch (error) {
      storageError = '$error';
    }
  }

  List<String> _savedIds() => [
    for (final file in directory!.listSync().whereType<File>())
      if (file.uri.pathSegments.last.endsWith('.jsonl'))
        file.uri.pathSegments.last.replaceFirst('.jsonl', ''),
  ]..sort();

  /// Makes room for one more record: oldest demos first, then oldest shows.
  void _prune() {
    try {
      final ids = directory == null
          ? (_closed.keys.toList()..sort())
          : _savedIds();
      final order = [
        ...ids.where((id) => id.endsWith('-demo')),
        ...ids.where((id) => !id.endsWith('-demo')),
      ];
      final extra = ids.length + 1 - keep;
      for (final id in order.take(extra.clamp(0, order.length))) {
        _closed.remove(id);
        if (directory != null) _file(id).deleteSync();
      }
    } catch (error) {
      storageError = '$error';
    }
  }

  /// Deletes every saved record. The one being recorded now carries on.
  Future<void> clear() async {
    final keepId = current?.id;
    _closed.removeWhere((id, _) => id != keepId);
    if (directory != null) {
      try {
        for (final id in _savedIds()) {
          if (id != keepId) await _file(id).delete();
        }
      } catch (error) {
        storageError = '$error';
      }
    }
    notifyListeners();
  }

  /// Every kept record, newest first, the current one included.
  Future<List<ShowLogRecord>> records() async {
    if (directory != null) {
      try {
        for (final id in _savedIds()) {
          if (_closed.containsKey(id) || id == _current?.id) continue;
          final text = utf8.decode(
            await _file(id).readAsBytes(),
            allowMalformed: true,
          );
          final record = ShowLogRecord.parse(id, text);
          if (record != null) _closed[id] = record;
        }
      } catch (error) {
        storageError = '$error';
      }
    }
    return [..._closed.values, ?current]
      ..sort((a, b) => b.started.compareTo(a.started));
  }
}
