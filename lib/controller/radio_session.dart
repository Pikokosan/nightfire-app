import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../protocol/bridge_codec.dart';
import '../protocol/nfcp_codec.dart';
import '../log/script_tally.dart';
import '../log/show_log.dart';
import '../protocol/interface_status.dart';
import '../transport/radio_transport.dart';
import '../usb_install/board_firmware.dart' show isWholeAudioFirmware;
import 'field_module.dart';
import 'system_arm_status.dart';
import '../protocol/master_codec.dart';
import '../scripts/script_document.dart';
import '../scripts/show_audio.dart';

part 'master_controller.dart';

/// A field module's NACK (0x51) for [command] with its reason [code].
class ModuleRejection extends StateError {
  ModuleRejection(this.command, this.code, super.message);
  final int command, code;
}

class RadioSession extends ChangeNotifier {
  RadioSession(
    this.transport, {
    this.isDemo = false,
    this.discoveryRounds = 4,
    this.discoveryInterval = const Duration(milliseconds: 900),
    this.moduleTimeout = const Duration(seconds: 4),
  }) {
    _reader = transport.incoming.listen(
      _receive,
      onError: (Object error) {
        if (ready) _logLost('Radio connection lost: $error');
        status = '$error';
        ready = false;
        _epoch++;
        _cancelPending();
        for (final module in modules.values) {
          module.seenInScan = false;
        }
        notifyListeners();
      },
    );
    preferencesLoaded = _loadPreferences();
  }
  final RadioTransport transport;

  /// Runs on simulated modules (Settings > Demo mode), not a real radio.
  final bool isDemo;

  /// Where arming, firing and faults are recorded, if anywhere.
  ShowLog? log;

  /// Called just before modules are armed, for the log.
  VoidCallback? beforeArming;

  void _note(
    ShowLogKind kind,
    String text, {
    int? uid,
    int? cue,
    DateTime? time,
    bool keep = true,
  }) => log?.add(
    kind,
    text,
    uid: uid,
    group: modules[uid]?.group,
    cue: cue,
    time: time,
    keep: keep,
  );

  /// Closes the log of this connection. Call before the arm state is cleared.
  void _logLost(String reason, {bool expected = false}) {
    final armed = master.armed.length;
    master.tally.lost();
    _note(
      expected && armed == 0 ? ShowLogKind.info : ShowLogKind.error,
      armed == 0
          ? reason
          : '$reason with $armed module${armed == 1 ? '' : 's'} armed. '
                'Their state is unconfirmed.',
      keep: armed > 0,
    );
    log?.end();
  }

  int? _loggedKey;

  void _logInterface(InterfaceStatus? before, InterfaceStatus now) {
    if (now.switchPin != null &&
        now.switchPosition != 0 &&
        now.switchPosition != _loggedKey) {
      final turned = _loggedKey != null;
      _loggedKey = now.switchPosition;
      final position = now.switchPosition == 2 ? 'ARM' : 'SAFE';
      _note(
        armKeyLockout ? ShowLogKind.warning : ShowLogKind.info,
        turned
            ? 'ARM key turned to $position'
            : 'ARM key is on $position'
                  '${armKeyLockout ? '. Arming is blocked until it is turned to SAFE' : ''}',
        keep: false,
      );
    }
    final fault = SystemArmStatus.faultText(now.faults);
    final previous = SystemArmStatus.faultText(before?.faults ?? 0);
    if (fault == previous) return;
    _note(
      fault == null ? ShowLogKind.info : ShowLogKind.error,
      fault == null
          ? 'Command module fault cleared'
          : 'Command module fault: $fault',
    );
  }

  void _logReading(FieldModule module) {
    final reading = module.resistance;
    if (reading == null) return;
    final states = <String, List<int>>{};
    for (final (index, cue) in reading.cues.indexed) {
      states.putIfAbsent(cue.label, () => []).add(index + 1);
    }
    _note(
      ShowLogKind.info,
      'Continuity: ${[for (final state in states.entries) '${cueList(state.value)} ${state.key.toLowerCase()}'].join('; ')}',
      uid: module.uid,
      keep: false,
    );
  }

  /// Logged when a module stops or starts answering, not at every check.
  void _setNoReply(FieldModule module, bool noReply) {
    if (module.noReply == noReply) return;
    module.noReply = noReply;
    _note(
      noReply ? ShowLogKind.warning : ShowLogKind.info,
      noReply
          ? 'No reply to a continuity check'
          : 'Answering continuity checks again',
      uid: module.uid,
      keep: false,
    );
  }

  /// Completes once the settings saved on this device are in place.
  late final Future<void> preferencesLoaded;
  late final MasterController master = MasterController(this);
  final int discoveryRounds;
  final Duration discoveryInterval;
  final Duration moduleTimeout;

