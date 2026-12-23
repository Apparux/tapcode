// 本機記憶體保護單元與元件測試：
// 涵蓋門檻計算與範圍驗證、六種保護狀態區分（含關閉不誤報、未生效不冒稱已生效）、
// 單飛序列自動保存與不覆蓋本地輸入、未生效自動更新與有限重讀、
// 保守能力預設與 auto_unsupported 錯誤、失敗重試、唯讀限制、舊後端隱藏與搜尋過濾、
// 短橫線事件解析、事故合併不倒退、notify_only 與未知階段、
// Conversation 零事件空狀態與系統卡片，以及 SessionScreen 端對端加入草稿不自動送出。
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/backend_info.dart';
import 'package:tap_code/logic/machine.dart';
import 'package:tap_code/logic/settings_nav.dart';
import 'package:tap_code/logic/subagents.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/session/memory_guard_card.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/settings/machine_page.dart';
import 'package:tap_code/pages/settings/settings.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/transcript_feed.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'settings_test.dart' show FakeApi, FakeSpace, FakeWorkspace, fakeInfo;
import 'test_now.dart';

int get _now => testNow;

/// 非同步可控測試 API：支援外部手動放行（測試自動保存與輸入併發）、嚴格檢查 revision 與記錄全部請求。
class _AsyncGuardApi extends Api {
  _AsyncGuardApi(this._handler) : super('http://fake');

  final Future<Object?> Function(String method, String path, Object? body) _handler;
  final requests = <(String, String, Object?)>[];

  Future<T> _call<T>(String method, String path, Object? body) async {
    requests.add((method, path, body));
    final result = await _handler(method, path, body);
    return jsonDecode(jsonEncode(result)) as T;
  }

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) => _call<T>('GET', path, null);

  @override
  Future<T> patch<T>(String path, [Object? body]) => _call<T>('PATCH', path, body ?? const {});
}

Map<String, Object?> _guardPayload({
  bool supported = true,
  String? reason,
  String requestedMode = 'off',
  String effectiveMode = 'off',
  int revision = 1,
  int? effectiveRevision = 1,
  bool guardReady = true,
  bool psi = true,
  bool pidfd = true,
  bool isolatedWorkloads = false,
  bool partialNotifyOnly = false,
  bool? canAuto,
  bool writable = true,
  Map<String, Object?>? thresholds,
  Map<String, Object?>? sample,
  Map<String, Object?>? lastIncident,
}) => {
  'supported': supported,
  'reason': ?reason,
  'requestedMode': requestedMode,
  'effectiveMode': effectiveMode,
  'revision': revision,
  'effectiveRevision': effectiveRevision,
  'thresholds':
      thresholds ??
      {
        'availablePercent': 8,
        'capMib': 1024,
        'psiSomePercent': 25,
        'psiFullPercent': 10,
        'durationSec': 15,
        'pressureDurationSec': 10,
      },
  'capabilities': {
    'supported': supported,
    'psi': psi,
    'pidfd': pidfd,
    'commandClassification': {
      'supported': supported,
      'plugins': [
        {'plugin': 'claude', 'version': '2.1.152'},
        {'plugin': 'codex', 'version': '0.166.0'},
        {'plugin': 'agy', 'version': '1.0.0'},
      ],
    },
    'isolatedWorkloads': isolatedWorkloads,
    'auto': ?canAuto,
    'partialNotifyOnly': partialNotifyOnly,
    'guardReady': guardReady,
    'writable': writable,
  },
  'sample': ?sample,
  'lastIncident': ?lastIncident,
};

Widget _app(Widget child, {bool dark = false, bool scroll = true}) {
  final brightness = dark ? Brightness.dark : Brightness.light;
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: ThemeData(fontFamily: testSans, brightness: brightness),
    builder: (context, body) => UiScale(
      touch: false,
      child: TapThemeScope(brightness: brightness, child: body!),
    ),
    home: Builder(
      builder: (context) => Container(
        color: TapTheme.colorsOf(context).bg,
        child: scroll ? SingleChildScrollView(padding: const EdgeInsets.all(16), child: child) : child,
      ),
    ),
  );
}

/// 空白對話資料來源（測試 Conversation 零事件時空狀態與插入項目）。
class _EmptyTranscript extends ChangeNotifier implements TranscriptSource {
  _EmptyTranscript({this.reason});

  @override
  bool get loaded => true;
  @override
  bool get more => false;
  @override
  bool get older => false;
  @override
  final String? reason;
  @override
  EventLog get events => emptyLog;
  @override
  Timeline get timeline => buildTimeline(const []);
  @override
  List<Subagent> get subagents => const [];
  @override
  Future<Uint8List> image(ref, {bool thumb = true}) => Future.error('unused');
  @override
  Future<void> loadOlder() async {}
}

class _SessionSpace extends ServerSpace {
  _SessionSpace(String address, this.fake, {BackendInfo? info})
    : super(Server(id: 'local', name: '本机', address: address, token: 't')) {
    projects = const [Project(id: 'p1', name: 'Tap-Code', path: '/srv/tap')];
    this.info = info;
  }

  final FakeApi fake;

  @override
  Api get api => fake;
}

Session _demoSession() => Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'title': '数据分析脚本排查',
  'name': '数据分析脚本排查',
  'topic': '数据分析脚本排查',
  'agent': 'claude',
  'executable': '/usr/local/bin/claude',
  'createdAt': 1,
  'status': 'running',
  'cli': {'state': 'idle', 'since': 1},
});

