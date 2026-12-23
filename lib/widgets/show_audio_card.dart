import 'package:flutter/material.dart';

import '../controller/radio_session.dart';
import '../controller/show_audio_check.dart';
import '../scripts/script_document.dart';
import '../scripts/show_audio.dart';

/// Chooses the music a show follows: the track on the audio box, how far
/// the cues are from it, and a sound check. Nothing here arms or fires.
class ShowAudioCard extends StatefulWidget {
  const ShowAudioCard({
    super.key,
    required this.session,
    required this.script,
    required this.onChanged,
  });
  final RadioSession? session;
  final ScriptDocument script;
  final ValueChanged<ShowAudio> onChanged;

  @override
  State<ShowAudioCard> createState() => _ShowAudioCardState();
}

class _ShowAudioCardState extends State<ShowAudioCard> {
  late final _file = TextEditingController(
    text: widget.script.audio.file ?? widget.script.audioFile ?? '',
  );
  late final FocusNode _fileFocus = FocusNode()
    ..addListener(() {
      // "7" becomes 007.wav, and "Finale" Finale.wav.
      final name = widget.script.audio.file;
      if (!_fileFocus.hasFocus && name != null) _file.text = name;
    });
  late final _delay = TextEditingController(
    text: '${widget.script.audio.delayMs ?? ''}',
  );

  void _stepDelay(int by) {
    final audio = widget.script.audio;
    final delay = ((audio.delayMs ?? 0) + by).clamp(
      -ShowAudio.maxDelayMs,
      ShowAudio.maxDelayMs,
    );
    _delay.text = '$delay';
    widget.onChanged(audio.copyWith(delayMs: () => delay));
  }

  static String _delayMeaning(int delay) => delay == 0
      ? 'Cues fire with the music'
      : 'Cues fire ${delay.abs()} ms ${delay > 0 ? 'after' : 'before'} '
            'the music';

  /// The file the show came with, until the box has been asked for it. A
  /// name typed later is only checked when asked to.
  late String? _unchecked = widget.script.audio.file;

  /// Gets the show's file ready on the box as soon as there is one, so
  /// loading the script is enough. It plays nothing.
  void _loadFile() {
    final session = widget.session;
    final audio = widget.script.audio;
    final file = _unchecked;
    if (!mounted || session == null || file == null) return;
    if (!audio.on || audio.file != file) return;
    final master = session.master;
    final box = ShowAudioCheck(session, widget.script).box;
    if (box == null ||
        !session.canQueryModules ||
        session.busy ||
        !master.available ||
        master.paused ||
        master.soundCheck != null) {
      return; // Tried again at the next update.
    }
    _unchecked = null;
    if (ShowAudioCheck(session, widget.script).trackReady) return;
    master.checkFile(box.uid, file);
  }

