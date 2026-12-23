// 團隊模式各提示詞與規則輸入欄接入語言轉換插件（lang-convert）的元件測試：
// 1. 「团队规则 → 团队守则」：手動「转为繁体」與即時保存，失焦保存保持原文；說明文案明確標示依成員 CLI 設定決定。
// 2. 「新建团队」「添加成员」「工作评价 → 发起反思访谈」「统筹休假／销假交接说明」：
//    只留手動「转为繁体」（不顯示自動轉換箭頭與「只影响这个会话」說明），保存與送出皆保留使用者原文，
//    交接說明保存後不改寫輸入框（含未加反引號的路徑、網址與成員名）。
// 3. 補齊情境：插件停用時不動、換成 codex 或關掉自動轉換時不轉、`AddonField.didUpdateWidget` 換 CLI 時重建插件、
//    轉換中關掉面板不拋錯不誤送，以及小欄位載入失敗與無會話選項的文案。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/pages/session/addon_field.dart'
    show AddonField, AddonFieldState, fieldAddonsFor, prepareWithFieldAddons;
import 'package:tap_code/pages/team/team_create_sheet.dart';
import 'package:tap_code/pages/team/team_leader_leave_sheet.dart';
import 'package:tap_code/pages/team/team_member_detail.dart';
import 'package:tap_code/pages/team/team_member_reviews.dart';
import 'package:tap_code/pages/team/team_role_prompt.dart';
import 'package:tap_code/pages/team/team_rules.dart';
import 'package:tap_code/pages/team/team_sheets.dart';
import 'package:tap_code/plugins/lang_convert/composer_addon.dart' show LangConvertAddon;
import 'package:tap_code/plugins/lang_convert/load.dart' show ZhTwLoader;
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/teams.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'login_test.dart' show wrap;

Widget _wrapWithOverlayTheme(Widget child) => MaterialApp(
  debugShowCheckedModeBanner: false,
  builder: (_, inner) => UiScale(
    touch: false,
    child: TapThemeScope(brightness: Brightness.light, child: inner!),
  ),
  home: child,
);

class _LangApi extends Api {
  _LangApi({
    required this.convertOnSend,
    this.pluginEnabled = true,
    this.teamJson,
    this.addMemberCompleter,
    this.settingsCompleter,
  }) : super('http://fake', 't');

  final Map<String, bool> convertOnSend;
  final bool pluginEnabled;
  Map<String, Object?>? teamJson;
  final Completer<void>? addMemberCompleter;
  final Completer<void>? settingsCompleter;
  final posts = <(String, Object?)>[];
  final puts = <(String, Object?)>[];
  final patches = <(String, Object?)>[];
  var _draftRev = 0;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    if (path == '/plugins') {
      return {
        'plugins': [
          {
            'manifest': {'id': 'lang-convert', 'name': '语言转换', 'version': '1.0.0', 'apiVersion': 2},
            'group': 'default',
            'installed': true,
            'enabled': pluginEnabled,
            'supported': true,
            'hash': 'h1',
          },
        ],
      } as T;
    }
    if (path == '/plugins/lang-convert/settings') {
      if (settingsCompleter != null) await settingsCompleter!.future;
      return {
        'settings': {'preview': '0', 'convertOnSend': jsonEncode(convertOnSend)},
      } as T;
    }
    if (path.startsWith('/teams/team_1/leader-leave/drafts/current')) {
      return <String, Object?>{'draft': null} as T;
    }
    if (path.startsWith('/teams/team_1') && teamJson != null) {
      return {...teamJson!, 'tasks': <Object?>[], 'events': <Object?>[], 'hasOlder': false, 'hasMore': false} as T;
    }
    return <String, Object?>{} as T;
  }

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    posts.add((path, body));
    if (path == '/teams') {
      return {
        'id': 't_new',
        'projectId': 'p1',
        'name': '核心开发组',
        'status': 'active',
        'createdAt': 1000,
        'updatedAt': 1000,
        'members': <Object?>[],
        'tasks': <Object?>[],
        'events': <Object?>[],
      } as T;
    }
    if (path == '/teams/team_1/members') {
      if (addMemberCompleter != null) await addMemberCompleter!.future;
      return {
        'member': {'sessionId': 's_new'},
      } as T;
    }
    return <String, Object?>{} as T;
  }

  @override
  Future<T> put<T>(String path, [Object? body]) async {
    puts.add((path, body));
    if (path.endsWith('/leader-leave/drafts/current') && body is Map) {
      _draftRev++;
      return {
        'draft': {
          'id': 'draft_$_draftRev',
          'direction': body['direction'] ?? 'outbound',
          'revision': _draftRev,
          'text': body['text'] ?? '',
          'updatedAt': 2000,
        },
      } as T;
    }
    return <String, Object?>{} as T;
  }

  @override
  Future<T> patch<T>(String path, [Object? body]) async {
    patches.add((path, body));
    if (teamJson != null && body is Map) {
      teamJson = {
        ...teamJson!,
        'rules': body['rules'],
        'effectiveRules': body['rules'],
        'rulesVersion': ((teamJson!['rulesVersion'] as int?) ?? 0) + 1,
        'lastSeq': ((teamJson!['lastSeq'] as int?) ?? 1) + 1,
      };
      return teamJson as T;
    }
    return <String, Object?>{} as T;
  }
}

