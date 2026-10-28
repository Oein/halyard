import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/models.dart';
import '../state/server_conn.dart';
import '../state/session_controller.dart';
import 'permission_card.dart';
import 'terminal_screen.dart';
import 'timeline.dart';
import 'widgets.dart';

/// Full-screen session, for narrow layouts.
class SessionScreen extends StatelessWidget {
  const SessionScreen({super.key, required this.conn, required this.sessionId});
  final ServerConn conn;
  final String sessionId;

  @override
  Widget build(BuildContext context) => SessionView(conn: conn, sessionId: sessionId);
}

// Drafts survive switching between sessions.
final _drafts = <String, String>{};

const slashCommands = <(String, String)>[
  ('/compact', 'Summarise the conversation to free up context'),
  ('/clear', 'Start over with an empty context'),
  ('/context', 'Show context window use'),
  ('/cost', 'Show usage for this session'),
  ('/model', 'Show or change the model'),
  ('/init', 'Write a CLAUDE.md for this project'),
  ('/review', 'Review the current changes'),
  ('/memory', 'Edit memory files'),
  ('/status', 'Show account and session status'),
];

class SessionView extends StatefulWidget {
  const SessionView({super.key, required this.conn, required this.sessionId, this.embedded = false});
  final ServerConn conn;
  final String sessionId;

  /// Shown beside the sidebar rather than as its own route.
  final bool embedded;

  @override
  State<SessionView> createState() => _SessionViewState();
}

class _SessionViewState extends State<SessionView> {
  late final SessionController ctl = widget.conn.controller(widget.sessionId);
  late final _input = TextEditingController(text: _drafts[widget.sessionId] ?? '');
  final _focus = FocusNode();
  final _scroll = ScrollController();
  final List<(String id, String name)> _attachments = [];
  bool _uploading = false;
  bool _sending = false;

  static bool get _desktop => !kIsWeb && (Platform.isMacOS || Platform.isWindows || Platform.isLinux);

