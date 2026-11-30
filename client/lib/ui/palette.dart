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
    for (final s
        in conn.sessions.values.where((s) => !s.archived).toList()
          ..sort((a, b) => (b.lastActiveAt ?? DateTime(0)).compareTo(a.lastActiveAt ?? DateTime(0))))
      PaletteEntry(
        title: s.title.isEmpty ? '제목 없음' : s.title,
        subtitle: '${conn.projectById(s.projectId)?.name ?? '임시'} · ${StatusIcon.label(s.state, agents: s.agentsOnly)}',
        leading: StatusIcon(s.state, agents: s.agentsOnly),
        run: () => openSession(s.id),
      ),
    for (final pr in conn.projects)
      PaletteEntry(
        title: '${pr.name}에서 새 세션',
        subtitle: pr.path,
        leading: Icon(Icons.folder_outlined, size: 16, color: p.muted),
        run: () => newSession(pr),
      ),
  ];
  final picked = await showAppDialog<PaletteEntry>(
    context: context,
    barrierColor: Colors.black38,
    builder: (_) => _PaletteDialog(entries: entries),
  );
  picked?.run();
}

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

  List<PaletteEntry> get _matches {
    final q = _q.text.trim().toLowerCase();
    if (q.isEmpty) return widget.entries.take(30).toList();
    return widget.entries
        .where((e) => e.title.toLowerCase().contains(q) || (e.subtitle ?? '').toLowerCase().contains(q))
        .take(30)
        .toList();
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final matches = _matches;
    if (_index >= matches.length) _index = matches.isEmpty ? 0 : matches.length - 1;
    return Align(
      alignment: const Alignment(0, -0.6),
      child: Material(
        color: p.panel,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: p.border),
        ),
        clipBehavior: Clip.antiAlias,
        child: SizedBox(
          width: 560,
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
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 380),
                child: matches.isEmpty
                    ? Padding(
                        padding: const EdgeInsets.all(20),
                        child: Text('결과 없음', style: TextStyle(color: p.muted)),
                      )
                    : ListView.builder(
                        shrinkWrap: true,
                        padding: const EdgeInsets.all(6),
                        itemCount: matches.length,
                        itemBuilder: (context, i) {
                          final e = matches[i];
                          // The pointer moves the current row, so the
                          // select fill is the hover.
                          return Material(
                            key: _rowKeys.putIfAbsent(i, GlobalKey.new),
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
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
