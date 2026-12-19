// Reaching a server that has a direct address on its own network beside its
// tunnel: both are tried, the first connection to complete the handshake is
// the one used.
import 'dart:async';

/// How a connection reaches the server.
enum LinkRoute { tunnel, lan }

/// A connection (an [RclConnection], or whatever [dialBoth] was given to
/// dial) and the way it was made.
class Dialed<T> {
  Dialed(this.conn, this.route, this.url);
  final T conn;
  final LinkRoute route;
  final String url;
}

/// The address a direct "host:port" is dialed at.
String directUrl(String hostPort) => hostPort.contains('://') ? hostPort : 'http://$hostPort';

/// Connects to [tunnelUrl] and to the [direct] addresses at once, in the
/// manner of happy eyeballs: the direct ones start first, the tunnel after
/// [headStart] (at once when every direct one has failed by then), and the
/// first to complete the handshake wins; any other that completes later is
/// closed.
///
/// A direct address that fails, for whatever reason (nothing answers, a
/// stranger at that address cannot pass the handshake, the server there is
/// another one), is not an error: the tunnel carries on. What fails is what
/// the tunnel failed with, or if there is no tunnel address, what the last
/// direct one did.
Future<Dialed<T>> dialBoth<T>({
  required String? tunnelUrl,
  required List<String> direct,
  required Future<T> Function(String url, Duration timeout) dial,
  required void Function(T) close,
  Duration headStart = const Duration(milliseconds: 300),
  Duration directTimeout = const Duration(seconds: 4),
}) {
  final done = Completer<Dialed<T>>();
  var settled = false;
  var pending = 0;
  Object? tunnelError;
  Object? lastError;
  StackTrace? lastTrace;
  var tunnelStarted = false;
  Timer? headTimer;

  late final void Function() startTunnel;

  void fail() {
    if (settled || pending > 0 || (tunnelUrl != null && !tunnelStarted)) return;
    settled = true;
    done.completeError(tunnelError ?? lastError ?? StateError('no address to connect to'), lastTrace);
  }

  void attempt(String url, LinkRoute route, Duration timeout) {
    pending++;
    // Counted once: as the failure it times out as, or as what it becomes.
    var over = false;
    void failed(Object e, StackTrace st) {
      over = true;
      pending--;
      lastError = e;
      lastTrace = st;
      if (route == LinkRoute.tunnel) tunnelError = e;
      // The direct ones all failed: no reason left to give them a head start.
      if (route == LinkRoute.lan && pending == 0 && !tunnelStarted) startTunnel();
      fail();
    }

    final timer = Timer(timeout, () {
      if (!over) failed(TimeoutException('no answer from $url', timeout), StackTrace.current);
    });
    dial(url, timeout).then(
      (c) {
        timer.cancel();
        if (over || settled) {
          close(c);
          return;
        }
        over = true;
        pending--;
        settled = true;
        headTimer?.cancel();
        done.complete(Dialed<T>(c, route, url));
      },
      onError: (Object e, StackTrace st) {
        timer.cancel();
        if (!over) failed(e, st);
      },
    );
  }

  startTunnel = () {
    if (tunnelStarted || tunnelUrl == null || settled) return;
    tunnelStarted = true;
    headTimer?.cancel();
    attempt(tunnelUrl, LinkRoute.tunnel, const Duration(seconds: 20));
  };

  for (final d in direct) {
    attempt(directUrl(d), LinkRoute.lan, directTimeout);
  }
  if (tunnelUrl == null) {
    tunnelStarted = true;
  } else if (direct.isEmpty) {
    startTunnel();
  } else {
    headTimer = Timer(headStart, startTunnel);
  }
  return done.future;
}
