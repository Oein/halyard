// A transfer's sizes and speed, as the progress toast and Android's
// notification tell them.
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/transfer.dart';
import 'package:remote_cl/platform/background_transfer.dart';

void main() {
  test('sizes read in the unit that fits them', () {
    expect(formatSize(812), '812 B');
    expect(formatSize(1536), '1.5 KB');
    expect(formatSize(45 << 20), '45.0 MB');
    expect(formatSize(3 << 29), '1.50 GB');
  });

  test('a transfer tells its sizes, and its speed once there is one', () {
    expect(TransferProgress(0, 45 << 20).label, '0 B / 45.0 MB');
    final at = TransferProgress(12 << 20, 48 << 20, speed: 2.5 * (1 << 20));
    expect(at.label, '12.0 MB / 48.0 MB · 2.5 MB/s');
    expect(at.fraction, 0.25);
    expect(BackgroundTransfer.describe(at), '25% · 12.0 MB / 48.0 MB · 2.5 MB/s');
    // A size that is not known: no part done to show, only what has moved.
    final unknown = TransferProgress(3 << 20, 0, speed: 1024);
    expect(unknown.fraction, isNull);
    expect(unknown.label, '3.0 MB · 1.0 KB/s');
    expect(BackgroundTransfer.describe(unknown), '3.0 MB · 1.0 KB/s');
  });

  test('the speed is that of the last few seconds, not of the whole transfer', () {
    var now = Duration.zero;
    final meter = TransferMeter(clock: () => now);
    const mb = 1 << 20;

    // From the start until a window has gone by.
    now = const Duration(seconds: 1);
    expect(meter.at(mb, 100 * mb).speed, mb);
    now = const Duration(seconds: 2);
    expect(meter.at(3 * mb, 100 * mb).speed, 1.5 * mb);

    // A slow start is forgotten: 4 MB a second for the last five.
    for (var s = 3; s <= 12; s++) {
      now = Duration(seconds: s);
      meter.at(3 * mb + (s - 2) * 4 * mb, 100 * mb);
    }
    now = const Duration(seconds: 13);
    final at = meter.at(3 * mb + 11 * 4 * mb, 100 * mb);
    expect(at.speed, 4 * mb);
    expect(at.fraction, closeTo(0.47, 0.001));

    // The last piece is all of it, whatever size was expected.
    now = const Duration(seconds: 14);
    expect(meter.at(50 * mb, 100 * mb, last: true).fraction, 1);
  });

  test('nothing moved yet is no speed to tell', () {
    var now = Duration.zero;
    final meter = TransferMeter(clock: () => now);
    expect(meter.at(0, 10).speed, isNull);
    now = const Duration(seconds: 1);
    expect(meter.at(0, 10).speed, isNull);
  });
}
