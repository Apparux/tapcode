// 狀態列「更多」小框的開發伺服器列與「项目动作」那一層：照網頁端量的數字比位置與大小（app/tool/spec/measure.mjs 的
// status-more、status-actions* 情境，手機 402×874），點了
// 送出什麼請求、發生什麼，與淺色、深色的截圖（goldens/status_more_*：第一層，跟 status-more-phone-*.png 比；
// goldens/status_actions_*：「项目动作」那一層，跟 status-actions-phone-*.png 比）。資料跟網頁端注入的同一份：開著 5173
// （node）與 8080（python3），tap-code.json 有三個動作，「开发」的終端開著、前景是 node；這個頁面正在輸入。小框右緣
// 對齊「更多」那顆按鈕、往左收到離畫面左邊 12，底邊在按鈕上方 6（按鈕的上緣 843.9）。「插件」那一層（status-plugins 情境）：
// 本機裝好的三個預設插件一個一列，點了直接啟用或停用，「管理插件」收起小框、打開設定的插件市場（goldens/status_plugins_*）。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/api/stream.dart';
import 'package:tap_code/logic/plugins.dart';
import 'package:tap_code/pages/session/more_panel.dart';
import 'package:tap_code/state/plugins.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/ui/status_popover.dart';

import 'golden_tones.dart';
import 'login_test.dart' show enabled, phone, wrap;

/// 網頁端注入的 tap-code.json（三個動作；「检查」的命令長，放不下時名稱也被截一點）。
const actionsJson =
    '{"actions":[{"name":"开发","command":"npm run dev"},{"name":"测试","command":"npm test","icon":"test"},'
    '{"name":"检查","command":"npx tsc --noEmit -p . && npx prettier --check src","icon":"check"}]}';

/// 會話底下的附屬終端（事件連線推來的 `shells`）。
Session shell(String id, String title, {String status = 'running'}) =>
    Session(id: id, projectId: 'p1', title: title, agent: 'shell', createdAt: 1, status: status, parent: 's1');

/// 不連後端的 API：tap-code.json、前景程式、開終端、再跑一次，記下每一次請求。
class FakeApi extends Api {
  FakeApi() : super('http://127.0.0.1:1', 't');

  final requests = <String>[];

  /// tap-code.json 的內容；`fileFailure` 給了就讀不到，`file` 給了就等它（還在讀）。
  String content = actionsJson;
  Object? fileFailure;
  Completer<void>? file;

  /// 各終端前景正在跑的程式（沒寫的是 null：殼層在等輸入）。
  Map<String, String> foreground = {'sh-dev': 'node'};

  /// 開終端失敗的原因。
  Object? openFailure;

  /// 本機的插件（三個預設插件都裝了、啟用著）；切換失敗的原因。
  final enabled = {'code-highlight': true, 'diagrams': true, 'lang-convert': true};
  Object? toggleFailure;

  Map<String, dynamic> get pluginList => {
    'folder': 'plugins',
    'plugins': [
      for (final (id, name, icon) in const [
        ('code-highlight', '代码高亮', 'code-xml'),
        ('diagrams', '图表与公式', 'workflow'),
        ('lang-convert', '语言转换', 'languages'),
      ])
        {
          'manifest': {'id': id, 'name': name, 'icon': icon},
          'installed': true,
          'enabled': enabled[id],
          'supported': true,
        },
    ],
  };

  @override
  Future<T> patch<T>(String path, [Object? body]) async {
    requests.add('PATCH $path ${jsonEncode(body)}');
    if (toggleFailure case final failure?) throw failure;
    final id = path.split('/').last;
    enabled[id] = (body! as Map)['enabled'] as bool;
    return jsonDecode(jsonEncode(pluginList)) as T;
  }

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    requests.add('GET $path');
    if (path == '/sessions/s1/settings/actions') {
      if (file case final file?) await file.future;
      if (fileFailure case final failure?) throw failure;
      return <String, dynamic>{'content': content, 'etag': 'e1', 'exists': true} as T;
    }
    final found = RegExp(r'^/sessions/([^/]+)/foreground$').firstMatch(path);
    if (found != null) return <String, dynamic>{'command': foreground[found.group(1)]} as T;
    throw const ApiError('后端请求失败（404）', 404);
  }

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    requests.add('POST $path ${jsonEncode(body)}');
    if (path == '/sessions/s1/shells') {
      if (openFailure case final failure?) throw failure;
      final title = (body as Map)['title'] as String;
      return <String, dynamic>{
        'id': 'sh-new',
        'projectId': 'p1',
        'title': title,
        'agent': 'shell',
        'createdAt': 2,
        'status': 'running',
        'parent': 's1',
      } as T;
    }
    return <String, dynamic>{} as T;
  }
}

