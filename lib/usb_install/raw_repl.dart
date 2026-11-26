import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../transport/radio_transport.dart';

/// An error the board's Python raised, or a broken raw REPL exchange.
class ReplException implements Exception {
  ReplException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// The board's program could not be stopped over USB. A running field
/// module can ignore USB input; a board that has just powered up listens,
/// so catching it as it starts works.
class BoardNotListening extends ReplException {
  BoardNotListening()
    : super(
        'The board is not answering over USB. Turn on "Catch the board as it '
        'starts", then unplug the board and plug it back in when asked.',
      );
}

/// MicroPython's raw REPL over a USB serial transport. The raw REPL is part
/// of the MicroPython image, not of the Nightfire files on the board, so it
/// still answers when a bad install has broken those files. This is the
/// protocol scripts/lib/raw_micropython_upload.py speaks on the PC.
class RawRepl {
  RawRepl(this.transport);
  final RadioTransport transport;

  static const _ctrlA = 0x01, _ctrlC = 0x03, _ctrlD = 0x04;
  static final _rawBanner = ascii.encode('raw REPL; CTRL-B to exit\r\n>');

  final _buffer = <int>[];
  StreamSubscription<Uint8List>? _reader;
  Object? _readError;
  bool _inRaw = false;
  Completer<void>? _wake;

  void _listen() {
    _reader ??= transport.incoming.listen(
      (bytes) {
        _buffer.addAll(bytes);
        _wake?.complete();
        _wake = null;
      },
      onError: (Object error) {
        _readError = error;
        _wake?.complete();
        _wake = null;
      },
    );
  }

  /// Waits until [done] finds what it needs in the received bytes, or
  /// [timeout] passes. [done] returns how many bytes it used, or null.
  Future<T> _waitFor<T>(
    T? Function(List<int> buffer) done,
    Duration timeout,
    String what,
  ) async {
    final deadline = DateTime.now().add(timeout);
    while (true) {
      final error = _readError;
      if (error != null) throw ReplException('USB connection lost: $error');
      final result = done(_buffer);
      if (result != null) return result;
      final left = deadline.difference(DateTime.now());
      if (left <= Duration.zero) {
        final tail = _buffer.length > 120
            ? _buffer.sublist(_buffer.length - 120)
            : _buffer;
        throw ReplException(
          'Board did not answer ($what). Last output: '
          '${_printable(tail)}',
        );
      }
      final wake = _wake = Completer<void>();
      await wake.future.timeout(left, onTimeout: () {});
    }
  }

  Future<void> _send(List<int> bytes) =>
      transport.write(Uint8List.fromList(bytes));

  /// Stops the board's running program and enters the raw REPL. Sends
  /// Ctrl-C repeatedly, as a program may catch the first one.
  ///
  /// A running field module may take no USB input at all for a while (its
  /// radio loop can starve the USB stack), so a write that times out is
  /// retried rather than treated as the end.
  Future<void> enter({Duration timeout = const Duration(seconds: 12)}) async {
    _listen();
    final deadline = DateTime.now().add(timeout);
    _buffer.clear();
    var prompt = false;
    var accepted = false;
    while (DateTime.now().isBefore(deadline)) {
      try {
        await _send([_ctrlC]);
        accepted = true;
      } catch (_) {
        // Not listening yet: keep trying until the deadline.
      }
      await Future<void>.delayed(const Duration(milliseconds: 60));
      final text = latin1.decode(_buffer);
      if (text.contains('>>>') || text.contains('raw REPL; CTRL-B to exit')) {
        prompt = true;
        break;
      }
    }
    if (!prompt && !accepted) throw BoardNotListening();
    _buffer.clear();
    try {
      await _send([13, _ctrlA]);
      await _waitFor(
        (b) => _indexOf(b, _rawBanner) >= 0 ? true : null,
        const Duration(seconds: 3),
        'raw REPL',
      );
    } catch (_) {
      throw BoardNotListening();
    }
    _inRaw = true;
    _buffer.clear();
  }

  /// Runs [code] on the board and returns what it printed. Throws
  /// [ReplException] with the traceback if it raised.
  Future<String> exec(
    String code, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    _buffer.clear();
    await _send([...utf8.encode(code), _ctrlD]);
    // Reply: OK, stdout, EOT, stderr, EOT, then the '>' prompt.
    final (out, err) = await _waitFor<(List<int>, List<int>)>(
      (b) {
        if (b.length >= 2 && !(b[0] == 0x4f && b[1] == 0x4b)) {
          throw ReplException(
            'Board rejected the command: ${_printable(b)}',
          );
        }
        final first = b.indexOf(_ctrlD, 2);
        if (first < 0) return null;
        final second = b.indexOf(_ctrlD, first + 1);
        if (second < 0 || b.length <= second + 1) return null;
        return (b.sublist(2, first), b.sublist(first + 1, second));
      },
      timeout,
      'command',
    );
    _buffer.clear();
    if (err.isNotEmpty) {
      throw ReplException(utf8.decode(err, allowMalformed: true).trim());
    }
    return utf8.decode(out, allowMalformed: true);
  }

  /// Lets the board's own program start again with a hard reset. A soft
  /// reset (Ctrl-D) is not enough: on the bench the field firmware stopped
  /// answering USB after one, as the native radio driver keeps its state.
  /// Does nothing if the raw REPL was never reached.
  Future<void> leave() async {
    if (!_inRaw) return;
    await hardReset();
  }

  /// Sends a hard reset. The board drops off USB, so there is no reply.
  Future<void> hardReset() async {
    _inRaw = false;
    _buffer.clear();
    try {
      await _send([
        ...ascii.encode('import machine\nmachine.reset()\n'),
        _ctrlD,
      ]);
      await Future<void>.delayed(const Duration(milliseconds: 300));
    } catch (_) {}
  }

  Future<void> close() async {
    await _reader?.cancel();
    _reader = null;
  }

  static int _indexOf(List<int> haystack, List<int> needle) {
    outer:
    for (var i = 0; i + needle.length <= haystack.length; i++) {
      for (var j = 0; j < needle.length; j++) {
        if (haystack[i + j] != needle[j]) continue outer;
      }
      return i;
    }
    return -1;
  }

  static String _printable(List<int> bytes) => latin1
      .decode(bytes)
      .replaceAllMapped(
        RegExp(r'[^\x20-\x7e]'),
        (m) => '\\x${m[0]!.codeUnitAt(0).toRadixString(16).padLeft(2, '0')}',
      );
}

/// A Python bytes literal for [data], for sending file contents as code.
String pythonBytes(List<int> data) {
  final out = StringBuffer("b'");
  for (final b in data) {
    if (b == 0x5c) {
      out.write(r'\\');
    } else if (b == 0x27) {
      out.write(r"\'");
    } else if (b >= 0x20 && b < 0x7f) {
      out.writeCharCode(b);
    } else {
      out.write('\\x${b.toRadixString(16).padLeft(2, '0')}');
    }
  }
  out.write("'");
  return out.toString();
}

/// Adler-32, which the board computes in plain Python to check a file.
int adler32(List<int> data) {
  var a = 1, b = 0;
  for (final x in data) {
    a = (a + x) % 65521;
    b = (b + a) % 65521;
  }
  return (b << 16) | a;
}
