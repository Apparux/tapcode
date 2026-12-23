// 「项目动作」那一層（手機狀態列「更多」裡的一層）：這個專案的常用命令（專案根目錄的 tap-code.json，見
// logic/project_actions.dart）。點一個就在會話旁的終端運行（終端的名稱就是動作的名稱）；再按一次：命令還在跑（開發
// 伺服器）就切過去看，終端在等輸入（測試跑完了）就在同一個終端再跑一次，終端已經結束就在原位置重新開。最下面是
// 「编辑动作…」（還沒有動作時「添加动作…」）。打開時看一次各動作的終端有沒有程式在跑（寫「运行中」）。
// 對應 web/src/ActionsChip.tsx 的 ActionsMenu 與 actions.css、git.css 的 .git-menu-*；數字照網頁端量的
// （app/tool/spec/measure.mjs 的 status-actions* 情境；電腦版是 desk 情境的 `CLICK=项目动作`）。內距、間隔、圖示、圓角是
// 寫死的 CSS 像素（電腦上乘 desktopPx），一列在滑鼠操作時是 --hit 的 32；字級跟著介面大小。
// 會話旁的終端（右側欄「终端」、手機的面板）與編輯動作的頁面（ActionsSheet）還沒做：運行之後看結果、編輯動作由
// [ActionsMenu.onTerminal]、[ActionsMenu.onEdit] 決定。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../api/models.dart' show Session;
import '../../logic/project_actions.dart';
import '../../state/workspace.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart' show Spinner;
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/ui_scale.dart';

/// 動作的圖示（ActionsChip.tsx 的 ACTION_ICON）。
const actionIcons = <ActionIcon, TapIcon>{
  ActionIcon.play: TapIcon.play,
  ActionIcon.test: TapIcon.flaskConical,
  ActionIcon.check: TapIcon.listChecks,
  ActionIcon.build: TapIcon.hammer,
  ActionIcon.deploy: TapIcon.rocket,
  ActionIcon.terminal: TapIcon.squareTerminal,
};

/// tap-code.json 讀到了沒（`useProjectActions`）：還在讀是 [loading]；讀不到（接口失敗）時 [content] 是 null，照
/// 網頁端當成還沒有動作。
typedef ActionsFile = ({bool loading, String? content});

class ActionsMenu extends StatefulWidget {
  const ActionsMenu({
    super.key,
    required this.space,
    required this.session,
    required this.file,
    required this.onTerminal,
    required this.onEdit,
    required this.onClose,
  });

  /// 會話所在的那台：送請求、讀附屬終端（事件連線推來的 `shells`）。
  final ServerSpace space;
  final String session;
  final ActionsFile file;

  /// 動作開了或找到它的終端之後：打開會話旁的終端看結果。
  final VoidCallback onTerminal;

  /// 打開「项目动作」編輯頁。
  final VoidCallback onEdit;

  /// 收起外面的小框。
  final VoidCallback onClose;

  @override
  State<ActionsMenu> createState() => _ActionsMenuState();
}

class _ActionsMenuState extends State<ActionsMenu> {
  /// 正在開終端或送命令的那個動作。
  String? _busy;
  var _error = '';

  /// 各動作的終端前景有沒有程式在跑（寫「运行中」）：動作名稱 → 程式名稱。
  var _running = <String, String>{};

  /// 上一次去問的是哪些「動作、終端」：變了才再問。
  var _watched = '';

  @override
  void initState() {
    super.initState();
    widget.space.addListener(_spaceChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _watch());
  }

  @override
  void didUpdateWidget(ActionsMenu old) {
    super.didUpdateWidget(old);
    if (old.space != widget.space) {
      old.space.removeListener(_spaceChanged);
      widget.space.addListener(_spaceChanged);
    }
    if (old.file != widget.file) WidgetsBinding.instance.addPostFrameCallback((_) => _watch());
  }

  @override
  void dispose() {
    widget.space.removeListener(_spaceChanged);
    super.dispose();
  }