  @override
  void initState() {
    super.initState();
    _input.addListener(() => _drafts[widget.sessionId] = _input.text);
    _focus.onKeyEvent = (node, event) {
      // Enter sends on desktop; Shift+Enter makes a new line.
      if (_desktop &&
          event is KeyDownEvent &&
          event.logicalKey == LogicalKeyboardKey.enter &&
          !HardwareKeyboard.instance.isShiftPressed) {
        _send();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    };
    _scroll.addListener(() {
      if (_scroll.position.pixels > _scroll.position.maxScrollExtent - 300) ctl.loadOlder();
    });
  }

  @override
  void dispose() {
    _input.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _send([String? text]) async {
    final t = (text ?? _input.text).trimRight();
    if ((t.isEmpty && _attachments.isEmpty) || _sending) return;
    setState(() => _sending = true);
    final ok = await guard(context, () async {
      await ctl.send(t, attachments: [for (final a in _attachments) a.$1]);
      return true;
    });
    if (!mounted) return;
    setState(() {
      _sending = false;
      if (ok == true && text == null) {
        _input.clear();
        _attachments.clear();
      }
    });
  }

  Future<void> _attach() async {
    final files = await FilePicker.pickFiles();
    if (files.isEmpty || !mounted) return;
    setState(() => _uploading = true);
    for (final f in files) {
      final id = await guard(context, () async => ctl.upload(f.name, await f.readAsBytes()));
      if (id != null) _attachments.add((id, f.name));
    }
    if (mounted) setState(() => _uploading = false);
  }

  Future<void> _slash() async {
    final cmd = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => ListView(
        shrinkWrap: true,
        children: [
          for (final (c, d) in slashCommands)
            ListTile(title: Text(c), subtitle: Text(d), onTap: () => Navigator.pop(context, c)),
        ],
      ),
    );
    if (cmd == null) return;
    if (_input.text.trim().isEmpty) {
      await _send(cmd);
    } else {
      _input.text = '$cmd ${_input.text}';
    }
  }

  Future<void> _menu(String v) async {
    final info = ctl.info;
    switch (v) {
      case 'terminal':
        await Navigator.push(context, MaterialPageRoute(builder: (_) => TerminalScreen(ctl: ctl)));
      case 'mode':
        await guard(context, () => ctl.key('shift-tab'));
      case 'rename':
        final t = await promptText(context, title: 'Rename session', initial: info?.title);
        if (t != null && t.isNotEmpty && mounted) await guard(context, () => ctl.rename(t));
      case 'stop':
        await guard(context, ctl.kill);
      case 'resume':
        await guard(context, ctl.resume);
      case 'promote':
        final name = await promptText(
          context,
          title: 'Keep as a project',
          label: 'Project name',
          hint: 'Moves the folder to the server\'s projects directory',
          confirm: 'Keep',
        );
        if (name == null || name.isEmpty || !mounted) return;
        await guard(context, () async {
          if (ctl.running) await ctl.kill();
          await ctl.promote(name);
        });
      case 'archive':
        await guard(context, () => ctl.archive(!(info?.archived ?? false)));
      case 'delete':
        final ok = await confirmAction(
          context,
          title: 'Delete this session?',
          body: info?.scratch ?? false
              ? 'The scratch folder and its files are deleted too.'
              : 'It is removed from remote-cl. Claude Code\'s own history in the project stays.',
          confirm: 'Delete',
          destructive: true,
        );
        if (!ok || !mounted) return;
        final done = await guard(context, () async {
          await ctl.delete();
          return true;
        });
        if (done == true && mounted && !widget.embedded) Navigator.pop(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([ctl, widget.conn]),
      builder: (context, _) {
        final info = ctl.info ?? widget.conn.sessions[widget.sessionId];
        final t = Theme.of(context);
        if (ctl.removed) {
          return const Scaffold(
            body: EmptyState(icon: Icons.delete_outline, title: 'This session was deleted'),
          );
        }
        final items = buildItems(ctl.events, ctl.results);
        return Scaffold(
          appBar: AppBar(
            automaticallyImplyLeading: !widget.embedded,
            title: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(info?.title ?? '', maxLines: 1, overflow: TextOverflow.ellipsis),
                Row(
                  children: [
                    StateBadge(info?.state ?? SessionState.exited),
                    if (info?.modelName != null) ...[
                      const SizedBox(width: 10),
                      Text(info!.modelName!, style: t.textTheme.labelSmall),
                    ],
                    if (info?.contextPercent != null) ...[
                      const SizedBox(width: 10),
                      Text('ctx ${info!.contextPercent!.round()}%', style: t.textTheme.labelSmall),
                    ],
                  ],
                ),
              ],
            ),
            actions: [
              IconButton(
                tooltip: 'Terminal',
                icon: const Icon(Icons.terminal),
                onPressed: ctl.running ? () => _menu('terminal') : null,
              ),
              PopupMenuButton<String>(
                onSelected: _menu,
                itemBuilder: (_) => [
                  if (ctl.running) const PopupMenuItem(value: 'mode', child: Text('Cycle permission mode (⇧Tab)')),
                  const PopupMenuItem(value: 'rename', child: Text('Rename')),
                  if (ctl.running)
                    const PopupMenuItem(value: 'stop', child: Text('Stop Claude'))
                  else
                    const PopupMenuItem(value: 'resume', child: Text('Resume')),
                  if (info?.scratch ?? false) const PopupMenuItem(value: 'promote', child: Text('Keep as a project…')),
                  PopupMenuItem(value: 'archive', child: Text(info?.archived ?? false ? 'Unarchive' : 'Archive')),
                  const PopupMenuItem(value: 'delete', child: Text('Delete')),
                ],
              ),
            ],
          ),
          body: Column(
            children: [
              if (info != null)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      info.cwd,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: t.textTheme.labelSmall?.copyWith(color: t.colorScheme.outline),
                    ),
                  ),
                ),
              const Divider(),
              Expanded(
                child: ctl.loading
                    ? const Center(child: CircularProgressIndicator())
                    : items.isEmpty
                    ? EmptyState(
                        icon: Icons.chat_bubble_outline,
                        title: info?.state == SessionState.starting
                            ? 'Starting Claude Code…'
                            : 'Say something to Claude',
                        body: ctl.error,
                      )
                    : ListView.builder(
                        controller: _scroll,
                        reverse: true,
                        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                        itemCount: items.length + (ctl.hasOlder ? 1 : 0),
                        itemBuilder: (context, i) {
                          if (i == items.length) {
                            return Center(
                              child: Padding(
                                padding: const EdgeInsets.all(8),
                                child: ctl.loadingOlder
                                    ? const CircularProgressIndicator()
                                    : TextButton(onPressed: ctl.loadOlder, child: const Text('Load earlier messages')),
                              ),
                            );
                          }
                          final item = items[items.length - 1 - i];
                          return Align(
                            alignment: Alignment.topCenter,
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 860),
                              child: SizedBox(
                                width: double.infinity,
                                child: TimelineTile(item, key: ValueKey(item.seq)),
                              ),
                            ),
                          );
                        },
                      ),
              ),
              if (info?.state == SessionState.working) const LinearProgressIndicator(minHeight: 2),
              for (final r in ctl.pending)
                ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.6),
                  child: SingleChildScrollView(
                    child: PermissionCard(key: ValueKey(r.requestId), ctl: ctl, req: r),
                  ),
                ),
              if (info != null && !info.running) _stoppedBar(context, info) else _composer(context, info),
            ],
          ),
        );
      },
    );
  }

  Widget _stoppedBar(BuildContext context, SessionInfo info) {
    final t = Theme.of(context);
    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.all(12),
        color: t.colorScheme.surfaceContainer,
        child: Row(
          children: [
            Icon(Icons.pause_circle_outline, color: t.colorScheme.outline),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                info.exitError?.isNotEmpty ?? false
                    ? 'Claude exited: ${info.exitError}'
                    : 'Claude is not running in this session.',
                style: t.textTheme.bodyMedium,
              ),
            ),
            FilledButton.icon(
              onPressed: () => guard(context, ctl.resume),
              icon: const Icon(Icons.play_arrow),
              label: const Text('Resume'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _composer(BuildContext context, SessionInfo? info) {
    final t = Theme.of(context);
    final busy = ctl.busy;
    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: t.dividerColor)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_attachments.isNotEmpty || _uploading)
              Align(
                alignment: Alignment.centerLeft,
                child: Wrap(
                  spacing: 6,
                  children: [
                    for (final a in _attachments)
                      InputChip(label: Text(a.$2), onDeleted: () => setState(() => _attachments.remove(a))),
                    if (_uploading)
                      const Padding(
                        padding: EdgeInsets.all(8),
                        child: SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                      ),
                  ],
                ),
              ),
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                IconButton(tooltip: 'Attach a file', icon: const Icon(Icons.attach_file), onPressed: _attach),
                IconButton(tooltip: 'Slash commands', icon: const Icon(Icons.keyboard_command_key), onPressed: _slash),
                Expanded(
                  child: TextField(
                    controller: _input,
                    focusNode: _focus,
                    minLines: 1,
                    maxLines: 8,
                    textInputAction: TextInputAction.newline,
                    keyboardType: TextInputType.multiline,
                    decoration: InputDecoration(
                      hintText: busy ? 'Claude is working — messages are queued' : 'Message Claude',
                      isDense: true,
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(20)),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                if (busy)
                  IconButton.filledTonal(
                    tooltip: 'Interrupt (Esc)',
                    icon: const Icon(Icons.stop),
                    onPressed: () => guard(context, ctl.interrupt),
                  ),
                IconButton.filled(
                  tooltip: 'Send',
                  icon: _sending
                      ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.arrow_upward),
                  onPressed: _sending ? null : _send,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
