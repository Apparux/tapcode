// 自動保存那一行的位置：設定裡推進去的小頁面把它交給吸頂的頁頭（電腦在路徑那一列的右邊，手機在標題列下面），
// 長頁捲到下面改設定時仍看得到保存結果與「撤销」。沒有頁頭的地方（其他面板）照舊排在內容最上面。
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// 頁頭裡的那一格：同一時間只放一個，[StatusSlotEntry.owner] 是登記它的那一個（收起時只清掉自己登記的）。
class StatusSlotController extends ValueNotifier<StatusSlotEntry?> {
  StatusSlotController() : super(null);

  var _disposed = false;

  /// 登記與收回都等這一格畫完：畫的途中改頁頭會讓已經畫好的頁頭在同一格重畫（Flutter 不允許）。
  void claim(StatusSlotEntry entry) => SchedulerBinding.instance.addPostFrameCallback((_) {
    if (!_disposed) value = entry;
  });

  void release(Object owner) => SchedulerBinding.instance.addPostFrameCallback((_) {
    if (!_disposed && value?.owner == owner) value = null;
  });

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

class StatusSlotEntry {
  const StatusSlotEntry(this.owner, this.build);

  final Object owner;
  final WidgetBuilder build;
}

class StatusSlot extends InheritedWidget {
  const StatusSlot({super.key, required this.slot, required super.child});

  final StatusSlotController slot;

  static StatusSlotController? of(BuildContext context) => context.getInheritedWidgetOfExactType<StatusSlot>()?.slot;

  @override
  bool updateShouldNotify(StatusSlot old) => old.slot != slot;
}

/// 頁頭裡畫那一格：沒有登記時不佔位置。
class StatusSlotView extends StatelessWidget {
  const StatusSlotView({super.key, required this.slot, this.wrap});

  final StatusSlotController slot;

  /// 有東西時外面再包什麼（間距、底色）。
  final Widget Function(Widget child)? wrap;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<StatusSlotEntry?>(
    valueListenable: slot,
    builder: (context, entry, _) {
      if (entry == null) return const SizedBox.shrink();
      // 自成一個讀屏節點：不然會往上併進標題（手機上整頁讀成「模型 更改自动保存至…」）。
      final child = Semantics(container: true, child: Builder(builder: entry.build));
      return wrap?.call(child) ?? child;
    },
  );
}

/// 手機上推進去的一頁：標題列下面一條吸頂的保存狀態，下面是內容（自己捲）。
class StatusSlotPage extends StatefulWidget {
  const StatusSlotPage({super.key, required this.bar, required this.child});

  /// 有登記時那一條怎麼畫（底色、接縫、內距）。
  final Widget Function(BuildContext context, Widget status) bar;
  final Widget child;

  @override
  State<StatusSlotPage> createState() => _StatusSlotPageState();
}

class _StatusSlotPageState extends State<StatusSlotPage> {
  final _slot = StatusSlotController();

  @override
  void dispose() {
    _slot.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => StatusSlot(
    slot: _slot,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        StatusSlotView(slot: _slot, wrap: (status) => widget.bar(context, status)),
        Expanded(child: widget.child),
      ],
    ),
  );
}