  void _spaceChanged() {
    if (!mounted) return;
    setState(() {});
    _watch();
  }

  List<ProjectAction> get _actions {
    final content = widget.file.content;
    return content == null ? const [] : actionsOf(parseSettings(content));
  }

  List<Session> get _shells => shellsOf(widget.space.shells.values, widget.session);

  /// 開著的動作終端有沒有程式在跑：每個去問一次前景（`GET /sessions/{終端}/foreground`）。
  void _watch() {
    if (!mounted) return;
    final shells = _shells;
    final pairs = [
      for (final action in _actions)
        if (actionShell(shells, action) case final shell? when shell.status == 'running') (action.name, shell.id),
    ];
    final watched = pairs.map((pair) => '${pair.$1}\u0000${pair.$2}').join('\u0001');
    if (watched == _watched) return;
    _watched = watched;
    if (pairs.isEmpty) {
      setState(() => _running = {});
      return;
    }
    Future.wait([
      for (final (name, id) in pairs)
        widget.space.api
            .get<Map<String, dynamic>>('/sessions/${Uri.encodeComponent(id)}/foreground')
            .then((json) => (name, json['command'] as String?))
            .catchError((Object _) => (name, null)),
    ]).then((found) {
      if (!mounted || _watched != watched) return;
      setState(() => _running = {for (final (name, command) in found) name: ?command});
    });
  }

  void _show() {
    widget.onClose();
    widget.onTerminal();
  }

