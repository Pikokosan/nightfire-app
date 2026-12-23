import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import '../log/script_tally.dart' show withoutCues;
import '../protocol/bridge_codec.dart';
import '../protocol/nfcp_codec.dart';
import '../transport/radio_transport.dart';

/// Demo mode's radio and field modules. They exist only in memory: this file
/// has no USB, radio or platform access, so nothing done here can reach a
/// real module. It answers the same protocol as the real radio, so the rest
/// of the app runs its normal code against it.
class DemoTransport implements RadioTransport {
  DemoTransport({this.latency = const Duration(milliseconds: 8)});

  /// Time each simulated reply takes.
  final Duration latency;

  static const deviceId = 'demo';

  /// Group 1 has every cue wired. Group 2 is reached through group 1 and has
  /// one open and one shorted cue, so those states can be seen too.
  final modules = [
    DemoModule(uid: 0xDE300001, group: 1, cueCount: 24, batteryMv: 8260),
    DemoModule(
      uid: 0xDE300002,
      group: 2,
      cueCount: 8,
      batteryMv: 7890,
      rssi: -67,
      relay: 0xDE300001,
      openCues: {7},
      shortCues: {8},
    ),
  ];

  /// Plays tracks on a clock, with no sound.
  final box = DemoAudioBox();

  /// The simulated ARM key. Off (SAFE) whenever the demo radio connects.
  bool keyArmed = false;

  final _incoming = StreamController<Uint8List>.broadcast();
  final _clock = Stopwatch()..start();
  UsbLineDecoder _decoder = UsbLineDecoder();
  bool _open = false;

  /// Replies still on their way when the connection closes are dropped.
  int _connection = 0;
  int _network = 1234;
  int _channel = 90;
  int _led = 12;
  int _sent = 0, _received = 0, _heartbeats = 0;

  /// Controller time minus ours, from the last SYNC.
  int? _sync;

  int get _now => _clock.elapsedMilliseconds;

  @override
  Stream<Uint8List> get incoming => _incoming.stream;

  @override
  Future<List<RadioDevice>> devices() async => const [
    RadioDevice(deviceId, 'Demo radio (simulated)', isRadio: true),
  ];

  @override
  Future<void> connect(String id) async {
    _connection++;
    _decoder = UsbLineDecoder();
    _makeSafe();
    _open = true;
  }

  @override
  Future<void> disconnect() async {
    _open = false;
    _connection++;
    _makeSafe();
  }

  @override
  Future<void> dispose() async {
    await disconnect();
    await _incoming.close();
  }

  void _makeSafe() {
    keyArmed = false;
    box.stop(_now);
    for (final module in modules) {
      module.disarm();
    }
  }

  void _later(Uint8List line) {
    final connection = _connection;
    Timer(latency, () {
      if (_open && connection == _connection && !_incoming.isClosed) {
        _incoming.add(line);
      }
    });
  }

  void _answer(BridgeFrame request, List<int> payload, {bool reject = false}) =>
      _later(
        usbLine(
          BridgeFrame(
            request.sequence,
            request.command == 1 ? 2 : request.command,
            payload,
            flags: reject ? 6 : 2,
          ),
        ),
      );

  void _moduleReply(DemoNode module, int command, List<int> data) {
    _received++;
    _later(
      usbLine(
        BridgeFrame(0, 0x11, [
          ...bigEndian(module.rssi, 2),
          module.relay == null ? 0 : 1,
          ...encodeNfcp(0xfa, [...bigEndian(module.uid, 4), command, ...data]),
        ]),
      ),
    );
  }

  @override
  Future<void> write(Uint8List bytes) async {
    if (!_open) throw StateError('The demo radio is not connected');
    for (final request in _decoder.add(bytes)) {
      _handle(request);
    }
  }

