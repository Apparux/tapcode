// 部署後讓開著的網頁版換成新版（lib/logic/client_update.dart 與 lib/state/client_update.dart，網頁端 update.ts）：比建置號、提示、
// 回到前景時能換就換、同一個新版只自己換一次、有沒保存的修改時不換。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/client_update.dart';
import 'package:tap_code/state/client_update.dart';

void main() {
  test('看得出建置號才比，不同就是部署了新版', () {
    expect(clientOutdated('240', '241'), isTrue);
    expect(clientOutdated('241', '240'), isTrue);
    expect(clientOutdated('240', '240'), isFalse);
    expect(clientOutdated('', '241'), isFalse);
    expect(clientOutdated('0', '241'), isFalse);
    expect(clientOutdated('240', null), isFalse);
    expect(clientOutdated('240', '0'), isFalse);
  });

  test('換好之後的提示：兩分鐘內記的才算', () {
    final now = DateTime(2026, 11, 25, 10).millisecondsSinceEpoch;
    expect(tookUpdated(updatedMark(now - 1000), now), isTrue);
    expect(tookUpdated(updatedMark(now - 200000), now), isFalse);
    expect(tookUpdated('{"kind":"apply","at":$now}', now), isFalse);
    expect(tookUpdated('壞掉的', now), isFalse);
    expect(updatedText('0.1.0-preview.450'), '已更新到 0.1.0-preview.450');
    expect(updatedText(null), '已更新到新版本');
  });

  group('ClientUpdate', () {
    late Map<String, String> session;
    late String? deployed;
    late bool visible;
    late bool typing;
    late int reloads;
    ClientUpdate make() => ClientUpdate(
      build: '240',
      fetch: () async => deployed,
      visible: () => visible,
      reloadPage: () => reloads++,
      typing: () => typing,
      read: (key) => session[key],
      write: (key, value) {
        if (value == null) {
          session.remove(key);
        } else {
          session[key] = value;
        }
      },
    );

    setUp(() {
      session = {};
      deployed = '240';
      visible = true;
      typing = false;
      reloads = 0;
    });

    test('一樣的版本什麼都不做；部署了新版先提示，不自己換', () async {
      final update = make();
      var told = 0;
      update.addListener(() => told++);
      await update.check();
      expect(update.ready, isFalse);
      deployed = '241';
      await update.check();
      expect(update.ready, isTrue);
      expect(told, 1);
      expect(reloads, 0);
    });

    test('回到前景、沒在做事：自己換一次，載入後提示；同一個新版不再自己換', () async {
      deployed = '241';
      await make().check(returning: true);
      expect(reloads, 1);
      // 換了還是舊的（拿到快取的頁面）：留給提示。
      final again = make();
      await again.check(returning: true);
      expect(reloads, 1);
      expect(again.ready, isTrue);
      expect(again.takeUpdated(), isTrue);
      expect(again.takeUpdated(), isFalse);
      // 再部署一版：照樣換。
      deployed = '242';
      await make().check(returning: true);
      expect(reloads, 2);
    });

    test('正在打字、有沒保存的修改、頁面在背景：不自己換', () async {
      deployed = '241';
      typing = true;
      final update = make();
      await update.check(returning: true);
      expect(reloads, 0);
      typing = false;
      var dirty = true;
      update.holdWhile(#settings, () => dirty);
      await update.check(returning: true);
      expect(reloads, 0);
      dirty = false;
      await update.check(returning: true);
      expect(reloads, 1);
      update.release(#settings);
      visible = false;
      deployed = '242';
      await update.check(returning: true);
      expect(reloads, 1);
    });

    test('「重新载入」直接換，不記成自己換的', () {
      final update = make()..reload();
      expect(reloads, 1);
      expect(update.takeUpdated(), isFalse);
    });
  });
}
