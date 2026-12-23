// 電腦版狀態列的插件按鈕（pages/session/status_row.dart 的 _PluginsChip、plugin_menu.dart 的 PluginMenuList；對應
// web/src/plugins/PluginsMenu.tsx 的 PluginsMenu、plugins.css 的 .plugin-chip、.plugin-menu）：設備鈕右邊一顆拼圖加啟用中的
// 個數，點了在它上方列出裝好的插件（右緣對齊按鈕、底邊在按鈕上方 6、272 寬），可以直接開關，「管理插件」收起、打開設定；
// 輸入在另一台時變灰、點不到。數字照網頁端在 1280×860 量的（app/tool/spec/measure.mjs 的 desk 情境 CLICK=插件：，
// desk-rest7-plugins-desktop-light 情境）。最後一個測試把整個會話畫面接起來：電腦上狀態列
// 有這一顆（手機收在「更多」裡，見 status_more_test.dart）。
import 'dart:convert';

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/plugins.dart';
import 'package:tap_code/pages/session/plugin_menu.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/session/status_row.dart';
import 'package:tap_code/plugins/host.dart';
import 'package:tap_code/state/plugins.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/status_popover.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'plugins_fixture.dart';

/// 不連後端的 API：插件清單（三個預設插件，都啟用著）與開關，記下送了什麼。
class _Api extends Api {
  _Api() : super('http://fake', 't');

  final requests = <String>[];
  final enabled = <String, bool>{};

  Map<String, Object?> get list => defaultPluginList(enabled: enabled);

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    requests.add('GET $path');
    final answer = path == '/plugins' ? list : (path == '/sessions' ? const <Object>[] : const <String, Object?>{});
    return jsonDecode(jsonEncode(answer)) as T;
  }

  @override
  Future<T> patch<T>(String path, [Object? body]) async {
    requests.add('PATCH $path ${jsonEncode(body)}');
    enabled[path.split('/').last] = (body! as Map)['enabled'] as bool;
    return jsonDecode(jsonEncode(list)) as T;
  }

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    requests.add('POST $path');
    return jsonDecode(jsonEncode(const <String, Object?>{})) as T;
  }
}

const shot = ValueKey('desk-plugins');