  void _handle(BridgeFrame request) {
    final data = request.payload;
    switch (request.command) {
      case 0x01: // HELLO
      case 0x18: // Host heartbeat
        _answer(request, const [0]);
      case 0x03:
        final version = ascii.encode('usb-master-0.4.8');
        _answer(request, [
          ...bigEndian(0xDE300000, 4),
          0,
          0,
          ...bigEndian(_network, 2),
          version.length,
          ...version,
        ]);
      case 0x10:
        _sent++;
        if (_transmit(data) == null) {
          _answer(request, const [4], reject: true);
        } else {
          _answer(request, const [0]);
        }
      case 0x12 when data.length == 2:
        _network = readUnsigned(data, 0, 2);
        _answer(request, const [0]);
      case 0x13 when data.length == 1:
        _channel = data[0];
        _answer(request, const [0]);
      case 0x14:
        _answer(request, [
          3,
          for (final (channel, average, score) in [
            (76, -96, 90),
            (85, -88, 70),
            (90, -101, 97),
          ]) ...[
            channel,
            ...bigEndian(average, 2),
            0,
            0,
            ...bigEndian(average + 6, 2),
            0,
            0,
            score,
          ],
        ]);
      case 0x15:
        _answer(request, [
          ...bigEndian(_sent, 4),
          0,
          0,
          0,
          0,
          ...bigEndian(_received, 4),
          ...List.filled(12, 0),
          _channel,
          0,
          ...bigEndian(modules.first.rssi, 2),
          ...List.filled(6, 0),
        ]);
      case 0x16:
        _sent = _received = 0;
        _answer(request, const [0]);
      case 0x17:
        _answer(request, [
          1,
          0xfc, // Every ability except the two unused low bits.
          keyArmed ? 2 : 1,
          1, // LEDs ready
          1, // Host heartbeat active
          0, // No faults
          ...bigEndian(0, 2),
          ...bigEndian(3000, 2),
          5, // Key pin
          6, // LED pin
          2,
          ...bigEndian(0, 2),
        ]);
      case 0x19:
        _answer(request, [
          1,
          1,
          ...bigEndian(1000, 2),
          ...bigEndian(0, 2),
          ...bigEndian(++_heartbeats, 4),
          ...bigEndian(0, 4),
        ]);
      case 0x1a when data.length > 6:
        _sent++;
        final module = _transmit(data.sublist(6));
        if (module == null) {
          _answer(request, const [4], reject: true);
          return;
        }
        final reached = module.isNotEmpty;
        final relay = reached ? module.first.relay : null;
        _answer(request, [
          reached ? 0 : 1,
          relay == null ? 0 : 1,
          ...bigEndian(relay ?? 0, 4),
          reached ? 1 : 5,
        ]);
      case 0x1b:
        if (data.length == 1) _led = data[0];
        _answer(request, [_led]);
      case 0x1c:
        _answer(request, const [0]);
        for (final DemoNode module in [...modules, box]) {
          _moduleReply(module, 0x35, [
            ...bigEndian(_network, 2),
            _channel,
            ...bigEndian(1, 2),
            ...bigEndian(module.group, 2),
          ]);
        }
      case 0x31:
        _answer(request, const [0]);
      default: // Including firmware transfers.
        _answer(request, const [4], reject: true);
    }
  }

  /// Delivers one module packet. Returns the modules it reached, or null when
  /// the radio refuses it: like the real one, it neither arms nor fires
  /// unless the key is on ARM.
  List<DemoNode>? _transmit(List<int> frame) {
    final packet = decodeNfcp(frame);
    if (packet == null) return null;
    const arming = [0x10, 0x20, 0x72, 0x76];
    if (arming.contains(packet.command) && !keyArmed) return null;
    if (packet.command == 0x75 && packet.data.length == 4) {
      _sync = readUnsigned(packet.data, 0, 4) - _now;
    }
    final broadcast = packet.target == null;
    // Modules catch up with the music before this packet can change it.
    box.advance(_now);
    for (final module in modules) {
      module.follow(box, _now);
    }
    final reached = [
      for (final DemoNode module in [...modules, box])
        if (broadcast || module.uid == packet.target) module,
    ];
    for (final module in reached) {
      final reply = module.receive(
        packet.command,
        packet.data,
        _now,
        _sync,
        broadcast: broadcast,
      );
      if (reply != null) _moduleReply(module, reply.$1, reply.$2);
    }
    return reached;
  }
}

/// Anything the demo radio can reach.
abstract interface class DemoNode {
  int get uid;
  int get group;
  int get rssi;
  int? get relay;
  (int, List<int>)? receive(
    int command,
    List<int> data,
    int now,
    int? sync, {
    required bool broadcast,
  });
}

