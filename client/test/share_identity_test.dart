import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/data/storage.dart';

class _Mem implements KeyValueStore {
  final data = <String, String>{};
  @override
  Future<String?> read(String key) async => data[key];
  @override
  Future<void> write(String key, String value) async => data[key] = value;
  @override
  Future<void> delete(String key) async => data.remove(key);
}

void main() {
  test('each share scope has its own identity, stable across calls', () async {
    final s = AppStorage(_Mem());
    final a = await s.identity(scope: 'a');
    final b = await s.identity(scope: 'b');
    final plain = await s.identity();
    expect(a.privateKey, isNot(b.privateKey));
    expect(plain.privateKey, isNot(a.privateKey));
    expect((await s.identity(scope: 'a')).privateKey, a.privateKey);
    expect((await s.identity()).privateKey, plain.privateKey);
  });
}
