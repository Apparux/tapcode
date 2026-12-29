import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/tab_overview.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/session_digest.dart';
import 'package:tap_code/state/workspace.dart';

Session _session({
  required String id,
  String title = '会话',
  String agent = 'claude',
  String status = 'running',
  String? topic,
  CliState? cli,
  Approval? approval,
  Activity? activity,
  int? seenAt,
}) => Session(
  id: id,
  projectId: 'p1',
  title: title,
  agent: agent,
  executable: agent,
  createdAt: 1000,
  status: status,
  topic: topic,
  cli: cli,
  approval: approval,
  activity: activity,
  seenAt: seenAt,
);

TabCardDigest _card(
  String id, {
  required String title,
  String? place,
  String? lastUser,
  String? lastReply,
  TabCardApprovalView? approval,
}) => TabCardDigest(
  id: id,
  title: title,
  mark: approval != null ? TabCardMark.waiting : TabCardMark.none,
  exited: false,
  place: place,
  cliName: 'Claude Code',
  approval: approval,
  lastUser: lastUser,
  lastReply: lastReply,
  footerLeft: 'Claude Code',
  footerRight: '刚刚',
);

void main() {
  group('分組（pile）建立、排序與自動解散', () {
    test('拖到目標卡片上合併為一組，標籤順序緊接在該組之後；低於兩張時自動解散', () {
      final merged = mergeTabIntoPile(
        openIds: const ['a', 'b', 'c', 'd'],
        piles: const {},
        draggedId: 'd',
        targetId: 'b',
        newPileId: 'p1',
      );
      expect(merged.ids, ['a', 'b', 'd', 'c']);
      expect(merged.piles, {'b': 'p1', 'd': 'p1'});

      // 再將 a 併入同一組，排在組尾 d 之後。
      final merged3 = mergeTabIntoPile(
        openIds: merged.ids,
        piles: merged.piles,
        draggedId: 'a',
        targetId: 'b',
        newPileId: 'p2',
      );
      expect(merged3.ids, ['b', 'd', 'a', 'c']);
      expect(merged3.piles, {'b': 'p1', 'd': 'p1', 'a': 'p1'});

      // 把 d 拖出單獨排序後，原組仍有 b 與 a；再把 a 拖出後，只剩 b 一張的分組自動解散。
      final afterFirstOut = reorderTabInOverview(
        openIds: merged3.ids,
        draggedOrder: const ['b', 'a', 'c', 'd'],
        piles: merged3.piles,
        draggedId: 'd',
      );
      expect(afterFirstOut.piles, {'b': 'p1', 'a': 'p1'});

      final dissolved = reorderTabInOverview(
        openIds: afterFirstOut.ids,
        draggedOrder: const ['a', 'b', 'c', 'd'],
        piles: afterFirstOut.piles,
        draggedId: 'a',
      );
      expect(dissolved.piles, isEmpty);
    });

    test('parseTabPiles 與 sanitizeTabPiles 會濾除已關閉標籤並解散孤立單卡', () {
      final parsed = parseTabPiles({'a': 'g1', 'b': 'g1', 'c': 'g2'});
      expect(parsed, {'a': 'g1', 'b': 'g1'});
      expect(sanitizeTabPiles(parsed, const ['a', 'x']), isEmpty);
      expect(replaceTabInPiles(parsed, 'b', 'b2'), {'a': 'g1', 'b2': 'g1'});
    });
  });

  group('格位計算（computeTabOverviewLayout）', () {
    test('電腦 1280 寬扣掉 272 側欄（1008）時排成 3 欄、每張 300×238、間隔 20、左右留 32', () {
      final layout = computeTabOverviewLayout(
        ids: const ['s1', 's2', 's3', 's4', 's5', 's6'],
        piles: const {},
        waitingIds: const {'s2'},
        tallPhoneIds: const {'s2'},
        width: 1008,
        viewportHeight: 860,
        mobile: false,
      );
      expect(layout.cols, 3);
      final c1 = layout.cells['s1']!;
      final c2 = layout.cells['s2']!;
      final c4 = layout.cells['s4']!;
      expect(c1.x, 32);
      expect(c1.y, 84);
      expect(c1.w, 300);
      expect(c1.h, 238);
      expect(c2.x, 32 + 300 + 20);
      expect(c4.x, 32);
      expect(c4.y, 84 + 238 + 20);
      expect(layout.maxScroll, 0);
    });

    test('組內卡片錯開 40px 疊放，整組總高仍為 238，且等待處理的卡片永遠排在最上層', () {
      final layout = computeTabOverviewLayout(
        ids: const ['waitTab', 'idleTab', 'otherTab'],
        piles: const {'waitTab': 'p1', 'idleTab': 'p1'},
        waitingIds: const {'waitTab'},
        tallPhoneIds: const {},
        width: 1008,
        viewportHeight: 860,
        mobile: false,
      );
      expect(layout.units.length, 2);
      expect(layout.units.first.ids, ['idleTab', 'waitTab']);

      final bottom = layout.cells['idleTab']!;
      final top = layout.cells['waitTab']!;
      expect(bottom.y, 84);
      expect(bottom.h, 198);
      expect(bottom.depth, 1);
      expect(top.y, 84 + 40);
      expect(top.h, 198);
      expect(top.depth, 0);
      expect(top.y + top.h - bottom.y, 238);
    });

    test('手機 390 寬為單欄整寬（366），一般卡高 130、待處理卡高 150、間隔 10', () {
      final layout = computeTabOverviewLayout(
        ids: const ['a', 'b', 'c'],
        piles: const {'a': 'p1', 'b': 'p1'},
        waitingIds: const {'b'},
        tallPhoneIds: const {'b'},
        width: 390,
        viewportHeight: 844,
        mobile: true,
      );
      expect(layout.cols, 1);
      expect(layout.cells['a']!.x, 12);
      expect(layout.cells['a']!.w, 366);
      expect(layout.cells['a']!.h, 130);
      expect(layout.cells['b']!.y, 60 + 130 + 10);
      expect(layout.cells['b']!.h, 150);
      expect(layout.cells['c']!.y, 60 + 130 + 10 + 150 + 10);
    });
  });

  group('拖動命中、排序與拋出／左滑關閉門檻', () {
    test('指標進入目標卡片中心區域時命中合併目標，移出後改按最近中心重新排序', () {
      final layout = computeTabOverviewLayout(
        ids: const ['a', 'b', 'c'],
        piles: const {},
        waitingIds: const {},
        tallPhoneIds: const {},
        width: 1008,
        viewportHeight: 860,
        mobile: false,
      );
      final targetCell = layout.cells['b']!;
      expect(
        hitTestPileTarget(
          draggedId: 'a',
          pointerX: targetCell.centerX + 20,
          pointerY: targetCell.centerY - 15,
          layout: layout,
        ),
        'b',
      );
      expect(
        hitTestPileTarget(
          draggedId: 'a',
          pointerX: targetCell.x + targetCell.w - 4,
          pointerY: targetCell.centerY,
          layout: layout,
        ),
        isNull,
      );

      // 拖過 b 的中線右側時，a 排到 b 與 c 之間。
      final reordered = computeDragReorder(
        openIds: const ['a', 'b', 'c'],
        draggedId: 'a',
        pointerX: targetCell.centerX + 95,
        pointerY: targetCell.centerY,
        cells: layout.cells,
      );
      expect(reordered, ['b', 'a', 'c']);
    });

    test('向上快速拋出與手機左滑門檻符合規格', () {
      expect(shouldTossCloseDesktop(dy: -80, vyPxPerSec: -920), isTrue);
      expect(shouldTossCloseDesktop(dy: -30, vyPxPerSec: -920), isFalse);
      expect(shouldTossCloseDesktop(dy: -80, vyPxPerSec: -400), isFalse);

      expect(shouldSwipeCloseMobile(dx: -130, vxPxPerSec: -100, cardWidth: 366), isTrue);
      expect(shouldSwipeCloseMobile(dx: -40, vxPxPerSec: -620, cardWidth: 366), isTrue);
      expect(shouldSwipeCloseMobile(dx: -40, vxPxPerSec: -200, cardWidth: 366), isFalse);

      expect(isTopbarPullDownIntent(dx: 3, dy: 14), isTrue);
      expect(isTopbarPullDownIntent(dx: 18, dy: 12), isFalse);
    });
  });

  group('篩選（標題優先）與方向鍵選擇', () {
    test('篩選時標題符合的卡片優先於僅內文符合的卡片被選中', () {
      final cards = [
        _card('c1', title: '整理部署脚本', place: 'tap-code', lastReply: '已经核对登录流程与会话状态'),
        _card('c2', title: '修复登录重连', place: 'web-app', lastReply: '处理 token 刷新'),
        _card('c3', title: '每周报表', place: 'ops', lastReply: '无相关内容'),
      ];
      final result = filterTabOverview(cards: cards, query: '登录');
      expect(result.matchedIds, {'c1', 'c2'});
      // c1 雖然排在前面且回覆內含「登录」，但 c2 標題含「登录」，必須優先選中 c2。
      expect(result.selectedId, 'c2');
    });

    test('方向鍵移動：未篩選時支援左右 ±1 與上下 ±cols，篩選中只走命中的卡片', () {
      const order = ['s1', 's2', 's3', 's4', 's5'];
      expect(moveOverviewSelection(order: order, currentId: 's1', activeSessionId: 's1', delta: 3), 's4');
      expect(moveOverviewSelection(order: order, currentId: 's4', activeSessionId: 's1', delta: -3), 's1');
      expect(
        moveOverviewSelection(
          order: order,
          currentId: 's1',
          activeSessionId: 's1',
          delta: 1,
          matchedIds: const {'s1', 's4'},
        ),
        's4',
      );
    });
  });

  group('卡片摘要與待處理動作分類', () {
    test('命令批准直接顯示允许／拒绝；單題單選顯示選項；多題或複選改為打开处理', () {
      final cmdSession = _session(
        id: 'cmd',
        approval: const Approval(
          id: 'ap1',
          tool: 'Bash',
          summary: '运行发布检查',
          detail: 'scripts/release-check.sh --dry-run',
          detailKind: 'command',
        ),
      );
      final cmdView = classifyTabCardApproval(cmdSession, streamMounted: false, mobile: false);
      expect(
        cmdView,
        isA<TabCardCommandApproval>()
            .having((v) => v.command, 'command', 'scripts/release-check.sh --dry-run')
            .having((v) => v.approvalId, 'approvalId', 'ap1'),
      );

      // 真實後端單行 Bash 帶 description 時：summary 為完整命令、detail 為 `# <說明>`，不可誤把 `# <說明>` 當成短命令。
      final realBackendSingleLineBash = _session(
        id: 'cmd-real-1',
        approval: const Approval(
          id: 'ap-real-1',
          tool: 'Bash',
          summary: 'cargo test --manifest-path server/Cargo.toml --all-targets && scripts/release-audit.sh --strict',
          detail: '# 执行完整回归与产物审计命令',
          detailKind: 'command',
        ),
      );
      expect(
        classifyTabCardApproval(realBackendSingleLineBash, streamMounted: false, mobile: false),
        isA<TabCardCommandApproval>()
            .having(
              (v) => v.command,
              'command',
              'cargo test --manifest-path server/Cargo.toml --all-targets && scripts/release-audit.sh --strict',
            )
            .having((v) => v.reason, 'reason', '执行完整回归与产物审计命令'),
      );

      // 真實後端多行 Bash 帶 description 時：detail 為 `<多行命令>\n\n# <說明>`，提取完整多行命令與純說明。
      final realBackendMultiLineBash = _session(
        id: 'cmd-real-2',
        approval: const Approval(
          id: 'ap-real-2',
          tool: 'Bash',
          summary: 'cargo test --package core',
          detail: 'cargo test --package core\ncargo test --package auth\n\n# 验证多包测试',
          detailKind: 'command',
        ),
      );
      expect(
        classifyTabCardApproval(realBackendMultiLineBash, streamMounted: false, mobile: false),
        isA<TabCardCommandApproval>()
            .having((v) => v.command, 'command', 'cargo test --package core\ncargo test --package auth')
            .having((v) => v.reason, 'reason', '验证多包测试'),
      );

      final singleQ = _session(
        id: 'q1',
        approval: const Approval(
          id: 'ap2',
          tool: 'AskUserQuestion',
          summary: '选择部署环境',
          questions: [
            ApprovalQuestion(
              question: '要部署到哪个环境？',
              multiSelect: false,
              options: [(label: '预览环境', description: null), (label: '正式环境', description: null)],
            ),
          ],
        ),
      );
      expect(
        classifyTabCardApproval(singleQ, streamMounted: false, mobile: false),
        isA<TabCardQuestionApproval>().having((v) => v.options, 'options', ['预览环境', '正式环境']),
      );

      final multiQ = _session(
        id: 'q2',
        approval: const Approval(
          id: 'ap3',
          tool: 'AskUserQuestion',
          summary: '填写配置',
          questions: [
            ApprovalQuestion(
              question: '选择要启用的模块',
              multiSelect: true,
              options: [(label: 'A', description: null), (label: 'B', description: null)],
            ),
          ],
        ),
      );
      expect(classifyTabCardApproval(multiQ, streamMounted: true, mobile: false), isA<TabCardOpenToHandle>());
    });

    test('四種 detailKind 與 truncated／commandWarning／sandboxBypass 安全條件逐一檢查', () {
      Approval makeApproval({
        String? detailKind = 'command',
        bool truncated = false,
        String? commandWarning,
        bool sandboxBypass = false,
      }) => Approval(
        id: 'ap-check',
        tool: 'Bash',
        summary: '执行检查',
        detail: 'cargo test --lib',
        detailKind: detailKind,
        truncated: truncated,
        commandWarning: commandWarning,
        sandboxBypass: sandboxBypass,
      );

      expect(
        classifyTabCardApproval(
          _session(
            id: 'k-cmd',
            approval: makeApproval(detailKind: 'command'),
          ),
          streamMounted: false,
          mobile: false,
        ),
        isA<TabCardCommandApproval>(),
      );
      for (final kind in ['diff', 'markdown', 'text']) {
        expect(
          classifyTabCardApproval(
            _session(
              id: 'k-$kind',
              approval: makeApproval(detailKind: kind),
            ),
            streamMounted: true,
            mobile: false,
          ),
          isA<TabCardOpenToHandle>(),
          reason: 'detailKind=$kind 必須改為打开处理',
        );
      }
      expect(
        classifyTabCardApproval(
          _session(id: 'k-null', approval: makeApproval(detailKind: null)),
          streamMounted: true,
          mobile: false,
        ),
        isA<TabCardOpenToHandle>(),
      );

      expect(
        classifyTabCardApproval(
          _session(id: 'f-trunc', approval: makeApproval(truncated: true)),
          streamMounted: true,
          mobile: false,
        ),
        isA<TabCardOpenToHandle>(),
      );
      expect(
        classifyTabCardApproval(
          _session(
            id: 'f-warn',
            approval: makeApproval(commandWarning: 'command'),
          ),
          streamMounted: true,
          mobile: false,
        ),
        isA<TabCardOpenToHandle>(),
      );
      expect(
        classifyTabCardApproval(
          _session(id: 'f-bypass', approval: makeApproval(sandboxBypass: true)),
          streamMounted: true,
          mobile: false,
        ),
        isA<TabCardOpenToHandle>(),
      );
    });

    test('plainMarkdownDigest 保留程式碼識別字底線（__init__）並只掃描長回覆開頭約 2000 字', () {
      const sample = '请检查 `__init__` 与 __main__ 的初始化，以及 **核心结论**、__重点说明__ 和 __two words__。';
      final cleaned = plainMarkdownDigest(sample);
      expect(cleaned, contains('__init__'));
      expect(cleaned, contains('__main__'));
      expect(cleaned, contains('核心结论'));
      expect(cleaned, contains('重点说明'));
      expect(cleaned, contains('two words'));
      expect(cleaned, isNot(contains('**')));

      final longReply = '${'前缀说明段落。' * 320}🔥尾部标记不应被扫到';
      final digest = plainMarkdownDigest(longReply, maxChars: 120);
      expect(digest.runes.length, lessThanOrEqualTo(121));
      expect(digest, startsWith('前缀说明段落。'));
    });

    test('plainMarkdownDigest 略去互動式卡片的原始碼，其他程式碼保留', () {
      const card = 'root = Card([head])\nhead = CardHeader("方案对比")';
      expect(plainMarkdownDigest('建议选方案一。\n\n```openui\n$card\n```\n\n原因如下。'), '建议选方案一。 原因如下。');
      expect(plainMarkdownDigest('建议选方案一。\n\n~~~openui-lang\n$card\n~~~'), '建议选方案一。');
      // 還沒收尾，或只截到卡片中間。
      expect(plainMarkdownDigest('建议选方案一。\n\n```openui\n$card'), '建议选方案一。');
      expect(plainMarkdownDigest('建议选方案一。\n\n```openui\n${'$card\n' * 200}```\n\n原因如下。'), '建议选方案一。');
      expect(plainMarkdownDigest('运行：\n\n```sh\nnpm test\n```'), '运行： npm test');
      expect(plainMarkdownDigest('```openui-notes\n保留\n```'), '保留');
    });

    test('未載入紀錄時不編造最後回覆；已載入紀錄時提取最後一句使用者訊息與正式回覆開頭', () {
      final cold = _session(id: 'cold', title: '重构数据库索引', activity: const Activity(lastOutputAt: 60000));
      final coldDigest = buildTabCardDigest(
        session: cold,
        title: '重构数据库索引',
        place: 'server',
        streamMounted: false,
        mobile: false,
        now: 180000,
      );
      expect(coldDigest.lastUser, isNull);
      expect(coldDigest.lastReply, isNull);
      expect(coldDigest.footerLeft, 'Claude Code');
      expect(coldDigest.footerRight, '2分钟前');

      final items = <Item>[
        UserItem(key: 'u1', text: '旧的提问'),
        AssistantItem(key: 'a1', text: '旧的回复'),
        UserItem(key: 'u2', text: '请检查 SQLite WAL 模式下的锁竞争'),
        AssistantItem(key: 'a2', text: '先读一下连接池设定。', phase: 'commentary'),
        AssistantItem(key: 'a3', text: '**结论**：读写分离后需要将 `busy_timeout` 设为 5000ms。', phase: 'final'),
      ];
      final extracted = extractTranscriptDigest(items);
      expect(extracted.lastUser, '请检查 SQLite WAL 模式下的锁竞争');
      expect(extracted.lastReply, '结论：读写分离后需要将 busy_timeout 设为 5000ms。');
    });
  });

  group('SessionDigests 單線尾段讀取、快取鍵與關閉取消', () {
    test('一次只讀一個可視會話、lastOutputAt 未變不重讀、關閉立即清空排隊', () async {
      final fetched = <String>[];
      final gates = <String, Completer<Map<String, dynamic>>>{};
      final store = SessionDigests(
        fetcher: (space, id) {
          fetched.add(id);
          final c = gates.putIfAbsent(id, Completer<Map<String, dynamic>>.new);
          return c.future;
        },
      );
      final dummySpace = ServerSpace(
        const Server(id: 'local', name: 'local', address: 'http://127.0.0.1:3001', token: 'tok'),
      );
      addTearDown(dummySpace.dispose);

      final s1 = _session(id: 's1', activity: const Activity(lastOutputAt: 100));
      final s2 = _session(id: 's2', activity: const Activity(lastOutputAt: 200));
      final s3 = _session(id: 's3', activity: const Activity(lastOutputAt: 300));

      store.prefetchVisible([
        (session: s1, space: dummySpace),
        (session: s2, space: dummySpace),
        (session: s3, space: dummySpace),
      ]);

      // 單線佇列：只有 s1 立即發出請求，s2 與 s3 在佇列等待。
      expect(fetched, ['s1']);
      expect(store.pendingCount, 2);

      gates['s1']!.complete({
        'available': true,
        'start': 0,
        'cursor': 10,
        'size': 10,
        'more': false,
        'events': [
          {'kind': 'user', 'text': '检查部署配置'},
          {'kind': 'assistant', 'text': '已完成检查，所有参数均符合预期。'},
        ],
      });
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(store.digestOf(s1), (ask: '检查部署配置', reply: '已完成检查，所有参数均符合预期。'));
      // s1 完成後才啟動 s2；s3 尚未發出。
      expect(fetched, ['s1', 's2']);
      expect(store.pendingCount, 1);

      // 關閉總覽：尚未開始的 s3 立即取消，不會在 s2 回來後繼續發請求。
      store.cancelPending();
      expect(store.pendingCount, 0);

      gates['s2']!.complete({
        'available': true,
        'start': 0,
        'cursor': 5,
        'size': 5,
        'more': false,
        'events': [
          {'kind': 'user', 'text': '更新说明文档'},
          {'kind': 'assistant', 'text': '已同步命令参考段落。'},
        ],
      });
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(fetched, ['s1', 's2']);

      // 再次打開總覽：s1 與 s2 的 lastOutputAt 未變，直接命中快取，只讀先前取消的 s3。
      store.prefetchVisible([
        (session: s1, space: dummySpace),
        (session: s2, space: dummySpace),
        (session: s3, space: dummySpace),
      ]);
      expect(fetched, ['s1', 's2', 's3']);
    });
  });
}
