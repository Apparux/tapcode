// 搬自 web/src/steer.test.ts（預期值不改）：⚡ 送進 CLI 的訊息什麼時候算出現在對話裡。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/composer.dart' show pillsOf, splitUploadRefs;
import 'package:tap_code/logic/steer.dart';
import 'package:tap_code/logic/transcript.dart';

void main() {
  const a = '.tap-code/uploads/cat-123abc.png';
  const b = '.tap-code/uploads/dog-456def.png';

  test('Claude 與 Codex 的圖片引用能配回已拆圖的正文，純圖只認領新且張數相符的紀錄', () {
    for (final sent in ['@$a @$b 比較', '$a $b 比較']) {
      expect(landed(pendingSteer(sent, []), [UserItem(key: 'result', text: '比較', images: 2)]), isTrue);
    }
    final old = UserItem(key: 'old', text: '', images: 2);
    final sent = pendingSteer('@$a @$b', [old]);
    expect(
      landedItem(
        sent,
        [
          old,
          UserItem(key: 'wrong', text: '', images: 1),
          UserItem(key: 'taken', text: '', images: 2),
          UserItem(key: 'new', text: '', images: 2),
        ],
        claimed: {'taken'},
      )?.key,
      'new',
    );
    const doc = '.tap-code/uploads/notes-123abc.pdf';
    expect(landed(pendingSteer('@$a @$doc', []), [UserItem(key: 'mixed', text: '@$doc', images: 1)]), isTrue);
    const absoluteDoc = '/work/team/.tap-code/uploads/plan-999abc.pdf';
    expect(landed(pendingSteer('$absoluteDoc 看附件', []), [UserItem(key: 'file', text: '$absoluteDoc 看附件')]), isTrue);
  });

  test('統籌前言＋只送圖片（後端拆圖後只剩前言）應能認領；無圖純前言不得認領', () {
    const preface = '【Tap-Code 角色说明已更新】\n你是统筹。\n\n以下是用户的消息：';
    final steer = pendingSteer('@$a', []);
    expect(landed(steer, [UserItem(key: 'r', text: preface, images: 1)]), isTrue);
    expect(landed(steer, [UserItem(key: 'pure', text: preface)]), isFalse);
  });

  test('往前補進較早一頁紀錄時，排在送出錨點之前的舊純圖不應被認領；找不到錨點時退回 seen', () {
    final anchor = UserItem(key: 'latest', text: '上一则');
    final steer = pendingSteer('@$a', [anchor]);
    expect(landedItem(steer, [UserItem(key: 'older', text: '', images: 1), anchor])?.key, isNull);
    expect(
      landedItem(steer, [
        UserItem(key: 'older', text: '', images: 1),
        anchor,
        UserItem(key: 'after', text: '', images: 1),
      ])?.key,
      'after',
    );
    // 整份重讀找不到 afterKey 時退回只依 seen 排除。
    expect(landedItem(steer, [UserItem(key: 'reloaded', text: '', images: 1)])?.key, 'reloaded');
  });

  test('有文字時亦核對附件張數：不認領無圖或張數不符的同文紀錄', () {
    final one = pendingSteer('@$a 比较', []);
    expect(landedItem(one, [UserItem(key: 'plain', text: '比较')])?.key, isNull);
    expect(landedItem(one, [UserItem(key: 'two', text: '比较', images: 2)])?.key, isNull);
    expect(landedItem(one, [UserItem(key: 'exact', text: '比较', images: 1)])?.key, 'exact');
  });

  test('引用在中間／結尾、中文檔名與團隊工作樹絕對路徑改寫皆能對上真實紀錄格式', () {
    const zh = '.tap-code/uploads/我的-截图-1-abcdef12.png';
    expect(landed(pendingSteer('看 @$zh 和 @$a 结尾 @$b', []), [UserItem(key: 'r', text: '看 和 结尾', images: 3)]), isTrue);
    expect(landed(pendingSteer('看这个 $a\n第二行 $b', []), [UserItem(key: 'r2', text: '看这个\n第二行', images: 2)]), isTrue);
    // 團隊工作樹：草稿是相對引用，送出時改寫成絕對路徑，後端不拆絕對路徑故紀錄保留絕對路徑且 images 為 0。
    final s = pendingSteer('@$a 看图', []);
    expect(landed(s, [UserItem(key: 'wt1', text: '@/work/wt-1/$a 看图')]), isTrue);
    const preface = '【Tap-Code 角色说明已更新】\n你是统筹。\n\n以下是用户的消息：\n';
    expect(landed(s, [UserItem(key: 'wt2', text: '$preface@/work/wt-1/$a 看图')]), isTrue);
    expect(landed(pendingSteer('@$a', []), [UserItem(key: 'wt3', text: '@/work/wt-1/$a')]), isTrue);
    // Windows 反斜線相對引用與磁碟機工作樹絕對路徑引用皆能拆離配對，不會殘留「已发送」暫時氣泡。
    const winRel = r'.tap-code\uploads\我的-截图-1-abcdef12.png';
    const winAbs = r'C:\Users\demo\work\wt-1\.tap-code\uploads\cat-123abc.png';
    expect(landed(pendingSteer('看 @$winRel 结尾', []), [UserItem(key: 'w1', text: '看 结尾', images: 1)]), isTrue);
    expect(landed(pendingSteer('看图 $winAbs', []), [UserItem(key: 'w2', text: '看图 $winAbs')]), isTrue);
    expect(landed(pendingSteer('@$a 看图', []), [UserItem(key: 'w3', text: '@$winAbs 看图')]), isTrue);
    expect(
      landed(
        pendingSteer('第一行\r\n第二行\r\n第三行', []),
        [UserItem(key: 'crlf', text: '第一行\n第二行\n第三行')],
      ),
      isTrue,
    );
  });

  test('比對模式拆離引用不汙染輸入卡的 _knownPaths', () {
    const p = '.tap-code/uploads/zz-abcdef.png';
    expect(pillsOf('abc$p'), isEmpty);
    splitUploadRefs('看 $p');
    splitUploadRefs('看 /abs/dir/$p');
    expect(pillsOf('abc$p'), isEmpty);
    pillsOf(' $p');
    expect(pillsOf('abc$p').length, 1);
  });
  group('pending steer', () {
    final before = <Item>[UserItem(key: 'u1', text: '修复登录页'), AssistantItem(key: 'a1', text: '好的')];

    test('lands only when a new message with the same start shows up', () {
      final steer = pendingSteer('先别改  样式\n只修键盘', before);
      expect(landed(steer, before), isFalse);
      final later = [...before, StepsItem(key: 't1', steps: const [])];
      expect(landed(steer, later), isFalse);
      expect(landed(steer, [...later, UserItem(key: 'q1', text: '先别改 样式 只修键盘')]), isTrue);
    });

    test('ignores an identical message that was already there', () {
      final steer = pendingSteer('修复登录页', before);
      expect(landed(steer, before), isFalse);
      expect(landed(steer, [...before, UserItem(key: 'u2', text: '修复登录页')]), isTrue);
    });

    test('matches long messages by their beginning', () {
      final long = '长' * 400;
      final steer = pendingSteer(long, const []);
      expect(landed(steer, [UserItem(key: 'q', text: '${'长' * 200}…')]), isTrue);
    });
  });

  test('landedItem 傳回出現的那一則；送出當下的你的訊息記在 seen，每一則有自己的 id', () {
    final first = pendingSteer('also check the logs', [UserItem(key: 'u1', text: 'also check the logs')]);
    final second = pendingSteer('also check the logs', const []);
    expect(first.seen, {'u1'});
    expect(first.id, isNot(second.id));
    final items = <Item>[
      UserItem(key: 'u1', text: 'also check the logs'),
      UserItem(key: 'u2', text: ' also   check the logs '),
    ];
    expect(landedItem(first, items)?.key, 'u2');
    expect(landedItem(second, items)?.key, 'u1');
  });

  group('CLI 改寫了送進去的文字', () {
    MessageOrigin origin(String id) => MessageOrigin(source: 'user', id: id);

    test('執行內核認出的那一則（origin.id 相同）直接算出現，不看文字', () {
      final steer = pendingSteer('原文', const [], kind: PendingSendKind.sent).copyWith(originId: 'o1');
      final items = <Item>[UserItem(key: 'u1', text: '完全不同的文字', origin: origin('o1'))];
      expect(landedItem(steer, items)?.key, 'u1');
      // 已被另一則認領的不算。
      expect(landedItem(steer, items, claimed: {'u1'}), isNull);
    });

    test('執行內核已認定是另一次送出的，就算文字相同也不是這一則', () {
      final steer = pendingSteer('继续', const [], kind: PendingSendKind.sent).copyWith(originId: 'o2');
      final items = <Item>[
        UserItem(key: 'u1', text: '继续', origin: origin('o1')),
        UserItem(key: 'u2', text: '继续', origin: origin('o2')),
      ];
      expect(landedItem(steer, items)?.key, 'u2');
      // 沒有送出記錄 ID 的（舊版內核、經佇列送出的）照文字認領。
      expect(landedItem(pendingSteer('继续', const []), items)?.key, 'u1');
    });

    test('Claude Code 刪掉零寬空格、字形選擇符、軟連字號、方向控制字元後仍對得上', () {
      const sent = '\u200B我發現的\u2060六個問題\uFEFF\n1. 遠端\u00AD核心 C\uFE0FD \u202EP0\u{E0041}';
      final items = <Item>[UserItem(key: 'u1', text: '我發現的六個問題\n1. 遠端核心 CD P0')];
      expect(landedItem(pendingSteer(sent, const []), items)?.key, 'u1');
      // U+0085、U+2028 被 CLI 改成換行。
      expect(
        landed(pendingSteer('第一行\u0085第二行\u2028第三行', const []), [UserItem(key: 'u2', text: '第一行\n第二行\n第三行')]),
        isTrue,
      );
    });

    test('開頭的標點、跳脫或符號被改寫時，文字與數字相同也算；文字不同或太短不算', () {
      const sent = '请检查共享文件夹：推送前列出将提交的文件（新增、修改、删除）🔴';
      expect(
        landed(pendingSteer(sent, const []), [UserItem(key: 'u1', text: '请检查共享文件夹: 推送前列出将提交的文件(新增,修改,删除)')]),
        isTrue,
      );
      expect(landed(pendingSteer(sent, const []), [UserItem(key: 'u1', text: '请检查共享文件夹：推送前列出将提交的目录')]), isFalse);
      expect(landed(pendingSteer('好的。', const []), [UserItem(key: 'u1', text: '好的！')]), isFalse);
      // 待發送清單之間（同一台送出的原文）仍要開頭相同。
      expect(
        matchesNormalizedSent(normalizeSentText(sent), normalizeSentText('请检查共享文件夹: 推送前列出将提交的文件(新增,修改,删除)')),
        isFalse,
      );
    });
  });
}
