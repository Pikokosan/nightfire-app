part of 'radio_session.dart';

/// Master operations share the diagnostic session's single correlated RF query.
/// No action is replayed automatically after a timeout or a reconnect.
class MasterController {
  MasterController(this.session);
  final RadioSession session;

  /// Works out which script cues fired, for the show log.
  late final tally = ScriptTally(session._note);
  final armed = <int>{};
  final uploaded = <int, List<(int, BigInt)>>{};
  final _scriptStartSequence = <int, int>{};
  ScriptDocument? document;
  int? scriptId;
  bool running = false;
  bool stepping = false;
  bool interrupted = false;
  bool stopping = false;
  int stepIndex = 0;

  /// The cues the last step fired, for the step screen.
  List<ScriptEvent> lastStep = const [];

  /// The script's cues in the step [index], in script order; empty past the
  /// end. A step is every cue at one script time, on every module.
  List<ScriptEvent> stepEvents([int? index]) {
    final times = eventTimes, at = index ?? stepIndex;
    final script = document;
    if (script == null || at < 0 || at >= times.length) return const [];
    return [
      for (final event in script.events)
        if (event.timeMs == times[at] && !isHeld(event)) event,
    ];
  }

  /// Positions whose cues must not fire, by [positionKey]. Kept through a
  /// disconnect: a position stays held until the operator releases it.
  final held = <String>{};

  /// The modules' script no longer matches [held], so it has to be sent again
  /// before another start.
  bool resend = false;

  /// Cues were dropped from the script the modules hold, in this run.
  bool _heldLive = false;

  /// Keeps the script heartbeat off the module reply slot during a hold.
  bool _holding = false;

  /// "Left" and "left " are one place: holding one must hold the other.
  static String positionKey(String position) => position.trim().toLowerCase();

  bool isHeld(ScriptEvent event) =>
      event.position.isNotEmpty && held.contains(positionKey(event.position));

  /// [script]'s positions in script order, with how many cues each has.
  static List<({String name, int cues})> positionsOf(ScriptDocument script) {
    final names = <String, String>{}, counts = <String, int>{};
    for (final event in script.events) {
      if (event.position.isEmpty) continue;
      final key = positionKey(event.position);
      names.putIfAbsent(key, () => event.position);
      counts[key] = (counts[key] ?? 0) + 1;
    }
    return [
      for (final MapEntry(:key, :value) in names.entries)
        (name: value, cues: counts[key]!),
    ];
  }

  /// Once armed or under way, a hold has to reach the modules, and there is no
  /// release: a cue that was held can't come back part-way through a show.
  bool get holdsAreLive => armed.isNotEmpty || running || stepping || paused;

  bool _uses(String key) =>
      document?.events.any((e) => positionKey(e.position) == key) == true;

  /// The cues at [key] on module [uid], in the script it was sent.
  BigInt _positionMask(int uid, String key) {
    final group = session.modules[uid]?.group;
    return document!.events
        .where((e) => e.channel == group && positionKey(e.position) == key)
        .fold(BigInt.zero, (mask, e) => mask | (BigInt.one << (e.cue - 1)));
  }

  /// What needs a firmware update before [position] can be held once armed,
  /// or null.
  String? holdBlocked(String position) {
    final key = positionKey(position);
    if (!_uses(key)) return null;
    final old = [
      if (!bridgeSupportsHold(session.values['Firmware']))
        'the radio (usb-master-0.4.8)',
      for (final uid in uploaded.keys)
        if (_positionMask(uid, key) != BigInt.zero &&
            !moduleSupportsHold(
              session.modules[uid]?.info['App'],
              session.modules[uid]?.info['Firmware'],
            ))
          '${session.modules[uid]?.id ?? uid} (field-module 0.3.9)',
    ];
    return old.isEmpty
        ? null
        : 'Holding a position once armed needs newer firmware on '
              '${old.join(', ')}';
  }

  /// Keeps every cue at [position] from firing while the rest of the show
  /// goes on. Before arming its cues are left out of the next send. After
  /// that each module drops them and says so; if one can't confirm it,
  /// everything stops.
  Future<bool> holdPosition(String position) async {
    final key = positionKey(position);
    if (key.isEmpty || session.busy || stopping) return false;
    if (held.contains(key)) return true;
    if (holdsAreLive && _uses(key)) return _holdLive(position, key);
    held.add(key);
    if (_uses(key)) resend = true;
    session._note(ShowLogKind.action, 'Position held: $position');
    session.notifyListeners();
    return true;
  }

  /// Lets [position] fire again, once the script has been sent again.
  bool releasePosition(String position) {
    final key = positionKey(position);
    if (session.busy || stopping || holdsAreLive || !held.remove(key)) {
      return false;
    }
    if (_uses(key)) resend = true;
    session._note(ShowLogKind.action, 'Position released: $position');
    session.notifyListeners();
    return true;
  }

  static const holdAttempts = 2;
  static const holdTimeout = Duration(milliseconds: 1500);

  /// The cues module [uid] says it has dropped. Safe to repeat.
  Future<BigInt> _dropCues(int uid, BigInt mask, int epoch) async {
    for (var attempt = 1; ; attempt++) {
      _check(epoch);
      try {
        final reply = await session._queryModule(
          uid,
          0x7e,
          0x7e,
          frame: scriptHold(uid, scriptId!, mask),
          timeout: holdTimeout,
        );
        _check(epoch);
        if (reply.data.length != 10 ||
            readUnsigned(reply.data, 0, 2) != scriptId) {
          throw StateError('Module did not confirm the hold');
        }
        return reply.data
            .skip(2)
            .fold<BigInt>(
              BigInt.zero,
              (value, byte) => (value << 8) | BigInt.from(byte),
            );
      } on TimeoutException {
        if (attempt >= holdAttempts) rethrow;
      }
    }
  }

  Future<bool> _holdLive(String position, String key) => _operation(
    'Hold $position',
    (epoch) async {
      if (holdBlocked(position) case final reason?) throw StateError(reason);
      session._note(ShowLogKind.action, 'Position held: $position');
      final times = eventTimes;
      final stepAt = stepIndex < times.length ? times[stepIndex] : null;
      held.add(key);
      _heldLive = true;
      _holding = true;
      try {
        while (_heartbeatBusy) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        for (final uid in uploaded.keys.toList()) {
          final mask = _positionMask(uid, key);
          if (mask == BigInt.zero) continue;
          final before = uploaded[uid]!;
          final dropped = await _dropCues(uid, mask, epoch);
          final after = withoutCues(before, dropped);
          // In a run the module may have gone past some already. Otherwise
          // none may be left.
          if (!running && after.any((e) => e.$2 & mask != BigInt.zero)) {
            throw StateError('Module still holds cues at $position');
          }
          final now = before.fold(BigInt.zero, (m, e) => m | e.$2) & dropped;
          tally.held(uid, dropped);
          if (after.isEmpty) {
            uploaded.remove(uid);
          } else {
            uploaded[uid] = after;
          }
          final info = session.modules[uid]!.info;
          session.modules[uid]!.info = {
            ...info,
            if (info['Script'] case final script?)
              'Script': script.replaceFirst(
                RegExp(r'entries=\d+'),
                'entries=${after.length}',
              ),
          };
          session._note(
            ShowLogKind.warning,
            now == BigInt.zero
                ? 'Nothing left to hold at $position'
                : 'Held at $position, will not fire: '
                      '${cueList(ScriptTally.cuesOf(now))}. Treat as live.',
            uid: uid,
          );
        }
      } catch (_) {
        if (!interrupted) {
          await emergencyStop('$position could not be held on every module');
        }
        rethrow;
      } finally {
        _holding = false;
      }
      final left = eventTimes;
      stepIndex = stepAt == null
          ? left.length
          : left.where((time) => time < stepAt).length;
      final resumeAt = pausedAtMs;
      if (left.isEmpty ||
          (resumeAt != null && left.every((time) => time < resumeAt))) {
        await _nothingLeft(epoch);
      } else if (stepping && stepIndex >= left.length) {
        stepping = false;
        completed = true;
        session._note(ShowLogKind.action, 'Step mode finished: no steps left');
      }
    },
  );

  /// Holds took every cue that was still to come: the show is over, so it
  /// ends the way a finished one does.
  Future<void> _nothingLeft(int epoch) async {
    if (running) await _haltScript(epoch);
    running = false;
    stepping = false;
    pausedAtMs = null;
    completed = true;
    final box = chase;
    _endChase();
    session._note(
      ShowLogKind.action,
      'Script finished: every cue left is held',
    );
    try {
      await _disarmEverything(epoch);
    } catch (_) {
      await emergencyStop();
      rethrow;
    }
    resend = true;
    if (box != null) {
      await _ack(box.uid, 0x7b, epoch, const [], audioStop(box.uid, box.track));
    }
  }

  /// A module that had finished keeps the cues it fired, held or not, so a
  /// run with holds never starts over on the script the modules have. A
  /// paused one goes on after them.
  void _endHolds() {
    if (!_heldLive || paused) return;
    _heldLive = false;
    resend = true;
  }

  static String _cues(List<ScriptEvent> events) => events
      .map((event) => 'group ${event.channel} cue ${event.cue}')
      .join(', ');

  /// Script time a paused run resumes from; null unless paused.
  int? pausedAtMs;

  /// Events a pause found unfired before its resume point; they are skipped.
  int skippedOnPause = 0;

  /// True once a run fired its last event and was confirmed.
  bool completed = false;
  int _runOffsetMs = 0;
  bool get paused => pausedAtMs != null;
  String status = 'Master bridge firmware is required for live controls.';

