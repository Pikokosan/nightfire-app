import 'package:flutter/material.dart';

import '../controller/radio_session.dart';
import '../controller/show_audio_check.dart';
import '../scripts/script_document.dart';

/// Runs a loaded script: send it to the modules, arm, then start, pause,
/// resume and stop it, with disarm and STOP ALL always at hand.
class ScriptRunnerPanel extends StatefulWidget {
  const ScriptRunnerPanel({
    super.key,
    required this.session,
    required this.script,
  });
  final RadioSession? session;
  final ScriptDocument? script;

  @override
  State<ScriptRunnerPanel> createState() => _ScriptRunnerPanelState();
}

String formatScriptTime(int ms) {
  final negative = ms < 0;
  final total = ms.abs();
  final minutes = total ~/ 60000;
  final seconds = (total % 60000) / 1000;
  return '${negative ? '-' : ''}$minutes:${seconds.toStringAsFixed(1).padLeft(4, '0')}';
}

class _ScriptRunnerPanelState extends State<ScriptRunnerPanel> {
  Future<void> _run(Future<dynamic> Function() action) async {
    try {
      await action();
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$error')));
      }
    }
  }

  Future<void> _startAtOffset(MasterController master) async {
    final controller = TextEditingController(text: '0');
    final text = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Start at offset'),
        content: TextField(
          controller: controller,
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(labelText: 'Seconds into script'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: const Text('Start'),
          ),
        ],
      ),
    );
    final seconds = double.tryParse(text?.trim() ?? '');
    if (seconds == null || seconds < 0) return;
    await master.startScript(offsetMs: (seconds * 1000).round());
  }

  /// One cue on a line: what it is, then where and how it's aimed.
  static String _cueLine(ScriptEvent event) =>
      'Group ${event.channel} • cue ${event.cue}'
      '${event.label.isEmpty ? '' : ' — ${event.label}'}';

  /// What fires next, the button that fires it, and what fired last.
  Widget _stepPanel(MasterController master, bool busy, ThemeData theme) {
    final total = master.eventTimes.length;
    final next = master.stepEvents();
    final done = next.isEmpty;
    final canStep = master.stepping && !busy && !done && !master.stopping;
    return Container(
      key: const Key('step-panel'),
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        border: Border.all(color: Colors.deepOrange.shade400, width: 2),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            done
                ? 'All $total steps done'
                : 'Step ${master.stepIndex + 1} of $total • '
                      '${formatScriptTime(master.eventTimes[master.stepIndex])} '
                      'in the script',
            key: const Key('step-heading'),
            style: theme.textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          if (done && master.armed.isNotEmpty)
            const Text(
              'The modules are still armed. Disarm them when it is safe.',
              style: TextStyle(color: Colors.amber),
            )
          else
            for (final event in next)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Text(_cueLine(event), style: theme.textTheme.bodyLarge),
              ),
          if (!done) ...[
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    key: const Key('fire-next'),
                    onPressed: canStep ? () => _run(master.nextStep) : null,
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.red.shade700,
                      foregroundColor: Colors.white,
                      minimumSize: const Size.fromHeight(88),
                      textStyle: theme.textTheme.headlineSmall,
                    ),
                    icon: const Icon(Icons.local_fire_department, size: 32),
                    label: Text(
                      next.length == 1
                          ? 'FIRE NEXT'
                          : 'FIRE NEXT (${next.length} cues)',
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                OutlinedButton.icon(
                  key: const Key('skip-step'),
                  onPressed: canStep ? () => _run(master.skipStep) : null,
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(120, 88),
                  ),
                  icon: const Icon(Icons.redo),
                  label: const Text('Skip'),
                ),
              ],
            ),
          ],
          if (master.lastStep.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text(
              'Last fired: ${master.lastStep.map(_cueLine).join('; ')}',
              key: const Key('last-step'),
              style: theme.textTheme.bodySmall,
            ),
          ],
        ],
      ),
    );
  }

  /// A button for each position: hold it, or release it before arming.
  Widget _positions(
    MasterController master,
    ScriptDocument script,
    bool busy,
    ThemeData theme,
  ) {
    final live = master.holdsAreLive;
    final ready = !busy && !master.stopping;
    final notes = <String>{};
    final buttons = <Widget>[];
    for (final (:name, :cues) in MasterController.positionsOf(script)) {
      final held = master.held.contains(MasterController.positionKey(name));
      final unsupported = live && !held ? master.holdBlocked(name) : null;
      if (unsupported != null) notes.add(unsupported);
      final count = '$cues cue${cues == 1 ? '' : 's'}';
      final style = held
          ? FilledButton.styleFrom(
              backgroundColor: Colors.red.shade700,
              foregroundColor: Colors.white,
              // Still plainly held when it can't be released.
              disabledBackgroundColor: Colors.red.shade900,
              disabledForegroundColor: Colors.white,
              minimumSize: const Size(120, 56),
            )
          : OutlinedButton.styleFrom(minimumSize: const Size(120, 56));
      final key = Key('hold-${MasterController.positionKey(name)}');
      buttons.add(
        held
            ? FilledButton.icon(
                key: key,
                onPressed: ready && !live
                    ? () => master.releasePosition(name)
                    : null,
                style: style,
                icon: const Icon(Icons.block),
                label: Text('$name HELD ($count)'),
              )
            : OutlinedButton.icon(
                key: key,
                onPressed: ready && unsupported == null
                    ? () => _run(() => master.holdPosition(name))
                    : null,
                style: style,
                icon: const Icon(Icons.pan_tool_outlined),
                label: Text('Hold $name ($count)'),
              ),
      );
    }
    return Column(
      key: const Key('positions'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 16),
        Text('Hold a position', style: theme.textTheme.titleMedium),
        Text(
          live
              ? 'Its cues won\'t fire; the rest of the show goes on. '
                    'It can\'t be released until the modules are disarmed.'
              : 'A held position\'s cues are not sent to the modules. '
                    'Tap it again to release it.',
          style: theme.textTheme.bodySmall,
        ),
        const SizedBox(height: 8),
        Wrap(spacing: 12, runSpacing: 12, children: buttons),
        for (final note in notes)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              '$note. Use Stop or Disarm instead.',
              style: const TextStyle(color: Colors.amber),
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final session = widget.session;
    final script = widget.script;
    final master = session?.master;
    final theme = Theme.of(context);
    final supported = master?.supported == true;
    final busy = session?.busy == true;
    final loaded =
        master != null && script != null && identical(master.document, script);
    // Holding or releasing a position changes what the modules should have.
    final sent = loaded && !master.resend;
    final scriptUids = master?.uploaded.keys.toSet() ?? const <int>{};
    final allArmed =
        sent &&
        scriptUids.isNotEmpty &&
        scriptUids.every(master.armed.contains);
    final running = master?.running == true;
    final paused = master?.paused == true;
    final withAudio = script?.audio.on == true;
    final chasing = master?.chase != null;
    final audio = withAudio && session != null
        ? ShowAudioCheck(session, script!)
        : null;
    final stepping = master?.stepping == true;
    final active = running || paused || stepping;
    // Stepping, or a step run that just finished: the step panel says what
    // is next, in place of the Next line.
    final stepPanel =
        master != null &&
        (stepping || (master.completed && master.lastStep.isNotEmpty));
    final interrupted = master?.interrupted == true;
    final scriptErrors =
        script != null &&
        (script.findings.any((f) => f.error) ||
            script.events.isEmpty ||
            script.auxiliaryCount != 0);
    final duration = script == null || script.events.isEmpty
        ? 0
        : script.events.map((e) => e.timeMs).reduce((a, b) => a > b ? a : b);
    final clock = running
        ? master!.elapsedMs
        : paused
        ? master!.pausedAtMs!
        : stepping && master!.stepIndex > 0
        // The script time of the step just fired.
        ? master.eventTimes[master.stepIndex - 1]
        : 0;
    // With music the clock is the position in the track.
    final delay = withAudio ? script!.audio.delayMs ?? 0 : 0;
    final next = stepping
        ? master!.stepEvents().firstOrNull
        : script?.events
              .where(
                (e) => e.timeMs + delay >= clock && master?.isHeld(e) != true,
              )
              .fold<ScriptEvent?>(
                null,
                (best, e) => best == null || e.timeMs < best.timeMs ? e : best,
              );

    // The single next thing the operator has to do, shown when Start is off.
    final String? blocked = master == null || !supported
        ? 'Connect a radio with usb-master-0.4 firmware in Radio.'
        : script == null
        ? 'Load a script to begin.'
        : scriptErrors
        ? 'Fix the script errors below before sending it.'
        : master.stopping
        ? 'Sending STOP…'
        : interrupted
        ? 'Stopped. Press Disarm to confirm every module is safe.'
        : loaded && !sent
        ? '${master.armed.isEmpty ? '' : 'Disarm, then '}'
              '${master.armed.isEmpty ? 'S' : 's'}end the script again: '
              'held positions have changed.'
        : !sent
        ? 'Send the script to the modules.'
        : !allArmed && session?.armKeyLockout == true
        ? 'Turn the ARM key to SAFE, then arm the script modules.'
        : !allArmed
        ? 'Arm the script modules.'
        : audio?.blocked;

    final canSend =
        supported &&
        !busy &&
        !interrupted &&
        script != null &&
        !scriptErrors &&
        master!.armed.isEmpty &&
        !active;
    final canStart =
        blocked == null && !busy && !running && !stepping && !master!.stopping;
    final canPause = running && !busy && !chasing;
    final canStop = active && !busy && !master!.stopping;
    final canArm =
        supported &&
        session?.armKeyLockout != true &&
        !busy &&
        !interrupted &&
        sent &&
        !allArmed &&
        !running &&
        !stepping;
    final canDisarm = supported && !busy && !master!.stopping;

    final (stateText, stateColor) = !supported
        ? ('OFFLINE', theme.colorScheme.outline)
        : running && chasing && master!.audioStatus == null
        ? ('WAITING FOR MUSIC', Colors.amber)
        : running
        ? ('RUNNING', Colors.lightGreen)
        : paused
        ? ('PAUSED', Colors.amber)
        : stepping
        ? ('STEP MODE', Colors.amber)
        : master!.completed && loaded
        ? ('COMPLETE', Colors.lightBlue)
        : interrupted
        ? ('STOPPED', Colors.redAccent)
        : allArmed
        ? ('ARMED', Colors.orange)
        : sent
        ? ('READY', theme.colorScheme.primary)
        : ('NOT SENT', theme.colorScheme.outline);

    Widget big(
      String label,
      IconData icon,
      VoidCallback? onPressed, {
      Color? color,
      bool filled = true,
    }) {
      final style = filled
          ? FilledButton.styleFrom(
              backgroundColor: color,
              foregroundColor: color == null ? null : Colors.white,
              minimumSize: const Size(140, 56),
            )
          : OutlinedButton.styleFrom(minimumSize: const Size(140, 56));
      return filled
          ? FilledButton.icon(
              onPressed: onPressed,
              style: style,
              icon: Icon(icon),
              label: Text(label),
            )
          : OutlinedButton.icon(
              onPressed: onPressed,
              style: style,
              icon: Icon(icon),
              label: Text(label),
            );
    }

    return Card(
      key: const Key('script-runner'),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 12,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('Script runner', style: theme.textTheme.titleLarge),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    border: Border.all(color: stateColor),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    stateText,
                    style: TextStyle(
                      color: stateColor,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              script == null
                  ? 'No script loaded'
                  : '${script.name} • ${script.events.length} events • ${formatScriptTime(duration)}',
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              crossAxisAlignment: WrapCrossAlignment.end,
              children: [
                Text(
                  formatScriptTime(clock),
                  key: const Key('script-clock'),
                  style: theme.textTheme.displaySmall?.copyWith(
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Text('/ ${formatScriptTime(duration)}'),
                ),
              ],
            ),
            const SizedBox(height: 8),
            LinearProgressIndicator(
              value: duration == 0 ? 0 : (clock / duration).clamp(0.0, 1.0),
            ),
            const SizedBox(height: 8),
            if (!stepPanel)
              Text(
                next == null
                    ? (script == null ? '' : 'No events left')
                    : 'Next: ${formatScriptTime(next.timeMs)} • group ${next.channel} cue ${next.cue}'
                          '${next.label.isEmpty ? '' : ' • ${next.label}'}',
              ),
            if (stepPanel) _stepPanel(master, busy, theme),
            if (paused && master!.skippedOnPause > 0)
              Text(
                '${master.skippedOnPause} event(s) were due at the pause and will be skipped on resume.',
                style: const TextStyle(color: Colors.amber),
              ),
            if (master != null &&
                script != null &&
                script.events.any((e) => e.position.isNotEmpty))
              _positions(master, script, busy, theme),
            const SizedBox(height: 16),
            Wrap(
              spacing: 12,
              runSpacing: 12,
              children: [
                big(
                  'Send to modules',
                  Icons.upload,
                  canSend
                      ? () => _run(() => master.uploadScript(script))
                      : null,
                  filled: false,
                ),
                big(
                  paused
                      ? 'Resume'
                      : withAudio
                      ? 'Start with music'
                      : 'Start',
                  Icons.play_arrow,
                  canStart
                      ? () => _run(
                          () => withAudio
                              ? master.startChase(
                                  boxUid: audio!.box!.uid,
                                  file: script!.audio.file!,
                                  audioOffsetMs: delay,
                                )
                              : master.startScript(
                                  offsetMs: master.pausedAtMs ?? 0,
                                ),
                        )
                      : null,
                  color: Colors.green.shade700,
                ),
                big(
                  'Step through',
                  Icons.skip_next,
                  canStart && !paused
                      ? () => _run(() => master.startScript(step: true))
                      : null,
                  color: Colors.deepOrange.shade700,
                ),
                big(
                  'Pause',
                  Icons.pause,
                  canPause ? () => _run(master!.pauseScript) : null,
                  color: Colors.amber.shade800,
                ),
                big(
                  'Stop',
                  Icons.stop,
                  canStop ? () => _run(master.stopScript) : null,
                  color: Colors.blueGrey.shade600,
                ),
              ],
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 12,
              runSpacing: 12,
              children: [
                big(
                  'Arm',
                  Icons.lock_open,
                  canArm ? () => _run(master.armScriptModules) : null,
                  color: Colors.orange.shade800,
                ),
                big(
                  'Disarm',
                  Icons.lock,
                  canDisarm ? () => _run(master.disarmAll) : null,
                  filled: false,
                ),
                big(
                  'STOP ALL & DISARM',
                  Icons.stop_circle,
                  master != null && supported
                      ? () => _run(master.stopAllAndDisarm)
                      : null,
                  color: Colors.red.shade800,
                ),
              ],
            ),
            if (busy) ...[
              const SizedBox(height: 12),
              const LinearProgressIndicator(),
            ],
            const SizedBox(height: 12),
            if (chasing)
              const Text(
                'Following the music. It can be stopped but not paused.',
              ),
            if (blocked != null && !active)
              Text(blocked, style: const TextStyle(color: Colors.amber)),
            if (master != null && supported) Text(master.status),
            if (master != null && supported)
              Text(
                master.armSummary,
                style: const TextStyle(color: Colors.amber),
              ),
            if (master != null && supported)
              ExpansionTile(
                key: const PageStorageKey('script-runner-advanced'),
                tilePadding: EdgeInsets.zero,
                title: const Text('Advanced'),
                expandedCrossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton(
                        onPressed: canStart && !paused && !withAudio
                            ? () => _run(() => _startAtOffset(master))
                            : null,
                        child: const Text('Start at offset'),
                      ),
                      OutlinedButton(
                        onPressed:
                            supported &&
                                !busy &&
                                master.armed.isEmpty &&
                                !active &&
                                master.uploaded.isNotEmpty
                            ? () => _run(master.clearScript)
                            : null,
                        child: const Text('Clear script from modules'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                ],
              ),
          ],
        ),
      ),
    );
  }
}
