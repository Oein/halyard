import 'package:flutter/material.dart';

import '../core/models.dart';
import '../state/server_conn.dart';
import 'theme.dart';
import 'widgets.dart';

/// Gives [project] its Sailfile, the development environment its sessions
/// run in under the server's Docker mode: one of the server's templates,
/// as it is or edited, or one written here. True once it is saved.
Future<bool> showSailfileDialog(BuildContext context, ServerConn conn, Project project) async {
  final saved = await showAppDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _SailfileDialog(conn: conn, project: project),
  );
  return saved ?? false;
}

class _SailfileDialog extends StatefulWidget {
  const _SailfileDialog({required this.conn, required this.project});
  final ServerConn conn;
  final Project project;

  @override
  State<_SailfileDialog> createState() => _SailfileDialogState();
}

class _SailfileDialogState extends State<_SailfileDialog> {
  /// What "직접 작성" starts from.
  static const _blank =
      '# 이 프로젝트의 개발 환경 (Dockerfile 문법)\nFROM debian:stable\n\nRUN apt-get update \\\n'
      ' && apt-get install -y --no-install-recommends ca-certificates curl git \\\n'
      ' && rm -rf /var/lib/apt/lists/*\n';

  final _text = TextEditingController();
  List<SailTemplate>? _templates;
  String? _error;

  /// The template the text came from; null: written by hand.
  String? _picked;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final templates = await widget.conn.sailTemplates();
      if (!mounted) return;
      setState(() {
        _templates = templates;
        if (templates.isNotEmpty) _pick(templates.first);
      });
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  void _pick(SailTemplate? t) {
    _picked = t?.id;
    _text.text = t?.content ?? _blank;
  }

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.conn.putSailfile(widget.project.id, _text.text);
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = e.toString();
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final templates = _templates;
    final size = MediaQuery.sizeOf(context);
    final picked = templates?.where((t) => t.id == _picked).firstOrNull;
    return AlertDialog(
      titlePadding: dialogTitlePadding(context),
      contentPadding: dialogContentPadding(context),
      title: const DialogTitle('Sailfile 만들기'),
      content: SizedBox(
        width: 720,
        height: (size.height - 260).clamp(260.0, 520.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Docker 모드에서는 세션이 프로젝트의 Sailfile로 만든 컨테이너에서 실행됩니다. '
              '${widget.project.name}에는 아직 Sailfile이 없습니다. 템플릿을 고르거나 직접 작성해 주세요. '
              '프로젝트 폴더에 Sailfile로 저장하며, 나중에 파일을 고치면 다음에 세션을 시작할 때 반영됩니다.',
              style: TextStyle(fontSize: 12.5, color: p.muted, height: 1.45),
            ),
            const SizedBox(height: 12),
            if (templates == null && _error == null)
              const Padding(padding: EdgeInsets.all(8), child: LinearProgressIndicator())
            else
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final t in templates ?? const <SailTemplate>[])
                    ChoiceChip(
                      label: Text(t.name),
                      selected: _picked == t.id,
                      onSelected: _saving ? null : (_) => setState(() => _pick(t)),
                    ),
                  ChoiceChip(
                    label: const Text('직접 작성'),
                    selected: _picked == null,
                    onSelected: _saving ? null : (_) => setState(() => _pick(null)),
                  ),
                ],
              ),
            const SizedBox(height: 8),
            Text(
              picked?.description ?? 'Dockerfile 문법으로 직접 작성합니다. FROM 줄이 있어야 합니다.',
              style: TextStyle(fontSize: 12, color: p.muted),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: TextField(
                controller: _text,
                enabled: !_saving,
                maxLines: null,
                expands: true,
                textAlignVertical: TextAlignVertical.top,
                keyboardType: TextInputType.multiline,
                autocorrect: false,
                enableSuggestions: false,
                style: mono(context, size: 12),
                decoration: const InputDecoration(
                  border: OutlineInputBorder(),
                  contentPadding: EdgeInsets.all(10),
                  isDense: true,
                ),
              ),
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(_error!, style: TextStyle(fontSize: 12, color: p.red)),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: _saving ? null : () => Navigator.pop(context, false), child: const Text('취소')),
        FilledButton.icon(
          onPressed: _saving ? null : _save,
          icon: _saving ? const Spinner(size: 16) : const Icon(Icons.save_outlined, size: 16),
          label: const Text('저장하고 세션 만들기'),
        ),
      ],
    );
  }
}
