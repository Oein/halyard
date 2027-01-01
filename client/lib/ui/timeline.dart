// Renders a session's timeline: prompts, Claude's replies, and tool calls
// as compact log rows that expand to their input and output.
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart'
    show RenderBox, RenderSliverList, ScrollCacheExtent, SliverGeometry, SliverMultiBoxAdaptorParentData, ViewportOffset,
        SelectionStatus;
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:markdown/markdown.dart' as md;

import '../core/models.dart';
import 'attachments.dart';
import 'desktop_chrome.dart';
import 'file_links.dart';
import 'ports_screen.dart';
import 'sticky_fold.dart';
import 'stream_text.dart';
import 'theme.dart';
import 'widgets.dart';
import 'workflows.dart';
import '../platform/os.dart';

sealed class TimelineItem {
  int get seq;

  /// The first of Claude's items after a prompt, which carries the avatar.
  bool lead = false;
}

class UserItem extends TimelineItem {
  UserItem(this.e, {this.queued = false, this.queueLabel});
  final TimelineEvent e;

  /// Typed while Claude was busy; it waits in Claude Code's queue.
  final bool queued;
  final String? queueLabel;
  @override
  int get seq => e.seq;
}

class TextItem extends TimelineItem {
  TextItem(this.e);
  final TimelineEvent e;
  @override
  int get seq => e.seq;
}

/// [items] with the reply Claude is writing at their end, if any. Kept
/// apart from [buildItems] so the rest of the list stays the same while
/// the reply streams in.
List<TimelineItem> withStreaming(
  List<TimelineItem> items,
  int lastSeq,
  String? streaming, {
  bool cut = false,
  bool repairTables = true,
}) {
  if (streaming == null || streaming.isEmpty) return items;
  final s = StreamItem(streaming, lastSeq + 2, cut: cut, repairTables: repairTables);
  final last = items.lastOrNull;
  s.lead =
      last == null ||
      last is UserItem ||
      last is NoteItem ||
      last is OutputItem ||
      last is BtwItem ||
      last is SummaryItem ||
      last is RunItem;
  return _StreamingRows(items, s);
}

class _StreamingRows extends ListBase<TimelineItem> {
  _StreamingRows(this.history, this.reply);

  final List<TimelineItem> history;
  final StreamItem reply;

  @override
  int get length => history.length + 1;

  @override
  TimelineItem operator [](int index) {
    RangeError.checkValidIndex(index, this);
    return index == history.length ? reply : history[index];
  }

  @override
  set length(int value) => throw UnsupportedError('read-only timeline');

  @override
  void operator []=(int index, TimelineItem value) => throw UnsupportedError('read-only timeline');
}

/// The reply Claude is writing, before the transcript has it.
class StreamItem extends TimelineItem {
  StreamItem(this.text, this.seq, {this.cut = false, this.repairTables = true});
  final String text;
  final bool cut;
  final bool repairTables;
  @override
  final int seq;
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

class BtwItem extends TimelineItem {
  BtwItem(this.b, this.seq);
  final Btw b;

  /// Negative, so it never collides with an event's seq in widget keys.
  @override
  final int seq;
}

class NoteItem extends TimelineItem {
  NoteItem(this.e, this.icon, this.text);
  final TimelineEvent e;
  final IconData icon;
  final String text;
  @override
  int get seq => e.seq;
}

/// What compaction kept of the earlier conversation; folded by default.
class SummaryItem extends TimelineItem {
  SummaryItem(this.e);
  final TimelineEvent e;
  @override
  int get seq => e.seq;
}

/// A slash command or a `!` shell command, with its output folded under it.
class RunItem extends TimelineItem {
  RunItem(this.e, {required this.shell, this.running = false});
  final TimelineEvent e;
  final bool shell;

  /// Still running: not in the transcript yet.
  final bool running;
  TimelineEvent? output;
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
List<TimelineItem> buildItems(
  List<TimelineEvent> events,
  Map<String, TimelineEvent> results, {
  List<Btw> btws = const [],
  bool running = true,
  String? shell,
  String? shellOutput,
  Set<int> interrupts = const {},
  List<String> codexQueue = const [],
  List<String> codexHeld = const [],
}) {
  final out = <TimelineItem>[];
  final shown = <String>{};
  final queue = <TimelineEvent>[];
  // Side questions go where they were asked, by time.
  var nextBtw = 0;
  void btwsBefore(DateTime? t) {
    while (nextBtw < btws.length && (t == null || (btws[nextBtw].time?.isBefore(t) ?? false))) {
      out.add(BtwItem(btws[nextBtw], -1 - nextBtw));
      nextBtw++;
    }
  }

  TimelineEvent? prev;
  NoteItem cutShort(TimelineEvent after) => NoteItem(
    TimelineEvent(seq: -1000000000 - after.seq, kind: EventKind.interrupted),
    Icons.pan_tool_outlined,
    '중단됨',
  );
  for (final e in events) {
    if (e.time != null) btwsBefore(e.time);
    // Cut short by Esc before any reply, after the previous event: sailboat
    // saw it on screen, since the transcript has no trace of it.
    if (prev != null && interrupts.contains(prev.seq) && e.kind != EventKind.interrupted) out.add(cutShort(prev));
    prev = e;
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
        // A Codex script whose commands and patches show as rows of their
        // own, just above: its row would only repeat them.
        if ((r?.input?['codexItems'] as num? ?? 0) > 0) continue;
        out.add(ToolItem(e, r));
      case EventKind.toolResult:
        if (e.toolUseId == null || !shown.contains(e.toolUseId)) out.add(ToolItem(null, e));
      case EventKind.interrupted:
        out.add(NoteItem(e, Icons.pan_tool_outlined, '중단됨'));
      case EventKind.command || EventKind.shell:
        out.add(RunItem(e, shell: e.kind == EventKind.shell));
      case EventKind.commandOutput || EventKind.shellOutput:
        final last = out.lastOrNull;
        if (last is RunItem && last.output == null) {
          last.output = e;
        } else {
          out.add(OutputItem(e));
        }
      case EventKind.compact:
        out.add(NoteItem(e, Icons.compress, '컨텍스트를 요약했습니다'));
      case EventKind.task:
        out.add(NoteItem(e, e.isError ? Icons.error_outline : Icons.task_alt, e.text));
      case EventKind.goal:
        if (e.input?['status'] == 'checked') {
          out.add(NoteItem(e, Icons.flag_outlined, '목표 미달성 · 계속 진행'));
          break;
        }
        final (icon, label) = switch (e.input?['status']) {
          'set' => (Icons.flag_outlined, '목표 설정'),
          'met' => (Icons.flag, '목표 달성'),
          'failed' => (Icons.error_outline, '목표를 이룰 수 없음'),
          'paused' => (Icons.pause_circle_outline, '목표 일시 중지'),
          'cleared' => (Icons.outlined_flag, '목표 해제'),
          _ => (null, null),
        };
        if (icon != null) out.add(NoteItem(e, icon, '$label: ${e.text}'));
      case EventKind.summary:
        // The summary stands in for the compaction note before it.
        if (out.lastOrNull case NoteItem(:final e) when e.kind == EventKind.compact) out.removeLast();
        out.add(SummaryItem(e));
      case EventKind.queued:
        queue.add(e);
      case EventKind.unqueued:
        final i = queue.indexWhere((q) => q.text == e.text);
        if (i >= 0) queue.removeAt(i);
    }
  }
  if (prev != null && interrupts.contains(prev.seq)) out.add(cutShort(prev));
  btwsBefore(null);
  // Still waiting: shown after everything else, until Claude takes them.
  if (running) {
    out.addAll(queue.map((e) => UserItem(e, queued: true)));
    var next = (events.lastOrNull?.seq ?? 0) + 3; // after the live shell and streaming reply
    void pending(List<String> messages, String label) {
      for (final text in messages) {
        out.add(UserItem(TimelineEvent(seq: next++, kind: EventKind.queued, text: text), queued: true, queueLabel: label));
      }
    }

    pending(codexHeld, '대기 중 · 다음 도구 호출 후 반영');
    pending(codexQueue, '대기 중 · Codex 다음 턴');
  }
  if (running && shell != null) {
    final seq = (events.lastOrNull?.seq ?? 0) + 1;
    final run = RunItem(TimelineEvent(seq: seq, kind: EventKind.shell, text: shell), shell: true, running: true);
    if (shellOutput != null && shellOutput.isNotEmpty) {
      run.output = TimelineEvent(seq: seq, kind: EventKind.shellOutput, text: shellOutput);
    }
    out.add(run);
  }
  var afterPrompt = true;
  for (final it in out) {
    switch (it) {
      case UserItem() || NoteItem() || OutputItem() || BtwItem() || SummaryItem() || RunItem():
        afterPrompt = true;
      default:
        it.lead = afterPrompt;
        afterPrompt = false;
    }
  }
  return out;
}

/// The column at the left for the avatars; narrower on a phone, where
/// every bit of width is the conversation's.
double _gutterOf(BuildContext context) => _narrow(context) ? 28 : 38;

/// The timeline's avatar column, for a pinned header to line up with the
/// blocks to its right.
double timelineGutter(BuildContext context) => _gutterOf(context);

bool _narrow(BuildContext context) => MediaQuery.sizeOf(context).width < 600;

class TimelineTile extends StatelessWidget {
  const TimelineTile(this.item, {super.key});
  final TimelineItem item;

  @override
  Widget build(BuildContext context) {
    final it = item;
    final sidechain = switch (it) {
      UserItem(:final e) ||
      TextItem(:final e) ||
      ThinkingItem(:final e) ||
      NoteItem(:final e) ||
      SummaryItem(:final e) ||
      RunItem(:final e) ||
      OutputItem(:final e) => e.sidechain,
      ToolItem(:final use, :final result) => (use ?? result)!.sidechain,
      BtwItem() || StreamItem() => false,
    };
    final body = switch (it) {
      UserItem() => _UserRow(it.e, queued: it.queued, queueLabel: it.queueLabel),
      TextItem() => MarkdownText(it.e.text),
      ThinkingItem() => _Thinking(it.e),
      ToolItem() => ToolRow(use: it.use, result: it.result),
      NoteItem(e: TimelineEvent(input: {'agentMessage': final Map message})) => _AgentMessageNote(message),
      NoteItem() => _Note(icon: it.icon, text: it.text),
      SummaryItem() => _Summary(it.e),
      RunItem() => _Run(it),
      OutputItem() => _Block(it.e.text),
      BtwItem() => _BtwCard(it.b),
      StreamItem() => _Streaming(it),
    };
    final narrow = _narrow(context);
    if (it is BtwItem || it is UserItem) {
      return Padding(
        padding: EdgeInsets.only(top: narrow ? 10 : 14, bottom: narrow ? 2 : 4),
        child: body,
      );
    }
    return Padding(
      padding: EdgeInsets.only(
        top: it.lead ? (narrow ? 8 : 12) : (narrow ? 2 : 4),
        bottom: 2,
        left: sidechain ? (narrow ? 12 : 20) : 0,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: _gutterOf(context),
            child: it.lead ? const Align(alignment: Alignment.topLeft, child: _ClaudeAvatar()) : null,
          ),
          Expanded(child: body),
        ],
      ),
    );
  }
}

