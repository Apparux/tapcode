// 需求流程圖與時間線何時讀取（state/team_flow_diagram.dart、state/team_timeline.dart）：連線正常時不定時讀取，只在推送有變動、
// 重新連線、畫面重新可見、上一次讀取失敗時讀；停著不動時經過時間由本地推進。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Brightness, MaterialApp, ThemeData;
import 'package:tap_code/api/api.dart' show ApiError;
import 'package:tap_code/api/events.dart' show Link;
import 'package:tap_code/logic/team_flow_diagram.dart';
import 'package:tap_code/pages/team/team_flow_diagram.dart';
import 'package:tap_code/pages/team/team_timeline.dart';
import 'package:tap_code/state/team_flow_diagram.dart';
import 'package:tap_code/state/team_timeline.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/float_portal.dart' show FloatHost;
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'flutter_test_config.dart' show testSans;
import 'reconnect_test.dart' show FakeApi;

const _minute = Duration(minutes: 1);

/// 流程圖的假接口：[revision] 是執行內核目前的修訂號，`asOf` 是伺服器讀取當下的時刻（比本機慢 [behind]）。
class _Diagram {
  final requests = <String?>[];
  var revision = 100;
  Duration behind = const Duration(hours: 3);
  ApiError? failure;
  Completer<void>? hold;

  late final controller = TeamFlowDiagramController(api: FakeApi(), teamId: 't1', fetcher: _fetch);

  Future<Map<String, Object?>> _fetch({required String teamId, String? requirementId, required int ended}) async {
    requests.add(requirementId);
    if (hold case final wait?) await wait.future;
    if (failure case final error?) throw error;
    return {
      'schema': 1,
      'teamId': 't1',
      'revision': revision,
      'asOf': clock.now().subtract(behind).millisecondsSinceEpoch,
      'pendingCount': 0,
      'members': const <Object?>[],
      'requirements': const <Object?>[],
      'ended': {'total': 0, 'items': const <Object?>[]},
    };
  }

  /// 執行內核有變動並推送新的摘要。
  void push({int seq = 1}) => controller.noteTeam(lastSeq: seq, revision: ++revision);
}

Widget _app(Widget child) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: Brightness.light),
  builder: (context, inner) => MediaQuery(
    data: MediaQuery.of(context).copyWith(disableAnimations: true),
    child: UiScale(
      touch: false,
      child: ViewPrefs(
        data: ViewPrefsData.defaults(touch: false, weaveCloth: false),
        child: TapThemeScope(
          brightness: Brightness.light,
          pack: null,
          child: FloatHost(child: inner!),
        ),
      ),
    ),
  ),
  home: SingleChildScrollView(child: child),
);

