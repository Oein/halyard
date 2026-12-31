// A transfer that goes on while the app is not in front. On Android the
// system shows how far it is in a notification and keeps the app running
// behind it. iOS gives the app about half a minute more to run; a transfer
// that takes longer stands still until the app is back, and goes on then.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../core/transfer.dart';
import 'notifications.dart';
import 'os.dart';

class BackgroundTransfer {
  BackgroundTransfer._(this._label, this._shown);

  static const _ios = MethodChannel('remote_cl/background');

  /// Starts keeping a transfer going, shown as [label] ("a.zip 내려받는
  /// 중") and of [size] bytes when that is known. Null where the system
  /// has no such thing. To be called while the app is in front: Android
  /// does not let an app in the background start keeping itself running.
  static BackgroundTransfer? start(String label, {int? size}) {
    final n = Notifications.instance;
    final shown = n.keepsTransfers;
    if (!shown && (kIsWeb || !Os.isIOS)) return null;
    if (_running++ == 0 && !shown) unawaited(_ios.invokeMethod<void>('begin').catchError(_ignore));
    if (shown) unawaited(n.showTransfer(title: label, body: size == null ? '' : formatSize(size)));
    return BackgroundTransfer._(label, shown);
  }

  static void _ignore(Object e) => debugPrint('background transfer: $e');

  /// Those under way: the app is kept running until the last one ends.
  static int _running = 0;

  /// The system drops what is posted faster than a few times a second.
  static const _every = Duration(milliseconds: 500);

  String _label;

  /// Whether there is a notification to keep up to date.
  final bool _shown;
  final _since = Stopwatch();
  bool _waiting = false;
  bool _ended = false;

  /// What the notification says of a transfer that is [at] this point.
  static String describe(TransferProgress at) =>
      at.fraction == null ? at.label : '${(at.fraction! * 100).floor()}% · ${at.label}';

  /// Brings the notification up to date, under [label] when what is
  /// transferred has changed (the next file of several).
  void update(TransferProgress at, {String? label}) {
    if (_ended || !_shown) return;
    // That it stands still, or goes again, is told at once.
    final turn = at.waiting != _waiting || (label != null && label != _label);
    if (!turn && _since.isRunning && _since.elapsed < _every) return;
    _waiting = at.waiting;
    _label = label ?? _label;
    _since
      ..reset()
      ..start();
    unawaited(Notifications.instance.showTransfer(title: _label, body: describe(at), done: at.fraction));
  }

  /// Takes the notification down. What came of the transfer, as [title]
  /// and [body], is posted when the app is away or when
  /// [notifyInForeground] also requests a notification in the foreground.
  Future<void> end({String? title, String? body, bool notifyInForeground = false}) async {
    if (_ended) return;
    _ended = true;
    final n = Notifications.instance;
    final life = WidgetsBinding.instance.lifecycleState;
    final away = life != null && life != AppLifecycleState.resumed;
    // Another one may still need the app kept running.
    if (--_running == 0) {
      if (_shown) {
        await n.endTransfer();
      } else {
        await _ios.invokeMethod<void>('end').catchError(_ignore);
      }
    }
    if (_shown && (away || notifyInForeground) && title != null && body != null) await n.tellTransfer(title: title, body: body);
  }
}