  Future<void> _run(ProjectAction action) async {
    final api = widget.space.api;
    final session = Uri.encodeComponent(widget.session);
    final shell = actionShell(_shells, action);
    setState(() {
      _error = '';
      _busy = action.name;
    });
    try {
      if (shell?.status == 'running') {
        // 終端還開著：命令還在跑就切過去看，在等輸入就在同一個終端再跑一次。
        final json = await api.get<Map<String, dynamic>>('/sessions/${Uri.encodeComponent(shell!.id)}/foreground');
        if (json['command'] == null) {
          await api.post<Object?>('/sessions/$session/shells/${Uri.encodeComponent(shell.id)}/run', {
            'command': action.command,
          });
        }
        _show();
        return;
      }
      final opened = Session.fromJson(
        await api.post<Map<String, dynamic>>('/sessions/$session/shells', {
          'title': action.name,
          'command': action.command,
          'reopen': ?shell?.id,
        }),
      );
      widget.space.putShell(opened, replaces: shell?.id);
      _show();
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final file = widget.file;
    final content = file.content;
    final broken = content != null && parseSettings(content) == null;
    final actions = _actions;
    final empty = TapText.sans(11.6071, height: 17.4107, color: c.mutedFg);
    final k = cssPx(context);
    Widget note(String text) => Padding(
      padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 6 * k),
      child: Text(text, style: empty),
    );
    return Semantics(
      container: true,
      explicitChildNodes: true,
      label: '项目动作',
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (file.loading) note('正在加载动作…'),
          if (broken) note('tap-code.json 格式有误，请在「编辑动作」中查看'),
          if (!file.loading && !broken && actions.isEmpty) note('尚未添加动作。可将常用命令（如启动开发服务器、运行测试）添加为动作，在会话终端中一键运行。'),
          for (final action in actions)
            _ActionRow(
              action: action,
              program: _running[action.name],
              busy: _busy == action.name,
              enabled: _busy == null,
              onTap: () => _run(action),
            ),
          _MenuItem(
            separated: actions.isNotEmpty || broken,
            onTap: () {
              widget.onClose();
              widget.onEdit();
            },
            label: actions.isNotEmpty || broken ? '编辑动作…' : '添加动作…',
            child: Row(
              spacing: 8 * k,
              children: [
                TapIconView(TapIcon.pencil, size: 14 * k, color: c.mutedFg),
                Expanded(
                  child: Text(
                    actions.isNotEmpty || broken ? '编辑动作…' : '添加动作…',
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(11.6, height: 16.8, color: c.fg2),
                  ),
                ),
              ],
            ),
          ),
          if (_error.isNotEmpty)
            // `.actions-error`：紅字，前面一個 13 的警告圖示（往下 3，跟第一行對齊）。
            Semantics(
              liveRegion: true,
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 6 * k),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 6 * k,
                  children: [
                    Padding(
                      padding: EdgeInsets.only(top: 3 * k),
                      child: TapIconView(TapIcon.circleAlert, size: 13 * k, color: c.destructive),
                    ),
                    Expanded(
                      child: Text(_error, style: empty.copyWith(color: c.destructive)),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 一個動作（`.git-menu-item.action-item`）：圖示（還在跑的是綠色；送出中轉圈）、名稱，右邊淡色等寬的命令（太長的截斷），
/// 還在跑的寫「运行中」。
class _ActionRow extends StatelessWidget {
  const _ActionRow({
    required this.action,
    required this.program,
    required this.busy,
    required this.enabled,
    required this.onTap,
  });

  final ProjectAction action;

  /// 終端前景正在跑的程式；沒有在跑是 null。
  final String? program;
  final bool busy;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final program = this.program;
    final name = TapText.sans(11.6, height: 16.8, color: c.fg);
    final k = cssPx(context);
    return _MenuItem(
      enabled: enabled,
      onTap: onTap,
      label: action.name,
      hint: program != null ? '${action.command}（$program 运行中，点击切换到对应终端）' : action.command,
      child: Row(
        spacing: 8 * k,
        children: [
          if (busy)
            Spinner(size: 14 * k, color: c.mutedFg)
          else
            TapIconView(actionIcons[action.icon]!, size: 14 * k, color: program != null ? c.success : c.mutedFg),
          Expanded(
            child: program != null
                ? LayoutBuilder(
                    // 名稱最寬一半（`max-width: 50%`，照整列的內容寬：連前面的圖示 15 與間隔 10）；「运行中」靠右。
                    builder: (context, box) => Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Flexible(
                          child: Padding(
                            padding: EdgeInsets.only(right: 10 * k),
                            child: ConstrainedBox(
                              constraints: BoxConstraints(maxWidth: (box.maxWidth + 25 * k) / 2),
                              child: Text(
                                action.name,
                                maxLines: 1,
                                softWrap: false,
                                overflow: TextOverflow.ellipsis,
                                style: name,
                              ),
                            ),
                          ),
                        ),
                        Text('运行中', style: TapText.sans(10.6786, height: 16.0179, color: c.success)),
                      ],
                    ),
                  )
                : _NameCommand(
                    name: action.name,
                    command: action.command,
                    nameStyle: name,
                    commandStyle: TapText.mono(10.6786, height: 10.6786, color: c.mutedFg),
                  ),
          ),
        ],
      ),
    );
  }
}

/// 名稱與命令排在同一行（`.action-name` 是 `flex: 0 1 auto; max-width: 50%`，`.action-command` 是 `flex: 1 1 auto`、
/// 靠右）：放得下時名稱照原寬、命令佔剩下的；放不下時照 CSS 的 flex-shrink，兩個照原寬的比例縮（短名稱也會被截一點，
/// 跟網頁端一樣）。名稱最寬是整列內容寬的一半（連前面的圖示 15 與間隔 10）。
class _NameCommand extends StatelessWidget {
  const _NameCommand({required this.name, required this.command, required this.nameStyle, required this.commandStyle});

  final String name;
  final String command;
  final TextStyle nameStyle;
  final TextStyle commandStyle;

  @override
  Widget build(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    double measure(String text, TextStyle style) {
      final painter = TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: TextDirection.ltr,
        maxLines: 1,
        textScaler: scaler,
      )..layout();
      final width = painter.width;
      painter.dispose();
      return width;
    }

    // 間隔 10、圖示 15 是 CSS 像素。
    final k = cssPx(context);
    return LayoutBuilder(
      builder: (context, box) {
        final gap = 10 * k;
        final room = math.max(0.0, box.maxWidth - gap);
        final nameBasis = math.min(measure(name, nameStyle), (box.maxWidth + 25 * k) / 2);
        final commandBasis = measure(command, commandStyle);
        final total = nameBasis + commandBasis;
        final rawNameWidth = total <= room || total == 0 ? nameBasis : nameBasis * room / total;
        // 動作名稱保底寬度，避免長命令將短名稱擠壓至僅剩一個字。
        final floor = math.min(nameBasis, math.min(room * 0.5, 76.0 * k));
        final nameWidth = math.max(rawNameWidth, floor);
        return Row(
          children: [
            SizedBox(
              width: nameWidth,
              child: Text(
                _cut(name, nameWidth, (text) => measure(text, nameStyle)),
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.clip,
                style: nameStyle,
              ),
            ),
            SizedBox(width: gap),
            Expanded(
              child: Text(
                command,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.right,
                style: commandStyle,
              ),
            ),
          ],
        );
      },
    );
  }
}

/// 放不下的名稱照瀏覽器的 `text-overflow: ellipsis` 截：留最長的開頭加「…」；連一個字加「…」都放不下時留第一個字（切掉
/// 放不下的部分）。Flutter 的 ellipsis 在這時什麼都不畫，名稱整個不見（短名稱遇上長命令時）。
String _cut(String name, double width, double Function(String text) of) {
  if (of(name) <= width + 0.01) return name;
  final chars = name.characters.toList();
  for (var keep = chars.length - 1; keep > 0; keep--) {
    final text = '${chars.take(keep).join()}…';
    if (of(text) <= width + 0.01) return text;
  }
  return chars.isEmpty ? name : chars.first;
}

/// 選單的一列（`.git-menu-item`）：觸控時至少 44 高（滑鼠是 --hit 的 32）、左右留 10、圓角 8；按下的那一下有底色（--fg 的
/// 9%），滑過的底色（--muted）只給滑鼠；按不下時淡到 0.45。`separated`：上面隔 9、中間一條接縫（左右各留 6）。
class _MenuItem extends StatefulWidget {
  const _MenuItem({
    required this.label,
    required this.onTap,
    required this.child,
    this.hint,
    this.enabled = true,
    this.separated = false,
  });

