import 'dart:ffi';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:soundwave/engine/tx_engine.dart';
import 'package:soundwave/native/bindings.dart';
import 'package:soundwave/services/audio_service.dart';

import '../engine/mock_native.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('TestToneGenerator Tests', () {
    test('1. Generate Sine Wave', () {
      final samples = TestToneGenerator.generateSine(440.0, 1.0, 44100.0);
      expect(samples.length, equals(44100));

      // Sine wave peak amplitude check
      double maxVal = 0.0;
      for (final s in samples) {
        if (s.abs() > maxVal) maxVal = s.abs();
      }
      expect(maxVal, closeTo(1.0, 0.01));
    });

    test('2. Generate Linear Chirp (LFM)', () {
      final samples = TestToneGenerator.generateChirp(
        18000.0,
        20000.0,
        0.5,
        44100.0,
      );
      expect(samples.length, equals(22050));
    });

    test('3. Generate Silence', () {
      final samples = TestToneGenerator.generateSilence(0.5, 44100.0);
      expect(samples.length, equals(22050));
      for (final s in samples) {
        expect(s, equals(0.0));
      }
    });
  });

  group('WavUtility Header Validation Tests', () {
    test('1. Create WAV from float samples and verify header layout', () {
      // 100 samples
      final floatSamples = Float64List.fromList(
        List.generate(100, (i) => (i % 10 - 5) / 5.0),
      );
      final wavBytes = WavUtility.createWav(floatSamples, 44100);

      // Total size must be 44 header bytes + 200 data bytes (2 bytes per sample) = 244 bytes
      expect(wavBytes.length, equals(244));

      final byteData = ByteData.view(wavBytes.buffer);

      // RIFF check
      final riff = String.fromCharCodes(wavBytes.sublist(0, 4));
      expect(riff, equals('RIFF'));

      // Chunk size check: 36 + data size = 236
      final chunkSize = byteData.getUint32(4, Endian.little);
      expect(chunkSize, equals(236));

      // WAVE check
      final wave = String.fromCharCodes(wavBytes.sublist(8, 12));
      expect(wave, equals('WAVE'));

      // fmt chunk check
      final fmt = String.fromCharCodes(wavBytes.sublist(12, 16));
      expect(fmt, equals('fmt '));

      final formatCode = byteData.getUint16(20, Endian.little);
      expect(formatCode, equals(1)); // PCM

      final channels = byteData.getUint16(22, Endian.little);
      expect(channels, equals(1)); // Mono

      final sampleRate = byteData.getUint32(24, Endian.little);
      expect(sampleRate, equals(44100));

      final bitsPerSample = byteData.getUint16(34, Endian.little);
      expect(bitsPerSample, equals(16));

      // data chunk check
      final dataHeader = String.fromCharCodes(wavBytes.sublist(36, 40));
      expect(dataHeader, equals('data'));

      final dataSize = byteData.getUint32(40, Endian.little);
      expect(dataSize, equals(200));
    });
  });

  group('PlaybackGuard (playback safety net)', () {
    test('in-range samples pass through unchanged and are not counted', () {
      final before = PlaybackGuard.clippedSamples;
      final x = Float64List.fromList([0.0, 0.5, -1.0, 1.0, -0.25]);
      expect(PlaybackGuard.clampInPlace(x), 0);
      expect(x, [0.0, 0.5, -1.0, 1.0, -0.25]);
      final f = PlaybackGuard.toPlaybackSamples(x);
      expect(f, isA<Float32List>());
      expect(f.length, 5);
      expect(f[3], 1.0);
      expect(PlaybackGuard.clippedSamples, before);
    });

    test('out-of-range and NaN samples are clamped and counted', () {
      final before = PlaybackGuard.clippedSamples;
      final x = Float64List.fromList([1.5, -2.0, double.nan, 0.3]);
      final f = PlaybackGuard.toPlaybackSamples(x);
      expect(f[0], 1.0);
      expect(f[1], -1.0);
      expect(f[2], 0.0);
      expect(f[3], closeTo(0.3, 1e-7));
      expect(x[0], 1.5, reason: 'toPlaybackSamples must not modify its input');
      expect(PlaybackGuard.clippedSamples, before + 3);
    });
  });

  group('RecordAudioService Lifecycle Checks', () {
    test('1. Basic status fields getter verification', () {
      final service = RecordAudioService();
      expect(service.isCapturing, isFalse);
      expect(service.isPlaying, isFalse);
      expect(service.inputDevices.first.name, contains('Microphone'));
      expect(service.outputDevices.first.name, contains('Speaker'));
    });
  });

  group('first frame reaches the output device', () {
    test('TxEngine over NativeAudioService: every frame is written', () async {
      final native = MockSoundwaveNative();
      final audio = NativeAudioService(const {}, native: native);
      final tx = TxEngine(
        native: native,
        audio: audio,
        configMap: {'modulation': 0, 'sample_rate': 44100},
        useIsolates: false,
        nodeId: 1,
      );
      expect(audio.isPlaying, isFalse);

      await tx.transmitPayload(Uint8List.fromList([1, 2, 3]));
      expect(native.playbackWrites, hasLength(1),
          reason: 'the first frame after playback starts must be played');
      expect(native.playbackWrites.single, hasLength(100));
      expect(audio.isPlaying, isTrue);

      await tx.transmitPayload(Uint8List.fromList([4, 5]));
      expect(native.playbackWrites, hasLength(2));
      audio.dispose();
    });

    test('NativeAudioService holds audio enqueued before start', () async {
      final native = MockSoundwaveNative();
      final audio = NativeAudioService(const {}, native: native);
      await audio.enqueueForPlayback(Float64List.fromList([0.25, -0.5]));
      expect(native.playbackWrites, isEmpty);

      await audio.startPlayback();
      expect(native.playbackWrites, hasLength(1));
      expect(native.playbackWrites.single, [0.25, -0.5]);

      // Stopping discards audio that never reached the device.
      await audio.stopPlayback();
      await audio.enqueueForPlayback(Float64List.fromList([0.1]));
      await audio.stopPlayback();
      await audio.startPlayback();
      expect(native.playbackWrites, hasLength(1));
      audio.dispose();
    });

    test('NativeAudioService drains the whole capture backlog per tick',
        () async {
      final native = _BacklogNative(10000);
      final audio = NativeAudioService(const {}, native: native);
      var received = 0;
      final sub = audio.audioStream.listen((s) => received += s.length);
      await audio.startCapture();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(received, 10000);
      await sub.cancel();
      audio.dispose();
    });

    test('concurrent startCapture calls open one native capture', () async {
      final native = _BacklogNative(0);
      final audio = NativeAudioService(const {}, native: native);
      await Future.wait([audio.startCapture(), audio.startCapture()]);
      expect(native.captureStarts, 1);
      audio.dispose();
    });

    test('RecordAudioService plays a short first frame immediately', () async {
      final played = <Uint8List>[];
      final audio = RecordAudioService(playWav: (wav) async => played.add(wav));
      final tx = TxEngine(
        native: MockSoundwaveNative(),
        audio: audio,
        configMap: {'modulation': 0, 'sample_rate': 44100},
        useIsolates: false,
        nodeId: 1,
      );

      await tx.transmitPayload(Uint8List.fromList([1, 2, 3]));
      expect(played, hasLength(1));
      expect(played.single.length, 44 + 2 * 100); // WAV header + 100 samples
      await tx.transmitPayload(Uint8List.fromList([4]));
      expect(played, hasLength(2));
    });

    test('RecordAudioService holds audio enqueued before start', () async {
      final played = <Uint8List>[];
      final audio = RecordAudioService(playWav: (wav) async => played.add(wav));
      await audio.enqueueForPlayback(Float64List(10));
      expect(played, isEmpty);
      await audio.startPlayback();
      expect(played, hasLength(1));
      await audio.stopPlayback();
      expect(audio.isPlaying, isFalse);
    });
  });
}

/// Capture device holding [backlog] samples, as after a late timer tick.
class _BacklogNative extends MockSoundwaveNative {
  int backlog;
  int captureStarts = 0;
  _BacklogNative(this.backlog);

  @override
  Pointer<Void> audioCaptureStart(Pointer<SwConfig> config) {
    captureStarts++;
    return super.audioCaptureStart(config);
  }

  @override
  Float32List audioCaptureRead(Pointer<Void> handle, int count) {
    final n = count < backlog ? count : backlog;
    backlog -= n;
    return Float32List(n);
  }
}
