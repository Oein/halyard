// Renders a session's timeline: prompts, Claude's replies, and tool calls
// paired with their results.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';

import '../app.dart';
import '../core/models.dart';

sealed class TimelineItem {
  int get seq;
}

class UserItem extends TimelineItem {
  UserItem(this.e);
  final TimelineEvent e;
  @override
  int get seq => e.seq;
}

class TextItem extends TimelineItem {
  TextItem(this.e);
  final TimelineEvent e;
  @override
  int get seq => e.seq;
}

class ThinkingItem extends TimelineItem {
  ThinkingItem(this.e);
  final TimelineEvent e;
  @override
  int get seq => e.seq;
}

class ToolItem extends TimelineItem {
  ToolItem(this.use, this.result);
  final TimelineEvent? use;
  final TimelineEvent? result;
  @override
  int get seq => (use ?? result)!.seq;
}

class NoteItem extends TimelineItem {
  NoteItem(this.e, this.icon, this.text);
  final TimelineEvent e;
  final IconData icon;
  final String text;
  @override
  int get seq => e.seq;
}

class OutputItem extends TimelineItem {
  OutputItem(this.e);
  final TimelineEvent e;
  @override
  int get seq => e.seq;
}

/// Groups events into display items, in order.
List<TimelineItem> buildItems(List<TimelineEvent> events, Map<String, TimelineEvent> results) {
  final out = <TimelineItem>[];
  final shown = <String>{};
  for (final e in events) {
    switch (e.kind) {
      case EventKind.user:
        out.add(UserItem(e));
      case EventKind.assistantText:
        out.add(TextItem(e));
      case EventKind.thinking:
        out.add(ThinkingItem(e));
      case EventKind.toolUse:
        final r = e.toolUseId == null ? null : results[e.toolUseId];
        if (e.toolUseId != null) shown.add(e.toolUseId!);
        out.add(ToolItem(e, r));
      case EventKind.toolResult:
        if (e.toolUseId == null || !shown.contains(e.toolUseId)) out.add(ToolItem(null, e));
      case EventKind.interrupted:
        out.add(NoteItem(e, Icons.pan_tool_outlined, 'Interrupted'));
      case EventKind.command:
        out.add(NoteItem(e, Icons.terminal, e.text));
      case EventKind.commandOutput:
        out.add(OutputItem(e));
      case EventKind.compact:
        out.add(NoteItem(e, Icons.compress, 'Context compacted'));
    }
  }
  return out;
}

class TimelineTile extends StatelessWidget {
  const TimelineTile(this.item, {super.key});
  final TimelineItem item;

  @override
  Widget build(BuildContext context) {
    final it = item;
    final indent = switch (it) {
      UserItem(:final e) ||
      TextItem(:final e) ||
      ThinkingItem(:final e) ||
      NoteItem(:final e) ||
      OutputItem(:final e) => e.sidechain,
      ToolItem(:final use, :final result) => (use ?? result)!.sidechain,
    };
    final child = switch (it) {
      UserItem() => _UserBubble(it.e),
      TextItem() => _Markdown(it.e.text),
      ThinkingItem() => _Thinking(it.e),
      ToolItem() => ToolCard(use: it.use, result: it.result),
      NoteItem() => _Note(icon: it.icon, text: it.text),
      OutputItem() => _Output(it.e.text),
    };
    return Padding(
      padding: EdgeInsets.only(left: indent ? 24 : 0, top: 4, bottom: 4),
      child: child,
    );
  }
}

class _UserBubble extends StatelessWidget {
  const _UserBubble(this.e);
  final TimelineEvent e;

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    return Align(
      alignment: Alignment.centerRight,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 640),
        child: Container(
          margin: const EdgeInsets.only(left: 48, top: 8),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(color: c.primaryContainer, borderRadius: BorderRadius.circular(16)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SelectableText(e.text, style: TextStyle(color: c.onPrimaryContainer)),
              if (e.images > 0)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    '🖼 ${e.images} image${e.images > 1 ? 's' : ''}',
                    style: TextStyle(color: c.onPrimaryContainer, fontSize: 12),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Markdown extends StatelessWidget {
  const _Markdown(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final codeBg = t.colorScheme.surfaceContainerHighest;
    return MarkdownBody(
      data: text,
      selectable: true,
      styleSheet: MarkdownStyleSheet.fromTheme(t).copyWith(
        code: monoStyle(context, size: 13).copyWith(backgroundColor: codeBg),
        codeblockDecoration: BoxDecoration(color: codeBg, borderRadius: BorderRadius.circular(8)),
        codeblockPadding: const EdgeInsets.all(10),
        blockquoteDecoration: BoxDecoration(
          border: Border(left: BorderSide(color: t.colorScheme.outlineVariant, width: 3)),
        ),
      ),
      onTapLink: (text, href, title) {
        if (href != null) Clipboard.setData(ClipboardData(text: href));
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Link copied')));
      },
    );
  }
}

class _Thinking extends StatelessWidget {
  const _Thinking(this.e);
  final TimelineEvent e;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return _Expandable(
      header: Row(
        children: [
          Icon(Icons.psychology_outlined, size: 16, color: t.colorScheme.outline),
          const SizedBox(width: 6),
          Text('Thinking', style: t.textTheme.labelMedium?.copyWith(color: t.colorScheme.outline)),
        ],
      ),
      body: Text(e.text, style: t.textTheme.bodySmall?.copyWith(fontStyle: FontStyle.italic)),
    );
  }
}

class _Note extends StatelessWidget {
  const _Note({required this.icon, required this.text});
  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return Row(
      children: [
        Icon(icon, size: 14, color: t.colorScheme.outline),
        const SizedBox(width: 6),
        Flexible(
          child: Text(text, style: t.textTheme.labelMedium?.copyWith(color: t.colorScheme.outline)),
        ),
      ],
    );
  }
}

class _Output extends StatelessWidget {
  const _Output(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(color: t.colorScheme.surfaceContainerHighest, borderRadius: BorderRadius.circular(8)),
      child: SelectableText(text, style: monoStyle(context)),
    );
  }
}

