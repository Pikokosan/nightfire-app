import 'package:shared_preferences/shared_preferences.dart';

import '../controller/radio_session.dart';
import 'demo_transport.dart';

/// Whether demo mode is on, saved on this device. Read before the app starts,
/// so a saved demo never opens the real radio first.
class DemoMode {
  static const storageKey = 'demo_mode_v1';

  static Future<bool> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(storageKey) ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> save(bool on) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(storageKey, on);
    } catch (_) {
      // No storage (tests): it still applies for this run.
    }
  }
}

/// A radio session on simulated modules, with the ARM key the real radio has
/// as a physical switch.
class DemoSession extends RadioSession {
  DemoSession({DemoTransport? transport})
    : this._(transport ?? DemoTransport());

  DemoSession._(this.demo)
    : super(
        demo,
        isDemo: true,
        discoveryRounds: 1,
        discoveryInterval: const Duration(milliseconds: 400),
      ) {
    // No real radio delays to allow for: a show starts after a few seconds.
    master
      ..startLeadMs = 1500
      ..startLeadPerModuleMs = 750
      ..updateSettle = const Duration(milliseconds: 5);
  }

  final DemoTransport demo;
  bool _arming = false;

  bool get keyArmed => demo.keyArmed;

  /// The key can always go to SAFE, but only to ARM while nothing else runs.
  bool get canTurnKey =>
      ready && (keyArmed || (!busy && !master.stopping && !master.running));

  /// Connects the demo radio and finds its modules.
  Future<void> start() async {
    await connect(DemoTransport.deviceId);
    if (!ready) return;
    master.status = 'Demo modules ready. Nothing here is real.';
    await discoverModules();
  }

  /// Turns the key. ARM also arms every demo module, and SAFE stops whatever
  /// is running and disarms them.
  Future<void> turnKey(bool arm) async {
    if (arm == keyArmed || !canTurnKey) return;
    if (arm) {
      _arming = true;
      try {
        if (!fieldModules.any((module) => module.seenInScan)) {
          await discoverModules();
        }
        // After STOP, every module has to confirm it is safe first.
        if (master.interrupted && !await master.disarmAll()) return;
        if (!ready) return;
        demo.keyArmed = true;
        await readInterfaceStatus();
        if (keyArmed) await master.armAll();
      } finally {
        _arming = false;
        notifyListeners();
      }
      return;
    }
    demo.keyArmed = false;
    if (_arming ||
        master.armed.isNotEmpty ||
        master.running ||
        master.paused ||
        master.stepping) {
      await master.emergencyStop();
      while (ready && (busy || master.stopping)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      if (ready && !keyArmed) await master.disarmAll();
    }
    await readInterfaceStatus();
    notifyListeners();
  }
}

/// A short show for the demo modules, so demo mode needs no script file.
const demoShowName = 'demo_show.nfs';
const demoShow = '''
#Trigger Channel,#Trigger Button,#Script Name
1,1,Demo show
#Event Time,#Channel,#Cue,#Description
00:00.000,1,1,Opening
00:01.000,1,2,Opening
00:02.000,1,3,Opening
00:03.000,1,4,Comets left
00:03.000,2,1,Comets right
00:04.000,1,5,Comets left
00:04.000,2,2,Comets right
00:05.500,1,6,Mines
00:06.500,1,7,Mines
00:07.500,1,8,Mines
00:09.000,1,9,Pair left
00:09.000,2,3,Pair right
00:10.500,1,10,Pair left
00:10.500,2,4,Pair right
00:12.000,1,11,Fan sweep
00:12.250,1,12,Fan sweep
00:12.500,1,13,Fan sweep
00:12.750,1,14,Fan sweep
00:13.000,1,15,Fan sweep
00:15.000,1,16,Finale
00:15.000,2,5,Finale
00:15.500,1,17,Finale
00:15.500,1,18,Finale
00:16.000,1,19,Finale
00:16.000,1,20,Finale
00:16.000,2,6,Finale
00:16.500,1,21,Finale
00:16.500,1,22,Finale
00:18.000,1,23,Closing salute
00:18.000,1,24,Closing salute
END
''';
