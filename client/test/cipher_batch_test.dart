import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/core/noise.dart';

void main() {
  test("frames encrypted together on another isolate decrypt in order, nonces carrying on", () async {
    final key = Uint8List.fromList(List.generate(32, (i) => i));
    final send = CipherState(key), recv = CipherState(Uint8List.fromList(key));
    Uint8List msg(int n, int len) => Uint8List.fromList(List.generate(len, (i) => (i * 7 + n) & 0xff));
    final first = await send.encrypt(msg(0, 10));
    final batch = await send.encryptAll([msg(1, 60001), msg(2, 60001), msg(3, 5)]);
    final after = await send.encrypt(msg(4, 10));
    expect(await recv.decrypt(first), msg(0, 10));
    expect(await recv.decrypt(batch[0]), msg(1, 60001));
    expect(await recv.decrypt(batch[1]), msg(2, 60001));
    expect(await recv.decrypt(batch[2]), msg(3, 5));
    expect(await recv.decrypt(after), msg(4, 10));
  });
}