/// A reply as it is being written: the text so far, then a mark that
/// more is coming. It gives way to the transcript's once that has it.
/// While some of it is selected it stays as it was: new text would take the
/// selection away before it could be copied.
class _Streaming extends StatefulWidget {
  const _Streaming(this.it);
  final StreamItem it;

  @override
  State<_Streaming> createState() => _StreamingState();
}

class _StreamingState extends State<_Streaming> {
  final _selection = SelectionListenerNotifier();

  /// The reply as it was when some of it was selected.
  StreamItem? _held;

  @override
  void initState() {
    super.initState();
    _selection.addListener(_selectionChanged);
  }

  @override
  void dispose() {
    _selection.dispose();
    super.dispose();
  }

  void _selectionChanged() {
    final selected = _selection.selection.status == SelectionStatus.uncollapsed;
    if (selected == (_held != null)) return;
    setState(() => _held = selected ? widget.it : null);
  }

  @override
  Widget build(BuildContext context) {
    final it = _held ?? widget.it;
    final p = Palette.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (it.cut)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Text('… 앞부분은 답변이 끝나면 보입니다', style: TextStyle(fontSize: 12, color: p.idle)),
          ),
        SelectionListener(
          selectionNotifier: _selection,
          child: MarkdownText(screenToMarkdown(it.text, repairTables: it.repairTables)),
        ),
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Row(
            children: [
              const Spinner(),
              const SizedBox(width: 6),
              Text('작성 중', style: TextStyle(fontSize: 12, color: p.muted)),
            ],
          ),
        ),
      ],
    );
  }
}

class _ClaudeAvatar extends StatelessWidget {
  const _ClaudeAvatar();

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return Container(
      width: _narrow(context) ? 22 : 26,
      height: _narrow(context) ? 22 : 26,
      decoration: BoxDecoration(color: p.accentSoft, borderRadius: BorderRadius.circular(7)),
      child: Icon(Icons.auto_awesome, size: 14, color: p.accent),
    );
  }
}

/// What the chat's messages offer to do with the session: rewinding to
/// before a prompt, and sending queued messages now or taking one back.
class ChatActions extends InheritedWidget {
  const ChatActions({
    super.key,
    required this.onRewind,
    this.onSendNow,
    this.onDropQueued,
    this.agents = const [],
    this.onOpenAgent,
    this.workflows = const [],
    this.onOpenWorkflow,
    required super.child,
  });

  /// The session's workflow runs, for the Workflow calls that launched them.
  final List<WorkflowRun> workflows;
  final void Function(WorkflowRun run)? onOpenWorkflow;

  WorkflowRun? workflowFor(String? toolUseId) =>
      toolUseId == null ? null : workflows.where((w) => w.toolUseId == toolUseId).firstOrNull;

  /// The session's subagents, for the Agent calls that started them to
  /// show how each is doing, and open its own conversation.
  final List<AgentInfo> agents;
  final void Function(AgentInfo agent)? onOpenAgent;

  AgentInfo? agentFor(String? toolUseId) =>
      toolUseId == null ? null : agents.where((a) => a.toolUseId == toolUseId).firstOrNull;

  /// Null while it cannot rewind (Claude stopped or working).
  final Future<void> Function(TimelineEvent prompt)? onRewind;

  /// Sends the messages waiting in Claude Code's queue at once, cutting
  /// the turn short; null while Claude is not working.
  final Future<void> Function()? onSendNow;

  /// Takes one message out of Claude Code's queue, leaving the turn and
  /// the other messages as they are; null while Claude is not working.
  final Future<void> Function(String text)? onDropQueued;

  static ChatActions? of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<ChatActions>();

  @override
  bool updateShouldNotify(ChatActions old) =>
      (old.onRewind == null) != (onRewind == null) ||
      (old.onSendNow == null) != (onSendNow == null) ||
      (old.onDropQueued == null) != (onDropQueued == null) ||
      !identical(old.agents, agents) ||
      !identical(old.workflows, workflows);
}

class _UserRow extends StatefulWidget {
  const _UserRow(this.e, {this.queued = false, this.queueLabel});
  final TimelineEvent e;
  final bool queued;
  final String? queueLabel;

  @override
  State<_UserRow> createState() => _UserRowState();
}

class _UserRowState extends State<_UserRow> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final e = widget.e;
    final queued = widget.queued;
    final scope = ChatActions.of(context);
    final rewindable = scope != null && e.uuid != null && !e.sidechain && !queued;
    final touch =
        Theme.of(context).platform == TargetPlatform.iOS || Theme.of(context).platform == TargetPlatform.android;
    if (!rewindable) return _row(context, e, queued);
    final p = Palette.of(context);
    final can = scope.onRewind != null;
    // Its own column at the right, so it never covers the text; shown on
    // hover with a mouse, always on a touch screen.
    final button = SizedBox(
      width: controlHeight,
      height: controlHeight,
      child: _hover || touch
          ? SelectionContainer.disabled(
              // IconBtn's look, but an IconButton itself carries the key.
              child: IconButton(
                key: ValueKey('rewind-${e.uuid}'),
                tooltip: can ? '이 메시지 전으로 되돌리기' : '세션이 실행 중이고 작업이 끝난 상태에서 되돌릴 수 있습니다',
                icon: Icon(Icons.history, size: 16, color: can ? p.muted : p.idle),
                style: IconButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                padding: EdgeInsets.zero,
                constraints: BoxConstraints.tightFor(width: controlHeight, height: controlHeight),
                onPressed: can ? () => scope.onRewind!(e) : null,
              ),
            )
          : null,
    );
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: _row(context, e, queued, trailing: button),
    );
  }

  Widget _row(BuildContext context, TimelineEvent e, bool queued, {Widget? trailing}) {
    final p = Palette.of(context);
    final (text, files) = splitAttachments(e.text);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: _gutterOf(context),
          child: Align(
            alignment: Alignment.topLeft,
            child: Container(
              width: _narrow(context) ? 22 : 26,
              height: _narrow(context) ? 22 : 26,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: p.panel2,
                border: Border.all(color: p.border),
                borderRadius: BorderRadius.circular(7),
              ),
              child: Text(
                '나',
                style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: p.muted),
              ),
            ),
          ),
        ),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.only(top: 3),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final (i, part) in splitPasted(text).indexed)
                  switch (part) {
                    // Held to a few lines: a long log sent from the composer
                    // comes typed, not pasted, and would bury the chat.
                    (final t, false) => _Clamped(
                      t,
                      maxLines: queued ? 3 : 12,
                      style: queued ? TextStyle(color: p.muted) : null,
                    ),
                    (final t, true) => Padding(
                      padding: EdgeInsets.only(top: i == 0 ? 0 : 4, bottom: 4),
                      child: _Pasted(t),
                    ),
                  },
                if (files.isNotEmpty)
                  Padding(
                    padding: EdgeInsets.only(top: text.isEmpty ? 0 : 6),
                    child: AttachmentStrip(files),
                  ),
                if (queued)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    // In a narrow pane the button goes to the next line, and
                    // the label ends in "…", rather than running off the edge.
                    child: Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      children: [
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.schedule, size: 12, color: p.muted),
                            const SizedBox(width: 4),
                            Flexible(
                              child: Tooltip(
                                message: widget.queueLabel ?? '대기 중 · Claude가 이어서 읽습니다',
                                waitDuration: rowTooltipWait,
                                child: Text(
                                  widget.queueLabel ?? '대기 중 · Claude가 이어서 읽습니다',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 11, color: p.muted),
                                ),
                              ),
                            ),
                          ],
                        ),
                        if (ChatActions.of(context)?.onSendNow case final send?)
                          SelectionContainer.disabled(
                            child: Tooltip(
                              message: '지금 하던 일을 멈추고 이 메시지를 바로 보냅니다',
                              child: TextButton.icon(
                                onPressed: send,
                                style: TextButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                  padding: const EdgeInsets.symmetric(horizontal: 6),
                                  textStyle: const TextStyle(fontSize: 11),
                                ),
                                icon: const Icon(Icons.send, size: 12),
                                label: const Text('지금 보내기'),
                              ),
                            ),
                          ),
                        // Only Claude Code's own queue: Codex's waiting
                        // messages carry a label of their own.
                        if (ChatActions.of(context)?.onDropQueued case final drop? when widget.queueLabel == null)
                          SelectionContainer.disabled(
                            child: Tooltip(
                              message: '이 메시지를 대기열에서 뺍니다. 하던 일과 다른 대기 메시지는 그대로입니다',
                              child: TextButton.icon(
                                onPressed: () => drop(e.text),
                                style: TextButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                  padding: const EdgeInsets.symmetric(horizontal: 6),
                                  textStyle: const TextStyle(fontSize: 11),
                                  foregroundColor: p.muted,
                                ),
                                icon: const Icon(Icons.close, size: 12),
                                label: const Text('취소'),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                if (e.images > 0) Text('이미지 ${e.images}개', style: TextStyle(fontSize: 12, color: p.muted)),
              ],
            ),
          ),
        ),
        ?trailing,
      ],
    );
  }
}

final _pasted = RegExp(r'<pasted_content(?:\s[^>]*)?>\n?([\s\S]*?)\n?</pasted_content>');

/// Splits a prompt into what was typed and what was pasted (true), which
/// Claude Code wraps in `<pasted_content>` tags.
List<(String, bool)> splitPasted(String text) {
  final out = <(String, bool)>[];
  var at = 0;
  void typed(String s) {
    s = s.trim();
    if (s.isNotEmpty) out.add((s, false));
  }

  for (final m in _pasted.allMatches(text)) {
    typed(text.substring(at, m.start));
    out.add((m.group(1)!, true));
    at = m.end;
  }
  typed(text.substring(at));
  return out;
}

/// Pasted text, folded to one line until opened.
class _Pasted extends StatelessWidget {
  const _Pasted(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final lines = '\n'.allMatches(text).length + 1;
    return Material(
      color: p.panel2,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: BorderSide(color: p.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: _Expandable(
        // Inside the click area, so the hover fills the whole pill.
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
        radius: BorderRadius.zero,
        inset: 10,
        header: Row(
          children: [
            Icon(Icons.content_paste, size: 13, color: p.muted),
            const SizedBox(width: 6),
            Text('붙여넣은 텍스트 · $lines줄', style: TextStyle(fontSize: 12, color: p.muted)),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                text.trim().split('\n').first,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: mono(context, color: p.muted),
              ),
            ),
          ],
        ),
        // Its first lines and "N줄 모두 보기", as code shows: opened in full,
        // a long paste was a tile of tens of thousands of pixels.
        body: _Code(text, maxLines: 30),
      ),
    );
  }
}

