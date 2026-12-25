// The app's own updates as the user meets them: a notice when there is one,
// and the settings' rows (Settings, 정보).
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app.dart';
import '../core/transfer.dart';
import '../core/models.dart';
import '../platform/os.dart';
import '../state/app_state.dart';
import '../state/local_server.dart';
import '../state/notices.dart';
import '../state/updater.dart';
import 'theme.dart';
import 'widgets.dart';

/// Downloads the update if it is not here yet, and installs it; asks first
/// where that ends the app.
Future<void> runUpdate(BuildContext context, AppState app) async {
  final updater = app.updater;
  if (!await updater.download()) {
    if (context.mounted && updater.error != null) await showError(context, updater.error!);
    return;
  }
  if (!context.mounted) return;
  if (!Os.isAndroid) {
    final local = app.serverConnections.where((c) => c.profile.local).firstOrNull;
    final working = local?.sessions.values.where((s) => s.state == SessionState.working).length ?? 0;
    final ok = await confirmAction(
      context,
      title: 'Halyard ${updater.release?.version}(으)로 업데이트할까요?',
      body: [
        '앱이 종료되고 새 버전으로 다시 열립니다.',
        if (local != null) '${LocalServer.thisComputer}의 Sailboat도 다시 시작되어, 여기서 실행 중인 세션이 멈춥니다.',
        if (working > 0) '지금 작업 중인 세션이 $working개 있습니다.',
      ].join('\n'),
      confirm: '다시 시작',
      destructive: working > 0,
    );
    if (!ok) return;
  }
  await updater.install();
  if (context.mounted && updater.error != null) await showError(context, updater.error!);
}

/// Tells of an update once it can be acted on: on a desktop when it is
/// downloaded, on a phone when there is one.
class UpdateAnnouncer extends StatefulWidget {
  const UpdateAnnouncer({super.key, required this.child});
  final Widget child;

  @override
  State<UpdateAnnouncer> createState() => _UpdateAnnouncerState();
}

class _UpdateAnnouncerState extends State<UpdateAnnouncer> {
  late final AppState _app = AppScope.read(context);
  static const _key = 'update';
  String? _told;

  @override
  void initState() {
    super.initState();
    _app.updater.addListener(_changed);
    // Found before this was here.
    WidgetsBinding.instance.addPostFrameCallback((_) => _changed());
  }

  @override
  void dispose() {
    _app.updater.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    final u = _app.updater;
    if (u.installFailure case final why?) {
      u.installFailure = null;
      showToast(context, '업데이트를 설치하지 못했습니다: $why');
    }
    final version = u.release?.version;
    if (version == null || version == _told) return;
    final ready = u.phase == UpdatePhase.ready;
    if (!ready && !(u.phase == UpdatePhase.available && !u.downloadsItself)) return;
    _told = version;
    final text = ready ? 'Halyard $version 업데이트가 준비되었습니다' : 'Halyard $version 버전이 나왔습니다';
    void run() {
      if (mounted) runUpdate(context, _app);
    }

    _app.notices.add(
      AppNotice(text, kind: NoticeKind.info, actionLabel: '업데이트', onAction: run),
      key: _key,
    );
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    if (overlay == null) return;
    late final TopToast toast;
    toast = TopToast.show(
      overlay,
      Row(
        children: [
          Expanded(child: Text(text)),
          const SizedBox(width: 8),
          TextButton(
            onPressed: () {
              toast.close();
              run();
            },
            child: const Text('업데이트'),
          ),
        ],
      ),
      stay: const Duration(seconds: 8),
    );
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// The settings' rows: where the update stands, and whether to look for
/// them.
class UpdateSettings extends StatelessWidget {
  const UpdateSettings({super.key, required this.app});
  final AppState app;

  @override
  Widget build(BuildContext context) {
    final u = app.updater;
    return ListenableBuilder(
      listenable: u,
      builder: (context, _) {
        final p = Palette.of(context);
        final version = u.release?.version;
        final busy = u.phase == UpdatePhase.checking || u.phase == UpdatePhase.installing;
        final title = switch (u.phase) {
          UpdatePhase.checking => '업데이트를 확인하는 중…',
          UpdatePhase.available => '$version 버전이 있습니다',
          UpdatePhase.downloading => '$version 내려받는 중',
          UpdatePhase.ready => '$version 업데이트가 준비되었습니다',
          UpdatePhase.installing => '$version 설치하는 중…',
          UpdatePhase.none => u.checkedAt == null ? '업데이트를 확인하지 않았습니다' : '최신 버전입니다',
        };
        final error = u.error;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ListTile(
              title: Text(title),
              subtitle: u.phase == UpdatePhase.downloading
                  ? ValueListenableBuilder(
                      valueListenable: u.progress,
                      builder: (context, at, _) => Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const SizedBox(height: 6),
                          LinearProgressIndicator(value: at?.fraction),
                          const SizedBox(height: 4),
                          TransferFigures(at),
                        ],
                      ),
                    )
                  : error != null
                  ? Text(error, style: TextStyle(color: p.red))
                  : version != null
                  ? Text(formatSize(u.release!.size))
                  : null,
              trailing: u.phase == UpdatePhase.downloading
                  ? null
                  : version == null
                  ? TextButton(onPressed: busy ? null : u.check, child: const Text('확인'))
                  : FilledButton(onPressed: busy ? null : () => runUpdate(context, app), child: const Text('업데이트')),
            ),
            if (version != null)
              ListTile(
                title: const Text('바뀐 점 보기'),
                trailing: Icon(Icons.open_in_new, size: 16, color: p.muted),
                onTap: () => launchUrl(Uri.parse(u.release!.page), mode: LaunchMode.externalApplication),
              ),
            SwitchListTile(
              title: const Text('자동 업데이트'),
              subtitle: Text(
                u.downloadsItself
                    ? '새 버전을 GitHub에서 확인해 미리 내려받습니다. 설치는 업데이트를 누를 때 합니다.'
                    : '새 버전을 GitHub에서 확인해 알려 줍니다. 내려받기와 설치는 업데이트를 누를 때 합니다.',
              ),
              value: u.auto,
              onChanged: app.setAutoUpdate,
            ),
          ],
        );
      },
    );
  }
}
