import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../app.dart';
import '../core/models.dart';
import '../state/local_server.dart';
import 'desktop_chrome.dart';
import 'theme.dart';
import 'widgets.dart';

/// Adds a server by scanning the QR code from `sailboat pair`, or pasting its
/// rcl:// link.
class PairScreen extends StatefulWidget {
  const PairScreen({super.key, this.first = false, this.error});

  /// True when no server is paired yet: there is nowhere to go back to.
  final bool first;

  /// Why it shows: starting this computer's sailboat failed.
  final String? error;

  @override
  State<PairScreen> createState() => _PairScreenState();
}

class _PairScreenState extends State<PairScreen> {
  final _link = TextEditingController();
  late final TextEditingController _name;
  late String? _error = widget.error;
  bool _scanning = false;
  bool _busy = false;

  static bool get _canScan => !kIsWeb && (Platform.isIOS || Platform.isMacOS || Platform.isAndroid);

  @override
  void initState() {
    super.initState();
    _name = TextEditingController(text: AppScope.read(context).deviceName);
  }

  Future<void> _pair(String text) async {
    final PairLink link;
    try {
      link = PairLink.parse(text);
    } on FormatException catch (e) {
      setState(() => _error = e.message);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final app = AppScope.read(context);
    final name = _name.text.trim();
    if (name.isNotEmpty && name != app.deviceName) await app.setDeviceName(name);
    await app.pair(link);
    if (mounted && !widget.first) Navigator.pop(context);
  }

  Future<void> _useLocal() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    final app = AppScope.read(context);
    final name = _name.text.trim();
    try {
      if (name.isNotEmpty && name != app.deviceName) await app.setDeviceName(name);
      await app.useLocal();
      if (mounted && !widget.first) Navigator.pop(context);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return Scaffold(
      appBar: !widget.first
          ? const PanelHeader(title: '서버에 연결')
          : isDesktop
          ? const PreferredSize(preferredSize: Size.fromHeight(titleBarHeight), child: TitleBar())
          : AppBar(title: const Text('서버에 연결')),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: ListView(
            padding: const EdgeInsets.all(20),
            children: [
              if (widget.first) ...[
                Row(
                  children: [
                    Image.asset('assets/icon.png', width: 48, height: 48),
                    const SizedBox(width: 10),
                    Text('Halyard', style: t.textTheme.headlineMedium),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  LocalServer.supported
                      ? '${LocalServer.thisComputer}나 내 서버에서 실행하는 코딩 에이전트를 씁니다.'
                      : '내 서버에서 실행 중인 코딩 에이전트를 씁니다.',
                  style: t.textTheme.bodyLarge,
                ),
                const SizedBox(height: 24),
              ],
              if (LocalServer.supported && widget.first) ...[
                FilledButton.tonalIcon(
                  onPressed: _busy ? null : _useLocal,
                  icon: const Icon(Icons.computer, size: 18),
                  label: Text('${LocalServer.thisComputer}에서 실행'),
                ),
                const SizedBox(height: 6),
                Text(
                  '앱에 들어 있는 Sailboat를 ${LocalServer.thisComputer}에서 띄워 바로 연결합니다. 앱을 닫아도 세션은 계속 돕니다.',
                  style: t.textTheme.bodySmall,
                ),
                const SizedBox(height: 20),
                Text('다른 서버에 연결', style: t.textTheme.titleSmall),
                const SizedBox(height: 4),
              ],
              _Step(n: 1, text: '서버에 Sailboat를 설치하고 실행합니다 (docs/SETUP.md 참고).'),
              _Step(n: 2, text: '서버에서 sailboat pair를 실행하면 QR 코드와 rcl:// 링크가 나옵니다. 5분 동안 유효합니다.'),
              _Step(n: 3, text: _canScan ? '코드를 스캔하거나 아래에 링크를 붙여 넣으세요.' : '아래에 링크를 붙여 넣으세요.'),
              const SizedBox(height: 16),
              if (_canScan) ...[
                if (_scanning)
                  ClipRRect(
                    borderRadius: BorderRadius.circular(12),
                    child: SizedBox(
                      height: 300,
                      child: MobileScanner(
                        onDetect: (capture) {
                          final v = capture.barcodes.firstOrNull?.rawValue;
                          if (v != null && v.startsWith('rcl://') && !_busy) {
                            setState(() => _scanning = false);
                            _pair(v);
                          }
                        },
                      ),
                    ),
                  )
                else
                  OutlinedButton.icon(
                    onPressed: () => setState(() => _scanning = true),
                    icon: const Icon(Icons.qr_code_scanner),
                    label: const Text('QR 코드 스캔'),
                  ),
                const SizedBox(height: 16),
              ],
              TextField(
                controller: _link,
                minLines: 1,
                maxLines: 4,
                decoration: InputDecoration(
                  labelText: '페어링 링크',
                  hintText: 'rcl://pair?…',
                  suffixIcon: IconBtn(
                    icon: Icons.content_paste,
                    tooltip: '붙여넣기',
                    onPressed: () async {
                      final d = await Clipboard.getData(Clipboard.kTextPlain);
                      if (d?.text != null) _link.text = d!.text!.trim();
                    },
                  ),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _name,
                decoration: const InputDecoration(labelText: '이 기기의 이름', helperText: '서버의 기기 목록에 표시됩니다'),
              ),
              if (_error != null) ...[
                const SizedBox(height: 12),
                Text(_error!, style: TextStyle(color: t.colorScheme.error)),
              ],
              const SizedBox(height: 20),
              FilledButton(
                onPressed: _busy ? null : () => _pair(_link.text),
                child: _busy
                    ? const SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Text('연결'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Step extends StatelessWidget {
  const _Step({required this.n, required this.text});
  final int n;
  final String text;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          CircleAvatar(
            radius: 11,
            backgroundColor: Palette.of(context).accentSoft,
            child: Text(
              '$n',
              style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: Palette.of(context).accent),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(child: Text(text, style: t.textTheme.bodyMedium)),
        ],
      ),
    );
  }
}
