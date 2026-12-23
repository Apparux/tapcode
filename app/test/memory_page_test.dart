// 「内存管理」設定頁、成員記憶體上限（member_limits.v1）、白話換算說明與「这些设置如何起作用」說明頁測試。
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/pages/settings/memory_page.dart';
import 'package:tap_code/pages/settings/settings.dart';
import 'package:tap_code/state/member_limits.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'login_test.dart' show phone;
import 'settings_test.dart' show FakeWorkspace, fakeInfo;

const int _total58Gib = 6227702579; // 約 5.8 GiB

Map<String, Object?> _guardPayload({
  int totalBytes = _total58Gib,
  int availableBytes = 2500000000,
  bool writable = true,
}) => {
  'supported': true,
  'reason': null,
  'requestedMode': 'auto',
  'effectiveMode': 'auto',
  'revision': 1,
  'effectiveRevision': 1,
  'thresholds': {
    'availablePercent': 8,
    'capMib': 1024,
    'psiSomePercent': 25,
    'psiFullPercent': 10,
    'durationSec': 15,
    'pressureDurationSec': 10,
  },
  'capabilities': {
    'supported': true,
    'psi': true,
    'pidfd': true,
    'commandClassification': {
      'supported': true,
      'plugins': [
        {'plugin': 'claude', 'version': '2.1.321'},
      ],
    },
    'isolatedWorkloads': false,
    'auto': true,
    'partialNotifyOnly': false,
    'guardReady': true,
    'writable': writable,
  },
  'sample': {
    'totalBytes': totalBytes,
    'availableBytes': availableBytes,
    'psiSomeAvg10': 2.5,
    'psiFullAvg10': 0.0,
    'at': 1700000000000,
  },
  'lastIncident': {
    'incidentId': 'inc-1',
    'at': 1700000000000,
    'outcome': 'killed',
    'processName': 'python3',
    'rssBytes': 1600 * 1024 * 1024,
    'triggerReason': 'pressure',
    'availableBytes': 700 * 1024 * 1024,
    'thresholdBytes': 475 * 1024 * 1024,
    'psiSomeAvg10': 28.0,
    'psiFullAvg10': 11.0,
    'action': 'term_exited',
  },
};

Map<String, Object?> _memberLimitsView({
  Map<String, Object?>? settings,
  int? memTotal = _total58Gib,
  String capability = 'cgroup',
  bool? wakeCheck = true,
  String? reason,
  bool writable = true,
}) {
  final parsed = MemberLimitsSettings.fromJson(settings);
  final effective = parsed.effectiveFor(memTotal);
  return {
    'settings': parsed.toJson(),
    'effective': memTotal == null
        ? null
        : {
            'membersMemoryMax': effective.membersMemoryMax,
            'memberMemoryMax': effective.memberMemoryMax,
            'memberSwapMax': effective.memberSwapMax,
            'wakeMinAvailable': effective.wakeMinAvailable,
            'maxAwakeMembers': effective.maxAwakeMembers,
          },
    'memTotal': memTotal,
    'capability': capability,
    'wakeCheck': ?wakeCheck,
    'reason': ?reason,
    'writable': writable,
  };
}

Widget _hostApp(Widget child, {bool desktop = true}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, inner) => UiScale(
    touch: !desktop,
    child: TapThemeScope(brightness: Brightness.light, child: inner!),
  ),
  home: Scaffold(body: SingleChildScrollView(child: child)),
);