class _Space extends ServerSpace {
  _Space(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't')) {
    projects = const [Project(id: 'p1', name: 'Tap-Code', path: '/srv/tap-code')];
    projectsLoaded = true;
    agents = const [
      {'id': 'claude', 'available': true},
      {'id': 'codex', 'available': true},
    ];
  }

  final Api fake;

  @override
  Api get api => fake;
}

Map<String, Object?> _teamMap({bool onLeave = false}) => {
  'id': 'team_1',
  'projectId': 'p1',
  'name': '开发组',
  'status': 'active',
  'createdAt': 1000,
  'updatedAt': 1000,
  'lastSeq': 1,
  'rulesVersion': 1,
  'leadershipEpoch': 1,
  'leaderSessionId': onLeave ? 's_deputy' : 's_lead',
  'primaryLeaderSessionId': 's_lead',
  if (onLeave)
    'leaderVacation': {
      'id': 'term_1',
      'state': 'active',
      'primarySessionId': 's_lead',
      'deputySessionId': 's_deputy',
      'effectiveLeaderSessionId': 's_deputy',
      'since': 1000,
      'until': null,
      'revision': 1,
      'leadershipEpoch': 1,
    },
  'members': [
    {
      'sessionId': 's_lead',
      'displayName': '统筹',
      'role': 'leader',
      'agent': 'claude',
      'status': onLeave ? 'sleeping' : 'running',
      'liveState': 'idle',
      'useWorktree': false,
      'sortOrder': 0,
      'rolePrompt': '',
      'leadershipSeat': 'primary',
    },
    if (onLeave)
      {
        'sessionId': 's_deputy',
        'displayName': '临时统筹',
        'role': 'leader',
        'agent': 'claude',
        'status': 'running',
        'liveState': 'idle',
        'useWorktree': false,
        'sortOrder': 0,
        'rolePrompt': '',
        'leadershipSeat': 'deputy',
      },
  ],
  'rules': {
    'verify': {'who': 'leader'},
    'report': {'structured': true},
    'git': {'protect': <String>[], 'noPush': false, 'author': null},
    'batch': {'required': false, 'fileOwnership': 'off'},
    'queue': {'detectDirectSsh': false},
    'heartbeat': {'progressMinutes': null, 'handoffPath': null},
    'notes': '',
  },
  'effectiveRules': {
    'verify': {'who': 'leader'},
    'report': {'structured': true},
    'git': {'protect': <String>[], 'noPush': false, 'author': null},
    'batch': {'required': false, 'fileOwnership': 'off'},
    'queue': {'detectDirectSsh': false},
    'heartbeat': {'progressMinutes': null, 'handoffPath': null},
    'notes': '',
  },
};

