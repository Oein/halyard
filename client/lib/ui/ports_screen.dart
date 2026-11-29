// Ports listening on the server, forwarded here to preview in the app or
// open in a browser.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../core/models.dart';
import '../state/port_forward.dart';
import '../state/server_conn.dart';
import 'desktop_chrome.dart';
import 'theme.dart';
import 'widgets.dart';

/// Whether this platform can show a page inside the app.
bool get canPreviewInApp => Platform.isMacOS || Platform.isIOS || Platform.isAndroid;

/// rcld's own ports, not worth listing.
const _ours = {'rcld', 'cloudflared'};

void showPorts(BuildContext context, ServerConn conn, {String? cwd}) =>
    showPanel<void>(context, PortsScreen(conn: conn, cwd: cwd), width: 640, height: 600);

/// Opens [port] on the server (and [path]) in the app, or in the browser
/// where the app cannot show pages.
Future<void> previewPort(
  BuildContext context,
  ServerConn conn,
  int port, {
  String path = '/',
  bool external = false,
}) async {
  final uri = await conn.portUrl(port, path: path);
  if (!context.mounted) return;
  await openPage(context, uri, port: port, external: external);
}

/// Opens [uri]: in a tab beside the focused one where the app has tabs,
/// as a page over the app elsewhere, in the browser when [external] or
/// where the app cannot show pages. [port] names the server's port it is.
Future<void> openPage(BuildContext context, Uri uri, {int? port, bool external = false}) async {
  if (external || !canPreviewInApp) {
    await launchUrl(uri, mode: LaunchMode.externalApplication);
    return;
  }
  final page = BrowserPage(initial: uri, port: port);
  if (WindowScope.of(context) case final w?) {
    w.openPage(page);
    return;
  }
  await Navigator.of(context).push(MaterialPageRoute(builder: (_) => BrowserView(page: page)));
}

/// Where the app opens pages and shells as tabs of its panes, as windows:
/// the desktop's split layout. Absent on a phone.
class WindowScope extends InheritedWidget {
  const WindowScope({super.key, required this.openPage, required this.openShell, required super.child});

  /// Shows [page] in a tab of the pane beside the focused one.
  final void Function(BrowserPage page) openPage;

  /// Shows the terminal of [shell] as a tab.
  final void Function(ShellInfo shell, {String? title}) openShell;

  static WindowScope? of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<WindowScope>();

  @override
  bool updateShouldNotify(WindowScope old) => false;
}

/// The server a session view shows, so links to localhost in it open
/// through that server.
class PortScope extends InheritedWidget {
  const PortScope({super.key, required this.conn, required super.child});
  final ServerConn conn;

  static ServerConn? of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<PortScope>()?.conn;

  @override
  bool updateShouldNotify(PortScope old) => old.conn != conn;
}

/// A link Claude wrote to a server on its own machine (localhost:3000),
/// as the port and path to open; null for any other link.
(int, String)? localLink(Uri uri) {
  if (uri.scheme != 'http' && uri.scheme != 'https') return null;
  if (!const {'localhost', '127.0.0.1', '0.0.0.0', '[::1]', '::1'}.contains(uri.host)) return null;
  final path = uri.path.isEmpty ? '/' : uri.path;
  return (uri.hasPort ? uri.port : 80, uri.hasQuery ? '$path?${uri.query}' : path);
}

class PortsScreen extends StatefulWidget {
  const PortsScreen({super.key, required this.conn, this.cwd});
  final ServerConn conn;

  /// The session's folder: ports opened from there come first.
  final String? cwd;

  @override
  State<PortsScreen> createState() => _PortsScreenState();
}

class _PortsScreenState extends State<PortsScreen> {
  List<ListeningPort>? _ports;
  Object? _error;
  Timer? _poll;
  final _manual = TextEditingController();

  @override
  void initState() {
    super.initState();
    _load();
    _poll = Timer.periodic(const Duration(seconds: 3), (_) => _load());
  }

