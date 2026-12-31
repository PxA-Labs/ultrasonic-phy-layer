// SampleFifo behaves like the List<double> it replaced (values as float32).

import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:soundwave/engine/sample_fifo.dart';

void main() {
  test('random add/take/drop/clear match a plain list', () {
    final rnd = Random(91);
    final fifo = SampleFifo();
    final ref = <double>[];
    for (var step = 0; step < 400; step++) {
      final op = rnd.nextInt(10);
      if (op < 5) {
        // Chunks up to 3x the initial capacity exercise compaction and growth.
        final chunk = Float64List(rnd.nextInt(150000));
        for (var i = 0; i < chunk.length; i++) {
          chunk[i] = rnd.nextDouble() * 2 - 1;
        }
        fifo.add(chunk);
        ref.addAll(Float32List.fromList(chunk));
      } else if (op < 9) {
        final n = rnd.nextInt(ref.length + 50); // may exceed length
        fifo.drop(n);
        ref.removeRange(0, min(n, ref.length));
      } else {
        fifo.clear();
        ref.clear();
      }
      expect(fifo.length, ref.length);
      if (ref.isNotEmpty) {
        final n = rnd.nextInt(ref.length) + 1;
        expect(fifo.take(n), ref.sublist(0, n));
      }
    }
  });

  test('take returns a copy unaffected by later drops and adds', () {
    final fifo = SampleFifo()..add([0.5, 0.25, -1.0]);
    final copy = fifo.take(3);
    fifo
      ..drop(3)
      ..add([9.0, 9.0, 9.0]);
    expect(copy, [0.5, 0.25, -1.0]);
  });
}