/// The simulated audio box. It keeps a track's position like the real one.
class DemoAudioBox implements DemoNode {
  @override
  final int uid = 0xDE3000A0;
  @override
  final int group = 3;
  @override
  final int rssi = -55;
  @override
  int? get relay => null;

  /// Track lengths in ms. Track 1 fits the demo show; track 2 ends before it.
  static const tracks = {1: 24000, 2: 10000};

  int track = 0;

  /// 0 stopped, 1 playing, 3 ended.
  int state = 0;
  int _position = 0;

  /// When track position 0 fell, and when the track last stopped, on the
  /// transport's clock.
  int zero = 0, finishedAt = 0;

  bool get playing => state == 1;

  void advance(int now) {
    if (!playing) return;
    _position = now - zero;
    final length = tracks[track]!;
    if (_position < length) return;
    _position = length;
    finishedAt = zero + length;
    state = 3;
  }

  void stop(int now) {
    advance(now);
    if (playing) finishedAt = now;
    state = 0;
  }

  @override
  (int, List<int>)? receive(
    int command,
    List<int> data,
    int now,
    int? sync, {
    required bool broadcast,
  }) {
    if (broadcast) {
      return command == 0x40 && data.length == 2
          ? (
              0x41,
              [
                ...bigEndian(group, 2),
                ...bigEndian(uid, 4),
                0,
                0x30,
                1,
                0,
                ...data,
              ],
            )
          : null;
    }
    (int, List<int>) ack() => (0x50, [command, 0]);
    (int, List<int>) refuse(int code) => (0x51, [command, code]);
    switch (command) {
      case 0x11:
        return ack();
      case 0x27:
        return (0x28, [1, 0, 0, ...List.filled(20, 0), 0xff, 0xff, 0xff, 0xff]);
      case 0x52:
        final uidText = '0x${uid.toRadixString(16).toUpperCase()}';
        return (
          0x53,
          [
            for (final field in [
              'audio-box',
              'demo',
              'simulated',
              'simulated track=$track',
              uidText,
              uidText,
              '0',
              'USB',
            ]) ...[field.length, ...ascii.encode(field)],
          ],
        );
      case 0x79 when data.length == 2:
        final wanted = readUnsigned(data, 0, 2);
        if (!tracks.containsKey(wanted)) return refuse(3);
        if (playing) return refuse(5);
        track = wanted;
        state = 0;
        _position = 0;
        return ack();
      case 0x7a when data.length == 6:
        final wanted = readUnsigned(data, 0, 2);
        final from = readUnsigned(data, 2, 4);
        if (from >= (tracks[wanted] ?? 0)) return refuse(3);
        track = wanted;
        zero = now - from;
        _position = from;
        state = 1;
        return ack();
      case 0x7b:
        stop(now);
        return ack();
      case 0x7c:
        return (
          0x7d,
          [
            ...bigEndian(track, 2),
            ...bigEndian(_position, 4),
            state,
            0xff,
            ...bigEndian(tracks[track] ?? 0, 4),
          ],
        );
      case 0x7f:
        return (0x7f, data);
      default:
        return refuse(3);
    }
  }
}

/// One simulated field module.
class DemoModule implements DemoNode {
  DemoModule({
    required this.uid,
    required this.group,
    required this.cueCount,
    required this.batteryMv,
    this.rssi = -48,
    this.relay,
    this.openCues = const {},
    this.shortCues = const {},
  });

  @override
  int uid;
  @override
  int group;
  final int cueCount;
  final int batteryMv;
  @override
  final int rssi;

  /// The module that passes this one's messages on, if any.
  @override
  final int? relay;
  final Set<int> openCues, shortCues;

  bool armed = false;
  int _pulseMs = 100;
  int _scriptId = 0;
  final _events = <(int, BigInt)>[];
  int _fireSequence = 0;

  /// How many times it has fired.
  int get fireSequence => _fireSequence;
  BigInt _lastMask = BigInt.zero;
  int? _lastFireAt;

  /// When script time 0 falls on the transport's clock; null when stopped.
  int? _scriptZero;
  int _nextEvent = 0;