  @override
  void dispose() {
    _poll?.cancel();
    _manual.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final ps = await widget.conn.listPorts();
      if (mounted) {
        setState(() {
          _ports = ps;
          _error = null;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  bool _mine(ListeningPort p) {
    final c = widget.cwd, d = p.cwd;
    return c != null && d != null && (d == c || d.startsWith('$c/'));
  }

  void _open(int port, {bool external = false}) =>
      guard(context, () => previewPort(context, widget.conn, port, external: external));

  void _openManual() {
    final port = int.tryParse(_manual.text.trim());
    if (port == null || port <= 0 || port > 65535) {
      showToast(context, '1–65535 사이의 포트 번호를 입력하세요');
      return;
    }
    _open(port);
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final all = (_ports ?? const <ListeningPort>[]).where((x) => !_ours.contains(x.process)).toList()
      ..sort((a, b) => (_mine(a) == _mine(b)) ? a.port.compareTo(b.port) : (_mine(a) ? -1 : 1));
    return Scaffold(
      appBar: PanelHeader(
        title: '포트',
        actions: [IconBtn(icon: Icons.refresh, tooltip: '새로 고침', onPressed: _load)],
      ),
      body: ListenableBuilder(
        listenable: widget.conn.ports,
        builder: (context, _) => ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
          children: [
            Text(
              widget.conn.profile.local
                  ? '이 Mac에서 열린 서버를 엽니다.'
                  : '서버에서 열린 포트를 이 기기로 가져와 엽니다. 연결은 앱과 서버 사이의 암호화된 연결을 그대로 씁니다.',
              style: TextStyle(fontSize: 12, color: p.muted),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _manual,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(isDense: true, hintText: '포트 번호 (예: 3000)'),
                    onSubmitted: (_) => _openManual(),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton(onPressed: _openManual, child: const Text('열기')),
              ],
            ),
            const SizedBox(height: 18),
            SectionLabel('열려 있는 포트 · ${all.length}'),
            const SizedBox(height: 6),
            if (_ports == null && _error == null) const Center(child: CircularProgressIndicator()),
            if (_error != null && _ports == null)
              Text('포트를 불러오지 못했습니다: $_error', style: TextStyle(fontSize: 12, color: p.red)),
            if (_ports != null && all.isEmpty) Text('열려 있는 포트가 없습니다', style: TextStyle(fontSize: 12, color: p.muted)),
            for (final x in all)
              _PortRow(
                port: x,
                mine: _mine(x),
                forward: widget.conn.ports.forwards[x.port],
                home: widget.conn.info?.home,
                onOpen: () => _open(x.port),
                onExternal: () => _open(x.port, external: true),
                onStop: () => widget.conn.ports.stop(x.port),
              ),
            // Forwards whose server has gone away.
            for (final f in widget.conn.ports.forwards.values)
              if (!all.any((x) => x.port == f.remote))
                _PortRow(
                  port: ListeningPort(port: f.remote),
                  mine: false,
                  forward: f,
                  home: widget.conn.info?.home,
                  onOpen: () => _open(f.remote),
                  onExternal: () => _open(f.remote, external: true),
                  onStop: () => widget.conn.ports.stop(f.remote),
                ),
          ],
        ),
      ),
    );
  }
}

class _PortRow extends StatelessWidget {
  const _PortRow({
    required this.port,
    required this.mine,
    required this.forward,
    required this.home,
    required this.onOpen,
    required this.onExternal,
    required this.onStop,
  });
  final ListeningPort port;
  final bool mine;
  final Forward? forward;
  final String? home;
  final VoidCallback onOpen, onExternal, onStop;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final f = forward;
    final cwd = port.cwd == null ? null : (home != null ? port.cwd!.replaceFirst(home!, '~') : port.cwd!);
    final what = [?port.process, ?cwd].join(' · ');
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 3),
      padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
      decoration: BoxDecoration(
        color: mine ? p.accentSoft : p.panel2,
        border: Border.all(color: mine ? p.accentLine : p.border),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        children: [
          SizedBox(
            width: 64,
            child: Text('${port.port}', style: mono(context).copyWith(fontSize: 15, fontWeight: FontWeight.w600)),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Tooltip(
                  message: port.command ?? '',
                  child: Text(
                    what.isEmpty ? (f != null ? '서버가 닫혔습니다' : '') : what,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: p.text),
                  ),
                ),
                if (f != null)
                  Text(
                    '이 기기 localhost:${f.local}${f.connections > 0 ? ' · 연결 ${f.connections}' : ''}',
                    style: mono(context, color: p.green).copyWith(fontSize: 11),
                  ),
              ],
            ),
          ),
          if (canPreviewInApp) IconBtn(icon: Icons.visibility_outlined, tooltip: '앱에서 미리보기', onPressed: onOpen),
          IconBtn(icon: Icons.open_in_new, tooltip: '브라우저에서 열기', onPressed: onExternal),
          if (f != null) IconBtn(icon: Icons.link_off, tooltip: '포워딩 끄기', onPressed: onStop),
        ],
      ),
    );
  }
}