  /// Every discovered node: field modules, dummies and audio boxes.
  final modules = <int, FieldModule>{};

  /// The nodes with cues, which arm, fire and run scripts.
  Iterable<FieldModule> get fieldModules =>
      modules.values.where((module) => !module.isAudioBox);

  /// Audio boxes (device type 0x30): no cues, never armed.
  Iterable<FieldModule> get audioBoxes =>
      modules.values.where((module) => module.isAudioBox);
  int? _discoverNonce;
  int _nonce = 0;
  Completer<NfcpPacket>? _modulePending;
  int? _moduleUid;
  int? _moduleCommand;
  int? _moduleResponse;
  Completer<int>? _groupReadback;
  int? _groupReadbackUid;
  bool get canSetModuleGroup =>
      canQueryModules &&
      interfaceStatus?.supportsGroupSettings == true &&
      master.armed.isEmpty &&
      !master.running &&
      !master.stepping;
  bool get canQueryModules =>
      ready &&
      master.armed.isEmpty &&
      !master.running &&
      !master.stepping &&
      (values['Firmware']?.startsWith('usb-monitor-0.2') == true ||
          values['Firmware']?.startsWith('usb-monitor-0.3') == true ||
          isMasterFirmware(values['Firmware']));
  InterfaceStatus? interfaceStatus;

  /// Status LED brightness reported by the bridge (1-255), or null when the
  /// bridge can't change it or hasn't been asked yet.
  int? ledBrightness;
  bool get supportsLedBrightness =>
      ready && interfaceStatus?.supportsLedBrightness == true;

  /// Sets and saves the bridge's status LED brightness (1-255). The bridge
  /// refuses while modules may be armed.
  Future<void> setLedBrightness(int value) async {
    if (!supportsLedBrightness) {
      throw StateError('This radio cannot change its LED brightness');
    }
    if (master.armed.isNotEmpty) {
      throw StateError('Disarm all modules before changing the LED brightness');
    }
    final reply = await _request(0x1B, [value.clamp(1, 255)]);
    if (reply.payload.length == 1) ledBrightness = reply.payload[0];
    notifyListeners();
  }

  MasterHeartbeatStatus? masterHeartbeatStatus;

  /// Safety lockout: the bridge's ARM key was on when the app connected (or
  /// when the bridge powered up) and has not been turned to SAFE since.
  /// Arming is refused while it is set. The bridge reports it itself
  /// (usb-master-0.4.3+); the app also latches it from the first status
  /// after connecting, so older bridge firmware is covered too.
  bool get armKeyLockout =>
      _armKeyLatch || interfaceStatus?.armKeyLatched == true;
  bool _armKeyLatch = false;

  void _updateArmKeyLatch(InterfaceStatus status, bool firstStatus) {
    if (status.switchPin == null) {
      _armKeyLatch = false;
    } else if (status.switchPosition == 1) {
      _armKeyLatch = false;
    } else if (firstStatus && status.switchPosition == 2) {
      _armKeyLatch = true;
    }
  }

  Timer? _heartbeatTimer;
  bool _heartbeatInFlight = false;
  int _hostSession = 0;
  late final StreamSubscription<List<int>> _reader;
  UsbLineDecoder _decoder = UsbLineDecoder();
  final _pending = <int, (int, Completer<BridgeFrame>)>{};
  int _sequence = 0;
  bool busy = false;
  String? continuityProgress;

  /// After discovery, each heartbeat checks the continuity of one random
  /// discovered module while nothing is armed, running or busy. Saved on
  /// this device (Settings tab).
  static const autoContinuityKey = 'auto_continuity_v1';
  bool _autoContinuity = true;
  bool get autoContinuity => _autoContinuity;
  set autoContinuity(bool enabled) {
    if (_autoContinuity == enabled) return;
    _autoContinuity = enabled;
    notifyListeners();
    unawaited(_savePreferences());
  }

  /// Connect by itself when the radio is plugged in (Android). Saved on this
  /// device.
  static const autoConnectKey = 'auto_connect_v1';
  bool _autoConnect = true;
  bool get autoConnect => _autoConnect;
  set autoConnect(bool enabled) {
    if (_autoConnect == enabled) return;
    _autoConnect = enabled;
    notifyListeners();
    unawaited(_savePreferences());
  }

  /// How long a fired cue output is held on, in ms. Saved on this device and
  /// sent to the field modules from Settings (field-module 0.3.1+, which
  /// save it themselves).
  static const firePulseKey = 'fire_pulse_ms_v1';
  static const firePulseMinMs = 1;
  static const firePulseMaxMs = 2000;
  static const firePulseDefaultMs = 5;
  int _firePulseMs = firePulseDefaultMs;
  int get firePulseMs => _firePulseMs;
  set firePulseMs(int value) {
    final clamped = value.clamp(firePulseMinMs, firePulseMaxMs);
    if (_firePulseMs == clamped) return;
    _firePulseMs = clamped;
    notifyListeners();
    unawaited(_savePreferences());
  }

