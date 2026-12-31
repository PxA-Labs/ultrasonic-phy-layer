// Float32 FIFO for the RX sample buffer.

import 'dart:typed_data';

/// Growable first-in first-out buffer of audio samples.
///
/// Replaces a `List<double>`, which boxes every sample (~24 B each) and
/// shifts the whole list on every front removal. Samples are stored as
/// float32 (what the native demodulators take anyway): 4 B each, front
/// removal is O(1), and copies are block copies.
class SampleFifo {
  Float32List _buf = Float32List(1 << 16);
  int _start = 0;
  int _end = 0;

  int get length => _end - _start;

  void add(List<double> samples) {
    _reserve(samples.length);
    _buf.setRange(_end, _end + samples.length, samples);
    _end += samples.length;
  }

  /// Copy of the first [n] samples.
  Float32List take(int n) => _buf.sublist(_start, _start + n);

  /// Removes up to [n] samples from the front.
  void drop(int n) {
    _start += n < length ? n : length;
    if (_start == _end) _start = _end = 0;
  }

  void clear() => _start = _end = 0;

  void _reserve(int n) {
    if (_end + n <= _buf.length) return;
    final len = length;
    if (len + n <= _buf.length ~/ 2) {
      _buf.setRange(0, len, _buf, _start); // compact; overlap-safe
    } else {
      var cap = _buf.length;
      while (cap < 2 * (len + n)) {
        cap *= 2;
      }
      _buf = Float32List(cap)..setRange(0, len, _buf, _start);
    }
    _start = 0;
    _end = len;
  }
}