/// A forwarded page inside the app.
/// A page in the app: one of the server's ports (through the connection)
/// or a site on the web. It keeps its controller, so a tab showing it
/// again finds the page as it was.
class BrowserPage extends ChangeNotifier {
  BrowserPage({required Uri initial, this.port}) : url = initial {
    controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageStarted: (u) {
            url = Uri.tryParse(u) ?? url;
            error = null;
            notifyListeners();
          },
          onPageFinished: (_) async {
            final t = await controller.getTitle();
            if (t != null && t.isNotEmpty && t != title) {
              title = t;
              notifyListeners();
            }
          },
          onProgress: (v) {
            progress = v;
            notifyListeners();
          },
          onUrlChange: (c) {
            url = Uri.tryParse(c.url ?? '') ?? url;
            notifyListeners();
          },
          onWebResourceError: (e) {
            if (e.isForMainFrame ?? true) {
              error = e.description;
              notifyListeners();
            }
          },
        ),
      )
      ..loadRequest(initial);
  }

  /// The server's port it shows, null for a site on the web.
  final int? port;
  late final WebViewController controller;
  Uri url;
  String? title;
  int progress = 100;
  String? error;

  /// The address as the user knows it: localhost:port for the server's.
  String get shown => port == null ? url.toString() : url.replace(host: 'localhost', port: port).toString();

  /// For a tab: the page's title, else its host.
  String get label => title ?? (port == null ? url.host : 'localhost:$port');
}

/// A [BrowserPage] with its toolbar: back, forward, reload, the address,
/// copying it, and opening it in the browser.
class BrowserView extends StatelessWidget {
  const BrowserView({super.key, required this.page, this.onClose});
  final BrowserPage page;

  /// In a tab: closes it (a page pushed over the app has its own back).
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return ListenableBuilder(
      listenable: page,
      builder: (context, _) => Scaffold(
        appBar: AppBar(
          toolbarHeight: 44,
          titleSpacing: 0,
          automaticallyImplyLeading: onClose == null,
          title: Row(
            children: [
              IconBtn(icon: Icons.arrow_back, tooltip: '뒤로', onPressed: () => page.controller.goBack()),
              IconBtn(icon: Icons.arrow_forward, tooltip: '앞으로', onPressed: () => page.controller.goForward()),
              IconBtn(icon: Icons.refresh, tooltip: '새로 고침', onPressed: () => page.controller.reload()),
              const SizedBox(width: 8),
              Expanded(
                child: Tooltip(
                  message: page.port == null ? page.shown : '서버의 ${page.shown}',
                  child: Text(page.shown, maxLines: 1, overflow: TextOverflow.ellipsis, style: mono(context)),
                ),
              ),
            ],
          ),
          actions: [
            IconBtn(
              icon: Icons.copy,
              tooltip: '주소 복사',
              onPressed: () {
                Clipboard.setData(ClipboardData(text: page.shown));
                showToast(context, '주소를 복사했습니다');
              },
            ),
            IconBtn(
              icon: Icons.open_in_new,
              tooltip: '브라우저에서 열기',
              onPressed: () => launchUrl(page.url, mode: LaunchMode.externalApplication),
            ),
            const SizedBox(width: 6),
          ],
          bottom: page.progress < 100
              ? PreferredSize(
                  preferredSize: const Size.fromHeight(2),
                  child: LinearProgressIndicator(value: page.progress / 100, minHeight: 2),
                )
              : null,
        ),
        body: page.error != null
            ? EmptyState(
                icon: Icons.cloud_off_outlined,
                title: '페이지를 열지 못했습니다',
                body: page.port == null ? page.error : '서버의 포트 ${page.port}에서 응답이 없습니다.\n${page.error}',
                action: OutlinedButton(onPressed: () => page.controller.reload(), child: const Text('다시 시도')),
              )
            : WebViewWidget(controller: page.controller),
        backgroundColor: p.bg,
      ),
    );
  }
}

/// The ports Claude shared in a session, over its input: each opens in
/// the app (long press or right click: in the browser).
class SharedPortsBar extends StatelessWidget {
  const SharedPortsBar({super.key, required this.conn, required this.ports});
  final ServerConn conn;
  final List<SharedPort> ports;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          for (final sp in ports)
            Tooltip(
              message: 'Claude가 공유한 포트 · 누르면 열립니다 (길게 누르면 브라우저로)',
              child: Material(
                color: p.accentSoft,
                borderRadius: BorderRadius.circular(16),
                child: InkWell(
                  borderRadius: BorderRadius.circular(16),
                  onTap: () => guard(context, () => previewPort(context, conn, sp.port, path: sp.path)),
                  onLongPress: () =>
                      guard(context, () => previewPort(context, conn, sp.port, path: sp.path, external: true)),
                  onSecondaryTap: () =>
                      guard(context, () => previewPort(context, conn, sp.port, path: sp.path, external: true)),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.public, size: 14, color: p.accent),
                        const SizedBox(width: 6),
                        Text(
                          sp.label.isEmpty ? ':${sp.port}' : '${sp.label} · :${sp.port}',
                          style: TextStyle(fontSize: 12, color: p.accent, fontWeight: FontWeight.w500),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
