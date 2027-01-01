// AppState-level link layer over the real native DSP (#89, #100, #34): two
// app instances joined by a simulated acoustic channel. Covers what the
// engine-level link tests do not: AppState's wiring of control frames,
// replies, file saving (success and failure), transfer progress, the message
// log and the live metrics. Skipped when libsoundwave cannot be loaded.

import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:soundwave/engine/arq.dart';
import 'package:soundwave/engine/frame_geometry.dart';
import 'package:soundwave/engine/link_receiver.dart';
import 'package:soundwave/engine/rx_engine.dart';
import 'package:soundwave/engine/transfer_notice.dart';
import 'package:soundwave/native/soundwave_native.dart';
import 'package:soundwave/services/received_file_store.dart';
import 'package:soundwave/state/app_state.dart';

import 'link_loopback_test.dart' show BridgeAudio;

/// Keeps saved files in memory, or fails every save when [failWith] is set.
class MemoryFileSink implements ReceivedFileSink {
  final Map<String, Uint8List> files = {};
  final Object? failWith;
  MemoryFileSink({this.failWith});

  @override
  Future<String> save(String fileName, Uint8List data) async {
    if (failWith != null) throw failWith!;
    files[fileName] = data;
    return 'mem://$fileName';
  }
}

class Peer {
  final BridgeAudio audio = BridgeAudio();
  final MemoryFileSink sink;
  late final AppState state;

