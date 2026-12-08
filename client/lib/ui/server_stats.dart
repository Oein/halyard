import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../core/models.dart';
import '../state/server_conn.dart';
import 'theme.dart';

/// How busy the server's machine is, as `system.get` reads it.
class ServerStats {
  ServerStats.fromJson(Map<String, dynamic> j)
    : supported = j['supported'] as bool? ?? false,
      host = j['host'] as String? ?? '',
      os = j['os'] as String? ?? '',
      cores = (j['cores'] as num?)?.toInt() ?? 0,
      cpu = (j['cpu'] as num?)?.toDouble() ?? 0,
      load = [for (final x in j['load'] as List? ?? const []) (x as num).toDouble()],
      memUsed = _int(j['memUsed']),
      memTotal = _int(j['memTotal']),
      swapUsed = _int(j['swapUsed']),
      swapTotal = _int(j['swapTotal']),
      diskUsed = _int(j['diskUsed']),
      diskTotal = _int(j['diskTotal']),
      disks = [
        for (final d in j['disks'] as List? ?? const [])
          (
            mount: (d as Map)['mount'] as String? ?? '',
            fs: d['fs'] as String? ?? '',
            used: _int(d['used']),
            total: _int(d['total']),
          ),
      ],
      uptime = Duration(seconds: ((j['uptime'] as num?) ?? 0).round()),
      cpuTemp = (j['cpuTemp'] as num?)?.toDouble(),
      temps = [
        for (final t in j['temps'] as List? ?? const [])
          (name: (t as Map)['name'] as String? ?? '', celsius: (t['c'] as num?)?.toDouble() ?? 0),
      ],
      rxRate = (j['rxRate'] as num?)?.toDouble() ?? 0,
      txRate = (j['txRate'] as num?)?.toDouble() ?? 0,
      ifaces = [
        for (final i in j['ifaces'] as List? ?? const [])
          (
            name: (i as Map)['name'] as String? ?? '',
            up: i['up'] as bool? ?? false,
            rx: (i['rxRate'] as num?)?.toDouble() ?? 0,
            tx: (i['txRate'] as num?)?.toDouble() ?? 0,
          ),
      ];

  static int _int(Object? v) => (v as num?)?.toInt() ?? 0;

  final bool supported;
  final String host, os;
  final int cores;
  final double cpu;
  final List<double> load;
  final int memUsed, memTotal, swapUsed, swapTotal, diskUsed, diskTotal;
  final List<({String mount, String fs, int used, int total})> disks;
  final Duration uptime;
  final double? cpuTemp;
  final List<({String name, double celsius})> temps;
  final double rxRate, txRate;
  final List<({String name, bool up, double rx, double tx})> ifaces;

  double get memPercent => memTotal == 0 ? 0 : 100 * memUsed / memTotal;
  double get swapPercent => swapTotal == 0 ? 0 : 100 * swapUsed / swapTotal;
  double get diskPercent => diskTotal == 0 ? 0 : 100 * diskUsed / diskTotal;
}

/// "1.4 GB", "820 KB": bytes in the largest unit under a thousand-odd.
String formatBytes(num bytes) {
  const units = ['B', 'KB', 'MB', 'GB', 'TB', 'PB'];
  var v = bytes.toDouble();
  var u = 0;
  while (v >= 1024 && u < units.length - 1) {
    v /= 1024;
    u++;
  }
  return '${v >= 100 || u == 0 ? v.round() : v.toStringAsFixed(1)} ${units[u]}';
}

/// The server's system as people call it.
String _osName(String goos) => switch (goos) {
  'darwin' => 'macOS',
  'windows' => 'Windows',
  'linux' => 'Linux',
  'freebsd' => 'FreeBSD',
  _ => goos,
};

String _rate(double bytesPerSecond) => '${formatBytes(bytesPerSecond)}/s';

String _uptime(Duration d) {
  if (d.inDays > 0) return '${d.inDays}일 ${d.inHours % 24}시간';
  if (d.inHours > 0) return '${d.inHours}시간 ${d.inMinutes % 60}분';
  return '${d.inMinutes}분';
}

Color _level(Palette p, double percent) => percent >= 90
    ? p.red
    : percent >= 70
    ? p.amber
    : p.accent;

Color _heat(Palette p, double c) => c >= 85
    ? p.red
    : c >= 70
    ? p.amber
    : p.muted;

