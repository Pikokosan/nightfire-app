import '../protocol/bridge_codec.dart';
import '../scripts/script_document.dart';
import '../scripts/show_audio.dart';
import 'field_module.dart';
import 'radio_session.dart';

/// What the Scripts page and the checklist both need to know before a show
/// can follow an audio box. Like the checklist, it only reads what the app
/// already knows.
class ShowAudioCheck {
  ShowAudioCheck(this.session, this.script);
  final RadioSession? session;
  final ScriptDocument script;

  ShowAudio get audio => script.audio;

  List<FieldModule> get boxes =>
      session?.audioBoxes.where((box) => box.seenInScan).toList() ?? const [];

  /// The box this show uses: the chosen one, or the only one.
  FieldModule? get box {
    final found = boxes;
    return found.where((box) => box.uid == audio.boxUid).firstOrNull ??
        (found.length == 1 ? found.single : null);
  }

  /// The track was found on the box since the radio connected.
  bool get trackReady {
    final ready = session?.master.readyTrack;
    return ready != null && ready.uid == box?.uid && ready.track == audio.track;
  }

  int? get trackMs => trackReady ? session!.master.readyTrack!.lengthMs : null;

  /// The box has no player, only a clock, so nothing will be heard.
  bool get silent => box?.info['Script']?.startsWith('fake-clock') == true;

  /// Why Start can't follow the music yet.
  String? get blocked {
    if (!bridgeSupportsChase(session?.values['Firmware'])) {
      return 'The audio box needs radio firmware usb-master-0.4.7 or later.';
    }
    if (boxes.isEmpty) return 'No audio box found. Scan on the Modules page.';
    if (box == null) return 'Choose which audio box to use.';
    if (audio.file == null) return 'Enter the audio file name.';
    if (audio.delayMs == null) return 'Enter a valid cue delay.';
    if (!trackReady) return 'Check the audio file on the audio box.';
    for (final module in scriptModules) {
      if (!moduleSupportsChase(module.info['App'], module.info['Firmware'])) {
        return 'Group ${module.group} (${module.id}) needs newer firmware to '
            'follow the music.';
      }
    }
    return null;
  }

  Iterable<FieldModule> get scriptModules {
    final groups = script.events.map((event) => event.channel).toSet();
    return session?.fieldModules.where(
          (module) => module.seenInScan && groups.contains(module.group),
        ) ??
        const [];
  }

  static String _cues(int count) =>
      count == 1 ? '1 cue event falls' : '$count cue events fall';

  /// Cues the music never reaches. Modules skip what is due before it starts
  /// and stop when it ends.
  List<String> get unreachable {
    final delay = audio.delayMs;
    if (delay == null) return const [];
    final length = trackMs;
    final early = script.events.where((e) => e.timeMs + delay < 0).length;
    final late = length == null
        ? 0
        : script.events.where((e) => e.timeMs + delay >= length).length;
    return [
      if (early > 0)
        '${_cues(early)} before the music starts and may not fire. Use a '
            'smaller negative delay.',
      if (late > 0) '${_cues(late)} after the music ends and will not fire.',
    ];
  }
}
