// 設定服務器區的「连接方式」（畫面在 lib/pages/settings/connection_page.dart）：
// - 資料與規則（lib/logic/connection_guidance.dart）：七種 tailnet 狀態、附近連接的意圖與生效分開、PATCH 只帶允許的欄位、
//   實例名稱的限制、錯誤代碼對應文案、朗讀的文字。
// - 只在 `capabilities.connectionGuidance` 為 true 時出現；經中轉查看其他伺服器、命令面板、直接開啟時都照能力擋住。
// - 修改一律帶 expectedRevision；revision_changed 要刷新、port_in_use 提供「重新选择端口」（reselectPort:true）。
// - 並行：較早送出的讀取晚到時不蓋掉較新的 revision；保存期間送出的名稱接著保存；保存逾時後重新讀取確認。
// - 假資料照後端實際的文案與回應形狀（server/src/discovery/tailnet.rs、admin.rs）。
// - 指紋：8 組大寫十六進位、複製完整指紋、朗讀（假的語音合成，念完按鈕回到「朗读指纹」）。
// - 截圖：tailnet 的 private、no_serve、conflict，附近連接開啟與錯誤，指紋顯示；手機 390×844 與電腦 1280×860、淺色與深色。
import 'dart:async';

import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/logic/backend_info.dart';
import 'package:tap_code/logic/connection_guidance.dart';
import 'package:tap_code/logic/nearby_fingerprint.dart';
import 'package:tap_code/logic/settings_nav.dart';
import 'package:tap_code/pages/palette.dart' show paletteItems;
import 'package:tap_code/pages/settings/settings.dart';
import 'package:tap_code/platform/speech.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/controls.dart' show LabeledField;
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'pages_fakes.dart' show Opener, PagesApi, PagesWorkspace, pagesNow;
import 'settings_test.dart' show FakeWorkspace, fakeInfo;

final _spkiBytes = List<int>.generate(32, (i) => (i * 37 + 11) % 256);
final _spki = encodeSpkiSha256Base64Url(_spkiBytes);
final _groups = fingerprintGroupsOfBytes(_spkiBytes);

const _interfaces = [
  {'id': 'en0', 'label': '以太网 en0 · 192.168.1.20'},
  {'id': 'en1', 'label': 'Wi-Fi en1 · 192.168.1.36'},
];

// 以下 tailnet 的回應照後端實際的文案與形狀（server/src/discovery/tailnet.rs）：
// 診斷」）：private 沒有 reason；no_serve 的示範命令是 `tailscale serve --bg http://<回環位址:埠>`。
const _private = {'state': 'private', 'privateUrl': 'https://build-01.tail1a2b3c.ts.net', 'cliVersion': '1.80.2'};

const _noServe = {
  'state': 'no_serve',
  'reason': '尚未配置 Tailscale Serve',
  'cliVersion': '1.80.2',
  'serveExample': 'tailscale serve --bg http://127.0.0.1:3001',
};

const _conflict = {'state': 'conflict', 'reason': 'Tailscale Funnel 已将执行内核开放至公网', 'cliVersion': '1.80.2'};

/// conflict 的另一種原因：私有 Serve 未指向執行內核的實際監聽位址，與公開入口無關（小標籤不能寫成「公开」）。
const _conflictOtherTarget = {'state': 'conflict', 'reason': 'Tailscale Serve 未指向执行内核的实际监听地址', 'cliVersion': '1.80.2'};

/// 後端在 B 階段（尚未接上 TLS 與廣播）的預設回應：沒有網卡、記住了開啟但無法生效、沒有實例名稱與埠。
const _stageB = {
  'revision': 1,
  'interfaces': <Object?>[],
  'warnings': <Object?>[],
  'tailnet': {'state': 'not_installed', 'reason': '未找到 Tailscale 命令'},
  'nearby': {'enabled': true, 'effective': false, 'reason': '无法安全开启附近连接'},
};

Map<String, Object?> _on() => {
  'enabled': true,
  'effective': true,
  'interfaceId': 'en0',
  'port': 47321,
  'instanceName': 'Tap-Code-7QX4',
  'authority': 'tap-code-7qx4.local:47321',
  'spkiSha256': _spki,
};

const _off = {'enabled': false, 'effective': false, 'interfaceId': 'en0', 'instanceName': 'Tap-Code-7QX4'};

Map<String, Object?> _payload({
  int revision = 3,
  Map<String, Object?> tailnet = _private,
  Map<String, Object?>? nearby,
  List<Object?> interfaces = _interfaces,
  List<Object?> warnings = const [],
}) => {
  'revision': revision,
  'interfaces': interfaces,
  'warnings': warnings,
  'tailnet': tailnet,
  'nearby': nearby ?? _on(),
};

ApiError _coded(int status, String code) =>
    ApiError(connectErrorFallback(code), status, {'code': code, 'error': connectErrorFallback(code)});

/// 後端回的文案（第 8.4 節）：測試照代碼給，畫面上應該照同一段顯示。
String connectErrorFallback(String code) => switch (code) {
  'revision_changed' => '设置已变化，请刷新后重试',
  'port_in_use' => '端口已被占用，未更改原有服务',
  'direct_admin_required' => '请通过已验证的直接连接管理附近连接',
  _ => '请求格式有误',
};

/// 假的後端：`/info` 帶 connectionGuidance，`/system/connection-guidance` 照 [guidance] 與 [onPatch]。
class _Backend {
  _Backend(this.guidance, {this.capable = true});

  Map<String, Object?> guidance;
  final bool capable;
  Object? Function(Map<String, Object?> body)? onPatch;
  Object? readError;
  final patches = <Map<String, Object?>>[];
  var reads = 0;

  /// 「重新检查」送了幾次；[afterRecheck] 給了時重新检查之後換成它（執行內核重試成功）。
  var rechecks = 0;
  Map<String, Object?>? afterRecheck;

  /// 給了時「重新检查」等它完成才回，回的是 [recheckReply]（沒給時照目前的設定）。
  Completer<void>? recheckGate;
  Map<String, Object?>? recheckReply;

  /// 給了時 GET 等它完成才回，回的是送出那一刻的設定（後端先讀設定，再花時間做 tailnet 探測）。
  Completer<void>? readGate;

  /// 給了時 PATCH 等它完成才回。
  Completer<void>? patchGate;

