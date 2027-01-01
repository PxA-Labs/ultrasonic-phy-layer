// Audio service abstraction — capture and playback via native C API or platform fallback.

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ffi';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:record/record.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:ffi/ffi.dart';
import 'package:soundwave/native/soundwave_native.dart';
import 'package:soundwave/native/bindings.dart';
import 'package:soundwave/services/mic_permission.dart';

/// Safety net at the float -> PCM playback boundary.
///
/// The native modulators guarantee max |sample| <= `amplitude` <= 1 (OFDM
/// frames are peak-normalized, CSS chirps have a constant envelope), so
/// nothing should ever need clamping here. If something does, it is clamped
/// to [-1, 1] (NaN to 0) instead of wrapping or reaching the device as
/// undefined values, counted in [clippedSamples] and logged: clipping is
/// audible splatter, so it must be visible, not silently "handled".
class PlaybackGuard {
  PlaybackGuard._();

  /// Samples clamped since start-up (or the last reset).
  static int clippedSamples = 0;

  /// Clamps [samples] to [-1, 1] in place; returns how many were outside.
  static int clampInPlace(Float64List samples) {
    var clipped = 0;
    for (var i = 0; i < samples.length; i++) {
      final s = samples[i];
      if (s.isNaN) {
        samples[i] = 0.0;
      } else if (s > 1.0) {
        samples[i] = 1.0;
      } else if (s < -1.0) {
        samples[i] = -1.0;
      } else {
        continue;
      }
      clipped++;
    }
    if (clipped > 0) {
      clippedSamples += clipped;
      debugPrint('PlaybackGuard: clamped $clipped of ${samples.length} '
          'samples outside [-1, 1] ($clippedSamples total)');
    }
    return clipped;
  }

  /// Float32 copy of [samples] for the native playback ring, clamped to
  /// [-1, 1] (see [clampInPlace]).
  static Float32List toPlaybackSamples(Float64List samples) {
    final copy = Float64List.fromList(samples);
    clampInPlace(copy);
    return Float32List.fromList(copy);
  }
}

class AudioDevice {
  final String name;
  final int id;
  const AudioDevice({required this.name, required this.id});
}

abstract class AudioService {
  Future<void> startCapture();
  Future<void> stopCapture();
  Stream<Float64List> get audioStream;

  /// Starts the output device. Samples enqueued before this call are not
  /// lost: they are held and played as soon as playback starts.
  Future<void> startPlayback();

  /// Stops the output device and discards audio not yet handed to it.
  Future<void> stopPlayback();

  /// Queues [samples] for playback. Callers should start playback first;
  /// audio queued while stopped is held until [startPlayback].
  Future<void> enqueueForPlayback(Float64List samples);

  bool get isCapturing;
  bool get isPlaying;
  List<AudioDevice> get inputDevices;
  List<AudioDevice> get outputDevices;
  void updateConfig(Map<String, dynamic> config);

  factory AudioService.preferred(Map<String, dynamic> config) {
    try {
      return NativeAudioService(config);
    } catch (e) {
      print(
        'NativeAudioService initialization failed ($e). Falling back to RecordAudioService.',
      );
      return RecordAudioService();
    }
  }
}

// Preferred: Native Audio Service using C miniaudio bridge via dart:ffi
class NativeAudioService implements AudioService {
  final Map<String, dynamic> _configMap;
  final SoundwaveNative _native;
  late final Pointer<SwConfig> _nativeConfig;
  Pointer<Void>? _captureHandle;
  Pointer<Void>? _playbackHandle;
  Timer? _captureTimer;

  bool _isCapturing = false;
  bool _isPlaying = false;

  /// Audio enqueued while playback was stopped; written once it starts (the
  /// native playback ring only exists while the device runs).
  final List<Float32List> _pendingPlayback = [];

  final StreamController<Float64List> _audioStreamController =
      StreamController<Float64List>.broadcast();