void main() {
  setUpAll(() async {
    // 預熱共用繁體轉換引擎，避免元件測試在 FakeAsync 下等候檔案 I/O。
    if (ZhTwLoader.shared.engine == null) {
      final raw = await File('assets/zhtw/zhtw.json').readAsString();
      final loader = ZhTwLoader(read: () async => raw);
      final engine = await loader.load();
      ZhTwLoader.shared.engine = engine;
    }
  });

  testWidgets('团队规则「团队守则」提供手动转为繁体按钮，说明文案明确，失焦保存保持原文', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final api = _LangApi(convertOnSend: const {'claude': true, 'codex': false}, teamJson: _teamMap());
    final space = _Space(api);
    final controller = TeamController(space: space, teamId: 'team_1');
    addTearDown(() {
      controller.dispose();
      space.dispose();
    });
    await tester.runAsync(() => controller.refresh());

    await tester.pumpWidget(wrap(TeamRulesPage(controller: controller), Brightness.light));
    await tester.pumpAndSettle();

    expect(find.textContaining('所用 CLI 已开启“发送前自动转为繁体”的成员收到时转为繁体，其他成员收到原文。'), findsOneWidget);
    expect(find.bySemanticsLabel('语言转换选项'), findsNothing);

    final notesField = find.descendant(
      of: find.byWidgetPredicate((w) => w is AddonField && w.label == '团队守则'),
      matching: find.byType(EditableText),
    );
    await tester.ensureVisible(notesField);
    await tester.pump();
    await tester.tap(notesField);
    await tester.enterText(notesField, '提交信息只写功能与改动');
    await tester.pumpAndSettle();

    // 失焦保存：团队守则保存原文，留给后端按成员分别转换。
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    expect(api.patches, hasLength(1));
    expect((api.patches.last.$2 as Map)['rules']['notes'], '提交信息只写功能与改动');

    // 手动点击「转为繁体」：将守则转为繁体并立即自动保存。
    final convertBtn = find.bySemanticsLabel('转为繁体');
    expect(convertBtn, findsOneWidget);
    await tester.tap(convertBtn);
    await tester.pumpAndSettle();
    expect(api.patches.length, greaterThanOrEqualTo(2));
    expect((api.patches.last.$2 as Map)['rules']['notes'], '提交資訊只寫功能與改動');
  });

  testWidgets('新建团队角色说明仅留手动转为繁体、无自动转换选项，提交保存原文', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final api = _LangApi(convertOnSend: const {'claude': true, 'codex': false});
    final space = _Space(api);
    addTearDown(space.dispose);

    await tester.pumpWidget(
      wrap(
        Builder(
          builder: (context) => GestureDetector(
            onTap: () => showCreateTeamSheet(context, space: space, initialProjectId: 'p1'),
            child: const Text('打开新建'),
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.tap(find.text('打开新建'));
    await tester.pumpAndSettle();

    // 切到「开发与审查二人组」模板：第 1 位是 claude（后端已开自动转换），第 2 位是 codex。
    await tester.tap(find.text('开发与审查二人组'));
    await tester.pumpAndSettle();

    // 展开第 1 位成员的角色说明：仅有手动「转为繁体」，不出现「语言转换选项」与「只影响这个会话」。
    await tester.tap(find.byType(TeamRolePromptDraftField).first);
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('转为繁体'), findsOneWidget);
    expect(find.bySemanticsLabel('语言转换选项'), findsNothing);
    expect(find.textContaining('只影响这个会话'), findsNothing);

    // 直接点「创建团队」：即使 claude 开启了自动转换，前端仍保存原文，交由后端送达时转换。
    await tester.tap(find.text('创建团队'));
    await tester.pumpAndSettle();

    final createCall = api.posts.firstWhere((e) => e.$1 == '/teams');
    final members = ((createCall.$2 as Map)['members'] as List).cast<Map>();
    expect(members[0]['agent'], 'claude');
    expect(members[0]['rolePrompt'], contains('负责拆分需求'));
    expect(members[1]['agent'], 'codex');
    expect(members[1]['rolePrompt'], '负责审查代码与测试，指出问题与风险，不直接修改代码。');
  });

  testWidgets('添加成员的角色说明仅留手动转为繁体且保存原文；送出期间关闭面板不触发回调', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final api = _LangApi(convertOnSend: const {'claude': true, 'codex': false}, teamJson: _teamMap());
    final space = _Space(api);
    final controller = TeamController(space: space, teamId: 'team_1');
    addTearDown(() {
      controller.dispose();
      space.dispose();
    });
    await tester.runAsync(() => controller.refresh());

    var addedCount = 0;
    await tester.pumpWidget(
      wrap(
        TeamAddMemberSheet(
          controller: controller,
          summary: controller.summary!,
          space: space,
          onAdded: (_) => addedCount++,
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(TeamRolePromptDraftField));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('转为繁体'), findsOneWidget);
    expect(find.bySemanticsLabel('语言转换选项'), findsNothing);
    expect(find.textContaining('只影响这个会话'), findsNothing);

    final promptInput = find.descendant(of: find.byType(TeamRolePromptDraftField), matching: find.byType(EditableText));
    await tester.enterText(promptInput, '负责后端接口与测试');
    await tester.pumpAndSettle();

    await tester.tap(find.text('添加成员'));
    await tester.pumpAndSettle();
    final addCall = api.posts.firstWhere((e) => e.$1 == '/teams/team_1/members');
    expect((addCall.$2 as Map)['rolePrompt'], '负责后端接口与测试');
    expect(addedCount, 1);

    // 请求尚未返回前卸载面板，完成后不得触发 onAdded（mounted 保护）。
    final gate = Completer<void>();
    final slowApi = _LangApi(convertOnSend: const {'claude': true}, teamJson: _teamMap(), addMemberCompleter: gate);
    final slowSpace = _Space(slowApi);
    final slowCtrl = TeamController(space: slowSpace, teamId: 'team_1');
    addTearDown(() {
      slowCtrl.dispose();
      slowSpace.dispose();
    });
    await tester.runAsync(() => slowCtrl.refresh());

    var ghostAdded = 0;
    await tester.pumpWidget(
      wrap(
        TeamAddMemberSheet(
          controller: slowCtrl,
          summary: slowCtrl.summary!,
          space: slowSpace,
          onAdded: (_) => ghostAdded++,
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加成员'));
    await tester.pump();
    // 卸载面板再释放请求
    await tester.pumpWidget(wrap(const SizedBox.shrink(), Brightness.light));
    gate.complete();
    await tester.pumpAndSettle();
    expect(ghostAdded, 0);
  });

  testWidgets('工作评价「发起反思访谈」补充追问仅留手动转为繁体、无会话选项，送出保存原文', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final api = _LangApi(convertOnSend: const {'claude': true, 'codex': false});
    String? sentQuestion;
    String? savedRolePrompt;
    final member = TeamMember.fromJson({
      'sessionId': 's1',
      'displayName': '后端',
      'role': 'member',
      'agent': 'claude',
      'status': 'running',
      'liveState': 'idle',
      'useWorktree': false,
      'sortOrder': 1,
      'rolePrompt': '',
      'reviewCount': 1,
    });
    final reviews = [
      TeamMemberReview.fromJson({'id': 'r1', 'score': 85, 'comment': '需要补充边界测试', 'createdAt': 1000}),
    ];

    // 通过 TeamMemberDetail 传入 reviewFieldAddons（与 TeamInspector 相同），确认详情页角色说明与反思追问均不继承会话自动转换选项。
    await tester.pumpWidget(
      wrap(
        SizedBox(
          width: 420,
          height: 820,
          child: TeamMemberDetail(
            member: member,
            quota: const [],
            waking: false,
            onBack: () {},
            onOpenSession: (_) {},
            onWakeMember: (_, {bool openAfter = false}) {},
            onRemoveMember: (_) async {},
            onSaveRolePrompt: (text) async => savedRolePrompt = text,
            fieldAddons: fieldAddonsFor(api: api, agent: 'claude', sessionId: 's1'),
            reviewFieldAddons: fieldAddonsFor(api: api, agent: ''),
            canReview: true,
            canReviewInterview: true,
            onLoadReviews: (_) async => reviews,
            onStartInterview: (_, question) async {
              sentQuestion = question;
              return null;
            },
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    // 详情页角色说明编辑器同样仅留手动「转为繁体」、无自动转换选项，保存原文。
    final roleEditor = find.byType(TeamMemberRolePromptEditor);
    expect(find.descendant(of: roleEditor, matching: find.bySemanticsLabel('转为繁体')), findsOneWidget);
    expect(find.descendant(of: roleEditor, matching: find.bySemanticsLabel('语言转换选项')), findsNothing);
    final roleInput = find.descendant(of: roleEditor, matching: find.byType(EditableText));
    await tester.ensureVisible(roleInput);
    await tester.enterText(roleInput, '负责接口与数据库迁移');
    await tester.pumpAndSettle();
    final roleSave = find.descendant(of: roleEditor, matching: find.text('保存'));
    await tester.ensureVisible(roleSave);
    await tester.tap(roleSave);
    await tester.pumpAndSettle();
    expect(savedRolePrompt, '负责接口与数据库迁移');

    final toggle = find.byKey(const ValueKey('member-review-interview-toggle'));
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();

    final reviewArea = find.byType(TeamMemberReviews);
    expect(find.descendant(of: reviewArea, matching: find.bySemanticsLabel('转为繁体')), findsOneWidget);
    expect(find.descendant(of: reviewArea, matching: find.bySemanticsLabel('语言转换选项')), findsNothing);
    expect(find.textContaining('只影响这个会话'), findsNothing);

    final qField = find.descendant(
      of: find.byKey(const ValueKey('member-review-interview-question')),
      matching: find.byType(EditableText),
    );
    await tester.ensureVisible(qField);
    await tester.enterText(qField, '请说明后续的改进方案');
    await tester.pumpAndSettle();

    final submitBtn = find.byKey(const ValueKey('member-review-interview-submit'));
    await tester.ensureVisible(submitBtn);
    await tester.tap(submitBtn);
    await tester.pumpAndSettle();
    expect(sentQuestion, '请说明后续的改进方案');
  });

  testWidgets('交接说明（去程与回程）仅留手动转为繁体，保存草稿保留完整原文且不覆写输入框', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    const rawNote = '更新 `src/中文目录/文件.dart`，参考 docs/说明.md 与 https://example.com/中文/路径，交由前端开发处理。';

    for (final inbound in [false, true]) {
      final api = _LangApi(
        convertOnSend: const {'claude': true},
        teamJson: _teamMap(onLeave: inbound),
      );
      final space = _Space(api);
      final controller = TeamController(space: space, teamId: 'team_1');
      addTearDown(() {
        controller.dispose();
        space.dispose();
      });
      await tester.runAsync(() => controller.refresh());

      late BuildContext hostCtx;
      await tester.pumpWidget(
        _wrapWithOverlayTheme(
          Builder(
            builder: (context) {
              hostCtx = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      if (inbound) {
        unawaited(
          showLeaderReturnSheet(hostCtx, controller: controller, summary: controller.summary!, onOpenSession: (_) {}),
        );
      } else {
        unawaited(
          showLeaderLeaveSheet(
            hostCtx,
            space: space,
            controller: controller,
            summary: controller.summary!,
            onOpenSession: (_) {},
          ),
        );
      }
      await tester.pumpAndSettle();

      // 仅留手动「转为繁体」，不出现「语言转换选项」和「只影响这个会话」。
      expect(find.bySemanticsLabel('转为繁体'), findsOneWidget);
      expect(find.bySemanticsLabel('语言转换选项'), findsNothing);
      expect(find.textContaining('只影响这个会话'), findsNothing);

      final field = tester.widget<AddonField>(find.byType(AddonField));
      final input = find.descendant(of: find.byType(AddonField), matching: find.byType(EditableText));
      await tester.ensureVisible(input);
      await tester.enterText(input, rawNote);
      await tester.pumpAndSettle();

      final saveBtn = find.text('保存草稿');
      await tester.ensureVisible(saveBtn);
      await tester.tap(saveBtn);
      await tester.pumpAndSettle();

      final putCall = api.puts.lastWhere((e) => e.$1.endsWith('/leader-leave/drafts/current'));
      expect((putCall.$2 as Map)['text'], rawNote);
      // 输入框内容必须保持原文不被改写
      expect(field.controller.text, rawNote);

      Navigator.of(hostCtx).pop();
      await tester.pumpAndSettle();
    }
  });

  testWidgets('插件停用时：不显示转为繁体按钮且字段保存／prepareWithFieldAddons 完全不动', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final api = _LangApi(
      convertOnSend: const {'claude': true, 'codex': true},
      pluginEnabled: false,
      teamJson: _teamMap(),
    );
    final space = _Space(api);
    final controller = TeamController(space: space, teamId: 'team_1');
    addTearDown(() {
      controller.dispose();
      space.dispose();
    });
    await tester.runAsync(() => controller.refresh());

    await tester.pumpWidget(
      wrap(
        TeamAddMemberSheet(controller: controller, summary: controller.summary!, space: space, onAdded: (_) {}),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(TeamRolePromptDraftField));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('转为繁体'), findsNothing);
    expect(find.bySemanticsLabel('语言转换选项'), findsNothing);

    final ctrl = TextEditingController(text: '负责后端接口');
    addTearDown(ctrl.dispose);
    final out = await tester.runAsync(
      () => prepareWithFieldAddons(
        fieldKey: null,
        addons: fieldAddonsFor(api: api, agent: 'claude'),
        controller: ctrl,
        text: '负责后端接口',
      ),
    );
    expect(out, '负责后端接口');
  });

  testWidgets('AddonField 换成 codex、关掉自动转换与 didUpdateWidget 换 CLI 重建插件，且无会话不显示「只影响这个会话」', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final api = _LangApi(convertOnSend: const {'claude': true, 'codex': false});
    final ctrl = TextEditingController(text: '负责后端接口与测试');
    final fieldKey = GlobalKey<AddonFieldState>();
    addTearDown(ctrl.dispose);

    String agent = 'claude';
    late StateSetter setHostState;
    await tester.pumpWidget(
      _wrapWithOverlayTheme(
        Align(
          alignment: Alignment.bottomCenter,
          child: Padding(
            padding: const EdgeInsets.only(bottom: 120),
            child: StatefulBuilder(
              builder: (context, setState) {
                setHostState = setState;
                return SizedBox(
                  width: 520,
                  height: 80,
                  child: AddonField(
                    key: fieldKey,
                    controller: ctrl,
                    label: '说明',
                    placeholder: '输入说明',
                    addons: fieldAddonsFor(api: api, agent: agent),
                    addonKey: agent,
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 1. claude（自动转换开启）-> prepare 转为繁体；无 sessionId 时选项面板不显示「只影响这个会话」。
    expect(await tester.runAsync(() => fieldKey.currentState!.prepare(ctrl.text)), '負責後端介面與測試');
    await tester.tap(find.bySemanticsLabel('语言转换选项'));
    await tester.pumpAndSettle();
    expect(find.textContaining('只影响这个会话'), findsNothing);
    expect(find.textContaining('默认值在设置里改'), findsOneWidget);

    // 2. 在选项面板中手动关掉「发送前自动转为繁体」-> 不转换，返回原文。
    await tester.tap(find.bySemanticsLabel('发送前自动转为繁体'));
    await tester.pumpAndSettle();
    expect(await tester.runAsync(() => fieldKey.currentState!.prepare(ctrl.text)), '负责后端接口与测试');
    // 关闭面板
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();

    // 3. didUpdateWidget 切换 addonKey 到 codex（未开启自动转换）-> 重建插件且不转换。
    setHostState(() => agent = 'codex');
    await tester.pumpAndSettle();
    expect(await tester.runAsync(() => fieldKey.currentState!.prepare(ctrl.text)), '负责后端接口与测试');

    // 4. didUpdateWidget 切回 claude -> 重建插件恢复 claude 自动转换默认开启。
    setHostState(() => agent = 'claude');
    await tester.pumpAndSettle();
    expect(await tester.runAsync(() => fieldKey.currentState!.prepare(ctrl.text)), '負責後端介面與測試');
  });

  testWidgets('转换中关掉面板不抛出异常且返回 null；小字段加载失败提示符合字段语境', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    // 1. 转换等待设置期间卸载 AddonField，prepare 安全返回 null 且不抛错。
    final settingsGate = Completer<void>();
    final slowApi = _LangApi(convertOnSend: const {'claude': true}, settingsCompleter: settingsGate);
    final ctrl = TextEditingController(text: '负责后端接口');
    final fieldKey = GlobalKey<AddonFieldState>();
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      wrap(
        SizedBox(
          width: 520,
          child: AddonField(
            key: fieldKey,
            controller: ctrl,
            label: '说明',
            placeholder: '输入说明',
            addons: fieldAddonsFor(api: slowApi, agent: 'claude'),
            addonKey: 'claude',
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.pump();

    final pending = fieldKey.currentState!.prepare(ctrl.text);
    // 转换尚未结束即关掉面板（卸载 AddonField）
    await tester.pumpWidget(wrap(const SizedBox.shrink(), Brightness.light));
    settingsGate.complete();
    final result = await tester.runAsync(() => pending);
    expect(result, isNull);
    expect(tester.takeException(), isNull);

    // 2. 小字段（host.field == true）转换器加载失败时，提示「转换器加载失败，请稍后重试」而非「消息没有发送」。
    final okApi = _LangApi(convertOnSend: const {'claude': true});
    final failingLoader = ZhTwLoader(read: () async => throw StateError('boom'));
    final ctrl2 = TextEditingController(text: '负责后端接口');
    final fieldKey2 = GlobalKey<AddonFieldState>();
    addTearDown(ctrl2.dispose);

    await tester.pumpWidget(
      wrap(
        SizedBox(
          width: 520,
          child: AddonField(
            key: fieldKey2,
            controller: ctrl2,
            label: '说明',
            placeholder: '输入说明',
            addons: fieldAddonsFor(
              api: okApi,
              agent: 'claude',
              plugins: [(ctx) => LangConvertAddon(ctx, loader: failingLoader)],
            ),
            addonKey: 'claude',
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    final failed = await tester.runAsync(() => fieldKey2.currentState!.prepare(ctrl2.text));
    await tester.pumpAndSettle();
    expect(failed, isNull);
    expect(find.text('转换器加载失败，请稍后重试'), findsOneWidget);
    expect(find.textContaining('消息没有发送'), findsNothing);
  });
}