  /// The last arm/fire/script operation that failed, until one succeeds.
  /// Shown in the system arm status at the top of the app.
  String? lastError;
  Timer? _scriptTimer;
  final Stopwatch _clock = Stopwatch()..start();
  int _startMs = 0;
  bool _heartbeatBusy = false;
  int _lastFireMs = -180;

  /// Most recent field-confirmed manual fire, shown like the master's
  /// last-fired cue indicator.
  ({int uid, int cue})? lastFire;
  DateTime? lastFireAt;

  /// Cues sent per module since it was armed; cleared when it is disarmed.
  final firedCues = <int, Set<int>>{};

  void _clearFired([int? uid]) {
    if (uid == null) {
      firedCues.clear();
      lastFire = null;
    } else {
      firedCues.remove(uid);
      if (lastFire?.uid == uid) lastFire = null;
    }
  }

  /// The audio box a chase run follows (audio_box/design.md); null
  /// for a timed run.
  ({int uid, int track})? chase;

  /// The box's last status during a chase run.
  AudioStatus? audioStatus;

  /// Cues a finished chase run did not fire.
  int chaseUnfired = 0;
  int _audioStatusAtMs = 0;
  int _audioMisses = 0;
  int _chaseTicks = 0;
  bool _chaseLive = false; // AUDIO_PLAY confirmed

  /// Box status is read every [audioStatusEvery] heartbeats (1 s); this many
  /// unanswered reads in a row end the run.
  int audioStatusEvery = 5;
  int audioMissLimit = 3;

  /// Modules give up 10 s after a chase START without SHOW_TIME
  /// (`chase_wait_ms`), so the box must be playing well before that.
  static const chaseStartBudgetMs = 8000;

  void _endChase() {
    chase = null;
    _chaseLive = false;
  }

  /// The last track an audio box confirmed it has, and its length.
  ({int uid, int track, int? lengthMs})? readyTrack;

  /// The track playing on its own, with no show following it.
  ({int uid, int track, String file})? soundCheck;

  /// Why the last sound check ended before its track did.
  String? soundCheckProblem;
  Timer? _soundTimer;
  int _soundMisses = 0;

  /// After a track stops or ends the box repeats that for about a second. A
  /// module waiting for its music would take it as the end of the show.
  Duration audioSettle = const Duration(milliseconds: 1300);

  /// Where the sound check is in the track.
  int get soundCheckMs => soundCheck == null ? 0 : _musicMs;

  int get _musicMs {
    final audio = audioStatus;
    if (audio == null) return 0;
    final position =
        audio.positionMs +
        (audio.state == ShowState.playing
            ? _clock.elapsedMilliseconds - _audioStatusAtMs
            : 0);
    final length = audio.lengthMs;
    return length == null ? position : math.min(position, length);
  }

  void _endSoundCheck() {
    _soundTimer?.cancel();
    _soundTimer = null;
    soundCheck = null;
  }

  int get ticks => _clock.elapsedMilliseconds & 0x3fffffff;
  int get elapsedMs {
    if (!running) return 0;
    if (chase == null) return _clock.elapsedMilliseconds - _startMs;
    return _musicMs;
  }

  bool get supported =>
      session.ready && isMasterFirmware(session.values['Firmware']);
  bool get available => supported && !session.busy && !interrupted && !stopping;

  /// Arming also waits for the ARM key lockout to clear.
  bool get canArm => available && !session.armKeyLockout;
  static const armKeyLockoutMessage =
      'The ARM key was on when the radio connected. Turn it to SAFE first.';
  String get armSummary => armed.isEmpty
      ? 'ARM STATE UNKNOWN'
      : '${armed.length} module(s): ARM acknowledged';

  void invalidate() {
    _scriptTimer?.cancel();
    _scriptTimer = null;
    lastError = null;
    armed.clear();
    _clearFired();
    uploaded.clear();
    _scriptStartSequence.clear();
    document = null;
    resend = _heldLive = false;
    scriptId = null;
    running = false;
    stepping = false;
    pausedAtMs = null;
    completed = false;
    _endChase();
    _endSoundCheck();
    readyTrack = null;
    audioStatus = null;
    interrupted = true;
    status = 'Session ended. Remote arm state is unknown.';
  }

  void _check(int epoch) {
    if (!supported || session._epoch != epoch || interrupted) {
      throw StateError('Master operation cancelled');
    }
  }

  Future<bool> _operation(
    String label,
    Future<void> Function(int) body, {
    bool recovery = false,
    int? uid,
    int? cue,
  }) async {
    if (!supported || session.busy || stopping || (interrupted && !recovery)) {
      return false;
    }
    session.busy = true;
    final epoch = session._epoch;
    if (recovery) interrupted = false;
    status = '$label…';
    session.notifyListeners();
    try {
      // A background continuity check may hold the module reply slot.
      await session.waitForAutoContinuity();
      _check(epoch);
      await body(epoch);
      _check(epoch);
      status = '$label complete';
      lastError = null;
      return true;
    } catch (error) {
      status = '$label unconfirmed: ${_reason(error)}';
      lastError = '$label not confirmed: ${_reason(error)}';
      session._note(ShowLogKind.error, lastError!, uid: uid, cue: cue);
      return false;
    } finally {
      session.busy = false;
      session.notifyListeners();
    }
  }

  Future<void> _ack(
    int uid,
    int command,
    int epoch, [
    List<int> data = const [],
    List<int>? frame,
    Duration? timeout,
  ]) async {
    final code = await _ackCode(
      uid,
      command,
      epoch,
      frame ?? masterUnique(uid, command, data),
      timeout,
    );
    if (code != 0) {
      throw StateError('Module did not acknowledge command $command');
    }
  }

  /// The ACK code a module answers [frame] with (0 = OK).
  Future<int> _ackCode(
    int uid,
    int command,
    int epoch,
    List<int> frame, [
    Duration? timeout,
  ]) async {
    _check(epoch);
    final reply = await session._queryModule(
      uid,
      command,
      0x50,
      frame: frame,
      timeout: timeout,
    );
    _check(epoch);
    if (reply.data.length != 2 || reply.data[0] != command) {
      throw StateError('Module did not acknowledge command $command');
    }
    return reply.data[1];
  }

  Future<void> _broadcast(
    int command,
    int epoch, [
    List<int> data = const [],
  ]) async {
    _check(epoch);
    await session._request(0x10, masterBroadcast(command, data));
    _check(epoch);
  }

  /// Output status is a read-only query, so a lost RF reply is retried.
  /// Commands that actuate (ARM, FIRE, START, STEP) are never retried.
  static const statusAttempts = 3;

  Future<OutputStatus> _outputStatus(int uid, int epoch) async {
    for (var attempt = 1; ; attempt++) {
      try {
        return await _outputStatusOnce(uid, epoch);
      } on TimeoutException {
        if (attempt >= statusAttempts) rethrow;
      }
    }
  }

  Future<OutputStatus> _outputStatusOnce(int uid, int epoch) async {
    _check(epoch);
    final reply = await session._queryModule(
      uid,
      0x27,
      0x28,
      frame: moduleQuery(uid, 0x27),
    );
    _check(epoch);
    final result = OutputStatus.parse(reply.data);
    final module = session.modules[uid];
    if (module == null || result.cueCount != module.cueCount) {
      throw StateError('Output status cue count does not match discovery');
    }
    module.outputStatus = result;
    module.outputStatusAt = DateTime.now();
    tally.status(uid, result);
    return result;
  }

  Future<bool> refreshOutputStatus(int uid) =>
      _operation('Read output state', (epoch) async {
        await _outputStatus(uid, epoch);
      });

  Future<void> _armOne(int uid, int epoch) async {
    final module = session.modules[uid];
    if (session.armKeyLockout) throw StateError(armKeyLockoutMessage);
    if (module == null || !module.seenInScan || running || stepping) {
      throw StateError('Discover this module before arming');
    }
    armed.remove(uid);
    try {
      await _ack(uid, 0x10, epoch);
      final output = await _outputStatus(uid, epoch);
      if (!output.armed || !output.driverEnabled || output.startupFault) {
        throw StateError('Field output hardware did not confirm ARM');
      }
    } on TimeoutException {
      _check(epoch);
      throw StateError('no reply, so it may be armed. Press Disarm');
    } on ModuleRejection catch (rejection) {
      if (rejection.command != 0x10) rethrow;
      throw StateError(await _armRefusal(uid, epoch, rejection));
    }
    armed.add(uid);
    session._note(ShowLogKind.action, ShowLogRecord.armed, uid: uid);
  }

  /// Why a module refused ARM. Field firmware sends the same code (4) for a
  /// startup fault and for a low arm voltage; its output status tells which.
  Future<String> _armRefusal(
    int uid,
    int epoch,
    ModuleRejection rejection,
  ) async {
    if (rejection.code != 4) return rejection.message;
    try {
      return (await _outputStatus(uid, epoch)).startupFault
          ? 'refused, it has an output fault since it started'
          : 'refused, its arm voltage is too low. Check its battery and wiring';
    } catch (_) {
      _check(epoch);
      return 'refused, because of an output fault or a low arm voltage';
    }
  }

  /// DISARM is safe to repeat, so a lost packet or ACK is retried (like
  /// master_main.py's send_with_ack), unlike ARM/FIRE/START/STEP.
  static const disarmAttempts = 3;
  static const disarmAckTimeout = Duration(milliseconds: 1500);

