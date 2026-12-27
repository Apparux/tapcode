// 後端訊息來源標記（origin）前端呈現、落地比對與回退測試：
// 1. UserEvent / QueuedEvent 解析 origin 與前言分界，並納入 keepUnchangedFrom 指紋；
// 2. 全部 13 種 source=tapcode 種類、帶 preface（含 emoji 與 CJK 的 UTF-16 bodyStart、body 與 bodyStart 不一致／省略／越界）、
//    source=user 打出【Tap-Code 字樣、以及無 origin 舊紀錄退回文字辨識；
// 3. 暫時氣泡與 SteerWatch 落地比對優先使用 origin，不誤認 tapcode 系統訊息也不靠文字剝前言；
// 4. 統籌頁、成員會話、一般會話、唯讀過程檢視（TranscriptPeek）一致呈現，且已有 origin 時不再請求 /teams/{id}。
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/inspector.dart' show clearInspectorViews;
import 'package:tap_code/logic/steer.dart';
import 'package:tap_code/logic/team.dart' show TeamSummary;
import 'package:tap_code/logic/team_session.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/logic/turn_rail.dart' show railPrompts;
import 'package:tap_code/pages/session/turn_rail.dart' show TurnList;
import 'package:tap_code/pages/session/conversation.dart' show Conversation;
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/session/transcript_peek.dart';
import 'package:tap_code/pages/team/team_chat.dart' show TeamChatProcessView;
import 'package:tap_code/pages/team/team_lead.dart' show TeamLeadSetup;
import 'package:tap_code/pages/team/team_tap.dart' show TeamTap;
import 'package:tap_code/pages/team/team_notice.dart' show TeamNoticeCard, TeamNoticeLine, TeamPrefaceNote;
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/steer_watch.dart';
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart' show ChatColumn;
import 'package:tap_code/widgets/team_system_message.dart' show sessionSystemRailText;

import 'conversation_test.dart' show Fixed;
import 'flutter_test_config.dart' show testSans;
import 'reconnect_test.dart' show FakeApi;
import 'test_now.dart' show testNow;

int get _now => testNow;

class _OriginFakeApi extends FakeApi {
  _OriginFakeApi(this.events, {this.teamBody});

  final List<Map<String, Object?>> events;
  final Map<String, Object?>? teamBody;
  final teamCalls = <String>[];

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    if (path.endsWith('/transcript')) {
      return <String, Object?>{
        'parser': 12,
        'available': true,
        'agentSessionId': 'conv_origin',
        'start': 0,
        'cursor': 100,
        'size': 100,
        'more': false,
        'events': events,
      } as T;
    }
    if (path.startsWith('/teams/')) {
      teamCalls.add(path);
      if (teamBody != null) return teamBody as T;
      return <String, Object?>{'lastSeq': 1, 'events': const <Object?>[], 'tasks': const <Object?>[]} as T;
    }
    if (path.contains('/changes') || path.contains('/git') || path.contains('/files')) {
      return <String, Object?>{} as T;
    }
    return super.get<T>(path, wait: wait);
  }
}

class _OriginSpace extends ServerSpace {
  _OriginSpace(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final _OriginFakeApi fake;

  @override
  Api get api => fake;
}

Session _session({String id = 's_member', String? teamId = 'team_1'}) => Session(
  id: id,
  agent: 'claude',
  projectId: 'p1',
  title: teamId == null ? '普通会话' : '开发组-前端开发',
  status: 'running',
  createdAt: _now - 600000,
  teamId: teamId,
  cli: CliState(state: 'idle', since: _now - 5000),
);

Widget _host(Widget child) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, inner) => UiScale(
    touch: false,
    child: TapThemeScope(brightness: Brightness.light, child: inner!),
  ),
  home: Scaffold(body: child),
);

Future<void> _mountSession(
  WidgetTester tester, {
  required _OriginSpace space,
  required Session session,
  TeamLeadSetup? teamLead,
}) async {
  // 清單只建看得到的幾項：高一些，整段對話才都在樹上。
  tester.view.physicalSize = const Size(1280, 1400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    _host(
      SessionScreen(
        space: space,
        session: session,
        now: _now,
        waiting: 0,
        visible: true,
        onScreen: true,
        current: true,
        onMenu: () {},
        onMissing: (_) {},
        teamLead: teamLead,
      ),
    ),
  );
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// 「团队动态」只看團隊通知，並把每一則展開成卡片。
Future<void> _openNotices(WidgetTester tester) async {
  Future<void> settle() async {
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
  }

  await tester.tap(find.byKey(const ValueKey('team-chat-filter')));
  await settle();
  await tester.tap(find.text('团队通知').last);
  await settle();
  final rows = find.byType(TeamChatProcessView);
  expect(rows, findsWidgets);
  for (var i = 0; i < rows.evaluate().length; i++) {
    if (find.descendant(of: rows.at(i), matching: find.byType(TeamNoticeCard)).evaluate().isNotEmpty) continue;
    await tester.ensureVisible(rows.at(i));
    await settle();
    await tester.tap(find.descendant(of: rows.at(i), matching: find.byType(TeamTap)).first);
    await settle();
  }
}

Future<void> _unmount(WidgetTester tester, _OriginSpace space) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 12));
  space.dispose();
}

/// 把視窗壓矮，讓內容超過一頁：不滿一頁時不顯示對話縮影（每一輪都看得到，不必導覽）。
Future<void> _shorten(WidgetTester tester, {double share = 0.4}) async {
  tester.view.physicalSize = Size(tester.view.physicalSize.width, tester.view.physicalSize.height * share);
  addTearDown(tester.view.resetPhysicalSize);
  await tester.pump();
  await tester.pump();
}

