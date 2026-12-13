// Noise_IK_25519_ChaChaPoly_SHA256, initiator side only: the app always
// dials the server. Mirrors server/internal/secure (flynn/noise).
// Spec: https://noiseprotocol.org/noise.html
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

const noisePrologue = 'remote-cl/noise/1';
const _protocolName = 'Noise_IK_25519_ChaChaPoly_SHA256';
const _hashLen = 32;
const _dhLen = 32;
const _tagLen = 16;

final _x25519 = X25519();
final _aead = Chacha20.poly1305Aead();
final _sha256 = Sha256();
final _hmac = Hmac.sha256();

class NoiseException implements Exception {
  NoiseException(this.message);
  final String message;
  @override
  String toString() => 'NoiseException: $message';
}

/// A static or ephemeral X25519 key pair as raw bytes.
class DhKeyPair {
  DhKeyPair(this.privateKey, this.publicKey);
  final Uint8List privateKey;
  final Uint8List publicKey;

  static Future<DhKeyPair> generate() async {
    final kp = await _x25519.newKeyPair();
    final priv = await kp.extractPrivateKeyBytes();
    final pub = await kp.extractPublicKey();
    return DhKeyPair(Uint8List.fromList(priv), Uint8List.fromList(pub.bytes));
  }

  static Future<DhKeyPair> fromPrivate(List<int> priv) async {
    final kp = await _x25519.newKeyPairFromSeed(priv);
    final pub = await kp.extractPublicKey();
    return DhKeyPair(Uint8List.fromList(priv), Uint8List.fromList(pub.bytes));
  }
}

Future<Uint8List> _dh(DhKeyPair local, List<int> remotePublic) async {
  final kp = await _x25519.newKeyPairFromSeed(local.privateKey);
  final shared = await _x25519.sharedSecretKey(
    keyPair: kp,
    remotePublicKey: SimplePublicKey(remotePublic, type: KeyPairType.x25519),
  );
  return Uint8List.fromList(await shared.extractBytes());
}

Future<Uint8List> _hash(List<int> data) async => Uint8List.fromList((await _sha256.hash(data)).bytes);

Future<Uint8List> _hmacSha256(List<int> key, List<int> data) async =>
    Uint8List.fromList((await _hmac.calculateMac(data, secretKey: SecretKey(key))).bytes);

/// Noise HKDF: two or three outputs from chaining key [ck] and [ikm].
Future<List<Uint8List>> _hkdf(List<int> ck, List<int> ikm, int outputs) async {
  final temp = await _hmacSha256(ck, ikm);
  final o1 = await _hmacSha256(temp, [1]);
  final o2 = await _hmacSha256(temp, [...o1, 2]);
  if (outputs == 2) return [o1, o2];
  final o3 = await _hmacSha256(temp, [...o2, 3]);
  return [o1, o2, o3];
}

/// ChaChaPoly nonce: 32 zero bits, then the counter as 64-bit little endian.
Future<List<Uint8List>> _encryptFrom(Uint8List key, int n, List<Uint8List> plaintexts) async {
  final aead = Chacha20.poly1305Aead();
  final secret = SecretKey(key);
  final out = <Uint8List>[];
  for (final p in plaintexts) {
    final box = await aead.encrypt(p, secretKey: secret, nonce: _nonce(n++));
    final ct = Uint8List(box.cipherText.length + box.mac.bytes.length)
      ..setRange(0, box.cipherText.length, box.cipherText)
      ..setRange(box.cipherText.length, box.cipherText.length + box.mac.bytes.length, box.mac.bytes);
    out.add(ct);
  }
  return out;
}

Uint8List _nonce(int n) {
  final b = ByteData(12);
  b.setUint32(4, n & 0xffffffff, Endian.little);
  b.setUint32(8, (n >> 32) & 0xffffffff, Endian.little);
  return b.buffer.asUint8List();
}

/// A transport cipher: one direction of an established session.
class CipherState {
  CipherState([this._key]);
  Uint8List? _key;
  int _n = 0;

  bool get hasKey => _key != null;

  Future<Uint8List> encrypt(List<int> plaintext, {List<int> ad = const []}) async {
    final k = _key;
    if (k == null) return Uint8List.fromList(plaintext);
    final box = await _aead.encrypt(plaintext, secretKey: SecretKey(k), nonce: _nonce(_n), aad: ad);
    _n++;
    return Uint8List.fromList([...box.cipherText, ...box.mac.bytes]);
  }

