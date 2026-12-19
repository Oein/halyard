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

/// Whether a direct address ("host:port" or a url) is on a network of the
/// server's own, as a private, shared (Tailscale, carrier-grade NAT),
/// link-local or loopback address, or a local name, is; any other, such as
/// a name or public address forwarded through a router, is reached from
/// outside. Told from the address alone, which is all the app knows of it.
bool isSameNetwork(String address) {
  var host = Uri.tryParse(directUrl(address))?.host.toLowerCase() ?? '';
  if (host.endsWith('.')) host = host.substring(0, host.length - 1);
  if (host.isEmpty) return false;
  final v4 = RegExp(r'^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$').firstMatch(host);
  if (v4 != null) {
    final a = int.parse(v4[1]!), b = int.parse(v4[2]!);
    return a == 10 ||
        a == 127 ||
        (a == 172 && b >= 16 && b <= 31) ||
        (a == 192 && b == 168) ||
        (a == 169 && b == 254) ||
        (a == 100 && b >= 64 && b <= 127);
  }
  if (host.contains(':')) {
    final first = int.tryParse(host.split(':').first.isEmpty ? '0' : host.split(':').first, radix: 16) ?? 0xffff;
    return host == '::1' || (first & 0xfe00) == 0xfc00 || (first & 0xffc0) == 0xfe80;
  }
  return !host.contains('.') || host.endsWith('.local') || host.endsWith('.lan') || host.endsWith('.home.arpa');
}

/// How a connection that was made to [url] by [route] is called.
String routeLabel(LinkRoute route, String url) => switch (route) {
  LinkRoute.tunnel => 'Cloudflare 터널',
  LinkRoute.lan => isSameNetwork(url) ? '같은 네트워크로 직접' : '직접 연결',
};

/// [url] as the "host:port" it is shown as.
String hostPort(String url) => url.replaceFirst(RegExp(r'^https?://'), '').replaceFirst(RegExp(r'/+$'), '');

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