  /// [native] defaults to the loaded library (which must load, or this
  /// throws and [AudioService.preferred] falls back).
  NativeAudioService(this._configMap, {SoundwaveNative? native})
      : _native = native ?? SoundwaveNative.instance {
    _nativeConfig = SwConfig.fromMap(_configMap);
  }

  @override
  bool get isCapturing => _isCapturing;

  @override
  bool get isPlaying => _isPlaying;

  @override
  Stream<Float64List> get audioStream => _audioStreamController.stream;

  @override
  List<AudioDevice> get inputDevices => [
        const AudioDevice(name: 'Default Microphone (Native)', id: 0),
      ];

  @override
  List<AudioDevice> get outputDevices => [
        const AudioDevice(name: 'Default Speaker (Native)', id: 0),
      ];

  @override
  Future<void> startCapture() async {
    if (_isCapturing) return;

    // AAudio/OpenSL ES capture needs RECORD_AUDIO granted at runtime.
    await MicPermission.ensureGranted();
    // A concurrent start may have opened the device during the wait; a
    // second audioCaptureStart would leak a running capture stream.
    if (_isCapturing) return;

    _captureHandle = _native.audioCaptureStart(_nativeConfig);
    _isCapturing = true;

    // Poll the native capture ring buffer every 10ms
    _captureTimer = Timer.periodic(const Duration(milliseconds: 10), (timer) {
      if (!_isCapturing || _captureHandle == null) return;
      try {
        // Drain everything captured: timer ticks arrive late, so a fixed
        // 10 ms read falls behind until the 1 s native ring drops audio.
        // 16 chunks > the 1 s ring, so one tick always empties it.
        const chunk = 4096;
        for (var i = 0; i < 16; i++) {
          final samples = _native.audioCaptureRead(_captureHandle!, chunk);
          if (samples.isNotEmpty) {
            _audioStreamController.add(Float64List.fromList(samples));
          }
          if (samples.length < chunk) break;
        }
      } catch (e) {
        print('Native capture read error: $e');
      }
    });
  }

  @override
  Future<void> stopCapture() async {
    if (!_isCapturing) return;

    _captureTimer?.cancel();
    _captureTimer = null;

    if (_captureHandle != null) {
      _native.audioCaptureStop(_captureHandle!);
      _captureHandle = null;
    }
    _isCapturing = false;
  }

  @override
  Future<void> startPlayback() async {
    if (_isPlaying) return;

    _playbackHandle = _native.audioPlaybackStart(_nativeConfig);
    _isPlaying = true;
    final pending = List<Float32List>.of(_pendingPlayback);
    _pendingPlayback.clear();
    for (final samples in pending) {
      _native.audioPlaybackWrite(_playbackHandle!, samples);
    }
  }

  @override
  Future<void> stopPlayback() async {
    _pendingPlayback.clear();
    if (!_isPlaying) return;

    if (_playbackHandle != null) {
      _native.audioPlaybackStop(_playbackHandle!);
      _playbackHandle = null;
    }
    _isPlaying = false;
  }

  @override
  Future<void> enqueueForPlayback(Float64List samples) async {
    final floatSamples = PlaybackGuard.toPlaybackSamples(samples);
    if (!_isPlaying || _playbackHandle == null) {
      // Not running yet: hold the audio instead of silently dropping it.
      _pendingPlayback.add(floatSamples);
      return;
    }
    _native.audioPlaybackWrite(_playbackHandle!, floatSamples);
  }

