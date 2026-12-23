import '../protocol/nfcp_codec.dart';
import 'show_log.dart';

typedef TallyNote = void Function(
  ShowLogKind kind,
  String text, {
  int? uid,
  int? cue,
  DateTime? time,
});

/// Script events (time, cue mask) without the cues in [mask].
List<(int, BigInt)> withoutCues(List<(int, BigInt)> events, BigInt mask) => [
  for (final (time, cues) in events)
    if (cues & ~mask != BigInt.zero) (time, cues & ~mask),
];

class _Run {
  _Run(
    this.events,
    this.sequence,
    this.zero,
    this.describe, [
    this.musicOffsetMs,
  ]);
  final List<(int, BigInt)> events;
  final int sequence;

  /// When script time 0 fell; null if the audio box set the time.
  final DateTime? zero;
  final String Function(int timeMs, int cue) describe;
  bool manualFire = false;

  /// Set when the run follows the music: each event fires once the music
  /// reaches its time plus this.
  final int? musicOffsetMs;

  /// When the music reached each event, by index, as first heard.
  final times = <int, DateTime>{};

  /// The last music position heard, and when.
  (int, DateTime)? lastMusic;

  /// False once the music was heard somewhere its clock doesn't explain,
  /// so it may have jumped over or back to some cues.
  bool steady = true;

  /// This run without the cues in [mask].
  _Run without(BigInt mask) {
    final kept = withoutCues(events, mask);
    final at = {
      for (final MapEntry(:key, :value) in times.entries) events[key].$1: value,
    };
    final run = _Run(kept, sequence, zero, describe, musicOffsetMs)
      ..manualFire = manualFire
      ..lastMusic = lastMusic
      ..steady = steady;
    for (var index = 0; index < kept.length; index++) {
      final time = at[kept[index].$1];
      if (time != null) run.times[index] = time;
    }
    return run;
  }

  /// How far the box's position may stray from the clock between reports.
  static const _drift = 750;

  void heard(int positionMs, DateTime at) {
    final offset = musicOffsetMs;
    if (offset == null) return;
    final last = lastMusic;
    if (last != null) {
      final expected = last.$1 + at.difference(last.$2).inMilliseconds;
      if ((positionMs - expected).abs() > _drift) steady = false;
    }
    lastMusic = (positionMs, at);
    for (var index = 0; index < events.length; index++) {
      final due = events[index].$1 + offset;
      if (due > positionMs) break;
      times.putIfAbsent(
        index,
        () => at.subtract(Duration(milliseconds: positionMs - due)),
      );
    }
  }

  /// When event [index] fired, as near as the run can tell.
  DateTime? timeOf(int index) {
    final time = events[index].$1;
    final start = zero;
    if (start != null) return start.add(Duration(milliseconds: time));
    final heard = times[index];
    if (heard != null) return heard;
    final last = lastMusic;
    final offset = musicOffsetMs;
    if (last == null || offset == null) return null;
    return last.$2.add(Duration(milliseconds: time + offset - last.$1));
  }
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
    int? musicOffsetMs,
  }) => _open[uid] = _Run(events, sequence, zero, describe, musicOffsetMs);

  /// The music was at [positionMs] at [at]. Runs that follow the music time
  /// their cues from this, since the modules fire on the music's position.
  void music(int positionMs, DateTime at) {
    for (final run in _open.values) {
      run.heard(positionMs, at);
    }
  }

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
    if (run.zero == null && fired < total && !run.steady) {
      // The music can jump, so the fired events need not be the first ones.
      // Played straight through, they are.
      _note(
        ShowLogKind.warning,
        'Fired $fired of $total scheduled events; the module doesn\'t say '
        'which. Treat ${cueList(_cues(run.events))} as live.',
        uid: uid,
      );
      return;
    }
    for (var index = 0; index < fired; index++) {
      final (time, mask) = run.events[index];
      for (final cue in cuesOf(mask)) {
        final description = run.describe(time, cue);
        _note(
          ShowLogKind.fire,
          'Fired by the script${description.isEmpty ? '' : ': $description'}',
          uid: uid,
          cue: cue,
          time: run.timeOf(index),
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

  /// Module [uid] dropped the cues in [mask] before they came up, so they are
  /// no longer part of what it was going to fire.
  void held(int uid, BigInt mask) {
    for (final runs in [_open, _paused]) {
      final run = runs[uid];
      if (run != null) runs[uid] = run.without(mask);
    }
    if (_paused[uid]?.events.isEmpty == true) _paused.remove(uid);
  }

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
