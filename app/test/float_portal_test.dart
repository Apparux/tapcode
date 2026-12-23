// 浮出的小框在原生平台上照手指的位置找得到（lib/ui/float_portal.dart）：iOS 的 VoiceOver 用手指摸、idb 的
// describe-point（模擬器上 act.sh 的 elements、tapfind）。[semanticsAt] 照 iOS 的做法從根節點往下找：SemanticsObject 照
// 瀏覽順序建立父子，照位置找時照容器的範圍往下，範圍不含那一點就不進去。每個浮出元件一項：沒有宿主時（框架把小框接在
// 打開它的按鈕底下）找不到小框裡的元素、找到的是後面的對話；有宿主（App 裡包著 Navigator 的 FloatHost）時找得到。
// 會蓋住頁面的選單（審批模式、「⋯」這類）打開時後面的語意擋掉，只剩選單。整個會話畫面包了宿主，小框都收著時送給平台
// 的名稱照舊。
import 'package:material_ui/material_ui.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart' show Goal, GoalCondition, Session;
import 'package:tap_code/logic/turn_result.dart' show TestStatus;
import 'package:tap_code/pages/session/goal.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/session/share_image_menu.dart';
import 'package:tap_code/platform/platform.dart' show ImageCopy;
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/drop_menu.dart';
import 'package:tap_code/ui/float_portal.dart';
import 'package:tap_code/ui/icons.dart';
import 'package:tap_code/ui/info_tip.dart';
import 'package:tap_code/ui/status_popover.dart';

import 'flutter_test_config.dart' show testSans;
import 'login_test.dart' show phone, wrap;
import 'option_menu_test.dart' show modeMenu, sessionMode;
import 'reconnect_test.dart' show FakeApi;

/// 捲動以外的動作（SemanticsObject 的 isFocusable：捲動的動作不算）。
final _scrolls =
    SemanticsAction.scrollLeft.index |
    SemanticsAction.scrollRight.index |
    SemanticsAction.scrollUp.index |
    SemanticsAction.scrollDown.index;

/// 從根節點照瀏覽順序往下走（跟送給平台的一樣，iOS 的 SemanticsObject 照它建立父子），[enter] 說不進去的子節點不走。
/// 葉子節點的 debugListChildrenInOrder 不列接過來的子節點（引擎照 traversalChildIdentifier 補上），這裡照
/// [SemanticsNode.traversalParent] 補。
void _walkTraversal(
  WidgetTester tester,
  void Function(SemanticsNode node) visit, {
  bool Function(SemanticsNode)? enter,
}) {
  final root = tester.binding.renderViews.first.owner!.semanticsOwner!.rootSemanticsNode!;
  final every = <SemanticsNode>[];
  void collect(SemanticsNode node) {
    every.add(node);
    node.visitChildren((child) {
      collect(child);
      return true;
    });
  }

  collect(root);
  void walk(SemanticsNode node) {
    visit(node);
    final listed = node.debugListChildrenInOrder(DebugSemanticsDumpOrder.traversalOrder);
    final children = [
      ...listed,
      for (final other in every)
        if (other.traversalParent == node && other.parent != node && !listed.contains(other)) other,
    ];
    for (final child in children) {
      if (enter?.call(child) ?? true) walk(child);
    }
  }

  walk(root);
}

/// 節點在畫面上的範圍（實體像素：根節點的座標）。
Rect _global(SemanticsNode node) {
  var transform = Matrix4.identity();
  for (SemanticsNode? up = node; up != null; up = up.parent) {
    if (up.transform case final step?) transform = step * transform;
  }
  return MatrixUtils.transformRect(transform, node.rect);
}

/// 照 iOS 的做法，從根節點往下找畫面上這一點（邏輯座標）有哪些元素，照找到的順序列出名稱：照瀏覽順序的子節點往下，
/// 子節點的範圍不含這一點就不進去；只列可聚焦的（有名稱、值、提示，或捲動以外的動作，SemanticsObject 的 isFocusable）。
List<String> semanticsAt(WidgetTester tester, Offset point) {
  final at = point * tester.view.devicePixelRatio;
  final found = <String>[];
  _walkTraversal(tester, (node) {
    final data = node.getSemanticsData();
    final focusable =
        data.label.isNotEmpty || data.value.isNotEmpty || data.hint.isNotEmpty || data.actions & ~_scrolls != 0;
    if (focusable && _global(node).contains(at)) found.add(data.label);
  }, enter: (child) => _global(child).contains(at));
  return found;
}

/// 送給平台的語意樹裡（從根節點照瀏覽順序走，含接過來的子節點）所有的名稱。
List<String> semanticsLabels(WidgetTester tester) {
  final labels = <String>[];
  _walkTraversal(tester, (node) => labels.add(node.getSemanticsData().label));
  return labels;
}

