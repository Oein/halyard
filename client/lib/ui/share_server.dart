// Pairs another device with a server this one is connected to: the
// server makes a pairing link, shown as a QR code and as text.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../app.dart';
import '../state/local_server.dart';
import '../state/server_conn.dart';
import 'desktop_chrome.dart';
import 'theme.dart';
import 'widgets.dart';

Future<void> showShareServer(BuildContext context, ServerConn conn) =>
    showPanel<void>(context, ShareServerScreen(conn: conn), width: 560, height: 720);

/// Whether a server URL only works on the computer it runs on.
bool loopbackUrl(String? url) {
  final host = Uri.tryParse(url ?? '')?.host ?? '';
  return host.isEmpty || host == 'localhost' || host.startsWith('127.') || host == '0.0.0.0' || host == '::1';
}

class ShareServerScreen extends StatefulWidget {
  const ShareServerScreen({super.key, required this.conn});
  final ServerConn conn;

  @override
  State<ShareServerScreen> createState() => _ShareServerScreenState();
}

class _ShareServerScreenState extends State<ShareServerScreen> {
  _Link? _link;
  String? _error;
  bool _busy = false;
  bool _many = false;
  bool _copied = false;
  LocalShare? _share;
  Timer? _tick;

  ServerConn get conn => widget.conn;
  bool get _local => conn.profile.local;