void main() {
  group('記憶體保護純函式、契約與狀態判讀', () {
    test('計算門檻 L = min(capMib, availablePercent% × total)', () {
      const defaults = MemoryGuardThresholds();
      final smallHost = 5.8 * 1024 * 1024 * 1024;
      final smallL = memoryGuardEffectiveThresholdBytes(smallHost, defaults)!;
      expect(smallL, closeTo(smallHost * 0.08, 1.0));
      expect(memoryText(smallL), '475 MB');

      final largeHost = 64.0 * 1024 * 1024 * 1024;
      final largeL = memoryGuardEffectiveThresholdBytes(largeHost, defaults)!;
      expect(largeL, 1024 * 1024 * 1024.0);
      expect(memoryText(largeL), '1 GB');

      expect(memoryGuardEffectiveThresholdBytes(null, defaults), isNull);
      expect(memoryGuardEffectiveThresholdBytes(0, defaults), isNull);
    });

    test('門檻範圍驗證與 full <= some 約束', () {
      expect(validateMemoryGuardThresholds(const MemoryGuardThresholds()), isNull);
      expect(
        validateMemoryGuardThresholdFields(const MemoryGuardThresholds(availablePercent: 1)),
        contains('availablePercent'),
      );
      expect(validateMemoryGuardThresholdFields(const MemoryGuardThresholds(capMib: 64)), contains('capMib'));
      expect(
        validateMemoryGuardThresholdFields(const MemoryGuardThresholds(psiFullPercent: 30, psiSomePercent: 25)),
        containsPair('psiFullPercent', 'PSI full 需小于或等于 PSI some'),
      );
      expect(validateMemoryGuardThresholdFields(const MemoryGuardThresholds(durationSec: 61)), contains('durationSec'));
    });

    test('S1：關閉狀態下即使 effectiveRevision 為 null 或 guardReady 為 false，一律顯示已关闭且不報未生效', () {
      final offNoGuard = MemoryGuardState.fromJson(
        _guardPayload(
          requestedMode: 'off',
          effectiveMode: 'off',
          revision: 3,
          effectiveRevision: null,
          guardReady: false,
        ),
      );
      expect(offNoGuard.isConfirmedOff, isTrue);
      expect(offNoGuard.isPendingApply, isFalse);
      final view = memoryGuardStatusView(offNoGuard);
      expect(view.kind, MemoryGuardStatusKind.off);
      expect(view.label, '已关闭');
      expect(view.pendingApply, isFalse);
      expect(view.pendingNote, isNull);

      // 只改門檻且已開啟自動模式但 guard 尚未 ACK：顯示「设置已保存，保护尚未生效」。
      final pendingThreshold = MemoryGuardState.fromJson(
        _guardPayload(
          requestedMode: 'auto',
          effectiveMode: 'auto',
          revision: 5,
          effectiveRevision: 4,
          guardReady: true,
        ),
      );
      final pendingThresholdView = memoryGuardStatusView(pendingThreshold);
      expect(pendingThresholdView.label, '已开启，可结束会话程序');
      expect(pendingThresholdView.pendingApply, isTrue);
      expect(pendingThresholdView.pendingNote, '设置已保存，保护尚未生效');
      expect(pendingThresholdView.detail, contains('新阈值尚未由守护程序确认'));

      // 請求關閉但守護程序尚未確認（effectiveMode 仍為 auto）：不可顯示已关闭。
      final pendingOff = MemoryGuardState.fromJson(
        _guardPayload(requestedMode: 'off', effectiveMode: 'auto', revision: 6, effectiveRevision: 5),
      );
      final pendingOffView = memoryGuardStatusView(pendingOff);
      expect(pendingOffView.label, '已开启，可结束会话程序');
      expect(pendingOffView.pendingApply, isTrue);
      expect(pendingOffView.pendingNote, '设置已保存，保护尚未生效');
    });

    test('S7：能力欄位缺省時採保守預設（不可自動結束、PSI 不可用），且支援物件陣列 commandClassification 與 auto_unsupported 錯誤', () {
      // 缺少 capabilities 物件：預設不可自動結束、PSI 不可用。
      final bare = MemoryGuardState.fromJson({
        'supported': true,
        'requestedMode': 'off',
        'effectiveMode': 'off',
        'revision': 1,
        'effectiveRevision': 1,
      });
      expect(bare.canSelectAuto, isFalse);
      expect(bare.capabilities.psi, isFalse);
      expect(bare.capabilities.pidfd, isFalse);

      // commandClassification.plugins 為物件陣列時可正確解析並啟用 auto（即使 isolatedWorkloads 為 false）。
      final withPlugins = MemoryGuardState.fromJson(
        _guardPayload(isolatedWorkloads: false, pidfd: true, canAuto: null),
      );
      expect(withPlugins.capabilities.classifiedPlugins, hasLength(3));
      expect(withPlugins.capabilities.classifiedPlugins.first.plugin, 'claude');
      expect(withPlugins.capabilities.classifiedPlugins.first.version, '2.1.152');
      expect(withPlugins.canSelectAuto, isTrue);

      // 錯誤碼區分：400 auto_unsupported 與 400 invalid_thresholds 各自對應明確文案。
      expect(
        memoryGuardErrorMessage(const ApiError('auto not allowed', 400, {'code': 'auto_unsupported'})),
        '本机暂不支持自动结束，可选择仅提醒',
      );
      expect(memoryGuardErrorMessage(const ApiError('not supported', 400, {'code': 'unsupported'})), '此系统暂不支持内存保护');
      expect(memoryGuardErrorMessage(const ApiError('bad threshold', 400, {'code': 'invalid_thresholds'})), '内存保护阈值有误');
      expect(memoryGuardErrorMessage(const ApiError('conflict', 409)), '设置已变化，请刷新后重试');
    });

    test('S2 & S3：事故合併不倒退、區分 notify_only 與未知階段、只接受契約主名稱不收別名', () {
      final t0 = _now - 30000;
      final killed = MemoryGuardIncident.tryFromJson({
        'incidentId': 'inc-1',
        'sessionId': 's1',
        'at': t0,
        'updatedAt': t0 + 3000,
        'outcome': 'killed',
        'processName': 'python3',
        'rssBytes': 1.6 * 1024 * 1024 * 1024,
        'action': 'term_exited',
      })!;
      final staleSignaled = MemoryGuardIncident.tryFromJson({
        'incidentId': 'inc-1',
        'sessionId': 's1',
        'at': t0,
        'updatedAt': t0 + 500,
        'outcome': 'signaled',
        'processName': 'python3',
        'availableBytes': 320 * 1024 * 1024,
        'action': 'term_sent',
      })!;

      // 先收到 killed，再收到較舊快照 signaled：階段維持 killed 不倒退，同時補齊缺失欄位 availableBytes。
      var list = upsertMemoryGuardIncident(const [], killed);
      list = upsertMemoryGuardIncident(list, staleSignaled);
      expect(list, hasLength(1));
      expect(list.first.outcome, MemoryGuardIncidentOutcome.killed);
      expect(list.first.action, 'term_exited');
      expect(list.first.availableBytes, 320 * 1024 * 1024);

      // notify_only 獨立文案，絕不落到 no_candidate。
      final notifyWithProc = MemoryGuardIncident.tryFromJson({
        'incidentId': 'inc-notify-1',
        'at': t0,
        'outcome': 'notify_only',
        'processName': 'python3',
        'rssBytes': 1.6 * 1024 * 1024 * 1024,
      })!;
      expect(notifyWithProc.outcome, MemoryGuardIncidentOutcome.notifyOnly);
      expect(memoryGuardIncidentHeadline(notifyWithProc), '本机内存不足，检测到 python3（占用 1.6 GB），当前为仅提醒模式，未自动结束。');
      final notifyNoProc = MemoryGuardIncident.tryFromJson({
        'incidentId': 'inc-notify-2',
        'at': t0,
        'outcome': 'notify_only',
      })!;
      expect(memoryGuardIncidentHeadline(notifyNoProc), '本机内存不足，当前为仅提醒模式，未自动结束任何程序。');

      final budget = MemoryGuardIncident.tryFromJson({
        'incidentId': 'inc-budget',
        'outcome': 'notify_only',
        'action': 'action_budget_exhausted',
      })!;
      expect(memoryGuardIncidentHeadline(budget), '本机内存不足，十分钟内已达到自动结束上限，本次仅提醒。');
      expect(memoryGuardIncidentActionLabel(budget), '已达到自动结束上限，本次仅提醒');

      // 未知 outcome 落入 unknown 中性提示，絕不誤報為未找到候選。
      final unknown = MemoryGuardIncident.tryFromJson({
        'incidentId': 'inc-future',
        'at': t0,
        'outcome': 'future_stage',
        'triggerReason': 'new_trigger_code',
        'action': 'new_action_code',
      })!;
      expect(unknown.outcome, MemoryGuardIncidentOutcome.unknown);
      expect(memoryGuardIncidentHeadline(unknown), isNot(contains('未找到可安全结束的会话程序')));
      expect(memoryGuardTriggerReasonLabel(unknown.triggerReason), '内存压力持续偏高');
      expect(memoryGuardIncidentActionLabel(unknown), '已记录系统处理');

      // 契約只收主名稱：缺 incidentId（只有舊別名 id）回 null。
      expect(MemoryGuardIncident.tryFromJson({'id': 'legacy-1', 'at': t0, 'outcome': 'killed'}), isNull);
    });

    test('S5：設定搜尋在舊後端不出現内存保护，新後端命中独立的内存管理頁且不污染执行机器', () {
      // 舊後端停用 memoryGuard 時：搜尋「内存保护」不會命中任何設定項。
      final legacySections = withMemoryGuardSetting(false);
      expect(searchSettings('内存保护', legacySections), isEmpty);
      expect(searchSettings('内存', legacySections).any((hit) => hit.id == SectionId.machine), isFalse);

      // 新後端啟用後：搜尋「内存保护」只命中 SectionId.memory 下的 memory-guard 一項。
      final enabledSections = withMemoryGuardSetting(true);
      final newHits = searchSettings('内存保护', enabledSections);
      expect(newHits.any((hit) => hit.id == SectionId.machine), isFalse);
      final memoryHit = newHits.where((hit) => hit.id == SectionId.memory).single;
      expect([for (final item in memoryHit.items) item.id], ['memory-guard']);
    });

    test('S10：ServerSpace 解析短橫線事件 memory-guard / memory-guard-incidents / memory-guard-state，拒絕舊底線與平鋪格式', () {
      final space = FakeSpace(FakeApi());
      addTearDown(space.dispose);

      // 舊底線與平鋪格式一律不收。
      expect(space.applyMemoryGuardEvent({'type': 'memory_guard', 'incidentId': 'old-1', 'at': _now}), isFalse);
      expect(
        space.applyMemoryGuardEvent({'type': 'memory-guard', 'incidentId': 'flat-1', 'at': _now, 'outcome': 'killed'}),
        isTrue,
      );
      expect(space.memoryGuardIncidents.value, isEmpty);

      // 短橫線單筆與快照正常合併。
      expect(
        space.applyMemoryGuardEvent({
          'type': 'memory-guard',
          'incident': {'incidentId': 'inc-a', 'sessionId': 's1', 'at': _now - 5000, 'outcome': 'signaled'},
        }),
        isTrue,
      );
      expect(space.memoryGuardIncidents.value, hasLength(1));

      expect(
        space.applyMemoryGuardEvent({
          'type': 'memory-guard-incidents',
          'incidents': [
            {
              'incidentId': 'inc-a',
              'sessionId': 's1',
              'at': _now - 5000,
              'updatedAt': _now - 1000,
              'outcome': 'killed',
              'processName': 'python3',
            },
            {'incidentId': 'inc-b', 'sessionId': 's1', 'at': _now, 'outcome': 'no_candidate'},
          ],
        }),
        isTrue,
      );
      expect(space.memoryGuardIncidents.value, hasLength(2));
      expect(space.memoryGuardIncidents.value.first.outcome, MemoryGuardIncidentOutcome.killed);

      // 狀態事件 memory-guard-state。
      expect(
        space.applyMemoryGuardEvent({
          'type': 'memory-guard-state',
          'state': _guardPayload(requestedMode: 'auto', effectiveMode: 'auto', revision: 4, effectiveRevision: 4),
        }),
        isTrue,
      );
      expect(space.memoryGuardState.value?.effectiveMode, MemoryGuardMode.auto);
    });
  });

  group('設定頁 MachinePage 與 MemoryGuardSection', () {
    testWidgets('执行机器頁不再顯示内存保护（即使後端支援 capabilities.memoryGuard）', (tester) async {
      final servers = Servers(
        MemoryStore([const Server(id: 'b1', name: '本机', address: 'http://fake', token: 't', device: 'd1')]),
      );
      await servers.load();
      final workspace = FakeWorkspace(Servers(MemoryStore()));
      workspace.api.extra = (method, path, body) {
        if (method == 'GET' && path == '/info') {
          return {
            ...fakeInfo(),
            'capabilities': {'memoryGuard': true, 'memberLimits': 'none'},
          };
        }
        return null;
      };
      final prefs = Prefs.memory();
      final controller = SettingsController(workspace: workspace, prefs: prefs, servers: servers, touch: false);
      addTearDown(() {
        controller.dispose();
        workspace.dispose();
        prefs.dispose();
        servers.dispose();
      });

      await tester.pumpWidget(
        _app(
          SettingsScope(
            controller: controller,
            child: ListenableBuilder(
              listenable: controller,
              builder: (context, _) => controller.scopedInfo == null ? const SizedBox() : const MachinePage(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('执行机器'), findsOneWidget);
      expect(find.text('内存保护'), findsNothing);
      expect(workspace.api.requests.where((r) => r.$2 == '/system/memory-guard'), isEmpty);
    });

    testWidgets('連點步進鈕合併為單次 PATCH，請求在途的新變更待回應後以新 revision 依序送出，不自造 409', (tester) async {
      var serverRevision = 2;
      var serverPercent = 8;
      var serverMode = 'off';
      final gates = <Completer<void>>[];

      final api = _AsyncGuardApi((method, path, body) async {
        if (method == 'GET' && path == '/system/memory-guard') {
          return _guardPayload(
            requestedMode: serverMode,
            effectiveMode: serverMode,
            revision: serverRevision,
            effectiveRevision: serverRevision,
            thresholds: {
              'availablePercent': serverPercent,
              'capMib': 1024,
              'psiSomePercent': 25,
              'psiFullPercent': 10,
              'durationSec': 15,
              'pressureDurationSec': 10,
            },
          );
        }
        if (method == 'PATCH' && path == '/system/memory-guard') {
          final map = (body! as Map).cast<String, Object?>();
          final gate = Completer<void>();
          gates.add(gate);
          await gate.future;
          if (map['revision'] != serverRevision) {
            throw const ApiError('stale revision', 409);
          }
          serverRevision++;
          serverMode = map['requestedMode'] as String;
          final thresholds = (map['thresholds'] as Map).cast<String, Object?>();
          serverPercent = (thresholds['availablePercent'] as num).toInt();
          return _guardPayload(
            requestedMode: serverMode,
            effectiveMode: serverMode,
            revision: serverRevision,
            effectiveRevision: serverRevision,
            thresholds: thresholds,
          );
        }
        throw const ApiError('not found', 404);
      });

      await tester.pumpWidget(_app(MemoryGuardSection(api: api, stepDebounce: const Duration(milliseconds: 200))));
      await tester.pumpAndSettle();

      // 保護關閉時 5 組閾值預設折疊，點擊「保护阈值参数」後展開。
      expect(find.bySemanticsLabel('增大可用内存阈值'), findsNothing);
      await tester.tap(find.text('保护阈值参数'));
      await tester.pumpAndSettle();

      // 1. 連點兩下「增大可用内存阈值」（8 → 9 → 10）：200ms 內合併，還沒送 PATCH。
      final plus = find.bySemanticsLabel('增大可用内存阈值');
      await tester.ensureVisible(plus);
      await tester.pumpAndSettle();
      await tester.tap(plus);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(plus);
      await tester.pump(const Duration(milliseconds: 50));
      expect(api.requests.where((r) => r.$1 == 'PATCH'), isEmpty);

      // 2. 防抖到期：送出第一個 PATCH（帶 revision: 2, availablePercent: 10）。
      await tester.pump(const Duration(milliseconds: 200));
      expect(api.requests.where((r) => r.$1 == 'PATCH'), hasLength(1));
      expect((api.requests.last.$3! as Map)['revision'], 2);

      // 3. 在第一個 PATCH 尚未回來期間，再點一次「增大可用内存阈值」（10 → 11）並等防抖到期：
      //    因為第一個請求在途，絕不能送出帶舊 revision 的第二個 PATCH！
      await tester.tap(plus);
      await tester.pump(const Duration(milliseconds: 250));
      expect(api.requests.where((r) => r.$1 == 'PATCH'), hasLength(1));

      // 4. 放行第一個 PATCH：回應更新 revision = 3，不覆蓋畫面上的 11，並自動以 revision = 3 送出第二個 PATCH（11）。
      gates[0].complete();
      await tester.pump();
      await tester.pump();
      expect(api.requests.where((r) => r.$1 == 'PATCH'), hasLength(2));
      expect((api.requests.last.$3! as Map)['revision'], 3);
      expect(((api.requests.last.$3! as Map)['thresholds'] as Map)['availablePercent'], 11);

      // 5. 放行第二個 PATCH：無 409，畫面與伺服器最終皆為 11。
      gates[1].complete();
      await tester.pumpAndSettle();
      expect(serverPercent, 11);
      expect(serverRevision, 4);
      expect(find.text('已保存'), findsOneWidget);
      expect(find.textContaining('设置已变化'), findsNothing);
      final field = tester.widget<CupertinoTextField>(find.byKey(const ValueKey('mg-available-percent')));
      expect(field.controller?.text, '11');
    });

    testWidgets('打字中途不送出；在途回應不覆蓋本地未送出輸入，按 Enter 後以最新 revision 送出最終值', (tester) async {
      var serverRevision = 1;
      var serverCap = 1024;
      final gates = <Completer<void>>[];

      final api = _AsyncGuardApi((method, path, body) async {
        if (method == 'GET') {
          return _guardPayload(
            revision: serverRevision,
            effectiveRevision: serverRevision,
            thresholds: {
              'availablePercent': 8,
              'capMib': serverCap,
              'psiSomePercent': 25,
              'psiFullPercent': 10,
              'durationSec': 15,
              'pressureDurationSec': 10,
            },
          );
        }
        final map = (body! as Map).cast<String, Object?>();
        final gate = Completer<void>();
        gates.add(gate);
        await gate.future;
        if (map['revision'] != serverRevision) throw const ApiError('conflict', 409);
        serverRevision++;
        final thresholds = (map['thresholds'] as Map).cast<String, Object?>();
        serverCap = (thresholds['capMib'] as num).toInt();
        return _guardPayload(revision: serverRevision, effectiveRevision: serverRevision, thresholds: thresholds);
      });

      await tester.pumpWidget(_app(MemoryGuardSection(api: api)));
      await tester.pumpAndSettle();

      await tester.tap(find.text('保护阈值参数'));
      await tester.pumpAndSettle();

      final capField = find.byKey(const ValueKey('mg-cap-mib'));
      await tester.ensureVisible(capField);
      await tester.pumpAndSettle();
      // 打字輸入「153」但不失焦、不按 Enter：絕不在打字中途送 PATCH。
      await tester.enterText(capField, '153');
      await tester.pump(const Duration(milliseconds: 600));
      expect(api.requests.where((r) => r.$1 == 'PATCH'), isEmpty);

      // 按 Enter 提交「153」，觸發第一個 PATCH（在途）。
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(api.requests.where((r) => r.$1 == 'PATCH'), hasLength(1));

      // 第一個 PATCH 尚未回來前，使用者繼續打「1536」。
      await tester.enterText(capField, '1536');
      await tester.pump();

      // 第一個 PATCH（153）回應抵達：只更新 revision=2，絕不覆蓋文字框中的「1536」，也不主動送出打到一半的值。
      gates[0].complete();
      await tester.pump();
      await tester.pump();
      expect(tester.widget<CupertinoTextField>(capField).controller?.text, '1536');
      expect(api.requests.where((r) => r.$1 == 'PATCH'), hasLength(1));

      // 按 Enter 明確提交「1536」，才用最新 revision=2 送出第二個 PATCH。
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(api.requests.where((r) => r.$1 == 'PATCH'), hasLength(2));
      expect((api.requests.last.$3! as Map)['revision'], 2);
      expect(((api.requests.last.$3! as Map)['thresholds'] as Map)['capMib'], 1536);

      gates[1].complete();
      await tester.pumpAndSettle();
      expect(serverCap, 1536);
      expect(tester.widget<CupertinoTextField>(capField).controller?.text, '1536');
      expect(find.text('已保存'), findsOneWidget);
    });

    testWidgets('N1：輸入數字不失焦就離頁、步進 350ms 內離頁、點擊外部失焦，以及在途期間離頁皆能保存數值', (tester) async {
      var rev = 1;
      var savedCap = 1024;
      var savedPercent = 8;
      Completer<void>? holdNextPatch;
      final api = _AsyncGuardApi((method, path, body) async {
        if (method == 'GET') {
          return _guardPayload(
            revision: rev,
            effectiveRevision: rev,
            thresholds: {
              'availablePercent': savedPercent,
              'capMib': savedCap,
              'psiSomePercent': 25,
              'psiFullPercent': 10,
              'durationSec': 15,
              'pressureDurationSec': 10,
            },
          );
        }
        final map = (body! as Map).cast<String, Object?>();
        final gate = holdNextPatch;
        holdNextPatch = null;
        if (gate != null) await gate.future;
        if (map['revision'] != rev) throw const ApiError('conflict', 409);
        rev++;
        final t = (map['thresholds'] as Map).cast<String, Object?>();
        savedCap = (t['capMib'] as num).toInt();
        savedPercent = (t['availablePercent'] as num).toInt();
        return _guardPayload(revision: rev, effectiveRevision: rev, thresholds: t);
      });

      // 1. 輸入合法數字後不失焦也不按 Enter，直接卸載元件（離頁）：dispose 補送 PATCH。
      await tester.pumpWidget(_app(MemoryGuardSection(api: api)));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保护阈值参数'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const ValueKey('mg-cap-mib')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('mg-cap-mib')), '1536');
      await tester.pump();
      expect(api.requests.where((r) => r.$1 == 'PATCH'), isEmpty);

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(api.requests.where((r) => r.$1 == 'PATCH'), hasLength(1));
      expect(savedCap, 1536);

      // 2. 步進鈕點按後 350ms 內直接離頁：dispose 立即補送 PATCH，不遺失更改。
      await tester.pumpWidget(_app(MemoryGuardSection(api: api, stepDebounce: const Duration(milliseconds: 350))));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保护阈值参数'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.bySemanticsLabel('增大可用内存阈值'));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('增大可用内存阈值'));
      await tester.pump(const Duration(milliseconds: 50));
      expect(api.requests.where((r) => r.$1 == 'PATCH'), hasLength(1));

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(api.requests.where((r) => r.$1 == 'PATCH'), hasLength(2));
      expect(savedPercent, 9);

      // 3. 點擊輸入框外部（onTapOutside）觸發失焦並立即保存。
      await tester.pumpWidget(_app(MemoryGuardSection(api: api)));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保护阈值参数'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const ValueKey('mg-cap-mib')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('mg-cap-mib')), '1280');
      await tester.pump();
      expect(api.requests.where((r) => r.$1 == 'PATCH'), hasLength(2));
      await tester.ensureVisible(find.text('保护状态'));
      await tester.pump();
      await tester.tap(find.text('保护状态'));
      await tester.pumpAndSettle();
      expect(api.requests.where((r) => r.$1 == 'PATCH'), hasLength(3));
      expect(savedCap, 1280);

      // 4. 在途 PATCH 尚未回來期間又點步進並直接離頁：前一請求回來後用新 revision 補送最後一次 PATCH。
      await tester.pumpWidget(_app(MemoryGuardSection(api: api, stepDebounce: const Duration(milliseconds: 350))));
      await tester.pumpAndSettle();
      final gate4 = Completer<void>();
      holdNextPatch = gate4;
      await tester.tap(find.text('仅提醒'));
      await tester.pump();
      expect(api.requests.where((r) => r.$1 == 'PATCH'), hasLength(4));
      await tester.ensureVisible(find.bySemanticsLabel('增大可用内存阈值'));
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('增大可用内存阈值'));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      // 放行在途 PATCH：收到最新 revision 後自動以新 revision 補送 10%。
      gate4.complete();
      await tester.pump();
      await tester.pump();
      expect(api.requests.where((r) => r.$1 == 'PATCH'), hasLength(5));
      expect(savedPercent, 10);
    });

    testWidgets('S6：保护尚未生效時自動有限次重讀並於 ACK 後自動刷新，達上限停止且支援事件推送', (tester) async {
      var getCount = 0;
      var acked = false;
      final api = _AsyncGuardApi((method, path, body) async {
        getCount++;
        return _guardPayload(
          requestedMode: 'auto',
          effectiveMode: acked ? 'auto' : 'off',
          revision: 3,
          effectiveRevision: acked ? 3 : 2,
        );
      });

      final space = FakeSpace(FakeApi());
      addTearDown(space.dispose);

      await tester.pumpWidget(
        _app(
          MemoryGuardSection(
            api: api,
            space: space,
            pendingPollInterval: const Duration(milliseconds: 100),
            pendingPollLimit: 2,
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(getCount, 1);
      expect(find.text('设置已保存，保护尚未生效'), findsOneWidget);

      // 跑過上限（2 次重讀）後應停止，不再無限輪詢。
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      expect(getCount, 3); // 1 次初始 + 2 次重讀上限

      // 收到 memory-guard-state 事件推送後立刻收起未生效橫幅。
      space.applyMemoryGuardEvent({
        'type': 'memory-guard-state',
        'state': _guardPayload(requestedMode: 'auto', effectiveMode: 'auto', revision: 3, effectiveRevision: 3),
      });
      await tester.pump();
      expect(find.text('设置已保存，保护尚未生效'), findsNothing);
      expect(find.text('已开启，可结束会话程序'), findsOneWidget);

      // 同 revision 但 effectiveRevision 較舊的推送不應倒退回「尚未生效」。
      space.applyMemoryGuardEvent({
        'type': 'memory-guard-state',
        'state': _guardPayload(requestedMode: 'auto', effectiveMode: 'off', revision: 3, effectiveRevision: 2),
      });
      await tester.pump();
      expect(find.text('设置已保存，保护尚未生效'), findsNothing);
      expect(find.text('已开启，可结束会话程序'), findsOneWidget);

      // 再驗自動重讀成功收斂的情境。
      getCount = 0;
      acked = false;
      final api2 = _AsyncGuardApi((method, path, body) async {
        getCount++;
        if (getCount >= 2) acked = true;
        return _guardPayload(
          requestedMode: 'notify',
          effectiveMode: acked ? 'notify' : 'off',
          revision: 2,
          effectiveRevision: acked ? 2 : 1,
        );
      });
      await tester.pumpWidget(
        _app(
          MemoryGuardSection(api: api2, pendingPollInterval: const Duration(milliseconds: 100), pendingPollLimit: 5),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.text('设置已保存，保护尚未生效'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 150));
      await tester.pump();
      expect(find.text('设置已保存，保护尚未生效'), findsNothing);
      expect(find.text('已开启，仅提醒'), findsOneWidget);
    });

    testWidgets('S8：網路失敗顯示重试，且再點同一個選項可直接重送成功', (tester) async {
      var fail = true;
      final api = _AsyncGuardApi((method, path, body) async {
        if (method == 'GET') return _guardPayload();
        if (fail) throw const ApiError.unreachable();
        final map = (body! as Map).cast<String, Object?>();
        final mode = map['requestedMode'] as String;
        return _guardPayload(requestedMode: mode, effectiveMode: mode, revision: 2, effectiveRevision: 2);
      });

      await tester.pumpWidget(_app(MemoryGuardSection(api: api)));
      await tester.pumpAndSettle();

      await tester.tap(find.text('自动结束'));
      await tester.pumpAndSettle();
      expect(find.text('保存失败：无法连接执行内核'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);

      // 不必切別的模式：直接再點一次「自动结束」就能重送。
      fail = false;
      await tester.tap(find.text('自动结束'));
      await tester.pumpAndSettle();
      expect(api.requests.where((r) => r.$1 == 'PATCH'), hasLength(2));
      expect(find.text('已保存'), findsOneWidget);
      expect(find.text('已开启，可结束会话程序'), findsOneWidget);
    });

    testWidgets('viewingRelay 或 writable:false 時唯讀且不發 PATCH；auto_unsupported 與 409 正確處理', (tester) async {
      final relayApi = _AsyncGuardApi((_, _, _) async => _guardPayload());
      await tester.pumpWidget(_app(MemoryGuardSection(api: relayApi, viewingRelay: true)));
      await tester.pumpAndSettle();
      expect(find.text('仅直接连接本机并完成授权后可更改内存保护设置。'), findsOneWidget);
      await tester.tap(find.text('仅提醒'));
      await tester.pumpAndSettle();
      expect(relayApi.requests.where((r) => r.$1 == 'PATCH'), isEmpty);

      final roApi = _AsyncGuardApi((_, _, _) async => _guardPayload(writable: false));
      await tester.pumpWidget(_app(MemoryGuardSection(api: roApi)));
      await tester.pumpAndSettle();
      await tester.tap(find.text('仅提醒'));
      await tester.pumpAndSettle();
      expect(roApi.requests.where((r) => r.$1 == 'PATCH'), isEmpty);

      // 後端回 auto_unsupported（400）→ 不誤寫「内存保护阈值有误」。
      var mode = 'off';
      var rev = 2;
      var errKind = 'auto_unsupported';
      final errApi = _AsyncGuardApi((method, path, body) async {
        if (method == 'GET') {
          return _guardPayload(requestedMode: mode, effectiveMode: mode, revision: rev, effectiveRevision: rev);
        }
        if (errKind == 'auto_unsupported') {
          throw const ApiError('unsupported', 400, {'code': 'auto_unsupported'});
        }
        if (errKind == 'conflict') throw const ApiError('conflict', 409);
        return _guardPayload(requestedMode: 'notify', effectiveMode: 'notify', revision: ++rev, effectiveRevision: rev);
      });
      await tester.pumpWidget(_app(MemoryGuardSection(api: errApi)));
      await tester.pumpAndSettle();
      await tester.tap(find.text('自动结束'));
      await tester.pumpAndSettle();
      expect(find.text('保存失败：本机暂不支持自动结束，可选择仅提醒'), findsOneWidget);

      // 409 衝突顯示「刷新」，點刷新重新 GET。
      errKind = 'conflict';
      await tester.tap(find.text('仅提醒'));
      await tester.pumpAndSettle();
      expect(find.text('保存失败：设置已变化，请刷新后重试'), findsOneWidget);
      expect(find.text('刷新'), findsOneWidget);

      mode = 'notify';
      rev = 8;
      await tester.tap(find.text('刷新'));
      await tester.pumpAndSettle();
      expect(find.text('已开启，仅提醒'), findsOneWidget);
    });
  });

  group('會話系統卡片、Conversation 空狀態（S4）與 SessionScreen 整合（S10）', () {
    testWidgets('S4：Conversation 零事件時保留空狀態引導，showWhenEmpty 卡片可見且一般插入維持舊行為', (tester) async {
      final feed = _EmptyTranscript(reason: 'unbound');
      addTearDown(feed.dispose);

      // showWhenEmpty: false（團隊頁既有用途）：零事件時維持只顯示空狀態引導。
      await tester.pumpWidget(
        _app(
          SizedBox(
            height: 600,
            child: Conversation(
              feed: feed,
              agent: 'claude',
              live: true,
              onMissing: (_) {},
              inserts: [ChatInsert(key: 'team-card', at: _now, builder: (_) => const Text('团队插槽不应盖掉空态'))],
            ),
          ),
          scroll: false,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('要到第一轮开始才会写下对话记录'), findsOneWidget);
      expect(find.text('团队插槽不应盖掉空态'), findsNothing);

      // showWhenEmpty: true（記憶體保護系統卡片）：保留空狀態引導，同時呈現系統卡片。
      await tester.pumpWidget(
        _app(
          SizedBox(
            height: 600,
            child: Conversation(
              feed: feed,
              agent: 'claude',
              live: true,
              onMissing: (_) {},
              inserts: [
                ChatInsert(
                  key: 'memory-guard:inc-empty',
                  at: _now,
                  showWhenEmpty: true,
                  builder: (_) => MemoryGuardCard(
                    incident: MemoryGuardIncident(
                      incidentId: 'inc-empty',
                      sessionId: 's1',
                      at: _now,
                      outcome: MemoryGuardIncidentOutcome.noCandidate,
                    ),
                    running: true,
                    canInput: true,
                    online: true,
                    now: DateTime.fromMillisecondsSinceEpoch(_now),
                  ),
                ),
              ],
            ),
          ),
          scroll: false,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('要到第一轮开始才会写下对话记录'), findsOneWidget);
      expect(find.text('本机内存不足，未找到可安全结束的会话程序。'), findsOneWidget);
    });

    testWidgets('S10：舊後端打開 SessionScreen 不發 /sessions/{id}/memory-guard', (tester) async {
      final api = FakeApi();
      final space = _SessionSpace('http://127.0.0.1:1', api, info: BackendInfo.fromJson(fakeInfo()));
      final prefs = Prefs.memory();
      addTearDown(() {
        space.dispose();
        prefs.dispose();
      });

      await tester.pumpWidget(
        _app(
          SizedBox(
            height: 760,
            child: SessionScreen(
              session: _demoSession(),
              space: space,
              now: _now,
              waiting: 0,
              visible: true,
              onMenu: () {},
              onMissing: (_) {},
              prefs: prefs,
            ),
          ),
          scroll: false,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(api.requests.where((r) => r.$2.contains('/memory-guard')), isEmpty);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 11));
    });

    testWidgets('R3：會話讀取接口回 404 立即停止，回 500 依退避與次數上限限制，不隨工作區通知反覆重發', (tester) async {
      // 1. 回 404：僅發 1 次即停。
      final api404 = FakeApi()
        ..extra = (method, path, body) {
          if (method == 'GET' && path == '/sessions/s1/memory-guard') {
            throw const ApiError('not found', 404);
          }
          if (method == 'GET' && path == '/sessions/s1/transcript') {
            return {'available': true, 'agentSessionId': 'c1', 'start': 0, 'cursor': 0, 'more': false, 'events': []};
          }
          if (method == 'GET' && path == '/sessions/s1/commands') return {'commands': []};
          if (method == 'GET' && path == '/sessions/s1/git') return {'repo': false};
          return null;
        };
      final info = BackendInfo.fromJson(fakeInfo(capabilities: {'memoryGuard': true}));
      final space404 = _SessionSpace('http://127.0.0.1:1', api404, info: info);
      final prefs = Prefs.memory();
      addTearDown(() {
        space404.dispose();
        prefs.dispose();
      });

      await tester.pumpWidget(
        _app(
          SizedBox(
            height: 760,
            child: SessionScreen(
              session: _demoSession(),
              space: space404,
              now: _now,
              waiting: 0,
              visible: true,
              onMenu: () {},
              onMissing: (_) {},
              prefs: prefs,
            ),
          ),
          scroll: false,
        ),
      );
      await tester.pump();
      await tester.pump();
      for (var i = 0; i < 5; i++) {
        space404.notifyListeners();
        await tester.pump();
      }
      expect(api404.requests.where((r) => r.$2 == '/sessions/s1/memory-guard'), hasLength(1));

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 11));

      // 2. 回 500：退避期間不重發，跨過退避後最多重試到上限 3 次即停。
      var fakeTime = DateTime.fromMillisecondsSinceEpoch(_now);
      await withClock(Clock(() => fakeTime), () async {
        final api500 = FakeApi()
          ..extra = (method, path, body) {
            if (method == 'GET' && path == '/sessions/s1/memory-guard') {
              throw const ApiError('server error', 500);
            }
            if (method == 'GET' && path == '/sessions/s1/transcript') {
              return {'available': true, 'agentSessionId': 'c1', 'start': 0, 'cursor': 0, 'more': false, 'events': []};
            }
            if (method == 'GET' && path == '/sessions/s1/commands') return {'commands': []};
            if (method == 'GET' && path == '/sessions/s1/git') return {'repo': false};
            return null;
          };
        final space500 = _SessionSpace('http://127.0.0.1:1', api500, info: info);
        addTearDown(space500.dispose);

        await tester.pumpWidget(
          _app(
            SizedBox(
              height: 760,
              child: SessionScreen(
                session: _demoSession(),
                space: space500,
                now: _now,
                waiting: 0,
                visible: true,
                onMenu: () {},
                onMissing: (_) {},
                prefs: prefs,
              ),
            ),
            scroll: false,
          ),
        );
        await tester.pump();
        await tester.pump();
        expect(api500.requests.where((r) => r.$2 == '/sessions/s1/memory-guard'), hasLength(1));

        // 退避 5 秒內連續通知：不重發。
        space500.notifyListeners();
        space500.notifyListeners();
        await tester.pump();
        expect(api500.requests.where((r) => r.$2 == '/sessions/s1/memory-guard'), hasLength(1));

        // 過 6 秒觸發第 2 次；過 16 秒觸發第 3 次（達上限）；之後即使過 1 分鐘也不再重發。
        fakeTime = fakeTime.add(const Duration(seconds: 6));
        space500.notifyListeners();
        await tester.pump();
        await tester.pump();
        expect(api500.requests.where((r) => r.$2 == '/sessions/s1/memory-guard'), hasLength(2));

        fakeTime = fakeTime.add(const Duration(seconds: 16));
        space500.notifyListeners();
        await tester.pump();
        await tester.pump();
        expect(api500.requests.where((r) => r.$2 == '/sessions/s1/memory-guard'), hasLength(3));

        fakeTime = fakeTime.add(const Duration(minutes: 2));
        space500.notifyListeners();
        await tester.pump();
        expect(api500.requests.where((r) => r.$2 == '/sessions/s1/memory-guard'), hasLength(3));

        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 11));
      });
    });

    group('頁內提示去重、文案與狀態重複文字過濾', () {
      test('MemoryGuardInAppNotifier：同會話不提示、同事故非終態不重複、到達終態再提示一次', () {
        final notifier = MemoryGuardInAppNotifier();
        final signaled = MemoryGuardIncident(
          incidentId: 'inc-toast-1',
          sessionId: 's2',
          at: _now - 5000,
          outcome: MemoryGuardIncidentOutcome.signaled,
          processName: 'python3',
        );
        final killed = MemoryGuardIncident(
          incidentId: 'inc-toast-1',
          sessionId: 's2',
          at: _now - 5000,
          updatedAt: _now - 1000,
          outcome: MemoryGuardIncidentOutcome.killed,
          processName: 'python3',
          rssBytes: 1.6 * 1024 * 1024 * 1024,
        );

        // 其他會話首次 signaled -> 提示；重複 signaled -> 不提示。
        expect(notifier.shouldNotify(signaled, viewingSameSession: false), isTrue);
        expect(notifier.shouldNotify(signaled, viewingSameSession: false), isFalse);
        // 推進到終態 killed -> 再提示一次；終態重播 -> 不再提示。
        expect(notifier.shouldNotify(killed, viewingSameSession: false), isTrue);
        expect(notifier.shouldNotify(killed, viewingSameSession: false), isFalse);

        // 正在看同一會話：不提示；但若最初是 signaled，切去別頁後到達終態 killed 時仍應提示一次。
        final inc2Sig = MemoryGuardIncident(
          incidentId: 'inc-toast-2',
          sessionId: 's1',
          at: _now - 4000,
          outcome: MemoryGuardIncidentOutcome.signaled,
          processName: 'node',
        );
        final inc2Failed = MemoryGuardIncident(
          incidentId: 'inc-toast-2',
          sessionId: 's1',
          at: _now - 4000,
          updatedAt: _now - 1000,
          outcome: MemoryGuardIncidentOutcome.failed,
          processName: 'node',
        );
        expect(notifier.shouldNotify(inc2Sig, viewingSameSession: true), isFalse);
        expect(notifier.shouldNotify(inc2Failed, viewingSameSession: false), isTrue);
        expect(notifier.shouldNotify(inc2Failed, viewingSameSession: false), isFalse);

        // 正在看同一會話時直接看到終態 killed -> 不提示，之後重播也不提示。
        final inc3 = MemoryGuardIncident(
          incidentId: 'inc-toast-3',
          sessionId: 's1',
          at: _now,
          outcome: MemoryGuardIncidentOutcome.killed,
          processName: 'cargo',
        );
        expect(notifier.shouldNotify(inc3, viewingSameSession: true), isFalse);
        expect(notifier.shouldNotify(inc3, viewingSameSession: false), isFalse);
      });

      test('memoryGuardInAppNotice 與狀態重複文案濾除', () {
        final inc = MemoryGuardIncident(
          incidentId: 'inc-notice',
          sessionId: 's2',
          sessionTitle: '后备标题',
          at: _now,
          outcome: MemoryGuardIncidentOutcome.killed,
          processName: 'python3',
          rssBytes: 1.6 * 1024 * 1024 * 1024,
        );
        final withName = memoryGuardInAppNotice(inc, sessionName: '数据分析脚本');
        expect(withName.title, '内存保护 · 数据分析脚本');
        expect(withName.note, '内存不足，已结束 python3（当时占用 1.6 GB）。会话仍在运行。');

        final fallbackTitle = memoryGuardInAppNotice(inc);
        expect(fallbackTitle.title, '内存保护 · 后备标题');

        final hostOnly = memoryGuardInAppNotice(
          MemoryGuardIncident(incidentId: 'inc-host', at: _now, outcome: MemoryGuardIncidentOutcome.noCandidate),
        );
        expect(hostOnly.title, '本机内存保护');
        expect(hostOnly.note, '本机内存不足，未找到可安全结束的会话程序。');

        // reason 與 label 相同時不重複顯示 detail；未就緒時保留 pendingDetail。
        final unsupportedDup = memoryGuardStatusView(
          const MemoryGuardState(
            supported: false,
            reason: '此系统暂不支持内存保护',
            requestedMode: MemoryGuardMode.off,
            effectiveMode: MemoryGuardMode.off,
            revision: 0,
            thresholds: MemoryGuardThresholds(),
            capabilities: MemoryGuardCapabilities(supported: false),
          ),
        );
        expect(unsupportedDup.label, '此系统暂不支持内存保护');
        expect(unsupportedDup.detail, isNull);

        final notReadyDup = memoryGuardStatusView(
          const MemoryGuardState(
            supported: true,
            reason: '守护程序未就绪',
            requestedMode: MemoryGuardMode.notify,
            effectiveMode: MemoryGuardMode.off,
            revision: 2,
            effectiveRevision: 1,
            thresholds: MemoryGuardThresholds(),
            capabilities: MemoryGuardCapabilities(supported: true, guardReady: false),
          ),
        );
        expect(notReadyDup.label, '守护程序未就绪');
        expect(notReadyDup.detail, contains('已请求切换为「仅提醒」'));
      });
    });
  });
}
