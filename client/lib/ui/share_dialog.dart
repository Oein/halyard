// Shares one session or one project with other people: a link that opens
// in a browser, and one that opens in the app (also as a QR code). Guests
// reach only what was shared.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../core/models.dart';
import '../state/server_conn.dart';
import 'desktop_chrome.dart';
import 'share_server.dart' show loopbackUrl;
import 'theme.dart';
import 'widgets.dart';

/// Opens the sharing panel of a session, or of a project ([project]).
Future<void> showShareDialog(
  BuildContext context,
  ServerConn conn, {
  required String targetId,
  required bool project,
  required String title,
}) => showPanel<void>(
  context,
  ShareDialog(conn: conn, targetId: targetId, project: project, title: title),
  width: 560,
  height: 720,
);

class ShareDialog extends StatefulWidget {
  const ShareDialog({super.key, required this.conn, required this.targetId, required this.project, required this.title});
  final ServerConn conn;
  final String targetId;
  final bool project;
  final String title;

  @override
  State<ShareDialog> createState() => _ShareDialogState();
}

class _ShareDialogState extends State<ShareDialog> {
  ShareRole _role = ShareRole.view;
  bool _busy = false;
  String? _copied;
  Timer? _copiedTimer;

  ServerConn get conn => widget.conn;

  ShareInfo? get _share => conn.sharesOf(widget.targetId).where((s) => s.role == _role).firstOrNull;

  @override
  void initState() {
    super.initState();
    conn.addListener(_changed);
    // Open on the role already shared, the wider one first.
    final have = conn.sharesOf(widget.targetId);
    for (final s in have) {
      if (s.role.index > _role.index) _role = s.role;
    }
  }