class FakeSpace extends ServerSpace {
  FakeSpace(this.fake) : super(const Server(id: 's1', name: '本机', address: 'http://127.0.0.1:1', token: 't'));

  final FakeApi fake;

  /// 本機的插件清單（已經讀到）。
  late final plugins = PluginStore(fake)..list = PluginList.fromJson(fake.pluginList);

  @override
  Api get api => fake;
}

/// 這個頁面正在輸入（設備那一列寫「1 台 · 这个页面正在输入」）。
final devices = [
  SessionDevice({'id': 'me', 'device': 'd1', 'name': 'iPhone', 'controlling': true, 'since': 1}),
];

/// 截圖的那一塊：整個畫面（402×874，1 倍）。小框畫在這一塊自己的 Overlay 裡，才截得到。
const shot = ValueKey('more-shot');

/// 點了發生的事。
class Calls {
  final list = <String>[];
}

/// 整個畫面：狀態列上「更多」那顆按鈕（左 230、上緣 843.9、30×26 縮放），小框從它上方冒出來。
Widget scene(
  FakeSpace space,
  Calls calls, {
  List<int> ports = const [5173, 8080],
  bool locked = false,
  ValueListenable<bool>? lockedLater,
  bool actions = true,
}) => RepaintBoundary(
  key: shot,
  child: Overlay(
    // Overlay 只在第一次建立時放進 initialEntries：開著時要換的資料（輸入換到另一台）經 [lockedLater] 給。
    initialEntries: [
      OverlayEntry(
        builder: (context) => ValueListenableBuilder(
          valueListenable: lockedLater ?? ValueNotifier(locked),
          builder: (context, locked, _) => Stack(
            children: [
              Positioned(
                left: 230,
                top: 843.9,
                width: 30 * 13 / 14,
                height: 26 * 13 / 14,
                child: StatusPopover(
                  name: '更多状态',
                  width: 320,
                  open: true,
                  onClose: () => calls.list.add('收起'),
                  builder: (context, close) => MorePanel(
                    devices: devices,
                    self: 'me',
                    mine: true,
                    ports: ports,
                    locked: locked,
                    onPort: (port) => calls.list.add('预览 $port'),
                    actions: actions
                        ? (
                            space: space,
                            session: 's1',
                            onTerminal: () => calls.list.add('终端'),
                            onEdit: () => calls.list.add('编辑动作'),
                          )
                        : null,
                    onSwitch: () => calls.list.add('切换'),
                    onKick: (id) => calls.list.add('断开 $id'),
                    plugins: space.plugins,
                    onPlugins: () => calls.list.add('设置 插件'),
                    onClose: close,
                    onMissing: (name) => calls.list.add('未做 $name'),
                  ),
                  child: const SizedBox.expand(),
                ),
              ),
            ],
          ),
        ),
      ),
    ],
  ),
);

Future<void> show(
  WidgetTester tester,
  FakeSpace space,
  Calls calls, {
  Brightness brightness = Brightness.light,
  List<int> ports = const [5173, 8080],
  bool locked = false,
  bool actions = true,
}) async {
  await phone(tester);
  // 先拿掉上一個情境（同一個測試裡換資料時，小框的狀態不沿用）。
  await tester.pumpWidget(const SizedBox());
  await tester.pumpWidget(wrap(scene(space, calls, ports: ports, locked: locked, actions: actions), brightness));
  // 小框在下一格才打開（StatusPopover 的 _sync），再等冒出來的過場與 tap-code.json 讀進來。
  await tester.pump();
  await tester.pumpAndSettle();
}

/// 打開「项目动作」那一層（等換層的過場、各動作的前景問完）。
Future<void> openActions(WidgetTester tester) async {
  await tester.tap(find.bySemanticsLabel(RegExp(r'^项目动作 ')));
  await tester.pumpAndSettle();
}