class _Expandable extends StatefulWidget {
  const _Expandable({required this.header, required this.body, this.initiallyOpen = false});
  final Widget header;
  final Widget body;
  final bool initiallyOpen;

  @override
  State<_Expandable> createState() => _ExpandableState();
}

class _ExpandableState extends State<_Expandable> {
  late bool _open = widget.initiallyOpen;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        InkWell(
          borderRadius: BorderRadius.circular(6),
          onTap: () => setState(() => _open = !_open),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              children: [
                Expanded(child: widget.header),
                Icon(_open ? Icons.expand_less : Icons.expand_more, size: 18),
              ],
            ),
          ),
        ),
        if (_open) Padding(padding: const EdgeInsets.only(top: 4, bottom: 4), child: widget.body),
      ],
    );
  }
}

/// One-line description of a tool call.
String toolSummary(String? name, Map<String, dynamic>? input) {
  final i = input ?? const {};
  String s(String k) => (i[k] ?? '').toString();
  final v = switch (name) {
    'Bash' => s('description').isNotEmpty ? s('description') : s('command'),
    'Read' ||
    'Write' ||
    'Edit' ||
    'MultiEdit' ||
    'NotebookEdit' => _shortPath(s('file_path').isNotEmpty ? s('file_path') : s('notebook_path')),
    'Glob' || 'Grep' => s('pattern'),
    'WebFetch' => s('url'),
    'WebSearch' => s('query'),
    'Task' || 'Agent' => s('description'),
    'TodoWrite' => '${(i['todos'] as List?)?.length ?? 0} items',
    'AskUserQuestion' => ((i['questions'] as List?)?.firstOrNull as Map?)?['question']?.toString() ?? '',
    _ => i.values.whereType<String>().firstOrNull ?? '',
  };
  return v.replaceAll('\n', ' ');
}

String _shortPath(String p) {
  final parts = p.split('/');
  return parts.length > 3 ? '…/${parts.sublist(parts.length - 2).join('/')}' : p;
}

IconData toolIcon(String? name) => switch (name) {
  'Bash' => Icons.terminal,
  'Read' => Icons.description_outlined,
  'Write' => Icons.note_add_outlined,
  'Edit' || 'MultiEdit' || 'NotebookEdit' => Icons.edit_outlined,
  'Glob' || 'Grep' => Icons.search,
  'WebFetch' || 'WebSearch' => Icons.public,
  'Task' || 'Agent' => Icons.account_tree_outlined,
  'TodoWrite' => Icons.checklist,
  'AskUserQuestion' => Icons.help_outline,
  _ => Icons.extension_outlined,
};

class ToolCard extends StatelessWidget {
  const ToolCard({super.key, this.use, this.result});
  final TimelineEvent? use;
  final TimelineEvent? result;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final name = use?.toolName ?? 'Tool result';
    final failed = result?.isError ?? false;
    final pending = use != null && result == null;
    return Container(
      decoration: BoxDecoration(
        border: Border.all(color: failed ? t.colorScheme.error.withValues(alpha: 0.5) : t.colorScheme.outlineVariant),
        borderRadius: BorderRadius.circular(10),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
      child: _Expandable(
        initiallyOpen:
            name == 'TodoWrite' || name == 'Edit' && (use?.input?['old_string']?.toString().length ?? 0) < 600,
        header: Row(
          children: [
            Icon(toolIcon(use?.toolName), size: 16, color: failed ? t.colorScheme.error : t.colorScheme.primary),
            const SizedBox(width: 8),
            Text(name, style: t.textTheme.labelLarge),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                toolSummary(use?.toolName, use?.input),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: monoStyle(context, color: t.colorScheme.onSurfaceVariant),
              ),
            ),
            if (pending) const SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 1.5)),
            if (failed) Icon(Icons.error_outline, size: 16, color: t.colorScheme.error),
          ],
        ),
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (use != null) ToolInputView(name: use!.toolName, input: use!.input ?? const {}),
            if (result != null) ...[const SizedBox(height: 6), _ResultText(result!)],
          ],
        ),
      ),
    );
  }
}