  Future<void> _disarmOne(int uid, int epoch) async {
    armed.remove(uid);
    _endHolds();
    _clearFired(uid);
    for (var attempt = 1; ; attempt++) {
      try {
        await _ack(uid, 0x11, epoch, const [], null, disarmAckTimeout);
        break;
      } on TimeoutException {
        if (attempt >= disarmAttempts) rethrow;
      }
    }
    final output = await _outputStatus(uid, epoch);
    if (output.armed ||
        output.driverEnabled ||
        output.activeMask != BigInt.zero) {
      throw StateError('Field output hardware did not confirm DISARM');
    }
    // An audio box answers too, but it was never armed.
    if (session.modules[uid]?.isAudioBox != true) {
      session._note(ShowLogKind.action, ShowLogRecord.disarmed, uid: uid);
    }
  }

  /// Modules named, with their reason, when several do not confirm.
  static const shownFailures = 3;

  static String _reason(Object error) => switch (error) {
    StateError(:final message) => message,
    TimeoutException(:final message?) => message,
    _ => '$error',
  };

  /// Runs [action] on every module, continuing past per-module failures the
  /// way master_main.py's set_armed() does, then reports the failure count.
  Future<void> _forEachModule(
    Iterable<int> uids,
    int epoch,
    String verb,
    Future<void> Function(int uid, int epoch) action,
  ) async {
    final failed = <String>[];
    for (final uid in uids.toList()) {
      try {
        await action(uid, epoch);
      } catch (error) {
        // A cancelled session must abort the whole sweep, not count a failure.
        _check(epoch);
        final reason = _reason(error);
        failed.add('${session.modules[uid]?.id ?? uid}: $reason');
        session._note(
          ShowLogKind.error,
          '$verb not confirmed: $reason',
          uid: uid,
        );
      }
      session.notifyListeners();
    }
    if (failed.isNotEmpty) {
      final more = failed.length - shownFailures;
      throw StateError(
        '$verb not confirmed for ${failed.length} module(s). '
        '${failed.take(shownFailures).join('; ')}'
        '${more > 0 ? '; and $more more' : ''}',
      );
    }
  }

  /// Lets the log note how things stood before the first module is armed.
  void _beforeArming() {
    if (available && armed.isEmpty) session.beforeArming?.call();
  }

  Future<bool> armModule(int uid) {
    _beforeArming();
    return _operation('Arm module', (epoch) => _armOne(uid, epoch), uid: uid);
  }

  /// Arms every discovered module (the master's single ARM toggle).
  Future<bool> armAll() {
    _beforeArming();
    return _armAll();
  }

  Future<bool> _armAll() => _operation('Arm all modules', (epoch) async {
    if (session.armKeyLockout) throw StateError(armKeyLockoutMessage);
    // An audio box would NACK ARM (audio_box/design.md); disarm keeps it.
    final targets = session.fieldModules
        .where((m) => m.seenInScan)
        .map((m) => m.uid);
    if (targets.isEmpty || running || stepping) {
      throw StateError('Arm disabled - scan modules first');
    }
    await _forEachModule(targets, epoch, 'ARM', _armOne);
  });

  /// Disarms every known module with a per-module acknowledgement.
  Future<bool> disarmAll() =>
      _operation('Disarm all modules', _disarmEverything, recovery: true);

  Future<void> _disarmEverything(int epoch) async {
    final targets = {
      ...armed,
      ...session.modules.values.where((m) => m.seenInScan).map((m) => m.uid),
    };
    if (targets.isEmpty) throw StateError('No modules to disarm');
    // Broadcast first so every module disarms even if its unique reply is
    // lost (master_main.py's disarm_repeated), then confirm each module.
    for (var i = 0; i < 3; i++) {
      await _broadcast(0x11, epoch);
    }
    await _forEachModule(targets, epoch, 'DISARM', _disarmOne);
  }

  /// A finished run leaves no module armed: every module is disarmed and
  /// each one confirms it, as Disarm does.
  Future<void> _finishRun() async {
    _scriptTimer?.cancel();
    _scriptTimer = null;
    final chased = chase != null;
    _endChase();
    running = false;
    pausedAtMs = null;
    completed = true;
    session._note(ShowLogKind.action, 'Script finished');
    if (await disarmAll()) {
      status = 'Script complete; all modules disarmed';
      if (chased && chaseUnfired > 0) {
        status =
            'Show complete; $chaseUnfired cue(s) not fired '
            '(the audio jumped past them, or a module lost the timecode); '
            'all modules disarmed';
      }
    } else {
      await emergencyStop();
      status = 'Script complete; DISARM not confirmed for every module. Press Disarm.';
    }
    session.notifyListeners();
  }