/// Text held to its first [maxLines] lines, the last fading out, with
/// "더 보기" under it; opened, all of it with "접기". A plain [Text], unlike
/// [ClampedText]'s SelectableText, so the chat's one selection runs
/// through it as through the rest.
class _Clamped extends StatefulWidget {
  const _Clamped(this.text, {this.style, this.maxLines = 12});
  final String text;
  final TextStyle? style;
  final int maxLines;

  @override
  State<_Clamped> createState() => _ClampedState();
}

class _ClampedState extends State<_Clamped> {
  bool _open = false;

  /// Its first [_Clamped.maxLines] lines, and no more than a few screens'
  /// worth of characters: all a folded view lays out.
  late String _head = _headOf();

  @override
  void didUpdateWidget(_Clamped old) {
    super.didUpdateWidget(old);
    if (old.text != widget.text || old.maxLines != widget.maxLines) _head = _headOf();
  }

  String _headOf() {
    final (head, _) = _headLines(widget.text, widget.maxLines);
    final cap = widget.maxLines * 400;
    return head.length > cap ? head.substring(0, cap) : head;
  }

  @override
  Widget build(BuildContext context) {
    final style = DefaultTextStyle.of(context).style.merge(widget.style);
    Widget toggle(bool open) => SelectionContainer.disabled(
      child: MoreButton(label: open ? '접기' : '더 보기', up: open, onTap: () => setState(() => _open = !open)),
    );
    return LayoutBuilder(
      builder: (context, box) {
        var long = _head.length < widget.text.length;
        if (!long) {
          final painter = TextPainter(
            text: TextSpan(text: _head, style: style),
            maxLines: widget.maxLines,
            textDirection: Directionality.of(context),
            textScaler: MediaQuery.textScalerOf(context),
          )..layout(maxWidth: box.maxWidth);
          long = painter.didExceedMaxLines;
          painter.dispose();
        }
        if (!long) return Text(widget.text, style: style);
        if (_open) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(widget.text, style: style),
              toggle(true),
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ShaderMask(
              blendMode: BlendMode.dstIn,
              shaderCallback: (r) => const LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Colors.white, Colors.white, Color(0x00FFFFFF)],
                stops: [0, 0.55, 1],
              ).createShader(r),
              child: Text(_head, style: style, maxLines: widget.maxLines, overflow: TextOverflow.clip),
            ),
            toggle(false),
          ],
        );
      },
    );
  }
}

/// [text]'s first [n] lines, and how many lines it has in all.
(String, int) _headLines(String text, int n) {
  var count = 1, cut = -1;
  for (var i = text.indexOf('\n'); i >= 0; i = text.indexOf('\n', i + 1)) {
    if (count == n) cut = i;
    count++;
  }
  return (cut < 0 ? text : text.substring(0, cut), count);
}

/// Whether [text] has no more than [n] lines, read no further than that.
bool _atMostLines(String text, int n) {
  var i = -1;
  for (var count = 1; ; count++) {
    i = text.indexOf('\n', i + 1);
    if (i < 0) return true;
    if (count >= n) return false;
  }
}

/// A /btw side question and its answer, set apart from the conversation.
class _BtwCard extends StatelessWidget {
  const _BtwCard(this.b);
  final Btw b;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return Padding(
      padding: EdgeInsets.only(left: _gutterOf(context)),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
        decoration: BoxDecoration(
          color: p.panel2,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: p.border),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.chat_bubble_outline, size: 13, color: p.muted),
                const SizedBox(width: 6),
                Text('/btw · 대화에 남지 않는 질문', style: TextStyle(fontSize: 11, color: p.muted)),
              ],
            ),
            const SizedBox(height: 6),
            Text(b.question, style: const TextStyle(fontWeight: FontWeight.w500)),
            const SizedBox(height: 6),
            if (b.asking)
              Row(
                children: [
                  const Spinner(),
                  const SizedBox(width: 8),
                  Text('답하는 중…', style: TextStyle(fontSize: 12, color: p.muted)),
                ],
              )
            else if (b.failed)
              Text('답을 받지 못했습니다. 터미널에서 확인하세요.', style: TextStyle(fontSize: 12, color: p.muted))
            else
              MarkdownText(b.answer),
          ],
        ),
      ),
    );
  }
}

/// Claude's markdown, with copyable code blocks and links that open.
class MarkdownText extends StatelessWidget {
  const MarkdownText(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final p = Palette.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 3),
      child: MarkdownBody(
        data: text,
        // Not selectable on its own: the chat around it selects as one, so
        // a selection can run across paragraphs and messages.
        styleSheet: MarkdownStyleSheet.fromTheme(t).copyWith(
          // The Markdown renderer fixes the paragraph strut to this style.
          // Leave room for inline code and its taller fallback glyphs.
          p: t.textTheme.bodyMedium?.copyWith(height: 1.65),
          // See-through: the selection highlight is drawn under the text, and
          // an opaque background would hide it.
          code: mono(context, size: 12.5).copyWith(
            height: kTextHeightNone,
            backgroundColor: p.text.withValues(alpha: 0.09),
          ),
          codeblockDecoration: BoxDecoration(
            color: p.code,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: p.border),
          ),
          codeblockPadding: const EdgeInsets.all(10),
          blockquoteDecoration: BoxDecoration(
            border: Border(left: BorderSide(color: p.border, width: 3)),
          ),
          a: TextStyle(color: p.accent),
          h1: t.textTheme.titleMedium?.copyWith(fontSize: 17),
          h2: t.textTheme.titleMedium,
          h3: t.textTheme.titleSmall,
          // Columns as wide as their content (up to a cap), the table scrolling
          // sideways: squeezed to fit, a wide table's cells were a few letters
          // wide, or none on a phone.
          tableColumnWidth: const _CappedColumnWidth(),
        ),
        builders: {'pre': _CodeBlockBuilder()},
        onTapLink: (text, href, title) {
          if (href == null) return;
          final uri = Uri.tryParse(href);
          final web = uri != null && const {'http', 'https', 'mailto'}.contains(uri.scheme);
          final mod = Os.macKeys
              ? HardwareKeyboard.instance.isMetaPressed
              : HardwareKeyboard.instance.isControlPressed;
          // localhost is the server's own: open it through the connection,
          // in the app (⌘/Ctrl-click: in the browser).
          final scope = PortScope.maybeOf(context);
          final conn = scope?.conn;
          final file = FileLink.parse(href, scope?.workingDirectory);
          if (conn != null && file != null) {
            guard(context, () => openFileLink(context, conn, file, session: scope?.sessionId));
            return;
          }
          final local = uri == null ? null : localLink(uri);
          if (conn != null && local != null && !conn.profile.local) {
            final (port, path) = local;
            guard(context, () => previewPort(context, conn, port, path: path, external: mod));
            return;
          }
          // A page opens in the app, beside the conversation (its toolbar
          // copies the address); ⌘/Ctrl-click opens it in the browser.
          if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https')) {
            guard(context, () => openPage(context, uri, external: mod));
            return;
          }
          if (web) {
            guard(context, () => openExternal(href)); // mailto:
            return;
          }
          Clipboard.setData(ClipboardData(text: href));
          showToast(context, '링크를 복사했습니다');
        },
      ),
    );
  }
}

/// A table column as wide as its widest cell, up to a readable measure;
/// longer cells wrap. An [IntrinsicColumnWidth] still, which is what has
/// flutter_markdown put the table in a sideways scroll.
class _CappedColumnWidth extends IntrinsicColumnWidth {
  const _CappedColumnWidth();

  static const _max = 320.0;

  @override
  double minIntrinsicWidth(Iterable<RenderBox> cells, double containerWidth) =>
      math.min(super.minIntrinsicWidth(cells, containerWidth), _max);

  @override
  double maxIntrinsicWidth(Iterable<RenderBox> cells, double containerWidth) =>
      math.min(super.maxIntrinsicWidth(cells, containerWidth), _max);
}

/// Fenced code blocks get a copy button.
class _CodeBlockBuilder extends MarkdownElementBuilder {
  @override
  bool isBlockElement() => true;

  @override
  Widget? visitElementAfterWithContext(
    BuildContext context,
    md.Element element,
    TextStyle? preferredStyle,
    TextStyle? parentStyle,
  ) {
    final code = element.children?.whereType<md.Element>().firstOrNull;
    final lang = code?.attributes['class']?.replaceFirst('language-', '');
    return _CodeBlock(element.textContent.replaceFirst(RegExp(r'\n$'), ''), lang: lang);
  }
}

class _CodeBlock extends StatefulWidget {
  const _CodeBlock(this.code, {this.lang});
  final String code;
  final String? lang;

  @override
  State<_CodeBlock> createState() => _CodeBlockState();
}

class _CodeBlockState extends State<_CodeBlock> {
  /// Lines shown until "모두 보기": a whole file in a fence was a reply tens
  /// of thousands of pixels tall, its copy button scrolled far away.
  static const _maxLines = 30;
  bool _copied = false;
  bool _all = false;
  late (String, int) _cut = _headLines(widget.code, _maxLines);

  @override
  void didUpdateWidget(_CodeBlock old) {
    super.didUpdateWidget(old);
    if (old.code != widget.code) _cut = _headLines(widget.code, _maxLines);
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.code));
    if (!mounted) return;
    setState(() => _copied = true);
    await Future<void>.delayed(const Duration(seconds: 2));
    if (mounted) setState(() => _copied = false);
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final style = mono(context, size: 12.5);
    final (head, count) = _cut;
    final long = count > _maxLines;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.symmetric(vertical: 4),
      decoration: BoxDecoration(
        color: p.code,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: p.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 2, 2, 0),
            child: Row(
              children: [
                Expanded(
                  child: Text(widget.lang ?? '', style: TextStyle(fontSize: 11, color: p.muted)),
                ),
                IconBtn(
                  icon: _copied ? Icons.check : Icons.content_copy,
                  tooltip: _copied ? '복사했습니다' : '복사',
                  size: 14,
                  color: _copied ? p.green : p.muted,
                  onPressed: _copy,
                ),
              ],
            ),
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: EdgeInsets.fromLTRB(10, 0, 10, long ? 2 : 10),
            child: Text(
              long && !_all ? head : widget.code,
              style: style.copyWith(height: kTextHeightNone),
              // Keep regular rows readable while allowing a fallback font
              // to increase the height of a line that needs extra room.
              strutStyle: StrutStyle.fromTextStyle(style),
            ),
          ),
          if (long)
            Padding(
              padding: const EdgeInsets.fromLTRB(6, 0, 6, 4),
              child: SelectionContainer.disabled(
                child: MoreButton(
                  start: true,
                  up: _all,
                  label: _all ? '접기' : '$count줄 모두 보기',
                  onTap: () => setState(() => _all = !_all),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _Thinking extends StatelessWidget {
  const _Thinking(this.e);
  final TimelineEvent e;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return _Expandable(
      header: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.psychology_outlined, size: 14, color: p.muted),
          const SizedBox(width: 6),
          Text('생각', style: TextStyle(fontSize: 12, color: p.muted)),
        ],
      ),
      body: Text(
        e.text,
        style: TextStyle(fontSize: 12, color: p.muted, fontStyle: FontStyle.italic),
      ),
    );
  }
}

