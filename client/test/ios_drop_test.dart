import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cl/platform/ios_drop.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> send(String method, Object? args) async {
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
      'remote_cl/drop',
      const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)),
      (_) {},
    );
  }

  test('a drop goes to the newest place in view, hovering shows', () async {
    final first = <List<String>>[], second = <List<String>>[];
    var secondInView = true;
    bool firstActive() => true;
    bool secondActive() => secondInView;
    final undoFirst = IosDrop.register(first.add, firstActive);
    final undoSecond = IosDrop.register(second.add, secondActive);

    await send('hover', true);
    expect(IosDrop.hovering.value, isTrue);
    expect(IosDrop.isTarget(secondActive), isTrue);
    await send('drop', ['/tmp/drop-1/IMG_0001.jpeg']);
    expect(second, [
      ['/tmp/drop-1/IMG_0001.jpeg'],
    ]);
    expect(first, isEmpty);
    await send('hover', false);
    expect(IosDrop.hovering.value, isFalse);

    // The newer place out of view (a page pushed over it): the older takes it.
    secondInView = false;
    await send('drop', ['/tmp/drop-2/a.pdf']);
    expect(first, [
      ['/tmp/drop-2/a.pdf'],
    ]);
    undoSecond();
    undoFirst();
  });
}