/// The foot of the sidebar: this device's name and, in the room it
/// leaves, the server's CPU and memory, read every few seconds while
/// shown; in full (temperatures, network) on hover or a tap. Against a
/// server that cannot tell, the name alone.
class DeviceFooter extends StatefulWidget {
  const DeviceFooter({super.key, required this.conn, required this.deviceName, required this.padding});
  final ServerConn conn;
  final String deviceName;
  final EdgeInsets padding;

  /// The least the device's name keeps beside the reading.
  static const leastName = 96.0;

  @override
  State<DeviceFooter> createState() => _DeviceFooterState();
}

class _DeviceFooterState extends State<DeviceFooter> with WidgetsBindingObserver {
  ServerStats? _stats;
  Timer? _timer;
  bool _asking = false;

  // A server without system.get is asked again only now and then: it may
  // be updated under a client that stays open.
  static const _every = Duration(seconds: 3), _rarely = Duration(minutes: 1);
  Duration _period = _every;

  final _portal = OverlayPortalController();
  final _link = LayerLink();
  Timer? _hide;
  bool _pinned = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _poll();
  }

  @override
  void didUpdateWidget(DeviceFooter old) {
    super.didUpdateWidget(old);
    if (old.conn != widget.conn) {
      _stats = null;
      _period = _every;
      _poll();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _poll();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    _hide?.cancel();
    super.dispose();
  }

  /// Reads now, then again in [_period] while in view and in front.
  Future<void> _poll() async {
    _timer?.cancel();
    final front = WidgetsBinding.instance.lifecycleState;
    if (!mounted || (front != null && front != AppLifecycleState.resumed)) return;
    if (widget.conn.connected && !_asking) {
      _asking = true;
      final conn = widget.conn;
      try {
        final s = ServerStats.fromJson(
          (await conn.call('system.get', null, const Duration(seconds: 10)) as Map).cast(),
        );
        if (mounted && conn == widget.conn) {
          setState(() => _stats = s.supported ? s : null);
          _period = s.supported ? _every : _rarely;
        }
      } on RpcException {
        _period = _rarely; // a server from before system.get
        if (mounted && _stats != null) setState(() => _stats = null);
      } catch (_) {
        // dropped: the next tick asks again
      } finally {
        _asking = false;
      }
    }
    if (mounted) _timer = Timer(_period, _poll);
  }

  void _show() {
    _hide?.cancel();
    if (!_portal.isShowing) setState(_portal.show);
  }

  void _leave() {
    if (_pinned) return;
    _hide?.cancel();
    _hide = Timer(const Duration(milliseconds: 250), () {
      if (mounted && _portal.isShowing) setState(_portal.hide);
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final nameStyle = TextStyle(fontSize: 12, color: p.muted);
    final stats = _stats;
    return CompositedTransformTarget(
      link: _link,
      child: OverlayPortal(
        controller: _portal,
        overlayChildBuilder: (context) => Stack(
          children: [
            if (_pinned)
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => setState(() {
                    _pinned = false;
                    _portal.hide();
                  }),
                ),
              ),
            if (_stats != null)
              CompositedTransformFollower(
                link: _link,
                targetAnchor: Alignment.topLeft,
                followerAnchor: Alignment.bottomLeft,
                offset: const Offset(6, -4),
                child: MouseRegion(
                  onEnter: (_) => _show(),
                  onExit: (_) => _leave(),
                  child: _StatsPanel(stats: _stats!, server: widget.conn.profile.label),
                ),
              ),
          ],
        ),
        child: Container(
          padding: widget.padding,
          decoration: BoxDecoration(
            border: Border(top: BorderSide(color: p.border)),
          ),
          child: LayoutBuilder(
            builder: (context, box) {
              // The reading in the largest form that leaves the name its
              // own width, or at least [DeviceFooter.leastName].
              final name = TextPainter(
                text: TextSpan(text: widget.deviceName, style: nameStyle),
                textDirection: Directionality.of(context),
                textScaler: MediaQuery.textScalerOf(context),
                maxLines: 1,
              )..layout();
              final keep = math.min(name.width, DeviceFooter.leastName);
              name.dispose();
              final room = box.maxWidth - 14 - 8 - 12 - keep;
              int? form;
              if (stats != null) {
                for (var f = stats.diskTotal > 0 ? 3 : 2; f >= 0; f--) {
                  if (_readingWidth(context, f) <= room) {
                    form = f;
                    break;
                  }
                }
              }
              return Row(
                children: [
                  Icon(Icons.laptop_mac, size: 14, color: p.muted),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(widget.deviceName, maxLines: 1, overflow: TextOverflow.ellipsis, style: nameStyle),
                  ),
                  if (form != null) ...[const SizedBox(width: 12), _reading(context, stats!, form)],
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  TextStyle _readingStyle(BuildContext context) =>
      TextStyle(fontSize: 11, color: Palette.of(context).muted, fontFeatures: const [FontFeature.tabularFigures()]);

  static const _bar = 18.0, _barGap = 4.0;

  /// The most [_reading] in [form] takes: each percent as "100%", so that
  /// it does not come and go as the numbers change.
  double _readingWidth(BuildContext context, int form) {
    final parts = [('CPU', '100%'), ('RAM', '100%'), if (form >= 3) ('DISK', '100%')];
    final text = StringBuffer();
    for (final (i, (label, pct)) in parts.indexed) {
      if (i > 0) text.write(form >= 1 ? '  ' : ' · ');
      if (form >= 1) text.write('$label ');
      text.write(pct);
    }
    final t = TextPainter(
      text: TextSpan(text: text.toString(), style: _readingStyle(context)),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout();
    final w = t.width + (form >= 2 ? parts.length * (_bar + _barGap) : 0);
    t.dispose();
    return w.ceilToDouble() + 1;
  }

  /// CPU and memory: the percents (0), labelled (1), with bars (2), and
  /// the root disk's too (3).
  Widget _reading(BuildContext context, ServerStats s, int form) {
    final p = Palette.of(context);
    final style = _readingStyle(context);
    Widget part(String label, double percent) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (form >= 1) Text('$label ', style: style.copyWith(color: p.muted.withValues(alpha: 0.7))),
        if (form >= 2) ...[_MiniBar(percent, width: _bar), const SizedBox(width: _barGap)],
        Text('${percent.round()}%', style: style.copyWith(color: percent >= 90 ? p.red : null)),
      ],
    );
    return MouseRegion(
      onEnter: (_) => _show(),
      onExit: (_) => _leave(),
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => setState(() {
          _pinned = !_portal.isShowing || !_pinned;
          _pinned ? _portal.show() : _portal.hide();
        }),
        child: Semantics(
          button: true,
          label: '서버 CPU ${s.cpu.round()}%, 메모리 ${s.memPercent.round()}%, 디스크 ${s.diskPercent.round()}%',
          excludeSemantics: true,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              part('CPU', s.cpu),
              Text(form >= 1 ? '  ' : ' · ', style: style),
              part('RAM', s.memPercent),
              if (form >= 3) ...[Text('  ', style: style), part('DISK', s.diskPercent)],
            ],
          ),
        ),
      ),
    );
  }
}

class _MiniBar extends StatelessWidget {
  const _MiniBar(this.percent, {this.width});
  final double percent;
  final double? width;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final bar = ClipRRect(
      borderRadius: BorderRadius.circular(3),
      child: LinearProgressIndicator(
        value: (percent / 100).clamp(0.0, 1.0),
        minHeight: 3,
        backgroundColor: p.border,
        color: _level(p, percent),
      ),
    );
    return width == null ? bar : SizedBox(width: width, child: bar);
  }
}

/// The reading in full, over the footer.
class _StatsPanel extends StatelessWidget {
  const _StatsPanel({required this.stats, required this.server});
  final ServerStats stats;
  final String server;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final s = stats;
    final muted = TextStyle(fontSize: 11.5, color: p.muted, fontFeatures: const [FontFeature.tabularFigures()]);
    final value = TextStyle(fontSize: 12, color: p.text, fontFeatures: const [FontFeature.tabularFigures()]);

    Widget heading(String text) => Padding(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 4),
      child: Text(
        text,
        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: p.muted),
      ),
    );
    Widget meter(String label, double percent, String detail) => Padding(
      padding: const EdgeInsets.fromLTRB(14, 3, 14, 3),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(label, style: value),
              const SizedBox(width: 8),
              Expanded(
                child: Text(detail, maxLines: 1, overflow: TextOverflow.ellipsis, style: muted),
              ),
              Text('${percent.round()}%', style: value.copyWith(color: percent >= 90 ? p.red : null)),
            ],
          ),
          const SizedBox(height: 4),
          _MiniBar(percent),
        ],
      ),
    );
    Widget line(Widget left, String right, {Color? color}) => Padding(
      padding: const EdgeInsets.fromLTRB(14, 2, 14, 2),
      child: Row(
        children: [
          Expanded(child: left),
          const SizedBox(width: 8),
          // The value before the name, up to most of the line.
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 190),
            child: Text(
              right,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: value.copyWith(color: color),
            ),
          ),
        ],
      ),
    );
    // A disk: where it is mounted, how full, how much is left.
    Widget disk(({String mount, String fs, int used, int total}) d) {
      final percent = d.total == 0 ? 0.0 : 100 * d.used / d.total;
      return Padding(
        padding: const EdgeInsets.fromLTRB(14, 3, 14, 3),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                // The name and its kind take the room left of the numbers,
                // whole: a Spacer beside a Flexible would share it, and a
                // short name would leave its half unused, the numbers adrift.
                Expanded(
                  child: Row(
                    children: [
                      Flexible(
                        child: Text(d.mount, maxLines: 1, overflow: TextOverflow.ellipsis, style: value),
                      ),
                      if (d.fs.isNotEmpty) Text('  ${d.fs}', style: muted),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Text('${formatBytes(d.total - d.used)} 남음', style: muted),
                const SizedBox(width: 8),
                Text('${percent.round()}%', style: value.copyWith(color: percent >= 90 ? p.red : null)),
              ],
            ),
            const SizedBox(height: 4),
            _MiniBar(percent),
            const SizedBox(height: 2),
            Text('${formatBytes(d.used)} / ${formatBytes(d.total)}', style: muted.copyWith(fontSize: 10.5)),
          ],
        ),
      );
    }

    Text name(String text) => Text(text, maxLines: 1, overflow: TextOverflow.ellipsis, style: muted);

    final temps = [...s.temps]..sort((a, b) => b.celsius.compareTo(a.celsius));
    final room = MediaQuery.sizeOf(context).width - 12;
    return Material(
      color: p.panel,
      elevation: 10,
      shadowColor: Colors.black54,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: p.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height - 80),
        child: SizedBox(
          width: math.min(300, room),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        server,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        [
                          if (s.host.isNotEmpty && s.host != server) s.host,
                          _osName(s.os),
                          if (s.uptime > Duration.zero) '켜진 지 ${_uptime(s.uptime)}',
                        ].join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: muted,
                      ),
                    ],
                  ),
                ),
                Divider(height: 1, color: p.border),
                const SizedBox(height: 6),
                meter(
                  'CPU',
                  s.cpu,
                  [
                    '${s.cores}코어',
                    if (s.load.isNotEmpty) '부하 ${s.load.map((l) => l.toStringAsFixed(2)).join(' ')}',
                  ].join(' · '),
                ),
                meter('메모리', s.memPercent, '${formatBytes(s.memUsed)} / ${formatBytes(s.memTotal)}'),
                if (s.swapTotal > 0)
                  meter('스왑', s.swapPercent, '${formatBytes(s.swapUsed)} / ${formatBytes(s.swapTotal)}'),
                if (s.disks.isNotEmpty) ...[heading('저장 공간'), for (final d in s.disks) disk(d)],
                if (temps.isNotEmpty) ...[
                  heading('온도'),
                  for (final t in temps.take(8))
                    line(name(t.name), '${t.celsius.toStringAsFixed(0)}°C', color: _heat(p, t.celsius)),
                ],
                heading('네트워크'),
                line(name('전체'), '↓ ${_rate(s.rxRate)}  ↑ ${_rate(s.txRate)}'),
                for (final i in s.ifaces)
                  line(
                    Row(
                      children: [
                        Container(
                          width: 6,
                          height: 6,
                          decoration: BoxDecoration(color: i.up ? p.green : p.border, shape: BoxShape.circle),
                        ),
                        const SizedBox(width: 6),
                        Flexible(child: name(i.name)),
                      ],
                    ),
                    '↓ ${_rate(i.rx)}  ↑ ${_rate(i.tx)}',
                  ),
                const SizedBox(height: 10),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