/// 1280×860、滑鼠操作。截圖是整個畫面（畫面上的 CSS 像素，跟網頁端的參考圖同樣大小）。
Future<void> _desktop(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Widget _app(Widget home, {Brightness brightness = Brightness.light}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  builder: (context, child) => RepaintBoundary(
    key: shot,
    child: UiScale(
      touch: false,
      child: TapThemeScope(
        brightness: brightness,
        child: DefaultTextStyle.merge(
          style: const TextStyle(fontFamily: testSans),
          child: child!,
        ),
      ),
    ),
  ),
  home: home,
);

/// 狀態列（網頁端在 [382.9,824 786.2×26]，換成放大前的座標）：設備鈕、插件按鈕、本机、上下文；點插件按鈕冒出小框。
class _Row extends StatefulWidget {
  const _Row({required this.store, required this.calls, this.away = false});

  final PluginStore store;
  final List<String> calls;
  final bool away;

  @override
  State<_Row> createState() => _RowState();
}

class _RowState extends State<_Row> {
  StatusPart? _open;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return ColoredBox(
      color: c.sessionBg,
      child: Stack(
        children: [
          // 狀態列自己上面留 2（`.session-status` 的 margin-top，放大前的數）：那一排從 824 起。
          Positioned(
            left: 382.9 * desktopPx,
            top: 824 * desktopPx - 2,
            width: 786.2 * desktopPx,
            child: ListenableBuilder(
              listenable: widget.store,
              builder: (context, _) => StatusRow(
                away: widget.away,
                devices: (machines: 1, summary: '1 台设备连接此会话，这个页面正在输入'),
                plugins: pluginSummary(widget.store),
                onPlugins: () => setState(() => _open = _open == StatusPart.plugins ? null : StatusPart.plugins),
                open: _open,
                wrap: (part, button) => part == StatusPart.plugins
                    ? StatusPopover(
                        name: '插件',
                        open: _open == part,
                        onClose: () => setState(() => _open = null),
                        builder: (context, close) => PluginMenuList(
                          store: widget.store,
                          head: '插件 · 手机和电脑共用',
                          locked: widget.away,
                          onManage: () {
                            close();
                            widget.calls.add('设置 插件');
                          },
                        ),
                        child: button,
                      )
                    : button,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

Future<(_Api, PluginStore, List<String>)> _show(
  WidgetTester tester, {
  Brightness brightness = Brightness.light,
  bool loaded = true,
  bool away = false,
}) async {
  await _desktop(tester);
  final api = _Api();
  final store = PluginStore(api);
  if (loaded) store.list = PluginList.fromJson(api.list);
  final calls = <String>[];
  await tester.pumpWidget(const SizedBox());
  await tester.pumpWidget(
    _app(
      _Row(store: store, calls: calls, away: away),
      brightness: brightness,
    ),
  );
  await tester.pump();
  return (api, store, calls);
}

/// 小框在下一格才插進 Overlay（StatusPopover 的 _sync），再下一格才開始淡入：先走兩格再走時間。
Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

Finder _label(String text) => find.bySemanticsLabel(text);

void main() {
  testWidgets('按鈕：拼圖加啟用中的個數，35×21.3、圓角 6；清單讀到之前只有圖示', (tester) async {
    await _show(tester);
    final chip = tester.getRect(_label('插件：3 个启用中'));
    // desk-rest7-plugins-desktop-light.txt：button.plugin-chip [996.1,826.4 35×21.3]，在 26 高的那一排裡上下置中。
    expect(chip.height, closeTo(21.3, 0.6));
    expect(chip.width, closeTo(35, 1.5));
    expect(chip.center.dy, closeTo(824 + 13, 0.5));
    expect(find.text('3'), findsOneWidget);
    // 設備鈕右邊隔 8（狀態列的間隔是 CSS 像素，電腦上乘 desktopPx）。
    final devices = tester.getRect(_label('1 台设备连接此会话，这个页面正在输入，查看设备'));
    expect(chip.left - devices.right, closeTo(8, 0.01));

    await _show(tester, loaded: false);
    expect(_label('插件：0 个启用中'), findsOneWidget);
    expect(find.text('0'), findsNothing);
  });

  testWidgets('點開：右緣對齊按鈕、在它上方 6、272 寬；說明一行、一個插件一列、「管理插件」', (tester) async {
    final (api, _, calls) = await _show(tester);
    await tester.tap(_label('插件：3 个启用中'), kind: PointerDeviceKind.mouse);
    await _settle(tester);
    final chip = tester.getRect(_label('插件：3 个启用中'));
    final pop = tester.getRect(_label('插件'));
    // div.plugin-menu [759.1,583.6 272×236.8]：右緣 1031.1 = 按鈕的右緣，底邊 820.4 = 按鈕上緣 826.4 − 6。
    expect(pop.width, closeTo(272, 0.5));
    expect(pop.right, closeTo(chip.right, 0.5));
    expect(pop.bottom, closeTo(chip.top - 6, 0.5));
    expect(pop.height, closeTo(208.6, 2));
    expect(find.text('插件 · 手机和电脑共用'), findsOneWidget);
    final first = tester.getRect(_label('代码高亮'));
    expect(first.width, closeTo(258, 1.2));
    expect(first.height, closeTo(43.1, 1.5));
    expect(first.top - pop.top, closeTo(34.3, 1));
    final manage = tester.getRect(_label('管理插件'));
    expect(manage.height, closeTo(30, 0.5));
    expect(manage.top - pop.top, closeTo(171.6, 2));
    // 點一列：直接停用。
    await tester.tap(_label('图表与公式'), kind: PointerDeviceKind.mouse);
    await _settle(tester);
    expect(api.requests.last, 'PATCH /plugins/diagrams {"enabled":false}');
    expect(_label('插件：2 个启用中'), findsOneWidget);
    // 「管理插件」：收起小框、打開設定的「插件」。
    await tester.tap(_label('管理插件'), kind: PointerDeviceKind.mouse);
    await _settle(tester);
    expect(calls, ['设置 插件']);
    expect(find.text('插件 · 手机和电脑共用'), findsNothing);
  });

  testWidgets('輸入在另一台：變灰、點不到', (tester) async {
    await _show(tester, away: true);
    expect(find.text('3'), findsOneWidget);
    await tester.tap(find.text('3'), kind: PointerDeviceKind.mouse, warnIfMissed: false);
    await _settle(tester);
    expect(find.text('插件 · 手机和电脑共用'), findsNothing);
  });

  for (final brightness in lightOnly) {
    testWidgets('截圖：點開的插件小框（${brightness.name}）', (tester) async {
      await _show(tester, brightness: brightness);
      await tester.tap(_label('插件：3 个启用中'), kind: PointerDeviceKind.mouse);
      await _settle(tester);
      await expectLater(find.byKey(shot), matchesGoldenFile('goldens/status_plugins_desktop_${brightness.name}.png'));
    });
  }

  testWidgets('會話畫面：電腦上狀態列有插件按鈕，點了列出插件', (tester) async {
    final api = _Api();
    final space = _Space(api);
    final workspace = _Workspace(space);
    PluginHost.shared.watch(workspace);
    addTearDown(PluginHost.shared.reset);
    await _desktop(tester);
    await tester.pumpWidget(
      _app(
        SessionScreen(
          session: Session.fromJson({
            'id': 's1',
            'projectId': 'p1',
            'title': '跑一下测试',
            'agent': 'claude',
            'createdAt': 1,
            'status': 'running',
            'cli': {'state': 'idle', 'since': 1},
          }),
          space: space,
          now: 10,
          waiting: 0,
          visible: false,
          prefs: Prefs.memory(),
          onMenu: null,
          onMissing: (_) {},
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(_label('插件：3 个启用中'), findsOneWidget);
    await tester.tap(_label('插件：3 个启用中'), kind: PointerDeviceKind.mouse);
    await _settle(tester);
    expect(find.text('插件 · 手机和电脑共用'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    // 會話串流連線的逾時（10 秒）走完。
    await tester.pump(const Duration(seconds: 11));
  });
}

class _Space extends ServerSpace {
  _Space(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final _Api fake;

  @override
  Api get api => fake;
}

class _Workspace extends Workspace {
  _Workspace(this.local) : super(Servers(MemoryStore()));

  final _Space local;

  @override
  List<ServerSpace> get spaces => [local];
}