  final String label;
  final String? hint;
  final VoidCallback onTap;
  final Widget child;
  final bool enabled;
  final bool separated;

  @override
  State<_MenuItem> createState() => _MenuItemState();
}

class _MenuItemState extends State<_MenuItem> {
  var _down = false;
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final k = cssPx(context);
    final enabled = widget.enabled;
    final item = Semantics(
      button: true,
      enabled: enabled,
      label: widget.label,
      hint: widget.hint,
      excludeSemantics: true,
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
        onEnter: (_) => setState(() => _over = true),
        onExit: (_) => setState(() => _over = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: enabled ? (_) => setState(() => _down = true) : null,
          onTapCancel: () => setState(() => _down = false),
          onTapUp: (_) => setState(() => _down = false),
          onTap: enabled ? widget.onTap : null,
          child: Opacity(
            opacity: enabled ? 1 : 0.45,
            child: Container(
              constraints: BoxConstraints(minHeight: touch ? 34 : 30 * k),
              padding: EdgeInsets.symmetric(horizontal: 9 * k),
              decoration: BoxDecoration(
                color: _down && enabled
                    ? c.fg.withValues(alpha: 0.09)
                    : !touch && _over && enabled
                    ? c.muted
                    : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * 0.82 * k),
              ),
              child: widget.child,
            ),
          ),
        ),
      ),
    );
    if (!widget.separated) return item;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Padding(
          padding: EdgeInsets.only(top: 7 * k),
          child: item,
        ),
        Positioned(
          left: 6 * k,
          right: 6 * k,
          top: 3 * k,
          child: Container(height: k, color: c.border.withValues(alpha: 0.78)),
        ),
      ],
    );
  }
}
