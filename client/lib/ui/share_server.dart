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

  /// Devices on this network connect directly too (beside the internet or
  /// the own domain).
  bool _lan = false;

  /// The address a router's port forward gives this computer, as typed, and
  /// as saved.
  final _ext = TextEditingController();
  String _extSaved = '';
  String? _extError;
  Timer? _tick;

  /// The own-domain form: open while the domain is being chosen, before it
  /// is applied.
  bool _domainForm = false;
  final _host = TextEditingController();
  final _token = TextEditingController();
  bool _hasToken = false;
  String? _service; // where the tunnel's public hostname should point
  String? _reach; // whether the domain reaches this server; null: unchecked
  bool _reached = false;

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
    _host.dispose();
    _token.dispose();
    _ext.dispose();
    super.dispose();
  }

  Future<void> _start() async {
    if (_local) {
      final s = await LocalServer.share();
      final d = await LocalServer.domain();
      final service = await LocalServer.url();
      final lan = await LocalServer.lan();
      final ext = await LocalServer.external();
      if (!mounted) return;
      setState(() {
        _share = s;
        _lan = lan;
        _ext.text = _extSaved = ext;
        _host.text = d.hostname;
        _hasToken = d.hasToken;
        _service = service;
      });
      if (s == LocalShare.domain) unawaited(_checkDomain());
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
      LocalShare.internet || LocalShare.domain => scheme == 'https',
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

  Future<void> _setShare(LocalShare s, {String? hostname, String? token}) async {
    if (s == _share && s != LocalShare.domain) return;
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
      await LocalServer.setShare(s, rendezvous: rendezvous, hostname: hostname, token: token, lan: _lan);
      final service = await LocalServer.url();
      if (!mounted) return;
      setState(() {
        _share = s;
        _service = service;
        _error = s == LocalShare.off ? null : '외부 주소를 기다리는 중…';
        if (s == LocalShare.domain) {
          _domainForm = false;
          _hasToken = true;
          _token.clear();
        }
      });
      if (s == LocalShare.domain) unawaited(_checkDomain());
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    // _changed makes a link when server.info reports the new address.
    if (mounted && s != LocalShare.off) _changed();
  }

  Future<void> _setLan(bool on) async {
    final share = _share;
    if (share == null || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      // The tunnel is not restarted by this, nor any connection dropped.
      await LocalServer.setShare(share, lan: on);
      if (mounted) setState(() => _lan = on);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (mounted) _changed();
  }

  Future<void> _setExternal() async {
    final share = _share;
    if (share == null || _busy) return;
    final text = _ext.text.trim();
    final addr = text.isEmpty ? '' : LocalServer.parseExternal(text);
    if (addr == null) {
      setState(() => _extError = 'my.example.org:7878 처럼 http:// 없이 포트까지 입력하세요.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _extError = null;
    });
    try {
      // Nor is the tunnel restarted by this, or any connection dropped.
      await LocalServer.setShare(share, external: addr);
      if (mounted) setState(() => _ext.text = _extSaved = addr);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (mounted) _changed();
  }

  Future<void> _applyDomain() async {
    final host = LocalServer.parseHostname(_host.text);
    if (host == null) {
      setState(() => _error = '도메인을 rcl.example.com 형식으로 입력하세요.');
      return;
    }
    String? token;
    if (_token.text.trim().isNotEmpty) {
      token = LocalServer.parseToken(_token.text);
      if (token == null) {
        setState(() => _error = '터널 토큰이 아닙니다. Cloudflare 대시보드에서 설치 명령을 다시 복사하세요.');
        return;
      }
    } else if (!_hasToken) {
      setState(() => _error = '터널 토큰을 붙여 넣으세요.');
      return;
    }
    _host.text = host;
    await _setShare(LocalShare.domain, hostname: host, token: token);
  }

  /// Checks that the own domain reaches this server: the usual mistake is a
  /// public hostname pointed at another port.
  Future<void> _checkDomain() async {
    final host = LocalServer.parseHostname(_host.text);
    if (host == null) return;
    setState(() {
      _reach = '$host 확인 중…';
      _reached = false;
    });
    final why = await LocalServer.probe('https://$host', conn.profile.serverId);
    if (!mounted || _share != LocalShare.domain || LocalServer.parseHostname(_host.text) != host) return;
    setState(() {
      _reached = why == null;
      _reach = why == null
          ? 'https://$host 로 이 서버에 접속됩니다.'
          : '아직 https://$host 에서 이 서버에 닿지 않습니다 ($why). '
                'Cloudflare 대시보드에서 이 호스트 이름의 Service가 ${_service ?? '이 서버 주소'}인지, Access 정책이 걸려 있지 않은지 확인하세요.';
    });
  }

  Widget _domainFields(BuildContext context) {
    final p = Palette.of(context);
    final saved = _share == LocalShare.domain && !_domainForm;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Cloudflare 대시보드 → Zero Trust → Networks → Tunnels에서 터널(Cloudflared)을 만들고, '
            'Public hostname의 Service를 아래 주소로 지정하세요. 그다음 설치 명령(cloudflared service install eyJ…)을 '
            '통째로 복사해 붙여 넣으면 됩니다.',
            style: TextStyle(fontSize: 12, color: p.muted),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Text('Service  ', style: TextStyle(fontSize: 12, color: p.muted)),
              Expanded(child: SelectableText(_service ?? '…', style: mono(context))),
              if (_service != null)
                IconBtn(
                  icon: Icons.copy,
                  tooltip: '복사',
                  onPressed: () => Clipboard.setData(ClipboardData(text: _service!)),
                ),
            ],
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _host,
            enabled: !_busy,
            onChanged: saved ? (_) => setState(() => _domainForm = true) : null,
            decoration: const InputDecoration(isDense: true, labelText: '도메인', hintText: 'rcl.example.com'),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _token,
            enabled: !_busy,
            obscureText: true,
            onChanged: (_) => setState(() => _domainForm = true),
            onSubmitted: (_) => _applyDomain(),
            decoration: InputDecoration(
              isDense: true,
              labelText: '터널 토큰',
              hintText: _hasToken ? '저장된 토큰을 씁니다. 바꾸려면 붙여 넣으세요' : 'eyJ… 또는 설치 명령 전체',
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              FilledButton(onPressed: _busy || saved ? null : _applyDomain, child: const Text('적용')),
              if (saved) ...[
                const SizedBox(width: 8),
                TextButton(onPressed: _busy ? null : _checkDomain, child: const Text('다시 확인')),
              ],
            ],
          ),
          if (saved && _reach != null) ...[
            const SizedBox(height: 6),
            Text(
              _reach!,
              style: TextStyle(
                fontSize: 12,
                color: _reached || _reach!.endsWith('…') ? p.muted : Theme.of(context).colorScheme.error,
              ),
            ),
          ],
        ],
      ),
    );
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
                  ButtonSegment(value: LocalShare.domain, label: Text('내 도메인')),
                ],
                selected: {_domainForm ? LocalShare.domain : _share!},
                showSelectedIcon: false,
                onSelectionChanged: _busy
                    ? null
                    : (s) {
                        // The domain is applied from its form, once filled in.
                        if (s.first == LocalShare.domain && _share != LocalShare.domain) {
                          setState(() {
                            _domainForm = true;
                            _error = null;
                          });
                          return;
                        }
                        setState(() => _domainForm = false);
                        unawaited(_setShare(s.first));
                      },
              ),
            const SizedBox(height: 6),
            Text(switch (_share) {
              _ when _domainForm || _share == LocalShare.domain => 'Cloudflare에 연결된 내 도메인으로 어디서든 접속합니다. 주소가 바뀌지 않고, trycloudflare.com을 막는 네트워크에서도 접속됩니다. cloudflared가 설치되어 있어야 합니다.',
              LocalShare.network =>
                '같은 Wi-Fi나 네트워크의 기기가 ${LocalServer.thisComputer} 주소로 바로 접속합니다. 다른 네트워크에서는 접속할 수 없고, 주소가 바뀌면 다시 페어링해야 합니다.',
              LocalShare.internet => 'cloudflared 임시 터널(trycloudflare.com)로 어디서든 접속합니다. 주소는 다시 시작할 때마다 바뀌고, 이 주소를 막는 네트워크도 있습니다. 그럴 땐 내 도메인을 쓰세요.',
              _ =>
                '지금은 ${LocalServer.thisComputer}에서만 접속할 수 있습니다. 다른 기기를 연결하려면 방법을 고르세요. Sailboat가 다시 시작되며 세션이 잠시 끊깁니다.',
            }, style: TextStyle(fontSize: 12, color: p.muted)),
            if (_domainForm || _share == LocalShare.domain) _domainFields(context),
            if (!_domainForm && (_share == LocalShare.internet || _share == LocalShare.domain))
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('같은 네트워크에서는 직접 연결'),
                subtitle: const Text('집이나 사무실에서는 Cloudflare를 거치지 않고 더 빠르게 연결합니다. 밖에서는 지금처럼 접속됩니다.'),
                value: _lan,
                onChanged: _busy ? null : (v) => unawaited(_setLan(v)),
              ),
            if (!_domainForm && (_share == LocalShare.internet || _share == LocalShare.domain))
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _ext,
                        enabled: !_busy,
                        onChanged: (_) => setState(() => _extError = null),
                        onSubmitted: (_) => unawaited(_setExternal()),
                        decoration: InputDecoration(
                          isDense: true,
                          labelText: '외부 직접 연결 주소 (선택)',
                          hintText: 'my.example.org:7878',
                          errorText: _extError,
                          helperText: '공유기가 이 포트를 ${LocalServer.thisComputer}로 포워딩하면 밖에서도 먼저 접속합니다.',
                          helperMaxLines: 2,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: TextButton(
                        onPressed: _busy || _ext.text.trim() == _extSaved ? null : () => unawaited(_setExternal()),
                        child: const Text('적용'),
                      ),
                    ),
                  ],
                ),
              ),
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
