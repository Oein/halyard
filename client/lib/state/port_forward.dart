// Port forwarding: a port on this device that leads to a port on the
// server's loopback, through the server connection, so a dev server running
// there can be opened here in the app or in a browser, like `ssh -L`.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// A port listening on the server.
class ListeningPort {
  ListeningPort({required this.port, this.process, this.command, this.cwd});
  final int port;
  final String? process;
  final String? command;
  final String? cwd;

  factory ListeningPort.fromJson(Map<String, dynamic> j) => ListeningPort(
    port: j['port'] as int,
    process: j['process'] as String?,
    command: j['command'] as String?,
    cwd: j['cwd'] as String?,
  );
}

/// One forwarded port.
class Forward {
  Forward(this.remote, this._server);
  final int remote;
  final ServerSocket _server;
  int get local => _server.port;
  int connections = 0;
}

class PortForwarder extends ChangeNotifier {
  PortForwarder(this._call);
  final Future<dynamic> Function(String method, [Object? params]) _call;

  final Map<int, Forward> forwards = {};
  final Map<String, Socket> _streams = {};

  /// The ports the user opened (a number typed in, a link, a port Claude
  /// shared), in the order opened: the only ones listed.
  final Set<int> opened = {};

  void markOpened(int port) {
    if (opened.add(port)) notifyListeners();
  }

  /// Takes [port] off the list, ending its forward.
  Future<void> forget(int port) async {
    opened.remove(port);
    await stop(port);
    notifyListeners();
  }

  /// Data for streams whose port.open reply has not been handled yet.
  final Map<String, List<Uint8List>> _early = {};
  final Set<String> _closedEarly = {};

  /// Forwards [port], on the same port here when it is free so absolute
  /// links and redirects keep working; returns the local port.
  Future<int> forward(int port) async {
    final f = forwards[port];
    if (f != null) return f.local;
    ServerSocket server;
    try {
      server = await ServerSocket.bind(InternetAddress.loopbackIPv4, port);
    } on SocketException {
      server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    }
    final fw = Forward(port, server);
    forwards[port] = fw;
    server.listen((s) => _accept(fw, s));
    notifyListeners();
    return fw.local;
  }

  Future<void> stop(int port) async {
    final f = forwards.remove(port);
    await f?._server.close();
    notifyListeners();
  }

  Future<void> _accept(Forward f, Socket socket) async {
    String id;
    try {
      final r = await _call('port.open', {'port': f.remote}) as Map;
      id = r['stream'] as String;
    } catch (e) {
      socket.destroy();
      return;
    }
    if (_closedEarly.remove(id)) {
      for (final b in _early.remove(id) ?? const <Uint8List>[]) {
        socket.add(b);
      }
      await socket.flush().catchError((_) {});
      socket.destroy();
      return;
    }
    _streams[id] = socket;
    for (final b in _early.remove(id) ?? const <Uint8List>[]) {
      socket.add(b);
    }
    f.connections++;
    notifyListeners();
    var open = true;
    void done() {
      if (!open) return;
      open = false;
      _streams.remove(id);
      f.connections--;
      notifyListeners();
    }

    late StreamSubscription<Uint8List> sub;
    sub = socket.listen(
      (data) async {
        // One write at a time keeps the bytes in order and stops reading
        // the browser faster than the server takes it.
        sub.pause();
        try {
          await _call('port.write', {'stream': id, 'data': base64Encode(data)});
        } catch (_) {
          socket.destroy();
        } finally {
          sub.resume();
        }
      },
      onDone: () {
        if (_streams.containsKey(id)) unawaited(_call('port.close', {'stream': id}).catchError((_) {}));
        done();
      },
      onError: (_) {
        if (_streams.containsKey(id)) unawaited(_call('port.close', {'stream': id}).catchError((_) {}));
        socket.destroy();
        done();
      },
      cancelOnError: true,
    );
  }

  /// A port.data push.
  void onData(String stream, Uint8List data) {
    final s = _streams[stream];
    if (s != null) {
      s.add(data);
    } else {
      (_early[stream] ??= []).add(data);
    }
  }

  /// A port.closed push: the server's side ended.
  void onClosed(String stream) {
    final s = _streams.remove(stream);
    if (s == null) {
      _closedEarly.add(stream);
      return;
    }
    unawaited(s.flush().catchError((_) {}).whenComplete(s.destroy));
  }

  /// The connection to the server dropped: every stream through it is gone.
  /// The forwarded ports stay and work again once it is back.
  void dropStreams() {
    for (final s in _streams.values) {
      s.destroy();
    }
    _streams.clear();
    _early.clear();
    _closedEarly.clear();
  }

  @override
  void dispose() {
    dropStreams();
    for (final f in forwards.values) {
      f._server.close();
    }
    forwards.clear();
    super.dispose();
  }
}