  @override
  void updateConfig(Map<String, dynamic> config) {
    _nativeConfig.ref.sampleRate =
        ((config['sample_rate'] ?? 44100) as num).toInt();
    _nativeConfig.ref.modulation = ((config['modulation'] ?? 0) as num).toInt();
    _nativeConfig.ref.sf = ((config['sf'] ?? 8) as num).toInt();
    _nativeConfig.ref.numSubcarriers =
        ((config['num_subcarriers'] ?? 256) as num).toInt();
    _nativeConfig.ref.cpLength = ((config['cp_length'] ?? 64) as num).toInt();
    _nativeConfig.ref.numPilots = ((config['num_pilots'] ?? 8) as num).toInt();
    _nativeConfig.ref.codingRate =
        ((config['coding_rate'] ?? 0.5) as num).toDouble();
    _nativeConfig.ref.threshold =
        ((config['threshold'] ?? 3.0) as num).toDouble();
    _nativeConfig.ref.equalizer = ((config['equalizer'] ?? 0) as num).toInt();
    _nativeConfig.ref.carrierFreq =
        ((config['carrier_freq'] ?? 19000.0) as num).toDouble();
    _nativeConfig.ref.bandwidth =
        ((config['bandwidth'] ?? 2000.0) as num).toDouble();
    _nativeConfig.ref.symbolDuration =
        ((config['symbol_duration'] ?? 0.02) as num).toDouble();
    _nativeConfig.ref.amplitude =
        ((config['amplitude'] ?? 0.8) as num).toDouble();
    _nativeConfig.ref.ofdmModulation =
        ((config['ofdm_modulation'] ?? 1) as num).toInt();
  }

  void dispose() {
    stopCapture();
    stopPlayback();
    calloc.free(_nativeConfig);
  }
}

// Fallback: Audio Service using record and audioplayers packages
class RecordAudioService implements AudioService {
  // Created on first use: constructing them talks to the platform plugins.
  AudioRecorder? _recorderInstance;
  AudioPlayer? _playerInstance;
  StreamSubscription<List<int>>? _recordSubscription;
  bool _isCapturing = false;
  bool _isPlaying = false;

  /// Plays one rendered WAV clip (tests); null uses an audioplayers player.
  final Future<void> Function(Uint8List wav)? _playWav;

  /// Audio enqueued while playback is stopped, played on [startPlayback].
  final List<double> _playbackQueue = [];

  RecordAudioService({Future<void> Function(Uint8List wav)? playWav})
      : _playWav = playWav;

  AudioRecorder get _recorder => _recorderInstance ??= AudioRecorder();
  AudioPlayer get _player => _playerInstance ??= AudioPlayer();

  final StreamController<Float64List> _audioStreamController =
      StreamController<Float64List>.broadcast();

  @override
  bool get isCapturing => _isCapturing;

  @override
  bool get isPlaying => _isPlaying;

  @override
  Stream<Float64List> get audioStream => _audioStreamController.stream;

  @override
  List<AudioDevice> get inputDevices => [
        const AudioDevice(name: 'Default Microphone (Fallback)', id: 0),
      ];

  @override
  List<AudioDevice> get outputDevices => [
        const AudioDevice(name: 'Default Speaker (Fallback)', id: 0),
      ];

  @override
  Future<void> startCapture() async {
    if (_isCapturing) return;

    if (!await _recorder.hasPermission()) {
      throw Exception('Microphone permission denied');
    }

    final recordStream = await _recorder.startStream(
      const RecordConfig(
        encoder: AudioEncoder.pcm16bits,
        sampleRate: 44100,
        numChannels: 1,
      ),
    );

    _isCapturing = true;

    _recordSubscription = recordStream.listen(
      (chunk) {
        if (!_isCapturing) return;

        final byteData = ByteData.sublistView(Uint8List.fromList(chunk));
        final numSamples = byteData.lengthInBytes ~/ 2;
        final doubleSamples = Float64List(numSamples);

        for (int i = 0; i < numSamples; i++) {
          final sample = byteData.getInt16(i * 2, Endian.little);
          doubleSamples[i] = sample / 32768.0;
        }
        _audioStreamController.add(doubleSamples);
      },
      onError: (err) {
        print('Fallback capture error: $err');
      },
    );
  }

  @override
  Future<void> stopCapture() async {
    if (!_isCapturing) return;

    await _recordSubscription?.cancel();
    _recordSubscription = null;
    await _recorder.stop();
    _isCapturing = false;
  }

  @override
  Future<void> startPlayback() async {
    _isPlaying = true;
    await _flush(); // audio enqueued before the start
  }

