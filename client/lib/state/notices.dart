import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../core/transfer.dart';

class AppNotice {
  AppNotice(
    this.text, {
    this.actionLabel,
    this.onAction,
    this.onUpload,
    this.progress,
  }) : time = DateTime.now();

  final String text;
  final DateTime time;
  final String? actionLabel;
  final VoidCallback? onAction;
  final Future<void> Function()? onUpload;

  /// How far along what [text] tells of is, while it is still going on: null
  /// inside until that is known.
  final ValueListenable<TransferProgress?>? progress;
  bool read = false;
}

class NoticeStore extends ChangeNotifier {
  final _entries = <Object, AppNotice>{};
  final _cleanup = <Future<void> Function()>{};

  void keep(Future<void> Function() cancel) => _cleanup.add(cancel);
  void forget(Future<void> Function() cancel) => _cleanup.remove(cancel);

  @override
  void dispose() {
    for (final cancel in _cleanup.toList()) {
      cancel();
    }
    super.dispose();
  }

  Iterable<MapEntry<Object, AppNotice>> get entries =>
      _entries.entries.toList().reversed;
  int get unread => _entries.values.where((notice) => !notice.read).length;

  void add(AppNotice notice, {Object? key}) {
    final id = key ?? Object();
    _entries.remove(id);
    _entries[id] = notice;
    if (_entries.length > 200) {
      final old = _entries.entries
          .where((entry) => entry.value.onUpload == null)
          .firstOrNull;
      if (old != null) _entries.remove(old.key);
    }
    notifyListeners();
  }

  final _uploads = <Object>{};
  bool uploading(Object key) => _uploads.contains(key);

  Future<void> upload(Object key, AppNotice notice) async {
    if (!_uploads.add(key)) return;
    notifyListeners();
    try {
      await notice.onUpload!();
      remove(key, only: notice);
    } catch (e) {
      add(AppNotice('$e'));
    } finally {
      _uploads.remove(key);
      notifyListeners();
    }
  }

  void markRead() {
    if (unread == 0) return;
    for (final notice in _entries.values) {
      notice.read = true;
    }
    notifyListeners();
  }

  void remove(Object key, {AppNotice? only}) {
    if (only != null && !identical(_entries[key], only)) return;
    if (_entries.remove(key) != null) notifyListeners();
  }
}

class NoticeScope extends InheritedWidget {
  const NoticeScope({super.key, required this.store, required super.child});
  final NoticeStore store;

  static NoticeStore? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<NoticeScope>()?.store;

  @override
  bool updateShouldNotify(NoticeScope oldWidget) => oldWidget.store != store;
}
