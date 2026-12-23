import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nightfire_controller/controller/field_module.dart';
import 'package:nightfire_controller/controller/radio_session.dart';
import 'package:nightfire_controller/protocol/bridge_codec.dart';
import 'package:nightfire_controller/protocol/master_codec.dart';
import 'package:nightfire_controller/protocol/nfcp_codec.dart';
import 'package:nightfire_controller/scripts/script_document.dart';
import 'package:nightfire_controller/transport/radio_transport.dart';
import 'package:nightfire_controller/widgets/manual_fire_panel.dart';
import 'package:nightfire_controller/widgets/script_runner_panel.dart';
import 'package:nightfire_controller/widgets/field_modules_panel.dart';
import 'package:nightfire_controller/widgets/maintenance_tools.dart';

import 'module_test_helpers.dart';

class MasterRadio implements RadioTransport {
  final stream = StreamController<Uint8List>.broadcast();
  final decoder = UsbLineDecoder();
  final packets = <NfcpPacket>[];
  final bridge = <BridgeFrame>[];
  int? hold, reject;
  bool wrongAck = false;
  // Lost RF replies: the module acts on the packet but its reply never arrives.
  int dropStatusReplies = 0;
  bool dropFireAck = false;
  int cueCount = 64;
  int dropDisarms = 0;
  int dropLoadReplies = 0;
  bool wrongReadback = false;
  final scriptIds = <int, int>{};
  final scriptCounts = <int, int>{};
  final armed = <int, bool>{};

  /// Audio boxes report 0 cues in OUTPUT_STATUS, like audio_main.py.
  final boxes = <int>{};
  final scriptRunning = <int, bool>{};
  final fireSequences = <int, int>{};
  final lastFireMasks = <int, BigInt>{};

  /// The cues a step at a script time fires, where it isn't one cue.
  final stepMasks = <int, BigInt>{};

  /// Cues each module was told to drop, and ones it had already gone past.
  final dropped = <int, BigInt>{};
  BigInt passed = BigInt.zero;
  int dropHoldReplies = 0;
  // INFO fields the modules report.
  String infoApp = '';
  String infoFirmware = '';
  // ACK code a module answers a chase START (18 bytes) with: ACK_CHASE.
  int chaseAck = 6;
  // The audio box's AUDIO_STATUS reply; null = no reply.
  List<int>? boxStatus;
  bool startupFault = false;
  // The box reports boxStatus while it plays, and stopped at 0 otherwise.
  bool boxPlaying = false;
  Completer<void>? transmitGate;
  List<int> fixedMask(BigInt value) => List.generate(
    8,
    (index) => ((value >> ((7 - index) * 8)) & BigInt.from(255)).toInt(),
  );
  @override
  Stream<Uint8List> get incoming => stream.stream;
  @override
  Future<List<RadioDevice>> devices() async => [];
  @override
  Future<void> connect(String id) async {}
  @override
  Future<void> disconnect() async {}
  @override
  Future<void> dispose() => stream.close();
  void reply(int uid, int command, List<int> data) {
    stream.add(
      usbLine(
        BridgeFrame(0, 0x11, [
          0,
          0,
          0,
          ...encodeNfcp(0xfa, [...bigEndian(uid, 4), command, ...data]),
        ]),
      ),
    );
  }

  @override
  Future<void> write(Uint8List bytes) async {
    final request = decoder.add(bytes).single;
    bridge.add(request);
    await transmitGate?.future;
    stream.add(
      usbLine(BridgeFrame(request.sequence, request.command, [0], flags: 2)),
    );
    // 0x1A (mesh bridges): reliable delivery, uid(4) timeout(2) frame.
    if (request.command != 0x10 && request.command != 0x1a) return;
    final packet = decodeNfcp(
      request.command == 0x1a ? request.payload.sublist(6) : request.payload,
    )!;
    packets.add(packet);
    // STOP halts the scheduler, broadcast or unique, and keeps the arm.
    if (packet.command == 0x73) {
      if (packet.target == null) {
        scriptRunning.updateAll((_, _) => false);
      } else {
        scriptRunning[packet.target!] = false;
      }
    }
    if (packet.command == 0x11 && packet.target == null) {
      armed.updateAll((_, _) => false);
      scriptRunning.updateAll((_, _) => false);
    }
    if (packet.target == null || packet.command == hold) return;
    if (packet.command == 0x11 && dropDisarms > 0) {
      dropDisarms--;
      return; // Unique DISARM lost over RF.
    }
    if (packet.command == reject) {
      reply(packet.target!, 0x51, [packet.command, 4]);
    } else if (packet.command == 0x7f) {
      reply(packet.target!, 0x7f, packet.data);
    } else if (packet.command == 0x52) {
      final id = (scriptIds[packet.target!] ?? 0)
          .toRadixString(16)
          .padLeft(4, '0');
      final text = utf8.encode(
        'id=$id entries=${wrongReadback ? 0 : scriptCounts[packet.target!] ?? 0} run=0',
      );
      final app = utf8.encode(infoApp);
      final firmware = utf8.encode(infoFirmware);
      reply(packet.target!, 0x53, [
        app.length,
        ...app,
        firmware.length,
        ...firmware,
        0,
        text.length,
        ...text,
      ]);
    } else if (packet.command == 0x7e) {
      final target = packet.target!;
      final mask = packet.data
          .skip(2)
          .fold<BigInt>(
            BigInt.zero,
            (value, byte) => (value << 8) | BigInt.from(byte),
          );
      dropped[target] = (dropped[target] ?? BigInt.zero) | (mask & ~passed);
      if (dropHoldReplies > 0) {
        dropHoldReplies--;
        return; // Applied, its reply lost over RF.
      }
      reply(target, 0x7e, [
        ...packet.data.sublist(0, 2),
        ...fixedMask(dropped[target]!),
      ]);
    } else if (packet.command == 0x7c) {
      if (boxStatus case final status?) {
        reply(
          packet.target!,
          0x7d,
          boxPlaying
              ? status
              : [...status.sublist(0, 2), 0, 0, 0, 0, 0, ...status.sublist(7)],
        );
      }
    } else if (packet.command == 0x27) {
      final target = packet.target!;
      if (dropStatusReplies > 0) {
        dropStatusReplies--;
        return;
      }
      final flags =
          (armed[target] == true ? 0x09 : 0) |
          (scriptRunning[target] == true ? 0x02 : 0) |
          (startupFault ? 0x04 : 0);
      reply(target, 0x28, [
        1,
        flags,
        boxes.contains(target) ? 0 : cueCount,
        ...List.filled(8, 0),
        ...fixedMask(lastFireMasks[target] ?? BigInt.zero),
        ...bigEndian(fireSequences[target] ?? 0, 4),
        0,
        fireSequences[target] == null ? 0xff : 0,
        ...bigEndian(scriptIds[target] ?? 0xffff, 2),
      ]);
    } else if (packet.command != 0x76) {
      if (packet.command == 0x7a) boxPlaying = true;
      if (packet.command == 0x7b) boxPlaying = false;
      if (packet.command == 0x70) {
        scriptIds[packet.target!] = readUnsigned(packet.data, 0, 2);
        scriptCounts[packet.target!] = 0;
      }
      if (packet.command == 0x71) {
        scriptCounts[packet.target!] =
            (scriptCounts[packet.target!] ?? 0) + packet.data[3];
      }
      if (packet.command == 0x10) armed[packet.target!] = true;
      if (packet.command == 0x11) {
        armed[packet.target!] = false;
        scriptRunning[packet.target!] = false;
      }
      if (packet.command == 0x20) {
        fireSequences[packet.target!] =
            (fireSequences[packet.target!] ?? 0) + 1;
        lastFireMasks[packet.target!] = packet.data.fold<BigInt>(
          BigInt.zero,
          (value, byte) => (value << 8) | BigInt.from(byte),
        );
      }
      if (packet.command == 0x72) scriptRunning[packet.target!] = true;
      if (packet.command == 0x20 && dropFireAck) return;
      if (packet.command == 0x71 && dropLoadReplies > 0) {
        dropLoadReplies--;
        return; // LOAD applied, its ACK lost over RF.
      }
      final code = packet.command == 0x72 && packet.data.length == 18
          ? chaseAck
          : 0;
      reply(packet.target! + (wrongAck ? 1 : 0), 0x50, [packet.command, code]);
    } else {
      final target = packet.target!;
      fireSequences[target] = (fireSequences[target] ?? 0) + 1;
      final eventMs = readUnsigned(packet.data, 2, 4);
      // The standard fixture has one cue per stepped timestamp.
      lastFireMasks[target] =
          stepMasks[eventMs] ?? (eventMs == 0 ? BigInt.one << 63 : BigInt.one);
    }
  }
}