class _AgentMessageNote extends StatelessWidget {
  const _AgentMessageNote(this.message);
  final Map message;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return _Expandable(
      header: Text('${message['from']} → ${message['to']}', style: mono(context, color: p.muted)),
      body: _AgentMessageBody(message),
    );
  }
}

class _AgentMessageBody extends StatelessWidget {
  const _AgentMessageBody(this.input);
  final Map input;

  @override
  Widget build(BuildContext context) {
    final text = input['message'] as String?;
    return _Clamped(
      text ?? (input['encrypted'] == true ? 'Codex 기록에 암호화된 본문만 있습니다.' : '기록에 메시지 본문이 없습니다.'),
      maxLines: 12,
      style: TextStyle(fontSize: 12.5, color: Palette.of(context).text),
    );
  }
}

class _Note extends StatelessWidget {
  const _Note({required this.icon, required this.text});
  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Beside the first line, however many there are.
          Container(
            width: _gutterOf(context),
            padding: const EdgeInsets.only(top: 2),
            alignment: Alignment.topCenter,
            child: Icon(icon, size: 14, color: p.muted),
          ),
          // A goal or a task's report can run to pages: two lines, the rest
          // on "더 보기" (a task's note may be its only copy of the result).
          Expanded(
            child: _Clamped(text, maxLines: 2, style: mono(context, color: p.muted)),
          ),
        ],
      ),
    );
  }
}

class _Summary extends StatelessWidget {
  const _Summary(this.e);
  final TimelineEvent e;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return _Expandable(
      header: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: _gutterOf(context),
            child: Icon(Icons.compress, size: 14, color: p.muted),
          ),
          Flexible(
            child: Text(
              '컨텍스트를 요약했습니다',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: mono(context, color: p.muted),
            ),
          ),
        ],
      ),
      body: Padding(
        padding: EdgeInsets.only(left: _gutterOf(context)),
        child: MarkdownText(e.text),
      ),
    );
  }
}

class _Run extends StatelessWidget {
  const _Run(this.it);
  final RunItem it;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final out = it.output;
    final multiline = it.e.text.contains('\n');
    final header = Row(
      children: [
        SizedBox(
          width: 18,
          child: it.shell
              ? Text(
                  '!',
                  style: mono(context, color: p.accent, weight: FontWeight.w600),
                )
              : Icon(Icons.chevron_right, size: 14, color: p.muted),
        ),
        Expanded(
          child: Text(
            it.e.text.split('\n').first,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: mono(context, color: p.text),
          ),
        ),
        if (it.running) ...[
          const SizedBox(width: 8),
          const Spinner(),
          const SizedBox(width: 6),
          Text('실행 중', style: TextStyle(fontSize: 11.5, color: p.muted)),
        ] else if (out != null) ...[
          const SizedBox(width: 8),
          Text(
            out.text.trim().isEmpty ? '출력 없음' : '${out.text.trimRight().split('\n').length}줄',
            style: mono(context, color: p.muted),
          ),
        ],
      ],
    );
    // Nothing more to show than the line itself.
    if (out == null && !multiline && !it.running) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(
          children: [
            SizedBox(width: _gutterOf(context) - 18),
            Expanded(child: header),
          ],
        ),
      );
    }
    // One card, like a tool call: the command on its bar, then the command
    // and what it printed in one block, as a terminal shows them.
    return _Expandable(
      card: true,
      open: it.running,
      header: header,
      body: ShellView(
        command: it.e.text,
        prompt: it.shell ? r'$ ' : '',
        output: out?.text,
        running: it.running,
        follow: it.running,
      ),
    );
  }
}

class _Block extends StatelessWidget {
  const _Block(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return Padding(
      padding: EdgeInsets.only(left: _gutterOf(context), top: 4),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: p.code,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: p.border),
        ),
        child: Text(text, style: mono(context, color: p.muted)),
      ),
    );
  }
}

class _Expandable extends StatefulWidget {
  const _Expandable({
    required this.header,
    required this.body,
    this.card = false,
    this.open = false,
    this.padding = EdgeInsets.zero,
    this.radius = rowRadius,
    this.inset = 0,
  });
  final Widget header;
  final Widget body;

  /// Inside the clickable area, around the header and the body of an
  /// inline block, so the hover fills a box drawn around it.
  final EdgeInsetsGeometry padding;

  /// The inline header's hover fill; none when a box around it clips it.
  final BorderRadius radius;

  /// How far an inline block's header sits in from its left edge, for the
  /// pinned header to line up.
  final double inset;

  /// A bordered card, its header a bar and its body below it, as tool
  /// calls show.
  final bool card;

  /// Open to begin with (and kept open: a command still running).
  final bool open;

  @override
  State<_Expandable> createState() => _ExpandableState();
}

class _ExpandableState extends State<_Expandable> with Foldable, AutomaticKeepAliveClientMixin {
  late bool _open = widget.open;
  bool _closedByUser = false;

  @override
  void didUpdateWidget(_Expandable old) {
    super.didUpdateWidget(old);
    if (widget.open && !old.open && !_closedByUser) _open = true;
  }

  // Keep the user's override when an open-by-default block leaves the viewport.
  @override
  bool get wantKeepAlive => _open || _closedByUser;

  void _set(bool open) {
    setState(() {
      _open = open;
      _closedByUser = !open && widget.open;
    });
    updateKeepAlive();
  }

  @override
  Widget foldHeader(BuildContext context) => widget.header;

  @override
  bool get foldCard => widget.card;

  @override
  double get foldInset => widget.card ? 11 : widget.inset;

  @override
  void fold() => _set(false);

  @override
  Widget build(BuildContext context) {
    super.build(context);
    if (widget.card) {
      final p = Palette.of(context);
      return Container(
        key: trackFold(_open),
        margin: const EdgeInsets.symmetric(vertical: 2),
        decoration: BoxDecoration(borderRadius: BorderRadius.circular(8)),
        // The border over the clipped content, or the content's corners
        // cut into its curve.
        foregroundDecoration: BoxDecoration(
          border: Border.all(color: p.border),
          borderRadius: BorderRadius.circular(8),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Material(
              color: p.panel,
              child: InkWell(
                onTap: () => _set(!_open),
                child: SizedBox(
                  height: 32,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    child: Row(
                      children: [
                        Expanded(child: widget.header),
                        const SizedBox(width: 6),
                        FoldChevron(open: _open, size: 16),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (_open) Container(color: p.code, padding: const EdgeInsets.fromLTRB(10, 8, 10, 10), child: widget.body),
          ],
        ),
      );
    }
    return Column(
      key: trackFold(_open),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Material(
          type: MaterialType.transparency,
          borderRadius: widget.radius,
          child: InkWell(
            borderRadius: widget.radius,
            onTap: () => _set(!_open),
            child: Padding(
              padding: widget.padding.add(const EdgeInsets.symmetric(vertical: 4)),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(child: widget.header),
                  const SizedBox(width: 4),
                  FoldChevron(open: _open),
                ],
              ),
            ),
          ),
        ),
        if (_open) Padding(padding: widget.padding.add(const EdgeInsets.only(bottom: 4)), child: widget.body),
      ],
    );
  }
}

/// One-line description of a tool call.
String toolSummary(String? name, Map<String, dynamic>? input) {
  final i = input ?? const {};
  String s(String k) => (i[k] ?? '').toString();
  final v = switch (name) {
    'Bash' => s('command'),
    'Read' ||
    'Write' ||
    'Edit' ||
    'MultiEdit' ||
    'NotebookEdit' => shortPath(s('file_path').isNotEmpty ? s('file_path') : s('notebook_path')),
    // Codex's patches: a file updated (perhaps moved) or deleted.
    'ApplyPatch' => shortPath(s('file_path')) + (s('move_path').isNotEmpty ? ' → ${shortPath(s('move_path'))}' : ''),
    'ImageGeneration' => s('prompt'),
    'Glob' || 'Grep' => '"${s('pattern')}"${s('path').isNotEmpty ? ' in ${shortPath(s('path'))}' : ''}',
    'WebFetch' => s('url'),
    'WebSearch' => s('query'),
    'Task' || 'Agent' => s('description'),
    // Codex's subagent tools.
    'AgentWait' => '서브에이전트를 기다립니다',
    'AgentList' => '서브에이전트 목록',
    'AgentMessage' => '→ ${s('to')}',
    'AgentStop' => '${s('to')} 멈춤',
    'Workflow' => workflowName(i),
    'TodoWrite' => '${(i['todos'] as List?)?.length ?? 0}개 항목',
    'AskUserQuestion' => ((i['questions'] as List?)?.firstOrNull as Map?)?['question']?.toString() ?? '',
    _ => i.values.whereType<String>().firstOrNull ?? '',
  };
  return v.replaceAll('\n', ' ');
}

String shortPath(String p) {
  final parts = p.split('/');
  return parts.length > 4 ? '…/${parts.sublist(parts.length - 3).join('/')}' : p;
}

/// Lines added and removed by an edit, ignoring the unchanged head and tail.
(int, int) diffCounts(String oldText, String newText) {
  final a = oldText.split('\n'), b = newText.split('\n');
  var head = 0;
  while (head < a.length && head < b.length && a[head] == b[head]) {
    head++;
  }
  var tail = 0;
  while (tail < a.length - head && tail < b.length - head && a[a.length - 1 - tail] == b[b.length - 1 - tail]) {
    tail++;
  }
  return (b.length - head - tail, a.length - head - tail);
}

/// The lines of a file's text; its last line's newline ends it, as git
/// counts them.
int _lines(String c) {
  if (c.isEmpty) return 0;
  return '\n'.allMatches(c.endsWith('\n') ? c.substring(0, c.length - 1) : c).length + 1;
}

/// Lines a unified diff adds and removes (its "+++" and "---" headers left
/// out).
(int, int) unifiedDiffCounts(String diff) {
  var add = 0, del = 0;
  for (final l in diff.split('\n')) {
    if (l.startsWith('+++') || l.startsWith('---')) continue;
    if (l.startsWith('+')) add++;
    if (l.startsWith('-')) del++;
  }
  return (add, del);
}

/// Lines a tool call adds and removes, for Edit, MultiEdit and Write, and
/// Codex's ApplyPatch.
(int, int)? toolLineCounts(String? name, Map<String, dynamic>? input) {
  final i = input ?? const {};
  switch (name) {
    case 'Edit':
      return diffCounts('${i['old_string'] ?? ''}', '${i['new_string'] ?? ''}');
    case 'MultiEdit':
      var add = 0, del = 0;
      for (final e in (i['edits'] as List? ?? const [])) {
        if (e is Map) {
          final (a, d) = diffCounts('${e['old_string'] ?? ''}', '${e['new_string'] ?? ''}');
          add += a;
          del += d;
        }
      }
      return (add, del);
    case 'Write':
      return (_lines('${i['content'] ?? ''}'), 0);
    case 'ApplyPatch':
      if (i['delete'] == true) return (0, _lines('${i['content'] ?? ''}'));
      return unifiedDiffCounts('${i['diff'] ?? ''}');
  }
  return null;
}

/// [toolLineCounts] of a call, worked out once per event: a header is
/// built again whenever the session's agents or runs change, and a big
/// edit's count goes over all its text.
final _countsOf = Expando<((int, int)?,)>('toolLineCounts');

(int, int)? _cachedLineCounts(TimelineEvent? use) {
  if (use == null) return null;
  return (_countsOf[use] ??= (toolLineCounts(use.toolName, use.input),)).$1;
}

/// Lines of a tool's result, worked out once per event.
final _resultLines = Expando<int>('resultLines');

int _cachedResultLines(TimelineEvent result) => _resultLines[result] ??= '\n'.allMatches(result.text).length + 1;

/// A tool call as one log row; tapping shows its input and output.
class ToolRow extends StatefulWidget {
  const ToolRow({super.key, this.use, this.result});
  final TimelineEvent? use;
  final TimelineEvent? result;