/// Tool input, shown the way each tool is best read.
class ToolInputView extends StatelessWidget {
  const ToolInputView({super.key, required this.name, required this.input});
  final String? name;
  final Map<String, dynamic> input;

  @override
  Widget build(BuildContext context) {
    String s(String k) => (input[k] ?? '').toString();
    switch (name) {
      case 'Bash':
        return _Code(r'$ ' + s('command'));
      case 'Edit':
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _Path(s('file_path')),
            DiffView(oldText: s('old_string'), newText: s('new_string')),
          ],
        );
      case 'MultiEdit':
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _Path(s('file_path')),
            for (final e in (input['edits'] as List? ?? const []))
              if (e is Map)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: DiffView(oldText: '${e['old_string'] ?? ''}', newText: '${e['new_string'] ?? ''}'),
                ),
          ],
        );
      case 'Write':
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [_Path(s('file_path')), _Code(s('content'), maxLines: 30)],
        );
      case 'Read':
        return _Path(s('file_path'));
      case 'TodoWrite':
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final todo in (input['todos'] as List? ?? const []))
              if (todo is Map)
                Row(
                  children: [
                    Icon(switch (todo['status']) {
                      'completed' => Icons.check_box,
                      'in_progress' => Icons.indeterminate_check_box_outlined,
                      _ => Icons.check_box_outline_blank,
                    }, size: 16),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '${todo['content'] ?? todo['activeForm'] ?? ''}',
                        style: TextStyle(decoration: todo['status'] == 'completed' ? TextDecoration.lineThrough : null),
                      ),
                    ),
                  ],
                ),
          ],
        );
      case 'Task' || 'Agent':
        return Text(s('prompt'), style: Theme.of(context).textTheme.bodySmall);
    }
    return _Code(const JsonEncoder.withIndent('  ').convert(input), maxLines: 30);
  }
}

class _Path extends StatelessWidget {
  const _Path(this.path);
  final String path;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 4),
    child: SelectableText(path, style: monoStyle(context, color: Theme.of(context).colorScheme.primary)),
  );
}

class _Code extends StatefulWidget {
  const _Code(this.text, {this.maxLines = 20});
  final String text;
  final int maxLines;

  @override
  State<_Code> createState() => _CodeState();
}

class _CodeState extends State<_Code> {
  bool _all = false;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final lines = widget.text.split('\n');
    final cut = !_all && lines.length > widget.maxLines;
    final shown = cut ? lines.take(widget.maxLines).join('\n') : widget.text;
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(color: t.colorScheme.surfaceContainerHighest, borderRadius: BorderRadius.circular(6)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: SelectableText(shown, style: monoStyle(context)),
          ),
          if (cut)
            TextButton(onPressed: () => setState(() => _all = true), child: Text('Show all ${lines.length} lines')),
        ],
      ),
    );
  }
}

class _ResultText extends StatelessWidget {
  const _ResultText(this.e);
  final TimelineEvent e;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final text = e.text.isEmpty ? '(no output)' : e.text;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DefaultTextStyle.merge(
          style: TextStyle(color: e.isError ? t.colorScheme.error : null),
          child: _Code(text, maxLines: 15),
        ),
        if (e.truncated) Text('Output truncated by the server', style: t.textTheme.labelSmall),
      ],
    );
  }
}

/// A minimal line diff: removed lines in red, added in green.
class DiffView extends StatelessWidget {
  const DiffView({super.key, required this.oldText, required this.newText});
  final String oldText;
  final String newText;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final del = dark ? const Color(0x55F44336) : const Color(0x33F44336);
    final add = dark ? const Color(0x554CAF50) : const Color(0x334CAF50);
    final a = oldText.split('\n'), b = newText.split('\n');
    // Trim the common head and tail so only the change stands out.
    var head = 0;
    while (head < a.length && head < b.length && a[head] == b[head]) {
      head++;
    }
    var tail = 0;
    while (tail < a.length - head && tail < b.length - head && a[a.length - 1 - tail] == b[b.length - 1 - tail]) {
      tail++;
    }
    final rows = <(String, Color?)>[
      for (final l in a.sublist(0, head)) ('  $l', null),
      for (final l in a.sublist(head, a.length - tail)) ('- $l', del),
      for (final l in b.sublist(head, b.length - tail)) ('+ $l', add),
      for (final l in a.sublist(a.length - tail)) ('  $l', null),
    ];
    final shown = rows.length > 60 ? rows.sublist(0, 60) : rows;
    return ClipRRect(
      borderRadius: BorderRadius.circular(6),
      child: Container(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        child: LayoutBuilder(
          builder: (context, box) => SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: ConstrainedBox(
              // Rows span the full width even when the text is short.
              constraints: BoxConstraints(minWidth: box.maxWidth),
              child: IntrinsicWidth(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final (line, color) in shown)
                      Container(
                        color: color,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        child: Text(line, style: monoStyle(context)),
                      ),
                    if (rows.length > shown.length)
                      Padding(
                        padding: const EdgeInsets.all(6),
                        child: Text('… ${rows.length - shown.length} more lines'),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