  Peer({required bool arq, MemoryFileSink? sink})
      : sink = sink ?? MemoryFileSink() {
    state = AppState(audio: audio, fileSink: this.sink);
    state.setMode(1); // OFDM
    state.setArqEnabled(arq);
    state.setArqMaxRetries(5);
    state.setArqAckTimeoutMs(1000);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  SoundwaveNative? native;
  try {
    native = SoundwaveNative.instance;
  } catch (e) {
    // ignore: avoid_print
    print('Skipping AppState link tests: library not loadable ($e)');
  }
  final skip = native == null ? 'native library not available' : null;

  group('AppState link layer end-to-end', () {
    late Peer a, b;
    final rnd = Random(3436);

    /// Wires A <-> B (each mic also hears its own speaker) and starts B
    /// listening; the first frame arrives right after capture starts.
    Future<void> connect({required bool arq, MemoryFileSink? bSink}) async {
      a = Peer(arq: arq);
      b = Peer(arq: arq, sink: bSink);
      final g = FrameGeometry.fromConfig(a.state.configMap);
      final trailing = 2 * RxEngine.retryStepSymbols * g.samplesPerSymbol;
      a.audio.onPlay = (s) {
        a.audio.hear(s, rnd, trailing: trailing);
        b.audio.hear(s, rnd, trailing: trailing);
      };
      b.audio.onPlay = (s) {
        b.audio.hear(s, rnd, trailing: trailing);
        a.audio.hear(s, rnd, trailing: trailing);
      };
      b.state.toggleListening();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }

    Future<void> waitUntil(bool Function() done) async {
      for (var i = 0; i < 200 && !done(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }

    tearDown(() {
      a.state.dispose();
      b.state.dispose();
    });

    test('ARQ file transfer: saved, logged, progress and metrics updated',
        () async {
      await connect(arq: true);
      final data =
          Uint8List.fromList(List.generate(600, (i) => (i * 17 + 3) % 256));
      expect(a.state.isListening, isFalse);
      final aNotices = <TransferNotice>[];
      final bNotices = <TransferNotice>[];
      a.state.transferNotices.listen(aNotices.add);
      b.state.transferNotices.listen(bNotices.add);

      await a.state
          .sendFileBytes(data, fileName: 'report.bin')
          .timeout(const Duration(seconds: 90));

      // ARQ needs to hear ACKs, so sending switched A's receiver on.
      expect(a.state.isListening, isTrue);
      expect(a.state.transferError, isNull);
      // Progress events reach AppState through a stream, after the send.
      await waitUntil(
          () => a.state.txTransfer?.state == TxTransferState.completed);
      expect(a.state.txTransfer?.state, TxTransferState.completed);
      expect(a.state.txTransfer!.fragmentCount, greaterThanOrEqualTo(3));
      expect(a.state.isTransmitting, isFalse);

      await waitUntil(() => b.state.receivedFiles.isNotEmpty);
      expect(b.state.receivedFiles, hasLength(1));
      final rec = b.state.receivedFiles.single;
      expect(rec.fileName, 'report.bin');
      expect(rec.size, 600);
      expect(rec.savedPath, 'mem://report.bin');
      expect(rec.error, isNull);
      expect(b.sink.files['report.bin'], data);
      expect(b.state.messages.first, contains('File "report.bin" (600 B)'));
      expect(b.state.rxTransfer?.state, RxTransferState.completed);

      // A must not have "received" its own echo.
      expect(a.state.receivedFiles, isEmpty);

      // End-of-transfer notices (#89): one per side, with real timing.
      await waitUntil(() => aNotices.isNotEmpty && bNotices.isNotEmpty);
      final sent = aNotices.single;
      expect(sent.direction, TransferDirection.sent);
      expect(sent.ok, isTrue);
      expect(sent.fileName, 'report.bin');
      expect(sent.bytes, 600);
      expect(sent.retransmissions, a.state.txTransfer!.retransmissions);
      expect(sent.duration, a.state.txTransfer!.elapsed);
      expect(sent.duration, greaterThan(Duration.zero));
      expect(sent.message, startsWith('Sent "report.bin" (600 B) in '));
      final received = bNotices.single;
      expect(received.direction, TransferDirection.received);
      expect(received.ok, isTrue);
      expect(received.bytes, 600);
      expect(received.duration, rec.transferTime);
      // At least one OFDM frame of airtime, which the estimate includes.
      expect(received.duration, greaterThan(const Duration(milliseconds: 100)));
      expect(a.state.lastTransferNotice, same(sent));

      // Live metrics on both sides.
      expect(a.state.metrics.totalBytesTransferred, greaterThan(0));
      expect(b.state.metrics.framesReceived, greaterThanOrEqualTo(3));
      expect(b.state.metrics.totalBytesTransferred, greaterThan(0));
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('ARQ text send listens for ACKs and is delivered', () async {
      await connect(arq: true);
      expect(a.state.isListening, isFalse);

      await a.state.sendPresetMessage('hello over arq');

      // Without listening A never hears B's ACK and resends until it fails.
      expect(a.state.isListening, isTrue);
      bool delivered() =>
          b.state.messages.any((m) => m.contains('hello over arq'));
      await waitUntil(delivered);
      expect(delivered(), isTrue);
    });

    test('a failing file store is reported, not swallowed', () async {
      await connect(arq: false, bSink: MemoryFileSink(failWith: 'disk full'));
      final bNotices = <TransferNotice>[];
      b.state.transferNotices.listen(bNotices.add);
      final data = Uint8List.fromList(List.generate(40, (i) => i));
      await a.state.sendFileBytes(data, fileName: 'x.txt');
      await waitUntil(
          () => a.state.txTransfer?.state == TxTransferState.completed);
      expect(a.state.txTransfer?.state, TxTransferState.completed);

      await waitUntil(() => b.state.receivedFiles.isNotEmpty);
      final rec = b.state.receivedFiles.single;
      expect(rec.savedPath, isNull);
      expect(rec.error, contains('disk full'));
      await waitUntil(() => bNotices.isNotEmpty);
      expect(bNotices.single.ok, isFalse);
      expect(bNotices.single.message,
          'Received "x.txt" but could not save it: disk full');
      expect(rec.mimeType, 'text/plain');
      expect(b.state.messages.first, contains('File "x.txt" (40 B)'));
    }, timeout: const Timeout(Duration(minutes: 3)));
  }, skip: skip);
}