  @override
  void initState() {
    super.initState();
    conn.addListener(_changed);
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _link != null) setState(() {});
    });
    unawaited(_start());
  }

  @override
  void dispose() {
    conn.removeListener(_changed);
    _tick?.cancel();
    super.dispose();
  }

  Future<void> _start() async {
    if (_local) {
      final s = await LocalServer.share();
      if (!mounted) return;
      setState(() => _share = s);
      if (s == LocalShare.off) return;
    }
    await _make();
  }

  bool _shareUrlReady(String? url) {
    if (loopbackUrl(url)) return false;
    if (!_local) return true;
    final scheme = Uri.tryParse(url ?? '')?.scheme;
    return switch (_share) {
      LocalShare.network => scheme == 'http',
      LocalShare.internet => scheme == 'https',
      _ => false,
    };
  }

  /// A link made while the server was only reachable on loopback (a
  /// quick tunnel still starting) is remade once the public URL arrives.
  void _changed() {
    if (!mounted) return;
    setState(() {});
    final url = conn.info?.publicUrl;
    final waiting = _link == null && (_error?.endsWith('…') ?? false);
    final moved = _link != null && _link!.url != url;
    if (!_busy && conn.connected && _shareUrlReady(url) && (waiting || moved)) {
      if (!_local || _share != LocalShare.off) unawaited(_make());
    }
  }

  Future<void> _make() async {
    if (_busy) return;
    if (!conn.connected) {
      setState(() => _error = '서버에 연결하는 중…');
      return;
    }
    if (!_shareUrlReady(conn.info?.publicUrl)) {
      setState(() {
        _link = null;
        _error = _local ? '외부 주소를 기다리는 중…' : '이 서버는 자기 컴퓨터에서만 접속할 수 있게 설정되어 있습니다 (tunnel.mode none).';
      });
      return;
    }
    setState(() => _busy = true);
    try {
      final r = await conn.call('server.pair', {'uses': _many ? 10 : 1, 'ttlSec': _many ? 3600 : 600});
      final m = r as Map<String, dynamic>;
      if (!mounted) return;
      setState(() {
        _link = _Link(m['uri'] as String, m['url'] as String, DateTime.parse(m['expires'] as String).toLocal());
        _error = null;
      });
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _setShare(LocalShare s) async {
    if (s == _share) return;
    final app = AppScope.of(context);
    // A quick tunnel moves on every restart; borrow a rendezvous from a
    // server that has one so devices can follow it.
    final rendezvous = app.servers.map((p) => p.rendezvous).whereType<String>().where((r) => r.isNotEmpty).firstOrNull;
    setState(() {
      _busy = true;
      _link = null;
      _error = null;
    });
    try {
      await LocalServer.setShare(s, rendezvous: rendezvous);
      if (!mounted) return;
      setState(() {
        _share = s;
        _error = s == LocalShare.off ? null : '외부 주소를 기다리는 중…';
      });
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    // _changed makes a link when server.info reports the new address.
    if (mounted && s != LocalShare.off) _changed();
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final t = Theme.of(context);
    final link = _link;
    final left = link?.expires.difference(DateTime.now());
    final expired = left != null && left.isNegative;
    return Scaffold(
      appBar: PanelHeader(title: '다른 기기 연결 · ${conn.profile.label}'),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
        children: [
          Text('다른 기기에서 Halyard를 열고 서버 추가 → QR 코드 스캔을 누르거나, 아래 링크를 붙여 넣으세요.', style: t.textTheme.bodyMedium),
          if (_local) ...[
            const SizedBox(height: 16),
            SectionLabel('${LocalServer.thisComputer}에 접속하는 방법'),
            const SizedBox(height: 8),
            if (_share == null)
              const LinearProgressIndicator()
            else
              SegmentedButton<LocalShare>(
                segments: const [
                  ButtonSegment(value: LocalShare.off, label: Text('끔')),
                  ButtonSegment(value: LocalShare.network, label: Text('같은 네트워크')),
                  ButtonSegment(value: LocalShare.internet, label: Text('인터넷')),
                ],
                selected: {_share!},
                showSelectedIcon: false,
                onSelectionChanged: _busy ? null : (s) => _setShare(s.first),
              ),
            const SizedBox(height: 6),
            Text(switch (_share) {
              LocalShare.network =>
                '같은 Wi-Fi나 네트워크의 기기가 ${LocalServer.thisComputer} 주소로 바로 접속합니다. 다른 네트워크에서는 접속할 수 없고, 주소가 바뀌면 다시 페어링해야 합니다.',
              LocalShare.internet => 'cloudflared 터널로 어디서든 접속합니다. cloudflared가 설치되어 있어야 합니다.',
              _ => '지금은 ${LocalServer.thisComputer}에서만 접속할 수 있습니다. 다른 기기를 연결하려면 방법을 고르세요. Sailboat가 다시 시작되며 세션이 잠시 끊깁니다.',
            }, style: TextStyle(fontSize: 12, color: p.muted)),
          ],
          const SizedBox(height: 20),
          if (link != null && !expired) ...[
            Center(
              child: Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10)),
                child: QrImageView(data: link.uri, size: 240, backgroundColor: Colors.white),
              ),
            ),
            const SizedBox(height: 12),
            Center(
              child: Text(
                '${_many ? '1시간 동안 10대까지' : '한 대만'} · ${_left(left!)} 남음',
                style: TextStyle(fontSize: 12, color: p.muted),
              ),
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
              decoration: BoxDecoration(
                color: p.panel,
                border: Border.all(color: p.border),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(link.uri, maxLines: 2, overflow: TextOverflow.ellipsis, style: mono(context)),
                  ),
                  IconBtn(
                    icon: _copied ? Icons.check : Icons.copy,
                    tooltip: '링크 복사',
                    onPressed: () async {
                      await Clipboard.setData(ClipboardData(text: link.uri));
                      if (!mounted) return;
                      setState(() => _copied = true);
                      Timer(const Duration(seconds: 2), () {
                        if (mounted) setState(() => _copied = false);
                      });
                    },
                  ),
                ],
              ),
            ),
            const SizedBox(height: 6),
            Text('주소: ${link.url}', style: TextStyle(fontSize: 12, color: p.muted)),
          ] else if (_busy)
            const Padding(
              padding: EdgeInsets.all(24),
              child: Center(child: CircularProgressIndicator()),
            )
          else if (_error != null)
            Text(_error!, style: TextStyle(color: _error!.endsWith('…') ? p.muted : t.colorScheme.error))
          else if (expired)
            Text('링크가 만료되었습니다.', style: TextStyle(color: p.muted)),
          if (!_local || _share != LocalShare.off) ...[
            const SizedBox(height: 16),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('여러 기기에 쓰기'),
              subtitle: const Text('한 링크로 1시간 동안 10대까지 연결합니다'),
              value: _many,
              onChanged: _busy
                  ? null
                  : (v) {
                      setState(() => _many = v);
                      unawaited(_make());
                    },
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                style: TextButton.styleFrom(padding: const EdgeInsets.only(right: 8)),
                onPressed: _busy ? null : _make,
                icon: const Icon(Icons.refresh, size: 16),
                label: const Text('새 링크'),
              ),
            ),
            Text(
              '링크를 가진 사람은 이 서버의 코딩 에이전트를 쓸 수 있습니다. 믿을 수 있는 기기에만 보여 주세요.',
              style: TextStyle(fontSize: 12, color: p.muted),
            ),
          ],
        ],
      ),
    );
  }

  static String _left(Duration d) {
    if (d.inMinutes >= 1) return '${d.inMinutes}분';
    return '${d.inSeconds}초';
  }
}

class _Link {
  _Link(this.uri, this.url, this.expires);
  final String uri;
  final String url;
  final DateTime expires;
}
