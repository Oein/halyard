import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/models.dart';
import '../state/server_conn.dart';
import 'theme.dart';
import 'widgets.dart';

/// Asks how to start a session and starts it; returns the new session's id.
Future<String?> showNewSessionDialog(BuildContext context, ServerConn conn, {Project? project}) {
  return showDialog<String>(
    context: context,
    builder: (_) => _NewSessionDialog(conn: conn, project: project),
  );
}

/// The worktree name the server would derive from free text.
String slugify(String s) {
  final slug = s.toLowerCase().replaceAll(RegExp('[^a-z0-9]+'), '-').replaceAll(RegExp(r'^-+|-+$'), '');
  final cut = slug.length > 40 ? slug.substring(0, 40).replaceAll(RegExp(r'-+$'), '') : slug;
  return cut.length >= 3 ? cut : '';
}

class _NewSessionDialog extends StatefulWidget {
  const _NewSessionDialog({required this.conn, this.project});
  final ServerConn conn;
  final Project? project;

  @override
  State<_NewSessionDialog> createState() => _NewSessionDialogState();
}

class _NewSessionDialogState extends State<_NewSessionDialog> {
  late Project? _project = widget.project;
  final _prompt = TextEditingController();
  final _title = TextEditingController();
  final _model = TextEditingController();
  final _wtName = TextEditingController();
  bool _wtNameEdited = false;
  late bool _worktree = widget.project?.alwaysWorktree ?? false;
  late bool _always = widget.project?.alwaysWorktree ?? false;
  String? _mode;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    void suggest() {
      if (!_wtNameEdited) {
        _wtName.text = slugify(_title.text).isNotEmpty ? slugify(_title.text) : slugify(_prompt.text);
      }
      setState(() {});
    }