void main() {
  const uid = 0x12ff5678;
  late MasterRadio radio;
  late RadioSession session;
  setUp(() {
    radio = MasterRadio();
    session = RadioSession(
      radio,
      moduleTimeout: const Duration(milliseconds: 20),
    );
    session.ready = true;
    session.values['Firmware'] = 'usb-master-0.4.0';
    session.modules[uid] = FieldModule(uid, 1, 64, 0x20)..seenInScan = true;
    session.master.updateSettle = const Duration(milliseconds: 1);
  });
  tearDown(() => session.dispose());

  ScriptDocument script([String rows = '0.000,1,64,first\n1.000,1,1,next']) =>
      ScriptDocument.parse(
        'show.csv',
        '#Event Time,Channel,Cue,Description\n$rows\nEND',
      );

  test(
    'wire frames match the original Python builders including all 64 bits',
    () {
      final golden = jsonDecode(
        File('test/fixtures/master_golden.json').readAsStringSync(),
      ) as Map<String, dynamic>;
      final all = (BigInt.one << 64) - BigInt.one;
      final frames = <String, List<int>>{
        'arm': masterUnique(uid, 0x10),
        'disarm': masterUnique(uid, 0x11),
        'fire64': masterUnique(uid, 0x20, maskBytes(BigInt.one << 63)),
        'fireAll': masterUnique(uid, 0x20, maskBytes(all)),
        'setUnique': masterUnique(uid, 0x30, bigEndian(0xff00ff00, 4)),
        'setNetwork': masterUnique(uid, 0x32, bigEndian(1234, 2)),
        'setChannel': masterUnique(uid, 0x33, [90]),
        'raw': masterUnique(uid, 0x24, [1]),
        'outputStatus': moduleQuery(uid, 0x27),
        'calibrate': masterUnique(uid, 0x26, [
          1,
          1,
          2,
          ...bigEndian(1234, 2),
          ...bigEndian(47, 2),
          255,
          255,
          0,
          0,
        ]),
        'clear': masterUnique(uid, 0x70, bigEndian(0xabcd, 2)),
        'load': scriptChunk(uid, 0xabcd, 2, [(1000, BigInt.one), (2000, all)]),
        'start': masterUnique(uid, 0x72, [
          0xab,
          0xcd,
          ...bigEndian(2000, 2),
          ...bigEndian(1000, 4),
          ...bigEndian(0x3fff0000, 4),
        ]),
        'stop': masterBroadcast(0x73, [0xab, 0xcd]),
        'sync': masterBroadcast(0x75, bigEndian(0x3fff0000, 4)),
        'heartbeat': masterBroadcast(0x74, [0xab, 0xcd, ...bigEndian(1000, 4)]),
        'hold': scriptHold(uid, 0xabcd, (BigInt.one << 63) | BigInt.from(3)),
        'step': masterUnique(uid, 0x76, [0xab, 0xcd, ...bigEndian(2000, 4)]),
        'otaBegin': otaBegin(uid, 0xabcd, 'main.py', List.filled(80, 255)),
        'otaWrite': masterUnique(uid, 0x61, [
          0xab,
          0xcd,
          0,
          0,
          0,
          0,
          ...List.filled(80, 255),
        ]),
        'otaEnd': masterUnique(uid, 0x62, [0xab, 0xcd]),
        'otaAbort': masterUnique(uid, 0x63, [0xab, 0xcd]),
        'otaReboot': masterUnique(uid, 0x64),
        'chaseStart': scriptStartChase(uid, 0xabcd, 0xa0d10bff, 0x0102, -40),
        'audioPlay': audioPlay(0xa0d10bff, 0x0102, 1500),
        'audioStop': audioStop(0xa0d10bff, 0x0102),
        'audioStatus': moduleQuery(0xa0d10bff, 0x7c),
      };
      expect(frames.keys.toSet(), golden.keys.toSet());
      for (final entry in frames.entries) {
        expect(entry.value, golden[entry.key], reason: entry.key);
      }
    },
  );

  test('monitor firmware cannot send live commands', () async {
    session.values['Firmware'] = 'usb-monitor-0.3.2';
    expect(await session.master.armModule(uid), isFalse);
    expect(await session.master.uploadScript(script()), isFalse);
    expect(radio.packets, isEmpty);
  });

  test('fire requires matching successful arm ACK and a valid cue', () async {
    expect(await session.master.fire(uid, 64), isFalse);
    expect(radio.packets, isEmpty);
    expect(await session.master.armModule(uid), isTrue);
    expect(await session.master.fire(uid, 64), isTrue);
    expect(radio.packets.lastWhere((packet) => packet.command == 0x20).data, [
      128,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
    ]);
    expect(await session.master.fire(uid, 65), isFalse);
    expect(await session.master.disarmModule(uid), isTrue);
    expect(session.master.armed, isEmpty);
  });

  test(
    'wrong source ACK never arms and FIRE is never automatically retried',
    () async {
      radio.wrongAck = true;
      expect(await session.master.armModule(uid), isFalse);
      expect(session.master.armed, isEmpty);
      radio.wrongAck = false;
      await session.master.armModule(uid);
      // The module never answers FIRE: the app does not wait or resend.
      radio.hold = 0x20;
      expect(await session.master.fire(uid, 1), isTrue);
      expect(radio.packets.where((p) => p.command == 0x20), hasLength(1));
      expect(session.master.armed, {uid});
      expect(session.master.lastFire, (uid: uid, cue: 1));
    },
  );

  test('manual fire sends one FIRE packet and reads nothing back', () async {
    await session.master.armModule(uid);
    final before = radio.packets.length;
    radio.dropFireAck = true;
    expect(await session.master.fire(uid, 2), isTrue);
    final sent = radio.packets.sublist(before);
    expect(sent.map((p) => p.command), [0x20]);
    expect(sent.single.data, [2]);
    expect(session.master.armed, {uid});
    expect(session.master.status, 'Send fire cue 2 complete');
  });

  test('fired cues stay marked until the module is disarmed', () async {
    await session.master.armModule(uid);
    expect(await session.master.fire(uid, 2), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(await session.master.fire(uid, 7), isTrue);
    expect(session.master.firedCues[uid], {2, 7});
    expect(session.master.lastFire, (uid: uid, cue: 7));

    expect(await session.master.disarmModule(uid), isTrue);
    expect(session.master.firedCues[uid], isNull);
    expect(session.master.lastFire, isNull);

    session.master.interrupted = false;
    await session.master.armModule(uid);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(await session.master.fire(uid, 3), isTrue);
    await session.master.emergencyStop();
    expect(session.master.firedCues, isEmpty);
  });

  test('arm retries a lost output-status reply', () async {
    radio.dropStatusReplies = 1;
    expect(await session.master.armModule(uid), isTrue);
    expect(radio.packets.where((p) => p.command == 0x10), hasLength(1));
  });

  test('disarm retries a lost unique DISARM', () async {
    await session.master.armModule(uid);
    radio.dropDisarms = 2;
    expect(await session.master.disarmModule(uid), isTrue);
    expect(
      radio.packets.where((p) => p.command == 0x11 && p.target == uid),
      hasLength(3),
    );
    expect(radio.armed[uid], isFalse);
  });

  test('disarm all broadcasts DISARM before confirming each module', () async {
    await session.master.armModule(uid);
    final before = radio.packets.length;
    expect(await session.master.disarmAll(), isTrue);
    final sent = radio.packets.sublist(before);
    expect(
      sent.take(3).every((p) => p.command == 0x11 && p.target == null),
      isTrue,
    );
    expect(
      sent.where((p) => p.command == 0x11 && p.target == uid),
      hasLength(1),
    );
    expect(session.master.armed, isEmpty);
  });

  test('field startup fault NACK never confirms arm', () async {
    radio.reject = 0x10;
    radio.startupFault = true;
    expect(await session.master.armModule(uid), isFalse);
    expect(session.master.armed, isEmpty);
    expect(session.master.status, contains('output fault'));
  });

  test('manual fire preserves the original 180 ms debounce', () async {
    await session.master.armModule(uid);
    expect(await session.master.fire(uid, 1), isTrue);
    expect(await session.master.fire(uid, 1), isFalse);
    expect(radio.packets.where((p) => p.command == 0x20), hasLength(1));
  });

  test(
    'live operations cannot resume while STOP transmissions are pending',
    () async {
      radio.transmitGate = Completer<void>();
      final stop = session.master.emergencyStop();
      await Future<void>.delayed(Duration.zero);
      expect(session.master.stopping, isTrue);
      expect(await session.master.disarmModule(uid), isFalse);
      expect(await session.master.armModule(uid), isFalse);
      radio.transmitGate!.complete();
      await stop;
      expect(session.master.stopping, isFalse);
      expect(session.master.interrupted, isTrue);
    },
  );

  test('maintenance and script upload are inhibited while armed', () async {
    await session.master.armModule(uid);
    final count = radio.packets.length;
    expect(await session.master.uploadScript(script()), isFalse);
    expect(await session.master.setModuleValue(uid, 0x32, 1234), isFalse);
    expect(await session.master.updateModule(uid, 'main.py', [1]), isFalse);
    expect(radio.packets, hasLength(count));
    expect(session.canSetModuleGroup, isFalse);
  });

  test('script upload merges simultaneous cues and preserves cue 64', () async {
    final show = script('0.000,1,64,last\n0.000,1,1,first\n1.000,1,2,next');
    expect(await session.master.uploadScript(show), isTrue);
    expect(session.master.uploaded[uid], [
      (0, (BigInt.one << 63) | BigInt.one),
      (1000, BigInt.two),
    ]);
    expect(radio.packets.map((p) => p.command), [0x70, 0x71, 0x52]);
    expect(session.master.document, same(show));
  });

  test(
    'a LOAD is only resent after CLEAR and failure invalidates preparation',
    () async {
      radio.hold = 0x71;
      expect(await session.master.uploadScript(script()), isFalse);
      expect(session.master.document, isNull);
      expect(session.master.uploaded, isEmpty);
      final sent = radio.packets.map((p) => p.command).toList();
      expect(sent, [0x70, 0x71, 0x70, 0x71, 0x70, 0x71]);
      expect(await session.master.startScript(), isFalse);
    },
  );

  test(
    'a lost LOAD reply restarts the module without duplicate events',
    () async {
      final show = script('0.000,1,1,a\n1.000,1,2,b\n2.000,1,3,c\n3.000,1,4,d');
      radio.dropLoadReplies = 1;
      expect(await session.master.uploadScript(show), isTrue);
      expect(radio.packets.map((p) => p.command), [
        0x70,
        0x71,
        0x70,
        0x71,
        0x71,
        0x52,
      ]);
      expect(radio.scriptCounts[uid], 4);
      expect(session.master.uploaded[uid], hasLength(4));
    },
  );

  test(
    'an INFO count mismatch prevents prepared state after LOAD ACKs',
    () async {
      radio.wrongReadback = true;
      expect(await session.master.uploadScript(script()), isFalse);
      expect(session.master.document, isNull);
      expect(session.master.uploaded, isEmpty);
      expect(session.master.status, contains('readback'));
    },
  );

  test(
    'duplicate groups and field event capacity fail before transmission',
    () async {
      session.modules[2] = FieldModule(2, 1, 64, 0x20)..seenInScan = true;
      expect(await session.master.uploadScript(script()), isFalse);
      expect(radio.packets, isEmpty);
      session.modules.remove(2);
      final show = script('0.000,2,1,missing');
      expect(await session.master.uploadScript(show), isFalse);
      expect(radio.packets, isEmpty);
    },
  );

  test('step consumes events once and sends no timed START', () async {
    await session.master.uploadScript(script());
    expect(await session.master.startScript(step: true), isFalse);
    await session.master.armModule(uid);
    expect(await session.master.startScript(step: true), isTrue);
    expect(await session.master.nextStep(), isTrue);
    expect(await session.master.nextStep(), isTrue);
    expect(await session.master.nextStep(), isFalse);
    expect(radio.packets.where((p) => p.command == 0x76), hasLength(2));
    expect(radio.packets.where((p) => p.command == 0x72), isEmpty);
  });

  group('position hold', () {
    ScriptDocument placed() => ScriptDocument.parse(
      'show.nfs',
      '#Event Time,Channel,Cue,Description,#Position\n'
          '0.000,1,64,first,Left\n'
          '1.000,1,1,pair,Left\n'
          '1.000,1,2,pair,Right\n'
          '2.000,1,3,plain,\n'
          '3.000,1,4,last,left \nEND',
    );
    // The upload reads INFO back, so the fake has to report it too.
    void capable() {
      session.values['Firmware'] = 'usb-master-0.4.8';
      radio
        ..infoApp = 'field-module'
        ..infoFirmware = '0.3.9';
    }
    Iterable<int> cues() => session.master.uploaded[uid]!.expand(
      (e) => [
        for (var cue = 1; cue <= 64; cue++)
          if ((e.$2 >> (cue - 1)).isOdd) cue,
      ],
    );

    test('names are matched whatever their case or spaces', () {
      expect(MasterController.positionsOf(placed()), [
        (name: 'Left', cues: 3),
        (name: 'Right', cues: 1),
      ]);
    });

    test('before arming, held cues are never sent', () async {
      final master = session.master;
      expect(await master.holdPosition('Left'), isTrue);
      expect(await master.uploadScript(placed()), isTrue);
      expect(cues(), [2, 3]);
      expect(radio.packets.where((p) => p.command == 0x7e), isEmpty);
      // Holding another makes the script on the modules out of date.
      expect(await master.holdPosition('Right'), isTrue);
      expect(master.resend, isTrue);
      await master.armModule(uid);
      expect(await master.startScript(), isFalse);
      expect(master.releasePosition('Left'), isFalse); // armed
      await master.disarmModule(uid);
      expect(master.releasePosition('LEFT'), isTrue);
      expect(await master.uploadScript(master.document!), isTrue);
      expect(master.resend, isFalse);
      expect(cues(), [64, 1, 3, 4]);
    });

    test('every position held cannot be sent', () async {
      final script = ScriptDocument.parse(
        'a.nfs',
        '#Event Time,Channel,Cue,Description,#Position\n0,1,1,a,Left\nEND',
      );
      await session.master.holdPosition('Left');
      expect(await session.master.uploadScript(script), isFalse);
      expect(session.master.lastError, contains('Every position is held'));
      expect(radio.packets, isEmpty);
    });

    test('a hold outlives a disconnect', () async {
      await session.master.holdPosition('Left');
      session.master.invalidate();
      expect(session.master.held, {'left'});
    });

    test('in step mode the held cues leave the steps', () async {
      capable();
      final master = session.master;
      await master.uploadScript(placed());
      await master.armModule(uid);
      await master.startScript(step: true);
      expect(await master.nextStep(), isTrue, reason: master.lastError);
      radio.dropHoldReplies = 1; // Asked again; dropping twice is harmless.
      expect(await master.holdPosition('Left'), isTrue);
      expect(radio.packets.where((p) => p.command == 0x7e), hasLength(2));
      expect(master.stepping, isTrue);
      expect(master.stepEvents().map((e) => e.cue), [2]);
      expect(master.eventTimes, [1000, 2000]);
      radio.stepMasks[1000] = BigInt.two;
      radio.stepMasks[2000] = BigInt.from(4);
      expect(await master.nextStep(), isTrue, reason: master.lastError);
      expect(await master.nextStep(), isTrue, reason: master.lastError);
      expect(master.completed, isTrue);
      // What the module holds has changed, so it has to be sent again.
      await master.disarmAll();
      expect(master.resend, isTrue);
    });

    test('holding all that is left ends the show disarmed', () async {
      capable();
      final master = session.master;
      await master.uploadScript(placed());
      await master.armModule(uid);
      await master.startScript(step: true);
      await master.skipStep();
      await master.skipStep();
      await master.skipStep();
      expect(await master.holdPosition('Left'), isTrue);
      expect(master.stepping, isFalse);
      expect(master.completed, isTrue);
      await master.disarmAll();

      final only = ScriptDocument.parse(
        'a.nfs',
        '#Event Time,Channel,Cue,Description,#Position\n0,1,1,a,Back\nEND',
      );
      radio.dropped.clear();
      await master.uploadScript(only);
      await master.armModule(uid);
      expect(await master.holdPosition('Back'), isTrue);
      expect(master.armed, isEmpty);
      expect(radio.armed[uid], isFalse);
    });

    test('no answer to a hold stops everything', () async {
      capable();
      final master = session.master;
      await master.uploadScript(placed());
      await master.armModule(uid);
      await master.startScript();
      radio.hold = 0x7e;
      expect(await master.holdPosition('Left'), isFalse);
      expect(master.running, isFalse);
      expect(master.armed, isEmpty);
      expect(master.interrupted, isTrue);
      expect(master.held, {'left'}); // Still held for the next send.
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a module that keeps a held cue stops everything', () async {
      capable();
      final master = session.master;
      await master.uploadScript(placed());
      await master.armModule(uid);
      radio.passed = BigInt.one; // Says nothing about cue 1.
      expect(await master.holdPosition('Left'), isFalse);
      expect(master.armed, isEmpty);
    });

    test('older firmware is refused and nothing is stopped', () async {
      final master = session.master;
      await master.uploadScript(placed());
      await master.armModule(uid);
      await master.startScript(step: true);
      expect(await master.holdPosition('Left'), isFalse);
      expect(master.lastError, contains('field-module 0.3.9'));
      expect(master.held, isEmpty);
      expect(master.stepping, isTrue);
      expect(master.armed, {uid});
      expect(master.lastError, contains('usb-master-0.4.8'));
      // New modules behind an old radio, which would refuse the hold.
      session.modules[uid]!.info = {
        'App': 'field-module',
        'Firmware': '0.3.9',
      };
      session.values['Firmware'] = 'usb-master-0.4.7';
      expect(master.holdBlocked('Left'), contains('the radio'));
      session.values['Firmware'] = 'usb-master-0.4.8';
      expect(master.holdBlocked('Left'), isNull);
      expect(moduleSupportsHold('field-module', '0.3.8'), isFalse);
      expect(moduleSupportsHold('nrf-dummy', '0.2.8'), isTrue);
      expect(moduleSupportsHold('nrf-dummy', '0.2.7'), isFalse);
    });
  });

  testWidgets('hold buttons: held before sending, then once armed', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 1800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    session.values['Firmware'] = 'usb-master-0.4.8';
    radio
      ..infoApp = 'field-module'
      ..infoFirmware = '0.3.9';
    final document = ScriptDocument.parse(
      'show.nfs',
      '#Event Time,Channel,Cue,Description,#Position\n'
          '0.000,1,1,Comet,Left\n1.000,1,2,Mine,Right\n'
          '2.000,1,3,Shell,Centre\nEND',
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ListenableBuilder(
              listenable: session,
              builder: (_, _) =>
                  ScriptRunnerPanel(session: session, script: document),
            ),
          ),
        ),
      ),
    );
    Future<void> press(Finder button) async {
      await tester.tap(button);
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 5));
      }
      expect(tester.takeException(), isNull);
    }

    final left = find.byKey(const Key('hold-left'));
    bool enabled(Finder button) =>
        tester.widget<ButtonStyleButton>(button).onPressed != null;

    await press(left);
    expect(find.text('Left HELD (1 cue)'), findsOneWidget);
    expect(find.textContaining('Next: 0:01.0'), findsOneWidget);
    await press(left);
    expect(find.text('Hold Left (1 cue)'), findsOneWidget);
    await press(find.text('Send to modules'));
    expect(find.text('READY'), findsOneWidget);
    await press(left);
    expect(find.textContaining('Send the script again'), findsOneWidget);
    await press(find.text('Send to modules'));
    await press(find.text('Arm'));
    expect(enabled(left), isFalse); // Can't be released once armed.
    await press(find.byKey(const Key('hold-right')));
    expect(find.text('Right HELD (1 cue)'), findsOneWidget);
    expect(session.master.uploaded[uid], [(2000, BigInt.from(4))]);
    expect(find.textContaining('Next: 0:02.0'), findsOneWidget);
    await press(find.text('Disarm'));
    expect(find.textContaining('Send the script again'), findsOneWidget);
  });

  test('step mode names each step, skips one and finishes', () async {
    await session.master.uploadScript(
      script('0.000,1,64,first\n1.000,1,1,second\n1.000,1,2,pair'),
    );
    radio.stepMasks[1000] = BigInt.from(3); // cues 1 and 2
    await session.master.armModule(uid);
    expect(await session.master.skipStep(), isFalse);
    expect(await session.master.startScript(step: true), isTrue);
    expect(session.master.stepEvents().map((e) => e.cue), [64]);
    expect(session.master.stepEvents(1).map((e) => e.cue), [1, 2]);
    expect(session.master.stepEvents(2), isEmpty);
    expect(await session.master.skipStep(), isTrue);
    expect(session.master.lastStep, isEmpty);
    expect(session.master.stepEvents().map((e) => e.description), [
      'second',
      'pair',
    ]);
    expect(await session.master.nextStep(), isTrue);
    expect(session.master.lastStep.map((e) => e.cue), [1, 2]);
    // The last step ends step mode, still armed.
    expect(session.master.stepping, isFalse);
    expect(session.master.completed, isTrue);
    expect(session.master.armed, {uid});
    expect(await session.master.skipStep(), isFalse);
    expect(await session.master.nextStep(), isFalse);
    // Only the step that was fired went out.
    expect(radio.packets.where((p) => p.command == 0x76), hasLength(1));
  });

  test(
    'timed script syncs clocks, starts and sends 200 ms heartbeats',
    () async {
      await session.master.uploadScript(script());
      await session.master.armModule(uid);
      expect(await session.master.startScript(), isTrue);
      expect(radio.packets.where((p) => p.command == 0x75), hasLength(4));
      expect(radio.packets.where((p) => p.command == 0x72), hasLength(1));
      await Future<void>.delayed(const Duration(milliseconds: 230));
      expect(radio.packets.where((p) => p.command == 0x74), isNotEmpty);
      await session.master.emergencyStop();
      expect(session.master.running, isFalse);
      expect(session.master.armed, isEmpty);
      expect(radio.packets.where((p) => p.command == 0x11), hasLength(3));
    },
  );

  test(
    'operator stop cancels a pending arm without later restoring it',
    () async {
      radio.hold = 0x10;
      final arm = session.master.armModule(uid);
      await Future<void>.delayed(Duration.zero);
      await session.master.emergencyStop();
      expect(await arm, isFalse);
      radio.reply(uid, 0x50, [0x10, 0]);
      await Future<void>.delayed(Duration.zero);
      expect(session.master.armed, isEmpty);
      expect(session.master.interrupted, isTrue);
    },
  );

  test('disconnect invalidates arm, upload and script heartbeats', () async {
    await session.master.uploadScript(script());
    await session.master.armModule(uid);
    await session.master.startScript();
    await session.disconnect();
    final count = radio.packets.length;
    await Future<void>.delayed(const Duration(milliseconds: 230));
    expect(radio.packets, hasLength(count));
    expect(session.master.armed, isEmpty);
    expect(session.master.document, isNull);
  });

  test(
    'worst-case escaped OTA chunks fit bridge MTU and offsets are exact',
    () async {
      expect(
        await session.master.updateModule(
          uid,
          'main.py',
          List.filled(161, 255),
        ),
        isTrue,
      );
      final writes = radio.packets.where((p) => p.command == 0x61).toList();
      expect(writes.map((p) => readUnsigned(p.data, 2, 4)), [0, 80, 160]);
      for (final request in radio.bridge.where((p) => p.command == 0x10)) {
        expect(request.payload.length, lessThanOrEqualTo(218));
      }
    },
  );

  test('OTA rejection sends abort and never reboot', () async {
    radio.reject = 0x61;
    expect(await session.master.updateModule(uid, 'main.py', [1, 2]), isFalse);
    expect(radio.packets.map((p) => p.command), [0x60, 0x61, 0x63]);
    expect(await session.master.updateModule(uid, '../main.py', [1]), isFalse);
  });

  test('bridge update uses original CRC16 envelope', () async {
    expect(
      await session.master.updateBridge('main.py', List.filled(100, 255)),
      isTrue,
    );
    expect(radio.bridge.map((p) => p.command), [0x32, 0x33, 0x33, 0x33, 0x34]);
    expect(
      readUnsigned(
        radio.bridge.first.payload,
        radio.bridge.first.payload.length - 2,
        2,
      ),
      crc16(List.filled(100, 255)),
    );
  });

  test('arm all and disarm all ACK every discovered module', () async {
    const second = 0x0000beef;
    session.modules[second] = FieldModule(second, 2, 64, 0x20)
      ..seenInScan = true;
    expect(await session.master.armAll(), isTrue);
    expect(session.master.armed, {uid, second});
    expect(
      radio.packets.where((p) => p.command == 0x10).map((p) => p.target),
      containsAll([uid, second]),
    );
    expect(await session.master.disarmAll(), isTrue);
    expect(session.master.armed, isEmpty);
    expect(radio.armed.values, everyElement(isFalse));
  });

  test('arm all leaves out an audio box; disarm all includes it', () async {
    const box = 0x62a75130;
    session.modules[box] = FieldModule(box, 1, 0, FieldModule.audioBoxType)
      ..seenInScan = true;
    radio.boxes.add(box);
    expect(await session.master.armAll(), isTrue);
    expect(session.master.armed, {uid});
    expect(
      radio.packets.where((p) => p.command == 0x10).map((p) => p.target),
      isNot(contains(box)),
    );
    radio.packets.clear();
    expect(
      await session.master.disarmAll(),
      isTrue,
      reason: session.master.status,
    );
    expect(
      radio.packets.where((p) => p.command == 0x11).map((p) => p.target),
      contains(box),
    );
  });

  test('arm all reports modules that did not confirm ARM', () async {
    radio.reject = 0x10;
    expect(await session.master.armAll(), isFalse);
    expect(session.master.armed, isEmpty);
    expect(session.master.status, contains('ARM not confirmed for 1'));
  });

  test('a refused arm says why and which module', () async {
    radio.reject = 0x10;
    expect(await session.master.armAll(), isFalse);
    final id = session.modules[uid]!.id;
    expect(
      session.master.lastError,
      contains('$id: refused, its arm voltage is too low'),
    );
    expect(session.master.status, isNot(contains('Bad state')));

    radio.startupFault = true;
    expect(await session.master.armAll(), isFalse);
    expect(
      session.master.lastError,
      contains('$id: refused, it has an output fault'),
    );
    expect(session.master.armed, isEmpty);
  });

  test('an unanswered arm warns that the module may be armed', () async {
    radio.hold = 0x10;
    expect(await session.master.armAll(), isFalse);
    expect(session.master.lastError, contains('it may be armed'));
    expect(session.master.lastError, contains('Press Disarm'));
    expect(radio.packets.where((p) => p.command == 0x10), hasLength(1));
  });

  test('several failed arms name the first few modules', () async {
    for (var extra = 1; extra <= 4; extra++) {
      session.modules[extra] = FieldModule(extra, 1, 64, 0x20)
        ..seenInScan = true;
    }
    radio.reject = 0x10;
    expect(await session.master.armAll(), isFalse);
    expect(
      session.master.lastError,
      allOf(
        contains('ARM not confirmed for 5 module(s)'),
        endsWith('; and 2 more'),
      ),
    );
  });

  test('arm all requires discovered modules', () async {
    session.modules[uid]!.seenInScan = false;
    expect(await session.master.armAll(), isFalse);
    expect(radio.packets, isEmpty);
  });

  test('confirmed manual fire records the last fired cue', () async {
    await session.master.armModule(uid);
    expect(session.master.lastFire, isNull);
    expect(await session.master.fire(uid, 3), isTrue);
    expect(session.master.lastFire, (uid: uid, cue: 3));
    session.master.invalidate();
    expect(session.master.lastFire, isNull);
  });

  group('script runner', () {
    ScriptDocument show() =>
        script('0.000,1,64,first\n1.000,1,1,second\n2.000,1,2,third');

    Future<void> startRun() async {
      expect(await session.master.uploadScript(show()), isTrue);
      expect(await session.master.armScriptModules(), isTrue);
      expect(await session.master.startScript(), isTrue);
    }

    int startOffset(NfcpPacket start) => readUnsigned(start.data, 4, 4);

    test('pause stops every module, keeps it armed and resumes after '
        'the last fired event', () async {
      await startRun();
      radio.fireSequences[uid] = 1; // the field fired the 0 ms event
      final before = radio.packets.length;
      expect(await session.master.pauseScript(), isTrue);
      final sent = radio.packets.sublist(before);
      expect(
        sent.where((p) => p.command == 0x73 && p.target == null),
        hasLength(3),
      );
      expect(
        sent.where((p) => p.command == 0x73 && p.target == uid),
        hasLength(1),
      );
      expect(sent.where((p) => p.command == 0x11), isEmpty);
      expect(radio.scriptRunning[uid], isFalse);
      expect(session.master.running, isFalse);
      expect(session.master.armed, {uid});
      // Resume lies after 0 ms (fired) and no later than 1000 ms (unfired).
      expect(session.master.pausedAtMs, inInclusiveRange(1, 1000));
      expect(session.master.skippedOnPause, 0);

      final heartbeats = radio.packets.where((p) => p.command == 0x74).length;
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(
        radio.packets.where((p) => p.command == 0x74),
        hasLength(heartbeats),
      );

      final resumeAt = session.master.pausedAtMs!;
      expect(await session.master.startScript(offsetMs: resumeAt), isTrue);
      expect(session.master.paused, isFalse);
      expect(session.master.running, isTrue);
      final starts = radio.packets.where((p) => p.command == 0x72).toList();
      expect(starts, hasLength(2));
      expect(startOffset(starts.last), resumeAt);
      await session.master.emergencyStop();
    });

    test('pause after every event fired completes and disarms', () async {
      await startRun();
      radio.fireSequences[uid] = 3;
      expect(await session.master.pauseScript(), isTrue);
      expect(session.master.paused, isFalse);
      expect(session.master.completed, isTrue);
      expect(session.master.armed, isEmpty);
      expect(radio.armed[uid], isFalse);
      expect(session.master.interrupted, isFalse);
    });

    test('a finished run disarms every module and confirms it', () async {
      session.master
        ..startLeadMs = 1100
        ..startLeadPerModuleMs = 0;
      expect(
        await session.master.uploadScript(script('0.000,1,3,only')),
        isTrue,
      );
      expect(await session.master.armScriptModules(), isTrue);
      expect(await session.master.startScript(), isTrue);
      // The field fires its single event.
      radio.fireSequences[uid] = 1;
      radio.lastFireMasks[uid] = BigInt.from(4);
      final deadline = DateTime.now().add(const Duration(seconds: 6));
      while (session.master.running && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(session.master.running, isFalse);
      expect(session.master.completed, isTrue);
      expect(session.master.armed, isEmpty);
      expect(session.master.interrupted, isFalse);
      expect(radio.armed[uid], isFalse);
      expect(
        radio.packets.where((p) => p.command == 0x11 && p.target == uid),
        hasLength(1),
      );
      expect(session.master.status, 'Script complete; all modules disarmed');
    });

    test('a module reporting extra outputs stops and disarms all', () async {
      await startRun();
      radio.fireSequences[uid] = 9;
      expect(await session.master.pauseScript(), isFalse);
      expect(session.master.armed, isEmpty);
      expect(session.master.paused, isFalse);
      expect(radio.packets.where((p) => p.command == 0x11), isNotEmpty);
    });

    test(
      'stop ends a paused run without disarming; start begins at 0',
      () async {
        await startRun();
        radio.fireSequences[uid] = 1;
        await session.master.pauseScript();
        expect(await session.master.stopScript(), isTrue);
        expect(session.master.paused, isFalse);
        expect(session.master.armed, {uid});
        expect(await session.master.startScript(), isTrue);
        expect(
          startOffset(radio.packets.lastWhere((p) => p.command == 0x72)),
          0,
        );
        await session.master.emergencyStop();
      },
    );

    test('stop halts a running script and keeps the modules armed', () async {
      await startRun();
      expect(await session.master.stopScript(), isTrue);
      expect(session.master.running, isFalse);
      expect(radio.scriptRunning[uid], isFalse);
      expect(session.master.armed, {uid});
      expect(await session.master.stopScript(), isFalse);
    });

    test('arm arms only the modules holding the script', () async {
      const other = 0x0000beef;
      session.modules[other] = FieldModule(other, 2, 64, 0x20)
        ..seenInScan = true;
      expect(await session.master.armScriptModules(), isFalse);
      await session.master.uploadScript(show());
      expect(await session.master.armScriptModules(), isTrue);
      expect(session.master.armed, {uid});
      expect(radio.armed[other], isNull);
    });

    test('stop all and disarm halts the run and confirms disarm', () async {
      await startRun();
      expect(await session.master.stopAllAndDisarm(), isTrue);
      expect(session.master.running, isFalse);
      expect(session.master.armed, isEmpty);
      expect(session.master.interrupted, isFalse);
      expect(radio.armed[uid], isFalse);
      expect(radio.packets.where((p) => p.command == 0x73), isNotEmpty);
      expect(
        radio.packets.where((p) => p.command == 0x11 && p.target == uid),
        hasLength(1),
      );
    });
  });

  group('show following an audio box', () {
    const box = 0xa0d10b0c;
    const track = 7, file = '007.wav';
    List<int> status(int state, [int position = 1000]) => [
      ...bigEndian(track, 2),
      ...bigEndian(position, 4),
      state,
      200,
    ];

    setUp(() {
      session.values['Firmware'] = 'usb-master-0.4.7';
      radio
        ..infoApp = 'field-module'
        ..infoFirmware = '0.3.3'
        ..boxStatus = status(1);
      session.master
        ..audioStatusEvery = 1
        ..audioSettle = const Duration(milliseconds: 20);
    });

    Future<void> ready() async {
      expect(
        await session.master.uploadScript(
          script('0.000,1,64,first\n1.000,1,1,second\n2.000,1,2,third'),
        ),
        isTrue,
        reason: session.master.status,
      );
      expect(
        await session.master.armScriptModules(),
        isTrue,
        reason: session.master.status,
      );
    }

    Future<bool> start({int offset = 0}) => session.master.startChase(
      boxUid: box,
      file: file,
      audioOffsetMs: offset,
    );

    Future<void> waitUntil(bool Function() done, [int seconds = 3]) async {
      final deadline = DateTime.now().add(Duration(seconds: seconds));
      while (!done() && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    test('every module gets a chase START naming the box, then the box '
        'plays', () async {
      await ready();
      expect(await start(offset: -40), isTrue, reason: session.master.status);
      final starts = radio.packets.where((p) => p.command == 0x72).toList();
      expect(starts, hasLength(1));
      final data = starts.single.data;
      expect(data, hasLength(18));
      expect(readUnsigned(data, 2, 2), (-40) & 0xffff);
      expect(readUnsigned(data, 12, 4), box);
      expect(readUnsigned(data, 16, 2), track);
      final play = radio.packets.indexWhere((p) => p.command == 0x7a);
      expect(play, greaterThan(radio.packets.indexOf(starts.single)));
      expect(radio.packets[play].target, box);
      // No TIME_SYNC: the music is the clock.
      expect(radio.packets.where((p) => p.command == 0x75), isEmpty);
      expect(session.master.running, isTrue);
      expect(session.master.chase, (uid: box, track: track));
      await waitUntil(() => session.master.audioStatus != null);
      expect(radio.packets.where((p) => p.command == 0x74), isNotEmpty);
      expect(session.master.elapsedMs, greaterThanOrEqualTo(1000));
      await session.master.emergencyStop();
    });

    test('a box still playing is stopped before any module listens', () async {
      await ready();
      radio.boxPlaying = true;
      final before = radio.packets.length;
      expect(await start(), isTrue, reason: session.master.status);
      final sent = radio.packets
          .skip(before)
          .map((p) => p.command)
          .where((c) => const [0x7b, 0x79, 0x72, 0x7a].contains(c));
      expect(sent, [0x7b, 0x79, 0x72, 0x7a]);
      await session.master.emergencyStop();
    });

    test('a track the box lacks is refused before any module starts', () async {
      await ready();
      radio.reject = 0x79;
      expect(await start(), isFalse);
      expect(session.master.lastError, contains('could not load 007.wav'));
      expect(radio.packets.where((p) => p.command == 0x72), isEmpty);
      expect(session.master.armed, {uid});
    });

    test('a silent box is refused before any module starts', () async {
      await ready();
      radio.boxStatus = null;
      expect(await start(), isFalse);
      expect(session.master.lastError, contains('did not answer'));
      expect(radio.packets.where((p) => p.command == 0x72), isEmpty);
      expect(session.master.running, isFalse);
    }, timeout: const Timeout(Duration(seconds: 40)));

    test('checking a track reads its length and plays nothing', () async {
      radio.boxStatus = [...status(1), ...bigEndian(90000, 4)];
      expect(await session.master.checkFile(box, file), isTrue);
      expect(session.master.readyTrack, (
        uid: box,
        track: track,
        lengthMs: 90000,
      ));
      expect(radio.packets.where((p) => p.command == 0x7a), isEmpty);
    });

    test('a sound check plays the track and tells modules nothing', () async {
      expect(await session.master.startSoundCheck(box, file), isTrue);
      expect(session.master.soundCheck, (uid: box, track: track, file: file));
      expect(session.master.soundCheckMs, greaterThanOrEqualTo(1000));
      expect(radio.packets.every((p) => p.target == box), isTrue);
      expect(await session.master.stopSoundCheck(), isTrue);
      expect(session.master.soundCheck, isNull);
      expect(radio.boxPlaying, isFalse);
    });

    test('a sound check notices the end of the track', () async {
      expect(await session.master.startSoundCheck(box, file), isTrue);
      radio.boxStatus = status(3, 2500);
      await waitUntil(() => session.master.soundCheck == null);
      expect(session.master.soundCheck, isNull);
      expect(session.master.status, contains('Sound check finished'));
    });

    test('a sound check is refused while anything is armed', () async {
      await ready();
      expect(await session.master.startSoundCheck(box, file), isFalse);
      expect(session.master.lastError, contains('Disarm every module'));
      expect(radio.packets.where((p) => p.command == 0x7a), isEmpty);
    });

    test('STOP also stops a sound check', () async {
      expect(await session.master.startSoundCheck(box, file), isTrue);
      await session.master.emergencyStop();
      expect(
        radio.packets.where((p) => p.command == 0x7b && p.target == box),
        isNotEmpty,
      );
      expect(session.master.soundCheck, isNull);
    });

    test('old module firmware is refused before anything is sent', () async {
      radio.infoFirmware = '0.3.2';
      await ready();
      final before = radio.packets.length;
      expect(await start(), isFalse);
      expect(session.master.lastError, contains('field-module 0.3.3'));
      expect(
        radio.packets
            .skip(before)
            .where((p) => p.command == 0x72 || p.command == 0x7a),
        isEmpty,
      );
      expect(session.master.running, isFalse);
      expect(session.master.armed, {uid}); // nothing started, nothing lost
    });

    test('an older bridge is refused before anything is sent', () async {
      await ready();
      session.values['Firmware'] = 'usb-master-0.4.6';
      expect(await start(), isFalse);
      expect(session.master.lastError, contains('usb-master-0.4.7'));
      expect(radio.packets.where((p) => p.command == 0x72), isEmpty);
    });

    test(
      'a module that ACKs OK (own clock) is stopped with the show',
      () async {
        radio.chaseAck = 0;
        await ready();
        expect(await start(), isFalse);
        expect(session.master.lastError, contains('without following'));
        expect(
          radio.packets.where((p) => p.command == 0x73 && p.target == uid),
          hasLength(1),
        );
        expect(radio.scriptRunning[uid], isFalse);
        expect(radio.packets.where((p) => p.command == 0x7a), isEmpty);
        // Emergency stop: STOP and DISARM broadcasts, and the music.
        expect(radio.packets.where((p) => p.command == 0x11), isNotEmpty);
        expect(
          radio.packets.where((p) => p.command == 0x7b && p.target == box),
          isNotEmpty,
        );
        expect(session.master.chase, isNull);
      },
    );

    test('a refused START (NACK) stops the show', () async {
      radio.chaseAck = 3;
      await ready();
      expect(await start(), isFalse);
      expect(radio.packets.where((p) => p.command == 0x7a), isEmpty);
      expect(session.master.running, isFalse);
    });

    test('the end of the track ends the run, counts unfired cues and '
        'disarms', () async {
      await ready();
      expect(await start(), isTrue);
      radio.fireSequences[uid] = 2; // the audio jumped past one cue
      radio.boxStatus = status(3, 2500);
      await waitUntil(
        () => !session.master.running && !session.master.stopping,
      );
      await waitUntil(() => radio.armed[uid] == false);
      expect(session.master.completed, isTrue);
      expect(session.master.chaseUnfired, 1);
      expect(session.master.armed, isEmpty);
      expect(radio.armed[uid], isFalse);
      expect(session.master.status, contains('1 cue(s) not fired'));
      expect(session.master.chase, isNull);
    });

    test('a box that stops answering ends the run', () async {
      await ready();
      expect(await start(), isTrue);
      radio.boxStatus = null;
      // Each unanswered read waits out the reliable-delivery timeout (~1 s).
      await waitUntil(
        () => !session.master.running && !session.master.stopping,
        6,
      );
      expect(session.master.running, isFalse);
      expect(session.master.status, contains('Audio box stopped answering'));
      expect(radio.packets.where((p) => p.command == 0x11), isNotEmpty);
    });

    test('a box that stopped the track ends the run', () async {
      await ready();
      expect(await start(), isTrue);
      radio.boxStatus = status(0);
      await waitUntil(
        () => !session.master.running && !session.master.stopping,
      );
      expect(session.master.status, contains('Audio box stopped the music'));
      expect(session.master.armed, isEmpty);
    });

    test('another track on the box ends the run', () async {
      await ready();
      expect(await start(), isTrue);
      radio.boxStatus = [0, 8, ...status(1).sublist(2)];
      await waitUntil(
        () => !session.master.running && !session.master.stopping,
      );
      expect(session.master.status, contains('another file'));
    });

    test(
      'stop halts the modules, then the music; modules stay armed',
      () async {
        await ready();
        expect(await start(), isTrue);
        expect(await session.master.pauseScript(), isFalse);
        expect(session.master.running, isTrue);
        expect(
          await session.master.stopScript(),
          isTrue,
          reason: session.master.status,
        );
        final stop = radio.packets.indexWhere((p) => p.command == 0x73);
        final music = radio.packets.indexWhere((p) => p.command == 0x7b);
        expect(stop, greaterThanOrEqualTo(0));
        expect(music, greaterThan(stop));
        expect(radio.packets[music].target, box);
        expect(radio.scriptRunning[uid], isFalse);
        expect(session.master.armed, {uid});
        expect(session.master.chase, isNull);
      },
    );

    test('codec: version checks and audio status', () {
      expect(bridgeSupportsChase('usb-master-0.4.7'), isTrue);
      expect(bridgeSupportsChase('usb-master-0.5.0'), isTrue);
      expect(bridgeSupportsChase('usb-master-0.4.6'), isFalse);
      expect(bridgeSupportsChase('usb-monitor-0.3.4'), isFalse);
      expect(moduleSupportsChase('field-module', '0.3.3'), isTrue);
      expect(moduleSupportsChase('field-module', '0.10.0'), isTrue);
      expect(moduleSupportsChase('field-module', '0.3.2'), isFalse);
      expect(moduleSupportsChase('nrf-dummy', '0.2.3'), isTrue);
      expect(moduleSupportsChase('nrf-dummy', '0.2.2'), isFalse);
      expect(moduleSupportsChase('audio-box', '9.9.9'), isFalse);
      expect(moduleSupportsChase('field-module', null), isFalse);
      final parsed = AudioStatus.parse([
        ...status(2, 0x01020304),
        ...bigEndian(90000, 4),
      ]);
      expect(parsed.positionMs, 0x01020304);
      expect(parsed.state, ShowState.paused);
      expect(parsed.lengthMs, 90000);
      expect(
        () => AudioStatus.parse([0, 7, 0, 0, 0, 0, 4, 0]),
        throwsFormatException,
      );
      expect(() => scriptStartChase(uid, 1, 0, track), throwsArgumentError);
      expect(
        () => scriptStartChase(uid, 1, box, track, 40000),
        throwsArgumentError,
      );
    });
  });

  testWidgets('script runner walks send, arm, start, pause, resume and stop', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 1600));
    final document = script('0.000,1,64,first\n1.000,1,1,second');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ListenableBuilder(
              listenable: session,
              builder: (_, _) =>
                  ScriptRunnerPanel(session: session, script: document),
            ),
          ),
        ),
      ),
    );
    bool enabled(String label) {
      final button = tester.widget<ButtonStyleButton>(
        find
            .ancestor(
              of: find.text(label),
              matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
            )
            .first,
      );
      return button.onPressed != null;
    }

    Future<void> press(String label) async {
      await tester.tap(find.text(label));
      // Radio I/O runs on real time; settle delays run on the test clock.
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 5));
      }
      expect(tester.takeException(), isNull, reason: label);
    }

    expect(find.text('NOT SENT'), findsOneWidget);
    expect(find.text('STOP ALL & DISARM'), findsOneWidget);
    expect(enabled('Start'), isFalse);
    expect(enabled('Arm'), isFalse);
    await press('Send to modules');
    expect(find.text('READY'), findsOneWidget);
    expect(enabled('Start'), isFalse);
    await press('Arm');
    expect(find.text('ARMED'), findsOneWidget);
    expect(enabled('Send to modules'), isFalse);
    expect(enabled('Start'), isTrue);
    await press('Start');
    expect(find.text('RUNNING'), findsOneWidget);
    expect(enabled('Pause'), isTrue);
    radio.fireSequences[uid] = 1;
    await press('Pause');
    expect(find.text('PAUSED'), findsOneWidget);
    expect(find.text('Resume'), findsOneWidget);
    await press('Resume');
    expect(find.text('RUNNING'), findsOneWidget);
    await press('Stop');
    expect(find.text('ARMED'), findsOneWidget);
    await press('STOP ALL & DISARM');
    expect(session.master.armed, isEmpty);
    expect(find.text('READY'), findsOneWidget);
    await tester.binding.setSurfaceSize(null);
  });

  testWidgets('step through: fire next, skip, and the last fired', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 1600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final document = ScriptDocument.parse(
      'show.nfs',
      '#Event Time,Channel,Cue,Description,#Position,#Angle\n'
          '0.000,1,64,Comet,Left,-30\n'
          '1.000,1,1,Mine,,\n'
          '2.000,1,2,Shell,Centre,0\nEND',
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ListenableBuilder(
              listenable: session,
              builder: (_, _) =>
                  ScriptRunnerPanel(session: session, script: document),
            ),
          ),
        ),
      ),
    );
    Future<void> press(Finder button) async {
      await tester.tap(button);
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 5));
      }
      expect(tester.takeException(), isNull);
    }

    String text(String key) => tester.widget<Text>(find.byKey(Key(key))).data!;

    radio.stepMasks[2000] = BigInt.two; // cue 2
    await press(find.text('Send to modules'));
    await press(find.text('Arm'));
    expect(find.byKey(const Key('step-panel')), findsNothing);
    expect(find.textContaining('Next: '), findsOneWidget);
    await press(find.text('Step through'));
    expect(find.text('STEP MODE'), findsOneWidget);
    // The step panel says what's next instead.
    expect(find.textContaining('Next: '), findsNothing);
    expect(text('step-heading'), 'Step 1 of 3 • 0:00.0 in the script');
    expect(find.text('Group 1 • cue 64 — Comet • Left • -30°'), findsOneWidget);
    expect(find.text('Start'), findsOneWidget);
    expect(
      tester
          .widget<ButtonStyleButton>(
            find.ancestor(
              of: find.text('Start'),
              matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
            ),
          )
          .onPressed,
      isNull,
    );

    await press(find.byKey(const Key('fire-next')));
    expect(text('step-heading'), 'Step 2 of 3 • 0:01.0 in the script');
    expect(
      text('last-step'),
      'Last fired: Group 1 • cue 64 — Comet • Left • -30°',
    );
    expect(find.text('Group 1 • cue 1 — Mine'), findsOneWidget);

    await press(find.byKey(const Key('skip-step')));
    expect(text('step-heading'), 'Step 3 of 3 • 0:02.0 in the script');
    await press(find.byKey(const Key('fire-next')));
    expect(text('step-heading'), 'All 3 steps done');
    expect(find.byKey(const Key('fire-next')), findsNothing);
    expect(
      find.text('The modules are still armed. Disarm them when it is safe.'),
      findsOneWidget,
    );
    expect(
      text('last-step'),
      'Last fired: Group 1 • cue 2 — Shell • Centre • 0°',
    );
    expect(radio.packets.where((p) => p.command == 0x76), hasLength(2));
    await press(find.text('Disarm'));
    expect(session.master.armed, isEmpty);
    expect(find.textContaining('still armed'), findsNothing);
  });

  testWidgets('manual fire grid is disabled until armed, then fires a cue', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 1600));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ListenableBuilder(
              listenable: session,
              builder: (_, _) => ManualFirePanel(session: session),
            ),
          ),
        ),
      ),
    );
    final cue5 = find.bySemanticsLabel('Fire cue 5');
    expect(cue5, findsOneWidget);
    expect(find.text('Manual fire disabled - not armed'), findsOneWidget);
    await tester.tap(cue5);
    await tester.pump();
    expect(radio.packets.where((p) => p.command == 0x20), isEmpty);

    await tester.runAsync(session.master.armAll);
    await tester.pump();
    expect(find.text('Manual fire disabled - not armed'), findsNothing);

    await tester.tap(cue5);
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();
    final fire = radio.packets.where((p) => p.command == 0x20).single;
    expect(fire.target, uid);
    expect(fire.data, [0x10]);
    expect(session.master.lastFire, (uid: uid, cue: 5));
    expect(find.text('Last sent: 0x12FF5678 cue 5'), findsOneWidget);
    await tester.binding.setSurfaceSize(null);
  });

  testWidgets('module tools live in the module card Settings, with RSSI', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    session.modules[uid]!.rssi = -61;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListenableBuilder(
            listenable: session,
            builder: (_, _) => SingleChildScrollView(
              child: FieldModulesPanel(session: session),
            ),
          ),
        ),
      ),
    );
    // Signal strength sits beside the battery in the module header.
    expect(find.text('-61 dBm'), findsOneWidget);
    await openModules(tester);
    expect(find.text('Speed test'), findsNothing);
    await tester.ensureVisible(find.text('Settings'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();
    expect(find.text('Diagnostics and maintenance'), findsOneWidget);
    for (final label in [
      'Speed test',
      'Range test (20 pings)',
      'Raw ADC',
      'Calibration',
      'Set unique ID',
      'Set network',
      'Set channel',
      'Reboot module',
    ]) {
      final button = find.widgetWithText(OutlinedButton, label);
      expect(button, findsOneWidget, reason: label);
      expect(tester.widget<OutlinedButton>(button).onPressed, isNotNull);
    }
    expect(find.text('Physical output state: not read'), findsOneWidget);
    await tester.ensureVisible(find.text('Refresh physical output state'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Refresh physical output state'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Physical outputs: disarmed'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.binding.setSurfaceSize(null);
  });

  testWidgets('radio tools live on the Radio page', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListView(children: [RadioMaintenance(session: session)]),
        ),
      ),
    );
    await tester.tap(find.text('Radio settings and maintenance'));
    await tester.pumpAndSettle();
    for (final label in [
      'Set radio network',
      'Set radio channel',
      'Scan channels',
      'Clear radio statistics',
      'Reset radio',
    ]) {
      expect(find.widgetWithText(OutlinedButton, label), findsOneWidget);
    }
    // Nothing to offer on monitor firmware.
    session.values['Firmware'] = 'usb-monitor-0.3.1';
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: RadioMaintenance(session: session)),
      ),
    );
    expect(find.text('Radio settings and maintenance'), findsNothing);
  });
}
