// 「团队规则」頁（pages/team/team_rules.dart）與規則資料（logic/team_rules.dart）：照後端團隊規則接口的 JSON 假資料測
// （團隊詳情與 PATCH 回應都是攤平的摘要，帶 rules、effectiveRules、rulesVersion）。
// - 缺漏的欄位照 legacy() 讀；legacy()、recommended() 沒有 resources；修改只換頁面改到的欄位，不認得的欄位原樣送回。
// - 舊團隊顯示「当前团队沿用默认规则」與「启用推荐规则」；舊的執行內核（摘要沒有 rules、effectiveRules）入口寫「当前执行内核不支持」。
// - 開關與選項按下就存；文字欄離開欄位或按回車才存，停頓不存、不改寫正在輸入的字；狀態列寫「正在保存…」「已保存」「保存失败：…」。
// - 標示照執行內核實際的檢查：只有「发起验证」「按固定格式汇报」寫「由执行内核检查」；「检测直接连接编译机」不顯示。
// - 規則頁開著時跟著推送重讀，保存以最新的規則為底稿；較舊的讀取回應（rulesVersion 較小）不蓋掉較新的。
import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/logic/team.dart' show TeamSummary;
import 'package:tap_code/logic/team_rules.dart';
import 'package:tap_code/pages/session/addon_field.dart' show AddonField;
import 'package:tap_code/pages/team/team_rules.dart';
import 'package:tap_code/pages/team/team_sheets.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/teams.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/ui/controls.dart' show LabeledField;

import 'login_test.dart' show phone, wrap;

Map<String, Object?> _team({Object? rules = _absent, Object? effective = _absent, int version = 0, int lastSeq = 1}) =>
    {
      'id': 'team_1',
      'projectId': 'p1',
      'name': '开发团队',
      'status': 'active',
      'createdAt': 1000,
      'updatedAt': 1000,
      'lastSeq': lastSeq,
      'rulesVersion': version,
      'members': [
        {
          'sessionId': 's_lead',
          'displayName': '统筹',
          'role': 'leader',
          'agent': 'claude',
          'status': 'running',
          'liveState': 'idle',
          'useWorktree': false,
          'sortOrder': 0,
        },
      ],
      if (!identical(rules, _absent)) 'rules': rules,
      if (!identical(effective, _absent)) 'effectiveRules': effective,
    };

const _absent = Object();

/// 存過的規則：含頁面不顯示的 queue 與一個之後才加的欄位。
Map<String, Object?> _stored() => {
  'verify': {'who': 'leader'},
  'report': {'structured': true},
  'git': {'protect': <String>[], 'noPush': false, 'author': null},
  'batch': {'required': false, 'fileOwnership': 'off'},
  'queue': {'detectDirectSsh': false},
  'heartbeat': {'progressMinutes': null, 'handoffPath': null},
  'notes': '',
  'future': {'x': 1},
};

class _Api extends Api {
  _Api(this.team, {this.onPatch}) : super('http://fake', 't');

  Map<String, Object?> team;
  final Future<Map<String, Object?>> Function(Map<String, Object?> body)? onPatch;
  final patches = <Map<String, Object?>>[];
  var gets = 0;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    if (path.startsWith('/teams/team_1')) {
      gets++;
      // 團隊詳情是攤平的摘要（後端 TeamDetail 的 serde(flatten)）。
      return {...team, 'tasks': <Object?>[], 'events': <Object?>[], 'hasOlder': false, 'hasMore': false} as T;
    }
    return <String, Object?>{} as T;
  }

  @override
  Future<T> patch<T>(String path, [Object? body]) async {
    final map = (body as Map).cast<String, Object?>();
    patches.add(map);
    if (onPatch != null) return await onPatch!(map) as T;
    team = {
      ...team,
      'rules': map['rules'],
      'effectiveRules': map['rules'],
      'rulesVersion': ((team['rulesVersion'] as int?) ?? 0) + 1,
      'lastSeq': ((team['lastSeq'] as int?) ?? 1) + 1,
    };
    return team as T;
  }
}

