import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../settings/app_storage.dart';
import 'script_document.dart';
import 'show_audio.dart';

/// A copy of a script file, as it was when it was loaded.
class SavedShow {
  const SavedShow({
    required this.id,
    required this.filename,
    required this.name,
    required this.cues,
    required this.lengthMs,
    required this.saved,
    required this.source,
  });
  final String id, filename, name, source;
  final int cues, lengthMs;
  final DateTime saved;

  Map<String, Object?> toJson() => {
    'show': 1,
    'filename': filename,
    'name': name,
    'cues': cues,
    'lengthMs': lengthMs,
    'saved': saved.toUtc().toIso8601String(),
    'source': source,
  };

  static SavedShow fromJson(String id, Map<String, dynamic> json) => SavedShow(
    id: id,
    filename: json['filename'] as String,
    name: json['name'] as String,
    cues: json['cues'] as int,
    lengthMs: json['lengthMs'] as int,
    saved: DateTime.parse(json['saved'] as String).toLocal(),
    source: json['source'] as String,
  );
}

/// Every script loaded on this device, and which one was open, so a restart
/// doesn't lose the show. Only the script is kept: never what was sent to
/// modules or armed. A storage failure sets [error] and never stops a script
/// from loading.
class SavedShows extends ChangeNotifier {
  /// Without a [directory] shows last until the app closes.
  SavedShows([this.directory]);
  final Directory? directory;
  final _shows = <String, SavedShow>{};
  final _audio = <String, ShowAudio>{};
  String? error;
  String? _open;

  /// Newest first.
  List<SavedShow> get shows =>
      _shows.values.toList()..sort((a, b) => b.saved.compareTo(a.saved));

  static Future<SavedShows> open() async {
    try {
      final saved = SavedShows(await appFolder('saved_shows'));
      await saved.read();
      return saved;
    } catch (error) {
      return SavedShows()..error = '$error';
    }
  }

  Future<void> read() async {
    final folder = directory;
    if (folder == null) return;
    for (final file in folder.listSync().whereType<File>()) {
      final filename = file.uri.pathSegments.last;
      if (!filename.endsWith('.json')) continue;
      final id = filename.substring(0, filename.length - 5);
      try {
        _shows[id] = SavedShow.fromJson(
          id,
          jsonDecode(await file.readAsString()) as Map<String, dynamic>,
        );
      } catch (_) {
        // One damaged copy must not hide the others.
        error = 'One or more saved shows could not be read.';
      }
      try {
        final audio = _audioFile(id);
        if (audio.existsSync()) {
          _audio[id] = ShowAudio.fromJson(
            jsonDecode(audio.readAsStringSync()) as Map<String, dynamic>,
          );
        }
      } catch (_) {
        // On but with no track, so Start can't run the show without music.
        _audio[id] = const ShowAudio(on: true);
        error = 'The audio settings of a saved show could not be read.';
      }
    }
    final marker = _marker;
    if (marker!.existsSync()) _reopen = marker.readAsStringSync();
  }

  File? get _marker =>
      directory == null ? null : File('${directory!.path}/open');
  File _file(String id) => File('${directory!.path}/$id.json');

  File _audioFile(String id) => File('${directory!.path}/$id.audio');

  /// How [show] uses the audio box, or null if that was never saved. It
  /// stays when the script is replaced.
  ShowAudio? audioOf(SavedShow show) => _audio[show.id];

  void setAudio(SavedShow show, ShowAudio audio) {
    if (!_shows.containsKey(show.id)) return;
    _audio[show.id] = audio;
    _try(() {
      if (directory == null) return;
      final part = File('${directory!.path}/${show.id}.audio-part')
        ..writeAsStringSync(jsonEncode(audio.toJson()), flush: true);
      part.renameSync(_audioFile(show.id).path);
    });
    notifyListeners();
  }

  String? _reopen;

  /// The show that was open when the app closed. Only the first call returns
  /// it, so changing radio later doesn't bring it back.
  SavedShow? takeReopened() {
    final show = _shows[_reopen];
    _reopen = null;
    _open = show?.id;
    return show;
  }

  /// Keeps a copy of a loaded file. One with the same filename replaces the
  /// earlier copy, so a corrected script leaves no old version to pick.
  SavedShow? save(String filename, String source, ScriptDocument script) {
    final now = DateTime.now();
    final previous = _shows.values
        .where((show) => show.filename == filename)
        .firstOrNull;
    final show = SavedShow(
      id: previous?.id ?? '${now.microsecondsSinceEpoch}',
      filename: filename,
      name: script.name,
      cues: script.events.length,
      lengthMs: script.events.fold(
        0,
        (last, event) => event.timeMs > last ? event.timeMs : last,
      ),
      saved: now,
      source: source,
    );
    final stored = _try(() {
      if (directory == null) return;
      // A crash while writing must not cost the earlier copy.
      final part = File('${directory!.path}/${show.id}.part')
        ..writeAsStringSync(jsonEncode(show.toJson()), flush: true);
      part.renameSync(_file(show.id).path);
    });
    if (stored) _shows[show.id] = show;
    setOpen(stored ? show : null);
    return stored ? show : null;
  }

  /// Remembers which show to bring back after a restart.
  void setOpen(SavedShow? show) {
    _open = show?.id;
    _try(() {
      final marker = _marker;
      if (marker == null) return;
      if (show != null) {
        marker.writeAsStringSync(show.id, flush: true);
      } else if (marker.existsSync()) {
        marker.deleteSync();
      }
    });
    notifyListeners();
  }

  void delete(SavedShow show) {
    final deleted = _try(() {
      if (directory != null && _file(show.id).existsSync()) {
        _file(show.id).deleteSync();
      }
      if (directory != null && _audioFile(show.id).existsSync()) {
        _audioFile(show.id).deleteSync();
      }
    });
    if (deleted) {
      _shows.remove(show.id);
      _audio.remove(show.id);
    }
    if (deleted && _open == show.id) setOpen(null);
    notifyListeners();
  }

  bool _try(void Function() action) {
    try {
      action();
      return true;
    } catch (failure) {
      error = '$failure';
      return false;
    }
  }
}
