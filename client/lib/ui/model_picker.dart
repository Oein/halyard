import 'package:flutter/material.dart';

import '../core/models.dart';
import 'choice_dialog.dart';
import 'theme.dart';

/// The model ids as the CLI writes them, without a context suffix ("[1m]").
String _bare(String id) => id.replaceFirst(RegExp(r'\[[^\]]*\]$'), '').trim();

/// The index in [choices] of the one row that is the model [current] now:
/// the choice with that id, else the one whose full model is it (an alias
/// stands for a full id: "opus" for claude-opus-5-5). "default" resolves to
/// the same model as an alias that is listed too, which then wins.
int currentModelIndex(List<ModelChoice> choices, String current) {
  final now = _bare(current);
  if (now.isEmpty) return choices.indexWhere((c) => c.id == 'default');
  // As it is written first: "sonnet[1m]" may be listed beside "sonnet".
  for (final same in <bool Function(ModelChoice)>[
    (c) => c.id == current,
    (c) => c.id != 'default' && c.resolvedModel == current,
    (c) => _bare(c.id) == now,
  ]) {
    final i = choices.indexWhere(same);
    if (i >= 0) return i;
  }
  final byFull = [
    for (var i = 0; i < choices.length; i++)
      if (choices[i].resolvedModel != null && _bare(choices[i].resolvedModel!) == now) i,
  ];
  if (byFull.isEmpty) {
    // A list without full ids (the app's own): "opus" is in claude-opus-5-5.
    return choices.indexWhere((c) => c.id != 'default' && !c.id.contains('-') && now.contains(c.id));
  }
  return byFull.firstWhere((i) => choices[i].id != 'default', orElse: () => byFull.first);
}

/// Picks a model. Pops the model's id; '' asks for one typed in.
/// [load] fetches the list (null: [initial] is all there is); until it
/// arrives, [initial] (the lists known) is shown and usable.
class ModelPickerDialog extends StatefulWidget {
  const ModelPickerDialog({
    super.key,
    required this.current,
    required this.initial,
    this.load,
    this.allowManual = true,
    this.emptyNote,
  });

  final String current;
  final List<ModelChoice> initial;
  final Future<List<ModelChoice>> Function()? load;
  final bool allowManual;

  /// Shown when there is no choice at all.
  final String? emptyNote;

  @override
  State<ModelPickerDialog> createState() => _ModelPickerDialogState();
}

class _ModelPickerDialogState extends State<ModelPickerDialog> {
  late List<ModelChoice> _choices = widget.initial;
  bool _loading = false;
  Object? _error;
  bool? _showOlder;
  int _attempt = 0;

  @override
  void initState() {
    super.initState();
    if (widget.load != null) _fetch();
  }

  Future<void> _fetch() async {
    final attempt = ++_attempt;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await widget.load!();
      if (!mounted || attempt != _attempt) return;
      setState(() {
        _loading = false;
        if (list.isNotEmpty) _choices = list;
      });
    } catch (e) {
      if (!mounted || attempt != _attempt) return;
      setState(() {
        _loading = false;
        _error = e;
      });
    }
  }

  Widget _notice(BuildContext context) {
    final p = Palette.of(context);
    final theme = Theme.of(context);
    if (_loading) {
      return Semantics(
        liveRegion: true,
        child: Row(
          children: [
            const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
            const SizedBox(width: 10),
            Expanded(child: Text('모델 목록을 불러오는 중…', style: theme.textTheme.bodySmall?.copyWith(color: p.muted))),
          ],
        ),
      );
    }
    return Semantics(
      liveRegion: true,
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
        decoration: BoxDecoration(
          color: p.amberSoft,
          border: Border.all(color: p.amberLine),
          borderRadius: rowRadius,
        ),
        child: Row(
          children: [
            Icon(Icons.info_outline, size: 18, color: p.amber),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '모델 목록을 불러오지 못했습니다. 기본 목록을 보여 줍니다.',
                style: theme.textTheme.bodySmall,
              ),
            ),
            TextButton(
              onPressed: _fetch,
              style: TextButton.styleFrom(minimumSize: const Size(48, 40)),
              child: const Text('다시 시도'),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final main = [for (final c in _choices) if (!c.overflow) c];
    final older = [for (final c in _choices) if (c.overflow) c];
    final at = currentModelIndex(_choices, widget.current);
    final currentChoice = at < 0 ? null : _choices[at];
    final showOlder = _showOlder ?? (currentChoice?.overflow ?? false);
    // A list that is all older models has nothing to fold them under.
    final fold = main.isNotEmpty && older.isNotEmpty;
    final focusAt = currentChoice != null && (!currentChoice.overflow || showOlder || !fold)
        ? currentChoice
        : (main.isNotEmpty ? main.first : null);

    Widget row(ModelChoice c) => ChoiceRow(
      key: ValueKey('model:${c.id}'),
      title: c.name,
      subtitle: c.description,
      current: identical(c, currentChoice),
      autofocus: identical(c, focusAt),
      onTap: () => Navigator.pop(context, c.id),
    );

    // The current model is not among the choices (an id typed in).
    final unlisted = currentChoice == null && widget.current.isNotEmpty;
    return ChoiceDialog(
      title: '모델 변경',
      minBodyHeight: widget.load != null ? 200 : 0,
      header: _loading || _error != null ? _notice(context) : null,
      footer: [
        if (widget.allowManual)
          ChoiceRow(
            key: const ValueKey('model:manual'),
            title: '모델 ID 직접 입력',
            leading: const Icon(Icons.edit_outlined, size: 18),
            onTap: () => Navigator.pop(context, ''),
          ),
      ],
      children: [
        if (unlisted)
          ChoiceRow(
            title: widget.current,
            subtitle: '목록에 없는 모델',
            current: true,
            onTap: () => Navigator.pop(context, widget.current),
          ),
        if (!fold) ...[for (final c in _choices) row(c)] else ...[
          for (final c in main) row(c),
          _OlderToggle(
            count: older.length,
            open: showOlder,
            onTap: () => setState(() => _showOlder = !showOlder),
          ),
          if (showOlder) for (final c in older) row(c),
        ],
        if (_choices.isEmpty && !unlisted && widget.emptyNote != null)
          Padding(padding: const EdgeInsets.all(16), child: Text(widget.emptyNote!)),
      ],
    );
  }
}

class _OlderToggle extends StatelessWidget {
  const _OlderToggle({required this.count, required this.open, required this.onTap});
  final int count;
  final bool open;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return Semantics(
      expanded: open,
      child: ChoiceRow(
        key: const ValueKey('model:older'),
        title: '이전 모델 $count개',
        onTap: onTap,
        trailing: Icon(open ? Icons.expand_less : Icons.expand_more, size: 20, color: p.muted),
      ),
    );
  }
}
