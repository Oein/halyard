import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/models.dart';
import 'package:remote_cl/core/noise.dart';
import 'package:remote_cl/data/storage.dart';
import 'package:remote_cl/state/server_conn.dart';
import 'package:remote_cl/ui/server_stats.dart';
import 'package:remote_cl/ui/theme.dart';

const _reading = {
  'supported': true,
  'host': 'box',
  'os': 'linux',
  'cores': 8,
  'cpu': 12.4,
  'load': [1.5, 1.2, 0.9],
  'memUsed': 4 << 30,
  'memTotal': 8 << 30,
  'swapUsed': 0,
  'swapTotal': 2 << 30,
  'diskUsed': 180 << 30,
  'diskTotal': 500 << 30,
  'disks': [
    {'mount': '/', 'fs': 'ext4', 'used': 180 << 30, 'total': 500 << 30},
    {'mount': '/mnt/a-very-long-mount-point-name-for-backups', 'fs': 'xfs', 'used': 1900 << 30, 'total': 2000 << 30},
  ],
  'uptime': 90000,
  'cpuTemp': 68,
  'temps': [
    {'name': 'k10temp Tctl', 'c': 68},
    {'name': 'nvme Composite', 'c': 31.9},
  ],
  'rxRate': 1200.0,
  'txRate': 3 << 20,
  'ifaces': [
    {'name': 'eth0', 'up': true, 'rxRate': 1200.0, 'txRate': 3 << 20},
  ],
};

class _Conn extends ServerConn {
  _Conn(DhKeyPair key, this.answer)
    : super(
        profile: ServerProfile(serverId: 'x', name: 'home', url: 'http://127.0.0.1:1', serverKey: Uint8List(32)),
        identity: key,
        deviceName: 't',
        onProfileChanged: () async {},
      );
  final Object Function() answer;
  int asked = 0;

  @override
  bool get connected => true;

  @override
  Future<dynamic> call(String method, [Object? params, Duration timeout = const Duration(seconds: 60)]) async {
    expect(method, 'system.get');
    asked++;
    final a = answer();
    if (a is Exception) throw a;
    return a;
  }
}

Future<void> _pump(WidgetTester tester, ServerConn conn, double width, {String name = 'android'}) async {
  await tester.binding.setSurfaceSize(const Size(900, 700));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.dark),
      home: Scaffold(
        body: Align(
          alignment: Alignment.bottomLeft,
          child: SizedBox(
            width: width,
            child: DeviceFooter(conn: conn, deviceName: name, padding: const EdgeInsets.fromLTRB(14, 8, 14, 10)),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('the reading takes the room the name leaves', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _Conn(key, () => _reading);
    // (The test font is wide: each letter as wide as it is tall.)
    await _pump(tester, conn, 700);
    expect(find.text('CPU '), findsOneWidget);
    expect(find.text('DISK '), findsOneWidget);
    expect(find.text('12%'), findsOneWidget);
    expect(find.text('50%'), findsOneWidget);
    expect(find.text('36%'), findsOneWidget);

    await _pump(tester, conn, 400);
    expect(find.text('CPU '), findsOneWidget);
    expect(find.text('DISK '), findsNothing);

    await _pump(tester, conn, 330);
    expect(find.text('CPU '), findsNothing);
    expect(find.text('12%'), findsOneWidget);

    await _pump(tester, conn, 200);
    expect(find.text('12%'), findsNothing);
    expect(find.text('android'), findsOneWidget);

    // A long name gives way to the reading, down to its least.
    await _pump(tester, conn, 330, name: 'a device with a rather long name indeed');
    expect(find.text('12%'), findsOneWidget);
    await _pump(tester, conn, 270, name: 'a device with a rather long name indeed');
    expect(find.text('12%'), findsNothing);
  });

  testWidgets('hovering shows it in full: temperatures, network, every disk', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    final conn = _Conn(key, () => _reading);
    await _pump(tester, conn, 400);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: tester.getCenter(find.text('12%')));
    await tester.pump();
    expect(find.text('home'), findsOneWidget);
    expect(find.text('저장 공간'), findsOneWidget);
    expect(find.text('/mnt/a-very-long-mount-point-name-for-backups'), findsOneWidget);
    expect(find.text('95%'), findsOneWidget);
    expect(find.text('68°C'), findsOneWidget);
    expect(find.text('↓ 1.2 KB/s  ↑ 3.0 MB/s'), findsNWidgets(2));
    expect(find.text('box · Linux · 켜진 지 1일 1시간'), findsOneWidget);
    // Every line's number ends at one edge, a short mount's as a long one's.
    final edge = tester.getTopRight(find.text('68°C')).dx;
    final left = find.textContaining('남음');
    expect(left, findsNWidgets(2));
    for (var i = 0; i < 2; i++) {
      final row = find.ancestor(of: left.at(i), matching: find.byType(Row)).first;
      final percent = find.descendant(of: row, matching: find.byType(Text)).last;
      expect(tester.getTopRight(percent).dx, edge, reason: tester.widget<Text>(percent).data);
    }
    await mouse.moveTo(const Offset(800, 100));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('저장 공간'), findsNothing);
    await mouse.removePointer();
  });

  testWidgets('read again every few seconds; a server without it shows the name alone', (tester) async {
    final key = (await tester.runAsync(DhKeyPair.generate))!;
    var old = false;
    final conn = _Conn(key, () => old ? RpcException('bad_request', 'unknown method "system.get"') : _reading);
    await _pump(tester, conn, 400);
    expect(conn.asked, 1);
    await tester.pump(const Duration(seconds: 3));
    expect(conn.asked, 2);
    old = true;
    await tester.pump(const Duration(seconds: 3));
    expect(conn.asked, 3);
    expect(find.text('12%'), findsNothing);
    expect(find.text('android'), findsOneWidget);
    await tester.pump(const Duration(seconds: 30));
    expect(conn.asked, 3, reason: 'asked only now and then');
  });
}