  @override
  Future<void> stopPlayback() async {
    _isPlaying = false;
    _playbackQueue.clear();
    await _playerInstance?.stop();
  }

  @override
  Future<void> enqueueForPlayback(Float64List samples) async {
    _playbackQueue.addAll(samples);
    // Each enqueue is a whole frame or tone: play it now rather than waiting
    // for more audio that may never come (a short frame would never play).
    if (_isPlaying) await _flush();
  }

  Future<void> _flush() async {
    if (_playbackQueue.isEmpty) return;
    final chunk = Float64List.fromList(_playbackQueue);
    _playbackQueue.clear();
    PlaybackGuard.clampInPlace(chunk);

    final wavBytes = WavUtility.createWav(chunk, 44100);
    final play = _playWav;
    if (play != null) {
      await play(wavBytes);
    } else {
      await _player.play(BytesSource(wavBytes));
    }
  }

  @override
  void updateConfig(Map<String, dynamic> config) {}
}

// WAV utility for converting raw float PCM streams into standard 16-bit mono PCM WAV bytes.
class WavUtility {
  static Uint8List createWav(Float64List samples, int sampleRate) {
    final numSamples = samples.length;
    final dataSize = numSamples * 2;
    final wavBytes = Uint8List(44 + dataSize);
    final byteData = ByteData.view(wavBytes.buffer);

    // RIFF header
    wavBytes.setRange(0, 4, 'RIFF'.codeUnits);
    byteData.setUint32(4, 36 + dataSize, Endian.little);
    wavBytes.setRange(8, 12, 'WAVE'.codeUnits);

    // fmt chunk
    wavBytes.setRange(12, 16, 'fmt '.codeUnits);
    byteData.setUint32(16, 16, Endian.little); // Chunk size
    byteData.setUint16(20, 1, Endian.little); // PCM format
    byteData.setUint16(22, 1, Endian.little); // Mono
    byteData.setUint32(24, sampleRate, Endian.little);
    byteData.setUint32(28, sampleRate * 2, Endian.little); // Byte rate
    byteData.setUint16(32, 2, Endian.little); // Block align
    byteData.setUint16(34, 16, Endian.little); // 16 bits per sample

    // data chunk
    wavBytes.setRange(36, 40, 'data'.codeUnits);
    byteData.setUint32(40, dataSize, Endian.little);

    // Data payload
    for (int i = 0; i < numSamples; i++) {
      double s = samples[i];
      if (s > 1.0) s = 1.0;
      if (s < -1.0) s = -1.0;
      final intSample = (s * 32767.0).round();
      byteData.setInt16(44 + i * 2, intSample, Endian.little);
    }

    return wavBytes;
  }
}

// Generates calibration signals and sine/chirp/silence waveforms
class TestToneGenerator {
  static Float64List generateSine(
    double frequencyHz,
    double durationSec,
    double sampleRate,
  ) {
    final numSamples = (durationSec * sampleRate).round();
    final samples = Float64List(numSamples);
    for (int i = 0; i < numSamples; i++) {
      final t = i / sampleRate;
      samples[i] = math.sin(2.0 * math.pi * frequencyHz * t);
    }
    return samples;
  }

  static Float64List generateChirp(
    double f0,
    double f1,
    double durationSec,
    double sampleRate,
  ) {
    final numSamples = (durationSec * sampleRate).round();
    final samples = Float64List(numSamples);
    for (int i = 0; i < numSamples; i++) {
      final t = i / sampleRate;
      final phase =
          2.0 * math.pi * (f0 * t + (f1 - f0) / (2.0 * durationSec) * t * t);
      samples[i] = math.sin(phase);
    }
    return samples;
  }

  static Float64List generateSilence(double durationSec, double sampleRate) {
    final numSamples = (durationSec * sampleRate).round();
    return Float64List(numSamples);
  }
}

extension DoubleToFloatExtension on double {
  double toFloat() {
    return this;
  }
}