  @override
  State<ToolRow> createState() => _ToolRowState();
}

class _ToolRowState extends State<ToolRow> with Foldable, AutomaticKeepAliveClientMixin {
  late bool _open = _defaultOpen();
  bool _changedByUser = false;

  // Keep a manually folded row if recreating it would open it again.
  @override
  bool get wantKeepAlive =>
      _open ? isDesktop || _changedByUser : _changedByUser && _defaultOpen();

  void _set(bool open) {
    setState(() {
      _open = open;
      _changedByUser = true;
    });
    updateKeepAlive();
  }

  bool _defaultOpen() {
    final u = widget.use;
    if (u == null) return false;
    if (u.toolName == 'TodoWrite') return true;
    if (u.toolName == 'Edit') return _atMostLines('${u.input?['old_string'] ?? ''}', 12);
    if (u.toolName == 'ApplyPatch') {
      final diff = '${u.input?['diff'] ?? ''}';
      return u.input?['delete'] != true && diff.isNotEmpty && _atMostLines(diff.trimRight(), 12);
    }
    return false;
  }

  /// The subagent an Agent call started, as the session knows it.
  AgentInfo? _agent(BuildContext context) => const {'Task', 'Agent'}.contains(widget.use?.toolName)
      ? ChatActions.of(context)?.agentFor(widget.use?.toolUseId)
      : null;

  /// The bar's row; [pinned] (drawn again at the top while the opened
  /// row runs past it) leaves out the image button and the chevron.
  Widget _header(BuildContext context, {bool pinned = false}) => LayoutBuilder(
    // The run's and the subagent's status take the width they need (up to
    // 45% of the bar) and the summary the rest, so the bar's end stays at
    // its right edge: as two Flexibles they split the room evenly and a
    // short status left the rest of its half empty before the chevron.
    builder: (context, box) => _headerRow(context, pinned: pinned, statusMax: box.maxWidth * 0.45),
  );

  Row _headerRow(BuildContext context, {required bool pinned, required double statusMax}) {
    final p = Palette.of(context);
    final use = widget.use, result = widget.result;
    final failed = result?.isError ?? false;
    final running = use != null && result == null;
    final counts = _cachedLineCounts(use);
    final agent = _agent(context);
    final run = widget.use?.toolName == 'Workflow' ? ChatActions.of(context)?.workflowFor(widget.use?.toolUseId) : null;
    final meta = switch (use?.toolName) {
      'Read' ||
      'Bash' ||
      'Grep' ||
      'Glob' when result != null && !failed => result.text.isEmpty ? '' : '${_cachedResultLines(result)}줄',
      _ => '',
    };
    // Its type and the model it runs on: "Explore · Opus 5.6".
    final type = [?agent?.type, ?agent?.modelName].where((s) => s.isNotEmpty).join(' · ');
    // How the run or the subagent is doing, at the bar's end.
    final Widget? status = run != null
        // The run as the terminal shows it: agents, time, tokens, phase.
        ? Ticking(
            on: run.running,
            builder: (_) => Text(
              [
                runLine(run),
                if (run.running && run.phase != null) run.phase!,
                if (!run.running) runStatus(run),
              ].join(' · '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11.5, color: run.running ? p.accent : p.muted),
            ),
          )
        : agent != null
        // What the subagent does now, or how much it did.
        ? Builder(
            builder: (context) {
              final text = agent.running
                  ? (agent.activity?.isNotEmpty ?? false ? agent.activity! : '실행 중')
                  : agent.stopped
                  ? '중지됨 · 도구 ${agent.tools}번'
                  : agent.failed
                  ? '실패 · 도구 ${agent.tools}번'
                  : '도구 ${agent.tools}번';
              return Tooltip(
                message: text,
                waitDuration: rowTooltipWait,
                child: Text(
                  text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11.5, color: agent.running ? p.accent : p.muted),
                ),
              );
            },
          )
        : null;
    final summary = Text(
      toolSummary(use?.toolName, use?.input),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: mono(context),
    );
    return Row(
      children: [
        SizedBox(
          width: 14,
          child: run != null
              ? RunMark(run, size: 11)
              : running
              ? const Spinner()
              : Text(failed ? '✗' : '✓', style: mono(context, color: failed ? p.red : p.green)),
        ),
        const SizedBox(width: 6),
        ConstrainedBox(
          // A third of a narrow bar at most, so the rest still fits.
          constraints: BoxConstraints(maxWidth: math.min(160, statusMax * 0.75)),
          child: Text(
            use?.toolName ?? '결과',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: mono(context, color: p.muted),
          ),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: type.isEmpty && status == null
              ? summary
              // The agent's type, the summary and the status share what is
              // left, each held to a part of it, so on a phone or in a
              // narrow pane they end in "…" rather than push the chevron off.
              : LayoutBuilder(
                  builder: (context, box) {
                    final w = box.maxWidth;
                    final pill = type.isNotEmpty && w >= 120;
                    final showStatus = status != null && w >= 24;
                    final pillWidget = Pill(type, color: p.accent, bold: false);
                    return Row(
                      children: [
                        if (pill) ...[
                          ConstrainedBox(
                            constraints: BoxConstraints(maxWidth: w * 0.3),
                            child: type.length > 32
                                ? pillWidget
                                : Tooltip(message: type, waitDuration: rowTooltipWait, child: pillWidget),
                          ),
                          const SizedBox(width: 6),
                        ],
                        Expanded(child: summary),
                        if (showStatus) ...[
                          const SizedBox(width: 8),
                          ConstrainedBox(
                            constraints: BoxConstraints(maxWidth: math.min(statusMax, w * (pill ? 0.45 : 0.6))),
                            child: status,
                          ),
                        ],
                      ],
                    );
                  },
                ),
        ),
        if (counts != null && (counts.$1 > 0 || counts.$2 > 0)) ...[
          const SizedBox(width: 8),
          if (counts.$1 > 0) Text('+${counts.$1}', style: mono(context, color: p.green)),
          if (counts.$2 > 0) ...[const SizedBox(width: 4), Text('−${counts.$2}', style: mono(context, color: p.red))],
        ] else if (meta.isNotEmpty) ...[
          const SizedBox(width: 8),
          Text(meta, style: mono(context, color: p.muted)),
        ],
        if (!pinned) ...[
          if (_readImage(context) case final open?) ...[
            const SizedBox(width: 4),
            IconBtn(icon: Icons.image_outlined, tooltip: '이미지 보기', size: 15, color: p.accent, onPressed: open),
          ],
          const SizedBox(width: 6),
          FoldChevron(open: _open, size: 16),
        ],
      ],
    );
  }

  /// The image a successful Read opened, if any, and how to look at it.
  String? _imagePath() {
    final u = widget.use;
    final path = u?.input?['file_path'];
    if (u?.toolName != 'Read' || path is! String || (widget.result?.isError ?? true)) return null;
    return attachKind(path) == AttachKind.image ? path : null;
  }

  /// Names this call among others that read the same path.
  String get _readAt => widget.use?.toolUseId ?? '${(widget.use ?? widget.result)!.seq}';

  VoidCallback? _readImage(BuildContext context) {
    final path = _imagePath();
    final read = AttachmentScope.of(context)?.read;
    if (path == null || read == null) return null;
    return () => showAttachment(context, path.split('/').last, () => read(path, _readAt));
  }

  @override
  Widget foldHeader(BuildContext context) => _header(context, pinned: true);

  @override
  bool get foldCard => true;

