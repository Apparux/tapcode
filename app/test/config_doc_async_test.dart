// 後端非同步轉換仍走 ConfigDoc 的保存佇列：連續欄位、版本衝突與撤銷都必須以最新原文為準。
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/logic/agent_files.dart';
import 'package:tap_code/state/config_doc.dart';

void main() {
  test('非同步轉換按保存順序取得最新內容，撤銷只還原最後一項', () async {
    var text = '# existing\n';
    var version = 1;
    final seen = <String>[];
    final block = Completer<void>();
    final doc = ConfigDoc(
      DocSource(
        load: () async => AgentFileOpened(path: 'config.toml', content: text, etag: '$version'),
        save: (next, etag) async {
          expect(etag, '$version');
          text = next;
          return '${++version}';
        },
      ),
    );
    addTearDown(doc.dispose);
    await doc.reload();
    final first = doc.write((latest) async {
      seen.add(latest);
      await block.future;
      return '${latest}first = 1\n';
    });
    final second = doc.write((latest) async {
      seen.add(latest);
      return '${latest}second = 2\n';
    });
    await Future<void>.delayed(Duration.zero);
    expect(seen, ['# existing\n']);
    block.complete();
    expect(await first, isTrue);
    expect(await second, isTrue);
    expect(seen, ['# existing\n', '# existing\nfirst = 1\n']);
    expect(text, '# existing\nfirst = 1\nsecond = 2\n');
    doc.undo();
    await Future<void>.delayed(Duration.zero);
    expect(text, '# existing\nfirst = 1\n');
  });

  test('保存衝突重新讀取與非同步轉換，其他欄位保留；轉換失敗不寫檔', () async {
    var text = '# original\n';
    var version = 1;
    var conflict = true;
    final seen = <String>[];
    final saved = <String>[];
    final doc = ConfigDoc(
      DocSource(
        load: () async => AgentFileOpened(path: 'config.toml', content: text, etag: '$version'),
        save: (next, etag) async {
          if (conflict) {
            conflict = false;
            text = '# external\n';
            version++;
            throw const ApiError('文件已被修改', 409);
          }
          expect(etag, '$version');
          saved.add(next);
          text = next;
          return '${++version}';
        },
      ),
    );
    addTearDown(doc.dispose);
    await doc.reload();
    expect(
      await doc.write((latest) async {
        seen.add(latest);
        return '${latest}name = "proxy"\n';
      }),
      isTrue,
    );
    expect(seen, ['# original\n', '# external\n']);
    expect(saved, ['# external\nname = "proxy"\n']);
    expect(await doc.write((latest) async => throw const ApiError('供应者已存在', 400)), isFalse);
    expect(doc.error, '供应者已存在');
    expect(saved, hasLength(1));
  });

  test('寫入失敗可以重試：照剛才那一項套在最新的內容上再存一次，存好後不再能重試', () async {
    var text = '{}\n';
    var version = 1;
    var fail = true;
    final doc = ConfigDoc(
      DocSource(
        load: () async => AgentFileOpened(path: 'settings.json', content: text, etag: '$version'),
        save: (next, etag) async {
          if (fail) throw const ApiError('网络中断', 502);
          text = next;
          return '${++version}';
        },
      ),
    );
    addTearDown(doc.dispose);
    await doc.reload();
    expect(await doc.writeJson((settings) => {...settings, 'model': 'opus'}), isFalse);
    expect(doc.error, '网络中断');
    expect(doc.canRetry, isTrue);
    fail = false;
    expect(await doc.retry(), isTrue);
    expect(text, contains('opus'));
    expect(doc.error, isNull);
    expect(doc.canRetry, isFalse);
    // 重試存好的也能撤銷。
    expect(doc.canUndo, isTrue);
  });

  test('修改本身丟錯（設定檔格式有误）不給重試：再存一次也一樣', () async {
    final doc = ConfigDoc(
      DocSource(
        load: () async => const AgentFileOpened(path: 'settings.json', content: '{ broken', etag: '1'),
        save: (next, etag) async => '2',
      ),
    );
    addTearDown(doc.dispose);
    await doc.reload();
    expect(await doc.writeJson((settings) => {...settings, 'model': 'opus'}), isFalse);
    expect(doc.error, contains('格式有误'));
    expect(doc.canRetry, isFalse);
    expect(await doc.retry(), isFalse);
  });
}