/// 後面的對話：撐滿畫面、有名稱（沒有宿主時照位置找到的是它）。
final _behind = Positioned.fill(
  child: Semantics(container: true, label: '对话', child: SizedBox.expand()),
);

/// 手機畫面（402×874）：自己帶 Overlay（App 裡是 Navigator 的），[hosted] 時外面包著 FloatHost（跟 App 一樣）。
Widget _scene({required bool hosted, required List<Widget> children}) {
  final overlay = Overlay.wrap(child: Stack(children: [_behind, ...children]));
  return wrap(hosted ? FloatHost(child: overlay) : overlay, Brightness.light);
}

/// 沒有宿主、有宿主各一次：打開小框，照 [item] 的中心找。沒有宿主時找不到它、找到的是後面的對話；有宿主時找得到；
/// [modal]（蓋住頁面的選單）時後面的對話擋掉了。
Future<void> _check(
  WidgetTester tester, {
  required List<Widget> Function() children,
  required Future<void> Function() open,
  required Finder item,
  required String label,
  bool modal = false,
}) async {
  await phone(tester);
  final semantics = tester.ensureSemantics();
  for (final hosted in [false, true]) {
    // 先拿掉上一個情境：打開的狀態不沿用。
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(_scene(hosted: hosted, children: children()));
    await tester.pumpAndSettle();
    await open();
    final found = semanticsAt(tester, tester.getCenter(item));
    if (hosted) {
      expect(found, contains(label), reason: '有宿主：照位置找得到小框裡的「$label」');
      if (modal) expect(found, isNot(contains('对话')), reason: '選單打開時後面的語意擋掉');
    } else {
      expect(found, isNot(contains(label)), reason: '沒有宿主：小框接在按鈕底下，照位置找不到');
      expect(found, contains('对话'), reason: '沒有宿主：找到的是後面的對話');
    }
  }
  semantics.dispose();
}

/// 打開的按鈕（自己一個節點，點了切換）。
Widget _button(String label, VoidCallback onTap) => Semantics(
  container: true,
  button: true,
  label: label,
  onTap: onTap,
  excludeSemantics: true,
  child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: onTap, child: const SizedBox(width: 40, height: 32)),
);