  @override
  void fold() => _set(false);

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final p = Palette.of(context);
    final use = widget.use, result = widget.result;
    final failed = result?.isError ?? false;
    return Container(
      key: trackFold(_open),
      margin: const EdgeInsets.symmetric(vertical: 2),
      decoration: BoxDecoration(borderRadius: BorderRadius.circular(8)),
      // The border over the clipped content, or the content's corners
      // cut into its curve.
      foregroundDecoration: BoxDecoration(
        border: Border.all(color: failed ? p.red.withValues(alpha: 0.4) : p.border),
        borderRadius: BorderRadius.circular(8),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Material(
            color: p.panel,
            child: InkWell(
              onTap: () => _set(!_open),
              child: SizedBox(
                height: 32,
                child: Padding(padding: const EdgeInsets.symmetric(horizontal: 10), child: _header(context)),
              ),
            ),
          ),
          if (_open)
            Container(
              color: p.code,
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (use?.toolName == 'Bash' && '${use!.input?['description'] ?? ''}'.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Text('${use.input!['description']}', style: TextStyle(fontSize: 12, color: p.muted)),
                    ),
                  if (use?.toolName == 'Bash')
                    // The command and its output in one block, as a terminal shows them.
                    ShellView(
                      command: '${use!.input?['command'] ?? ''}',
                      output: result?.text,
                      error: failed,
                      truncated: result?.truncated ?? false,
                      running: result == null,
                    )
                  else if (use != null)
                    ToolInputView(name: use.toolName, input: use.input ?? const {}, id: use.toolUseId ?? '${use.seq}'),
                  if ((_agent(context), ChatActions.of(context)?.onOpenAgent) case (final a?, final open?))
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: OutlinedButton.icon(
                          onPressed: () => open(a),
                          icon: Icon(a.running ? Icons.visibility_outlined : Icons.history, size: 15),
                          label: Text(a.running ? '진행 상황 보기' : '에이전트 기록 보기'),
                        ),
                      ),
                    ),
                  if (use?.toolName == 'Bash')
                    const SizedBox.shrink()
                  else if ((_imagePath(), AttachmentScope.of(context)?.read) case (final path?, final read?))
                    Container(
                      alignment: Alignment.centerLeft,
                      padding: const EdgeInsets.only(top: 8),
                      child: FileThumb(
                        name: path.split('/').last,
                        cacheKey: 'read:$_readAt:$path',
                        load: () => read(path, _readAt),
                      ),
                    )
                  else if ((
                        ChatActions.of(context)?.workflowFor(use?.toolUseId),
                        ChatActions.of(context)?.onOpenWorkflow,
                      )
                      case (final r?, final open?)) ...[
                    const SizedBox(height: 8),
                    RunBar(r),
                    const SizedBox(height: 8),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: OutlinedButton.icon(
                        onPressed: () => open(r),
                        icon: const Icon(Icons.account_tree_outlined, size: 15),
                        label: Text('단계와 에이전트 ${r.total}개 보기'),
                      ),
                    ),
                  ]
                  // The launch text (ids and paths) says nothing the run does not.
                  else if (result != null && use?.toolName != 'TodoWrite' && !_routine(use, result)) ...[
                    if (use != null) const SizedBox(height: 8),
                    _ResultText(result),
                  ],
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// Tool input, shown the way each tool is best read.
class ToolInputView extends StatelessWidget {
  const ToolInputView({super.key, required this.name, required this.input, this.id = ''});
  final String? name;
  final Map<String, dynamic> input;

  /// Names the call (its tool use id), for its long lists' folds.
  final String id;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    String s(String k) => (input[k] ?? '').toString();
    switch (name) {
      case 'Bash':
        return _Code(r'$ ' + s('command'));
      case 'Edit':
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _Path(s('file_path'), note: input['replace_all'] == true ? '모두 바꾸기' : null),
            DiffView(oldText: s('old_string'), newText: s('new_string')),
          ],
        );
      case 'MultiEdit':
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _Path(s('file_path')),
            // Its first edits, the rest on "N개 더 보기": each diff is cut,
            // but fifty of them were not.
            ClampedColumn(
              id: 'multiedit:$id',
              visible: 3,
              children: [
                for (final e in (input['edits'] as List? ?? const []))
                  if (e is Map)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: DiffView(oldText: '${e['old_string'] ?? ''}', newText: '${e['new_string'] ?? ''}'),
                    ),
              ],
            ),
          ],
        );
      case 'Write':
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [_Path(s('file_path')), _Code(s('content'), maxLines: 30)],
        );
      case 'ApplyPatch':
        if (input['delete'] == true) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _Path(s('file_path'), note: '삭제'),
              if (s('content').isNotEmpty) _Code(s('content'), maxLines: 30),
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _Path(s('file_path'), note: s('move_path').isNotEmpty ? '→ ${s('move_path')}' : null),
            UnifiedDiffView(diff: s('diff')),
          ],
        );
      case 'Read':
        final from = input['offset'], count = input['limit'];
        return _Path(
          s('file_path'),
          note: from is num || count is num
              ? [if (from is num) '$from줄부터', if (count is num) '$count줄'].join(' · ')
              : null,
        );
      case 'Grep':
        return _Fields([
          ('찾기', s('pattern'), true),
          ('위치', s('path'), true),
          ('파일', [s('glob'), s('type')].where((x) => x.isNotEmpty).join(' · '), true),
          (
            '옵션',
            [
              if (input['-i'] == true) '대소문자 무시',
              if (input['multiline'] == true) '여러 줄',
              if (s('output_mode').isNotEmpty) s('output_mode'),
              for (final k in const ['-A', '-B', '-C'])
                if (input[k] is num) '$k ${input[k]}',
              if (input['head_limit'] is num) '최대 ${input['head_limit']}개',
            ].join(' · '),
            false,
          ),
        ]);
      case 'Glob':
        return _Fields([('패턴', s('pattern'), true), ('위치', s('path'), true)]);
      case 'WebFetch':
        return _Fields([('주소', s('url'), true), ('질문', s('prompt'), false)]);
      case 'WebSearch':
        return _Fields([
          ('검색', s('query'), false),
          ('사이트', [for (final d in input['allowed_domains'] as List? ?? const []) '$d'].join(', '), true),
        ]);
      case 'TodoWrite':
        // Opened by default: a list of a hundred is held to its first rows.
        return ClampedColumn(
          id: 'todo:$id',
          visible: 8,
          children: [
            for (final todo in (input['todos'] as List? ?? const []))
              if (todo is Map) TodoLine(todo),
          ],
        );
      case 'AgentMessage':
        return _AgentMessageBody(input);
      case 'Task' || 'Agent':
        // Codex keeps its subagents' tasks encrypted: no prompt to show.
        if (s('prompt').isEmpty) return const SizedBox.shrink();
        return _Clamped(s('prompt'), maxLines: 12, style: TextStyle(fontSize: 12, color: p.muted));
      case 'Workflow':
        final script = s('script');
        final (_, description, phases) = workflowMeta(script);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (description.isNotEmpty)
              _Clamped(description, maxLines: 6, style: TextStyle(fontSize: 12.5, color: p.text)),
            if (phases.isNotEmpty) ...[
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  for (final (i, ph) in phases.indexed)
                    Pill('${i + 1}. $ph', color: p.muted, background: p.panel2, bold: false),
                ],
              ),
            ],
            if (script.isNotEmpty) ...[
              const SizedBox(height: 8),
              _Code(script, maxLines: 6),
            ] else if (s('scriptPath').isNotEmpty || s('name').isNotEmpty)
              Text(s('scriptPath').isNotEmpty ? s('scriptPath') : s('name'), style: mono(context, color: p.muted)),
          ],
        );
    }
    // Anything else (MCP tools and the like): its fields, one by one.
    return _Fields([
      for (final MapEntry(:key, :value) in input.entries)
        (
          key,
          value is String ? value : const JsonEncoder.withIndent('  ').convert(value),
          value is! String || !value.contains(' ') || value.contains('\n'),
        ),
    ]);
  }
}

/// Whether [result] says no more than that [use] went as asked ("The file
/// has been updated"): not worth showing under the diff.
bool _routine(TimelineEvent? use, TimelineEvent result) =>
    !result.isError &&
    (use?.toolName == 'AgentMessage' && result.text.trim().isEmpty ||
        const {'Edit', 'MultiEdit', 'Write', 'NotebookEdit', 'ApplyPatch'}.contains(use?.toolName) &&
            result.text.split('\n').length <= 2);

/// A tool's input as labelled fields; empty ones are left out. A field in
/// code type is a path, a pattern or the like.
class _Fields extends StatelessWidget {
  const _Fields(this.fields);
  final List<(String, String, bool)> fields;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final shown = [
      for (final f in fields)
        if (f.$2.trim().isNotEmpty) f,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (label, value, code) in shown)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 64,
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: p.muted),
                  ),
                ),
                Expanded(
                  child: code
                      ? _Code(value, maxLines: 12)
                      : _Clamped(value, maxLines: 6, style: const TextStyle(fontSize: 12.5)),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

/// One TodoWrite item: done, in progress or pending.
class TodoLine extends StatelessWidget {
  const TodoLine(this.todo, {super.key});
  final Map todo;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final status = todo['status'];
    final (glyph, color) = switch (status) {
      'completed' => ('✓', p.green),
      'in_progress' => ('◐', p.accent),
      _ => ('○', p.muted),
    };
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 18,
            child: Text(glyph, style: TextStyle(color: color)),
          ),
          Expanded(
            child: Text(
              '${todo['content'] ?? todo['activeForm'] ?? ''}',
              style: TextStyle(
                color: status == 'completed' ? p.muted : p.text,
                decoration: status == 'completed' ? TextDecoration.lineThrough : null,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Path extends StatelessWidget {
  const _Path(this.path, {this.note});
  final String path;

  /// How the tool was asked to go about it ("lines 10 on", "replace all").
  final String? note;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Text.rich(
        TextSpan(
          children: [
            TextSpan(
              text: path,
              style: mono(context, color: p.accent),
            ),
            if (note != null && note!.isNotEmpty)
              TextSpan(
                text: '  $note',
                style: TextStyle(fontSize: 11.5, color: p.muted),
              ),
          ],
        ),
      ),
    );
  }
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

  /// Its first lines and how many it has, worked out once per text.
  late (String, int) _cut = _headLines(widget.text, widget.maxLines);

  @override
  void didUpdateWidget(_Code old) {
    super.didUpdateWidget(old);
    if (old.text != widget.text || old.maxLines != widget.maxLines) _cut = _headLines(widget.text, widget.maxLines);
  }

  @override
  Widget build(BuildContext context) {
    final (head, count) = _cut;
    final cut = !_all && count > widget.maxLines;
    final shown = cut ? head : widget.text;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Text(shown, style: mono(context)),
        ),
        if (cut || _all)
          SelectionContainer.disabled(
            child: MoreButton(
              start: true,
              up: _all,
              label: _all ? '접기' : '$count줄 모두 보기',
              onTap: () => setState(() => _all = !_all),
            ),
          ),
      ],
    );
  }
}

/// A shell command and what it printed, in one block the way a terminal
/// shows them: the command after its prompt, the output right below.
class ShellView extends StatefulWidget {
  const ShellView({
    super.key,
    required this.command,
    this.prompt = r'$ ',
    this.output,
    this.error = false,
    this.truncated = false,
    this.running = false,
    this.follow = false,
    this.boxed = false,
    this.maxLines = 30,
  });
  final String command;
  final String prompt;

  /// Null while there is none yet.
  final String? output;
  final bool error;

  /// sailboat cut the output short.
  final bool truncated;
  final bool running;

  /// Scrolls to keep the end in view, for output still coming.
  final bool follow;

  /// Draws its own box (inside a tool row, the row is the box).
  final bool boxed;
  final int maxLines;

  @override
  State<ShellView> createState() => _ShellViewState();
}

class _ShellViewState extends State<ShellView> {
  bool _all = false;