  /// The bridge relays the cue hold time command (usb-master-0.4.5+).
  bool get supportsFirePulse =>
      ready && interfaceStatus?.supportsFirePulse == true;

  Future<void> _loadPreferences() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getBool(autoContinuityKey);
      final pulse = prefs.getInt(firePulseKey);
      final connect = prefs.getBool(autoConnectKey);
      if (_disposed) return;
      if (connect != null && connect != _autoConnect) {
        _autoConnect = connect;
        notifyListeners();
      }
      if (saved != null && saved != _autoContinuity) {
        _autoContinuity = saved;
        notifyListeners();
      }
      if (pulse != null &&
          pulse >= firePulseMinMs &&
          pulse <= firePulseMaxMs &&
          pulse != _firePulseMs) {
        _firePulseMs = pulse;
        notifyListeners();
      }
    } catch (_) {
      // No storage (tests): keep the default.
    }
  }

  Future<void> _savePreferences() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(autoContinuityKey, _autoContinuity);
      // A hold time tried in the demo must not be what real modules get.
      if (!isDemo) await prefs.setInt(firePulseKey, _firePulseMs);
      await prefs.setBool(autoConnectKey, _autoConnect);
    } catch (_) {}
  }

  Future<void>? _autoCheck;
  final _random = math.Random();
  bool get autoContinuityRunning => _autoCheck != null;
  bool ready = false;
  String status = 'Connect the radio using a USB data cable.';
  Map<String, String> values = {};
  DateTime? lastUpdate;
  int _epoch = 0;
  bool _disposed = false;

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  void _cancelPending() {
    master.invalidate();
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    interfaceStatus = null;
    ledBrightness = null;
    _armKeyLatch = false;
    masterHeartbeatStatus = null;
    _discoverNonce = null;
    final groupReadback = _groupReadback;
    _groupReadback = null;
    _groupReadbackUid = null;
    if (groupReadback != null && !groupReadback.isCompleted) {
      groupReadback.completeError(StateError('Session ended'));
    }
    final modulePending = _modulePending;
    _modulePending = null;
    if (modulePending != null && !modulePending.isCompleted) {
      modulePending.completeError(StateError('Session ended'));
    }
    for (final pending in _pending.values.toList()) {
      if (!pending.$2.isCompleted) {
        pending.$2.completeError(StateError('Session ended'));
      }
    }
    _pending.clear();
  }

  void _receive(List<int> bytes) {
    for (final frame in _decoder.add(bytes)) {
      if (frame.command == 0x11 &&
          frame.flags == 0 &&
          frame.payload.length >= 3) {
        final packet = decodeNfcp(frame.payload.sublist(3));
        if (packet != null && packet.kind == 0xfa) {
          var rssi = readUnsigned(frame.payload, 0, 2);
          if (rssi >= 32768) rssi -= 65536;
          // Mesh bridges put the frame's hop count in the third byte
          // (always 0 before).
          _receiveModule(packet, rssi, frame.payload[2]);
        }
        continue;
      }
      final pending = _pending[frame.sequence];
      if (pending == null ||
          frame.flags & 2 == 0 ||
          frame.command != pending.$1) {
        continue;
      }
      if (frame.flags & 4 != 0) {
        pending.$2.completeError(
          StateError('Bridge rejected command ${frame.command}'),
        );
      } else {
        pending.$2.complete(frame);
      }
      _pending.remove(frame.sequence);
    }
  }

  Future<BridgeFrame> _request(
    int command, [
    List<int> payload = const [],
    Duration timeout = const Duration(seconds: 4),
  ]) async {
    _sequence = (_sequence + 1) & 255;
    final sequence = _sequence;
    final completion = Completer<BridgeFrame>();
    _pending[sequence] = (command == 1 ? 2 : command, completion);
    try {
      final results =
          await Future.wait<Object?>([
            transport.write(usbLine(BridgeFrame(sequence, command, payload))),
            completion.future,
          ], eagerError: true).timeout(
            timeout,
            onTimeout: () {
              throw TimeoutException(
                'Radio did not reply to command 0x${command.toRadixString(16)}. Check USB monitor firmware.',
              );
            },
          );
      return results[1] as BridgeFrame;
    } finally {
      _pending.remove(sequence);
    }
  }

  /// Pairing (usb-master-0.4.5+): the bridge offers its network and channel
  /// on the pairing channel; modules in pairing mode (LCD menu → Pair, or UP
  /// held at power-up) take them and reply.
  bool get supportsPairing => ready && interfaceStatus?.supportsPairing == true;
  bool get canPair =>
      supportsPairing &&
      !busy &&
      master.armed.isEmpty &&
      !master.running &&
      !master.stepping;
  static const pairingSeconds = 10;
  DateTime? pairingUntil;
  bool get pairing => pairingUntil != null;

  /// UIDs that accepted the offer in the current or last pairing window.
  final pairedUids = <int>{};
  int? _pairNonce;

  /// Opens a pairing window, collects the modules that pair, then runs
  /// discovery so they show on the Modules page. Returns the paired UIDs.
  Future<Set<int>> pairModules({int seconds = pairingSeconds}) async {
    if (!canPair) {
      throw StateError(
        supportsPairing
            ? 'Disarm and wait for other work to finish before pairing'
            : 'Pairing needs radio firmware usb-master-0.4.5 or newer',
      );
    }
    busy = true;
    final epoch = _epoch;
    pairedUids.clear();
    _pairNonce = null;
    pairingUntil = DateTime.now().add(Duration(seconds: seconds));
    status = 'Pairing: put modules in pairing mode now…';
    notifyListeners();
    try {
      await _request(0x1C, [seconds]);
      await Future<void>.delayed(Duration(seconds: seconds, milliseconds: 300));
    } catch (error) {
      if (epoch == _epoch) status = 'Pairing failed: $error';
      rethrow;
    } finally {
      pairingUntil = null;
      busy = false;
      notifyListeners();
    }
    if (epoch != _epoch) return {...pairedUids};
    final paired = {...pairedUids};
    if (paired.isNotEmpty) await discoverModules();
    status = paired.isEmpty
        ? 'No module paired. On the module choose Pair in the menu, or '
              'hold UP while powering it on, then pair again.'
        : 'Paired ${paired.length} module${paired.length == 1 ? '' : 's'}. '
              '$status';
    notifyListeners();
    return paired;
  }

  void _receivePairing(NfcpPacket packet) {
    final data = packet.data;
    if (data.length != 7) return;
    final network = values['Network'];
    // The module echoes the offer: network, channel, nonce, then its group.
    _pairNonce ??= readUnsigned(data, 3, 2);
    if (readUnsigned(data, 3, 2) != _pairNonce) return;
    if (network != null &&
        int.tryParse(network.replaceFirst('0x', ''), radix: 16) !=
            readUnsigned(data, 0, 2)) {
      return;
    }
    if (pairedUids.add(packet.source)) {
      status =
          'Paired 0x${packet.source.toRadixString(16).padLeft(8, '0').toUpperCase()}'
          ' (group ${readUnsigned(data, 5, 2)})';
      notifyListeners();
    }
  }

  void _receiveModule(NfcpPacket packet, int rssi, [int hops = 0]) {
    if (packet.command == 0x35) {
      if (pairingUntil != null) _receivePairing(packet);
      return;
    }
    if (_discoverNonce != null && packet.command == 0x41) {
      final data = packet.data;
      if (data.length != 10 && data.length != 12) return;
      if (data.length == 12 && readUnsigned(data, 10, 2) != _discoverNonce) {
        return;
      }
      // An audio box reports 0 cues; every other node has 1-64.
      if (readUnsigned(data, 2, 4) != packet.source ||
          (data[6] < 1 && data[7] != FieldModule.audioBoxType) ||
          data[6] > 64) {
        return;
      }
      final previous = modules[packet.source];
      final module = previous != null && previous.cueCount == data[6]
          ? previous
          : FieldModule(
              packet.source,
              readUnsigned(data, 0, 2),
              data[6],
              data[7],
              protocolVersion: data[8],
            );
      module.lastSeen = DateTime.now();
      module.group = readUnsigned(data, 0, 2);
      module.seenInScan = true;
      module.rssi = rssi;
      module.hops = hops;
      modules[packet.source] = module;
      if (packet.source == _groupReadbackUid &&
          _groupReadback != null &&
          !_groupReadback!.isCompleted) {
        _groupReadback!.complete(module.group);
      }
      notifyListeners();
    }
    final pending = _modulePending;
    if (pending == null || pending.isCompleted || packet.source != _moduleUid) {
      return;
    }
    final rejected =
        packet.command == 0x51 &&
        packet.data.length == 2 &&
        packet.data[0] == _moduleCommand;
    if (packet.command != _moduleResponse && !rejected) return;
    if (packet.command == 0x50 &&
        (packet.data.length != 2 || packet.data[0] != _moduleCommand)) {
      return;
    }
    final module = modules[packet.source];
    if (module != null) {
      module.lastSeen = DateTime.now();
      module.rssi = rssi;
      module.hops = hops;
    }
    if (rejected) {
      pending.completeError(
        ModuleRejection(
          _moduleCommand!,
          packet.data[1],
          _moduleCommand == 0x31 && packet.data[1] == 1
              ? 'Module is armed. Disarm it before changing its group.'
              : 'Module rejected request (code ${packet.data[1]})',
        ),
      );
    } else {
      pending.complete(packet);
    }
  }

  Future<NfcpPacket> _queryModule(
    int uid,
    int command,
    int response, {
    List<int>? frame,
    Duration? timeout,
  }) async {
    final completion = Completer<NfcpPacket>();
    _modulePending = completion;
    _moduleUid = uid;
    _moduleCommand = command;
    _moduleResponse = response;
    final request = frame ?? moduleQuery(uid, command);
    final wait = timeout ?? moduleTimeout;
    // A mesh bridge delivers the request itself (route, retries with the
    // same message id, then flood); the reply still arrives as a normal
    // module frame and completes `completion`.
    final reliable = supportsReliableDelivery(values['Firmware']);
    final send = reliable
        ? _request(
            0x1a,
            reliablePayload(uid, wait, request),
            wait + const Duration(seconds: 1),
          ).then((answer) {
            final delivery = Delivery.parse(answer.payload);
            final module = modules[uid];
            if (delivery != null && module != null) {
              module.attempts = delivery.attempts;
              module.routeAt = DateTime.now();
              module.lastDeliveryFailed = !delivery.delivered;
              if (delivery.delivered) {
                module.route = delivery.route;
                module.relay = delivery.relay;
                module.routeCounts.update(
                  delivery.route,
                  (count) => count + 1,
                  ifAbsent: () => 1,
                );
              } else {
                module.failedDeliveries++;
              }
            }
            if (delivery != null && !delivery.delivered) {
              throw TimeoutException(
                'No reply from module ${modules[uid]?.id ?? uid} '
                '(${delivery.attempts} attempts)',
              );
            }
            return answer;
          })
        : _request(0x10, request);
    try {
      final results =
          await Future.wait<Object?>([
            send,
            completion.future,
          ], eagerError: true).timeout(
            reliable ? wait + const Duration(seconds: 1) : wait,
            onTimeout: () {
              throw TimeoutException(
                'No reply from module ${modules[uid]?.id ?? uid}',
              );
            },
          );
      return results[1] as NfcpPacket;
    } finally {
      if (identical(_modulePending, completion)) _modulePending = null;
    }
  }

  Future<void> discoverModules() async {
    if (busy || !canQueryModules) return;
    busy = true;
    await waitForAutoContinuity();
    final epoch = _epoch;
    for (final module in modules.values) {
      module.seenInScan = false;
    }
    _nonce = (_nonce + DateTime.now().microsecond + 1) & 65535;
    _discoverNonce = _nonce;
    status = 'Discovering field modules…';
    notifyListeners();
    try {
      for (var round = 0; round < discoveryRounds; round++) {
        if (epoch != _epoch || !ready) return;
        await _request(0x10, discoverQuery(_nonce));
        await Future<void>.delayed(discoveryInterval);
      }
      _discoverNonce = null;
      for (final module
          in modules.values.where((module) => module.seenInScan).toList()) {
        if (epoch != _epoch || !ready) return;
        try {
          module.info = moduleInfo(
            (await _queryModule(module.uid, 0x52, 0x53)).data,
          );
          module.error = null;
          final millivolts = int.tryParse(module.info['Battery mV'] ?? '') ?? 0;
          _note(
            ShowLogKind.info,
            [
              'Found: ${module.isAudioBox ? 'audio box' : '${module.cueCount} cues'}',
              if (millivolts > 0)
                'battery ${(millivolts / 1000).toStringAsFixed(2)} V',
              if (module.rssi != null) 'signal ${module.rssi} dBm',
            ].join(', '),
            uid: module.uid,
            keep: false,
          );
        } catch (error) {
          module.error = '$error';
          _note(
            ShowLogKind.warning,
            'Found, but its details could not be read: $error',
            uid: module.uid,
            keep: false,
          );
        }
      }
      if (epoch != _epoch) return;
      final count = fieldModules.where((module) => module.seenInScan).length;
      final boxes = audioBoxes.where((module) => module.seenInScan).length;
      final found = [
        if (count > 0) '$count field module${count == 1 ? '' : 's'}',
        if (boxes > 0) '$boxes audio box${boxes == 1 ? '' : 'es'}',
      ];
      status = found.isEmpty
          ? 'No field modules replied. Check their power, network and channel.'
          : '${found.join(' and ')} discovered';
    } catch (error) {
      if (epoch == _epoch) status = '$error';
    } finally {
      _discoverNonce = null;
      busy = false;
      notifyListeners();
    }
  }

  Future<bool> setModuleGroup(int uid, int group) async {
    final module = modules[uid];
    if (busy || !canSetModuleGroup || module == null || !module.seenInScan) {
      return false;
    }
    if (group < 0 || group > 65535) {
      throw ArgumentError('Group must be 0–65535.');
    }
    if (group == module.group) return true;
    if (fieldModules.any((other) => other.uid != uid && other.group == group)) {
      throw ArgumentError(
        'Group $group is already assigned to another discovered module.',
      );
    }
    busy = true;
    await waitForAutoContinuity();
    final epoch = _epoch;
    module.error = null;
    status = 'Saving group $group on ${module.id}…';
    notifyListeners();
    try {
      final ack = await _queryModule(
        uid,
        0x31,
        0x50,
        frame: moduleGroupSetting(uid, group),
      );
      if (epoch != _epoch || !ready) return false;
      if (ack.data.length != 2 || ack.data[0] != 0x31 || ack.data[1] != 0) {
        throw StateError('Module did not acknowledge the group change.');
      }
      final readback = Completer<int>();
      _groupReadback = readback;
      _groupReadbackUid = uid;
      _nonce = (_nonce + DateTime.now().microsecond + 1) & 65535;
      _discoverNonce = _nonce;
      status = 'Confirming group $group on ${module.id}…';
      notifyListeners();
      int? confirmed;
      for (var round = 0; round < discoveryRounds; round++) {
        if (epoch != _epoch || !ready) return false;
        try {
          final replies =
              await Future.wait<Object>([
                _request(0x10, discoverQuery(_nonce)),
                readback.future,
              ], eagerError: true).timeout(
                discoveryInterval == Duration.zero
                    ? moduleTimeout
                    : discoveryInterval,
              );
          confirmed = replies[1] as int;
          break;
        } on TimeoutException {
          if (round == discoveryRounds - 1) rethrow;
        }
      }
      if (epoch != _epoch || !ready) return false;
      if (confirmed != group) {
        throw StateError('Group readback was $confirmed; expected $group.');
      }
      status = '${module.id} group $group saved and confirmed';
      return true;
    } catch (error) {
      if (epoch == _epoch) {
        module.seenInScan = false;
        module.error =
            'Group change unconfirmed: $error. Run discovery before using this module.';
        status = module.error!;
      }
      return false;
    } finally {
      _groupReadback = null;
      _groupReadbackUid = null;
      _discoverNonce = null;
      busy = false;
      notifyListeners();
    }
  }

  Future<void> readModule(int uid, {bool resistance = false}) async {
    final module = modules[uid];
    if (busy || !canQueryModules || module == null) return;
    busy = true;
    try {
      await waitForAutoContinuity();
      await _readModule(uid, _epoch, resistance: resistance);
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> checkAllContinuity() async {
    if (busy || !canQueryModules || fieldModules.isEmpty) return;
    busy = true;
    await waitForAutoContinuity();
    final epoch = _epoch;
    final uids = fieldModules.map((module) => module.uid).toList()..sort();
    var updated = 0;
    var failed = 0;
    try {
      for (var index = 0; index < uids.length; index++) {
        if (epoch != _epoch || !canQueryModules) return;
        continuityProgress = 'Checking module ${index + 1} of ${uids.length}…';
        notifyListeners();
        final success = await _readModule(uids[index], epoch, resistance: true);
        if (epoch != _epoch || !canQueryModules) return;
        if (success) {
          updated++;
        } else {
          failed++;
        }
      }
      status = 'Continuity check complete: $updated updated, $failed failed.';
    } finally {
      continuityProgress = null;
      busy = false;
      notifyListeners();
    }
  }

  Future<bool> _readModule(
    int uid,
    int epoch, {
    required bool resistance,
  }) async {
    final module = modules[uid];
    if (module == null || epoch != _epoch || !canQueryModules) return false;
    module.error = null;
    if (resistance) {
      module.resistance = null;
      module.measuredAt = null;
    }
    status = 'Reading ${module.id}…';
    notifyListeners();
    try {
      NfcpPacket reply;
      var continuityOnly = false;
      try {
        reply = await _queryModule(
          uid,
          resistance ? 0x24 : 0x52,
          resistance ? 0x25 : 0x53,
        );
      } on TimeoutException {
        if (!resistance || epoch != _epoch || !ready) rethrow;
        status = 'Trying legacy continuity for ${module.id}…';
        notifyListeners();
        reply = await _queryModule(uid, 0x22, 0x23);
        continuityOnly = true;
      }
      if (epoch != _epoch) return false;
      if (resistance) {
        module.resistance = continuityOnly
            ? ResistanceSnapshot.parseContinuity(reply.data, module.cueCount)
            : ResistanceSnapshot.parse(reply.data, module.cueCount);
        module.measuredAt = DateTime.now();
        _setNoReply(module, false);
        _logReading(module);
      } else {
        module.info = moduleInfo(reply.data);
      }
      status =
          '${module.id} ${resistance ? 'continuity' : 'information'} updated';
      return true;
    } catch (error) {
      if (epoch == _epoch) {
        module.error = '$error';
        status = '$error';
        if (resistance && error is TimeoutException) _setNoReply(module, true);
      }
      return false;
    } finally {
      notifyListeners();
    }
  }

  String? _deviceId;

  /// Opens the last radio again, e.g. after a firmware update restarted it.
  /// The radio's USB port disappears for a few seconds while it restarts.
  Future<bool> reconnect({
    int attempts = 10,
    Duration delay = const Duration(seconds: 2),
  }) async {
    final id = _deviceId;
    if (id == null) return false;
    for (var attempt = 0; attempt < attempts && !_disposed; attempt++) {
      await Future<void>.delayed(delay);
      if (_disposed) return false;
      await connect(id);
      if (ready) return true;
    }
    return false;
  }

  Future<void> connect(String id) async {
    if (busy || master.stopping) return;
    if (ready) await disconnect();
    _deviceId = id;
    final epoch = ++_epoch;
    busy = true;
    ready = false;
    values = {};
    modules.clear();
    lastUpdate = null;
    status = 'Opening USB connection…';
    notifyListeners();
    try {
      _decoder = UsbLineDecoder(
        onConsole: (line) => debugPrint('Radio console: $line'),
      );
      await transport.connect(id);
      if (epoch != _epoch) return;
      await _firstReply(epoch);
      if (epoch != _epoch) return;
      values = bridgeInfo((await _request(3)).payload);
      values = {...values, ...bridgeStats((await _request(0x15)).payload)};
      if (epoch != _epoch) return;
      lastUpdate = DateTime.now();
      ready = true;
      status = 'Radio replied over USB';
      master.interrupted = false;
      _loggedKey = null;
      log?.begin(demo: isDemo, radio: values['Firmware'] ?? '');
      _note(
        ShowLogKind.info,
        '${isDemo ? 'Demo radio' : 'Radio'} connected: '
        '${values['Firmware']} (${values['Radio ID']})',
        keep: false,
      );
      if (values['Firmware']?.startsWith('usb-monitor-0.3') == true ||
          master.supported) {
        _hostSession = DateTime.now().microsecondsSinceEpoch & 0xffffffff;
        heartbeatMisses = 0;
        await _heartbeat();
        if (epoch != _epoch || !ready) return;
        _heartbeatTimer = Timer.periodic(
          const Duration(seconds: 1),
          (_) => unawaited(_heartbeat()),
        );
      }
    } catch (error) {
      if (epoch != _epoch) return;
      status = '$error';
      await transport.disconnect();
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  static const connectAttempts = 3;
  static const connectReplyTimeout = Duration(seconds: 2);

  /// Pings the radio. What was left on the line by an earlier connection can
  /// spoil the first ping or its reply, so it is tried again.
  Future<void> _firstReply(int epoch) async {
    for (var attempt = 1; ; attempt++) {
      try {
        await _request(1, const [], connectReplyTimeout);
        return;
      } on TimeoutException {
        if (epoch != _epoch || attempt >= connectAttempts) rethrow;
        debugPrint('No reply from the radio yet ($attempt)');
      }
    }
  }

  /// Heartbeat replies may be lost on some Android USB hosts. One miss is
  /// tolerated; two in a row (about 2 s, inside the bridge's 3 s host
  /// timeout) end the session. Bridge rejections still end it immediately.
  static const heartbeatReplyTimeout = Duration(milliseconds: 900);
  static const maxHeartbeatMisses = 2;
  int heartbeatMisses = 0;

  /// Reads the command interface (ARM key) now instead of at the next
  /// heartbeat.
  Future<void> readInterfaceStatus() async {
    while (_heartbeatInFlight) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await _heartbeat();
  }

  Future<void> _heartbeat() async {
    if (_heartbeatInFlight || !ready || _disposed) return;
    final epoch = _epoch;
    _heartbeatInFlight = true;
    try {
      await _request(0x18, bigEndian(_hostSession, 4), heartbeatReplyTimeout);
      final reply = await _request(0x17, const [], heartbeatReplyTimeout);
      if (epoch != _epoch) return;
      heartbeatMisses = 0;
      final previous = interfaceStatus;
      interfaceStatus = InterfaceStatus.parse(reply.payload);
      _updateArmKeyLatch(interfaceStatus!, previous == null);
      _logInterface(previous, interfaceStatus!);
      if (master.supported &&
          master.armed.isNotEmpty &&
          interfaceStatus!.switchPin != null &&
          interfaceStatus!.switchPosition != 2) {
        await master.emergencyStop('ARM key turned to SAFE');
      }
      if (interfaceStatus!.supportsMasterHeartbeat) {
        final keepalive = await _request(0x19, const [], heartbeatReplyTimeout);
        if (epoch != _epoch) return;
        masterHeartbeatStatus = MasterHeartbeatStatus.parse(keepalive.payload);
      }
      if (ledBrightness == null && interfaceStatus!.supportsLedBrightness) {
        final level = await _request(0x1B, const [], heartbeatReplyTimeout);
        if (epoch != _epoch) return;
        if (level.payload.length == 1) ledBrightness = level.payload[0];
      }
      notifyListeners();
      _startAutoContinuity();
    } on TimeoutException catch (error) {
      if (epoch != _epoch) return;
      heartbeatMisses++;
      if (heartbeatMisses < maxHeartbeatMisses) {
        debugPrint('Heartbeat reply missed ($heartbeatMisses): $error');
        _note(
          ShowLogKind.warning,
          'The radio missed a heartbeat reply',
          keep: false,
        );
        return;
      }
      await _heartbeatLost(epoch, error);
    } catch (error) {
      await _heartbeatLost(epoch, error);
    } finally {
      _heartbeatInFlight = false;
    }
  }

  /// Completes once no automatic continuity check is in flight.
  Future<void> waitForAutoContinuity() async {
    while (_autoCheck != null) {
      await _autoCheck;
    }
  }

  void _startAutoContinuity() {
    if (!autoContinuity ||
        _autoCheck != null ||
        busy ||
        !canQueryModules ||
        master.stopping ||
        // Both run every second; the sound check would never get a turn.
        master.soundCheck != null ||
        _discoverNonce != null ||
        // The operator is about to arm: keep the radio free for it.
        interfaceStatus?.switchPosition == 2) {
      return;
    }
    final candidates = fieldModules
        .where((module) => module.seenInScan)
        .toList();
    if (candidates.isEmpty) return;
    final module = candidates[_random.nextInt(candidates.length)];
    final check = _autoContinuityCheck(module, _epoch);
    _autoCheck = check;
    check.whenComplete(() {
      if (identical(_autoCheck, check)) _autoCheck = null;
    });
  }

  Future<void> _autoContinuityCheck(FieldModule module, int epoch) async {
    try {
      final reply = await _queryModule(module.uid, 0x24, 0x25);
      if (epoch != _epoch) return;
      module.resistance = ResistanceSnapshot.parse(reply.data, module.cueCount);
      module.measuredAt = DateTime.now();
      module.error = null;
      _setNoReply(module, false);
      module.replyFlash++;
    } catch (error) {
      if (epoch == _epoch && !master.stopping) {
        module.error = 'Automatic continuity check: $error';
        if (error is TimeoutException) _setNoReply(module, true);
      }
    } finally {
      notifyListeners();
    }
  }

  Future<void> _heartbeatLost(int epoch, Object error) async {
    if (epoch != _epoch) return;
    if (ready) _logLost('Radio connection lost: $error');
    ready = false;
    _epoch++;
    _cancelPending();
    status = 'Command-interface heartbeat lost: $error';
    await transport.disconnect();
    notifyListeners();
  }

  Future<void> refresh() async {
    if (busy || !ready) return;
    final epoch = _epoch;
    busy = true;
    notifyListeners();
    try {
      values = {...values, ...bridgeStats((await _request(0x15)).payload)};
      lastUpdate = DateTime.now();
      status = 'Radio statistics updated';
    } catch (error) {
      if (epoch != _epoch) return;
      if (ready) _logLost('Radio connection lost: $error');
      ready = false;
      _epoch++;
      _cancelPending();
      status = '$error';
      await transport.disconnect();
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Lends the USB connection to something else, such as a USB install on
  /// a plugged-in board. While lent the radio cannot be connected.
  void lendUsb(bool lent) {
    busy = lent;
    status = lent ? 'USB connection in use by USB install' : 'Disconnected';
    notifyListeners();
  }

  Future<void> disconnect() async {
    if (ready) _logLost('Radio disconnected', expected: true);
    _epoch++;
    ready = false;
    _cancelPending();
    await transport.disconnect();
    values = {};
    modules.clear();
    lastUpdate = null;
    status = 'Disconnected';
    notifyListeners();
  }

  @override
  void dispose() {
    if (ready) _logLost('Radio disconnected', expected: true);
    _disposed = true;
    _epoch++;
    _cancelPending();
    unawaited(_reader.cancel());
    unawaited(transport.dispose());
    super.dispose();
  }
}