  /// Ran to its last cue since the last start, and the cues it was told to
  /// drop, as in the field firmware.
  bool _finished = false;
  BigInt _dropped = BigInt.zero;

  /// The audio box and track this script follows, and how much later than
  /// the music its cues fire; null for a timed script.
  ({int uid, int track, int delayMs})? _music;

  bool get _running => _scriptZero != null || _music != null;

  void _halt() {
    _finished = false;
    _scriptZero = null;
    _music = null;
  }

  void disarm() {
    armed = false;
    _halt();
  }

  /// Keeps to the music the way field modules do: cues well overdue when it
  /// is first heard are skipped, and the script stops when the music does.
  void follow(DemoAudioBox box, int now) {
    final music = _music;
    if (music == null || music.uid != box.uid || music.track != box.track) {
      return;
    }
    if (box.playing) {
      if (_scriptZero == null) {
        final zero = _scriptZero = box.zero + music.delayMs;
        while (_nextEvent < _events.length &&
            zero + _events[_nextEvent].$1 < box.zero - 100) {
          _nextEvent++;
        }
      }
      _advance(now);
    } else if (_scriptZero != null) {
      _advance(box.finishedAt);
      _halt();
    }
  }

  void _fire(BigInt mask, int at) {
    _fireSequence++;
    _lastMask = mask;
    _lastFireAt = at;
  }

  /// Fires every script event that is due. Run before each reply, so the
  /// module needs no timer of its own.
  void _advance(int now) {
    final zero = _scriptZero;
    if (zero == null) return;
    while (_nextEvent < _events.length &&
        zero + _events[_nextEvent].$1 <= now) {
      final (time, mask) = _events[_nextEvent++];
      _fire(mask, zero + time);
    }
    if (_nextEvent >= _events.length && _music == null) {
      _scriptZero = null;
      _finished = true;
    }
  }

  static List<int> _mask8(BigInt mask) => [
    for (var i = 7; i >= 0; i--) ((mask >> (i * 8)) & BigInt.from(255)).toInt(),
  ];

  static BigInt _readMask(List<int> bytes) => bytes.fold(
    BigInt.zero,
    (value, byte) => (value << 8) | BigInt.from(byte),
  );