void main() {
  group('成員記憶體上限模型、換算與欄位驗證', () {
    test('auto 算法與後端 server/src/teams/member_limits.rs 一致並保留未知擴充欄位', () {
      const defaults = MemberLimitsSettings();
      final effective = defaults.effectiveFor(_total58Gib);
      expect(effective.membersMemoryMax, (_total58Gib ~/ 100) * 45);
      expect(effective.memberMemoryMax, _total58Gib ~/ 4);
      expect(effective.memberSwapMax, 0);
      expect(effective.wakeMinAvailable, ((_total58Gib ~/ 4) ~/ 4) * 3);
      expect(effective.maxAwakeMembers, isNull);

      expect(formatAutoLimitLabel(effective.membersMemoryMax), '自动（2.6 GB）');
      expect(formatAutoLimitLabel(effective.memberMemoryMax), '自动（1.4 GB）');
      expect(formatAutoLimitLabel(effective.wakeMinAvailable), '自动（1.1 GB）');

      final withExtra = MemberLimitsSettings.fromJson({
        'membersMemoryMax': 'auto',
        'memberMemoryMax': 2048 * memberLimitMib,
        'memberSwapMax': 0,
        'wakeMinAvailable': null,
        'maxAwakeMembers': 4,
        'memberTmpdir': '.tap-code/tmp',
      });
      final serialized = withExtra.toJson();
      expect(serialized['memberTmpdir'], '.tap-code/tmp');
      expect(serialized['memberMemoryMax'], 2048 * memberLimitMib);
      expect(serialized['wakeMinAvailable'], isNull);
      expect(serialized['maxAwakeMembers'], 4);
    });

    test('欄位上下限與每人不高於合計驗證', () {
      expect(
        validateMemberLimitsFields(
          const MemberLimitsSettings(memberMemoryMax: MemberLimitValue.bytes(32 * memberLimitMib)),
        ),
        containsPair('memberMemoryMax', '每人上限应在 64 MB 至 1 TB 之间'),
      );
      expect(
        validateMemberLimitsFields(
          const MemberLimitsSettings(
            membersMemoryMax: MemberLimitValue.bytes(1024 * memberLimitMib),
            memberMemoryMax: MemberLimitValue.bytes(2048 * memberLimitMib),
          ),
        ),
        containsPair('memberMemoryMax', '每人上限不能高于成员合计上限'),
      );
      expect(
        validateMemberLimitsFields(const MemberLimitsSettings(maxAwakeMembers: 0)),
        containsPair('maxAwakeMembers', '最多同时醒着的成员数应为 1 至 64'),
      );
      expect(
        validateMemberLimitsFields(const MemberLimitsSettings(maxAwakeMembers: 65)),
        containsPair('maxAwakeMembers', '最多同时醒着的成员数应为 1 至 64'),
      );
    });

    test('supportsMemberLimits 與 MemberLimitsView 解析 wakeCheck 與 reason，缺 wakeCheck 欄位時預設 false', () {
      expect(supportsMemberLimits(null), isFalse);
      expect(supportsMemberLimits(const {}), isFalse);
      expect(supportsMemberLimits(const {'memberLimits': 'none'}), isTrue);
      expect(supportsMemberLimits(const {'memberLimits': 'cgroup'}), isTrue);
      expect(supportsMemberLimits(const {'memberLimits': 'poll'}), isTrue);
      expect(supportsMemberLimits(const {'memberLimits': true}), isTrue);

      final legacy = MemberLimitsView.fromJson(_memberLimitsView(capability: 'none', wakeCheck: null));
      expect(legacy.capability, 'none');
      expect(legacy.wakeCheck, isFalse);
      expect(legacy.reason, isNull);

      final wakeOnly = MemberLimitsView.fromJson(
        _memberLimitsView(capability: 'none', wakeCheck: true, reason: '已由 TAP_CODE_MEMBER_LIMITS=off 关闭'),
      );
      expect(wakeOnly.capability, 'none');
      expect(wakeOnly.wakeCheck, isTrue);
      expect(wakeOnly.reason, '已由 TAP_CODE_MEMBER_LIMITS=off 关闭');
    });
  });

  group('MemberLimitsSection 讀寫、自動保存、唯讀與舊後端降級', () {
    testWidgets('顯示自动換算值與本機白話說明，切換檔位與輸入數字自動 PUT 保存，狀態列顯示正在保存與已保存', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      Map<String, Object?> stored = const MemberLimitsSettings().toJson();
      final putCalls = <Map<String, Object?>>[];
      Completer<void>? holdPut;

      final api = _FakeAsyncApi((method, path, body) async {
        if (method == 'GET' && path == '/system/member-limits') {
          return _memberLimitsView(settings: stored);
        }
        if (method == 'PUT' && path == '/system/member-limits') {
          final map = (body! as Map).cast<String, Object?>();
          putCalls.add(map);
          final gate = holdPut;
          holdPut = null;
          if (gate != null) await gate.future;
          stored = map;
          return _memberLimitsView(settings: stored);
        }
        throw const ApiError('not found', 404);
      });

      await tester.pumpWidget(_hostApp(MemberLimitsSection(api: api)));
      await tester.pumpAndSettle();

      // 顯示自动換算值與本機 5.8 GB 白話說明。
      expect(find.text('自动（2.6 GB）'), findsOneWidget);
      expect(find.text('自动（1.4 GB）'), findsOneWidget);
      expect(find.text('自动（1.1 GB）'), findsOneWidget);
      expect(find.text('禁用（0 MB）'), findsOneWidget);
      expect(find.textContaining('本机 5.8 GB，自动按 45% 计算约 2.6 GB'), findsOneWidget);

      // 切換「最多同时醒着的成员数」到「限制人数」，觀察「正在保存…」再收斂為「已保存」。
      final gate = Completer<void>();
      holdPut = gate;
      await tester.tap(find.bySemanticsLabel('最多同时醒着的成员数：限制人数'));
      await tester.pump();
      expect(find.text('正在保存…'), findsOneWidget);
      expect(putCalls, hasLength(1));
      expect(putCalls.single['maxAwakeMembers'], 4);

      gate.complete();
      await tester.pumpAndSettle();
      expect(find.text('已保存'), findsOneWidget);

      // 將「每人上限」切到「自定义」並輸入 2048 MB 按 Enter 保存。
      await tester.tap(find.bySemanticsLabel('每人上限：自定义'));
      await tester.pumpAndSettle();
      expect(putCalls, hasLength(2));

      final memberField = find.byKey(const ValueKey('ml-member-max'));
      await tester.enterText(memberField, '2048');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(putCalls, hasLength(3));
      expect(putCalls.last['memberMemoryMax'], 2048 * memberLimitMib);
      expect(find.text('已保存'), findsOneWidget);
    });

    testWidgets('writable:false 時唯讀並說明原因；舊執行內核不支持時顯示說明且不報錯', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      var putCount = 0;
      final roApi = _FakeAsyncApi((method, path, body) async {
        if (method == 'GET') return _memberLimitsView(writable: false);
        putCount++;
        return _memberLimitsView(writable: false);
      });

      await tester.pumpWidget(_hostApp(MemberLimitsSection(api: roApi)));
      await tester.pumpAndSettle();
      expect(find.text('仅直接连接本机并完成授权后可更改成员内存上限。'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('成员合计上限：不限'));
      await tester.pumpAndSettle();
      expect(putCount, 0);

      // 舊執行內核（supportedByInfo: false）：顯示不支持說明，不發請求。
      var legacyCalls = 0;
      final legacyApi = _FakeAsyncApi((_, _, _) async {
        legacyCalls++;
        throw const ApiError('not found', 404);
      });
      await tester.pumpWidget(_hostApp(MemberLimitsSection(api: legacyApi, supportedByInfo: false)));
      await tester.pumpAndSettle();
      expect(find.text('当前执行内核不支持成员内存上限设置，更新执行内核后可用。'), findsOneWidget);
      expect(legacyCalls, 0);
    });

    testWidgets('保存進行中再次修改並離開頁面時，於第一筆 PUT 返回後自動補送最後一次更改', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      var stored = const MemberLimitsSettings().toJson();
      final putCalls = <Map<String, Object?>>[];
      final firstPutGate = Completer<void>();
      var first = true;

      final api = _FakeAsyncApi((method, path, body) async {
        if (method == 'GET' && path == '/system/member-limits') {
          return _memberLimitsView(settings: stored);
        }
        if (method == 'PUT' && path == '/system/member-limits') {
          final map = (body! as Map).cast<String, Object?>();
          putCalls.add(map);
          if (first) {
            first = false;
            await firstPutGate.future;
          }
          stored = map;
          return _memberLimitsView(settings: stored);
        }
        throw const ApiError('not found', 404);
      });

      await tester.pumpWidget(_hostApp(MemberLimitsSection(api: api)));
      await tester.pumpAndSettle();

      // 第一次更改（限制人數 -> 4）：PUT 卡在途。
      await tester.tap(find.bySemanticsLabel('最多同时醒着的成员数：限制人数'));
      await tester.pump();
      expect(putCalls, hasLength(1));
      expect(putCalls.first['maxAwakeMembers'], 4);

      // 在途期間點「+」改為 5 人，隨即關閉頁面觸發 dispose。
      await tester.tap(find.bySemanticsLabel('增大最多同时醒着的成员数'));
      await tester.pump();
      await tester.pumpWidget(_hostApp(const SizedBox.shrink()));
      expect(putCalls, hasLength(1));

      // 第一筆 PUT 返回後，_disposeFollowUp 自動補送最新值 5。
      firstPutGate.complete();
      await tester.pumpAndSettle();
      expect(putCalls, hasLength(2));
      expect(putCalls.last['maxAwakeMembers'], 5);
    });
  });

  group('MemoryPage、无 PSI 术语、深层链接与「这些设置如何起作用」说明页', () {
    for (final desktop in [true, false]) {
      testWidgets('${desktop ? '電腦' : '手機'}打開内存管理頁與「这些设置如何起作用」說明頁（手機自右側滑入）', (tester) async {
        if (desktop) {
          tester.view.physicalSize = const Size(1280, 860);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
        } else {
          await phone(tester);
        }

        final servers = Servers(
          MemoryStore([const Server(id: 'b1', name: '本机', address: 'http://fake', token: 't', device: 'd1')]),
        );
        await servers.load();
        final workspace = FakeWorkspace(Servers(MemoryStore()));
        workspace.api.extra = (method, path, body) {
          if (method == 'GET' && path == '/info') {
            return {
              ...fakeInfo(),
              'capabilities': {'memoryGuard': true, 'memberLimits': 'cgroup', 'prices': true},
            };
          }
          if (method == 'GET' && path == '/system/memory-guard') return _guardPayload();
          if (method == 'GET' && path == '/system/member-limits') return _memberLimitsView();
          return null;
        };
        final prefs = Prefs.memory();
        addTearDown(() {
          workspace.dispose();
          prefs.dispose();
          servers.dispose();
        });

        late BuildContext rootCtx;
        await tester.pumpWidget(
          MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: ThemeData(fontFamily: testSans),
            builder: (context, child) => UiScale(
              touch: !desktop,
              child: TapThemeScope(brightness: Brightness.light, child: child!),
            ),
            home: Builder(
              builder: (context) {
                rootCtx = context;
                return const SizedBox.expand();
              },
            ),
          ),
        );

        // 以舊的 memory-guard 深層連結打開，自動進入新獨立的「内存管理」頁。
        unawaited(
          showSettings(rootCtx, workspace: workspace, prefs: prefs, servers: servers, targetId: 'memory-guard'),
        );
        await tester.pumpAndSettle();

        expect(find.text('内存管理'), findsWidgets);
        expect(find.text('这些设置如何起作用'), findsOneWidget);
        expect(find.text('内存保护'), findsOneWidget);
        expect(find.text('内存压力（部分受阻）'), findsOneWidget);
        expect(find.text('内存压力（全部受阻）'), findsOneWidget);
        // 頁面上不直接丟 PSI some / PSI full 術語。
        expect(find.text('PSI some'), findsNothing);
        expect(find.text('PSI full'), findsNothing);
        expect(find.textContaining('本机 5.8 GB，约 475 MB'), findsOneWidget);

        // 點開「这些设置如何起作用」說明頁。
        await tester.tap(find.text('这些设置如何起作用'));
        await tester.pumpAndSettle();

        expect(find.text('两项机制何时介入'), findsOneWidget);
        expect(find.text('会结束什么，不会动什么'), findsOneWidget);
        if (desktop) {
          expect(find.text('数值调高或调低的后果'), findsOneWidget);
        } else {
          await tester.scrollUntilVisible(find.text('本机数字换算示例'), 220, scrollable: find.byType(Scrollable).last);
          expect(find.text('本机数字换算示例'), findsOneWidget);
        }
        // 返回上一層「内存管理」。
        await tester.tap(find.bySemanticsLabel('返回内存管理'));
        await tester.pumpAndSettle();
        expect(find.text('这些设置如何起作用'), findsOneWidget);

        await tester.tap(find.bySemanticsLabel('关闭').last);
        await tester.pumpAndSettle();
        await tester.pump(const Duration(milliseconds: 450));
      });
    }

    testWidgets('舊執行內核沒有 wakeCheck 欄位且 capability 為 none 時，視為未啟用喚醒前檢查；手機門檻列說明佔整寬', (tester) async {
      await phone(tester);
      final servers = Servers(
        MemoryStore([const Server(id: 'b1', name: '本机', address: 'http://fake', token: 't', device: 'd1')]),
      );
      await servers.load();
      final workspace = FakeWorkspace(Servers(MemoryStore()));
      workspace.api.extra = (method, path, body) {
        if (method == 'GET' && path == '/info') {
          return {
            ...fakeInfo(),
            'capabilities': {'memoryGuard': true, 'memberLimits': 'none', 'prices': true},
          };
        }
        if (method == 'GET' && path == '/system/memory-guard') return _guardPayload();
        if (method == 'GET' && path == '/system/member-limits') {
          return _memberLimitsView(capability: 'none', wakeCheck: null);
        }
        return null;
      };
      final prefs = Prefs.memory();
      addTearDown(() {
        workspace.dispose();
        prefs.dispose();
        servers.dispose();
      });

      late BuildContext rootCtx;
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: testSans),
          builder: (context, child) => UiScale(
            touch: true,
            child: TapThemeScope(brightness: Brightness.light, child: child!),
          ),
          home: Builder(
            builder: (context) {
              rootCtx = context;
              return const SizedBox.expand();
            },
          ),
        ),
      );

      unawaited(showSettings(rootCtx, workspace: workspace, prefs: prefs, servers: servers, targetId: 'memory'));
      await tester.pumpAndSettle();

      // 手機 390px 寬下，門檻列說明位於步進器下方佔整寬（寬度超過 300px，不再擠在左半欄 150px）。
      final noteFinder = find.textContaining('本机 5.8 GB，约 475 MB');
      expect(noteFinder, findsOneWidget);
      expect(tester.getSize(noteFinder).width, greaterThan(300));

      // 捲到下方「成员内存上限」：舊執行內核缺 wakeCheck 時顯示「仅保存配置」，據實說明兩者皆未生效。
      expect(find.text('仅唤醒前检查'), findsNothing);
      const noneNote = '当前执行内核仅保存这些设置（所有团队共用），尚未按上限限制成员内存，也不在唤醒前检查可用内存或运行人数。';
      await tester.scrollUntilVisible(find.text(noneNote), 220, scrollable: find.byType(Scrollable).last);
      expect(find.text('仅保存配置'), findsOneWidget);
      expect(find.text(noneNote), findsOneWidget);

      await tester.scrollUntilVisible(find.text('唤醒门槛'), 220, scrollable: find.byType(Scrollable).last);
      expect(find.textContaining('当前未生效（仅保存设置）；启用唤醒前检查后，可用内存低于此值时任务保持排队等待资源'), findsOneWidget);

      // 捲回頂端點開「这些设置如何起作用」說明頁，核對各項機制說明。
      await tester.scrollUntilVisible(find.text('这些设置如何起作用'), -250, scrollable: find.byType(Scrollable).last);
      await tester.tap(find.text('这些设置如何起作用'));
      await tester.pumpAndSettle();

      expect(find.textContaining('当前执行内核仅保存设置，尚未按上限限制成员内存，也不在唤醒前检查可用内存或运行人数'), findsOneWidget);
      expect(find.textContaining('1. 唤醒前检查（未生效，启用后生效）'), findsOneWidget);
      expect(find.textContaining('仅提醒：按下方三个条件同样检测，达标时只记录事件并发送通知，不扫描也不结束任何程序，5 分钟内最多提醒一次'), findsOneWidget);
      expect(find.textContaining('待可用内存高于触发基准线的 2 倍且内存压力回落至门槛以下'), findsOneWidget);

      await tester.scrollUntilVisible(find.text('会结束什么，不会动什么'), 220, scrollable: find.byType(Scrollable).last);
      expect(find.textContaining('若 CLI 本身是该成员占用最多的程序，无论是否还有其他子程序，CLI 都会被结束'), findsOneWidget);
      expect(find.textContaining('在所有成员中结束当前占用内存最多的程序——被结束的不一定是造成超额的那位成员'), findsOneWidget);
      expect(find.textContaining('团队成员自身的会话保管程序与该成员的 CLI、子程序同属该成员的上限范围'), findsOneWidget);

      await tester.scrollUntilVisible(find.text('数值调高或调低的后果'), 220, scrollable: find.byType(Scrollable).last);
      expect(find.textContaining('持续时间（仅用于「可用内存偏低」这一条件）'), findsOneWidget);
      expect(find.textContaining('不影响「内存压力」条件（固定连续 10 秒）与「可用内存危急」条件（固定连续 3 秒）'), findsOneWidget);
    });

    testWidgets('capability 為 none 且 wakeCheck 為 true 並附 reason 時，分開說明運行期上限未生效（含原因）與喚醒前檢查已生效', (tester) async {
      await phone(tester);
      const offReason = '已由 TAP_CODE_MEMBER_LIMITS=off 关闭';
      final servers = Servers(
        MemoryStore([const Server(id: 'b1', name: '本机', address: 'http://fake', token: 't', device: 'd1')]),
      );
      await servers.load();
      final workspace = FakeWorkspace(Servers(MemoryStore()));
      workspace.api.extra = (method, path, body) {
        if (method == 'GET' && path == '/info') {
          return {
            ...fakeInfo(),
            'capabilities': {'memoryGuard': true, 'memberLimits': 'none', 'prices': true},
          };
        }
        if (method == 'GET' && path == '/system/memory-guard') return _guardPayload();
        if (method == 'GET' && path == '/system/member-limits') {
          return _memberLimitsView(capability: 'none', wakeCheck: true, reason: offReason);
        }
        return null;
      };
      final prefs = Prefs.memory();
      addTearDown(() {
        workspace.dispose();
        prefs.dispose();
        servers.dispose();
      });

      late BuildContext rootCtx;
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: testSans),
          builder: (context, child) => UiScale(
            touch: true,
            child: TapThemeScope(brightness: Brightness.light, child: child!),
          ),
          home: Builder(
            builder: (context) {
              rootCtx = context;
              return const SizedBox.expand();
            },
          ),
        ),
      );

      unawaited(showSettings(rootCtx, workspace: workspace, prefs: prefs, servers: servers, targetId: 'memory'));
      await tester.pumpAndSettle();

      // 「限制方式」顯示「仅唤醒前检查」，寫明運行期上限未生效與原因，以及喚醒前檢查已生效。
      await tester.scrollUntilVisible(find.text('限制方式'), 220, scrollable: find.byType(Scrollable).last);
      expect(find.text('仅唤醒前检查'), findsOneWidget);
      expect(
        find.text(
          '运行期成员内存上限未生效（原因：已由 TAP_CODE_MEMBER_LIMITS=off 关闭）：当前仅保存上限设置，不会按上限限制运行中成员的内存。'
          '唤醒前检查已生效：启动或唤醒成员前仍按下方「唤醒门槛」与「最多同时醒着的成员数」检查，不满足时任务排队等待资源。',
        ),
        findsOneWidget,
      );

      // 運行期三項標明「当前设定值」與未生效，喚醒前檢查兩項標明「当前已生效」與「当前生效」。
      await tester.scrollUntilVisible(find.text('每人上限'), 220, scrollable: find.byType(Scrollable).last);
      expect(find.textContaining('当前运行期限制未生效（仅保存设置，但「唤醒门槛」设为自动时仍按此值的 75% 计算）'), findsOneWidget);
      expect(find.textContaining('当前设定值：1.4 GB'), findsOneWidget);

      await tester.scrollUntilVisible(find.text('最多同时醒着的成员数'), 220, scrollable: find.byType(Scrollable).last);
      expect(find.textContaining('当前已生效：可用内存低于此值时任务保持排队等待资源'), findsOneWidget);
      expect(find.textContaining('当前生效：1.1 GB'), findsOneWidget);
      expect(find.textContaining('当前已生效：达到上限时新派工成员保持排队'), findsOneWidget);

      // 點開說明頁：四段說明一致反映「唤醒前检查（已生效）」與「运行期上限（未生效（原因：…））」。
      await tester.scrollUntilVisible(find.text('这些设置如何起作用'), -280, scrollable: find.byType(Scrollable).last);
      await tester.tap(find.text('这些设置如何起作用'));
      await tester.pumpAndSettle();

      expect(find.textContaining('当前状态：唤醒前检查已生效；运行期成员内存上限未生效（原因：已由 TAP_CODE_MEMBER_LIMITS=off 关闭）'), findsOneWidget);
      expect(find.textContaining('1. 唤醒前检查（已生效）'), findsOneWidget);
      expect(find.textContaining('2. 运行期上限（未生效（原因：已由 TAP_CODE_MEMBER_LIMITS=off 关闭），启用后生效）'), findsOneWidget);

      await tester.scrollUntilVisible(find.text('本机数字换算示例'), 250, scrollable: find.byType(Scrollable).last);
      expect(find.textContaining('当前唤醒前检查已生效，调高唤醒门槛或调低同时运行人数'), findsOneWidget);
      expect(find.textContaining('当前已生效：本机可用内存低于 1.1 GB 时暂不唤醒新成员。'), findsOneWidget);
    });
  });
}

class _FakeAsyncApi extends Api {
  _FakeAsyncApi(this._handler) : super('http://fake', 't');

  final Future<Object?> Function(String method, String path, Object? body) _handler;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async => (await _handler('GET', path, null)) as T;

  @override
  Future<T> put<T>(String path, [Object? body]) async => (await _handler('PUT', path, body)) as T;

  @override
  Future<T> patch<T>(String path, [Object? body]) async => (await _handler('PATCH', path, body)) as T;
}