  /// Command lines shown until "모두 보기": a heredoc of thousands was a
  /// row as tall.
  static const _commandLines = 8;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final style = mono(context);
    final out = widget.output?.trimRight();
    final lines = out?.split('\n') ?? const <String>[];
    final cut = !widget.follow && !_all && lines.length > widget.maxLines;
    final shown = cut ? lines.take(widget.maxLines).join('\n') : out;
    final command = widget.command.trimRight().split('\n');
    final cutCommand = !widget.follow && !_all && command.length > _commandLines;
    final cmd = cutCommand ? command.take(_commandLines) : command;
    Widget text = Text.rich(
      TextSpan(
        children: [
          for (final (i, l) in cmd.indexed) ...[
            if (i > 0) const TextSpan(text: '\n'),
            TextSpan(
              text: i == 0 ? widget.prompt : ' ' * widget.prompt.length,
              style: TextStyle(color: p.accent),
            ),
            TextSpan(
              text: l,
              style: TextStyle(color: p.text),
            ),
          ],
          if (cutCommand)
            TextSpan(
              text: '\n${' ' * widget.prompt.length}…',
              style: TextStyle(color: p.idle),
            ),
          if (out != null) ...[
            const TextSpan(text: '\n'),
            if (out.isEmpty && !widget.running)
              TextSpan(
                text: '(출력 없음)',
                style: TextStyle(color: p.idle),
              )
            else
              TextSpan(
                text: shown,
                style: TextStyle(color: widget.error ? p.red : p.muted),
              ),
          ],
        ],
      ),
      style: style,
    );
    text = SingleChildScrollView(scrollDirection: Axis.horizontal, child: text);
    if (widget.follow) {
      text = ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 220),
        child: SingleChildScrollView(reverse: true, child: text),
      );
    }
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        text,
        if (cut || cutCommand || _all)
          SelectionContainer.disabled(
            child: MoreButton(
              start: true,
              up: _all,
              label: _all
                  ? '접기'
                  : '${[if (cutCommand) '명령 ${command.length}줄', if (cut) '출력 ${lines.length}줄'].join(' · ')} 모두 보기',
              onTap: () => setState(() => _all = !_all),
            ),
          ),
        if (widget.truncated) Text('서버에서 출력을 잘랐습니다', style: TextStyle(fontSize: 11, color: p.muted)),
      ],
    );
    if (!widget.boxed) return body;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: p.code,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: p.border),
      ),
      child: body,
    );
  }
}

class _ResultText extends StatelessWidget {
  const _ResultText(this.e);
  final TimelineEvent e;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DefaultTextStyle.merge(
          style: TextStyle(color: e.isError ? p.red : p.muted),
          child: _Code(e.text.isEmpty ? '(출력 없음)' : e.text, maxLines: 15),
        ),
        if (e.truncated) Text('서버에서 출력을 잘랐습니다', style: TextStyle(fontSize: 11, color: p.muted)),
      ],
    );
  }
}

/// A minimal line diff: removed lines on red, added on green.
class DiffView extends StatefulWidget {
  const DiffView({super.key, required this.oldText, required this.newText});
  final String oldText;
  final String newText;

  @override
  State<DiffView> createState() => _DiffViewState();
}

class _DiffViewState extends State<DiffView> with _DiffLines<DiffView> {
  @override
  void didUpdateWidget(DiffView old) {
    super.didUpdateWidget(old);
    if (old.oldText != widget.oldText || old.newText != widget.newText) resetLines();
  }

  @override
  List<(String, _LineKind)> computeLines() {
    final a = widget.oldText.split('\n'), b = widget.newText.split('\n');
    var head = 0;
    while (head < a.length && head < b.length && a[head] == b[head]) {
      head++;
    }
    var tail = 0;
    while (tail < a.length - head && tail < b.length - head && a[a.length - 1 - tail] == b[b.length - 1 - tail]) {
      tail++;
    }
    return [
      for (final l in a.sublist(0, head)) ('  $l', _LineKind.same),
      for (final l in a.sublist(head, a.length - tail)) ('- $l', _LineKind.removed),
      for (final l in b.sublist(head, b.length - tail)) ('+ $l', _LineKind.added),
      for (final l in a.sublist(a.length - tail)) ('  $l', _LineKind.same),
    ];
  }

  @override
  Widget build(BuildContext context) => buildLines(context);
}

/// A unified diff as it is written (Codex's patches): added lines on
/// green, removed on red, the hunks' "@@" lines dimmed.
class UnifiedDiffView extends StatefulWidget {
  const UnifiedDiffView({super.key, required this.diff});
  final String diff;

  @override
  State<UnifiedDiffView> createState() => _UnifiedDiffViewState();
}

class _UnifiedDiffViewState extends State<UnifiedDiffView> with _DiffLines<UnifiedDiffView> {
  @override
  void didUpdateWidget(UnifiedDiffView old) {
    super.didUpdateWidget(old);
    if (old.diff != widget.diff) resetLines();
  }

  @override
  List<(String, _LineKind)> computeLines() {
    final lines = widget.diff.endsWith('\n')
        ? widget.diff.substring(0, widget.diff.length - 1).split('\n')
        : widget.diff.split('\n');
    return [
      for (final l in lines)
        if (l.startsWith('+') && !l.startsWith('+++'))
          (l, _LineKind.added)
        else if (l.startsWith('-') && !l.startsWith('---'))
          (l, _LineKind.removed)
        else
          (l, _LineKind.same),
    ];
  }

  @override
  Widget build(BuildContext context) => buildLines(context);
}

enum _LineKind { same, removed, added }