  /// Stop/disarm interrupts uploads, queries and pending actuation immediately.
  /// Broadcast acceptance is never presented as a remote acknowledgement.
  /// [reason] is what asked for it, for the log, when it wasn't a button.
  Future<void> emergencyStop([String? reason]) async {
    if (stopping) return;
    if (!supported) {
      invalidate();
      session.notifyListeners();
      return;
    }
    session._note(
      ShowLogKind.warning,
      'STOP and DISARM sent to every module'
      '${reason == null ? '' : ': $reason'}',
    );
    tally.abandoned();
    interrupted = true;
    stopping = true;
    _scriptTimer?.cancel();
    running = false;
    stepping = false;
    pausedAtMs = null;
    armed.clear();
    _endHolds();
    _clearFired();
    final pending = session._modulePending;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(StateError('Stopped by operator'));
    }
    // Stopping the music is a courtesy: the modules stop on STOP/DISARM.
    final sound = soundCheck;
    final box =
        chase ?? (sound == null ? null : (uid: sound.uid, track: sound.track));
    _endChase();
    _endSoundCheck();
    status = 'Sending STOP and DISARM; remote state unconfirmed';
    session.notifyListeners();
    Object? failure;
    for (var i = 0; i < 3 && supported; i++) {
      for (final frame in [
        masterBroadcast(0x73, [0, 0]),
        masterBroadcast(0x11),
        if (box != null) audioStop(box.uid, box.track),
      ]) {
        try {
          await session._request(0x10, frame);
        } catch (error) {
          failure = error;
        }
      }
    }
    status = failure == null
        ? 'STOP/DISARM transmitted; confirm disarm per module'
        : 'STOP/DISARM transmission incomplete: $failure';
    if (failure != null) session._note(ShowLogKind.error, status);
    stopping = false;
    session.notifyListeners();
  }

  /// Arms only the modules that hold the uploaded script.
  Future<bool> armScriptModules() {
    _beforeArming();
    return _armScriptModules();
  }

  Future<bool> _armScriptModules() =>
      _operation('Arm script modules', (epoch) async {
        if (session.armKeyLockout) throw StateError(armKeyLockoutMessage);
        if (uploaded.isEmpty) {
          throw StateError('Send the script to modules first');
        }
        await _forEachModule(uploaded.keys, epoch, 'ARM', _armOne);
      });

  /// Operator STOP ALL followed by a confirmed per-module disarm.
  Future<bool> stopAllAndDisarm() async {
    await emergencyStop();
    return disarmAll();
  }

  Future<bool> disarmModule(int uid) => _operation(
    'Disarm module',
    (epoch) => _disarmOne(uid, epoch),
    recovery: true,
    uid: uid,
  );

  /// Manual fire matches master_main.py's fire_unique(): one FIRE packet is
  /// transmitted and nothing waits on the module. The bridge's reply only
  /// means the packet went out over RF. FIRE is never retried.
  Future<bool> fire(int uid, int cue) => _operation(
    'Send fire cue $cue',
    (epoch) async {
      final module = session.modules[uid];
      if (!armed.contains(uid) ||
          module == null ||
          cue < 1 ||
          cue > module.cueCount ||
          running ||
          stepping) {
        throw StateError('Arm the selected module before firing a valid cue');
      }
      if (_clock.elapsedMilliseconds - _lastFireMs < 180) {
        throw StateError('Manual fire debounce is active');
      }
      _lastFireMs = _clock.elapsedMilliseconds;
      _check(epoch);
      await session._request(
        0x10,
        masterUnique(uid, 0x20, maskBytes(BigInt.one << (cue - 1))),
      );
      _check(epoch);
      lastFire = (uid: uid, cue: cue);
      lastFireAt = DateTime.now();
      firedCues.putIfAbsent(uid, () => {}).add(cue);
      tally.manualFire(uid);
      session._note(
        ShowLogKind.fire,
        'Manual fire sent (the module does not confirm it)',
        uid: uid,
        cue: cue,
      );
    },
    uid: uid,
    cue: cue,
  );

  void _requireDisarmed() {
    if (armed.isNotEmpty || running || stepping) {
      throw StateError('Disarm before maintenance or script upload');
    }
  }

  Future<bool> ping(
    int uid, {
    int count = 1,
  }) => _operation('Range/speed test', (epoch) async {
    _requireDisarmed();
    var received = 0;
    var total = 0;
    for (var i = 0; i < count.clamp(1, 100); i++) {
      _check(epoch);
      final watch = Stopwatch()..start();
      try {
        final token = bigEndian(ticks, 4);
        final reply = await session._queryModule(
          uid,
          0x7f,
          0x7f,
          frame: masterUnique(uid, 0x7f, token),
        );
        _check(epoch);
        if (!listEquals(reply.data, token)) {
          throw StateError('Ping token mismatch');
        }
        received++;
        total += watch.elapsedMilliseconds;
      } on TimeoutException {
        _check(epoch);
      }
      status =
          'Ping $received/${i + 1}, mean ${received == 0 ? "--" : total ~/ received} ms';
      session.notifyListeners();
    }
    session.values['Range test'] = status;
  });

  Future<bool> setModuleValue(int uid, int command, int value) =>
      _operation('Save module setting', (epoch) async {
        _requireDisarmed();
        final size = switch (command) {
          0x30 => 4,
          0x32 => 2,
          0x33 => 1,
          _ => throw ArgumentError('Unsupported setting'),
        };
        if (value < 0 ||
            value > (size == 4 ? 0xffffffff : (1 << (size * 8)) - 1) ||
            (command == 0x33 && value != 0 && (value < 74 || value > 100))) {
          throw ArgumentError('Invalid setting value');
        }
        await _ack(uid, command, epoch, bigEndian(value, size));
        session.modules[uid]?.seenInScan = false;
        uploaded.clear();
        document = null;
        session.values['Module setting'] =
            'Acknowledged. Rediscover on the new network/channel/UID.';
      });

  Future<bool> rawResistance(int uid) => _operation('Read raw ADC', (
    epoch,
  ) async {
    _requireDisarmed();
    final reply = await session._queryModule(
      uid,
      0x24,
      0x25,
      frame: masterUnique(uid, 0x24, [1]),
    );
    _check(epoch);
    final module = session.modules[uid]!;
    module.resistance = ResistanceSnapshot.parse(reply.data, module.cueCount);
    module.measuredAt = DateTime.now();
  });

  Future<bool> calibrate(int uid, int bank, List<(int, int)> points) =>
      _operation('Save resistance calibration', (epoch) async {
        _requireDisarmed();
        if (bank < 0 ||
            bank >= (session.modules[uid]!.cueCount + 7) ~/ 8 ||
            points.isEmpty ||
            points.length > 8 ||
            points.any(
              (p) => p.$1 < 0 || p.$1 > 65535 || p.$2 < 0 || p.$2 > 65535,
            )) {
          throw ArgumentError(
            'Use up to eight ADC mV / deci-ohm pairs in a valid bank',
          );
        }
        await _ack(uid, 0x26, epoch, [
          1,
          bank,
          points.length,
          for (final point in points) ...[
            ...bigEndian(point.$1, 2),
            ...bigEndian(point.$2, 2),
          ],
        ]);
        session.modules[uid]!.resistance = null;
      });

  /// Sends the cue hold time to every discovered module. Each module saves
  /// it and replies with the value it now uses; modules that don't confirm
  /// are listed in the error (no reply: field firmware before 0.3.1).
  Future<bool> pushFirePulse(int ms) => _operation('Send cue hold time', (
    epoch,
  ) async {
    _requireDisarmed();
    if (!session.supportsFirePulse) {
      throw StateError('Needs radio firmware usb-master-0.4.5 or newer');
    }
    if (ms < RadioSession.firePulseMinMs || ms > RadioSession.firePulseMaxMs) {
      throw ArgumentError(
        'Hold time must be ${RadioSession.firePulseMinMs}-'
        '${RadioSession.firePulseMaxMs} ms',
      );
    }
    final targets = session.fieldModules.where((m) => m.seenInScan).toList();
    if (targets.isEmpty) throw StateError('Scan for modules first');
    final failed = <String>[];
    for (final module in targets) {
      try {
        module.firePulseMs = await _firePulse(
          module.uid,
          epoch,
          bigEndian(ms, 2),
        );
        module.firePulseError = module.firePulseMs == ms
            ? null
            : 'Module kept ${module.firePulseMs} ms';
      } on ModuleRejection catch (error) {
        _check(epoch);
        module.firePulseError = switch (error.code) {
          1 => 'Armed',
          5 => 'Busy (script running)',
          3 => 'Value refused',
          _ => 'Rejected (code ${error.code})',
        };
      } catch (_) {
        _check(epoch);
        module.firePulseError = 'No reply (needs field firmware 0.3.1+)';
      }
      if (module.firePulseError != null) failed.add(module.id);
      session.notifyListeners();
    }
    if (failed.isNotEmpty) {
      throw StateError(
        'Hold time not confirmed by ${failed.length} module(s): '
        '${failed.join(', ')}',
      );
    }
  });

  Future<int> _firePulse(
    int uid,
    int epoch, [
    List<int> data = const [],
  ]) async {
    _check(epoch);
    final reply = await session._queryModule(
      uid,
      0x29,
      0x2a,
      frame: masterUnique(uid, 0x29, data),
    );
    _check(epoch);
    if (reply.data.length != 2) {
      throw const FormatException('Invalid hold time reply');
    }
    return readUnsigned(reply.data, 0, 2);
  }

  /// Lead time before a synchronized start: a base plus a share per module.
  int startLeadMs = 2000;
  int startLeadPerModuleMs = 4000;

  /// Whole-module upload attempts (each restarts with CLEAR).
  static const uploadAttempts = 3;

  Future<bool> uploadScript(
    ScriptDocument script,
  ) => _operation('Upload script', (epoch) async {
    _requireDisarmed();
    if (script.findings.any((f) => f.error) ||
        script.events.isEmpty ||
        script.auxiliaryCount != 0) {
      throw StateError('Fix script errors before upload');
    }
    final events = script.events.where((event) => !isHeld(event)).toList();
    if (events.isEmpty) throw StateError('Every position is held');
    final plan = <int, Map<int, BigInt>>{};
    for (final event in events) {
      final matches = session.fieldModules
          .where((m) => m.group == event.channel)
          .toList();
      if (matches.length != 1 ||
          !matches.single.seenInScan ||
          event.cue > matches.single.cueCount) {
        throw StateError(
          'Group ${event.channel} must identify one discovered module with cue ${event.cue}',
        );
      }
      final events = plan.putIfAbsent(matches.single.uid, () => {});
      events[event.timeMs] =
          (events[event.timeMs] ?? BigInt.zero) |
          (BigInt.one << (event.cue - 1));
    }
    if (plan.values.any((events) => events.length > 192)) {
      throw StateError('Field firmware permits 192 events per module');
    }
    tally.abandoned();
    uploaded.clear();
    _scriptStartSequence.clear();
    document = null;
    pausedAtMs = null;
    completed = false;
    scriptId = (ticks % 65535) + 1;
    try {
      for (final module in plan.entries) {
        final entries =
            module.value.entries.map((e) => (e.key, e.value)).toList()
              ..sort((a, b) => a.$1.compareTo(b.$1));
        late Map<String, String> info;
        for (var attempt = 1; ; attempt++) {
          try {
            // CLEAR empties the module's list, so a lost reply restarts the
            // whole module from here. A LOAD chunk is never resent on its
            // own: the field appends chunks without deduplication.
            await _ack(module.key, 0x70, epoch, bigEndian(scriptId!, 2));
            await Future<void>.delayed(updateSettle);
            for (var offset = 0; offset < entries.length; offset += 3) {
              final end = (offset + 3).clamp(0, entries.length);
              await _ack(
                module.key,
                0x71,
                epoch,
                [],
                scriptChunk(
                  module.key,
                  scriptId!,
                  offset ~/ 3,
                  entries.sublist(offset, end),
                ),
              );
              // Let the field finish repeating its ACK before the next frame.
              await Future<void>.delayed(updateSettle);
              status =
                  'Upload ${session.modules[module.key]!.id}: $end/${entries.length}';
              session.notifyListeners();
            }
            info = moduleInfo(
              (await session._queryModule(module.key, 0x52, 0x53)).data,
            );
            break;
          } on TimeoutException {
            _check(epoch);
            if (attempt >= uploadAttempts) rethrow;
            status =
                'Upload ${session.modules[module.key]!.id}: reply lost, '
                'restarting (try ${attempt + 1}/$uploadAttempts)';
            session.notifyListeners();
            await Future<void>.delayed(updateSettle);
          }
        }
        uploaded[module.key] = entries;
        _check(epoch);
        final reported = info['Script'] ?? '';
        final idText = scriptId!.toRadixString(16).padLeft(4, '0');
        final fields = reported.toLowerCase().split(RegExp(r'\s+'));
        if (!fields.contains('id=$idText') ||
            !fields.contains('entries=${entries.length}')) {
          throw StateError(
            'Module script readback does not match uploaded ID/event count',
          );
        }
        session.modules[module.key]!.info = info;
        session._note(
          ShowLogKind.action,
          'Script "${script.name}" sent and confirmed: '
          '${entries.length} events',
          uid: module.key,
        );
      }
      document = script;
      resend = _heldLive = false;
      final left = script.events.where(isHeld).toList();
      if (left.isNotEmpty) {
        session._note(
          ShowLogKind.warning,
          'Held, not sent: ${_cues(left)}. Treat as live.',
        );
      }
      stepIndex = 0;
    } catch (_) {
      uploaded.clear();
      scriptId = null;
      rethrow;
    }
  });

  Future<bool> clearScript() => _operation('Clear script', (epoch) async {
    _requireDisarmed();
    final targets = uploaded.keys.toList();
    tally.abandoned();
    document = null;
    resend = _heldLive = false;
    uploaded.clear();
    pausedAtMs = null;
    completed = false;
    for (final uid in targets) {
      await _ack(uid, 0x70, epoch, [0, 0]);
    }
    scriptId = null;
  });

  List<int> get eventTimes =>
      uploaded.values.expand((e) => e.map((e) => e.$1)).toSet().toList()
        ..sort();

  Future<bool> startScript({bool step = false, int offsetMs = 0}) => _operation(
    step ? 'Prepare step mode' : 'Start script',
    (epoch) async {
      if (document == null ||
          resend ||
          uploaded.isEmpty ||
          running ||
          stepping ||
          uploaded.keys.any((uid) => !armed.contains(uid)) ||
          offsetMs < 0 ||
          offsetMs > eventTimes.last) {
        throw StateError('Upload and arm every script module first');
      }
      stepIndex = eventTimes.indexWhere((time) => time >= offsetMs);
      completed = false;
      _endChase();
      final resuming = !step && pausedAtMs == offsetMs;
      if (resuming) {
        tally.resumed(offsetMs);
      } else {
        tally.abandoned();
      }
      session._note(
        ShowLogKind.action,
        step
            ? 'Step mode started: "${document!.name}"'
            : resuming
            ? 'Script resumed from ${_scriptTime(offsetMs)}'
            : 'Script started: "${document!.name}"'
                  '${offsetMs == 0 ? '' : ' from ${_scriptTime(offsetMs)}'}',
      );
      if (step) {
        pausedAtMs = null;
        lastStep = const [];
        stepping = true;
        return;
      }
      _runOffsetMs = offsetMs;
      for (var i = 0; i < 3; i++) {
        await _broadcast(0x75, epoch, bigEndian(ticks, 4));
      }
      // All modules receive one shared absolute start, allowing ACK latency.
      final delay = startLeadMs + uploaded.length * startLeadPerModuleMs;
      if (delay > 60000) {
        throw StateError('Too many modules for a synchronized start');
      }
      final start = (ticks + delay) & 0x3fffffff;
      _startMs = _clock.elapsedMilliseconds + delay - offsetMs;
      final zero = DateTime.now().add(Duration(milliseconds: delay - offsetMs));
      running = true;
      _scriptTimer = Timer.periodic(
        const Duration(milliseconds: 200),
        (_) => unawaited(_scriptHeartbeat(epoch)),
      );
      try {
        for (final uid in uploaded.keys) {
          final before = await _outputStatus(uid, epoch);
          _scriptStartSequence[uid] = before.fireSequence;
          // One with nothing left would stop at once and look like a fault.
          if (uploaded[uid]!.last.$1 < offsetMs) continue;
          await _broadcast(0x75, epoch, bigEndian(ticks, 4));
          if (_clock.elapsedMilliseconds >= _startMs + offsetMs - 1000) {
            throw StateError('Start deadline missed; script stopped');
          }
          _tallyStart(uid, before.fireSequence, zero, offsetMs: offsetMs);
          await _ack(uid, 0x72, epoch, [
            ...bigEndian(scriptId!, 2),
            ...bigEndian(delay, 2),
            ...bigEndian(offsetMs, 4),
            ...bigEndian(start, 4),
          ]);
          final started = await _outputStatus(uid, epoch);
          if (!started.armed ||
              !started.driverEnabled ||
              !started.scriptRunning) {
            throw StateError('Field module did not confirm script start');
          }
        }
        pausedAtMs = null;
        skippedOnPause = 0;
      } catch (_) {
        await emergencyStop();
        rethrow;
      }
    },
  );

  Future<AudioStatus> _boxStatus(int uid, int epoch) async {
    for (var attempt = 1; ; attempt++) {
      _check(epoch);
      try {
        final reply = await session._queryModule(
          uid,
          0x7c,
          0x7d,
          frame: moduleQuery(uid, 0x7c),
        );
        _check(epoch);
        return AudioStatus.parse(reply.data);
      } on TimeoutException {
        if (attempt >= statusAttempts) {
          throw StateError('The audio box did not answer');
        }
      }
    }
  }

  /// Leaves the box stopped and quiet with [file] loaded.
  Future<void> _prepareBox(int uid, String file, int epoch) async {
    final track = ShowAudio.trackOf(file);
    _endSoundCheck();
    soundCheckProblem = null;
    readyTrack = null;
    final before = await _boxStatus(uid, epoch);
    if (before.state == ShowState.playing || before.state == ShowState.paused) {
      await _ack(uid, 0x7b, epoch, const [], audioStop(uid, before.trackId));
    }
    if (before.state != ShowState.stopped || before.positionMs > 0) {
      await Future<void>.delayed(audioSettle);
      _check(epoch);
    }
    try {
      await _ack(uid, 0x79, epoch, const [], audioLoad(uid, track));
    } on ModuleRejection catch (error) {
      throw StateError(
        error.code == 3
            ? '$file is not on the audio box, or it can\'t be read. '
                  'Check the box\'s SD card'
                  '${track > 999 ? '. Names that aren\'t 001.wav to 999.wav '
                            'need audio-player 0.3.0 or later' : ''}'
            : 'The audio box could not load $file '
                  '(code ${error.code}). Check its player',
      );
    }
    final loaded = await _boxStatus(uid, epoch);
    if (loaded.trackId != track || loaded.state != ShowState.stopped) {
      throw StateError('The audio box did not confirm $file');
    }
    readyTrack = (uid: uid, track: track, lengthMs: loaded.lengthMs);
  }

  void _needIdle() {
    if (running || stepping || paused) {
      throw StateError('Stop the show first');
    }
    if (!bridgeSupportsChase(session.values['Firmware'])) {
      throw StateError(
        'The audio box needs radio firmware usb-master-0.4.7 or later',
      );
    }
  }

  /// Asks the box for [file] and its length, stopping anything it plays.
  Future<bool> checkFile(int uid, String file) =>
      _operation('Check $file', (epoch) async {
        _needIdle();
        await _prepareBox(uid, file, epoch);
      }, uid: uid);

  /// Plays [file] on its own. Modules ignore an audio box unless a show was
  /// started that follows it, so this can't fire anything; it is still
  /// refused while anything is armed.
  Future<bool> startSoundCheck(int uid, String file) =>
      _operation('Sound check, $file', (epoch) async {
        final track = ShowAudio.trackOf(file);
        _needIdle();
        if (armed.isNotEmpty) {
          throw StateError('Disarm every module before a sound check');
        }
        await _prepareBox(uid, file, epoch);
        // Set first: STOP must reach the box even if its reply is lost.
        soundCheck = (uid: uid, track: track, file: file);
        audioStatus = null;
        try {
          await _ack(uid, 0x7a, epoch, const [], audioPlay(uid, track));
          audioStatus = await _boxStatus(uid, epoch);
          _audioStatusAtMs = _clock.elapsedMilliseconds;
        } catch (_) {
          _endSoundCheck();
          if (supported && session._epoch == epoch) {
            try {
              await session._request(0x10, audioStop(uid, track));
            } catch (_) {
              // The first failure is the one to report.
            }
          }
          rethrow;
        }
        _soundMisses = 0;
        _soundTimer = Timer.periodic(
          const Duration(seconds: 1),
          (_) => _pollSoundCheck(epoch),
        );
      }, uid: uid);

  Future<bool> stopSoundCheck() => _operation('Stop sound check', (
    epoch,
  ) async {
    final box = soundCheck;
    if (box == null) return; // It ended by itself meanwhile.
    await _ack(box.uid, 0x7b, epoch, const [], audioStop(box.uid, box.track));
    _endSoundCheck();
  });

  /// Follows the sound check in the background, when nothing else is using
  /// the radio, like the automatic continuity check.
  void _pollSoundCheck(int epoch) {
    final box = soundCheck;
    if (box == null || session._epoch != epoch) {
      _endSoundCheck();
      return;
    }
    if (session.busy || stopping || session._autoCheck != null) {
      session.notifyListeners();
      return;
    }
    final check = _readSoundCheck(box, epoch);
    session._autoCheck = check;
    check.whenComplete(() {
      if (identical(session._autoCheck, check)) session._autoCheck = null;
    });
  }

  Future<void> _readSoundCheck(
    ({int uid, int track, String file}) box,
    int epoch,
  ) async {
    void over(String text, {bool problem = true}) {
      _endSoundCheck();
      status = text;
      if (problem) soundCheckProblem = text;
    }

    try {
      final reply = await session._queryModule(
        box.uid,
        0x7c,
        0x7d,
        frame: moduleQuery(box.uid, 0x7c),
      );
      if (session._epoch != epoch || soundCheck != box) return;
      final audio = AudioStatus.parse(reply.data);
      _soundMisses = 0;
      audioStatus = audio;
      _audioStatusAtMs = _clock.elapsedMilliseconds;
      if (audio.trackId != box.track) {
        over('The audio box is playing another file');
      } else if (audio.state == ShowState.ended) {
        over('Sound check finished', problem: false);
      } else if (audio.state == ShowState.stopped) {
        over('The audio box stopped the music. Check its player');
      }
    } catch (_) {
      if (session._epoch != epoch || soundCheck != box) return;
      if (++_soundMisses >= audioMissLimit) {
        over('The audio box stopped answering; it may still be playing');
      }
    } finally {
      session.notifyListeners();
    }
  }

  /// Starts the uploaded show following an audio box: every module gets a
  /// chase START naming [boxUid] and [file]'s number, then the box is told to
  /// play. Cues fire on the music's position, [audioOffsetMs] later
  /// (negative: earlier). Firmware that does not follow an audio box is
  /// refused before anything is sent; a module that still answers a chase
  /// START with a plain ACK (it would run on its own clock) is stopped.
  Future<bool> startChase({
    required int boxUid,
    required String file,
    int audioOffsetMs = 0,
  }) => _operation('Start show with audio', (epoch) async {
    if (document == null ||
        resend ||
        uploaded.isEmpty ||
        running ||
        stepping ||
        uploaded.keys.any((uid) => !armed.contains(uid))) {
      throw StateError('Upload and arm every script module first');
    }
    if (!bridgeSupportsChase(session.values['Firmware'])) {
      throw StateError(
        'Following an audio box needs bridge firmware usb-master-0.4.7 or later',
      );
    }
    if (uploaded.containsKey(boxUid)) {
      throw StateError('The audio box cannot also be a script module');
    }
    final trackId = ShowAudio.trackOf(file);
    for (final uid in uploaded.keys) {
      final module = session.modules[uid];
      final info = module?.info ?? const <String, String>{};
      if (!moduleSupportsChase(info['App'], info['Firmware'])) {
        throw StateError(
          '${module?.id ?? uid} runs ${info['App'] ?? '?'} '
          '${info['Firmware'] ?? '?'}; following an audio box needs '
          'field-module 0.3.3 or nrf-dummy 0.2.3 or later',
        );
      }
    }
    // Built first: a bad box UID or offset fails before anything is sent.
    final starts = {
      for (final uid in uploaded.keys)
        uid: scriptStartChase(uid, scriptId!, boxUid, trackId, audioOffsetMs),
    };
    final play = audioPlay(boxUid, trackId);
    // A box still playing this track would set the show off part-way through
    // as soon as a module started listening.
    await _prepareBox(boxUid, file, epoch);
    tally.abandoned();
    session._note(
      ShowLogKind.action,
      'Script started with $file: '
      '"${document!.name}"'
      '${audioOffsetMs == 0 ? '' : ', cues $audioOffsetMs ms from the music'}',
    );
    stepIndex = 0;
    completed = false;
    pausedAtMs = null;
    skippedOnPause = 0;
    _runOffsetMs = 0;
    chase = (uid: boxUid, track: trackId);
    audioStatus = null;
    chaseUnfired = 0;
    _audioMisses = 0;
    _chaseTicks = 0;
    _chaseLive = false;
    running = true;
    // Modules need the bridge heartbeat while they wait for the music.
    _scriptTimer = Timer.periodic(
      const Duration(milliseconds: 200),
      (_) => unawaited(_scriptHeartbeat(epoch)),
    );
    final begun = _clock.elapsedMilliseconds;
    void inTime() {
      if (_clock.elapsedMilliseconds - begun > chaseStartBudgetMs) {
        throw StateError('Start took too long; show stopped');
      }
    }

    try {
      for (final uid in uploaded.keys) {
        final id = session.modules[uid]?.id ?? '$uid';
        final before = await _outputStatus(uid, epoch);
        _scriptStartSequence[uid] = before.fireSequence;
        inTime();
        _tallyStart(
          uid,
          before.fireSequence,
          null,
          musicOffsetMs: audioOffsetMs,
        );
        final code = await _ackCode(uid, 0x72, epoch, starts[uid]!);
        if (code == 0x00) {
          // Firmware without chase mode starts on its own clock.
          await _ack(uid, 0x73, epoch, bigEndian(scriptId!, 2));
          throw StateError(
            '$id started without following the audio box; stopped',
          );
        }
        if (code != 0x06) {
          throw StateError('$id did not accept the show (code $code)');
        }
        final started = await _outputStatus(uid, epoch);
        if (!started.armed ||
            !started.driverEnabled ||
            !started.scriptRunning) {
          throw StateError('Field module did not confirm script start');
        }
      }
      inTime();
      await _ack(boxUid, 0x7a, epoch, const [], play);
      _audioStatusAtMs = _clock.elapsedMilliseconds;
      // Until the box first reports, the music is taken to start now.
      tally.music(0, DateTime.now());
      _chaseLive = true;
    } catch (_) {
      await emergencyStop();
      rethrow;
    }
  });

  /// One box status read during a chase run. The modules follow the box's
  /// SHOW_TIME on their own; this only tells the app where the show is and
  /// when it is over.
  Future<void> _checkAudio(int epoch) async {
    final box = chase!;
    final AudioStatus audio;
    try {
      _check(epoch);
      final reply = await session._queryModule(
        box.uid,
        0x7c,
        0x7d,
        frame: moduleQuery(box.uid, 0x7c),
      );
      _check(epoch);
      audio = AudioStatus.parse(reply.data);
    } on TimeoutException {
      if (++_audioMisses >= audioMissLimit) {
        throw StateError('Audio box stopped answering');
      }
      return;
    }
    _audioMisses = 0;
    if (audio.trackId != box.track) {
      throw StateError('Audio box is playing another file');
    }
    audioStatus = audio;
    _audioStatusAtMs = _clock.elapsedMilliseconds;
    if (audio.state == ShowState.playing) {
      tally.music(audio.positionMs, DateTime.now());
    }
    switch (audio.state) {
      case ShowState.playing || ShowState.paused:
        return;
      case ShowState.stopped:
        throw StateError('Audio box stopped the music');
      case ShowState.ended:
        await _finishChase(epoch);
    }
  }

  /// The track ended: the modules stopped on its last SHOW_TIME. STOP makes
  /// sure, then each module's fire counter says how many cues fired.
  Future<void> _finishChase(int epoch) async {
    final stop = bigEndian(scriptId!, 2);
    for (var i = 0; i < 3; i++) {
      await _broadcast(0x73, epoch, stop);
    }
    var unfired = 0;
    for (final module in uploaded.entries) {
      final output = await _outputStatus(module.key, epoch);
      final fired =
          (output.fireSequence -
              (_scriptStartSequence[module.key] ?? output.fireSequence)) &
          0xffffffff;
      if (fired > module.value.length) {
        throw StateError(
          '${session.modules[module.key]!.id} reported more outputs than scheduled',
        );
      }
      unfired += module.value.length - fired;
    }
    chaseUnfired = unfired;
    await _finishRun();
  }

  static String _scriptTime(int ms) =>
      '${ms ~/ 60000}:${(ms % 60000 / 1000).toStringAsFixed(1).padLeft(4, '0')}';

  void _tallyStart(
    int uid,
    int sequence,
    DateTime? zero, {
    int offsetMs = 0,
    int? musicOffsetMs,
  }) {
    final group = session.modules[uid]?.group;
    final descriptions = {
      for (final event in document!.events)
        if (event.channel == group) (event.timeMs, event.cue): event.label,
    };
    tally.started(
      uid,
      events: [
        for (final event in uploaded[uid]!)
          if (event.$1 >= offsetMs) event,
      ],
      sequence: sequence,
      zero: zero,
      describe: (time, cue) => descriptions[(time, cue)] ?? '',
      musicOffsetMs: musicOffsetMs,
    );
  }

  Future<void> _scriptHeartbeat(int epoch) async {
    if (_heartbeatBusy || !running) return;
    _heartbeatBusy = true;
    try {
      await _broadcast(0x74, epoch, [
        ...bigEndian(scriptId!, 2),
        ...bigEndian(elapsedMs.clamp(0, 0xffffffff), 4),
      ]);
      if (_holding) {
        session.notifyListeners();
        return;
      }
      if (chase != null) {
        if (_chaseLive && ++_chaseTicks % audioStatusEvery == 0) {
          await _checkAudio(epoch);
        }
        session.notifyListeners();
        return;
      }
      if (elapsedMs > eventTimes.last + 1000) {
        for (final module in uploaded.entries) {
          final output = await _outputStatus(module.key, epoch);
          // A run started at an offset only fires the events from there on.
          final remaining = module.value
              .where((entry) => entry.$1 >= _runOffsetMs)
              .length;
          final expected =
              ((_scriptStartSequence[module.key] ?? output.fireSequence) +
                  remaining) &
              0xffffffff;
          if (output.fireSequence != expected ||
              (remaining > 0 && output.lastFireMask != module.value.last.$2)) {
            throw StateError(
              '${session.modules[module.key]!.id} did not confirm every script output',
            );
          }
        }
        await _finishRun();
        return;
      }
      session.notifyListeners();
    } catch (error) {
      if (supported) await emergencyStop('Script heartbeat failed: $error');
      invalidate();
      status = 'Script heartbeat failed: $error';
      session.notifyListeners();
    } finally {
      _heartbeatBusy = false;
    }
  }

  /// Stops every script module's scheduler while leaving it armed: STOP is
  /// broadcast first so all modules halt together, then each one confirms.
  Future<void> _haltScript(int epoch) async {
    _scriptTimer?.cancel();
    _scriptTimer = null;
    while (_heartbeatBusy) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    try {
      final stop = bigEndian(scriptId!, 2);
      for (var i = 0; i < 3; i++) {
        await _broadcast(0x73, epoch, stop);
      }
      for (final uid in uploaded.keys) {
        await _ack(uid, 0x73, epoch, stop);
      }
    } catch (_) {
      await emergencyStop();
      rethrow;
    }
  }

  /// Pauses a timed run. Each module's fire counter says exactly which events
  /// it fired, so the resume point always lies after every fired event: a
  /// resumed run never fires an event twice.
  Future<bool> pauseScript() => _operation('Pause script', (epoch) async {
    if (!running) throw StateError('No script is running');
    if (chase != null) {
      // The music sets the show's time; a resume could not line up with it.
      throw StateError('A show following the audio box cannot be paused');
    }
    await _haltScript(epoch);
    final stoppedAt = elapsedMs;
    running = false;
    tally.pausing = true;
    var after = _runOffsetMs; // resume no earlier than this
    var before = 1 << 31; // nor later than the first unfired event
    final unfired = <int>[];
    try {
      for (final module in uploaded.entries) {
        final output = await _outputStatus(module.key, epoch);
        final events = module.value;
        var first = events.indexWhere((entry) => entry.$1 >= _runOffsetMs);
        if (first < 0) first = events.length;
        final fired =
            (output.fireSequence -
                (_scriptStartSequence[module.key] ?? output.fireSequence)) &
            0xffffffff;
        final next = first + fired;
        if (next > events.length) {
          throw StateError(
            '${session.modules[module.key]!.id} reported more outputs than scheduled',
          );
        }
        if (next > first) after = math.max(after, events[next - 1].$1 + 1);
        if (next < events.length) before = math.min(before, events[next].$1);
        unfired.addAll(events.skip(next).map((entry) => entry.$1));
      }
    } catch (_) {
      await emergencyStop();
      rethrow;
    } finally {
      tally.pausing = false;
    }
    final resume = after <= before ? stoppedAt.clamp(after, before) : after;
    skippedOnPause = unfired.where((time) => time < resume).length;
    if (unfired.every((time) => time < resume)) {
      // Nothing left to resume: the run is over, so disarm as on completion.
      completed = true;
      pausedAtMs = null;
      tally.abandoned();
      session._note(ShowLogKind.action, 'Script finished');
      try {
        await _disarmEverything(epoch);
      } catch (_) {
        await emergencyStop();
        rethrow;
      }
      return;
    }
    pausedAtMs = resume;
    session._note(
      ShowLogKind.action,
      'Script paused at ${_scriptTime(resume)}',
    );
  });

  /// Ends the run (timed, paused or stepped) without disarming; Start then
  /// begins again from the first event.
  Future<bool> stopScript() => _operation('Stop script', (epoch) async {
    if (!running && !paused && !stepping) {
      throw StateError('No script is running');
    }
    session._note(ShowLogKind.action, 'Script stopped');
    tally.abandoned();
    if (running) await _haltScript(epoch);
    running = false;
    stepping = false;
    lastStep = const [];
    pausedAtMs = null;
    skippedOnPause = 0;
    _endHolds();
    final box = chase;
    _endChase();
    if (box != null) {
      // The modules are already stopped; now the music.
      await _ack(box.uid, 0x7b, epoch, const [], audioStop(box.uid, box.track));
    }
  });

  Future<bool> nextStep() => _operation('Step event', (epoch) async {
    final times = eventTimes;
    if (!stepping ||
        stepIndex >= times.length ||
        uploaded.keys.any((uid) => !armed.contains(uid))) {
      throw StateError('Step mode is not ready');
    }
    final events = stepEvents();
    // Consume before send: a partial transmission must never replay this event.
    final time = times[stepIndex++];
    try {
      for (final module in uploaded.entries.where(
        (m) => m.value.any((e) => e.$1 == time),
      )) {
        _check(epoch);
        final before = await _outputStatus(module.key, epoch);
        final expectedMask = module.value
            .where((entry) => entry.$1 == time)
            .fold(BigInt.zero, (mask, entry) => mask | entry.$2);
        await session._request(
          0x10,
          masterUnique(module.key, 0x76, [
            ...bigEndian(scriptId!, 2),
            ...bigEndian(time, 4),
          ]),
        );
        final after = await _outputStatus(module.key, epoch);
        if (after.fireSequence != ((before.fireSequence + 1) & 0xffffffff) ||
            after.lastFireMask != expectedMask) {
          throw StateError('Field output did not confirm script step');
        }
        for (final cue in ScriptTally.cuesOf(expectedMask)) {
          session._note(
            ShowLogKind.fire,
            'Fired by a script step, confirmed',
            uid: module.key,
            cue: cue,
          );
        }
      }
      session.values['Last script step'] = '$time ms output confirmed';
      lastStep = events;
      if (stepIndex >= times.length) {
        // Still armed: the operator disarms when it is safe.
        stepping = false;
        completed = true;
        session._note(
          ShowLogKind.action,
          'Step mode finished: all ${times.length} steps fired',
        );
      }
    } catch (_) {
      await emergencyStop();
      rethrow;
    }
  });

  /// Moves past the next step without firing it, such as a cue that can't
  /// be fired safely. It can't be gone back to.
  Future<bool> skipStep() => _operation('Skip step', (epoch) async {
    final times = eventTimes;
    if (!stepping || stepIndex >= times.length) {
      throw StateError('Step mode is not ready');
    }
    final events = stepEvents();
    stepIndex++;
    session._note(
      ShowLogKind.action,
      'Step $stepIndex of ${times.length} skipped, not fired: '
      '${_cues(events)}',
    );
    if (stepIndex >= times.length) {
      stepping = false;
      completed = true;
      session._note(
        ShowLogKind.action,
        'Step mode finished: all ${times.length} steps done',
      );
    }
  });

  // ---------------------------------------------------------------- Updates

  /// Field OTA chunks. 80 bytes fits even a worst-case escaped NFCP frame in
  /// the USB MTU. The field ACKs a repeated chunk without rewriting it, so a
  /// lost RF reply is retried; the field drops a transfer idle for 8 s, which
  /// [updateAttempts] × [updateAckTimeout] stays inside.
  static const updateChunk = 80;
  static const updateAttempts = 5;

  /// Realignments allowed per file after an out-of-step WRITE, and how far
  /// each one rewinds.
  static const maxResyncs = 20;
  static const resyncChunks = 4;
  Duration updateAckTimeout = const Duration(milliseconds: 1200);

  /// Wait between attempts to reopen the radio after it restarts.
  Duration reconnectDelay = const Duration(seconds: 2);

  /// The field module sends every reply three times, 20 ms apart, and cannot
  /// receive meanwhile. A chunk sent straight after the first ACK copy is lost
  /// and a later copy is taken as its ACK, so wait for the repeats to finish.
  Duration updateSettle = const Duration(milliseconds: 100);

  /// Time a field module needs to restart before it answers INFO.
  Duration rebootDelay = const Duration(seconds: 3);

  /// Transfer progress 0–1 for the Firmware page; null when no update runs.
  double? updateProgress;
  bool _cancelUpdate = false;

  /// Outcome per module UID of the last field firmware update.
  final firmwareResults = <int, String>{};

  /// Outcome of the last radio bridge update; survives the radio's restart.
  String? bridgeUpdateResult;

  void cancelUpdate() {
    _cancelUpdate = true;
    session.notifyListeners();
  }

  void _checkUpdate(int epoch) {
    _check(epoch);
    if (_cancelUpdate) throw StateError('Update cancelled');
  }

  Future<void> _ackWithRetry(
    int uid,
    int command,
    int epoch,
    List<int> data, [
    List<int>? frame,
  ]) async {
    for (var attempt = 1; ; attempt++) {
      _checkUpdate(epoch);
      try {
        await _ack(uid, command, epoch, data, frame, updateAckTimeout);
        await Future<void>.delayed(updateSettle);
        return;
      } on TimeoutException {
        if (attempt >= updateAttempts) rethrow;
      }
    }
  }

  Future<void> _sendModuleFile(
    int uid,
    String path,
    List<int> bytes,
    int epoch,
    void Function(int sent) progress,
  ) async {
    if (bytes.isEmpty || bytes.length > 256 * 1024) {
      throw ArgumentError('Module files must be 1 byte to 256 KiB');
    }
    final transfer = ticks & 65535;
    final begin = otaBegin(uid, transfer, path, bytes);
    await _ackWithRetry(uid, 0x60, epoch, const [], begin);
    try {
      var offset = 0;
      var resyncs = 0;
      while (offset < bytes.length) {
        final end = (offset + updateChunk).clamp(0, bytes.length);
        try {
          await _ackWithRetry(uid, 0x61, epoch, [
            ...bigEndian(transfer, 2),
            ...bigEndian(offset, 4),
            ...bytes.sublist(offset, end),
          ]);
        } on ModuleRejection catch (rejection) {
          // WRITE ACKs carry no offset. A late ACK for a re-sent chunk can be
          // taken as the next chunk's ACK, leaving the module behind; it then
          // rejects the gap (code 3). It only writes at its exact offset and
          // re-ACKs chunks it already has, so rewind and resend to realign.
          if (rejection.code != 3 || offset == 0 || ++resyncs > maxResyncs) {
            rethrow;
          }
          offset = (offset - resyncChunks * updateChunk).clamp(0, offset);
          continue;
        }
        progress(end);
        offset = end;
      }
      // END checks size and checksum before the field replaces the file.
      var endReplyLost = false;
      for (var attempt = 1; ; attempt++) {
        _checkUpdate(epoch);
        try {
          await _ack(
            uid,
            0x62,
            epoch,
            bigEndian(transfer, 2),
            null,
            updateAckTimeout,
          );
          break;
        } on TimeoutException {
          endReplyLost = true;
          if (attempt >= updateAttempts) rethrow;
        } on StateError {
          _checkUpdate(epoch);
          // A finished transfer rejects a repeated END: the first END was
          // applied and only its ACK was lost. The restart check confirms.
          if (!endReplyLost) rethrow;
          break;
        }
      }
    } catch (_) {
      if (supported) {
        try {
          await session._request(
            0x10,
            masterUnique(uid, 0x63, bigEndian(transfer, 2)),
          );
        } catch (_) {
          /* Preserve original transfer error. */
        }
      }
      rethrow;
    }
  }

  Future<bool> updateModule(int uid, String path, List<int> bytes) =>
      _operation('Update module file', (epoch) async {
        _requireDisarmed();
        _cancelUpdate = false;
        await _sendModuleFile(uid, path, bytes, epoch, (sent) {
          status = 'Module update: $sent/${bytes.length} bytes';
          session.notifyListeners();
        });
      });

  /// Whether [path] is firmware for this kind of board. A field module's file
  /// on an audio box, or the other way round, could stop it working.
  static bool takesFile(FieldModule? module, String path) {
    final name = path.split('/').last.toLowerCase();
    final box = module?.isAudioBox ?? false;
    if (name.startsWith('field_')) return !box;
    if (name.startsWith('audio_') || name.startsWith('player_')) return box;
    return true; // Shared by both.
  }

  /// Sends [bytes] as [path] to each module, reboots it and confirms it comes
  /// back as the firmware for its kind of board with its outputs disarmed. A failed module does
  /// not stop the others; cancelling or losing the radio does.
  Future<bool> updateModuleFirmware(
    List<int> uids,
    String path,
    List<int> bytes,
  ) => _operation('Field firmware update', (epoch) async {
    _requireDisarmed();
    if (uids.isEmpty) throw ArgumentError('Select at least one module');
    if (uids.any((uid) => !takesFile(session.modules[uid], path))) {
      throw StateError('$path is not for every board selected');
    }
    if (path.split('/').last.startsWith('audio_main.') &&
        !isWholeAudioFirmware(bytes)) {
      // Next to other versions of its separate files it may not start.
      throw StateError(
        'This audio box firmware comes in several files. Install it with USB '
        'install, or use version 0.2.7 or later',
      );
    }
    otaBegin(uids.first, 0, path, bytes); // Validate the path up front.
    _cancelUpdate = false;
    firmwareResults.removeWhere((uid, _) => uids.contains(uid));
    var failed = 0;
    try {
      for (var index = 0; index < uids.length; index++) {
        final uid = uids[index];
        final module = session.modules[uid];
        final name = module == null
            ? '0x${uid.toRadixString(16)}'
            : module.isAudioBox
            ? 'audio box'
            : 'group ${module.group}';
        final before = module?.info['Firmware'];
        try {
          await _sendModuleFile(uid, path, bytes, epoch, (sent) {
            final percent = sent * 100 ~/ bytes.length;
            updateProgress = (index + sent / bytes.length) / uids.length;
            status = 'Updating $name (${index + 1}/${uids.length}): $percent%';
            firmwareResults[uid] = 'Sending $percent%';
            session.notifyListeners();
          });
          firmwareResults[uid] = 'Stored; restarting…';
          status = 'Restarting $name…';
          session.notifyListeners();
          final after = await _rebootAndVerify(uid, epoch);
          firmwareResults[uid] = before == null || before == after
              ? 'Installed • firmware $after'
              : 'Updated • $before → $after';
        } catch (error) {
          firmwareResults[uid] = 'Failed: $error';
          if (_cancelUpdate || session._epoch != epoch || !supported) rethrow;
          failed++;
        }
        session.notifyListeners();
      }
    } finally {
      updateProgress = null;
    }
    if (failed > 0) {
      throw StateError('$failed of ${uids.length} module(s) not updated');
    }
  });

  Future<String> _rebootAndVerify(int uid, int epoch) async {
    try {
      await _ack(uid, 0x64, epoch, const [], null, updateAckTimeout);
    } on TimeoutException {
      // The module resets right after its ACK, which can beat the RF reply.
    }
    session.modules[uid]?.seenInScan = false;
    uploaded.clear(); // A restarted module has lost any uploaded script.
    document = null;
    await Future<void>.delayed(rebootDelay);
    late Map<String, String> info;
    for (var attempt = 1; ; attempt++) {
      _check(epoch);
      try {
        final reply = await session._queryModule(
          uid,
          0x52,
          0x53,
          timeout: updateAckTimeout * 2,
        );
        info = moduleInfo(reply.data);
        break;
      } on TimeoutException {
        if (attempt >= updateAttempts) {
          throw StateError('Module did not answer after restarting');
        }
      }
    }
    final box = session.modules[uid]?.isAudioBox ?? false;
    if (info['App'] != (box ? 'audio-box' : 'field-module')) {
      throw StateError('Restarted module reports "${info['App']}"');
    }
    final module = session.modules[uid];
    module?.info = info;
    module?.seenInScan = true; // It answered by unique ID after the restart.
    if ((await _outputStatus(uid, epoch)).armed) {
      throw StateError('Module restarted ARMED');
    }
    return info['Firmware'] ?? 'unknown';
  }

  Future<void> _sendBridgeFile(
    String name,
    List<int> bytes,
    int epoch,
    void Function(int sent) progress,
  ) async {
    final filename = name.codeUnits;
    await session._request(0x32, [
      filename.length,
      ...filename,
      ...bigEndian(bytes.length, 4),
      ...bigEndian(crc16(bytes), 2),
    ]);
    for (var offset = 0; offset < bytes.length; offset += 48) {
      final end = (offset + 48).clamp(0, bytes.length);
      for (var attempt = 1; ; attempt++) {
        _checkUpdate(epoch);
        try {
          // Bridge 0.4.1 ACKs a repeated chunk without writing it again.
          await session._request(0x33, [
            ...bigEndian(offset, 4),
            ...bytes.sublist(offset, end),
          ]);
          break;
        } on TimeoutException {
          if (attempt >= 3) rethrow;
        }
      }
      progress(end);
    }
    _checkUpdate(epoch);
    // END verifies length and CRC before the bridge replaces the file.
    await session._request(0x34);
  }

  Future<bool> updateBridge(String name, List<int> bytes) =>
      _operation('Update bridge file', (epoch) async {
        _requireDisarmed();
        if (!(bridgeFirmwareFiles.contains(name) ||
                name == 'nrf_bridge_config.py') ||
            bytes.isEmpty ||
            bytes.length > 256 * 1024) {
          throw ArgumentError('Unsupported bridge filename or file size');
        }
        _cancelUpdate = false;
        await _sendBridgeFile(name, bytes, epoch, (sent) {
          status = 'Bridge update: $sent/${bytes.length} bytes';
          session.notifyListeners();
        });
      });

  /// Installs bridge firmware files, restarts the radio and reconnects.
  /// The radio keeps a new bundle only once this app opens a session with
  /// it; otherwise it restores the previous bundle at its next start.
  Future<bool> updateBridgeFirmware(Map<String, List<int>> files) async {
    final unknown = files.keys.where((n) => !bridgeFirmwareFiles.contains(n));
    if (unknown.isNotEmpty) {
      bridgeUpdateResult = 'Not a radio firmware file: ${unknown.join(', ')}';
      session.notifyListeners();
      return false;
    }
    final names = [
      for (final name in bridgeFirmwareFiles)
        if (files.containsKey(name)) name,
    ];
    final bundle = files['usb_master_bundle.mpy'];
    final expected = bundle == null ? null : embeddedBridgeVersion(bundle);
    final total = files.values.fold<int>(0, (sum, f) => sum + f.length);
    bridgeUpdateResult = null;
    final stored = await _operation('Radio firmware update', (epoch) async {
      _requireDisarmed();
      if (names.isEmpty) throw ArgumentError('Choose radio firmware files');
      for (final name in names) {
        if (files[name]!.isEmpty || files[name]!.length > 256 * 1024) {
          throw ArgumentError('$name must be 1 byte to 256 KiB');
        }
      }
      _cancelUpdate = false;
      var done = 0;
      try {
        for (final name in names) {
          final bytes = files[name]!;
          await _sendBridgeFile(name, bytes, epoch, (sent) {
            updateProgress = (done + sent) / total;
            status = 'Radio update: $name ${sent * 100 ~/ bytes.length}%';
            session.notifyListeners();
          });
          done += bytes.length;
        }
      } finally {
        updateProgress = null;
      }
    });
    if (!stored) {
      bridgeUpdateResult = status;
      session.notifyListeners();
      return false;
    }
    bridgeUpdateResult = 'Files stored. Restarting the radio…';
    session.notifyListeners();
    try {
      // The bridge replies, then resets about 150 ms later.
      await session._request(0x31);
    } catch (_) {
      /* The reset can beat the reply; reconnecting below tells. */
    }
    await session.disconnect();
    final connected = await session.reconnect(delay: reconnectDelay);
    final running = session.values['Firmware'];
    if (!connected) {
      bridgeUpdateResult =
          'Files stored, but the radio did not reconnect. Reconnect it from '
          'Radio; it keeps the update once the app connects.';
    } else if (expected != null && running != expected) {
      bridgeUpdateResult = 'Radio restarted with $running, not $expected.';
    } else {
      bridgeUpdateResult = 'Radio updated • running $running';
    }
    session.notifyListeners();
    return connected && (expected == null || running == expected);
  }

  Future<bool> rebootModule(int uid) =>
      _operation('Reboot module', (epoch) async {
        _requireDisarmed();
        await _ack(uid, 0x64, epoch);
        session.modules[uid]?.seenInScan = false;
        uploaded.clear();
        document = null;
      });

  Future<bool> bridgeCommand(int command, [List<int> payload = const []]) =>
      _operation('Radio operation', (epoch) async {
        _requireDisarmed();
        if (![0x12, 0x13, 0x14, 0x16, 0x31].contains(command)) {
          throw ArgumentError('Unsupported radio operation');
        }
        final reply = await session._request(command, payload);
        _check(epoch);
        if (command == 0x14) {
          session.values['Channel scan'] = parseChannelScan(reply.payload);
        } else if (command == 0x31) {
          await session.disconnect();
          return;
        } else {
          session.values = {
            ...session.values,
            ...bridgeInfo((await session._request(3)).payload),
            ...bridgeStats((await session._request(0x15)).payload),
          };
          if (command == 0x12 || command == 0x13) {
            session.modules.clear();
            uploaded.clear();
            document = null;
          }
        }
      });
}

String parseChannelScan(List<int> data) {
  if (data.isEmpty || data.length != 1 + data[0] * 10) {
    throw const FormatException('Invalid channel scan');
  }
  int signed(int offset) {
    final value = readUnsigned(data, offset, 2);
    return value >= 32768 ? value - 65536 : value;
  }

  return [
    for (var i = 1; i < data.length; i += 10)
      'CH ${data[i]}: avg ${signed(i + 1)} dBm, peak ${signed(i + 5)} dBm, score ${data[i + 9]}',
  ].join('\n');
}