void main() {
  group('需求流程图', () {
    Future<_Diagram> open(WidgetTester tester) async {
      final diagram = _Diagram();
      addTearDown(diagram.controller.dispose);
      diagram.controller
        ..noteTeam(lastSeq: 1, revision: 100)
        ..setVisible(true);
      await tester.pump();
      expect(diagram.requests, hasLength(1));
      return diagram;
    }

    testWidgets('静置时不读取，经过时间照样每分钟推进', (tester) async {
      final diagram = await open(tester);
      final first = diagram.controller.snapshot!.asOf;
      var notified = 0;
      diagram.controller.addListener(() => notified++);
      await tester.pump(_minute);
      expect(diagram.controller.snapshot!.asOf, first + 60000);
      for (var n = 0; n < 9; n++) {
        await tester.pump(_minute);
      }
      expect(diagram.requests, hasLength(1), reason: '没有变动时不发送请求');
      expect(notified, 10);
      expect(diagram.controller.snapshot!.asOf, first + 600000, reason: '以执行内核的时刻加上本地经过的时间计算，不受本机时钟影响');
      expect(diagram.controller.isStaleOrOffline, isFalse, reason: '没有变动就不是未同步');
      expect(diagram.controller.actionsDisabled, isFalse);
      diagram.controller.setVisible(false);
    });

    testWidgets('推送有变动时读取一次；读取途中又有变动，读完后只再读一次', (tester) async {
      final diagram = await open(tester);
      await tester.pump(_minute * 5);
      diagram
        ..push(seq: 2)
        ..push(seq: 3);
      await tester.pump(const Duration(milliseconds: 350));
      expect(diagram.requests, hasLength(2), reason: '连续的变动合并成一次');
      expect(diagram.controller.snapshot!.revision, diagram.revision);

      // 推進過的 `asOf` 不參與新舊比較：同一修訂號的新快照仍要換上。
      final before = diagram.controller.snapshot!.asOf;
      await tester.pump(_minute * 5);
      diagram.behind += const Duration(minutes: 2);
      await diagram.controller.load();
      expect(diagram.controller.snapshot!.asOf, closeTo(before + 3 * 60000, 1000));

      diagram.hold = Completer<void>();
      diagram.push(seq: 4);
      await tester.pump(const Duration(milliseconds: 350));
      final during = diagram.requests.length;
      diagram
        ..push(seq: 5)
        ..push(seq: 6);
      await tester.pump(const Duration(seconds: 2));
      expect(diagram.requests, hasLength(during));
      diagram.hold!.complete();
      diagram.hold = null;
      await tester.pump(const Duration(seconds: 1));
      expect(diagram.requests, hasLength(during + 1));
      diagram.controller.setVisible(false);
    });

    testWidgets('第一次推送比手上的新时读取；相同时不读取', (tester) async {
      final diagram = _Diagram();
      addTearDown(diagram.controller.dispose);
      diagram.controller.setVisible(true);
      await tester.pump();
      expect(diagram.requests, hasLength(1));
      diagram.controller.noteTeam(lastSeq: 5, revision: 100);
      await tester.pump(const Duration(seconds: 1));
      expect(diagram.requests, hasLength(1));

      final late = _Diagram();
      addTearDown(late.controller.dispose);
      late.controller.setVisible(true);
      await tester.pump();
      late.push();
      await tester.pump(const Duration(seconds: 1));
      expect(late.requests, hasLength(2), reason: '读取之后、第一次推送之前的变动不会再推送一次');
      diagram.controller.setVisible(false);
      late.controller.setVisible(false);
    });

    testWidgets('断线时停在最后同步的时刻，重新连接后读取一次', (tester) async {
      final diagram = await open(tester);
      await tester.pump(_minute);
      final at = diagram.controller.snapshot!.asOf;
      diagram.controller.noteLink(Link.offline);
      await tester.pump(_minute * 5);
      expect(diagram.requests, hasLength(1));
      expect(diagram.controller.snapshot!.asOf, at);
      expect(diagram.controller.actionsDisabled, isTrue);
      diagram.controller.noteLink(Link.online);
      await tester.pump();
      expect(diagram.requests, hasLength(2));
      expect(diagram.controller.snapshot!.asOf, at + 5 * 60000);
      diagram.controller.setVisible(false);
    });

    testWidgets('离开画面时不读取也不推进；回来时有变动或离开较久才读取', (tester) async {
      final diagram = await open(tester);
      diagram.controller.setVisible(false);
      await tester.pump(const Duration(seconds: 30));
      diagram.controller.setVisible(true);
      await tester.pump();
      expect(diagram.requests, hasLength(1), reason: '刚离开又回来、没有变动');

      diagram.controller.setVisible(false);
      diagram.push(seq: 2);
      await tester.pump(const Duration(seconds: 5));
      expect(diagram.requests, hasLength(1));
      diagram.controller.setVisible(true);
      await tester.pump();
      expect(diagram.requests, hasLength(2), reason: '离开期间有变动');

      diagram.controller.setVisible(false);
      await tester.pump(_minute * 10);
      expect(diagram.requests, hasLength(2));
      diagram.controller.setVisible(true);
      expect(diagram.controller.isStale, isFalse, reason: '回来时先显示手上的内容，不闪现未同步提示');
      await tester.pump();
      expect(diagram.requests, hasLength(3), reason: '离开较久，重新可见时读取一次');
      diagram.controller.setVisible(false);
    });

    testWidgets('读取失败后每分钟重试到成功；没有权限时不重试', (tester) async {
      final diagram = await open(tester);
      diagram
        ..failure = const ApiError('数据库忙碌', 500)
        ..push(seq: 2);
      await tester.pump(const Duration(milliseconds: 350));
      expect(diagram.controller.error, isNotNull);
      expect(diagram.requests, hasLength(2));
      await tester.pump(_minute);
      expect(diagram.requests, hasLength(3));
      diagram.failure = null;
      await tester.pump(_minute);
      expect(diagram.requests, hasLength(4));
      expect(diagram.controller.error, isNull);
      await tester.pump(_minute * 3);
      expect(diagram.requests, hasLength(4), reason: '成功之后不再读取');

      diagram
        ..failure = const ApiError('没有权限', 403)
        ..push(seq: 3);
      await tester.pump(const Duration(milliseconds: 350));
      expect(diagram.controller.unauthorized, isTrue);
      await tester.pump(_minute * 3);
      expect(diagram.requests, hasLength(5));
      diagram.controller.setVisible(false);
    });

    testWidgets('有变动却超过 60 秒没有结果时标示尚未同步', (tester) async {
      final samples = (jsonDecode(File('test/fixtures/team_flow_samples.json').readAsStringSync()) as Map)
          .cast<String, Object?>();
      final hold = Completer<Map<String, Object?>>();
      var asked = 0;
      final controller = TeamFlowDiagramController(
        api: FakeApi(),
        teamId: 'demo',
        initialSnapshot: FlowDiagramSnapshot.fromJson((samples['b']! as Map).cast<String, Object?>()),
        fetcher: ({required teamId, requirementId, required ended}) {
          asked++;
          return hold.future;
        },
      );
      addTearDown(controller.dispose);
      await tester.binding.setSurfaceSize(const Size(1280, 860));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      controller.noteTeam(lastSeq: 1, revision: 1);
      await tester.pumpWidget(
        _app(
          SizedBox(
            width: 1280,
            height: 800,
            child: TeamFlowDiagramView(controller: controller, visible: true, utcOffsetMinutes: 480),
          ),
        ),
      );
      await tester.pump(_minute * 3);
      expect(find.text('有新的进度尚未同步'), findsNothing);
      final wasAsked = asked;
      controller.noteTeam(lastSeq: 2, revision: 999);
      await tester.pump(const Duration(milliseconds: 350));
      expect(asked, wasAsked + 1);
      await tester.pump(_minute * 2);
      expect(find.text('有新的进度尚未同步'), findsOneWidget);
      expect(controller.actionsDisabled, isTrue);
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('时间线', () {
    ({FakeApi api, TeamTimelineController controller, void Function() push}) timeline() {
      var revision = 10;
      final started = clock.now().subtract(const Duration(minutes: 5)).millisecondsSinceEpoch;
      final api = FakeApi()
        ..answer = (_, _) {
          final now = clock.now().millisecondsSinceEpoch;
          return {
            'schema': 1,
            'teamId': 't1',
            'asOf': now,
            'revision': revision,
            'lastSeq': 1,
            'from': now - 86400000,
            'to': now,
            'truncated': false,
            'members': [
              {'sessionId': 's_be', 'name': '后端开发', 'agent': 'codex', 'role': 'member', 'colorIndex': 0, 'left': false},
            ],
            'segments': [
              {
                'id': 'seg1',
                'sessionId': 's_be',
                'taskId': 'task1',
                'taskCode': 'T1',
                'title': '登录接口',
                'start': started,
                'end': null,
                'open': true,
                'taskStatus': 'running',
              },
            ],
            'waits': const <Object?>[],
            'verifies': const <Object?>[],
            'marks': const <Object?>[],
          };
        };
      final controller = TeamTimelineController(api: api, teamId: 't1');
      addTearDown(controller.dispose);
      return (api: api, controller: controller, push: () => controller.noteTeam(revision: ++revision));
    }

    testWidgets('静置时不读取，「已进行」由本地推进；推送有变动才读取', (tester) async {
      final (:api, :controller, :push) = timeline();
      controller.noteTeam(lastSeq: 1, revision: 10);
      await tester.pumpWidget(_app(TeamTimelineView(controller: controller, visible: true, wide: true)));
      await tester.pump();
      expect(api.requests, hasLength(1));
      expect(find.textContaining('已进行 5 分钟'), findsOneWidget);
      for (var n = 0; n < 3; n++) {
        await tester.pump(_minute);
        await tester.pump();
      }
      expect(find.textContaining('已进行 8 分钟'), findsOneWidget);
      expect(api.requests, hasLength(1));
      expect(find.byKey(const ValueKey('team-timeline-status-banner')), findsNothing);

      push();
      await tester.pump(const Duration(milliseconds: 350));
      expect(api.requests, hasLength(2));
      await tester.pump(_minute * 5);
      expect(api.requests, hasLength(2));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('断线后不再推进，重新连接时读取；读取失败后每分钟重试', (tester) async {
      final (:api, :controller, :push) = timeline();
      controller.noteTeam(lastSeq: 1, revision: 10);
      await tester.pumpWidget(_app(TeamTimelineView(controller: controller, visible: true, wide: true)));
      await tester.pump();
      controller.noteLink(Link.offline);
      await tester.pump(_minute * 3);
      expect(api.requests, hasLength(1));
      controller.noteLink(Link.online);
      await tester.pump();
      expect(api.requests, hasLength(2));

      final answer = api.answer;
      api.answer = (_, _) => const ApiError('数据库忙碌', 500);
      push();
      await tester.pump(const Duration(seconds: 6));
      expect(api.requests, hasLength(3));
      expect(find.textContaining('读取失败'), findsOneWidget);
      api.answer = answer;
      await tester.pump(_minute);
      await tester.pump();
      expect(api.requests, hasLength(4));
      expect(find.textContaining('读取失败'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });
  });
}
