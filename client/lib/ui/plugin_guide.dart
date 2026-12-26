import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import '../core/transfer.dart';
import '../platform/downloads.dart';
import '../state/server_conn.dart';
import 'desktop_chrome.dart';
import 'server_folder_picker.dart';
import 'theme.dart';
import 'timeline.dart' show MarkdownText;
import 'widgets.dart';

/// The bundled Markdown is also the exact text handed to an agent. No
/// connection, plugin installation or server-supplied instructions are needed.
class PluginGuide extends StatefulWidget {
  const PluginGuide({super.key, required this.conn});
  final ServerConn conn;

  static const fileName = 'HALYARD_PLUGIN_GUIDE.md';
  static const asset = 'assets/$fileName';

  @override
  State<PluginGuide> createState() => _PluginGuideState();
}

class _PluginGuideState extends State<PluginGuide> {
  late Future<String> _source;
  int _chapter = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _source = DefaultAssetBundle.of(context).loadString(PluginGuide.asset);
  }

  Future<void> _copy(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) showToast(context, '가이드 전체를 복사했습니다. 원하는 기능과 함께 AI에 붙여 넣으세요.');
  }

  Future<void> _download(String text) async {
    const name = PluginGuide.fileName;
    final bytes = utf8.encode(text);
    SavedDownload? saved;
    try {
      saved = await Downloads.save(name, bytes);
    } catch (_) {
      // Computers without a writable Downloads folder can pick a location.
    }
    if (!mounted) return;
    if (saved == null) {
      final picked = await FilePicker.saveFile(fileName: name, bytes: bytes);
      if (mounted && picked != null) showToast(context, '$name 파일을 저장했습니다.');
      return;
    }
    final file = saved;
    showToast(
      context,
      '${Downloads.folderName}에 ${file.name} 파일을 저장했습니다.',
      actionLabel: file.path != null ? '폴더에서 보기' : '공유',
      onAction: file.path != null
          ? () => Downloads.reveal(file)
          : () => SharePlus.instance.share(
              ShareParams(
                files: [XFile.fromData(bytes, mimeType: 'text/markdown')],
                fileNameOverrides: [file.name],
              ),
            ),
    );
  }

  Future<void> _server(String text) async {
    final conn = widget.conn;
    if (!conn.connected || conn.isGuest) return;
    final path = await showPanel<String>(
      context,
      Builder(
        builder: (context) => Scaffold(
          appBar: PanelHeader(title: '${conn.profile.label}에 가이드 저장'),
          body: SafeArea(
            child: ServerFolderPicker(
              conn: conn,
              saveAs: PluginGuide.fileName,
              onPick: (path, {required create}) async {
                await conn.writeFile(path, UploadSource.bytes(PluginGuide.fileName, utf8.encode(text)));
                if (context.mounted && ModalRoute.isCurrentOf(context) == true) Navigator.pop(context, path);
              },
            ),
          ),
        ),
      ),
    );
    if (mounted && path != null) {
      showToast(
        context,
        '서버에 저장했습니다 · $path',
        actionLabel: '경로 복사',
        onAction: () => Clipboard.setData(ClipboardData(text: path)),
      );
    }
  }

  Widget _actions(String text) {
    final p = Palette.of(context);
    Widget button(IconData icon, String label, Future<void> Function(String)? run) => AsyncActionButton(
      action: run == null ? null : () => guard(context, () => run(text)),
      builder: (press, busy) => TextButton.icon(
        style: TextButton.styleFrom(foregroundColor: p.accent, padding: const EdgeInsets.symmetric(horizontal: 8)),
        onPressed: press,
        icon: busy ? const Spinner() : Icon(icon, size: 16),
        label: Text(label),
      ),
    );
    return Material(
      color: p.panel,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        child: Wrap(
          alignment: WrapAlignment.center,
          children: [
            button(Icons.copy_outlined, 'AI용 복사', _copy),
            button(Icons.download_outlined, '기기에 저장', _download),
            ListenableBuilder(
              listenable: widget.conn,
              builder: (context, _) => widget.conn.isGuest
                  ? const SizedBox.shrink()
                  : button(Icons.drive_folder_upload_outlined, '서버에 저장', widget.conn.connected ? _server : null),
            ),
          ],
        ),
      ),
    );
  }

  Widget _reader(String source) {
    // Each level-two heading starts a chapter. The H1 is the document title.
    final chapters = source.split(RegExp(r'^## ', multiLine: true)).skip(1).toList();
    final titles = [for (final chapter in chapters) chapter.split('\n').first.trim()];
    final p = Palette.of(context);
    void select(int index) => setState(() => _chapter = index);
    return LayoutBuilder(
      builder: (context, box) {
        final wide = box.maxWidth >= 680;
        final chapter = chapters[_chapter];
        // The phone's chapter switcher already shows the heading.
        final markdown = wide ? '## $chapter' : chapter.substring(chapter.indexOf('\n') + 1).trimLeft();
        final content = SingleChildScrollView(
          key: ValueKey(_chapter),
          padding: EdgeInsets.fromLTRB(wide ? 24 : 16, 16, wide ? 24 : 16, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SelectionArea(child: MarkdownText(markdown)),
              const SizedBox(height: 20),
              const Divider(),
              const SizedBox(height: 8),
              Row(
                children: [
                  TextButton.icon(
                    onPressed: _chapter == 0 ? null : () => select(_chapter - 1),
                    icon: const Icon(Icons.chevron_left, size: 16),
                    label: const Text('이전'),
                  ),
                  Expanded(
                    child: Center(
                      child: Text('${_chapter + 1} / ${chapters.length}', style: TextStyle(color: p.muted)),
                    ),
                  ),
                  TextButton.icon(
                    onPressed: _chapter == chapters.length - 1 ? null : () => select(_chapter + 1),
                    iconAlignment: IconAlignment.end,
                    icon: const Icon(Icons.chevron_right, size: 16),
                    label: const Text('다음'),
                  ),
                ],
              ),
            ],
          ),
        );
        if (!wide) {
          return Column(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<int>(
                    isExpanded: true,
                    value: _chapter,
                    items: [
                      for (final (i, title) in titles.indexed)
                        DropdownMenuItem(
                          value: i,
                          child: Text('${i + 1}. $title', maxLines: 1, overflow: TextOverflow.ellipsis),
                        ),
                    ],
                    onChanged: (index) {
                      if (index != null) select(index);
                    },
                  ),
                ),
              ),
              const Divider(),
              Expanded(child: content),
            ],
          );
        }
        return Row(
          children: [
            SizedBox(
              width: 210,
              child: Material(
                color: p.panel,
                child: ListView(
                  primary: false,
                  padding: const EdgeInsets.all(10),
                  children: [
                    const Padding(padding: EdgeInsets.all(10), child: SectionLabel('목차 · API v1')),
                    for (final (i, title) in titles.indexed)
                      HoverTile(
                        selected: _chapter == i,
                        chevron: false,
                        padding: const EdgeInsets.all(10),
                        onTap: () => select(i),
                        child: Text(title, style: TextStyle(color: _chapter == i ? p.accent : p.text)),
                      ),
                  ],
                ),
              ),
            ),
            const VerticalDivider(width: 1),
            Expanded(child: content),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: const PanelHeader(title: '플러그인 제작 가이드'),
    body: SafeArea(
      child: FutureBuilder<String>(
        future: _source,
        builder: (context, snapshot) {
          if (snapshot.hasError) return const Center(child: Text('가이드를 불러올 수 없습니다.'));
          final text = snapshot.data;
          if (text == null) return const Center(child: Spinner(size: 22));
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _actions(text),
              const Divider(),
              Expanded(child: _reader(text)),
            ],
          );
        },
      ),
    ),
  );
}
