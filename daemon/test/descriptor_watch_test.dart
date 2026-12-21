import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_daemon/src/system/descriptor_watch.dart';

void main() {
  group('isDescriptorExhaustion', () {
    test('recognises EMFILE in file, socket and process errors', () {
      const emfile = OSError('Too many open files', 24);
      expect(
        isDescriptorExhaustion(const FileSystemException('x', '', emfile)),
        isTrue,
      );
      expect(
        isDescriptorExhaustion(const SocketException('x', osError: emfile)),
        isTrue,
      );
      expect(
        isDescriptorExhaustion(
          const ProcessException('/usr/sbin/scutil', [], 'x', 24),
        ),
        isTrue,
      );
    });

    test('ignores other errors', () {
      expect(
        isDescriptorExhaustion(
          const FileSystemException('x', '', OSError('No such file', 2)),
        ),
        isFalse,
      );
      expect(isDescriptorExhaustion(const SocketException('x')), isFalse);
      expect(isDescriptorExhaustion(StateError('x')), isFalse);
    });
  });

  test('the real probe succeeds in a healthy process', () {
    expect(probeDescriptor(), isTrue);
  }, testOn: 'mac-os || linux');

  group('DescriptorWatch', () {
    test('fires once, after the threshold of failures in a row', () {
      var fired = 0;
      final watch =
          DescriptorWatch(onExhausted: () => fired++, probe: () => false)
            ..check()
            ..check();
      expect(fired, 0);
      watch.check();
      expect(fired, 1);
      watch
        ..check()
        ..check()
        ..check();
      expect(fired, 1);
    });

    test('a successful probe resets the count (a burst is not a leak)', () {
      var fired = 0;
      final results = [false, false, true, false, false, true];
      final watch = DescriptorWatch(
        onExhausted: () => fired++,
        probe: () => results.removeAt(0),
      );
      for (var i = 0; i < 6; i++) {
        watch.check();
      }
      expect(fired, 0);
    });

    test('runs on its timer', () async {
      var fired = 0;
      final watch = DescriptorWatch(
        onExhausted: () => fired++,
        probe: () => false,
        interval: const Duration(milliseconds: 10),
        threshold: 2,
      )..start();
      addTearDown(watch.stop);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(fired, 1);
    });
  });
}