  @override
  void dispose() {
    _fileFocus.dispose();
    _file.dispose();
    _delay.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_unchecked != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _loadFile());
    }
    final theme = Theme.of(context);
    final audio = widget.script.audio;
    final file = widget.script.audioFile;
    final session = widget.session;
    final ready = session?.ready == true;
    final master = session?.master;
    final active =
        master?.running == true ||
        master?.paused == true ||
        master?.stepping == true;
    final check = ShowAudioCheck(session, widget.script);
    final boxes = check.boxes;
    final box = ready ? check.box : null;
    final playing = master?.soundCheck != null;
    final idle =
        ready &&
        master!.supported &&
        !session!.busy &&
        !master.interrupted &&
        !master.stopping &&
        !active;
    final canUse = idle && box != null && audio.file != null;
    final length = check.trackMs;
    final error = master?.lastError;
    final failure =
        ready &&
            error != null &&
            (error.startsWith('Check ') || error.contains('ound check'))
        ? error
        : null;
    final warning = TextStyle(color: theme.colorScheme.error);
    return Card(
      key: const Key('show-audio'),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SwitchListTile(
              key: const Key('show-audio-on'),
              contentPadding: EdgeInsets.zero,
              title: Text('Show audio', style: theme.textTheme.titleLarge),
              subtitle: const Text(
                'Fire the cues in time with music on the audio box',
              ),
              value: audio.on,
              onChanged: active || session?.busy == true || playing
                  ? null
                  : (on) => widget.onChanged(audio.copyWith(on: on)),
            ),
            if (audio.on) ...[
              const SizedBox(height: 12),
              Wrap(
                spacing: 16,
                runSpacing: 12,
                children: [
                  SizedBox(
                    width: 280,
                    child: TextField(
                      key: const Key('show-audio-file-name'),
                      controller: _file,
                      focusNode: _fileFocus,
                      enabled: !active && !playing,
                      autocorrect: false,
                      enableSuggestions: false,
                      decoration: InputDecoration(
                        border: const OutlineInputBorder(),
                        labelText: 'Audio file',
                        helperText: 'On the audio box, such as Finale.wav',
                        errorText: _file.text.isNotEmpty && audio.file == null
                            ? 'Use the full name, ending in .wav'
                            : null,
                      ),
                      onChanged: (text) => widget.onChanged(
                        audio.copyWith(
                          // Half-typed endings are no reason to complain.
                          file: () => ShowAudio.fileNamed(
                            text.trim().replaceFirst(
                              RegExp(r'\.(wa?)?$', caseSensitive: false),
                              '',
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  SizedBox(
                    width: 320,
                    child: TextField(
                      key: const Key('show-audio-delay'),
                      controller: _delay,
                      enabled: !active,
                      textAlign: TextAlign.center,
                      keyboardType: const TextInputType.numberWithOptions(
                        signed: true,
                      ),
                      decoration: InputDecoration(
                        border: const OutlineInputBorder(),
                        labelText: 'Cue delay (ms)',
                        helperText: _delayMeaning(audio.delayMs ?? 0),
                        prefixIcon: IconButton(
                          tooltip: 'Fire cues 10 ms earlier',
                          onPressed: active ? null : () => _stepDelay(-10),
                          icon: const Icon(Icons.remove),
                        ),
                        suffixIcon: IconButton(
                          tooltip: 'Fire cues 10 ms later',
                          onPressed: active ? null : () => _stepDelay(10),
                          icon: const Icon(Icons.add),
                        ),
                        errorText: audio.delayMs == null
                            ? 'Use -${ShowAudio.maxDelayMs} to '
                                  '${ShowAudio.maxDelayMs}'
                            : null,
                      ),
                      onChanged: (text) => widget.onChanged(
                        audio.copyWith(
                          delayMs: () => ShowAudio.parseDelay(text),
                        ),
                      ),
                    ),
                  ),
                  if (ready && boxes.length > 1)
                    DropdownMenu<int>(
                      key: const Key('show-audio-box'),
                      enabled: idle && !playing,
                      label: const Text('Audio box'),
                      initialSelection: box?.uid,
                      dropdownMenuEntries: [
                        for (final box in boxes)
                          DropdownMenuEntry(value: box.uid, label: box.id),
                      ],
                      onSelected: (uid) =>
                          widget.onChanged(audio.copyWith(boxUid: uid)),
                    ),
                ],
              ),
              const SizedBox(height: 12),
              if (file != null &&
                  audio.file != null &&
                  audio.file != ShowAudio.fileNamed(file))
                Text(
                  'The script names a different file: $file',
                  key: const Key('show-audio-file'),
                ),
              if (!ready)
                const Text('Connect the radio to use the audio box.')
              else if (playing)
                Text(
                  'Playing ${master!.soundCheck!.file} • '
                  '${ScriptEvent.clock(master.soundCheckMs)}'
                  '${length == null ? '' : ' / ${ScriptEvent.clock(length)}'}',
                  key: const Key('sound-check-clock'),
                )
              else if (check.trackReady)
                Text(
                  '${audio.file} is on the audio box'
                  '${length == null ? '' : ' • ${ScriptEvent.clock(length)}'}',
                  style: const TextStyle(color: Colors.lightGreen),
                )
              else
                Text(
                  check.blocked ?? '',
                  style: const TextStyle(color: Colors.amber),
                ),
              if (!playing && failure != null)
                Text(failure, style: warning)
              else if (master?.soundCheckProblem case final problem?)
                Text(problem, style: warning),
              for (final text in check.unreachable) Text(text, style: warning),
              if (session?.isDemo == true)
                const Text(
                  'The simulated box makes no sound. It has 001.wav for '
                  'the demo show, and 002.wav, which is too short for it.',
                )
              else if (ready && check.silent)
                const Text(
                  'This audio box has no player fitted, so it makes no sound.',
                  style: TextStyle(color: Colors.amber),
                ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 12,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    onPressed: canUse && !playing
                        ? () => master.checkFile(box.uid, audio.file!)
                        : null,
                    icon: const Icon(Icons.search),
                    label: const Text('Check file'),
                  ),
                  if (playing)
                    OutlinedButton.icon(
                      onPressed: idle ? master.stopSoundCheck : null,
                      icon: const Icon(Icons.stop),
                      label: const Text('Stop sound check'),
                    )
                  else
                    OutlinedButton.icon(
                      onPressed: canUse && master.armed.isEmpty
                          ? () => master.startSoundCheck(box.uid, audio.file!)
                          : null,
                      icon: const Icon(Icons.volume_up_outlined),
                      label: const Text('Sound check'),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}