    _prompt.addListener(suggest);
    _title.addListener(suggest);
  }

  void _pickProject(Project? p) => setState(() {
    _project = p;
    _worktree = p?.alwaysWorktree ?? false;
    _always = p?.alwaysWorktree ?? false;
  });

  Future<void> _start() async {
    final pr = _project;
    if (_mode == PermissionMode.bypass) {
      final ok = await confirmAction(
        context,
        title: '권한 건너뛰기로 시작할까요?',
        body: 'Claude가 모든 도구를 묻지 않고 실행합니다. 격리된 환경에서만 쓰세요.',
        confirm: '시작',
        destructive: true,
      );
      if (!ok || !mounted) return;
    }
    setState(() => _busy = true);
    final id = await guard(context, () async {
      if (pr != null && pr.git && _always != pr.alwaysWorktree) {
        await widget.conn.updateProject(pr.id, alwaysWorktree: _always);
      }
      final s = await widget.conn.createSession(
        projectId: pr?.id,
        title: _title.text.trim(),
        prompt: _prompt.text.trim(),
        permissionMode: _mode,
        model: _model.text.trim(),
        worktree: pr != null && pr.git ? _worktree : null,
        worktreeName: _worktree ? _wtName.text.trim() : null,
      );
      return s.id;
    });
    if (!mounted) return;
    setState(() => _busy = false);
    if (id != null) Navigator.pop(context, id);
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final pr = _project;
    final home = widget.conn.info?.home;
    final wtName = _wtName.text.isEmpty ? 'session-…' : _wtName.text;
    final wtPath = pr == null ? '' : '${pr.path.replaceFirst(home ?? '\u0000', '~')}/.claude/worktrees/$wtName';
    return CallbackShortcuts(
      bindings: {SingleActivator(LogicalKeyboardKey.enter, meta: isMac, control: !isMac): _start},
      child: Dialog(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    const Text('새 세션', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: PopupMenuButton<Project?>(
                          tooltip: '위치 바꾸기',
                          onSelected: _pickProject,
                          itemBuilder: (_) => [
                            const PopupMenuItem(value: null, child: Text('임시 세션 (프로젝트 없음)')),
                            for (final x in widget.conn.projects) PopupMenuItem(value: x, child: Text(x.name)),
                          ],
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text('· ${pr?.name ?? '임시 세션'}', style: TextStyle(fontSize: 16, color: p.muted)),
                              Icon(Icons.expand_more, size: 16, color: p.muted),
                            ],
                          ),
                        ),
                      ),
                    ),
                    IconBtn(icon: Icons.close, tooltip: '닫기', onPressed: () => Navigator.pop(context)),
                  ],
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: _prompt,
                  autofocus: true,
                  minLines: 3,
                  maxLines: 8,
                  decoration: const InputDecoration(labelText: '첫 메시지', hintText: '무엇을 할까요? (비워 두면 빈 세션)'),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _title,
                  decoration: const InputDecoration(labelText: '제목 (선택)'),
                ),
                if (pr != null && pr.git) ...[
                  const SizedBox(height: 14),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: _worktree ? Color.alphaBlend(p.accent.withValues(alpha: 0.06), p.panel) : p.panel,
                      border: Border.all(color: _worktree ? p.accentLine : p.border),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Icon(Icons.call_split, size: 16, color: _worktree ? p.accent : p.muted),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Text('격리된 workspace에서 시작', style: TextStyle(fontWeight: FontWeight.w600)),
                                  Text(
                                    'Claude Code의 worktree 기능(claude -w)으로 새 브랜치를 만들어, 같은 프로젝트의 다른 세션과 파일이 섞이지 않습니다.',
                                    style: TextStyle(fontSize: 12, color: p.muted),
                                  ),
                                ],
                              ),
                            ),
                            Switch(value: _worktree, onChanged: (v) => setState(() => _worktree = v)),
                          ],
                        ),
                        if (_worktree) ...[
                          const SizedBox(height: 10),
                          TextField(
                            controller: _wtName,
                            style: mono(context, size: 12.5),
                            decoration: const InputDecoration(labelText: 'worktree 이름', hintText: '첫 메시지에서 자동으로 짓습니다'),
                            onChanged: (_) => _wtNameEdited = true,
                          ),
                          const SizedBox(height: 8),
                          _kv(context, '브랜치', 'worktree-$wtName  ← 현재 HEAD'),
                          _kv(context, '경로', wtPath),
                        ],
                        const SizedBox(height: 6),
                        CheckboxListTile(
                          value: _always,
                          onChanged: (v) => setState(() => _always = v ?? false),
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          controlAffinity: ListTileControlAffinity.leading,
                          title: const Text('이 프로젝트의 새 세션은 항상 workspace로 시작'),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 14),
                Row(
                  children: [
                    Expanded(
                      child: DropdownButtonFormField<String?>(
                        initialValue: _mode,
                        isExpanded: true,
                        style: Theme.of(context).textTheme.bodyMedium,
                        decoration: const InputDecoration(labelText: '권한'),
                        items: [
                          const DropdownMenuItem(value: null, child: Text('Claude Code 기본값')),
                          for (final m in PermissionMode.regular)
                            DropdownMenuItem(value: m, child: Text(PermissionMode.label(m))),
                          DropdownMenuItem(
                            value: PermissionMode.bypass,
                            child: Row(
                              children: [
                                Icon(Icons.shield, size: 13, color: p.red),
                                const SizedBox(width: 6),
                                Text(
                                  '${PermissionMode.label(PermissionMode.bypass)} (bypass)',
                                  style: TextStyle(color: p.red),
                                ),
                              ],
                            ),
                          ),
                        ],
                        onChanged: (v) => setState(() => _mode = v),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: TextField(
                        controller: _model,
                        decoration: const InputDecoration(labelText: '모델 (선택)', hintText: 'opus, sonnet …'),
                      ),
                    ),
                  ],
                ),
                if (_worktree && pr != null) ...[
                  const SizedBox(height: 10),
                  Text('세션을 삭제하면 worktree 폴더는 정리하고 브랜치는 남겨 둡니다.', style: TextStyle(fontSize: 12, color: p.muted)),
                ],
                const SizedBox(height: 18),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(onPressed: () => Navigator.pop(context), child: const Text('취소')),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: _busy ? null : _start,
                      child: _busy
                          ? const SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 2))
                          : Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Text('시작'),
                                const SizedBox(width: 6),
                                Kbd('$modKey⏎', color: p.onAccent),
                              ],
                            ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _kv(BuildContext context, String k, String v) {
    final p = Palette.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: Row(
        children: [
          SizedBox(
            width: 52,
            child: Text(k, style: TextStyle(fontSize: 12, color: p.muted)),
          ),
          Expanded(
            child: Text(v, maxLines: 1, overflow: TextOverflow.ellipsis, style: mono(context)),
          ),
        ],
      ),
    );
  }
}