FakeSpace spaceWith(FakeApi api, [List<Session> shells = const []]) =>
    FakeSpace(api)..shells = {for (final item in shells) item.id: item};

void main() {
  testWidgets('保留給離線裝置的輸入權不算空位；確認才切換', (tester) async {
    await phone(tester);
    var requested = false;
    await tester.pumpWidget(
      wrap(
        DevicesPanel(
          devices: const [],
          self: 'test',
          mine: false,
          reserved: true,
          onSwitch: () => requested = true,
          onKick: (_) {},
        ),
        Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('控制权保留在另一台设备。'), findsOneWidget);
    expect(find.text('当前没有设备持有输入权。'), findsNothing);
    await tester.tap(find.text('切换到这台输入'));
    await tester.pumpAndSettle();
    expect(requested, isFalse);
    await tester.tap(find.text('确认切换'));
    expect(requested, isTrue);
  });

  for (final brightness in lightOnly) {
    testWidgets('「更多」小框：開發伺服器、项目动作、设备、插件（${brightness.name}）', (tester) async {
      final api = FakeApi();
      await show(tester, spaceWith(api, [shell('sh-dev', '开发')]), Calls(), brightness: brightness);
      expect(find.bySemanticsLabel('项目动作 3 个'), findsOneWidget);
      await expectLater(find.byKey(shot), matchesGoldenFile('goldens/status_more_${brightness.name}.png'));
    });

    testWidgets('「项目动作」那一層：「开发」运行中、命令放不下時截斷（${brightness.name}）', (tester) async {
      final api = FakeApi();
      await show(tester, spaceWith(api, [shell('sh-dev', '开发')]), Calls(), brightness: brightness);
      await openActions(tester);
      expect(find.text('运行中'), findsOneWidget);
      await expectLater(find.byKey(shot), matchesGoldenFile('goldens/status_actions_${brightness.name}.png'));
    });
  }

  testWidgets('第一層的排法：一列 34 高、隔 2，開發伺服器是品牌色，小框寬度依手機比例收斂', (tester) async {
    final api = FakeApi();
    await show(tester, spaceWith(api), Calls());
    final pop = tester.getRect(find.bySemanticsLabel('更多状态'));
    // 手機寬度依 320 * 13/14 * 0.88 收斂為 261.49；內距 5 加框 1 共 6，5 列 34 高、隔 2 共 190 高。
    expect(pop.left, moreOrLessEquals(12, epsilon: 0.1));
    expect(pop.width, moreOrLessEquals(261.49, epsilon: 0.1));
    expect(pop.bottom, moreOrLessEquals(837.9, epsilon: 0.1));
    expect(pop.height, moreOrLessEquals(190, epsilon: 0.5));
    final labels = ['预览开发服务器 :5173', '预览开发服务器 :8080', '项目动作 3 个', '设备 1 台 · 这个页面正在输入', '插件 3 个启用中'];
    for (final (index, label) in labels.indexed) {
      final row = tester.getRect(find.bySemanticsLabel(label));
      expect(row.top - pop.top, moreOrLessEquals(6 + index * 36.0, epsilon: 0.1), reason: label);
      expect(row.height, moreOrLessEquals(34, epsilon: 0.1), reason: label);
      expect(row.width, moreOrLessEquals(249.49, epsilon: 0.1), reason: label);
    }
    // 名稱從 x=48 開始（框+內距 6、列左內距 8、圖示 14、間隔 8）。
    final name = tester.getRect(find.text('预览开发服务器').first);
    expect(name.left, moreOrLessEquals(48, epsilon: 0.1));
    expect(tester.widget<Text>(find.text('预览开发服务器').first).style!.fontSize, moreOrLessEquals(11.8, epsilon: 0.001));
    expect(tester.widget<Text>(find.text(':5173')).style!.fontSize, moreOrLessEquals(11.0, epsilon: 0.001));
    // 值靠右：沒有箭頭的貼著右邊留的 8，有箭頭的在箭頭（13.5）左邊 8。
    expect(tester.getRect(find.text(':5173')).right, moreOrLessEquals(259.49, epsilon: 0.2));
    expect(tester.getRect(find.text('3 个')).right, moreOrLessEquals(237.99, epsilon: 0.2));
  });

  testWidgets('點開發伺服器：收起小框、打開那個連接埠的預覽；輸入在另一台時預覽與插件按不下，设备照樣能點', (tester) async {
    final api = FakeApi();
    final calls = Calls();
    await show(tester, spaceWith(api), calls);
    await tester.tap(find.bySemanticsLabel('预览开发服务器 :8080'));
    await tester.pump();
    expect(calls.list, ['收起', '预览 8080']);

    final locked = Calls();
    await show(tester, spaceWith(FakeApi()), locked, locked: true);
    expect(enabled(tester, '预览开发服务器 :5173'), isFalse);
    expect(enabled(tester, '插件 3 个启用中'), isFalse);
    expect(enabled(tester, '设备 1 台 · 这个页面正在输入'), isTrue);
    await tester.tap(find.bySemanticsLabel('预览开发服务器 :5173'));
    await tester.pump();
    expect(locked.list, isEmpty);
    // 设备照樣點得進去。
    await tester.tap(find.bySemanticsLabel('设备 1 台 · 这个页面正在输入'));
    await tester.pumpAndSettle();
    expect(find.text('连接此会话的设备'), findsOneWidget);
  });

  testWidgets('小框開著時輸入換到另一台：預覽那一列跟著按不下', (tester) async {
    final locked = ValueNotifier(false);
    await phone(tester);
    await tester.pumpWidget(wrap(scene(spaceWith(FakeApi()), Calls(), lockedLater: locked), Brightness.light));
    await tester.pump();
    await tester.pumpAndSettle();
    expect(enabled(tester, '预览开发服务器 :5173'), isTrue);
    locked.value = true;
    await tester.pump();
    expect(enabled(tester, '预览开发服务器 :5173'), isFalse);
  });

  testWidgets('沒有開發伺服器時沒有那幾列；終端會話沒有「项目动作」；tap-code.json 還在讀時那一列空著、讀到了寫幾個', (tester) async {
    final api = FakeApi();
    await show(tester, spaceWith(api), Calls(), ports: const [], actions: false);
    expect(find.text('预览开发服务器'), findsNothing);
    expect(find.text('项目动作'), findsNothing);
    expect(api.requests, isEmpty);

    final slow = FakeApi()..file = Completer<void>();
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(wrap(scene(spaceWith(slow), Calls()), Brightness.light));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.bySemanticsLabel('项目动作'), findsOneWidget);
    slow.file!.complete();
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('项目动作 3 个'), findsOneWidget);
  });

  testWidgets('「项目动作」那一層的排法：返回列 34、隔 3，一個動作一列 34，「编辑动作…」上面隔 7，小框 192 高', (tester) async {
    final api = FakeApi();
    await show(tester, spaceWith(api, [shell('sh-dev', '开发')]), Calls());
    await openActions(tester);
    // 打開時問一次開著的終端前景在跑什麼。
    expect(api.requests, contains('GET /sessions/sh-dev/foreground'));
    final pop = tester.getRect(find.bySemanticsLabel('更多状态'));
    expect(pop.height, moreOrLessEquals(192, epsilon: 0.5));
    expect(pop.bottom, moreOrLessEquals(837.9, epsilon: 0.1));
    final top = pop.top;
    expect(tester.getRect(find.bySemanticsLabel('开发')).top - top, moreOrLessEquals(43, epsilon: 0.1));
    expect(tester.getRect(find.bySemanticsLabel('测试')).top - top, moreOrLessEquals(77, epsilon: 0.1));
    expect(tester.getRect(find.bySemanticsLabel('检查')).top - top, moreOrLessEquals(111, epsilon: 0.1));
    expect(tester.getRect(find.bySemanticsLabel('编辑动作…')).top - top, moreOrLessEquals(152, epsilon: 0.1));
    // 名稱從 x=49 開始（框+內距 6、左內距 9、圖示 14、間隔 8）；命令靠右、貼著右邊留的 9。
    expect(tester.getRect(find.text('测试')).left, moreOrLessEquals(49, epsilon: 0.1));
    expect(tester.getRect(find.text('npm test')).right, moreOrLessEquals(258.49, epsilon: 0.2));
    expect(tester.getRect(find.text('运行中')).right, moreOrLessEquals(258.49, epsilon: 0.2));
    // 「检查」的命令放不下：名稱跟命令照原寬的比例縮，兩個加起來剛好佔滿。
    // 名稱放不下時照瀏覽器的 ellipsis 截（留開頭加「…」，見 actions_menu.dart 的 _cut）。
    final name = tester.getRect(find.textContaining('检'));
    final command = tester.getRect(find.text('npx tsc --noEmit -p . && npx prettier --check src'));
    expect(name.width, lessThan(24));
    expect(command.right - name.left, moreOrLessEquals(258.49 - 49, epsilon: 0.2));
    // 正在跑的那一個的說明多寫怎麼切過去。
    expect(tester.getSemantics(find.bySemanticsLabel('开发')).hint, 'npm run dev（node 运行中，点击切换到对应终端）');
  });

  testWidgets('點一個還沒開過終端的動作：開一個以動作為名的終端並打進命令，收起小框、打開終端', (tester) async {
    final api = FakeApi();
    final calls = Calls();
    final space = spaceWith(api, [shell('sh-dev', '开发')]);
    await show(tester, space, calls);
    await openActions(tester);
    await tester.tap(find.bySemanticsLabel('测试'));
    await tester.pumpAndSettle();
    expect(api.requests, contains('POST /sessions/s1/shells {"title":"测试","command":"npm test"}'));
    expect(calls.list, ['收起', '终端']);
    // 剛開的終端先記上（不等事件連線），再按一次就找得到它。
    expect(space.shells['sh-new']?.title, '测试');
  });

  testWidgets('再按一次：命令還在跑就切過去看；在等輸入就在同一個終端再跑一次；終端已經結束就在原位置重新開', (tester) async {
    // 開發伺服器還在跑：只切過去看，不再打命令。
    final api = FakeApi();
    final calls = Calls();
    await show(tester, spaceWith(api, [shell('sh-dev', '开发')]), calls);
    await openActions(tester);
    await tester.tap(find.bySemanticsLabel('开发'));
    await tester.pumpAndSettle();
    expect(api.requests.where((item) => item.startsWith('POST')), isEmpty);
    expect(calls.list, ['收起', '终端']);

    // 測試跑完了、殼層在等輸入：在同一個終端再跑一次。
    final idle = FakeApi()..foreground = {};
    final again = Calls();
    await show(tester, spaceWith(idle, [shell('sh-test', '测试')]), again);
    await openActions(tester);
    await tester.tap(find.bySemanticsLabel('测试'));
    await tester.pumpAndSettle();
    expect(idle.requests, contains('POST /sessions/s1/shells/sh-test/run {"command":"npm test"}'));
    expect(again.list, ['收起', '终端']);

    // 終端已經結束：開新的取代它（同一個號碼與位置）。
    final ended = FakeApi();
    final space = spaceWith(ended, [shell('sh-old', '检查', status: 'exited')]);
    await show(tester, space, Calls());
    await openActions(tester);
    await tester.tap(find.bySemanticsLabel('检查'));
    await tester.pumpAndSettle();
    expect(
      ended.requests,
      contains(
        'POST /sessions/s1/shells {"title":"检查","command":"npx tsc --noEmit -p . && npx prettier --check src","reopen":"sh-old"}',
      ),
    );
    expect(space.shells.containsKey('sh-old'), isFalse);
    expect(space.shells['sh-new']?.title, '检查');
  });

  testWidgets('開終端失敗：原因寫在清單底下（紅字），小框不收起；「编辑动作…」收起小框、打開編輯頁', (tester) async {
    final api = FakeApi()..openFailure = const ApiError('每个会话最多 4 个终端', 400);
    final calls = Calls();
    await show(tester, spaceWith(api), calls);
    await openActions(tester);
    await tester.tap(find.bySemanticsLabel('测试'));
    await tester.pumpAndSettle();
    expect(find.text('每个会话最多 4 个终端'), findsOneWidget);
    expect(calls.list, isEmpty);
    await tester.tap(find.bySemanticsLabel('编辑动作…'));
    await tester.pump();
    expect(calls.list, ['收起', '编辑动作']);
  });

  testWidgets('還沒有動作：說明怎麼用、「添加动作…」；格式有误：請到「编辑动作」看；讀不到時當成還沒有動作', (tester) async {
    final empty = FakeApi()..content = '{}\n';
    await show(tester, spaceWith(empty), Calls());
    expect(find.bySemanticsLabel('项目动作 尚未添加'), findsOneWidget);
    await openActions(tester);
    expect(find.text('尚未添加动作。可将常用命令（如启动开发服务器、运行测试）添加为动作，在会话终端中一键运行。'), findsOneWidget);
    expect(find.bySemanticsLabel('添加动作…'), findsOneWidget);

    final broken = FakeApi()..content = '{"actions": [\n';
    await show(tester, spaceWith(broken), Calls());
    expect(find.bySemanticsLabel('项目动作 格式有误'), findsOneWidget);
    await openActions(tester);
    expect(find.text('tap-code.json 格式有误，请在「编辑动作」中查看'), findsOneWidget);
    expect(find.bySemanticsLabel('编辑动作…'), findsOneWidget);

    final failed = FakeApi()..fileFailure = const ApiError('后端请求失败（500）', 500);
    await show(tester, spaceWith(failed), Calls());
    expect(find.bySemanticsLabel('项目动作 尚未添加'), findsOneWidget);
  });

  testWidgets('「项目动作」那一層左上返回「更多」', (tester) async {
    await show(tester, spaceWith(FakeApi()), Calls());
    await openActions(tester);
    expect(find.text('项目动作'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('更多'));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('项目动作 3 个'), findsOneWidget);
  });

  for (final brightness in lightOnly) {
    testWidgets('「插件」那一層：裝好的插件一個一列，可以直接開關（${brightness.name}）', (tester) async {
      await show(tester, spaceWith(FakeApi()), Calls(), brightness: brightness);
      await tester.tap(find.bySemanticsLabel('插件 3 个启用中'));
      await tester.pumpAndSettle();
      expect(find.text('手机与电脑共用'), findsOneWidget);
      await expectLater(find.byKey(shot), matchesGoldenFile('goldens/status_plugins_${brightness.name}.png'));
    });
  }

  testWidgets('「插件」那一層的排法：說明一行、一個插件一列 41，圖示 24，開關在右邊', (tester) async {
    await show(tester, spaceWith(FakeApi()), Calls());
    await tester.tap(find.bySemanticsLabel('插件 3 个启用中'));
    await tester.pumpAndSettle();
    final pop = tester.getRect(find.bySemanticsLabel('更多状态'));
    expect(pop.height, moreOrLessEquals(237, epsilon: 1));
    final first = tester.getRect(find.bySemanticsLabel('代码高亮'));
    expect(first.left, moreOrLessEquals(18, epsilon: 0.1));
    expect(first.width, moreOrLessEquals(249.49, epsilon: 0.1));
    expect(first.height, moreOrLessEquals(41, epsilon: 1));
    expect(first.top - pop.top, moreOrLessEquals(69, epsilon: 1));
    final manage = tester.getRect(find.bySemanticsLabel('管理插件'));
    expect(manage.height, moreOrLessEquals(32, epsilon: 0.1));
    expect(manage.top - pop.top, moreOrLessEquals(199, epsilon: 1.5));
  });

  testWidgets('「插件」那一層：點一列送出啟用或停用、跟著換；切換失敗寫原因；管理插件收起小框、打開設定；輸入在另一台時點不到', (tester) async {
    final api = FakeApi();
    final calls = Calls();
    await show(tester, spaceWith(api), calls);
    await tester.tap(find.bySemanticsLabel('插件 3 个启用中'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('图表与公式'));
    await tester.pumpAndSettle();
    expect(api.requests.last, 'PATCH /plugins/diagrams {"enabled":false}');
    expect(find.text('已停用'), findsOneWidget);
    api.toggleFailure = const ApiError('插件文件夹不可写', 500);
    await tester.tap(find.bySemanticsLabel('代码高亮'));
    await tester.pumpAndSettle();
    expect(find.text('插件文件夹不可写'), findsOneWidget);
    expect(find.text('已停用'), findsOneWidget);
    // 返回「更多」：那一列跟著寫兩個啟用中。
    await tester.tap(find.bySemanticsLabel('更多'));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('插件 2 个启用中'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('插件 2 个启用中'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('管理插件'));
    await tester.pump();
    expect(calls.list, ['收起', '设置 插件']);
  });
}