/// A diff's lines: its first 60, then all of them on "모두 보기". Up to 60
/// show as a row each; more as one text over a band of color for each run
/// of removed or added lines, one paragraph however long, laid out again
/// only when its lines change (rows sized together for the widest cost
/// every rebuild of a diff of thousands as much as the first).
mixin _DiffLines<T extends StatefulWidget> on State<T> {
  static const _cut = 60;

  /// A minified file's line ends in "…" here: the copy has all of it.
  static const _maxChars = 2000;

  bool _all = false;
  List<(String, _LineKind)>? _lines;

  /// What [_span] and [_bands] were drawn for: the palette and the lines shown.
  (Palette, int)? _drawn;
  InlineSpan? _span;
  List<(int, int, Color)> _bands = const [];

  List<(String, _LineKind)> computeLines();

  void resetLines() {
    _lines = null;
    _drawn = null;
  }

  void _draw(Palette p, List<(String, _LineKind)> lines, int shown) {
    final spans = <InlineSpan>[];
    final bands = <(int, int, Color)>[];
    final buf = StringBuffer();
    Color? fg;
    void flush() {
      if (buf.isEmpty) return;
      spans.add(
        TextSpan(
          text: buf.toString(),
          style: TextStyle(color: fg),
        ),
      );
      buf.clear();
    }

    for (var i = 0; i < shown; i++) {
      final (raw, kind) = lines[i];
      final color = kind == _LineKind.same ? p.muted : p.text;
      if (color != fg) {
        flush();
        fg = color;
      }
      if (i > 0) buf.write('\n');
      // An empty line still takes its height, so every band lines up.
      buf.write(raw.isEmpty ? ' ' : _clip(raw));
      final bg = switch (kind) {
        _LineKind.removed => p.delBg,
        _LineKind.added => p.addBg,
        _LineKind.same => null,
      };
      if (bg != null) {
        if (bands.isNotEmpty && bands.last.$2 == i && bands.last.$3 == bg) {
          bands.last = (bands.last.$1, i + 1, bg);
        } else {
          bands.add((i, i + 1, bg));
        }
      }
    }
    flush();
    _span = TextSpan(children: spans);
    _bands = bands;
    _drawn = (p, shown);
  }

  Widget buildLines(BuildContext context) {
    final p = Palette.of(context);
    final lines = _lines ??= computeLines();
    final long = lines.length > _cut;
    final shown = long && !_all ? _cut : lines.length;
    final diff = shown <= _cut ? _rows(context, p, lines, shown) : _paragraph(context, p, lines, shown);
    if (!long) return diff;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        diff,
        SelectionContainer.disabled(
          child: MoreButton(
            start: true,
            up: _all,
            label: _all ? '접기' : '${lines.length}줄 모두 보기',
            onTap: () => setState(() => _all = !_all),
          ),
        ),
      ],
    );
  }

  static String _clip(String line) => line.length > _maxChars ? '${line.substring(0, _maxChars)}…' : line;

  Widget _rows(BuildContext context, Palette p, List<(String, _LineKind)> lines, int shown) => ClipRRect(
    borderRadius: BorderRadius.circular(6),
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
                for (final (line, kind) in lines.take(shown))
                  Container(
                    color: switch (kind) {
                      _LineKind.removed => p.delBg,
                      _LineKind.added => p.addBg,
                      _LineKind.same => null,
                    },
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: Text(_clip(line), style: mono(context, color: kind == _LineKind.same ? p.muted : p.text)),
                  ),
              ],
            ),
          ),
        ),
      ),
    ),
  );

  Widget _paragraph(BuildContext context, Palette p, List<(String, _LineKind)> lines, int shown) {
    if (_drawn case (final dp, final ds) when identical(dp, p) && ds == shown) {
      // Drawn already: the same span, so the paragraph is not laid out again.
    } else {
      _draw(p, lines, shown);
    }
    final style = mono(context);
    return ClipRRect(
      borderRadius: BorderRadius.circular(6),
      child: LayoutBuilder(
        builder: (context, box) => SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: ConstrainedBox(
            // The bands span the full width even when the text is short.
            constraints: BoxConstraints(minWidth: box.maxWidth),
            child: CustomPaint(
              painter: _BandPainter(_bands, shown),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Text.rich(
                  _span!,
                  style: style,
                  softWrap: false,
                  // Every line the same height, whatever font a glyph falls
                  // back to, so the bands sit under their lines.
                  strutStyle: StrutStyle.fromTextStyle(style, forceStrutHeight: true),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The colored bands under a diff's lines, [rows] lines of equal height.
class _BandPainter extends CustomPainter {
  _BandPainter(this.bands, this.rows);
  final List<(int, int, Color)> bands;
  final int rows;

  @override
  void paint(Canvas canvas, Size size) {
    if (rows == 0) return;
    final h = size.height / rows;
    final paint = Paint();
    for (final (from, to, color) in bands) {
      canvas.drawRect(Rect.fromLTRB(0, from * h, size.width, to * h), paint..color = color);
    }
  }

  @override
  bool shouldRepaint(_BandPainter old) => !identical(old.bands, bands) || old.rows != rows;
}

/// The conversation, newest at the bottom, with [older] above the oldest
/// item. Rows are found by key, not position, so a new message at the
/// bottom does not hand an opened row's state to its neighbour.
class TimelineList extends StatefulWidget {
  const TimelineList({super.key, required this.items, this.controller, this.padding, this.older});
  final List<TimelineItem> items;
  final ScrollController? controller;
  final EdgeInsetsGeometry? padding;
  final Widget? older;

  @override
  State<TimelineList> createState() => _TimelineListState();
}

class _TimelineListState extends State<TimelineList> {
  /// Each item's row by its seq, kept while the item shows the same: a row
  /// given the same widget again is not rebuilt, so a long chat does not lay
  /// out and parse its markdown again whenever anything about the session
  /// changes. The items are made anew on every revision, so an item counts
  /// as the same when it holds the same events.
  final _rows = <int, (TimelineItem, Widget)>{};
  List<TimelineItem>? _indexedHistory;
  Map<int, int> _positions = {};

  /// The items shown while a mouse button is down, as they were when it
  /// went down. A reply streaming in would move the text from under a drag
  /// selecting it, and scrolled up, the correction that keeps history in
  /// place moves where the selection thinks the drag began.
  List<TimelineItem>? _held;

  void _hold(PointerDownEvent event) {
    if (event.kind == PointerDeviceKind.mouse && event.buttons == kPrimaryMouseButton) {
      _held = widget.items;
    }
  }

  void _release(PointerEvent event) {
    final held = _held;
    if (held == null) return;
    _held = null;
    if (!identical(held, widget.items)) setState(() {});
  }

  Widget _row(TimelineItem item) {
    final cached = _rows.remove(item.seq);
    final widget = cached != null && _sameItem(cached.$1, item)
        ? cached.$2
        : Align(
            key: ValueKey(item.seq),
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 860),
              child: SizedBox(width: double.infinity, child: TimelineTile(item)),
            ),
          );
    _rows[item.seq] = (item, widget);
    // Keep enough rows for nearby scrolling and rebuild distant rows on demand.
    if (_rows.length > 192) _rows.remove(_rows.keys.first);
    return widget;
  }

  @override
  Widget build(BuildContext context) {
    final items = _held ?? widget.items;
    final history = items is _StreamingRows ? items.history : items;
    final reply = items is _StreamingRows ? items.reply : null;
    if (!identical(_indexedHistory, history)) {
      _indexedHistory = history;
      _positions = {for (final (i, item) in history.indexed) item.seq: i};
    }
    final positions = _positions;
    final count = items.length;
    final zoomed = (context.findAncestorWidgetOfExactType<Zoom>()?.zoom ?? 1) != 1;
    final list = _TimelineScrollView(
      controller: widget.controller,
      selectInsideViewport: zoomed,
      // On a phone, dragging the conversation puts the keyboard away.
      keyboardDismissBehavior: isDesktop
          ? ScrollViewKeyboardDismissBehavior.manual
          : ScrollViewKeyboardDismissBehavior.onDrag,
      scrollCacheExtent: isDesktop ? null : const ScrollCacheExtent.pixels(120),
      findChildIndexCallback: (key) {
        if (key is! ValueKey<int>) return null;
        if (key.value == reply?.seq) return 0;
        final position = positions[key.value];
        return position == null ? null : count - 1 - position;
      },
      padding: widget.padding,
      itemCount: count + (widget.older != null ? 1 : 0),
      itemBuilder: (context, i) {
        if (i == count) return widget.older;
        return _row(items[count - 1 - i]);
      },
    );
    return Listener(
      onPointerDown: _hold,
      onPointerUp: _release,
      onPointerCancel: _release,
      child: zoomed ? list : SelectionArea(child: list),
    );
  }
}

class _TimelineScrollView extends ListView {
  _TimelineScrollView({
    required this.selectInsideViewport,
    super.controller,
    required super.keyboardDismissBehavior,
    super.scrollCacheExtent,
    super.findChildIndexCallback,
    super.padding,
    required super.itemCount,
    required super.itemBuilder,
  }) : super.builder(reverse: true);

  final bool selectInsideViewport;

  @override
  Widget buildChildLayout(BuildContext context) => _TimelineSliver(delegate: childrenDelegate);

  @override
  Widget buildViewport(
    BuildContext context,
    ViewportOffset offset,
    AxisDirection axisDirection,
    List<Widget> slivers,
  ) {
    // The scrollable selection delegate subtracts unscaled scroll pixels
    // from global drag coordinates. Inside the viewport, the paragraphs
    // resolve the pointer against their own scaled and scrolled transforms.
    final viewport = super.buildViewport(context, offset, axisDirection, slivers);
    return selectInsideViewport ? SelectionArea(child: viewport) : viewport;
  }
}

class _TimelineSliver extends SliverList {
  const _TimelineSliver({required super.delegate});

  @override
  SliverMultiBoxAdaptorElement createElement() => _TimelineSliverElement(this);

  @override
  _RenderTimelineSliver createRenderObject(BuildContext context) =>
      _RenderTimelineSliver(childManager: context as SliverMultiBoxAdaptorElement);
}

class _TimelineSliverElement extends SliverMultiBoxAdaptorElement {
  _TimelineSliverElement(super.widget) : super(replaceMovedChildren: true);

  @override
  _RenderTimelineSliver get renderObject => super.renderObject as _RenderTimelineSliver;

  @override
  void performRebuild() {
    final sliver = renderObject;
    final first = sliver.firstChild;
    if (first == null || sliver.constraints.scrollOffset <= 0) {
      super.performRebuild();
      return;
    }

    final offsets = <RenderBox, (double, double)>{};
    for (RenderBox? child = first; child != null; child = sliver.childAfter(child)) {
      final offset = sliver.childScrollOffset(child);
      if (offset != null && child.hasSize) {
        offsets[child] = (offset, offset + child.size.height);
      }
    }

    sliver.anchor = null;
    final startsAtLatest = sliver.indexOf(first) == 0;
    super.performRebuild();

    // Preserve the coordinates of cached history when its indices shift.
    // When the latest rows are cached, we can measure their change exactly.
    for (var child = sliver.firstChild; child != null; child = sliver.childAfter(child)) {
      final old = offsets[child];
      if (!startsAtLatest && sliver.indexOf(child) != 0) {
        (child.parentData! as SliverMultiBoxAdaptorParentData).layoutOffset = old?.$1;
      }
      if (startsAtLatest && sliver.anchor == null && old != null && old.$2 > sliver.constraints.scrollOffset) {
        sliver.anchor = child;
        sliver.anchorEnd = old.$2;
      }
    }
  }
}

class _RenderTimelineSliver extends RenderSliverList {
  _RenderTimelineSliver({required super.childManager});

  RenderBox? anchor;
  double anchorEnd = 0;

  @override
  void performLayout() {
    final row = anchor;
    anchor = null;
    final first = firstChild;
    if (first != null && indexOf(first) > 0 && constraints.scrollOffset == 0) {
      // A jump to the latest must start at index zero even if the cached
      // history still uses its old coordinates.
      collectGarbage(childCount, 0);
    } else if (row != null && row.parent == this && first != null && indexOf(first) == 0 && constraints.scrollOffset > 0) {
      // Measure through the anchor before the normal layout can discard it
      // when a large reply moves it out of the old viewport.
      final boxConstraints = constraints.asBoxConstraints();
      var child = first;
      var offset = 0.0;
      childManager.didStartLayout();
      while (true) {
        child.layout(boxConstraints, parentUsesSize: true);
        (child.parentData! as SliverMultiBoxAdaptorParentData).layoutOffset = offset;
        offset += paintExtentOf(child);
        if (child == row) {
          final correction = offset - anchorEnd;
          if (correction.abs() > 0.001) {
            childManager.didFinishLayout();
            geometry = SliverGeometry(scrollOffsetCorrection: correction);
            return;
          }
          break;
        }
        final next = childAfter(child);
        if (next != null && indexOf(next) == indexOf(child) + 1) {
          child = next;
        } else {
          final inserted = insertAndLayoutChild(boxConstraints, after: child, parentUsesSize: true);
          if (inserted == null) break;
          child = inserted;
        }
      }
      childManager.didFinishLayout();
    }
    super.performLayout();
  }
}

/// Whether [b] shows what [a] did: the same kind, holding the same events
/// (they are never changed once made), in the same place in a turn.
bool _sameItem(TimelineItem a, TimelineItem b) {
  if (identical(a, b)) return true;
  if (a.lead != b.lead) return false;
  return switch ((a, b)) {
    (UserItem a, UserItem b) => identical(a.e, b.e) && a.queued == b.queued && a.queueLabel == b.queueLabel,
    (TextItem a, TextItem b) => identical(a.e, b.e),
    (ThinkingItem a, ThinkingItem b) => identical(a.e, b.e),
    (ToolItem a, ToolItem b) => identical(a.use, b.use) && identical(a.result, b.result),
    (BtwItem a, BtwItem b) => identical(a.b, b.b),
    (NoteItem a, NoteItem b) => identical(a.e, b.e) && a.icon == b.icon && a.text == b.text,
    (SummaryItem a, SummaryItem b) => identical(a.e, b.e),
    (RunItem a, RunItem b) =>
      identical(a.e, b.e) && a.shell == b.shell && a.running == b.running && identical(a.output, b.output),
    (OutputItem a, OutputItem b) => identical(a.e, b.e),
    (StreamItem a, StreamItem b) => a.text == b.text && a.cut == b.cut && a.repairTables == b.repairTables,
    _ => false,
  };
}

// A string in any of JS's quotes, the others allowed inside it.
const _str = r"""(?:'([^']*)'|"([^"]*)"|`([^`]*)`)""";
final _metaName = RegExp(r'\bname\s*:\s*' + _str);
final _metaDesc = RegExp(r'\bdescription\s*:\s*' + _str);
final _metaTitle = RegExp(r'\btitle\s*:\s*' + _str);
String _q(RegExpMatch? m) => m == null ? '' : (m.group(1) ?? m.group(2) ?? m.group(3) ?? '');

/// Name, description and phase titles from a workflow script's meta (read,
/// never run).
(String, String, List<String>) workflowMeta(String script) {
  final i = script.indexOf('export const meta');
  if (i < 0) return ('', '', const []);
  var meta = script.substring(i);
  var depth = 0;
  for (var j = 0; j < meta.length; j++) {
    if (meta[j] == '{') depth++;
    if (meta[j] == '}' && --depth == 0) {
      meta = meta.substring(0, j + 1);
      break;
    }
  }
  final p = meta.indexOf('phases');
  return (
    _q(_metaName.firstMatch(meta)),
    _q(_metaDesc.firstMatch(meta)),
    p < 0 ? const <String>[] : [for (final m in _metaTitle.allMatches(meta.substring(p))) _q(m)],
  );
}

/// A Workflow call's name: its script's meta name, else its file or saved
/// workflow's name.
String workflowName(Map<String, dynamic> input) {
  final (name, _, _) = workflowMeta('${input['script'] ?? ''}');
  if (name.isNotEmpty) return name;
  final path = '${input['scriptPath'] ?? ''}';
  if (path.isNotEmpty) return path.split('/').last;
  return '${input['name'] ?? 'workflow'}';
}
