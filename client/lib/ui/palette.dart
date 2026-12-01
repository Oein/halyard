// ⌘K: jump to any session or project, or run a command, by typing.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/models.dart';
import '../state/server_conn.dart';
import 'theme.dart';
import 'widgets.dart';

class PaletteEntry {
  PaletteEntry({required this.title, this.subtitle, required this.leading, required this.run, this.keys});
  final String title;
  final String? subtitle;
  final Widget leading;
  final VoidCallback run;
  final String? keys;
}

Future<void> showPalette(
  BuildContext context, {
  required ServerConn conn,
  required void Function(String sessionId) openSession,
  required void Function(Project? project) newSession,
  required VoidCallback addProject,
  required VoidCallback openSettings,
}) async {
  final p = Palette.of(context);
  final entries = <PaletteEntry>[
    PaletteEntry(
      title: '새 세션',
      leading: Icon(Icons.add, size: 16, color: p.accent),
      run: () => newSession(null),
      keys: '${modKey}N',
    ),
    PaletteEntry(
      title: '프로젝트 추가',
      leading: Icon(Icons.create_new_folder_outlined, size: 16, color: p.muted),
      run: addProject,
    ),
    PaletteEntry(
      title: '설정',
      leading: Icon(Icons.settings_outlined, size: 16, color: p.muted),
      run: openSettings,
    ),
  ];
  final projectById = {for (final pr in conn.projects) pr.id: pr};
  final sessions = [
    for (final s
        in conn.sessions.values.where((s) => !s.archived).toList()
          ..sort((a, b) => (b.lastActiveAt ?? DateTime(0)).compareTo(a.lastActiveAt ?? DateTime(0))))
      PaletteEntry(
        title: s.title.isEmpty ? '제목 없음' : s.title,
        subtitle: '${projectById[s.projectId]?.name ?? '임시'} · ${StatusIcon.label(s.state, agents: s.agentsOnly)}',
        leading: StatusIcon(s.state, agents: s.agentsOnly),
        run: () => openSession(s.id),
      ),
  ];
  final projects = [
    for (final pr in conn.projects)
      PaletteEntry(
        title: '${pr.name}에서 새 세션',
        subtitle: pr.path,
        leading: Icon(Icons.folder_outlined, size: 16, color: p.muted),
        run: () => newSession(pr),
      ),
  ];
  // The most recent sessions, then the projects, then the older sessions:
  // with hundreds of sessions the projects would otherwise never show
  // before something is typed.
  entries.addAll([...sessions.take(_recentFirst), ...projects, ...sessions.skip(_recentFirst)]);
  final picked = await showAppDialog<PaletteEntry>(
    context: context,
    barrierColor: Colors.black38,
    builder: (_) => _PaletteDialog(entries: entries),
  );
  picked?.run();
}

/// Sessions listed before the projects.
const _recentFirst = 30;

/// Rows the palette lists at most; typing narrows the rest.
const _cap = 150;

class _PaletteDialog extends StatefulWidget {
  const _PaletteDialog({required this.entries});
  final List<PaletteEntry> entries;

  @override
  State<_PaletteDialog> createState() => _PaletteDialogState();
}

class _PaletteDialogState extends State<_PaletteDialog> {
  final _q = TextEditingController();
  int _index = 0;

  /// The rows as built, by index: arrow keys scroll the current one into
  /// view.
  final _rowKeys = <int, GlobalKey>{};