  /// Encrypts [plaintexts] in order, as that many [encrypt] calls would,
  /// on another isolate: a large message's frames (an upload's) took the
  /// UI isolate long enough to stall the app.
  Future<List<Uint8List>> encryptAll(List<Uint8List> plaintexts) async {
    final k = _key;
    if (k == null) return plaintexts;
    final start = _n;
    _n += plaintexts.length;
    if (const bool.fromEnvironment('dart.library.js_interop')) return _encryptFrom(k, start, plaintexts);
    return Isolate.run(() => _encryptFrom(k, start, plaintexts));
  }

  Future<Uint8List> decrypt(List<int> ciphertext, {List<int> ad = const []}) async {
    final k = _key;
    if (k == null) return Uint8List.fromList(ciphertext);
    if (ciphertext.length < _tagLen) throw NoiseException('ciphertext too short');
    final split = ciphertext.length - _tagLen;
    try {
      final clear = await _aead.decrypt(
        SecretBox(ciphertext.sublist(0, split), nonce: _nonce(_n), mac: Mac(ciphertext.sublist(split))),
        secretKey: SecretKey(k),
        aad: ad,
      );
      _n++;
      return Uint8List.fromList(clear);
    } on SecretBoxAuthenticationError {
      throw NoiseException('decryption failed');
    }
  }
}

class _SymmetricState {
  late Uint8List ck;
  late Uint8List h;
  final cs = CipherState();

  Future<void> init() async {
    final name = utf8.encode(_protocolName);
    // The name is exactly HASHLEN bytes, so it is used as is.
    h = Uint8List(_hashLen)..setAll(0, name);
    ck = Uint8List.fromList(h);
  }

  Future<void> mixHash(List<int> data) async => h = await _hash([...h, ...data]);

  Future<void> mixKey(List<int> ikm) async {
    final out = await _hkdf(ck, ikm, 2);
    ck = out[0];
    cs._key = out[1];
    cs._n = 0;
  }

  Future<Uint8List> encryptAndHash(List<int> plaintext) async {
    final ct = await cs.encrypt(plaintext, ad: h);
    await mixHash(ct);
    return ct;
  }

  Future<Uint8List> decryptAndHash(List<int> ciphertext) async {
    final pt = await cs.decrypt(ciphertext, ad: h);
    await mixHash(ciphertext);
    return pt;
  }

  Future<(CipherState, CipherState)> split() async {
    final out = await _hkdf(ck, const [], 2);
    return (CipherState(out[0]), CipherState(out[1]));
  }
}

/// The initiator side of an IK handshake.
class NoiseInitiator {
  NoiseInitiator({required this.staticKey, required this.remoteStatic});
  final DhKeyPair staticKey;
  final Uint8List remoteStatic;

  final _ss = _SymmetricState();
  late DhKeyPair _e;

  /// Message 1: -> e, es, s, ss, payload.
  Future<Uint8List> writeMessage1(List<int> payload) async {
    await _ss.init();
    await _ss.mixHash(utf8.encode(noisePrologue));
    await _ss.mixHash(remoteStatic); // pre-message: <- s
    _e = await DhKeyPair.generate();
    final out = BytesBuilder();
    out.add(_e.publicKey);
    await _ss.mixHash(_e.publicKey);
    await _ss.mixKey(await _dh(_e, remoteStatic));
    out.add(await _ss.encryptAndHash(staticKey.publicKey));
    await _ss.mixKey(await _dh(staticKey, remoteStatic));
    out.add(await _ss.encryptAndHash(payload));
    return out.toBytes();
  }

  /// Message 2: <- e, ee, se, payload. Returns the payload and the send
  /// and receive ciphers.
  Future<(Uint8List, CipherState, CipherState)> readMessage2(List<int> msg) async {
    if (msg.length < _dhLen + _tagLen) throw NoiseException('handshake reply too short');
    final re = msg.sublist(0, _dhLen);
    await _ss.mixHash(re);
    await _ss.mixKey(await _dh(_e, re));
    await _ss.mixKey(await _dh(staticKey, re));
    final payload = await _ss.decryptAndHash(msg.sublist(_dhLen));
    final (c1, c2) = await _ss.split();
    // c1 carries initiator-to-responder traffic.
    return (payload, c1, c2);
  }
}
