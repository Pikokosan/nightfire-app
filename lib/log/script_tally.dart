import '../protocol/nfcp_codec.dart';
import 'show_log.dart';

typedef TallyNote = void Function(
  ShowLogKind kind,
  String text, {
  int? uid,
  int? cue,
  DateTime? time,
});

class _Run {
  _Run(this.events, this.sequence, this.zero, this.describe);
  final List<(int, BigInt)> events;
  final int sequence;

  /// When script time 0 fell; null if the audio box set the time.
  final DateTime? zero;
  final String Function(int timeMs, int cue) describe;
  bool manualFire = false;
}

/// Works out which script cues fired, for the show log. A module counts its
/// fired events and fires them in order, so the count says which ones went.
/// The controller already reads that count when a run is paused, finished or
/// disarmed; this only listens, and never asks a module for anything.
class ScriptTally {
  ScriptTally(this._note);
  final TallyNote _note;

  /// Runs whose count hasn't been read since they started.
  final _open = <int, _Run>{};

  /// What a paused run has left.
  final _paused = <int, _Run>{};

  /// Set while a pause reads the counts: what is left may still be fired.
  bool pausing = false;

  static Iterable<int> cuesOf(BigInt mask) sync* {
    for (var bit = 0; bit < mask.bitLength; bit++) {
      if ((mask >> bit).isOdd) yield bit + 1;
    }
  }

  static Iterable<int> _cues(Iterable<(int, BigInt)> events) =>
      events.expand((event) => cuesOf(event.$2));

  void started(
    int uid, {
    required List<(int, BigInt)> events,
    required int sequence,
    required DateTime? zero,
    required String Function(int timeMs, int cue) describe,
  }) => _open[uid] = _Run(events, sequence, zero, describe);

  /// A manual fire also counts, so the script's share can't be told apart.
  void manualFire(int uid) => _open[uid]?.manualFire = true;

  void status(int uid, OutputStatus output) {
    final run = _open[uid];
    if (run == null || output.scriptRunning) return;
    _open.remove(uid);
    final fired = (output.fireSequence - run.sequence) & 0xffffffff;
    final total = run.events.length;
    if (run.manualFire || fired > total) {
      _note(
        ShowLogKind.warning,
        'Can\'t tell which script cues fired: the module counted $fired, '
        'with $total scheduled. Treat ${cueList(_cues(run.events))} as live.',
        uid: uid,
      );
      return;
    }
    if (run.zero == null && fired < total) {
      // The music can jump, so the fired events need not be the first ones.
      _note(
        ShowLogKind.warning,
        'Fired $fired of $total scheduled events; the module doesn\'t say '
        'which. Treat ${cueList(_cues(run.events))} as live.',
        uid: uid,
      );
      return;
    }
    for (final (time, mask) in run.events.take(fired)) {
      for (final cue in cuesOf(mask)) {
        final description = run.describe(time, cue);
        _note(
          ShowLogKind.fire,
          'Fired by the script${description.isEmpty ? '' : ': $description'}',
          uid: uid,
          cue: cue,
          time: run.zero?.add(Duration(milliseconds: time)),
        );
      }
    }
    if (fired == total) return;
    final rest = _Run(
      run.events.sublist(fired),
      output.fireSequence,
      null,
      run.describe,
    );
    if (pausing) {
      _paused[uid] = rest;
    } else {
      _notFired(uid, rest.events);
    }
  }

  void _notFired(int uid, List<(int, BigInt)> events) => _note(
    ShowLogKind.warning,
    'Not fired: ${cueList(_cues(events))}. Treat as live.',
    uid: uid,
  );

  /// A paused run goes on from [offsetMs].
  void resumed(int offsetMs) {
    _paused.forEach((uid, run) {
      final skipped = run.events.where((event) => event.$1 < offsetMs).toList();
      if (skipped.isNotEmpty) _notFired(uid, skipped);
    });
    _paused.clear();
  }

  /// A paused run will not go on.
  void abandoned() {
    _paused.forEach((uid, run) => _notFired(uid, run.events));
    _paused.clear();
  }

  /// The radio is gone, and with it the counts not read yet.
  void lost() {
    abandoned();
    _open.forEach(
      (uid, run) => _note(
        ShowLogKind.error,
        'The connection ended before the module reported which cues fired. '
        'Treat ${cueList(_cues(run.events))} as live.',
        uid: uid,
      ),
    );
    _open.clear();
  }
}