void main() {
  testWidgets('審批模式的選單（OptionMenu）：有宿主時照位置找得到選項，後面的對話與膠囊擋掉', (tester) async {
    await _check(
      tester,
      children: () => [
        Positioned(
          left: sessionMode.dx,
          top: sessionMode.dy,
          child: modeMenu(value: ValueNotifier('default'), picked: []),
        ),
      ],
      open: () async {
        await tester.tap(find.bySemanticsLabel('审批模式：Manual'));
        await tester.pumpAndSettle();
      },
      item: find.bySemanticsLabel('Accept edits'),
      label: 'Accept edits',
      modal: true,
    );
    // 選單接在宿主底下：擋掉膠囊與後面的對話時選單還在（避免在原生平台上一律遮擋導致無障礙樹為空）。照送給
    // 平台的樹從根節點走（find.bySemanticsLabel 讀元件自己的語意，擋掉的也找得到）。
    final labels = semanticsLabels(tester);
    expect(labels, containsAll(['Accept edits', 'Plan mode']));
    expect(labels, isNot(contains('审批模式：Manual')));
    expect(labels, isNot(contains('对话')));
  });

  testWidgets('「⋯」這類從按鈕彈出的選單（DropMenu）：有宿主時照位置找得到選項，後面的對話擋掉', (tester) async {
    await _check(
      tester,
      children: () => [
        Positioned(
          right: 8,
          top: 6,
          child: DropMenu(
            anchor: (open, toggle) => _button('打开更多操作', toggle),
            builder: (context, levels) => Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                DropItem(icon: TapIcon.plus, label: '新建会话', onTap: () {}),
                DropItem(icon: TapIcon.copy, label: '复制终端输出', onTap: () {}),
              ],
            ),
          ),
        ),
      ],
      open: () async {
        await tester.tap(find.bySemanticsLabel('打开更多操作'));
        await tester.pumpAndSettle();
      },
      item: find.bySemanticsLabel('复制终端输出'),
      label: '复制终端输出',
      modal: true,
    );
  });

  testWidgets('狀態列的小框（StatusPopover）：有宿主時照位置找得到小框裡的動作，頁面照樣在', (tester) async {
    final open = ValueNotifier(false);
    await _check(
      tester,
      children: () => [
        Positioned(
          right: 12,
          bottom: 40,
          child: ValueListenableBuilder(
            valueListenable: open,
            builder: (context, shown, _) => StatusPopover(
              name: '更多状态',
              open: shown,
              onClose: () => open.value = false,
              builder: (context, close) => Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  PopAction(icon: TapIcon.chartColumn, label: '用量统计', onTap: () {}, first: true),
                  PopAction(icon: TapIcon.monitor, label: '设备', onTap: () {}),
                ],
              ),
              child: _button('更多', () => open.value = !open.value),
            ),
          ),
        ),
      ],
      open: () async {
        open.value = false;
        await tester.pump();
        await tester.tap(find.bySemanticsLabel('更多'));
        // 小框在下一格才打開（StatusPopover 的 _sync），再等冒出來的過場。
        await tester.pump();
        await tester.pump();
        await tester.pumpAndSettle();
      },
      item: find.bySemanticsLabel('设备'),
      label: '设备',
    );
    // 不加遮罩的小框：頁面照樣能看能點，不擋。
    expect(semanticsAt(tester, const Offset(40, 100)), contains('对话'));
  });

  testWidgets('標題旁「i」的說明（InfoTip）：有宿主時照位置找得到說明；說明的範圍就是那個框', (tester) async {
    const tip = '额度的数据来自 Claude Code 的状态栏。';
    await _check(
      tester,
      children: () => [
        const Positioned(
          left: 20,
          top: 300,
          width: 300,
          child: InfoTipAnchor(
            child: Row(
              children: [
                Text('Claude Code 额度'),
                InfoTip(text: tip, label: '额度的数据从哪来'),
              ],
            ),
          ),
        ),
      ],
      open: () async {
        await tester.tap(find.bySemanticsLabel('额度的数据从哪来'));
        await tester.pumpAndSettle();
      },
      item: find.text(tip),
      label: tip,
    );
    // 說明的範圍就是那個框：離它遠的地方找不到它。小框那一層撐滿畫面，字沒有併進那一層（框架讓帶著接法標記的節點
    // 不吸收子節點），畫面上別處不會都是這段說明。
    expect(semanticsAt(tester, const Offset(200, 700)), isNot(contains(tip)));
  });

  testWidgets('「复制为图片」的小框（ShareImageMenu）：有宿主時照位置找得到「复制图片」', (tester) async {
    final share = TurnShare(
      render: (key, parts) async => throw const ShareImageError('找不到这一轮的内容'),
      name: () => 'tap-code.png',
      copy: (png, name) async => ImageCopy.copied,
    );
    await _check(
      tester,
      children: () => [
        Positioned(
          left: 45,
          top: 635.6,
          width: 40,
          height: 40,
          child: ShareImageMenu(
            open: true,
            share: share,
            turn: 'turn',
            onDone: (_) {},
            onClose: () {},
            child: const SizedBox.expand(),
          ),
        ),
      ],
      // 一開始就是打開的：下一格才打開（_sync），再下一格開始畫，畫不出來時寫原因。
      open: () async {
        await tester.pump();
        await tester.pump();
        await tester.pumpAndSettle();
      },
      item: find.bySemanticsLabel('复制图片'),
      label: '复制图片',
    );
  });

  testWidgets('對話上方的目標（GoalBar）：有宿主時照位置找得到點開後的按鈕', (tester) async {
    const goal = Goal(
      text: '移动端登录体验可用',
      conditions: [
        GoalCondition(id: 'c1', text: 'iOS 与 Android 布局正常', done: true),
        GoalCondition(id: 'c2', text: '错误提示清楚'),
      ],
    );
    await _check(
      tester,
      children: () => [
        Positioned(
          left: 0,
          right: 0,
          top: 44,
          child: GoalBar(
            goal: goal,
            evidence: (files: 2, tests: TestStatus.pass, counts: null, tasks: null),
            onCheck: (id, done) {},
            onEdit: () {},
            onSend: () {},
            onResult: () {},
          ),
        ),
      ],
      open: () async {
        await tester.tap(find.bySemanticsLabel(RegExp(r'^目标：')));
        await tester.pumpAndSettle();
      },
      item: find.bySemanticsLabel('编辑'),
      label: '编辑',
    );
  });

  testWidgets('打開的那一格，小框就接在撐滿畫面的節點底下；收起後那個節點拿掉', (tester) async {
    await phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      _scene(
        hosted: true,
        children: [
          Positioned(
            left: sessionMode.dx,
            top: sessionMode.dy,
            child: modeMenu(value: ValueNotifier('default'), picked: []),
          ),
        ],
      ),
    );
    final screen = Offset.zero & tester.view.physicalSize;
    // 宿主放的：登記成父節點、撐滿畫面的那些。
    List<SemanticsNode> docks() {
      final out = <SemanticsNode>[];
      _walkTraversal(tester, (node) {
        if (node.getSemanticsData().traversalParentIdentifier != null && _global(node) == screen) out.add(node);
      });
      return out;
    }

    expect(docks(), isEmpty);
    await tester.tap(find.bySemanticsLabel('审批模式：Manual'));
    // 只推一格：小框與它的父節點同一格出現（晚一格的話，iOS 的橋接會收到不認得的子節點）。
    await tester.pump();
    final dock = docks().single;
    SemanticsNode? up = tester.getSemantics(find.bySemanticsLabel('Accept edits'));
    while (up != null && up.getSemanticsData().traversalChildIdentifier == null) {
      up = up.parent;
    }
    expect(up?.traversalParent, same(dock));
    expect(semanticsLabels(tester), contains('Accept edits'));
    await tester.pumpAndSettle();
    // 點外面收起（收起的 120ms 過場之後才拿掉小框）。
    await tester.tapAt(const Offset(200, 200));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('Accept edits'), findsNothing);
    expect(docks(), isEmpty);
    semantics.dispose();
  });

  testWidgets('兩個小框同時開著（狀態列的小框裡點「i」）：瀏覽順序照舊是頁面在前、小框在後；兩個都照位置找得到', (tester) async {
    const tip = '额度的数据来自 Claude Code 的状态栏。';
    final open = ValueNotifier(false);
    await phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      _scene(
        hosted: true,
        children: [
          Positioned(
            right: 12,
            bottom: 40,
            child: ValueListenableBuilder(
              valueListenable: open,
              builder: (context, shown, _) => StatusPopover(
                name: '整体状况',
                open: shown,
                onClose: () => open.value = false,
                builder: (context, close) => Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const InfoTipAnchor(
                      child: Row(
                        children: [
                          Text('Claude Code 额度'),
                          InfoTip(text: tip, label: '额度的数据从哪来'),
                        ],
                      ),
                    ),
                    PopAction(icon: TapIcon.chartColumn, label: '用量统计', onTap: () {}, first: true),
                  ],
                ),
                child: _button('整体状况', () => open.value = !open.value),
              ),
            ),
          ),
        ],
      ),
    );
    await tester.tap(find.bySemanticsLabel('整体状况').first);
    await tester.pump();
    await tester.pump();
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('额度的数据从哪来'));
    await tester.pumpAndSettle();
    final screen = Offset.zero & tester.view.physicalSize;
    final docks = <SemanticsNode>[];
    _walkTraversal(tester, (node) {
      if (node.getSemanticsData().traversalParentIdentifier != null && _global(node) == screen) docks.add(node);
    });
    expect(docks, hasLength(2));
    // 宿主那一層：頁面一個節點在前，兩個小框的節點在後（不照幾何排序：一樣大的節點會被排亂）。
    final order = docks.first.parent!.debugListChildrenInOrder(DebugSemanticsDumpOrder.traversalOrder);
    expect(order, hasLength(3));
    expect(docks, isNot(contains(order.first)));
    expect(order.skip(1), unorderedEquals(docks));
    expect(semanticsAt(tester, tester.getCenter(find.text(tip))), contains(tip));
    expect(semanticsAt(tester, tester.getCenter(find.bySemanticsLabel('用量统计'))), contains('用量统计'));
    semantics.dispose();
  });

  testWidgets('整個會話畫面包了宿主（跟 App 一樣包著 Navigator）：小框都收著時，送給平台的名稱與各自的範圍照舊', (tester) async {
    await phone(tester);
    final semantics = tester.ensureSemantics();
    final session = Session.fromJson({
      'id': 's1',
      'projectId': 'p1',
      'title': '整理依赖',
      'agent': 'claude',
      'createdAt': 1,
      'status': 'running',
      'cli': {'state': 'idle', 'since': 5},
    });
    Future<List<String>> labels({required bool hosted}) async {
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: testSans),
          builder: hosted ? (context, child) => FloatHost(child: child!) : null,
          home: TapThemeScope(
            brightness: Brightness.light,
            child: DefaultTextStyle.merge(
              style: const TextStyle(fontFamily: testSans),
              child: SessionScreen(
                session: session,
                space: _Space(FakeApi()),
                now: 10,
                waiting: 0,
                visible: false,
                onMenu: () {},
                onMissing: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      // 名稱與它在畫面上的範圍：名稱併到別的節點（例如撐滿畫面的那一層）時範圍跟著變。
      final named = <String>[];
      _walkTraversal(tester, (node) {
        final label = node.getSemanticsData().label;
        if (label.isNotEmpty) named.add('$label @ ${_global(node)}');
      });
      return named..sort();
    }

    final plain = await labels(hosted: false);
    expect(plain, isNotEmpty);
    expect(await labels(hosted: true), plain);
    await tester.pumpWidget(const SizedBox());
    // 會話串流連線的逾時（10 秒）走完。
    await tester.pump(const Duration(seconds: 11));
    semantics.dispose();
  });
}

/// 一台伺服器，請求都送到假的後端（session_waiting_test.dart 的寫法）。
class _Space extends ServerSpace {
  _Space(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final FakeApi fake;

  @override
  Api get api => fake;
}
