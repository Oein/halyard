// Drag and drop on iOS: the app's view takes photos and files dropped on
// it (ios/Runner/AppDelegate.swift, DropBridge) and hands their paths here.
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class IosDrop {
  static const _channel = MethodChannel('remote_cl/drop');

  /// Something is being dragged over the app.
  static final hovering = ValueNotifier<bool>(false);

  static final _targets = <(void Function(List<String>), bool Function())>[];
  static bool _listening = false;

  static void _listen() {
    if (_listening) return;
    _listening = true;
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'hover':
          hovering.value = call.arguments == true;
        case 'drop':
          final paths = [for (final p in call.arguments as List) p as String];
          // The newest place that takes drops and is in view.
          for (final (take, active) in _targets.reversed) {
            if (active()) {
              take(paths);
              break;
            }
          }
      }
      return null;
    });
  }

  /// Takes dropped paths in [take] while [active]; returns the undoing.
  static VoidCallback register(void Function(List<String> paths) take, bool Function() active) {
    _listen();
    final t = (take, active);
    _targets.add(t);
    return () => _targets.remove(t);
  }

  /// Whether [active] is the place a drop would go to now.
  static bool isTarget(bool Function() active) {
    for (final (_, a) in _targets.reversed) {
      if (a()) return a == active; // the same method torn off again
    }
    return false;
  }
}