  Object? answer(String method, String path, Object? body) {
    switch ((method, path)) {
      case ('GET', '/info'):
        return fakeInfo(capabilities: {'connectionGuidance': capable});
      case ('GET', '/system/connection-guidance'):
        reads++;
        if (readError case final error?) throw error;
        final snapshot = guidance;
        return readGate?.future.then((_) => snapshot) ?? snapshot;
      case ('PATCH', '/system/connection-guidance'):
        final sent = (body! as Map).cast<String, Object?>();
        patches.add(sent);
        Object? finish() {
          final reply = onPatch?.call(sent);
          if (reply is ApiError) throw reply;
          if (reply is Map<String, Object?>) guidance = reply;
          return guidance;
        }

        return patchGate?.future.then((_) => finish()) ?? finish();
      case ('POST', '/system/connection-guidance/recheck'):
        rechecks++;
        if (afterRecheck case final next?) guidance = next;
        Object? reply() => recheckReply ?? guidance;
        return recheckGate?.future.then((_) => reply()) ?? reply();
    }
    return null;
  }
}

void _viewport(WidgetTester tester, {required bool phone}) {
  if (phone) {
    tester.view.physicalSize = const Size(390 * 2, 844 * 2);
    tester.view.devicePixelRatio = 2;
  } else {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
  }
  addTearDown(tester.view.reset);
}