class _Space extends ServerSpace {
  _Space(this.fake) : super(Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final Api fake;

  @override
  Api get api => fake;
}

Future<TeamController> _controller(WidgetTester tester, _Api api) async {
  final space = _Space(api);
  final controller = TeamController(space: space, teamId: 'team_1');
  addTearDown(() {
    controller.dispose();
    space.dispose();
  });
  await tester.runAsync(() => controller.refresh());
  return controller;
}

Future<void> _desktop(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

/// 捲到看得見再點（頁面比畫面高）。
Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder.first);
  await tester.pump();
  await tester.tap(finder.first);
}

Map<String, Object?> _lastRules(_Api api) => (api.patches.last['rules']! as Map).cast<String, Object?>();

/// 欄位裡的輸入框（照欄名找，同時相容一般 [LabeledField] 與接上插件的 [AddonField]）。
Finder _field(String label) {
  final labeled = find.descendant(of: find.widgetWithText(LabeledField, label), matching: find.byType(EditableText));
  if (labeled.evaluate().isNotEmpty) return labeled;
  return find.descendant(
    of: find.byWidgetPredicate((w) => w is AddonField && w.label == label),
    matching: find.byType(EditableText),
  );
}

/// 離開欄位：把焦點移走。
Future<void> _leave(WidgetTester tester) async {
  FocusManager.instance.primaryFocus?.unfocus();
  await tester.pump();
  await tester.pump();
}

