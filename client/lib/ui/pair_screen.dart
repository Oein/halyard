import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../app.dart';
import '../core/models.dart';

/// Adds a server by scanning the QR code from `rcld pair`, or pasting its
/// rcl:// link.
class PairScreen extends StatefulWidget {
  const PairScreen({super.key, this.first = false});

  /// True when no server is paired yet: there is nowhere to go back to.
  final bool first;

  @override
  State<PairScreen> createState() => _PairScreenState();
}

class _PairScreenState extends State<PairScreen> {
  final _link = TextEditingController();
  late final TextEditingController _name;
  String? _error;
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

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('Connect to a server')),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: ListView(
            padding: const EdgeInsets.all(20),
            children: [
              if (widget.first) ...[
                Text('remote-cl', style: t.textTheme.headlineMedium),
                const SizedBox(height: 4),
                Text('Use Claude Code running on your own Linux server.', style: t.textTheme.bodyLarge),
                const SizedBox(height: 24),
              ],
              _Step(n: 1, text: 'On the server, install and start rcld (see docs/SETUP.md).'),
              _Step(n: 2, text: 'Run  rcld pair  there. It shows a QR code and an rcl:// link, valid for 5 minutes.'),
              _Step(n: 3, text: _canScan ? 'Scan the code, or paste the link below.' : 'Paste the link below.'),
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
                    label: const Text('Scan QR code'),
                  ),
                const SizedBox(height: 16),
              ],
              TextField(
                controller: _link,
                minLines: 1,
                maxLines: 4,
                decoration: InputDecoration(
                  labelText: 'Pairing link',
                  hintText: 'rcl://pair?…',
                  suffixIcon: IconButton(
                    tooltip: 'Paste',
                    icon: const Icon(Icons.content_paste),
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
                decoration: const InputDecoration(
                  labelText: 'Name for this device',
                  helperText: 'Shown in the server\'s device list',
                ),
              ),
              if (_error != null) ...[
                const SizedBox(height: 12),
                Text(_error!, style: TextStyle(color: t.colorScheme.error)),
              ],
              const SizedBox(height: 20),
              FilledButton(
                onPressed: _busy ? null : () => _pair(_link.text),
                child: _busy
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Text('Connect'),
              ),
              const SizedBox(height: 24),
              Text(
                'The link contains the server\'s public key. Everything between this app and the server is '
                'end-to-end encrypted, so the tunnel in between cannot read it.',
                style: t.textTheme.bodySmall?.copyWith(color: t.colorScheme.onSurfaceVariant),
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
            backgroundColor: t.colorScheme.primaryContainer,
            child: Text('$n', style: t.textTheme.labelSmall),
          ),
          const SizedBox(width: 12),
          Expanded(child: Text(text, style: t.textTheme.bodyMedium)),
        ],
      ),
    );
  }
}