/// 打開設定的「连接方式」：電腦直接打開那一類，手機從第一層點進去（也驗證第一層列出它）。
Future<FakeWorkspace> _open(
  WidgetTester tester,
  _Backend backend, {
  bool phone = false,
  Brightness brightness = Brightness.light,
  bool enter = true,
  SectionId? section,
  ValueChanged<SettingsController>? onReady,
}) async {
  _viewport(tester, phone: phone);
  final servers = Servers(
    MemoryStore([const Server(id: 'b1', name: '本机', address: 'http://fake', token: 't', device: 'd1')]),
  );
  await servers.load();
  final workspace = FakeWorkspace(Servers(MemoryStore()));
  workspace.api.extra = backend.answer;
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans, brightness: brightness),
      builder: (context, child) => UiScale(
        touch: phone,
        child: TapThemeScope(
          brightness: brightness,
          child: DefaultTextStyle.merge(
            style: const TextStyle(fontFamily: testSans),
            child: child!,
          ),
        ),
      ),
      home: Builder(
        builder: (context) => Opener(
          open: (context) => showSettings(
            context,
            workspace: workspace,
            prefs: Prefs.memory(),
            servers: servers,
            section: section ?? (phone || !enter ? null : SectionId.connection),
            onReady: onReady,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  if (phone && enter) {
    await tester.scrollUntilVisible(find.text('连接方式'), 200, scrollable: find.byType(Scrollable).first);
    await tester.tap(find.text('连接方式'));
    await tester.pumpAndSettle();
  }
  return workspace;
}

/// 把 [finder] 捲到畫面頂端（截圖照那一段）。
Future<void> _scrollTop(WidgetTester tester, Finder finder) async {
  await Scrollable.ensureVisible(tester.element(finder.first), alignment: 0);
  await tester.pumpAndSettle();
}

/// 有轉圈（保存中、檢查中）時 pumpAndSettle 等不到停：只推進幾格。
Future<void> _frames(WidgetTester tester) async {
  for (var i = 0; i < 5; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

Future<void> _tapNow(WidgetTester tester, String text) async {
  await tester.tap(find.text(text).last);
  await _frames(tester);
}

Future<void> _tap(WidgetTester tester, String text) async {
  await tester.ensureVisible(find.text(text).last);
  await tester.pumpAndSettle();
  await tester.tap(find.text(text).last);
  await tester.pumpAndSettle();
}

void main() {
  group('連線引導的資料與規則', () {
    test('七種 tailnet 狀態：reason 優先，private 才有網址，認不得的當成無法確認', () {
      for (final state in TailnetState.values) {
        expect(TailnetState.parse(state.wire), state);
      }
      expect(TailnetState.parse('future_state'), TailnetState.unverified);
      expect(TailnetState.parse(null), TailnetState.unverified);

      final private = TailnetGuidance.fromJson(_private);
      expect(private.privateUrl, 'https://build-01.tail1a2b3c.ts.net');
      expect(private.detail, '本机已加入 tailnet，可通过 https://build-01.tail1a2b3c.ts.net 访问');

      // 非 private 即使帶了網址也不顯示；沒有 reason 時用預設說明。
      final unverified = TailnetGuidance.fromJson({'state': 'unverified', 'privateUrl': 'https://x.ts.net'});
      expect(unverified.privateUrl, isNull);
      expect(unverified.detail, TailnetState.unverified.fallback);
      expect(TailnetGuidance.fromJson(_noServe).detail, _noServe['reason']);
      expect(TailnetGuidance.fromJson(_noServe).serveExample, _noServe['serveExample']);
      expect(tailnetTone(TailnetState.conflict), GuidanceTone.danger);
      expect(tailnetTone(TailnetState.private), GuidanceTone.success);
    });

    test('附近連接：意圖與生效分開，未生效時不給 authority 與指紋，生效時指紋排成 8 組', () {
      final on = NearbyGuidance.fromJson(_on());
      expect(on.fingerprint, _groups);
      expect(nearbyStatus(on).label, '已生效');
      expect(nearbyStatus(on).detail, '已在 tap-code-7qx4.local:47321 发布附近服务。');

      final pending = NearbyGuidance.fromJson({..._on(), 'effective': false, 'reason': '当前网络无法发布附近服务'});
      expect(pending.authority, isNull);
      expect(pending.fingerprint, isNull);
      expect(nearbyStatus(pending), (label: '未生效', detail: '当前网络无法发布附近服务', tone: GuidanceTone.warning));
      expect(nearbyStatus(NearbyGuidance.fromJson(_off)).label, '已关闭');

      // 指紋格式不符：不顯示半份。
      expect(NearbyGuidance.fromJson({..._on(), 'spkiSha256': 'abc'}).fingerprint, isNull);
    });

    test('解析整份回應：介面、提醒與 revision；開啟時用記住的或唯一的介面', () {
      final data = ConnectionGuidance.fromJson(_payload(warnings: ['原有地址可能已提供完整接口。附近连接的限制仅适用于新入口', '', 3]));
      expect(data.revision, 3);
      expect([for (final item in data.interfaces) item.id], ['en0', 'en1']);
      expect(data.warnings, ['原有地址可能已提供完整接口。附近连接的限制仅适用于新入口']);
      expect(data.interfaceForEnable, 'en0');

      final none = ConnectionGuidance.fromJson(_payload(nearby: {'enabled': false, 'effective': false}));
      expect(none.interfaceForEnable, isNull);
      final single = ConnectionGuidance.fromJson(
        _payload(nearby: {'enabled': false, 'effective': false}, interfaces: [_interfaces.first]),
      );
      expect(single.interfaceForEnable, 'en0');
      // 記住的介面已不在清單裡：不沿用。
      final gone = ConnectionGuidance.fromJson(
        _payload(nearby: {'enabled': false, 'effective': false, 'interfaceId': 'en9'}),
      );
      expect(gone.interfaceForEnable, isNull);
      expect(ConnectionGuidance.fromJson(const {}).interfaces, isEmpty);
    });

    test('PATCH 本文只帶允許的欄位；關閉時不帶 reselectPort', () {
      expect(nearbyPatch(revision: 4, enabled: true, interfaceId: 'en0'), {
        'expectedRevision': 4,
        'nearby': {'enabled': true, 'interfaceId': 'en0'},
      });
      expect(nearbyPatch(revision: 4, enabled: true, interfaceId: 'en0', reselectPort: true), {
        'expectedRevision': 4,
        'nearby': {'enabled': true, 'interfaceId': 'en0', 'reselectPort': true},
      });
      expect(nearbyPatch(revision: 4, enabled: false, reselectPort: true), {
        'expectedRevision': 4,
        'nearby': {'enabled': false},
      });
    });

    test('實例名稱：1–40 個字元、不含控制字元、DNS-SD 標籤不超過 63 bytes', () {
      expect(validateInstanceName('Tap-Code-7QX4'), isNull);
      expect(validateInstanceName('  '), '请输入名称');
      expect(validateInstanceName('a\nb'), '不能包含换行或控制字符');
      expect(validateInstanceName('x' * 41), '不能超过 40 个字符');
      expect(validateInstanceName('x' * 40), isNull);
      // 22 個漢字是 66 bytes。
      expect(validateInstanceName('服' * 22), '名称过长，请缩短');
      expect(validateInstanceName('服' * 21), isNull);
    });

    test('錯誤文案照第 8.4 節；連不上照 Api 的說法', () {
      expect(guidanceErrorMessage(_coded(409, 'revision_changed')), '设置已变化，请刷新后重试');
      expect(guidanceErrorMessage(_coded(409, 'port_in_use')), '端口已被占用，未更改原有服务');
      expect(guidanceErrorMessage(_coded(403, 'direct_admin_required')), '请通过已验证的直接连接管理附近连接');
      expect(guidanceErrorMessage(const ApiError('x', 400, {'code': 'invalid_interface'})), '请选择可用的局域网接口');
      expect(guidanceErrorMessage(const ApiError('x', 503, {'code': 'tls_unavailable'})), '无法安全开启附近连接');
      expect(guidanceErrorMessage(const ApiError.unreachable()), '无法连接执行内核');
      expect(guidanceErrorMessage(const ApiError('没有', 404)), '此服务器尚未提供连接方式设置');
      expect(isRevisionChanged(_coded(409, 'revision_changed')), isTrue);
      expect(isPortInUse(_coded(409, 'port_in_use')), isTrue);
      expect(isPortInUse(StateError('x')), isFalse);
    });

    test('狀態小標籤不推定原因；只有沒有 reason 時才用預設說明', () {
      // conflict 有多種與公開入口無關（例如 Serve 未指向執行內核監聽位址），not_logged_in 也可能是「尚未获得…批准」。
      for (final state in TailnetState.values) {
        expect(state.title, isNot(contains('公开')));
        expect(state.title, isNot(contains('登录')));
      }
      final otherTarget = TailnetGuidance.fromJson(_conflictOtherTarget);
      expect(otherTarget.state.title, '需要处理');
      expect(otherTarget.detail, 'Tailscale Serve 未指向执行内核的实际监听地址');
      final approval = TailnetGuidance.fromJson({'state': 'not_logged_in', 'reason': '本机尚未获得 Tailscale 网络管理员批准'});
      expect(approval.state.title, '未就绪');
      expect(approval.detail, '本机尚未获得 Tailscale 网络管理员批准');
      // 後端的文案與預設說明不同：截圖上分得出畫的是哪一個。
      expect(TailnetGuidance.fromJson(_noServe).detail, '尚未配置 Tailscale Serve');
      expect(TailnetGuidance.fromJson(const {'state': 'no_serve'}).detail, TailnetState.noServe.fallback);
      expect(TailnetState.noServe.fallback, isNot(_noServe['reason']));
    });

    test('保存逾時後重新讀取：revision 前進且意圖一致才算已保存', () {
      final after = ConnectionGuidance.fromJson(_payload(revision: 4));
      expect(patchLanded(after, revision: 3, enabled: true, interfaceId: 'en0'), isTrue);
      expect(patchLanded(after, revision: 3, enabled: true, instanceName: 'Tap-Code-7QX4'), isTrue);
      expect(patchLanded(after, revision: 4, enabled: true), isFalse);
      expect(patchLanded(after, revision: 3, enabled: false), isFalse);
      expect(patchLanded(after, revision: 3, enabled: true, interfaceId: 'en1'), isFalse);
      expect(patchLanded(after, revision: 3, enabled: true, instanceName: '书房'), isFalse);
    });

    test('朗讀的文字：組號與每個字元逐一讀出，保留前導零', () {
      final text = fingerprintSpeech(['0A1B2C3D', 'FFFFFFFF']);
      expect(text, '第 1 组：0、A、1、B、2、C、3、D。 第 2 组：F、F、F、F、F、F、F、F。');
    });
  });

  group('設定導覽', () {
    testWidgets('經中轉查看其他伺服器：「连接方式」打不開，已開著的頁面收起，不再讀接口', (tester) async {
      final backend = _Backend(_payload());
      late SettingsController controller;
      await _open(tester, backend, onReady: (value) => controller = value);
      expect(find.text('附近连接'), findsWidgets);
      expect(controller.canOpen(SectionId.connection), isTrue);
      final reads = backend.reads;

      controller.pick('r1');
      await tester.pumpAndSettle();
      expect(controller.viewingRelay, isTrue);
      expect(controller.canOpen(SectionId.connection), isFalse);
      expect(find.text('允许在局域网发现'), findsNothing);
      expect(backend.reads, reads);
    });

    testWidgets('能力為 false 時直接開啟（舊連結、記住的分類）：不建立頁面、不讀接口', (tester) async {
      final backend = _Backend(_payload(), capable: false);
      final workspace = await _open(tester, backend, section: SectionId.connection);
      expect(find.text('此服务器尚未提供连接方式设置'), findsOneWidget);
      expect(find.text('请切回直接连接后修改此设置。'), findsNothing);
      expect(find.text('允许在局域网发现'), findsNothing);
      expect(backend.reads, 0);
      expect(workspace.api.requests.where((item) => item.$2 == '/system/connection-guidance'), isEmpty);
    });

    test('命令面板只在執行內核宣告 connectionGuidance 時列出「连接方式」', () {
      List<String> ids(bool capable) {
        final workspace = PagesWorkspace(PagesApi({}), sessions: const []);
        workspace.spaces.first.info = BackendInfo.fromJson(
          fakeInfo(capabilities: {'connectionGuidance': capable}).cast<String, dynamic>(),
        );
        return [
          for (final item in paletteItems(
            workspace: workspace,
            activeId: null,
            recent: const [],
            now: pagesNow,
            onNew: () {},
            onSelect: (_) {},
            onSearch: () {},
            onSection: (_) {},
          ))
            item.id,
        ];
      }

      expect(ids(true), contains('settings-connection'));
      expect(ids(false), isNot(contains('settings-connection')));
    });

    test('只在提供連線引導時列出「连接方式」，舊連結也不指向它', () {
      List<SectionId> access(bool on) =>
          settingCategoriesFor(connectionGuidance: on)
              .firstWhere((category) => category.id == SettingCategoryId.access)
              .sections;
      expect(access(false), isNot(contains(SectionId.connection)));
      expect(
        access(true),
        containsAllInOrder([SectionId.lan, SectionId.servers, SectionId.device, SectionId.connection]),
      );
      expect(sectionOrderFor(connectionGuidance: false), isNot(contains(SectionId.connection)));
      expect(withConnectionGuidanceSetting(false).containsKey(SectionId.connection), isFalse);
      expect(withConnectionGuidanceSetting(true)[SectionId.connection]!.label, '连接方式');
      expect(resolveSettingTarget('connection-fingerprint'), isNull);
      expect(
        resolveSettingTarget('connection-fingerprint', connectionGuidance: true),
        const SettingSectionTarget(SectionId.connection, itemId: 'connection-fingerprint'),
      );
      expect(
        searchSettings('指纹', withConnectionGuidanceSetting(true)).map((hit) => hit.id),
        contains(SectionId.connection),
      );
    });

    testWidgets('執行內核沒有宣告 connectionGuidance（舊版、經中轉或附近入口）：不顯示「连接方式」、不讀接口', (tester) async {
      final backend = _Backend(_payload(), capable: false);
      final workspace = await _open(tester, backend, phone: true, enter: false);
      await tester.scrollUntilVisible(find.text('服务器与连接'), 200, scrollable: find.byType(Scrollable).first);
      expect(find.text('连接方式'), findsNothing);
      expect(backend.reads, 0);
      expect(workspace.api.requests.where((item) => item.$2 == '/system/connection-guidance'), isEmpty);
    });
  });

  group('「连接方式」頁', () {
    testWidgets('後端 B 階段的真實回應：沒有網卡、開啟但未生效、沒有名稱與埠', (tester) async {
      final backend = _Backend(_stageB)..onPatch = (body) => {..._stageB, 'revision': 2, 'nearby': _off};
      await _open(tester, backend);
      expect(find.text('未找到 Tailscale'), findsOneWidget);
      expect(find.text('未找到 Tailscale 命令'), findsOneWidget);
      expect(find.text('未生效'), findsOneWidget);
      expect(find.text('无法安全开启附近连接'), findsOneWidget);
      expect(find.text('未找到可用的局域网接口'), findsOneWidget);
      expect(find.text('端口'), findsNothing);
      expect(find.text('附近连接生效后可显示'), findsOneWidget);
      await _tap(tester, '允许在局域网发现');
      expect(backend.patches.single, {
        'expectedRevision': 1,
        'nearby': {'enabled': false},
      });
    });

    for (final (status, code, text) in [
      (401, 'unauthorized', '访问凭据无效或已被撤销'),
      (400, 'invalid_interface', '请选择可用的局域网接口'),
      (503, 'tls_unavailable', '无法安全开启附近连接'),
      (503, 'storage_unavailable', '无法保存附近连接设置'),
    ]) {
      testWidgets('保存失敗（$status $code）：狀態列照第 8.4 節文案，畫面維持原設定', (tester) async {
        final backend = _Backend(_payload(nearby: _off))
          ..onPatch = (body) => ApiError(text, status, {'code': code, 'error': text});
        await _open(tester, backend);
        await _tap(tester, '允许在局域网发现');
        expect(find.text('保存失败：$text'), findsOneWidget);
        expect(find.text('已关闭'), findsOneWidget);
        expect(find.text('刷新'), findsNothing);
        expect(find.text('重新选择端口'), findsNothing);
      });
    }

    for (final (error, text) in [
      (ApiError('访问凭据无效或已被撤销', 401, {'code': 'unauthorized', 'error': '访问凭据无效或已被撤销'}), '访问凭据无效或已被撤销'),
      (const ApiError('没有这个接口', 404), '此服务器尚未提供连接方式设置'),
      (const ApiError.unreachable(), '无法连接执行内核'),
    ]) {
      testWidgets('讀取失敗（${error.status}）：寫「读取连接方式失败」與原因，可以重試', (tester) async {
        final backend = _Backend(_payload())..readError = error;
        await _open(tester, backend);
        expect(find.text('读取连接方式失败'), findsOneWidget);
        expect(find.text(text), findsOneWidget);
        backend.readError = null;
        await _tap(tester, '重试');
        expect(find.text('允许在局域网发现'), findsOneWidget);
      });
    }

    testWidgets('「检查访问方式」的讀取晚到：不蓋掉保存後較新的 revision', (tester) async {
      final backend = _Backend(_payload(nearby: _off))..onPatch = (body) => _payload(revision: 4, nearby: _on());
      await _open(tester, backend);
      backend.readGate = Completer();
      await tester.ensureVisible(find.text('检查访问方式'));
      await _tapNow(tester, '检查访问方式');
      expect(find.text('正在检查…'), findsOneWidget);

      // 檢查還在等探測時保存：回來的是 revision 4。
      await tester.ensureVisible(find.text('允许在局域网发现'));
      await _tapNow(tester, '允许在局域网发现');
      expect(find.text('已生效'), findsOneWidget);

      // 檢查的回應（送出時讀到的 revision 3、已关闭）這時才到：不採用。
      backend.readGate!.complete();
      await tester.pumpAndSettle();
      expect(find.text('正在检查…'), findsNothing);
      expect(find.text('已生效'), findsOneWidget);
      backend.onPatch = (body) => _payload(revision: 5, nearby: _off);
      await _tap(tester, '允许在局域网发现');
      expect(backend.patches.last['expectedRevision'], 4);
    });

    testWidgets('保存送出後才按檢查、檢查讀到舊 revision 又先回來：較晚回來的保存（revision 較新）仍採用', (tester) async {
      final backend = _Backend(_payload(nearby: _off))
        ..patchGate = Completer()
        ..onPatch = (body) => _payload(revision: 4, nearby: _on());
      await _open(tester, backend);
      await _tapNow(tester, '允许在局域网发现');
      // 檢查後送出，卻先拿到設定鎖：讀到的是 revision 3、已关闭，而且先回來。
      await tester.ensureVisible(find.text('检查访问方式'));
      await _tapNow(tester, '检查访问方式');
      expect(find.text('已关闭'), findsOneWidget);

      backend.patchGate!.complete();
      backend.patchGate = null;
      await tester.pumpAndSettle();
      expect(find.text('已生效'), findsOneWidget);
      expect(find.text('已保存'), findsOneWidget);
      backend.onPatch = (body) => _payload(revision: 5, nearby: _off);
      await _tap(tester, '允许在局域网发现');
      expect(backend.patches.last['expectedRevision'], 4);
    });

    testWidgets('較早送出的檢查在 revision_changed 之後才回來：舊的 revision 不清掉「刷新」', (tester) async {
      final backend = _Backend(_payload(nearby: _off))..onPatch = (body) => _coded(409, 'revision_changed');
      await _open(tester, backend);
      backend.readGate = Completer();
      await tester.ensureVisible(find.text('检查访问方式'));
      await _tapNow(tester, '检查访问方式');
      await tester.ensureVisible(find.text('允许在局域网发现'));
      await _tapNow(tester, '允许在局域网发现');
      expect(find.text('保存失败：设置已变化，请刷新后重试'), findsOneWidget);

      backend.readGate!.complete();
      backend.readGate = null;
      await tester.pumpAndSettle();
      expect(find.text('刷新'), findsOneWidget);
      expect(find.text('保存失败：设置已变化，请刷新后重试'), findsOneWidget);
    });

    testWidgets('「刷新」一律採用讀到的設定：revision 變小（後端資料重設）也換上', (tester) async {
      final backend = _Backend(_payload(nearby: _off))..onPatch = (body) => _coded(409, 'revision_changed');
      await _open(tester, backend);
      await _tap(tester, '允许在局域网发现');
      backend.guidance = _payload(revision: 1, nearby: _on());
      await _tap(tester, '刷新');
      expect(find.text('已生效'), findsOneWidget);
      backend.onPatch = (body) => _payload(revision: 2, nearby: _off);
      await _tap(tester, '允许在局域网发现');
      expect(backend.patches.last['expectedRevision'], 1);
    });

    testWidgets('排隊的名稱遇到 revision_changed：不帶舊的 revision 再撞一次，刷新後才送', (tester) async {
      final backend = _Backend(_payload(nearby: _off))
        ..patchGate = Completer()
        ..onPatch = (body) => _coded(409, 'revision_changed');
      await _open(tester, backend);
      await _tapNow(tester, '允许在局域网发现');
      final field = find.descendant(
        of: find.ancestor(of: find.text('实例名称'), matching: find.byType(LabeledField)),
        matching: find.byType(EditableText),
      );
      await tester.ensureVisible(field);
      await tester.enterText(field, '书房');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await _frames(tester);

      backend.patchGate!.complete();
      backend.patchGate = null;
      await tester.pumpAndSettle();
      expect(backend.patches, hasLength(1));
      expect(find.text('保存失败：设置已变化，请刷新后重试'), findsOneWidget);

      backend
        ..guidance = _payload(revision: 6, nearby: _off)
        ..onPatch = (body) => _payload(revision: 7, nearby: {..._off, 'instanceName': '书房'});
      await _tap(tester, '刷新');
      expect(backend.patches, hasLength(2));
      expect(backend.patches.last, {
        'expectedRevision': 6,
        'nearby': {'enabled': false, 'interfaceId': 'en0', 'instanceName': '书房'},
      });
      expect(tester.widget<EditableText>(field).controller.text, '书房');
    });

    testWidgets('反向代理回沒有代碼的 504：同樣重新讀取確認已保存', (tester) async {
      final backend = _Backend(_payload(nearby: _off));
      backend.onPatch = (body) {
        backend.guidance = _payload(revision: 4, nearby: _on());
        return const ApiError('执行内核请求失败（504）', 504);
      };
      await _open(tester, backend);
      final reads = backend.reads;
      await _tap(tester, '允许在局域网发现');
      expect(backend.reads, reads + 1);
      expect(find.text('已保存'), findsOneWidget);
      expect(find.text('已生效'), findsOneWidget);
    });

    testWidgets('保存期間送出的實例名稱不丟掉：目前的保存結束後接著保存', (tester) async {
      final backend = _Backend(_payload(nearby: _off))
        ..patchGate = Completer()
        ..onPatch = (body) {
          final nearby = (body['nearby']! as Map).cast<String, Object?>();
          return _payload(
            revision: (body['expectedRevision']! as int) + 1,
            nearby: {..._on(), 'enabled': nearby['enabled'], 'instanceName': nearby['instanceName'] ?? 'Tap-Code-7QX4'},
          );
        };
      await _open(tester, backend);
      await _tapNow(tester, '允许在局域网发现');
      expect(backend.patches, hasLength(1));

      final field = find.descendant(
        of: find.ancestor(of: find.text('实例名称'), matching: find.byType(LabeledField)),
        matching: find.byType(EditableText),
      );
      await tester.ensureVisible(field);
      await tester.enterText(field, '书房');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await _frames(tester);
      // 開關的保存還沒回來：名稱先不送。
      expect(backend.patches, hasLength(1));

      backend.patchGate!.complete();
      backend.patchGate = null;
      await tester.pumpAndSettle();
      expect(backend.patches, hasLength(2));
      expect(backend.patches.last, {
        'expectedRevision': 4,
        'nearby': {'enabled': true, 'interfaceId': 'en0', 'instanceName': '书房'},
      });
      expect(tester.widget<EditableText>(field).controller.text, '书房');
      expect(find.text('已保存'), findsOneWidget);
    });

    testWidgets('保存的回應逾時：重新讀取確認已提交就寫「已保存」，沒有提交才寫失敗', (tester) async {
      final backend = _Backend(_payload(nearby: _off));
      // 後端已經提交（revision 4、已開啟），只是回應沒有在時間內回來。
      backend.onPatch = (body) {
        backend.guidance = _payload(revision: 4, nearby: _on());
        return const ApiError.unreachable();
      };
      await _open(tester, backend);
      final reads = backend.reads;
      await _tap(tester, '允许在局域网发现');
      expect(backend.reads, reads + 1);
      expect(find.text('已保存'), findsOneWidget);
      expect(find.textContaining('保存失败'), findsNothing);
      expect(find.text('已生效'), findsOneWidget);

      // 沒有提交：照實寫失敗，但已換上最新的設定（下一次修改帶最新的 revision）。
      backend.onPatch = (body) {
        backend.guidance = _payload(revision: 6, nearby: _on());
        return const ApiError.unreachable();
      };
      await _tap(tester, '允许在局域网发现');
      expect(find.text('保存失败：无法连接执行内核'), findsOneWidget);
      backend.onPatch = (body) => _payload(revision: 7, nearby: _off);
      await _tap(tester, '允许在局域网发现');
      expect(backend.patches.last['expectedRevision'], 6);
    });

    testWidgets('讀取並顯示 tailnet 與附近連接；「检查访问方式」重新讀取', (tester) async {
      final backend = _Backend(_payload(tailnet: _noServe));
      await _open(tester, backend);
      expect(find.text('尚未配置'), findsOneWidget);
      expect(find.text(_noServe['reason']!), findsOneWidget);
      expect(find.text(_noServe['serveExample']!), findsOneWidget);
      expect(find.text('请在服务器上手动执行。Tap-Code 不会执行此命令。'), findsOneWidget);
      expect(find.text('已生效'), findsOneWidget);
      expect(backend.reads, 1);

      backend.guidance = _payload();
      await _tap(tester, '检查访问方式');
      expect(backend.reads, 2);
      expect(find.text('已配置私有访问'), findsOneWidget);
      expect(find.text('https://build-01.tail1a2b3c.ts.net'), findsOneWidget);
      expect(backend.patches, isEmpty);
    });

    testWidgets('經已登入但入口不符時（403 direct_admin_required）照第 8.4 節文案', (tester) async {
      final backend = _Backend(_payload())..readError = _coded(403, 'direct_admin_required');
      await _open(tester, backend);
      expect(find.text('读取连接方式失败'), findsOneWidget);
      expect(find.text('请通过已验证的直接连接管理附近连接'), findsOneWidget);
    });

    testWidgets('開啟附近連接：帶 expectedRevision 與記住的介面，保存後寫「已保存」', (tester) async {
      final backend = _Backend(_payload(nearby: _off))..onPatch = (body) => _payload(revision: 4, nearby: _on());
      await _open(tester, backend);
      expect(find.text('更改自动保存至此服务器'), findsOneWidget);
      expect(find.text('已关闭'), findsOneWidget);
      await _tap(tester, '允许在局域网发现');
      expect(backend.patches, [
        {
          'expectedRevision': 3,
          'nearby': {'enabled': true, 'interfaceId': 'en0'},
        },
      ]);
      expect(find.text('已保存'), findsOneWidget);
      expect(find.text('已生效'), findsOneWidget);

      // 關閉：下一次帶新的 revision。
      backend.onPatch = (body) => _payload(revision: 5, nearby: _off);
      await _tap(tester, '允许在局域网发现');
      expect(backend.patches.last, {
        'expectedRevision': 4,
        'nearby': {'enabled': false, 'interfaceId': 'en0'},
      });
    });

    testWidgets('有幾張網卡又沒選過：不猜、不送，請使用者先選；選了介面才送', (tester) async {
      final backend = _Backend(_payload(nearby: {'enabled': false, 'effective': false}))
        ..onPatch = (body) => _payload(revision: 4, nearby: {..._off, 'interfaceId': 'en1'});
      await _open(tester, backend);
      await _tap(tester, '允许在局域网发现');
      expect(backend.patches, isEmpty);
      expect(find.text('保存失败：请选择可用的局域网接口'), findsOneWidget);

      await _tap(tester, 'Wi-Fi en1 · 192.168.1.36');
      expect(backend.patches.single, {
        'expectedRevision': 3,
        'nearby': {'enabled': false, 'interfaceId': 'en1'},
      });
    });

    testWidgets('revision 已變：寫第 8.4 節文案並提供「刷新」，刷新後用新的 revision', (tester) async {
      final backend = _Backend(_payload(nearby: _off))..onPatch = (body) => _coded(409, 'revision_changed');
      await _open(tester, backend);
      await _tap(tester, '允许在局域网发现');
      expect(find.text('保存失败：设置已变化，请刷新后重试'), findsOneWidget);
      expect(find.text('已关闭'), findsOneWidget);

      // 刷新失敗：原因寫在附近連接的狀態列（使用者剛按的地方），按鈕還在。
      backend.readError = const ApiError.unreachable();
      await _tap(tester, '刷新');
      expect(find.text('读取失败：无法连接执行内核'), findsOneWidget);
      expect(find.text('刷新'), findsOneWidget);

      backend
        ..readError = null
        ..guidance = _payload(revision: 7, nearby: _off);
      await _tap(tester, '刷新');
      expect(find.text('刷新'), findsNothing);
      // 讀到最新的設定後，狀態列不再要求刷新。
      expect(find.textContaining('请刷新后重试'), findsNothing);
      expect(find.text('更改自动保存至此服务器'), findsOneWidget);
      backend.onPatch = (body) => _payload(revision: 8, nearby: _on());
      await _tap(tester, '允许在局域网发现');
      expect(backend.patches.last['expectedRevision'], 7);
    });

    testWidgets('埠被占用：不偷換，按「重新选择端口」才帶 reselectPort:true 重送', (tester) async {
      final backend = _Backend(_payload(nearby: _off))..onPatch = (body) => _coded(409, 'port_in_use');
      await _open(tester, backend);
      await _tap(tester, '允许在局域网发现');
      expect(find.text('保存失败：端口已被占用，未更改原有服务'), findsOneWidget);
      expect(backend.patches.single['nearby'], {'enabled': true, 'interfaceId': 'en0'});

      backend.onPatch = (body) => _payload(revision: 4, nearby: {..._on(), 'port': 47400});
      await _tap(tester, '重新选择端口');
      expect(backend.patches.last, {
        'expectedRevision': 3,
        'nearby': {'enabled': true, 'interfaceId': 'en0', 'reselectPort': true},
      });
      expect(find.text('已保存'), findsOneWidget);
      expect(find.text('重新选择端口'), findsNothing);
      expect(find.text('47400'), findsOneWidget);
    });

    testWidgets('實例名稱：不合格的不送，合格的離開輸入框時保存', (tester) async {
      final backend = _Backend(_payload())
        ..onPatch = (body) => _payload(revision: 4, nearby: {..._on(), 'instanceName': '书房'});
      await _open(tester, backend);
      final field = find.descendant(
        of: find.ancestor(of: find.text('实例名称'), matching: find.byType(LabeledField)),
        matching: find.byType(EditableText),
      );
      await tester.ensureVisible(field);
      // 輸入框最多 40 個字元；22 個漢字未超過字數，但超過 DNS-SD 標籤的 63 bytes。
      await tester.enterText(field, '服' * 22);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(backend.patches, isEmpty);
      expect(find.text('名称过长，请缩短'), findsOneWidget);
      await tester.enterText(field, ' ');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(backend.patches, isEmpty);
      expect(find.text('请输入名称'), findsOneWidget);

      await tester.enterText(field, '书房');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(backend.patches.single, {
        'expectedRevision': 3,
        'nearby': {'enabled': true, 'interfaceId': 'en0', 'instanceName': '书房'},
      });
    });

    testWidgets('显示服务器指纹：8 組大寫十六進位，複製只含八組，朗讀逐字', (tester) async {
      final spoken = <String>[];
      Speech.debugSpeak = (text) async {
        spoken.add(text);
        return true;
      };
      addTearDown(() => Speech.debugSpeak = null);
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String?;
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));

      final backend = _Backend(_payload());
      await _open(tester, backend);
      expect(find.text(_groups.first), findsNothing);
      await _tap(tester, '显示服务器指纹');
      for (final group in _groups) {
        expect(find.text(group), findsOneWidget);
      }
      expect(_groups.join(), matches(RegExp(r'^[0-9A-F]{64}$')));

      await _tap(tester, '复制完整指纹');
      expect(copied, _groups.join(' '));
      expect(find.text('已复制完整指纹'), findsOneWidget);

      await _tap(tester, '朗读指纹');
      expect(spoken, [fingerprintSpeech(_groups)]);
      expect(find.text('停止朗读'), findsOneWidget);
      // 念完：按鈕回到「朗读指纹」，再按一次就再念一遍（不必先按一次沒有作用的「停止朗读」）。
      Speech.debugFinish();
      await tester.pump();
      expect(find.text('朗读指纹'), findsOneWidget);
      await _tap(tester, '朗读指纹');
      expect(spoken, hasLength(2));
      expect(find.text('停止朗读'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets('不能朗讀時照實寫，不假裝念了', (tester) async {
      Speech.debugSpeak = (text) async => false;
      addTearDown(() => Speech.debugSpeak = null);
      await _open(tester, _Backend(_payload()));
      await _tap(tester, '显示服务器指纹');
      await _tap(tester, '朗读指纹');
      expect(find.text('当前设备无法朗读，请逐组读出指纹。'), findsOneWidget);
      expect(find.text('停止朗读'), findsNothing);
    });

    testWidgets('未生效時沒有指紋可顯示', (tester) async {
      await _open(tester, _Backend(_payload(nearby: {..._on(), 'effective': false, 'reason': '当前网络无法发布附近服务'})));
      expect(find.text('附近连接生效后可显示'), findsOneWidget);
      expect(find.text('当前网络无法发布附近服务'), findsOneWidget);
      await _tap(tester, '显示服务器指纹');
      expect(find.text(_groups.first), findsNothing);
    });
  });

  group('朗讀', () {
    // 用一般的 test（真的非同步）：testWidgets 的假時鐘裡，平台訊息的回覆不會自己完成。
    test('原生端回報念完：只認正在念的那一段，換念下一段時上一段被停下的回報不算', () async {
      final messenger = TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final calls = <MethodCall>[];
      const channel = MethodChannel('tap-code/speech');
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return null;
      });
      var done = 0;
      final listening = Speech.done.listen((_) => done++);
      Future<void> finish(int id) => messenger.handlePlatformMessage(
        'tap-code/speech',
        const StandardMethodCodec().encodeMethodCall(MethodCall('done', id)),
        (_) {},
      );
      try {
        expect(await Speech.speak('第一段'), isTrue);
        expect(await Speech.speak('第二段'), isTrue);
        final first = (calls[0].arguments as Map)['id'] as int;
        final second = (calls[1].arguments as Map)['id'] as int;
        expect(calls.map((call) => call.method), ['speak', 'speak']);
        expect((calls[1].arguments as Map)['language'], 'zh-CN');
        expect(second, greaterThan(first));

        // 第一段因換念第二段被停下：原生端回報 done(第一段)，不算念完。
        await finish(first);
        expect(done, 0);
        await finish(second);
        expect(done, 1);
        // 同一段重複回報只算一次。
        await finish(second);
        expect(done, 1);
      } finally {
        await listening.cancel();
        messenger.setMockMethodCallHandler(channel, null);
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });

  group('截圖', () {
    for (final phone in [true, false]) {
      final device = phone ? 'phone' : 'desktop';
      for (final brightness in Brightness.values) {
        final mode = brightness.name;

        for (final (name, tailnet) in [('private', _private), ('no_serve', _noServe), ('conflict', _conflict)]) {
          // 深色沒有專屬處理，只拍淺色（golden_tones.dart）。
          if (brightness == Brightness.light) {
            testWidgets('tailnet $name（$device，$mode）', (tester) async {
              await _open(
                tester,
                _Backend(_payload(tailnet: tailnet)),
                phone: phone,
                brightness: brightness,
              );
              await expectLater(
                find.byType(MaterialApp),
                matchesGoldenFile('goldens/connection_tailnet_${name}_${device}_$mode.png'),
              );
            });
          }
        }

        testWidgets('附近連接開啟（$device，$mode）', (tester) async {
          final backend = _Backend(_payload(warnings: ['原有地址可能已提供完整接口。附近连接的限制仅适用于新入口']));
          await _open(tester, backend, phone: phone, brightness: brightness);
          await _scrollTop(tester, find.text('附近连接'));
          await expectLater(
            find.byType(MaterialApp),
            matchesGoldenFile('goldens/connection_nearby_on_${device}_$mode.png'),
          );
        });

        // 深色沒有專屬處理，只拍淺色（golden_tones.dart）。
        if (brightness == Brightness.light) {
          testWidgets('附近連接錯誤（$device，$mode）', (tester) async {
            final backend = _Backend(_payload(nearby: _off))..onPatch = (body) => _coded(409, 'port_in_use');
            await _open(tester, backend, phone: phone, brightness: brightness);
            await _tap(tester, '允许在局域网发现');
            await _scrollTop(tester, find.text('附近连接'));
            await expectLater(
              find.byType(MaterialApp),
              matchesGoldenFile('goldens/connection_nearby_error_${device}_$mode.png'),
            );
          });
        }

        // 深色沒有專屬處理，只拍淺色（golden_tones.dart）。
        if (brightness == Brightness.light) {
          testWidgets('指紋顯示（$device，$mode）', (tester) async {
            await _open(tester, _Backend(_payload()), phone: phone, brightness: brightness);
            await _tap(tester, '显示服务器指纹');
            await _scrollTop(tester, find.text('显示服务器指纹'));
            await expectLater(
              find.byType(MaterialApp),
              matchesGoldenFile('goldens/connection_fingerprint_${device}_$mode.png'),
            );
          });
        }
      }
    }
  });

  group('附近連接的發布中與重新檢查', () {
    Map<String, Object?> pending(String code, String reason) => {
      'enabled': true,
      'effective': false,
      'interfaceId': 'en0',
      'instanceName': 'Tap-Code-7QX4',
      'reason': reason,
      'reasonCode': code,
    };

    testWidgets('正在发布（announcing）：中性的「正在发布」，每 2 秒重讀，生效後停止', (tester) async {
      final backend = _Backend(_payload(nearby: pending('announcing', '正在发布附近服务')));
      await _open(tester, backend);
      expect(find.text('正在发布'), findsOneWidget);
      expect(find.text('重新检查'), findsNothing);
      final first = backend.reads;
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(backend.reads, first + 1);
      backend.guidance = _payload();
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(backend.reads, first + 2);
      expect(find.text('已生效'), findsOneWidget);
      // 生效之後不再重讀。
      await tester.pump(const Duration(seconds: 10));
      expect(backend.reads, first + 2);
    });

    testWidgets('一直在發布：最多重讀 30 秒（15 次）就停', (tester) async {
      final backend = _Backend(_payload(nearby: pending('announcing', '正在发布附近服务')));
      await _open(tester, backend);
      final first = backend.reads;
      for (var i = 0; i < 25; i++) {
        await tester.pump(const Duration(seconds: 2));
      }
      expect(backend.reads - first, 15);
    });

    testWidgets('本地網路權限被拒：右側「重新检查」，送出後換上執行內核重試的結果', (tester) async {
      final backend = _Backend(_payload(nearby: pending('local_network_denied', '执行内核无法访问本地网络，请检查系统的本地网络权限')));
      await _open(tester, backend);
      expect(find.text('执行内核无法访问本地网络，请检查系统的本地网络权限'), findsOneWidget);
      backend.afterRecheck = _payload();
      await _tap(tester, '重新检查');
      expect(backend.rechecks, 1);
      expect(find.text('已生效'), findsOneWidget);
      expect(find.text('重新检查'), findsNothing);
    });

    testWidgets('重新检查的回應比畫面上的舊（等待期間已讀到較新的「正在发布」）：不採用，但照畫面上的資料繼續重讀', (tester) async {
      final backend = _Backend(_payload(nearby: pending('name_conflict', '名称冲突')));
      await _open(tester, backend);
      backend.recheckGate = Completer<void>();
      backend.recheckReply = _payload(nearby: pending('announcing', '正在发布附近服务'));
      await _tapNow(tester, '重新检查');
      expect(backend.rechecks, 1);
      // 等待期間「检查访问方式」讀到較新的 revision：正在發布，排定重讀。
      backend.guidance = _payload(revision: 4, nearby: pending('announcing', '正在发布附近服务'));
      await _tapNow(tester, '检查访问方式');
      await tester.pump();
      expect(find.text('正在发布'), findsOneWidget);
      // 重新检查回來了，revision 3 比畫面上的 4 舊：不採用（避免取消排定重讀後未重新排定而停在「正在发布」）。
      backend.recheckGate!.complete();
      await tester.pump();
      await tester.pump();
      final before = backend.reads;
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(backend.reads, before + 1);
      backend.guidance = _payload(revision: 4);
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(find.text('已生效'), findsOneWidget);
    });

    testWidgets('重讀的回應比畫面上的舊：照畫面上的資料繼續重讀，不停在「正在发布」', (tester) async {
      final backend = _Backend(_payload(revision: 5, nearby: pending('announcing', '正在发布附近服务')));
      await _open(tester, backend);
      // 下一次重讀拿到舊的 revision（另一個請求較晚回來）：不採用，下一次照樣重讀。
      backend.guidance = _payload(revision: 4, nearby: pending('announcing', '正在发布附近服务'));
      final first = backend.reads;
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(backend.reads, first + 1);
      backend.guidance = _payload(revision: 5);
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(backend.reads, first + 2);
      expect(find.text('已生效'), findsOneWidget);
    });

    testWidgets('名稱衝突、接口不可用也能重新检查；一般的發布失敗（會自動重試）不顯示', (tester) async {
      for (final (code, shown) in [
        ('name_conflict', true),
        ('invalid_interface', true),
        ('broadcast_unavailable', false),
      ]) {
        final backend = _Backend(_payload(nearby: pending(code, '原因')));
        await _open(tester, backend);
        expect(find.text('重新检查'), shown ? findsOneWidget : findsNothing, reason: code);
        await tester.pumpWidget(const SizedBox());
      }
    });
  });
}