void main() {
  group('规则数据', () {
    test('缺漏的栏位照 legacy() 读；legacy()、recommended() 没有 resources；旧团队显示 legacy()', () {
      final rules = TeamRules({'notes': '只写功能'});
      expect(rules.verifyWho, TeamVerifyWho.leader);
      expect(rules.reportStructured, isTrue);
      expect(rules.gitProtect, isEmpty);
      expect(rules.gitAuthor, isNull);
      expect(rules.fileOwnership, TeamFileOwnership.off);
      expect(rules.progressMinutes, isNull);
      expect(rules.notes, '只写功能');
      for (final preset in [TeamRules.legacy(), TeamRules.recommended()]) {
        expect(preset.raw.containsKey('resources'), isFalse);
        expect(preset.raw.keys.toSet(), {'verify', 'report', 'git', 'batch', 'queue', 'heartbeat', 'notes'});
      }

      expect(teamRulesOf(_team()), isNull, reason: '没有这个功能的执行内核');
      final legacy = teamRulesOf(_team(rules: null, effective: TeamRules.legacy().raw))!;
      expect(legacy.legacy, isTrue);
      expect(legacy.shown.sameShown(TeamRules.legacy()), isTrue);
      final stored = teamRulesOf(_team(rules: _stored(), effective: _stored(), version: 3))!;
      expect(stored.legacy, isFalse);
      expect(stored.version, 3);
      expect(teamRulesSummary(legacy), '沿用默认规则');
      expect(teamRulesSummary(stored), '推荐规则');
      expect(teamRulesSummary(teamRulesOf(_team(rules: {..._stored(), 'notes': '自定义'}))!), '已自定义');
    });

    test('修改只换改到的栏位：不认得的栏位原样保留', () {
      final rules = TeamRules(_stored());
      final next = rules
          .withGitProtect(['@default', 'release'])
          .withGitAuthor((name: 'Your Name', email: 'a@b.c'))
          .withFileOwnership(TeamFileOwnership.warn)
          .withProgressMinutes(30)
          .withNotes('守则');
      expect(next.raw['future'], {'x': 1});
      expect(next.raw['queue'], {'detectDirectSsh': false});
      expect(next.raw.containsKey('resources'), isFalse);
      expect(next.raw['git'], {
        'protect': ['@default', 'release'],
        'noPush': false,
        'author': {'name': 'Your Name', 'email': 'a@b.c'},
      });
      expect((next.raw['batch'] as Map)['fileOwnership'], 'warn');
      expect((next.raw['heartbeat'] as Map)['progressMinutes'], 30);
      expect(rules.gitProtect, isEmpty, reason: '原本那一份不受影响');
    });

    test('栏位检查：分支名称、作者、交接文件路径、团队守则长度', () {
      expect(parseProtectedBranches('@default, release，main  release'), ['@default', 'release', 'main']);
      expect(branchNameError('@default'), isNull);
      expect(branchNameError('feature/x'), isNull);
      expect(branchNameError('bad..name'), contains('格式有误'));
      expect(branchNameError('has space'), isNotNull);
      expect(branchNameError('-x'), isNotNull);
      expect(parseAuthor('', '').author, isNull);
      expect(parseAuthor('', '').error, isNull);
      expect(parseAuthor('Your Name', '').error, '请输入作者邮箱');
      expect(parseAuthor('', 'a@b.c').error, '请输入作者名称');
      expect(parseAuthor('n', 'nope').error, '作者邮箱格式有误');
      expect(parseAuthor(' n ', ' a@b.c ').author, (name: 'n', email: 'a@b.c'));
      expect(handoffPathError('.tap-code/handoff/{task}.md'), isNull);
      expect(handoffPathError('/etc/x'), isNotNull);
      expect(handoffPathError('a/../b'), isNotNull);
      expect(handoffPathError(''), isNull);
      expect(notesError('字' * teamRulesNotesLimit), isNull);
      expect(notesError('字' * (teamRulesNotesLimit + 1)), isNotNull);
    });

    testWidgets('较旧的读取回应（rulesVersion 较小）不盖掉刚保存的规则', (tester) async {
      final api = _Api(_team(rules: _stored(), effective: _stored(), version: 1));
      final controller = await _controller(tester, api);
      await tester.runAsync(() => controller.saveRules(TeamRules(_stored()).withNotes('新的守则')));
      expect(controller.rules!.version, 2);
      // 保存前就送出、保存後才回來的讀取：帶著版本 1 的舊規則。
      api.team = _team(rules: _stored(), effective: _stored(), version: 1, lastSeq: 9);
      await tester.runAsync(() => controller.refresh());
      expect(controller.rules!.version, 2);
      expect(controller.rules!.shown.notes, '新的守则');
    });
  });

  group('团队规则页', () {
    testWidgets('旧团队：沿用默认规则，启用推荐规则送出不含 resources 的 recommended()，正在保存…后已保存', (tester) async {
      await phone(tester);
      final gate = Completer<void>();
      late final _Api api;
      api = _Api(
        _team(rules: null, effective: TeamRules.legacy().raw),
        onPatch: (body) async {
          await gate.future;
          api.team = {...api.team, 'rules': body['rules'], 'effectiveRules': body['rules'], 'rulesVersion': 1};
          return api.team;
        },
      );
      final controller = await _controller(tester, api);
      await tester.pumpWidget(wrap(TeamRulesPage(controller: controller), Brightness.light));
      await tester.pump();

      expect(find.text('当前团队沿用默认规则'), findsOneWidget);
      expect(find.text('更改自动保存'), findsOneWidget);
      // 分組照後端已有的規則，沒有「资源」與「编译机排队」；標示照執行內核實際的檢查。
      for (final title in ['验证与分批', '汇报', 'Git', '进度与交接', '团队守则']) {
        expect(find.text(title), findsWidgets, reason: title);
      }
      expect(find.text('资源'), findsNothing);
      expect(find.text('编译机排队'), findsNothing);
      expect(find.text('检测直接连接编译机'), findsNothing);
      expect(find.textContaining('语言'), findsOneWidget, reason: '只在团队守则的说明里提到');
      expect(find.textContaining(teamRuleChecked), findsNWidgets(2));
      expect(find.textContaining(teamRuleHintOnly), findsNWidgets(7));
      expect(find.textContaining(teamRuleLeaderHintOnly), findsOneWidget);
      expect(find.textContaining('发起验证'), findsWidgets);
      expect(find.textContaining('完成任务时须依次填写提交编号、改动内容、验证、未覆盖与注意事项。$teamRuleChecked'), findsOneWidget);

      await _tap(tester, find.text('启用推荐规则'));
      await tester.pump();
      expect(find.text('正在保存…'), findsOneWidget);
      expect(_lastRules(api), TeamRules.recommended().raw);
      expect(_lastRules(api).containsKey('resources'), isFalse);

      gate.complete();
      await tester.pump();
      await tester.pump();
      expect(find.text('已保存'), findsOneWidget);
      expect(find.text('当前团队沿用默认规则'), findsNothing);
      await tester.pump(const Duration(seconds: 7));
      expect(find.text('更改自动保存'), findsOneWidget);
    });

    testWidgets('旧团队切换开关：送出的规则不含 resources，只改这一栏', (tester) async {
      await phone(tester);
      final api = _Api(_team(rules: null, effective: TeamRules.legacy().raw));
      final controller = await _controller(tester, api);
      await tester.pumpWidget(wrap(TeamRulesPage(controller: controller), Brightness.light));
      await tester.pump();
      await _tap(tester, find.text('不推送到远程仓库'));
      await tester.pump();
      await tester.pump();
      expect(api.patches, hasLength(1));
      expect(_lastRules(api).containsKey('resources'), isFalse);
      expect(_lastRules(api), TeamRules.legacy().withGitNoPush(true).raw);
      await tester.pump(const Duration(seconds: 7));
    });

    testWidgets('开关与选项按下就保存：不认得的栏位原样送回', (tester) async {
      await _desktop(tester);
      final api = _Api(_team(rules: _stored(), effective: _stored(), version: 1));
      final controller = await _controller(tester, api);
      await tester.pumpWidget(wrap(TeamRulesPage(controller: controller), Brightness.dark));
      await tester.pump();
      expect(find.text('当前团队沿用默认规则'), findsNothing);

      await _tap(tester, find.text('按固定格式汇报'));
      await tester.pump();
      await tester.pump();
      expect(api.patches, hasLength(1));
      final sent = _lastRules(api);
      expect((sent['report']! as Map)['structured'], isFalse);
      expect(sent['future'], {'x': 1});
      expect(sent['queue'], {'detectDirectSsh': false});

      await _tap(tester, find.text('只修改负责的文件'));
      await tester.pump();
      await tester.pump();
      expect((_lastRules(api)['batch']! as Map)['fileOwnership'], 'warn');
      expect((_lastRules(api)['report']! as Map)['structured'], isFalse, reason: '前一次的修改也在');

      await _tap(tester, find.text('30 分钟'));
      await tester.pump();
      await tester.pump();
      expect((_lastRules(api)['heartbeat']! as Map)['progressMinutes'], 30);
      expect(find.text('已保存'), findsOneWidget);
      await tester.pump(const Duration(seconds: 7));
    });

    testWidgets('文字栏停顿不保存、不改写正在输入的字；按回车或离开栏位才保存', (tester) async {
      await phone(tester);
      final api = _Api(_team(rules: _stored(), effective: _stored(), version: 1));
      final controller = await _controller(tester, api);
      await tester.pumpWidget(wrap(TeamRulesPage(controller: controller), Brightness.light));
      await tester.pump();

      final branches = _field('受保护的分支');
      await tester.ensureVisible(branches);
      await tester.tap(branches);
      await tester.enterText(branches, 'main, ');
      await tester.pump(const Duration(seconds: 2));
      expect(api.patches, isEmpty, reason: '停顿不保存');
      expect(tester.widget<EditableText>(branches).controller.text, 'main, ');

      await tester.enterText(branches, 'main, bad..name');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(api.patches, isEmpty, reason: '格式有误');
      expect(find.text('分支名称「bad..name」格式有误'), findsOneWidget);

      await tester.enterText(branches, 'main, release');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      await tester.pump();
      expect(api.patches, hasLength(1));
      expect((_lastRules(api)['git']! as Map)['protect'], ['main', 'release']);
      expect(tester.widget<EditableText>(branches).controller.text, 'main, release');

      // 作者只填名稱：離開欄位時寫原因、不保存；兩項都填好、離開欄位才保存。
      final name = _field('提交作者名称');
      final email = _field('提交作者邮箱');
      await tester.ensureVisible(name);
      await tester.tap(name);
      await tester.enterText(name, 'Your Name');
      await _leave(tester);
      expect(api.patches, hasLength(1));
      expect(find.text('请输入作者邮箱'), findsOneWidget);
      await tester.ensureVisible(email);
      await tester.tap(email);
      await tester.enterText(email, 'n@example.com');
      await tester.pump(const Duration(seconds: 2));
      expect(api.patches, hasLength(1), reason: '还在输入');
      await _leave(tester);
      expect(api.patches, hasLength(2));
      expect((_lastRules(api)['git']! as Map)['author'], {'name': 'Your Name', 'email': 'n@example.com'});
      expect((_lastRules(api)['git']! as Map)['protect'], ['main', 'release'], reason: '前一次存的分支还在');
      await tester.pump(const Duration(seconds: 7));
    });

    testWidgets('团队守则：回车是换行，停顿不保存、不删换行；离开栏位才保存一次', (tester) async {
      await phone(tester);
      final api = _Api(_team(rules: _stored(), effective: _stored(), version: 1));
      final controller = await _controller(tester, api);
      await tester.pumpWidget(wrap(TeamRulesPage(controller: controller), Brightness.light));
      await tester.pump();

      final notes = _field('团队守则');
      await tester.ensureVisible(notes);
      await tester.tap(notes);
      await tester.enterText(notes, '第一条：只写功能。\n');
      await tester.pump(const Duration(seconds: 2));
      expect(api.patches, isEmpty);
      expect(tester.widget<EditableText>(notes).controller.text, '第一条：只写功能。\n');
      await tester.enterText(notes, '第一条：只写功能。\n第二条：汇报写明验证。');
      await tester.pump(const Duration(seconds: 2));
      expect(api.patches, isEmpty);
      await _leave(tester);
      expect(api.patches, hasLength(1));
      expect(_lastRules(api)['notes'], '第一条：只写功能。\n第二条：汇报写明验证。');
      await tester.pump(const Duration(seconds: 7));
    });

    testWidgets('拼音组字到一半离开栏位：照样保存这一栏（失焦即结束组字），状态列写正在保存', (tester) async {
      await phone(tester);
      final gate = Completer<void>();
      late final _Api api;
      api = _Api(
        _team(rules: _stored(), effective: _stored(), version: 1),
        onPatch: (body) async {
          await gate.future;
          api.team = {...api.team, 'rules': body['rules'], 'effectiveRules': body['rules'], 'rulesVersion': 2};
          return api.team;
        },
      );
      final controller = await _controller(tester, api);
      await tester.pumpWidget(wrap(TeamRulesPage(controller: controller), Brightness.light));
      await tester.pump();

      final notes = _field('团队守则');
      await tester.ensureVisible(notes);
      await tester.tap(notes);
      await tester.pump();
      // 「提交信息 shi」的後三個字還在組字中（尚未選字）。
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: '提交信息 shi',
          selection: TextSelection.collapsed(offset: 8),
          composing: TextRange(start: 5, end: 8),
        ),
      );
      await tester.pump();
      expect(api.patches, isEmpty, reason: '组字中、尚未离开栏位不保存');
      await _leave(tester);
      expect(api.patches, hasLength(1));
      expect(_lastRules(api)['notes'], '提交信息 shi');
      expect(find.text('正在保存…'), findsOneWidget);
      gate.complete();
      await tester.pump();
      await tester.pump();
      expect(find.text('已保存'), findsOneWidget);
      await tester.pump(const Duration(seconds: 7));
    });

    testWidgets('旧团队在守则打字后点「启用推荐规则」：不清空守则', (tester) async {
      await phone(tester);
      // 一、守則剛離開欄位、正在保存時按下：不再送一份空的推薦規則（存好之後規則已啟用、按鈕收起）。
      final gate = Completer<void>();
      late final _Api api;
      api = _Api(
        _team(rules: null, effective: TeamRules.legacy().raw),
        onPatch: (body) async {
          await gate.future;
          api.team = {...api.team, 'rules': body['rules'], 'effectiveRules': body['rules'], 'rulesVersion': 1};
          return api.team;
        },
      );
      final controller = await _controller(tester, api);
      await tester.pumpWidget(wrap(TeamRulesPage(controller: controller), Brightness.light));
      await tester.pump();
      final notes = _field('团队守则');
      await tester.ensureVisible(notes);
      await tester.tap(notes);
      await tester.enterText(notes, '提交信息只写功能');
      await _leave(tester);
      expect(api.patches, hasLength(1));
      if (find.text('启用推荐规则').evaluate().isNotEmpty) {
        await _tap(tester, find.text('启用推荐规则'));
        await tester.pump();
      }
      expect(api.patches, hasLength(1), reason: '正在保存时不再送推荐规则');
      gate.complete();
      await tester.pump();
      await tester.pump();
      expect(_lastRules(api)['notes'], '提交信息只写功能');
      expect(find.text('启用推荐规则'), findsNothing);
      await tester.pump(const Duration(seconds: 7));

      // 二、還在守則欄裡（尚未離開）就按下：送出的推薦規則帶著已打的守則。
      final api2 = _Api(_team(rules: null, effective: TeamRules.legacy().raw));
      final controller2 = await _controller(tester, api2);
      await tester.pumpWidget(wrap(TeamRulesPage(controller: controller2), Brightness.light));
      await tester.pump();
      await tester.ensureVisible(_field('团队守则'));
      await tester.tap(_field('团队守则'));
      await tester.enterText(_field('团队守则'), '汇报写明验证');
      await tester.pump();
      await _tap(tester, find.text('启用推荐规则'));
      await tester.pump();
      await tester.pump();
      expect(api2.patches, isNotEmpty);
      for (final patch in api2.patches) {
        expect(((patch['rules']! as Map)['notes']), '汇报写明验证', reason: '每一份都带着已打的守则');
      }
      expect(tester.widget<EditableText>(_field('团队守则')).controller.text, '汇报写明验证');
      await tester.pump(const Duration(seconds: 7));
    });

    testWidgets('从侧栏团队菜单打开（不自动读取）：收到推送时重读，保存不盖掉其他窗口的修改', (tester) async {
      await phone(tester);
      final api = _Api(_team(rules: _stored(), effective: _stored(), version: 1));
      final space = _Space(api);
      final controller = TeamController(space: space, teamId: 'team_1', autoLoad: false);
      addTearDown(() {
        controller.dispose();
        space.dispose();
      });
      // 「团队设置与归档」打開時讀一次（見 team_sheets.dart）。
      await tester.runAsync(() => controller.refresh());
      await tester.pumpWidget(wrap(TeamRulesPage(controller: controller), Brightness.light));
      await tester.pump();
      final before = api.gets;

      // 另一個視窗改了團隊守則；執行內核推送新的團隊摘要。
      api.team = _team(rules: {..._stored(), 'notes': '另一个窗口写的守则'}, effective: _stored(), version: 2, lastSeq: 5);
      await tester.runAsync(() async {
        space.putTeam(TeamSummary.fromJson(api.team, server: space.group));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pump();
      expect(api.gets, greaterThan(before), reason: '规则页开着时跟着推送重读');
      expect(tester.widget<EditableText>(_field('团队守则')).controller.text, '另一个窗口写的守则');

      await _tap(tester, find.text('不推送到远程仓库'));
      await tester.pump();
      await tester.pump();
      expect(_lastRules(api)['notes'], '另一个窗口写的守则');
      expect((_lastRules(api)['git']! as Map)['noPush'], isTrue);
      await tester.pump(const Duration(seconds: 7));
    });

    testWidgets('手机上键盘升起：聚焦的栏位与守则游标所在的行在键盘上方，其余内容仍可卷动，键盘收起后恢复', (tester) async {
      await phone(tester);
      addTearDown(tester.view.resetViewInsets);
      final api = _Api(_team(rules: _stored(), effective: _stored(), version: 1));
      final controller = await _controller(tester, api);
      await tester.pumpWidget(wrap(TeamRulesPage(controller: controller), Brightness.light));
      await tester.pump();
      final screen = tester.view.physicalSize / tester.view.devicePixelRatio;
      final scroll = find.byType(SingleChildScrollView).first;
      final fullHeight = tester.getSize(scroll).height;
      const keyboard = 340.0;

      // 把欄位捲到畫面底部附近（鍵盤升起後會被蓋住的地方）再點。
      Future<void> nearBottom(Finder field) async {
        unawaited(Scrollable.ensureVisible(tester.element(field), alignment: 0.95));
        await tester.pumpAndSettle();
        expect(tester.getRect(field).bottom, greaterThan(screen.height - keyboard), reason: '点之前在会被键盘盖住的位置');
      }

      Future<void> raiseKeyboard() async {
        tester.view.viewInsets = FakeViewPadding(bottom: keyboard * tester.view.devicePixelRatio);
        await tester.pumpAndSettle();
      }

      Future<void> lowerKeyboard() async {
        tester.view.resetViewInsets();
        await tester.pumpAndSettle();
      }

      // 單行欄：「受保护的分支」。
      final branches = _field('受保护的分支');
      await nearBottom(branches);
      await tester.tap(branches);
      await raiseKeyboard();
      expect(tester.getSize(scroll).height, closeTo(fullHeight - keyboard, 1), reason: '卷动区的底停在键盘上缘');
      final rect = tester.getRect(branches);
      expect(rect.top, greaterThanOrEqualTo(0));
      expect(rect.bottom, lessThanOrEqualTo(screen.height - keyboard));
      await _leave(tester);
      await lowerKeyboard();
      expect(tester.getSize(scroll).height, closeTo(fullHeight, 1), reason: '键盘收起后恢复');

      // 多行欄：團隊守則打了多行，游標所在的行（最後一行）在鍵盤上方。
      final notes = _field('团队守则');
      await nearBottom(notes);
      await tester.tap(notes);
      await raiseKeyboard();
      await tester.enterText(notes, List.generate(8, (i) => '第${i + 1}条：提交信息只写功能与改动。').join('\n'));
      await tester.pumpAndSettle();
      final editable = tester.state<EditableTextState>(notes).renderEditable;
      final caret = editable.getLocalRectForCaret(TextPosition(offset: editable.text!.toPlainText().length));
      final caretBottom = editable.localToGlobal(caret.bottomLeft).dy;
      expect(caretBottom, lessThanOrEqualTo(screen.height - keyboard), reason: '游标所在的行在键盘上方');
      expect(tester.getRect(notes).bottom, lessThanOrEqualTo(screen.height - keyboard + 1), reason: '整栏在键盘上方');
      expect(editable.localToGlobal(caret.topLeft).dy, greaterThanOrEqualTo(0));

      // 鍵盤在時其餘內容仍可捲動：捲回頂端看得到狀態列。
      await tester.drag(scroll, const Offset(0, 3000));
      await tester.pumpAndSettle();
      expect(tester.getRect(find.text('验证与分批')).top, greaterThanOrEqualTo(0));
      await _leave(tester);
      await lowerKeyboard();
      await tester.pump(const Duration(seconds: 7));
    });

    testWidgets('保存失败：写「保存失败：」与执行内核的原因', (tester) async {
      await phone(tester);
      final api = _Api(
        _team(rules: _stored(), effective: _stored(), version: 1),
        onPatch: (_) async => throw const ApiError('团队规则：分支名称格式有误', 400),
      );
      final controller = await _controller(tester, api);
      await tester.pumpWidget(wrap(TeamRulesPage(controller: controller), Brightness.light));
      await tester.pump();
      await _tap(tester, find.text('不推送到远程仓库'));
      await tester.pump();
      await tester.pump();
      expect(find.text('保存失败：团队规则：分支名称格式有误'), findsOneWidget);
      expect(controller.rules!.stored!.gitNoPush, isFalse, reason: '没存进去');
    });

    testWidgets('团队设置与归档：旧的执行内核写「当前执行内核不支持」；支持时显示现况并打开规则页', (tester) async {
      await _desktop(tester);
      final old = _Api(_team());
      final oldController = await _controller(tester, old);
      await tester.pumpWidget(
        wrap(
          TeamManageSheet(controller: oldController, summary: oldController.summary!, onArchived: (_) {}),
          Brightness.light,
        ),
      );
      await tester.pump();
      expect(oldController.rulesKnown, isTrue);
      expect(find.text('当前执行内核不支持'), findsOneWidget);
      await _tap(tester, find.text('团队规则'));
      await tester.pumpAndSettle();
      expect(find.text('当前团队沿用默认规则'), findsNothing);

      final api = _Api(_team(rules: null, effective: TeamRules.legacy().raw));
      final controller = await _controller(tester, api);
      await tester.pumpWidget(
        wrap(
          TeamManageSheet(controller: controller, summary: controller.summary!, onArchived: (_) {}),
          Brightness.light,
        ),
      );
      await tester.pump();
      expect(find.text('沿用默认规则'), findsOneWidget);
      await _tap(tester, find.text('团队规则'));
      await tester.pumpAndSettle();
      expect(find.text('当前团队沿用默认规则'), findsOneWidget);
      expect(find.text('启用推荐规则'), findsOneWidget);
    });
  });
}