void main() {
  tearDown(() {
    clearInspectorViews();
  });

  group('TranscriptEvent 與 MessageOrigin 解析與指紋', () {
    test('user 與 queued 事件正確解析 origin 與 preface 欄位並保留至 UserItem 與 RailPrompt', () {
      final userEv = TranscriptEvent.fromJson({
        'kind': 'user',
        'uuid': 'u1',
        'at': 1000,
        'text': '【Tap-Code 团队规则】规则\n\n以下是本次的消息：\n[团队任务 T01] 实现登录',
        'origin': {
          'source': 'tapcode',
          'kind': 'dispatch',
          'dispatchKind': 'assign',
          'preface': {
            'kinds': ['rules', 'role'],
            'bodyStart': 24,
            'body': '[团队任务 T01] 实现登录',
          },
        },
      }) as UserEvent;
      final queuedEv = TranscriptEvent.fromJson({
        'kind': 'queued',
        'uuid': 'q1',
        'at': 2000,
        'text': '【Tap-Code 团队通知】补充说明',
        'origin': {'source': 'user'},
      }) as QueuedEvent;

      expect(userEv.origin?.isTapCode, isTrue);
      expect(userEv.origin?.kind, 'dispatch');
      expect(userEv.origin?.dispatchKind, 'assign');
      expect(userEv.origin?.preface?.kinds, ['rules', 'role']);
      expect(userEv.origin?.preface?.bodyStart, 24);
      expect(userEv.origin?.preface?.body, '[团队任务 T01] 实现登录');

      expect(queuedEv.origin?.isUser, isTrue);
      expect(queuedEv.origin?.kind, isNull);
      expect(queuedEv.origin?.preface, isNull);

      final timeline = buildTimeline([userEv, queuedEv]);
      final items = timeline.items.whereType<UserItem>().toList();
      expect(items, hasLength(2));
      expect(items[0].origin, userEv.origin);
      expect(items[1].origin, queuedEv.origin);

      final prompts = railPrompts(timeline.items);
      expect(prompts, hasLength(1));
      expect(prompts.single.origin, userEv.origin);
      expect(prompts.single.inserts.single.origin, queuedEv.origin);
    });

    test('keepUnchangedFrom 在 UserItem.origin 改變時不會誤沿用舊物件', () {
      final before = UserItem(key: 'u1', text: '【Tap-Code 团队通知】请解释', at: 1000);
      final after = UserItem(
        key: 'u1',
        text: '【Tap-Code 团队通知】请解释',
        at: 1000,
        origin: const MessageOrigin(source: 'user'),
      );
      final first = keepUnchangedFrom(null, [before]);
      final second = keepUnchangedFrom(first, [after]);
      expect(identical(second.items.single, after), isTrue);
      expect((second.items.single as UserItem).origin?.isUser, isTrue);
    });

    test('格式不對的 origin JSON 不崩潰；preface 不合法時整筆 origin 視為無效並退回 null', () {
      UserEvent parseWith(Object? rawOrigin) =>
          TranscriptEvent.fromJson({'kind': 'user', 'uuid': 'u', 'at': 1000, 'text': 'hi', 'origin': rawOrigin})
              as UserEvent;

      for (final invalid in [
        null,
        'user',
        42,
        [1, 2],
        {'source': 'USER'},
        {'source': 'unknown'},
        {'source': 'user', 'preface': 'x'},
        {
          'source': 'user',
          'preface': {
            'kinds': ['briefing'],
          },
        },
        {
          'source': 'tapcode',
          'kind': 'dispatch',
          'preface': {
            'kinds': ['rules'],
            'body': 123,
          },
        },
      ]) {
        expect(parseWith(invalid).origin, isNull, reason: '$invalid');
      }

      final badKind = parseWith({'source': 'tapcode', 'kind': 5}).origin!;
      expect(badKind.isTapCode, isTrue);
      expect(badKind.kind, isNull);

      final badKindsType = parseWith({
        'source': 'user',
        'preface': {'kinds': 'briefing', 'body': 'x'},
      }).origin!;
      expect(badKindsType.preface?.kinds, isEmpty);
      expect(badKindsType.preface?.body, 'x');

      final mixedKindsAndBadStart = parseWith({
        'source': 'user',
        'preface': {
          'kinds': ['briefing', 3],
          'bodyStart': '30',
          'body': 'x',
        },
      }).origin!;
      expect(mixedKindsAndBadStart.preface?.kinds, ['briefing']);
      expect(mixedKindsAndBadStart.preface?.bodyStart, isNull);

      final negativeStart = parseWith({
        'source': 'user',
        'preface': {
          'kinds': ['briefing'],
          'bodyStart': -5,
          'body': 'x',
        },
      }).origin!;
      expect(negativeStart.preface?.bodyStart, isNull);

      final floatStart = parseWith({
        'source': 'user',
        'preface': {
          'kinds': ['briefing'],
          'bodyStart': 3.7,
          'body': 'x',
        },
      }).origin!;
      expect(floatStart.preface?.bodyStart, isNull);
    });
  });

  group('leaderPrompt 依 origin 解析', () {
    test('source=user 無 preface 時即使開頭為【Tap-Code 或交接包亦為純使用者訊息', () {
      for (final sample in [
        '$teamNoticeHead成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n1. 测试',
        '$teamVerifyHead后端测试 · 通过 · 用时 4 分钟',
        '$teamRoleUpdatedHead\n新角色说明\n\n$teamMemberLine',
        '$teamHandoffHead团队：核心组 | 方向：去程（休假交接） | 分段：1/2]',
      ]) {
        final parsed = leaderPrompt(
          sample,
          origin: const MessageOrigin(source: 'user'),
          allowMemberLine: true,
          strictSystem: true,
        );
        expect(parsed.kind, LeaderPromptKind.plain, reason: sample);
        expect(parsed.body, sample);
      }
    });

    test('source=tapcode 覆蓋全部系統種類，即使正文被改寫不含【Tap-Code 開頭仍依 kind 判定', () {
      final standalone = <String, String>{
        'briefing': '团队说明',
        'role': '角色说明',
        'role_update': '角色说明已更新',
        'rules': '团队规则',
        'rules_update': '团队规则已更新',
        'resource': '资源提醒',
        'continued': '附加内容（续）',
        'private_review': '私人工作评价',
      };
      for (final entry in standalone.entries) {
        final parsed = leaderPrompt(
          '被 CLI 包装或改写后的正文（无固定开头）',
          origin: MessageOrigin(source: 'tapcode', kind: entry.key),
          allowMemberLine: true,
          strictSystem: true,
        );
        expect(parsed.kind, LeaderPromptKind.preface, reason: entry.key);
        expect(parsed.standaloneTitle, entry.value, reason: entry.key);
      }

      final notice = leaderPrompt(
        '无固定开头的团队通知内容',
        origin: const MessageOrigin(source: 'tapcode', kind: 'notice'),
      );
      expect(notice.kind, LeaderPromptKind.notice);
      expect(notice.standaloneTitle, '团队通知');

      final watchdog = leaderPrompt(
        '无固定开头的看守提醒',
        origin: const MessageOrigin(source: 'tapcode', kind: 'watchdog'),
      );
      expect(watchdog.kind, LeaderPromptKind.notice);
      expect(watchdog.standaloneTitle, '团队看守');

      final verify = leaderPrompt(
        '无固定开头的验证摘要',
        origin: const MessageOrigin(source: 'tapcode', kind: 'verify'),
      );
      expect(verify.kind, LeaderPromptKind.notice);
      expect(verify.standaloneTitle, '验证结果');
      expect(verify.verify, isNotNull);

      final handoff = leaderPrompt(
        '$teamHandoffHead团队：开发组 | 方向：去程（休假交接） | 分段：1/2]\n交接说明正文',
        origin: const MessageOrigin(source: 'tapcode', kind: 'handoff'),
      );
      expect(handoff.kind, LeaderPromptKind.handoff);
      expect(handoff.standaloneTitle, '团队交接包');
      expect(handoff.label, '团队交接包（1/2）');

      // 後端同樣標成 handoff 的交接說明草稿提示不以「[团队交接包 | 」開頭，照一般訊息顯示（非交接包卡片）。
      const draftPrompt = '请为接任统筹撰写交接说明。请按以下四项组织内容……';
      final handoffDraft = leaderPrompt(
        draftPrompt,
        origin: const MessageOrigin(source: 'tapcode', kind: 'handoff'),
      );
      expect(handoffDraft.kind, LeaderPromptKind.plain);
      expect(handoffDraft.body, draftPrompt);

      final plainDispatch = leaderPrompt(
        '[团队任务 T02] 补齐测试',
        origin: const MessageOrigin(source: 'tapcode', kind: 'dispatch', dispatchKind: 'assign'),
      );
      expect(plainDispatch.kind, LeaderPromptKind.plain);
      expect(plainDispatch.body, '[团队任务 T02] 补齐测试');
    });

    test('未知或缺少 kind 時退回文字辨識；帶 preface 時保留正文，空正文無圖派工不畫空白泡泡', () {
      const noticeText =
          '$teamNoticeHead成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n'
          '1. 「后端开发」完成了 T01 的一轮工作\n'
          '2. 「测试」完成了 T02 的一轮工作';
      for (final unknownOrigin in [
        const MessageOrigin(source: 'tapcode', kind: 'future_kind'),
        const MessageOrigin(source: 'tapcode'),
      ]) {
        final parsed = leaderPrompt(noticeText, origin: unknownOrigin);
        expect(parsed.kind, LeaderPromptKind.notice);
        expect(parsed.standaloneTitle, '团队通知');
        expect(parsed.label, '团队通知 · 2 条成员进展');
        expect(leaderTabOf(parsed), LeaderTab.team);
      }

      // 未知 kind 且無法由文字辨識成特定卡片時，仍為系統說明卡。
      final plainUnknown = leaderPrompt(
        '未知未来系统提示正文',
        origin: const MessageOrigin(source: 'tapcode', kind: 'future_kind'),
      );
      expect(plainUnknown.kind, LeaderPromptKind.preface);
      expect(plainUnknown.standaloneTitle, '附带说明');

      // 未知 kind 帶 preface（即使原文無分隔行）：保留正文為 withPreface，不把正文藏進卡片。
      const prefHead = '$teamBriefingHead团队背景\n$teamRoleHead负责前端\n';
      const bodyText = '真正的正文';
      final unknownWithPreface = leaderPrompt(
        '$prefHead$bodyText',
        origin: MessageOrigin(
          source: 'tapcode',
          kind: 'future_kind',
          preface: MessagePreface(kinds: const ['briefing', 'role'], bodyStart: prefHead.length, body: bodyText),
        ),
      );
      expect(unknownWithPreface.kind, LeaderPromptKind.withPreface);
      expect(unknownWithPreface.body, bodyText);
      expect(unknownWithPreface.label, '附带团队说明与角色说明');
      expect(leaderTabOf(unknownWithPreface), LeaderTab.chat);

      // 帶前言、正文為空且無圖片的派工：不畫空白泡泡，退成說明卡；有圖片時才畫 withPreface。
      const emptyDispatchText = '$teamRulesHead\n- 不要推送\n\n$teamMemberLine';
      final emptyNoImg = leaderPrompt(
        emptyDispatchText,
        origin: MessageOrigin(
          source: 'tapcode',
          kind: 'dispatch',
          dispatchKind: 'assign',
          preface: MessagePreface(kinds: const ['rules'], bodyStart: emptyDispatchText.length, body: ''),
        ),
      );
      expect(emptyNoImg.kind, LeaderPromptKind.preface);
      expect(emptyNoImg.standaloneTitle, '团队规则');

      final emptyWithImg = leaderPrompt(
        emptyDispatchText,
        hasImages: true,
        origin: MessageOrigin(
          source: 'tapcode',
          kind: 'dispatch',
          dispatchKind: 'assign',
          preface: MessagePreface(kinds: const ['rules'], bodyStart: emptyDispatchText.length, body: ''),
        ),
      );
      expect(emptyWithImg.kind, LeaderPromptKind.withPreface);
      expect(emptyWithImg.body, '');
    });

    test('後端實際合併送法：notice 帶 role_update 前言、verify 帶 briefing 前言與文字辨識一致', () {
      const rolePref = '$teamRoleUpdatedHead\n负责前端开发\n\n';
      const noticeBody =
          '$teamNoticeHead成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n'
          '1. 「后端开发」完成了 T01 的一轮工作\n'
          '2. 「测试」完成了 T02 的一轮工作';
      final noticeWithRole = leaderPrompt(
        '$rolePref$noticeBody',
        origin: MessageOrigin(
          source: 'tapcode',
          kind: 'notice',
          preface: MessagePreface(kinds: const ['role_update'], bodyStart: rolePref.length, body: noticeBody),
        ),
      );
      expect(noticeWithRole.kind, LeaderPromptKind.notice);
      expect(noticeWithRole.standaloneTitle, '团队通知');
      expect(noticeWithRole.label, '团队通知 · 2 条成员进展 · 附带角色说明更新');
      expect(leaderTabOf(noticeWithRole), LeaderTab.team);

      const briefPref = '$teamBriefingHead你是团队「开发组」的统筹。\n\n$teamUserLine\n';
      const verifyBody = '$teamVerifyHead后端测试 · 失败 · 用时 4 分钟\n\n```text\nerror\n```';
      final verifyWithBrief = leaderPrompt(
        '$briefPref$verifyBody',
        origin: MessageOrigin(
          source: 'tapcode',
          kind: 'verify',
          preface: MessagePreface(kinds: const ['briefing'], bodyStart: briefPref.length, body: verifyBody),
        ),
      );
      expect(verifyWithBrief.kind, LeaderPromptKind.notice);
      expect(verifyWithBrief.standaloneTitle, '验证结果');
      expect(verifyWithBrief.label, '验证结果 · 后端测试 · 失败');
      expect(leaderTabOf(verifyWithBrief), LeaderTab.team);
    });

    test('bodyStart 含 emoji（UTF-16 代理對）與 CJK 正確截取前言；body 與 bodyStart 不一致或省略時一律以 body 為準', () {
      const pref = '【Tap-Code 团队说明】🚀开发组👨‍👩‍👧‍👦中文说明\n\n以下是用户的消息：\n';
      const actualBody = '请修复登录页 🔥 与深色主题';
      const full = '$pref$actualBody';
      // Dart String.length 即為 UTF-16 碼元數，對應後端 Rust 的 encode_utf16().count()。
      final bodyStart = pref.length;
      expect(bodyStart, greaterThan(pref.runes.length)); // 確認確實含多碼元代理對

      final exact = leaderPrompt(
        full,
        origin: MessageOrigin(
          source: 'user',
          preface: MessagePreface(kinds: const ['briefing'], bodyStart: bodyStart, body: actualBody),
        ),
      );
      expect(exact.kind, LeaderPromptKind.withPreface);
      expect(exact.body, actualBody);
      expect(exact.preface, pref.trimRight());
      expect(exact.label, '附带团队说明');

      // body 與 text.substring(bodyStart) 不一致（例如圖片路徑已被剝除或空白變動）：正文一律以 body 為準，前言仍按 bodyStart 截取。
      final mismatched = leaderPrompt(
        full,
        origin: MessageOrigin(
          source: 'user',
          preface: MessagePreface(kinds: const ['rules', 'role'], bodyStart: bodyStart, body: '剥除图片后的实际正文'),
        ),
      );
      expect(mismatched.kind, LeaderPromptKind.withPreface);
      expect(mismatched.body, '剥除图片后的实际正文');
      expect(mismatched.preface, pref.trimRight());
      expect(mismatched.label, '附带团队规则与角色说明');

      // bodyStart 省略、越界或落在 UTF-16 代理對中間：不拋錯，正文仍以 body 為準，前言安全退回原文。
      final rocketIndex = pref.indexOf('🚀');
      for (final badStart in [null, full.length + 50, rocketIndex + 1]) {
        final fallback = leaderPrompt(
          full,
          origin: MessageOrigin(
            source: 'user',
            preface: MessagePreface(kinds: const ['role_update'], bodyStart: badStart, body: actualBody),
          ),
        );
        expect(fallback.kind, LeaderPromptKind.withPreface);
        expect(fallback.body, actualBody);
        expect(fallback.preface, full);
        expect(fallback.label, '附带角色说明更新');
      }
    });

    test('沒有 origin 時退回既有文字辨識（行為不變）', () {
      const legacy = '$teamRulesHead\n- 不要推送\n\n$teamMemberLine\n[团队任务 T10] 旧记录派工';
      final parsed = leaderPrompt(legacy, allowMemberLine: true, strictSystem: true);
      expect(parsed.kind, LeaderPromptKind.withPreface);
      expect(parsed.body, '[团队任务 T10] 旧记录派工');
      expect(parsed.label, '附带团队规则');
    });
  });

  group('暫時氣泡與 SteerWatch 優先使用 origin 比對落地', () {
    test('landedItem 略過 source=tapcode，直接以 origin.preface.body 比對 source=user（含無分隔行與純圖片）', () {
      final watch = SteerWatch();
      final sentId = watch.addSent('请修登录页', const []);
      expect(watch.hasSent(sentId), isTrue);

      // 1) 同文但為 tapcode 自動送出（含派工或系統通知）：不得誤認領使用者的待落地氣泡。
      watch.items([
        UserItem(
          key: 'u_tap',
          text: '请修登录页',
          at: 1000,
          origin: const MessageOrigin(source: 'tapcode', kind: 'dispatch', dispatchKind: 'assign'),
        ),
      ]);
      expect(watch.hasSent(sentId), isTrue);

      // 2) source=user 帶 preface，即使全文被 CLI 改寫不含「以下是用户的消息：」分隔行，仍直接以 preface.body 落地。
      watch.items([
        UserItem(
          key: 'u_tap',
          text: '请修登录页',
          at: 1000,
          origin: const MessageOrigin(source: 'tapcode', kind: 'dispatch', dispatchKind: 'assign'),
        ),
        UserItem(
          key: 'u_user',
          text: '<pasted>改写过的前言</pasted> 请修登录页',
          at: 2000,
          origin: const MessageOrigin(
            source: 'user',
            preface: MessagePreface(kinds: ['briefing'], body: '请修登录页'),
          ),
        ),
      ]);
      expect(watch.steers, isEmpty);

      // 3) 純圖片加前言（body 為空字串、images == 1）直接匹配落地。
      watch.addSent('@.tap-code/uploads/demo-a1b2c3d4.png', const []);
      watch.items([
        UserItem(
          key: 'u_img',
          text: '改写前言',
          images: 1,
          at: 3000,
          origin: const MessageOrigin(
            source: 'user',
            preface: MessagePreface(kinds: ['briefing'], body: ''),
          ),
        ),
      ]);
      expect(watch.steers, isEmpty);

      // 4) stripLeaderPreface / isLeaderSystemOnly / matchesSentText 依 origin 判斷。
      const userOrigin = MessageOrigin(source: 'user');
      const noticeOrigin = MessageOrigin(source: 'tapcode', kind: 'notice');
      expect(isLeaderSystemOnly('$teamNoticeHead测试', origin: userOrigin), isFalse);
      expect(isLeaderSystemOnly('普通文字', origin: noticeOrigin), isTrue);
      expect(matchesSentText('$teamNoticeHead测试', '$teamNoticeHead测试', origin: userOrigin), isTrue);
      expect(matchesSentText('$teamNoticeHead测试', '$teamNoticeHead测试', origin: noticeOrigin), isFalse);
      watch.dispose();
    });
  });

  group('會話頁、統籌頁與唯讀過程檢視呈現', () {
    testWidgets('成員會話：全部依 origin 呈現（系統卡、帶前言派工、使用者自打【Tap-Code），且不請求 /teams/{id}', (tester) async {
      const dispatchPref = '【Tap-Code 团队规则】不推送\n\n【Tap-Code 角色说明】前端 🚀\n\n以下是本次的消息：\n';
      const dispatchBody = '[团队任务 T01] 接入消息来源';
      const sameText = '$teamVerifyHead后端测试 · 通过 · 用时 4 分钟';

      final events = <Map<String, Object?>>[
        // 1. 整則系統訊息（無【Tap-Code 開頭，純靠 origin.kind 識別）
        {
          'kind': 'user',
          'uuid': 'u1',
          'at': _now - 60000,
          'text': '改写后的角色说明更新内容',
          'origin': {'source': 'tapcode', 'kind': 'role_update'},
        },
        {'kind': 'assistant', 'uuid': 'a1', 'at': _now - 59000, 'text': '收到角色说明更新。'},
        // 2. 帶前言派工（含 emoji UTF-16 bodyStart）
        {
          'kind': 'user',
          'uuid': 'u2',
          'at': _now - 50000,
          'text': '$dispatchPref$dispatchBody',
          'origin': {
            'source': 'tapcode',
            'kind': 'dispatch',
            'dispatchKind': 'assign',
            'preface': {
              'kinds': ['rules', 'role'],
              'bodyStart': dispatchPref.length,
              'body': dispatchBody,
            },
          },
        },
        {'kind': 'assistant', 'uuid': 'a2', 'at': _now - 49000, 'text': '开始处理 T01。'},
        // 3. 系統驗證結果與使用者自打完全相同文字：檢驗不混淆卡片與氣泡，且輪次導覽快取不碰撞。
        {
          'kind': 'user',
          'uuid': 'u3',
          'at': _now - 40000,
          'text': sameText,
          'origin': {'source': 'tapcode', 'kind': 'verify'},
        },
        {'kind': 'assistant', 'uuid': 'a3', 'at': _now - 39000, 'text': '收到验证结果。'},
        {
          'kind': 'user',
          'uuid': 'u4',
          'at': _now - 30000,
          'text': sameText,
          'origin': {'source': 'user'},
        },
        {'kind': 'assistant', 'uuid': 'a4', 'at': _now - 29000, 'text': '这是你问的那一行验证输出。'},
        // 4. 私人工作評價與資源提醒
        {
          'kind': 'user',
          'uuid': 'u5',
          'at': _now - 20000,
          'text': '内存超限已处理',
          'origin': {'source': 'tapcode', 'kind': 'resource'},
        },
        {'kind': 'assistant', 'uuid': 'a5', 'at': _now - 19000, 'text': '后续放到编译机。'},
      ];

      final api = _OriginFakeApi(events);
      final space = _OriginSpace(api);
      space.teams = [
        TeamSummary.fromJson({'id': 'team_1', 'name': '开发组', 'projectId': 'p1', 'lastSeq': 10}),
      ];
      await _mountSession(tester, space: space, session: _session());

      // 所有候選訊息都已有 origin：完全不請求團隊時間線。
      expect(api.teamCalls, isEmpty);

      // 3 張系統卡片：角色说明已更新、验证结果、资源提醒。
      final cards = tester.widgetList<TeamNoticeCard>(find.byType(TeamNoticeCard)).toList();
      expect(cards.map((c) => c.title).toSet(), {'角色说明已更新', '验证结果', '资源提醒'});
      expect(cards.every((c) => c.source == '团队发送'), isTrue);

      // 帶前言派工：顯示派工正文氣泡 + 折疊前言「附带团队规则与角色说明」。
      expect(find.textContaining(dispatchBody, findRichText: true), findsOneWidget);
      final note = tester.widget<TeamPrefaceNote>(find.byType(TeamPrefaceNote));
      expect(note.label, '附带团队规则与角色说明');
      expect(note.source, '团队发送');

      // 使用者自打的 sameText 原樣顯示為氣泡，不被收合，且輪次導覽第 3 輪與第 4 輪各自正確顯示（無快取碰撞）。
      expect(find.textContaining(sameText, findRichText: true), findsOneWidget);
      await _shorten(tester);
      expect(find.semantics.byLabel(RegExp('^第 1 轮：角色说明已更新')), findsOne);
      expect(find.semantics.byLabel(RegExp('^第 2 轮：\\[团队任务 T01\\] 接入消息来源')), findsOne);
      expect(find.semantics.byLabel(RegExp('^第 3 轮：验证结果 · 后端测试 · 通过')), findsOne);
      expect(find.semantics.byLabel(RegExp('^第 4 轮：${RegExp.escape(sameText)}')), findsOne);
      expect(find.semantics.byLabel(RegExp('^第 5 轮：资源提醒')), findsOne);

      await _unmount(tester, space);
    });

    testWidgets('一般會話與唯讀過程檢視（TranscriptPeek）套用同一套 origin 呈現規則', (tester) async {
      final rawEvents = <Map<String, Object?>>[
        {
          'kind': 'user',
          'uuid': 'r1',
          'at': _now - 30000,
          'text': '系统资源提示原文',
          'origin': {'source': 'tapcode', 'kind': 'resource'},
        },
        {'kind': 'assistant', 'uuid': 'ra1', 'at': _now - 29000, 'text': '知道了。'},
        {
          'kind': 'user',
          'uuid': 'r2',
          'at': _now - 20000,
          'text': '$teamNoticeHead这是用户自己输入的文字',
          'origin': {'source': 'user'},
        },
        {'kind': 'assistant', 'uuid': 'ra2', 'at': _now - 19000, 'text': '收到你的消息。'},
      ];

      // 1) 一般會話（teamId == null）
      final space = _OriginSpace(_OriginFakeApi(rawEvents));
      await _mountSession(
        tester,
        space: space,
        session: _session(id: 's_plain', teamId: null),
      );
      expect(tester.widget<TeamNoticeCard>(find.byType(TeamNoticeCard)).title, '资源提醒');
      expect(find.textContaining('$teamNoticeHead这是用户自己输入的文字', findRichText: true), findsOneWidget);
      await _unmount(tester, space);

      // 2) 唯讀過程檢視（TranscriptPeek）
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      final feed = Fixed([for (final e in rawEvents) TranscriptEvent.fromJson(e)!]);
      await tester.pumpWidget(
        _host(
          ChatColumn(
            width: 760,
            child: TranscriptPeek(
              feed: feed,
              cli: 'claude',
              running: false,
              onMissing: (_) {},
              onSubagent: null,
              onPreview: (_, _, _) {},
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(tester.widget<TeamNoticeCard>(find.byType(TeamNoticeCard)).title, '资源提醒');
      expect(find.textContaining('$teamNoticeHead这是用户自己输入的文字', findRichText: true), findsOneWidget);
      await _shorten(tester, share: 0.2);
      expect(find.semantics.byLabel(RegExp('^第 1 轮：资源提醒')), findsOne);
      expect(find.semantics.byLabel(RegExp('^第 2 轮：${RegExp.escape(teamNoticeHead)}这是用户自己输入的文字')), findsOne);
    });

    testWidgets('統籌頁依 origin 分頁與呈現：使用者自打【Tap-Code 與交接包是「对话」的訊息，tapcode 通知是「团队动态」的卡片、「对话」裡一行小字', (tester) async {
      const pref = '【Tap-Code 团队说明】开发组 🚀\n\n以下是用户的消息：\n';
      const userBody = '先整理本周需求';
      final teamJson = <String, Object?>{
        'id': 'team_1',
        'name': '开发组',
        'projectId': 'p1',
        'leaderSessionId': 's_lead',
        'lastSeq': 1,
        'members': [
          {'sessionId': 's_lead', 'role': 'leader', 'name': '统筹', 'agent': 'claude', 'state': 'idle', 'sortOrder': 0},
          {'sessionId': 's_fe', 'role': 'member', 'name': '前端开发', 'agent': 'claude', 'state': 'idle', 'sortOrder': 1},
        ],
      };
      final events = <Map<String, Object?>>[
        // 1. 使用者帶前言發給統籌 -> 「对话」
        {
          'kind': 'user',
          'uuid': 'l1',
          'at': _now - 40000,
          'text': '$pref$userBody',
          'origin': {
            'source': 'user',
            'preface': {
              'kinds': ['briefing'],
              'bodyStart': pref.length,
              'body': userBody,
            },
          },
        },
        {'kind': 'assistant', 'uuid': 'la1', 'at': _now - 39000, 'text': '好的，开始整理需求。'},
        // 2. Tap-Code 團隊通知（即使文字無【Tap-Code 開頭）-> 「团队动态」
        {
          'kind': 'user',
          'uuid': 'l2',
          'at': _now - 30000,
          'text': '前端开发完成了 T01 的一轮工作',
          'origin': {'source': 'tapcode', 'kind': 'notice'},
        },
        {'kind': 'assistant', 'uuid': 'la2', 'at': _now - 29000, 'text': '已收到前端进度。'},
        // 3. 使用者自己輸入以【Tap-Code 團隊通知】開頭的提問（時間線無 user_msg）-> 「对话」純使用者氣泡
        {
          'kind': 'user',
          'uuid': 'l3',
          'at': _now - 20000,
          'text': '$teamNoticeHead请解释这条格式',
          'origin': {'source': 'user'},
        },
        {'kind': 'assistant', 'uuid': 'la3', 'at': _now - 19000, 'text': '这是团队通知格式说明。'},
        // 4. 統籌交接包（origin.kind=handoff）-> 「对话」交接包卡片
        {
          'kind': 'user',
          'uuid': 'l4',
          'at': _now - 10000,
          'text': '$teamHandoffHead团队：开发组 | 方向：去程（休假交接） | 分段：1/1]\n交接正文',
          'origin': {'source': 'tapcode', 'kind': 'handoff'},
        },
        {'kind': 'assistant', 'uuid': 'la4', 'at': _now - 9000, 'text': '已收到交接包。'},
      ];

      final api = _OriginFakeApi(
        events,
        teamBody: {'team': teamJson, 'lastSeq': 1, 'events': const <Object?>[], 'tasks': const <Object?>[]},
      );
      final space = _OriginSpace(api);
      space.teams = [TeamSummary.fromJson(teamJson)];
      await _mountSession(
        tester,
        space: space,
        session: _session(id: 's_lead', teamId: 'team_1'),
        teamLead: TeamLeadSetup(teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {}),
      );

      // 預設在「对话」分頁：看得到使用者帶前言、使用者自打【Tap-Code、交接包卡片，以及統籌對通知的處理回覆；
      // 通知本身只寫一行小字。
      expect(find.textContaining(userBody, findRichText: true), findsOneWidget);
      expect(find.textContaining('$teamNoticeHead请解释这条格式', findRichText: true), findsOneWidget);
      expect(find.textContaining('已收到交接包', findRichText: true), findsOneWidget);
      expect(find.textContaining('已收到前端进度', findRichText: true), findsOneWidget);
      expect(find.byType(TeamNoticeLine), findsOneWidget);
      expect(tester.widget<TeamPrefaceNote>(find.byType(TeamPrefaceNote)).label, '附带团队说明');
      expect(tester.widget<TeamNoticeCard>(find.byType(TeamNoticeCard)).title, '团队交接包');

      // 切到「团队动态」只看團隊通知：只有「团队通知」卡片，沒有統籌的回覆。
      await tester.tap(find.text('团队动态'));
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      await _openNotices(tester);
      expect(find.textContaining('已收到前端进度', findRichText: true), findsNothing);
      expect(tester.widgetList<TeamNoticeCard>(find.byType(TeamNoticeCard)).any((c) => c.title == '团队通知'), isTrue);

      await _unmount(tester, space);
    });

    testWidgets('沒有 origin 的輪次導覽插入列維持原文（與 main 一致且不呼叫 promptText），有 origin 時才改寫', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      const legacyInsert = '$teamNoticeHead成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n1. 「前端开发」完成了 T01 的一轮工作';
      const originInsert =
          '$teamNoticeHead成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n'
          '1. 「后端开发」完成了 T02 的一轮工作\n'
          '2. 「测试」完成了 T03 的一轮工作';
      final promptCalls = <(String, MessageOrigin?)>[];

      final feed = Fixed([
        TranscriptEvent.fromJson({'kind': 'user', 'uuid': 'u1', 'at': _now - 40000, 'text': '第一轮问题'})!,
        TranscriptEvent.fromJson({'kind': 'queued', 'uuid': 'q1', 'at': _now - 39000, 'text': legacyInsert})!,
        TranscriptEvent.fromJson({'kind': 'assistant', 'uuid': 'a1', 'at': _now - 38000, 'text': '第一轮回复。'})!,
        TranscriptEvent.fromJson({'kind': 'user', 'uuid': 'u2', 'at': _now - 20000, 'text': '第二轮问题'})!,
        TranscriptEvent.fromJson({
          'kind': 'queued',
          'uuid': 'q2',
          'at': _now - 19000,
          'text': originInsert,
          'origin': {'source': 'tapcode', 'kind': 'notice'},
        })!,
        TranscriptEvent.fromJson({'kind': 'assistant', 'uuid': 'a2', 'at': _now - 18000, 'text': '第二轮回复。'})!,
      ]);

      await tester.pumpWidget(
        _host(
          ChatColumn(
            width: 760,
            child: Conversation(
              feed: feed,
              agent: 'claude',
              live: false,
              running: false,
              onMissing: (_) {},
              promptText: (text, at, {origin}) {
                promptCalls.add((text, origin));
                return sessionSystemRailText(text, origin: origin);
              },
              reply: (text, _) => Text(text),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      // 沒有 origin 的插入列（legacyInsert）完全不經 promptText 改寫；有 origin 的插入列（originInsert）才經 promptText。
      expect(promptCalls.any((c) => c.$1 == legacyInsert), isFalse);
      expect(promptCalls.any((c) => c.$1 == originInsert && c.$2?.kind == 'notice'), isTrue);

      await _shorten(tester);
      // 打開縮影旁的提問清單、滑到第 1 輪：詳情裡的插入列顯示原文而非「团队通知 · 1 条成员进展」。
      expect(find.semantics.byLabel(RegExp('^第 1 轮：第一轮问题')), findsOne);
      expect(find.semantics.byLabel(RegExp('^第 2 轮：第二轮问题')), findsOne);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      final open = tester.getCenter(find.bySemanticsLabel('提问清单'));
      await mouse.moveTo(open);
      await mouse.down(open);
      await mouse.up();
      await tester.pump(const Duration(milliseconds: 300));
      Finder row(String text) => find.descendant(of: find.byType(TurnList), matching: find.text(text));
      await mouse.moveTo(tester.getCenter(row('第一轮问题')));
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        find.text('【Tap-Code 团队通知】成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）： 1. 「前端开发」完成了 T01 的一轮工作'),
        findsAtLeastNWidgets(1),
      );
      expect(find.text('团队通知 · 1 条成员进展'), findsNothing);

      // 移到第 2 輪：帶 origin 的插入列改寫成「团队通知 · 2 条成员进展」。
      await mouse.moveTo(tester.getCenter(row('第二轮问题')));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining('团队通知 · 2 条成员进展', findRichText: true), findsAtLeastNWidgets(1));

      await mouse.moveTo(Offset.zero);
      await tester.pump(const Duration(milliseconds: 300));
    });

    testWidgets('統籌頁分頁覆蓋 dispatch 是「团队动态」的卡片（「对话」寫「任务派工」）、中途插入 user 的那一輪在「对话」、交接草稿提示照一般訊息顯示', (tester) async {
      const draftPrompt = '请为接任统筹撰写交接说明。请按以下四项组织内容……';
      final teamJson = <String, Object?>{
        'id': 'team_1',
        'name': '开发组',
        'projectId': 'p1',
        'leaderSessionId': 's_lead',
        'lastSeq': 1,
        'members': [
          {'sessionId': 's_lead', 'role': 'leader', 'name': '统筹', 'agent': 'claude', 'state': 'idle', 'sortOrder': 0},
          {'sessionId': 's_fe', 'role': 'member', 'name': '前端开发', 'agent': 'claude', 'state': 'idle', 'sortOrder': 1},
        ],
      };
      final events = <Map<String, Object?>>[
        // 1. 統籌頁出現 dispatch 來源 -> 歸「团队动态」
        {
          'kind': 'user',
          'uuid': 'd1',
          'at': _now - 40000,
          'text': '[团队任务 T99] 内部测试派工',
          'origin': {'source': 'tapcode', 'kind': 'dispatch', 'dispatchKind': 'assign'},
        },
        {'kind': 'assistant', 'uuid': 'da1', 'at': _now - 39000, 'text': '已收到内部测试派工。'},
        // 2. 系統通知開輪、但中途插入一則 source=user 的 QueuedEvent -> 整輪歸「对话」
        {
          'kind': 'user',
          'uuid': 'n1',
          'at': _now - 30000,
          'text': '前端开发完成了 T01 的一轮工作',
          'origin': {'source': 'tapcode', 'kind': 'notice'},
        },
        {
          'kind': 'queued',
          'uuid': 'nq1',
          'at': _now - 29500,
          'text': '中途补充：先合并这一项',
          'origin': {'source': 'user'},
        },
        {'kind': 'assistant', 'uuid': 'na1', 'at': _now - 29000, 'text': '收到你的中途补充，优先合并。'},
        // 3. 交接說明草稿提示（origin.kind=handoff 但不以 [团队交接包 | 開頭）-> 歸「对话」且照一般訊息顯示
        {
          'kind': 'user',
          'uuid': 'h1',
          'at': _now - 10000,
          'text': draftPrompt,
          'origin': {'source': 'tapcode', 'kind': 'handoff'},
        },
        {'kind': 'assistant', 'uuid': 'ha1', 'at': _now - 9000, 'text': '以下是本次交接说明草稿。'},
      ];

      final api = _OriginFakeApi(
        events,
        teamBody: {'team': teamJson, 'lastSeq': 1, 'events': const <Object?>[], 'tasks': const <Object?>[]},
      );
      final space = _OriginSpace(api);
      space.teams = [TeamSummary.fromJson(teamJson)];
      await _mountSession(
        tester,
        space: space,
        session: _session(id: 's_lead', teamId: 'team_1'),
        teamLead: TeamLeadSetup(teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {}),
      );

      // 「对话」分頁：每一輪都在。派工與通知只寫一行小字，下面是統籌的回覆；中途插入的你的訊息照常是泡泡；交接草稿
      // 提示是一般訊息，非「团队交接包」卡片。
      expect(find.text('收到团队通知：任务派工'), findsOneWidget);
      expect(find.byType(TeamNoticeLine), findsNWidgets(2));
      expect(find.textContaining('已收到内部测试派工', findRichText: true), findsOneWidget);
      expect(find.textContaining('中途补充：先合并这一项', findRichText: true), findsOneWidget);
      expect(find.textContaining('收到你的中途补充，优先合并', findRichText: true), findsOneWidget);
      expect(find.textContaining(draftPrompt, findRichText: true), findsOneWidget);
      expect(tester.widgetList<TeamNoticeCard>(find.byType(TeamNoticeCard)).any((c) => c.title == '团队交接包'), isFalse);

      // 切到「团队动态」只看團隊通知：派工與通知本身，沒有統籌的回覆與你中途插入的訊息。
      await tester.tap(find.text('团队动态'));
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      await _openNotices(tester);
      expect(find.textContaining('[团队任务 T99] 内部测试派工', findRichText: true), findsOneWidget);
      expect(find.textContaining('已收到内部测试派工', findRichText: true), findsNothing);
      expect(find.textContaining('中途补充：先合并这一项', findRichText: true), findsNothing);
      expect(find.byType(TeamNoticeLine), findsNothing);

      await _unmount(tester, space);
    });
  });

  group('origin.sections 拆段與新舊／繁體標頭退回', () {
    test('MessageOrigin.fromJson 正確解析合法 sections，並忽略重疊或越界的無效區間', () {
      final valid = MessageOrigin.fromJson({
        'source': 'tapcode',
        'kind': 'notice',
        'sections': [
          {'kind': 'rules_update', 'start': 0, 'end': 12},
          {'kind': 'notice', 'start': 14, 'end': 40},
        ],
      });
      expect(valid, isNotNull);
      expect(valid!.sections, hasLength(2));
      expect(valid.sections![0], const MessageSection(kind: 'rules_update', start: 0, end: 12));
      expect(valid.sections![1], const MessageSection(kind: 'notice', start: 14, end: 40));

      final overlapping = MessageOrigin.fromJson({
        'source': 'tapcode',
        'kind': 'notice',
        'sections': [
          {'kind': 'rules', 'start': 0, 'end': 15},
          {'kind': 'notice', 'start': 10, 'end': 30},
        ],
      });
      expect(overlapping!.sections, isNull);

      final reversed = MessageOrigin.fromJson({
        'source': 'tapcode',
        'kind': 'notice',
        'sections': [
          {'kind': 'rules', 'start': 10, 'end': 5},
        ],
      });
      expect(reversed!.sections, isNull);
    });

    test('有 origin.sections 時直接照區間拆段（多段組合、完全不依賴標頭字樣）', () {
      const s1 = '[任意说明标题]\n你是团队「核心组」的统筹。';
      const s2 = '[任意规则标题]\n- 规则一：不直接推远端\n- 规则二：改界面必截图';
      const s3 = '[任意角色标题]\n负责前端界面。';
      const s4 = '[任意通知标题] 成员有新的进展：\n1. 「后端开发」完成了任务 T01「接口补全」的一轮工作。结论：单测全绿';
      final full = '$s1\n\n$s2\n\n$s3\n\n$s4';
      final p2 = full.indexOf(s2);
      final p3 = full.indexOf(s3);
      final p4 = full.indexOf(s4);

      final origin = MessageOrigin.fromJson({
        'source': 'tapcode',
        'kind': 'notice',
        'sections': [
          {'kind': 'briefing', 'start': 0, 'end': s1.length},
          {'kind': 'rules_update', 'start': p2, 'end': p2 + s2.length},
          {'kind': 'role', 'start': p3, 'end': p3 + s3.length},
          {'kind': 'notice', 'start': p4, 'end': p4 + s4.length},
        ],
      });

      final prompt = leaderPrompt(full, origin: origin);
      expect(prompt.kind, LeaderPromptKind.notice);
      expect(prompt.briefing, isTrue);
      expect(prompt.rulesUpdated, isTrue);
      expect(prompt.role, isTrue);
      expect(prompt.notice, isTrue);
      expect(prompt.notices, 1);
      expect(prompt.sections, hasLength(4));

      final items = teamNoticeItems(full, sections: prompt.sections);
      expect(items.map((e) => e.kind).toList(), ['briefing', 'rules_updated', 'role', 'turn']);
      expect(items[0].result, '团队说明');
      expect(items[0].content, contains('你是团队「核心组」的统筹'));
      expect(items[1].result, '团队规则已更新');
      expect(items[1].content, contains('规则一：不直接推远端'));
      expect(items[1].content, contains('规则二：改界面必截图'));
      expect(items[2].result, '角色说明');
      expect(items[2].content, contains('负责前端界面'));
      expect(items[3].member, '后端开发');
      expect(items[3].taskCode, 'T01');
    });

    test('有 origin.sections 的前言加正文、拆開的續段（continued）與純圖空正文', () {
      // 1) 前言加正文（含 emoji 代理對測試 UTF-16 切片）
      const rulesSec = '【团队规则】\n- 禁止直接提交 🚀';
      const roleSec = '【角色说明】\n前端主力';
      const userBody = '请先修复预览脚本';
      final prefMsg = '$rulesSec\n\n$roleSec\n\n以下是用户的消息：\n$userBody';
      final roleStart = prefMsg.indexOf(roleSec);
      final bodyStart = prefMsg.indexOf(userBody);
      final prefOrigin = MessageOrigin.fromJson({
        'source': 'user',
        'preface': {
          'kinds': ['rules', 'role'],
          'bodyStart': bodyStart,
          'body': userBody,
        },
        'sections': [
          {'kind': 'rules', 'start': 0, 'end': rulesSec.length},
          {'kind': 'role', 'start': roleStart, 'end': roleStart + roleSec.length},
        ],
      });
      final prefPrompt = leaderPrompt(prefMsg, origin: prefOrigin);
      expect(prefPrompt.kind, LeaderPromptKind.withPreface);
      expect(prefPrompt.body, userBody);
      expect(prefPrompt.rules, isTrue);
      expect(prefPrompt.role, isTrue);
      final prefItems = teamNoticeItems(prefPrompt.preface!, sections: prefPrompt.sections);
      expect(prefItems.map((e) => e.kind).toList(), ['rules', 'role']);
      expect(prefItems[0].content, '- 禁止直接提交 🚀');
      expect(prefItems[1].content, '前端主力');

      // 2) 拆開的續段（continued）
      const contSec = '【附加内容（续）】\n续段内容第一条';
      const contRoleSec = '【角色说明】\n补充角色职责';
      final contFull = '$contSec\n\n$contRoleSec';
      final contRoleStart = contFull.indexOf(contRoleSec);
      final contOrigin = MessageOrigin.fromJson({
        'source': 'tapcode',
        'kind': 'continued',
        'sections': [
          {'kind': 'continued', 'start': 0, 'end': contSec.length},
          {'kind': 'role', 'start': contRoleStart, 'end': contRoleStart + contRoleSec.length},
        ],
      });
      final contPrompt = leaderPrompt(contFull, origin: contOrigin);
      expect(contPrompt.kind, LeaderPromptKind.preface);
      expect(contPrompt.continued, isTrue);
      expect(contPrompt.role, isTrue);
      final contItems = teamNoticeItems(contFull, sections: contPrompt.sections);
      expect(contItems.map((e) => e.kind).toList(), ['continued', 'role']);
      expect(contItems[0].content, '续段内容第一条');
      expect(contItems[1].content, '补充角色职责');

      // 3) 純圖正文為空（hasImages: true）仍保留為 withPreface
      const imgRules = '【团队规则】\n- 必须附截图';
      final imgMsg = '$imgRules\n\n以下是本次的消息：\n';
      final imgOrigin = MessageOrigin.fromJson({
        'source': 'tapcode',
        'kind': 'dispatch',
        'dispatchKind': 'user_msg',
        'preface': {
          'kinds': ['rules'],
          'bodyStart': imgMsg.length,
          'body': '',
        },
        'sections': [
          {'kind': 'rules', 'start': 0, 'end': imgRules.length},
        ],
      });
      final imgPrompt = leaderPrompt(imgMsg, origin: imgOrigin, hasImages: true, allowMemberLine: true);
      expect(imgPrompt.kind, LeaderPromptKind.withPreface);
      expect(imgPrompt.body, '');
      expect(imgPrompt.rules, isTrue);
      final imgItems = teamNoticeItems(imgPrompt.preface!, sections: imgPrompt.sections);
      expect(imgItems.single.kind, 'rules');
      expect(imgItems.single.content, '- 必须附截图');
    });

    test('沒有 sections 時同時認得舊【Tap-Code …】、新純中文【…】與繁體標頭，並把使用者自打的【团队通知】留作一般訊息', () {
      // 1) 新純中文標頭（通知＋附帶規則更新）
      const plainNotice =
          '【团队规则已更新】\n- 严禁强制推送\n\n'
          '【团队通知】成员有新的进展（自动发送，不是用户的消息）：\n'
          '1. 「后端开发」完成了任务 T09「去前缀」的一轮工作。结论：已通过';
      final pNew = leaderPrompt(plainNotice);
      expect(pNew.kind, LeaderPromptKind.notice);
      expect(pNew.rulesUpdated, isTrue);
      expect(pNew.notices, 1);
      final newItems = teamNoticeItems(plainNotice, sections: pNew.sections);
      expect(newItems.map((e) => e.kind).toList(), ['rules_updated', 'turn']);
      expect(newItems[0].content, '- 严禁强制推送');
      expect(newItems[1].member, '后端开发');

      // 2) 繁體新純中文標頭（規則＋角色＋成員正文）
      const tradPreface =
          '【團隊規則】\n- 提交前跑測試\n\n'
          '【角色說明】\n負責介面\n\n'
          '以下是本次的消息：\n請處理 T10';
      final pTrad = leaderPrompt(tradPreface, allowMemberLine: true, strictSystem: true);
      expect(pTrad.kind, LeaderPromptKind.withPreface);
      expect(pTrad.body, '請處理 T10');
      expect(pTrad.rules, isTrue);
      expect(pTrad.role, isTrue);
      final tradItems = teamNoticeItems(pTrad.preface!, sections: pTrad.sections, allowMemberLine: true);
      expect(tradItems.map((e) => e.kind).toList(), ['rules', 'role']);
      expect(tradItems[0].content, '- 提交前跑測試');
      expect(tradItems[1].content, '負責介面');

      // 3) 舊【Tap-Code …】標頭仍完全相容
      const legacyNotice =
          '【Tap-Code 团队规则】\n- 旧格式规则\n\n'
          '【Tap-Code 团队通知】成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n'
          '1. 「测试」完成了任务 T01 的一轮工作';
      final pLegacy = leaderPrompt(legacyNotice);
      expect(pLegacy.kind, LeaderPromptKind.notice);
      expect(pLegacy.rules, isTrue);
      final legacyItems = teamNoticeItems(legacyNotice, sections: pLegacy.sections);
      expect(legacyItems[0].kind, 'rules');
      expect(legacyItems[0].content, '- 旧格式规则');

      // 4) 新純中文驗證結果與團隊看守
      const plainVerify = '【验证结果】后端测试 · 通过 · 用时 12 秒\n\n日志：`/tmp/v.log`';
      final pVerify = leaderPrompt(plainVerify, strictSystem: true);
      expect(pVerify.kind, LeaderPromptKind.notice);
      expect(pVerify.verify?.name, '后端测试');
      expect(pVerify.verify?.status, '通过');

      const plainWatchdog = '【团队看守】以下任务需要关注（自动发送，不是用户的消息）：\n- 任务 T03「修复缓存」：超时未响应';
      final pWd = leaderPrompt(plainWatchdog, strictSystem: true);
      expect(pWd.kind, LeaderPromptKind.notice);
      expect(pWd.watchdog, isTrue);
      expect(pWd.watchdogs, 1);

      // 5) 使用者自己輸入無名標頭（即使在統籌頁寬鬆模式且沒有 origin，也維持一般訊息不收成系統卡片）
      for (final userTyped in const [
        '【团队通知】请帮我解释这个格式是怎么解析的',
        '【团队规则】以后都用中文回复',
        '【验证结果】这个标头是什么意思',
        '【团队说明】请解释一下这个标头',
        '【团队看守】帮我查一下看守规则',
        '【资源提醒】请问上限是多少',
      ]) {
        final asOriginUser = leaderPrompt(userTyped, origin: MessageOrigin.fromJson({'source': 'user'}));
        expect(asOriginUser.kind, LeaderPromptKind.plain, reason: userTyped);
        expect(asOriginUser.body, userTyped, reason: userTyped);

        final asLeaderLooseNoOrigin = leaderPrompt(userTyped);
        expect(asLeaderLooseNoOrigin.kind, LeaderPromptKind.plain, reason: userTyped);
        expect(asLeaderLooseNoOrigin.body, userTyped, reason: userTyped);

        final asStrictNoOrigin = leaderPrompt(userTyped, strictSystem: true);
        expect(asStrictNoOrigin.kind, LeaderPromptKind.plain, reason: userTyped);
        expect(asStrictNoOrigin.body, userTyped, reason: userTyped);
      }

      // 分隔行後方接使用者自打的無名【验证结果】也不被誤認為系統驗證卡片。
      const prefaceThenUserVerify = '【团队规则】\n- 不推送\n\n以下是用户的消息：\n【验证结果】这个标头是什么意思';
      final pPrefUserVerify = leaderPrompt(prefaceThenUserVerify);
      expect(pPrefUserVerify.kind, LeaderPromptKind.withPreface);
      expect(pPrefUserVerify.body, '【验证结果】这个标头是什么意思');
      expect(pPrefUserVerify.rules, isTrue);

      // 6) 後端實際送出的無名標頭格式在統籌頁沒有 origin 時仍能正常拆成卡片或前言
      const realPlainVerifySingle = '【验证结果】后端测试 · 通过 · 用时 4 分钟';
      final pVerifyLoose = leaderPrompt(realPlainVerifySingle);
      expect(pVerifyLoose.kind, LeaderPromptKind.notice);
      expect(pVerifyLoose.verify?.name, '后端测试');
      expect(pVerifyLoose.verify?.status, '通过');

      const realPlainWatchdogLoose = '【团队看守】以下任务需要关注（自动发送，不是用户的消息）：\n- 任务 T03「修复缓存」：超时未响应';
      final pWdLoose = leaderPrompt(realPlainWatchdogLoose);
      expect(pWdLoose.kind, LeaderPromptKind.notice);
      expect(pWdLoose.watchdog, isTrue);
      expect(pWdLoose.watchdogs, 1);

      const realPlainResource = '【资源提醒】所有成员合计内存已达上限，编译、测试与预览请放到编译机执行。';
      final pResLoose = leaderPrompt(realPlainResource);
      expect(pResLoose.kind, LeaderPromptKind.preface);
      expect(pResLoose.resource, isTrue);

      const realPlainPrefaceWithUser = '【团队规则】\n- 提交前跑单测\n\n以下是用户的消息：\n请处理需求';
      final pPrefLoose = leaderPrompt(realPlainPrefaceWithUser);
      expect(pPrefLoose.kind, LeaderPromptKind.withPreface);
      expect(pPrefLoose.rules, isTrue);
      expect(pPrefLoose.body, '请处理需求');

      // 7) 舊【Tap-Code …】標頭在統籌頁寬鬆模式維持既有寬鬆辨識，不影響歷史紀錄
      final pLegacyLooseRules = leaderPrompt('【Tap-Code 团队规则】旧格式单段');
      expect(pLegacyLooseRules.kind, LeaderPromptKind.preface);
      expect(pLegacyLooseRules.rules, isTrue);
      final pLegacyLooseNotice = leaderPrompt('【Tap-Code 团队通知】旧格式进展');
      expect(pLegacyLooseNotice.kind, LeaderPromptKind.notice);
      expect(pLegacyLooseNotice.notice, isTrue);
    });
  });
}