  @override
  (int, List<int>)? receive(
    int command,
    List<int> data,
    int now,
    int? sync, {
    required bool broadcast,
  }) {
    if (_music == null) _advance(now);
    (int, List<int>) ack([int code = 0]) => (0x50, [command, code]);
    (int, List<int>) refuse(int code) => (0x51, [command, code]);

    if (broadcast) {
      switch (command) {
        case 0x40 when data.length == 2: // DISCOVER
          return (
            0x41,
            [
              ...bigEndian(group, 2),
              ...bigEndian(uid, 4),
              cueCount,
              0x10, // Dummy module: no outputs.
              1,
              0,
              ...data,
            ],
          );
        case 0x11:
          disarm();
        case 0x73:
          _halt();
      }
      return null;
    }

    switch (command) {
      case 0x10:
        armed = true;
        return ack();
      case 0x11:
        disarm();
        return ack();
      case 0x20:
        if (!armed) return refuse(1);
        _fire(_readMask(data), now);
        return ack();
      case 0x22:
        var open = 0;
        for (final cue in openCues) {
          open |= 1 << (cue - 1);
        }
        return (0x23, bigEndian(open, (cueCount + 7) ~/ 8));
      case 0x24:
        final raw = data.isNotEmpty && data[0] == 1;
        return (
          0x25,
          [
            1,
            raw ? 2 : 1,
            cueCount,
            0,
            for (var cue = 1; cue <= cueCount; cue++)
              ...bigEndian(
                openCues.contains(cue)
                    ? 0xffff
                    : shortCues.contains(cue)
                    ? 0
                    : (16 + cue * 7 % 9) * (raw ? 40 : 1),
                2,
              ),
          ],
        );
      case 0x26:
        return armed ? refuse(1) : ack();
      case 0x27:
        final fired = _lastFireAt;
        final age = fired == null ? 0xffff : math.min(now - fired, 0xffff);
        return (
          0x28,
          [
            1,
            (armed ? 0x09 : 0) | (_running ? 0x02 : 0),
            cueCount,
            ..._mask8(armed && age < _pulseMs ? _lastMask : BigInt.zero),
            ..._mask8(_lastMask),
            ...bigEndian(_fireSequence, 4),
            ...bigEndian(age, 2),
            ...bigEndian(_scriptId == 0 ? 0xffff : _scriptId, 2),
          ],
        );
      case 0x29:
        if (data.length == 2) {
          if (armed) return refuse(1);
          _pulseMs = readUnsigned(data, 0, 2);
        }
        return (0x2a, bigEndian(_pulseMs, 2));
      case 0x30 when data.length == 4:
        if (armed) return refuse(1);
        uid = readUnsigned(data, 0, 4);
        // Like the real module, it answers with its new ID from here on.
        return null;
      case 0x31 when data.length == 2:
        if (armed) return refuse(1);
        group = readUnsigned(data, 0, 2);
        return ack();
      case 0x32 || 0x33: // The demo modules follow the demo radio.
        return armed ? refuse(1) : ack();
      case 0x52:
        final id = _scriptId.toRadixString(16).padLeft(4, '0');
        final uidText = '0x${uid.toRadixString(16).toUpperCase()}';
        return (
          0x53,
          [
            for (final field in [
              'demo-module',
              'demo',
              'simulated',
              _scriptId == 0
                  ? 'none'
                  : 'id=$id entries=${_events.length} '
                        'run=${_running ? 1 : 0}',
              uidText,
              uidText,
              '$batteryMv',
              '2S',
            ]) ...[field.length, ...ascii.encode(field)],
          ],
        );
      case 0x64: // Reboot
        disarm();
        _scriptId = 0;
        _events.clear();
        return ack();
      case 0x70 when data.length == 2:
        if (armed) return refuse(1);
        _halt();
        _scriptId = readUnsigned(data, 0, 2);
        _events.clear();
        _dropped = BigInt.zero;
        return ack();
      case 0x71 when data.length >= 4:
        if (armed || readUnsigned(data, 0, 2) != _scriptId) return refuse(1);
        for (var i = 0; i < data[3]; i++) {
          final at = 4 + i * 12;
          _events.add((
            readUnsigned(data, at, 4),
            _readMask(data.sublist(at + 4, at + 12)),
          ));
        }
        return ack();
      case 0x72 when data.length == 18:
        if (!armed || readUnsigned(data, 0, 2) != _scriptId) return refuse(1);
        final delay = readUnsigned(data, 2, 2);
        _halt();
        _nextEvent = 0;
        _music = (
          uid: readUnsigned(data, 12, 4),
          track: readUnsigned(data, 16, 2),
          delayMs: delay >= 0x8000 ? delay - 0x10000 : delay,
        );
        return ack(6); // Accepted, waiting for the music.
      case 0x72 when data.length == 12:
        if (!armed || readUnsigned(data, 0, 2) != _scriptId) return refuse(1);
        _halt();
        final offset = readUnsigned(data, 4, 4);
        final begin = sync == null
            ? now + readUnsigned(data, 2, 2)
            : readUnsigned(data, 8, 4) - sync;
        _scriptZero = begin - offset;
        _nextEvent = _events.indexWhere((event) => event.$1 >= offset);
        if (_nextEvent < 0) _nextEvent = _events.length;
        return ack();
      case 0x73:
        _halt();
        return ack();
      case 0x76 when data.length == 6:
        if (!armed) return refuse(1);
        final time = readUnsigned(data, 2, 4);
        for (final event in _events.where((event) => event.$1 == time)) {
          _fire(event.$2, now);
        }
        return null;
      case 0x7e when data.length == 10:
        if (readUnsigned(data, 0, 2) != _scriptId) return refuse(3);
        final mask = _readMask(data.sublist(2));
        final first = _running || _finished ? _nextEvent : 0;
        final rest = _events.sublist(first);
        for (final (_, cues) in rest) {
          _dropped |= cues & mask;
        }
        _events
          ..length = first
          ..addAll(withoutCues(rest, mask));
        return (0x7e, [...data.sublist(0, 2), ..._mask8(_dropped)]);
      case 0x7f:
        return (0x7f, data);
      default:
        return refuse(4);
    }
  }
}