  void _move(int by, int count) {
    if (count == 0) return;
    setState(() => _index = (_index + by).clamp(0, count - 1));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = _rowKeys[_index]?.currentContext;
      if (ctx == null || !ctx.mounted) return;
      Scrollable.ensureVisible(
        ctx,
        alignmentPolicy: by > 0
            ? ScrollPositionAlignmentPolicy.keepVisibleAtEnd
            : ScrollPositionAlignmentPolicy.keepVisibleAtStart,
      );
    });
  }

  @override
  void dispose() {
    _q.dispose();
    super.dispose();
  }

  /// What matches the query, best first, and how many matched in all.
  (List<PaletteEntry>, int) get _matches {
    final q = _q.text.trim().toLowerCase();
    if (q.isEmpty) return (widget.entries.take(_cap).toList(), widget.entries.length);
    // A title starting with the query first, then one holding it, then
    // one whose subtitle does (a session in a project of that name);
    // among equals, the order they came in.
    final ranked = <(int, PaletteEntry)>[];
    for (final e in widget.entries) {
      final t = e.title.toLowerCase();
      final score = t.startsWith(q)
          ? 0
          : t.contains(q)
          ? 1
          : (e.subtitle ?? '').toLowerCase().contains(q)
          ? 2
          : -1;
      if (score >= 0) ranked.add((score, e));
    }
    final sorted = [
      for (var score = 0; score <= 2; score++)
        for (final (sc, e) in ranked)
          if (sc == score) e,
    ];
    return (sorted.take(_cap).toList(), sorted.length);
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final (matches, total) = _matches;
    final more = total - matches.length;
    if (_index >= matches.length) _index = matches.isEmpty ? 0 : matches.length - 1;
    final mq = MediaQuery.of(context);
    // A short screen (a phone on its side, the keyboard up, a zoomed
    // window): at the top, for the most rows above the keyboard.
    final short = mq.size.height - mq.viewInsets.bottom < 500;
    // Laid out in what the keyboard leaves, the list giving way to it, with
    // a margin from the screen's edges.
    return AnimatedPadding(
      duration: const Duration(milliseconds: 100),
      curve: Curves.easeOut,
      padding: EdgeInsets.only(bottom: mq.viewInsets.bottom) + const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
      child: Align(
        alignment: short ? Alignment.topCenter : const Alignment(0, -0.6),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: Material(
            color: p.panel,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: BorderSide(color: p.border),
            ),
            clipBehavior: Clip.antiAlias,
            child: SizedBox(
              width: double.infinity,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CallbackShortcuts(
                    bindings: {
                      const SingleActivator(LogicalKeyboardKey.arrowDown): () => _move(1, matches.length),
                      const SingleActivator(LogicalKeyboardKey.arrowUp): () => _move(-1, matches.length),
                    },
                    child: TextField(
                      controller: _q,
                      autofocus: true,
                      decoration: InputDecoration(
                        hintText: '세션, 프로젝트, 명령 검색',
                        prefixIcon: Icon(Icons.search, size: 18, color: p.muted),
                        filled: false,
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                        contentPadding: const EdgeInsets.symmetric(vertical: 14),
                      ),
                      onChanged: (_) => setState(() => _index = 0),
                      onSubmitted: (_) {
                        if (matches.isNotEmpty) Navigator.pop(context, matches[_index]);
                      },
                    ),
                  ),
                  const Divider(),
                  Flexible(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 380),
                      child: matches.isEmpty
                          ? Padding(
                              padding: const EdgeInsets.all(20),
                              child: Text('결과 없음', style: TextStyle(color: p.muted)),
                            )
                          : ListView.builder(
                              shrinkWrap: true,
                              padding: const EdgeInsets.all(6),
                              // Every row as tall as one with a subtitle: the
                              // list knows its length without building all
                              // its rows, and scrolls to its very end.
                              prototypeItem: _row(context, _prototype, -1),
                              // The last row, past the cap: how many more,
                              // not one to pick.
                              itemCount: matches.length + (more > 0 ? 1 : 0),
                              itemBuilder: (context, i) => i < matches.length
                                  ? _row(context, matches[i], i)
                                  : Container(
                                      alignment: Alignment.centerLeft,
                                      padding: const EdgeInsets.symmetric(horizontal: 10),
                                      child: Text(
                                        '$more개 더 — 더 입력해 좁히세요',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(fontSize: 12, color: p.muted),
                                      ),
                                    ),
                            ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// What a row's height is measured on: a title and a subtitle.
  static final _prototype = PaletteEntry(title: ' ', subtitle: ' ', leading: const SizedBox(), run: () {});

  /// Row [i] (-1: the prototype, measured and never shown).
  Widget _row(BuildContext context, PaletteEntry e, int i) {
    final p = Palette.of(context);
    // The pointer moves the current row, so the select fill is the hover.
    return Material(
      key: i < 0 ? null : _rowKeys.putIfAbsent(i, GlobalKey.new),
      color: i == _index ? p.select : Colors.transparent,
      borderRadius: rowRadius,
      child: InkWell(
        borderRadius: rowRadius,
        hoverColor: Colors.transparent,
        onHover: (h) {
          if (h && _index != i) setState(() => _index = i);
        },
        onTap: () => Navigator.pop(context, e),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          child: Row(
            children: [
              SizedBox(width: 22, child: Center(child: e.leading)),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(e.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                    if (e.subtitle != null)
                      Text(
                        e.subtitle!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: p.muted),
                      ),
                  ],
                ),
              ),
              if (e.keys != null) Kbd(e.keys!),
            ],
          ),
        ),
      ),
    );
  }
}