  @override
  void dispose() {
    conn.removeListener(_changed);
    _copiedTimer?.cancel();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    await guard(context, action);
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _create() => _run(() => conn.share(widget.targetId, project: widget.project, role: _role));

  Future<void> _end(ShareInfo share) async {
    final ok = await confirmAction(
      context,
      title: '이 공유를 끝낼까요?',
      body: '링크가 더는 열리지 않고, 이 링크로 들어온 사람은 바로 연결이 끊깁니다.',
      confirm: '공유 끝내기',
      destructive: true,
    );
    if (ok && mounted) await _run(() => conn.unshare(share));
  }

  Future<void> _copy(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    setState(() => _copied = text);
    _copiedTimer?.cancel();
    _copiedTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = null);
    });
  }

  Widget _link(BuildContext context, String label, String hint, String link) {
    final p = Palette.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionLabel(label),
          const SizedBox(height: 6),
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
                  child: Text(link, maxLines: 2, overflow: TextOverflow.ellipsis, style: mono(context)),
                ),
                IconBtn(
                  icon: _copied == link ? Icons.check : Icons.copy,
                  tooltip: '링크 복사',
                  onPressed: () => _copy(link),
                ),
              ],
            ),
          ),
          const SizedBox(height: 4),
          Text(hint, style: TextStyle(fontSize: 12, color: p.muted)),
        ],
      ),
    );
  }

  List<Widget> _shared(BuildContext context, ShareInfo share) {
    final p = Palette.of(context);
    final web = share.webUrl, app = share.appUri;
    if (web == null || app == null || loopbackUrl(conn.info?.publicUrl)) {
      return [
        const SizedBox(height: 16),
        Text(
          '이 서버에는 아직 밖에서 접속할 주소가 없어 링크를 만들 수 없습니다. 서버 메뉴의 "다른 기기 연결"에서 접속 방법을 켜면 여기에 링크가 나타납니다.',
          style: TextStyle(color: p.muted),
        ),
        const SizedBox(height: 12),
        _endButton(share),
      ];
    }
    return [
      const SizedBox(height: 6),
      Text(
        [
          if (share.online > 0) '지금 ${share.online}명 접속 중' else '지금 접속한 사람 없음',
          if (share.devices > 0) '앱 ${share.devices}대 참여',
        ].join(' · '),
        style: TextStyle(fontSize: 12, color: share.online > 0 ? p.green : p.muted),
      ),
      _link(context, '웹으로 열기', '브라우저에서 같은 앱이 바로 열립니다. 설치할 것이 없습니다.', web),
      _link(context, 'Halyard 앱으로 열기', '앱의 서버 추가에 붙여 넣거나 아래 QR 코드를 스캔합니다.', app),
      const SizedBox(height: 14),
      Center(
        child: Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10)),
          child: QrImageView(data: app, size: 200, backgroundColor: Colors.white),
        ),
      ),
      const SizedBox(height: 14),
      if (web.contains('.trycloudflare.com'))
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Text(
            '임시 터널 주소는 서버가 다시 시작되면 바뀝니다. 그때는 여기서 웹 링크를 다시 복사해 보내야 합니다(앱은 따라옵니다).',
            style: TextStyle(fontSize: 12, color: p.muted),
          ),
        ),
      Text(
        '링크를 가진 사람은 누구나 들어올 수 있습니다. 필요 없어지면 공유를 끝내세요. 웹에서는 앱 자체를 이 서버 주소에서 내려받으므로, 터널을 거친다면 터널 사업자를 믿어야 합니다.',
        style: TextStyle(fontSize: 12, color: p.muted),
      ),
      const SizedBox(height: 12),
      _endButton(share),
    ];
  }

  Widget _endButton(ShareInfo share) => Align(
    alignment: Alignment.centerLeft,
    child: OutlinedButton.icon(
      onPressed: _busy ? null : () => _end(share),
      icon: _busy ? const Spinner(size: 16) : const Icon(Icons.link_off, size: 16),
      label: const Text('공유 끝내기'),
      style: OutlinedButton.styleFrom(foregroundColor: Palette.of(context).red),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final t = Theme.of(context);
    final share = _share;
    final what = widget.project ? '프로젝트' : '세션';
    final shared = {for (final s in conn.sharesOf(widget.targetId)) s.role};
    Widget segment(ShareRole r, String label) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(label),
        if (shared.contains(r)) ...[const SizedBox(width: 6), Icon(Icons.link, size: 14, color: p.green)],
      ],
    );
    return Scaffold(
      appBar: PanelHeader(title: '$what 공유 · ${widget.title}'),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
        children: [
          Text(
            widget.project
                ? '이 프로젝트의 세션만 다른 사람에게 보여 줍니다. 서버의 다른 프로젝트와 세션, 파일, 터미널은 보이지 않습니다.'
                : '이 세션 하나만 다른 사람에게 보여 줍니다. 서버의 다른 세션과 프로젝트, 파일, 터미널은 보이지 않습니다.',
            style: t.textTheme.bodyMedium,
          ),
          const SizedBox(height: 16),
          SegmentedButton<ShareRole>(
            segments: [
              ButtonSegment(value: ShareRole.view, label: segment(ShareRole.view, '보기 전용')),
              ButtonSegment(value: ShareRole.chat, label: segment(ShareRole.chat, '승인 불가')),
              ButtonSegment(value: ShareRole.full, label: segment(ShareRole.full, '전체 권한')),
            ],
            selected: {_role},
            showSelectedIcon: false,
            onSelectionChanged: _busy ? null : (s) => setState(() => _role = s.first),
          ),
          const SizedBox(height: 8),
          Text(
            switch (_role) {
              ShareRole.view => '대화를 실시간으로 읽기만 합니다. 메시지를 보내거나 요청에 답할 수 없습니다.',
              ShareRole.chat =>
                '메시지를 보내고 에이전트의 질문에 답할 수 있지만, 권한 요청은 승인하지 못합니다. '
                    '터미널, ! 셸 명령, 권한 모드 변경도 막혀 있습니다.'
                    '${widget.project ? ' 이 프로젝트에 새 세션은 만들 수 있습니다(매번 묻기·계획 모드로만).' : ''}',
              ShareRole.full =>
                '권한 요청 승인, ! 셸 명령, 세션의 터미널, 권한 모드와 모델 변경까지 이 세션에서 할 수 있는 것을 모두 합니다.'
                    '${widget.project ? ' 이 프로젝트에 새 세션도 만듭니다.' : ''}',
            },
            style: TextStyle(fontSize: 12, color: p.muted),
          ),
          if (_role != ShareRole.view)
            Container(
              margin: const EdgeInsets.only(top: 10),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: p.amberSoft,
                border: Border.all(color: p.amberLine),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                _role == ShareRole.full
                    ? '전체 권한은 이 서버에서 명령을 실행할 수 있는 것과 같습니다. 믿는 사람에게만 주세요. '
                          '(서버의 다른 세션과 프로젝트, 파일 탐색, 별도 셸은 여전히 보이지 않습니다.)'
                    : '에이전트가 하려는 일은 전체 권한이 있는 사람이 승인해야 실행됩니다. 다만 세션이 편집 자동 허용·자동·권한 건너뛰기 모드이거나 '
                          '"항상 허용"해 둔 명령은 승인 없이 실행되니, 맡기기 전에 권한 모드를 확인하세요.',
                style: TextStyle(fontSize: 12, color: p.amber),
              ),
            ),
          if (share == null) ...[
            const SizedBox(height: 20),
            Align(
              alignment: Alignment.centerLeft,
              child: FilledButton.icon(
                onPressed: _busy || !conn.connected ? null : _create,
                icon: _busy ? const Spinner(size: 16) : const Icon(Icons.link, size: 16),
                label: Text(switch (_role) {
                  ShareRole.view => '보기 전용 링크 만들기',
                  ShareRole.chat => '승인 불가 링크 만들기',
                  ShareRole.full => '전체 권한 링크 만들기',
                }),
              ),
            ),
            if (!conn.connected)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text('서버에 연결되면 공유할 수 있습니다.', style: TextStyle(fontSize: 12, color: p.muted)),
              ),
          ] else
            ..._shared(context, share),
        ],
      ),
    );
  }
}
