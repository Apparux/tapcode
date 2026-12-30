// 「项目动作」：這個專案的常用命令（專案根目錄 tap-code.json 的 actions，見 lib/logic/project_actions.dart）。目錄式：總覽
// 一列一個動作（名稱、命令），點進去是那一個的一頁（名稱、命令、圖示、順序、刪除）；改了就存（選的馬上存，打字的離開
// 輸入框或按回車存），頂上寫「已保存 · 撤销」。新的動作名稱、命令都填好才存，存好換成那一個的頁面。對應
// web/src/ActionsSheet.tsx，樣式照 actions.css、agents.css；數字照網頁端手機版量的（app/tool/spec/pages.mjs 的 actions
// 情境）。手機上一個動作的那一頁是推進來的一頁（左上角「项目动作」、右上角「关闭」），新的動作存好時換成它的那一頁。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../api/api.dart';
import '../logic/project_actions.dart' hide parseSettings;
import '../logic/worktree_setup.dart';
import '../state/config_doc.dart';
import 'worktree_setup_sheet.dart';
import '../theme/theme.dart';
import '../ui/agent_pages.dart';
import '../ui/controls.dart';
import '../ui/form.dart' show cssPx;
import '../ui/icon.dart';
import '../ui/option_menu.dart' show DangerButton;
import '../ui/press_fill.dart';
import '../ui/sheet.dart';
import '../ui/theme_part.dart';
import '../ui/ui_scale.dart';
import 'session/actions_menu.dart' show actionIcons;

/// 打開「项目动作」（狀態列「更多 → 项目动作」最下面的「编辑动作…／添加动作…」）。收起之後傳回改過沒有（狀態列重讀）。
Future<void> showActionsSheet(
  BuildContext context, {
  required Api api,
  required String sessionId,
  String? projectId,
  bool worktreeSetup = false,
  bool hasWorktree = false,
}) async {
  final navigator = Navigator.of(context);
  final base = ModalRoute.of(context);
  final model = ActionsModel(
    api: api,
    sessionId: sessionId,
    projectId: projectId,
    worktreeSetup: worktreeSetup,
    hasWorktree: hasWorktree,
    doc: ConfigDoc(sessionDoc(api, sessionId, 'actions')),
    closeAll: () => navigator.popUntil((route) => route == base || route.isFirst),
  );
  await showSheet<void>(
    context,
    title: '项目动作',
    builder: (context) => ActionsOverview(model: model),
  );
  Timer(const Duration(milliseconds: 400), model.doc.dispose);
}

/// 總覽與一個動作的那幾頁共用的：tap-code.json（改了就存）。
class ActionsModel {
  ActionsModel({
    required this.doc,
    required this.closeAll,
    this.api,
    this.sessionId,
    this.projectId,
    this.worktreeSetup = false,
    this.hasWorktree = false,
  });

  final Api? api;
  final String? sessionId;
  final String? projectId;
  final bool worktreeSetup;
  final bool hasWorktree;
  final ConfigDoc doc;
  final VoidCallback closeAll;

  List<ProjectAction> get actions => actionsOf(doc.json);

  /// 把一個修改套在最新的內容上存回去（存檔排著隊，前一項存好之後清單可能已經變了，所以修改都照動作的名稱找，見
  /// putAction）；`at` 是存進去之後名為 [name] 的動作排第幾個。
  Future<({bool saved, int at})> edit(
    List<ProjectAction> Function(List<ProjectAction> list) change, [
    String? name,
  ]) async {
    var at = -1;
    final saved = await doc.writeJson((settings) {
      final next = change(actionsOf(settings));
      if (name != null) at = next.indexWhere((item) => item.name == name);
      return withActions(settings, next);
    });
    return (saved: saved, at: at);
  }

  /// 推進一個動作的那一頁（[name] 是 null 時是新的動作）。
  Future<void> open(BuildContext context, String? name) => showLevel<void>(
    context,
    title: name ?? '新动作',
    back: '项目动作',
    onClose: closeAll,
    wide: false,
    builder: (context) => ActionPage(model: this, name: name),
  );
}

/// 總覽：一列一個動作（名稱、命令），點進去改；最下面「添加动作」與說明。
class ActionsOverview extends StatelessWidget {
  const ActionsOverview({super.key, required this.model});

  final ActionsModel model;

  @override
  Widget build(BuildContext context) {
    final doc = model.doc;
    final k = cssPx(context);
    return ListenableBuilder(
      listenable: doc,
      builder: (context, _) {
        final actions = model.actions;
        final path = doc.file?.path;
        return DocScroll(
          top: 14,
          children: [
            SaveStatus(doc: doc, file: 'tap-code.json'),
            SizedBox(height: 12 * k),
            DocGate(
              doc: doc,
              builder: (context) => doc.json == null
                  ? DocBroken('${path ?? 'tap-code.json'} 格式有误，请修正后重新打开')
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 12 * k,
                      children: [
                        if (actions.isNotEmpty)
                          DocCard(
                            children: [
                              for (final action in actions)
                                Entry(
                                  label: action.name,
                                  value: action.command,
                                  mono: true,
                                  inset: false,
                                  onTap: () => unawaited(model.open(context, action.name)),
                                ),
                            ],
                          ),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: OutlineButton(
                            label: '添加动作',
                            icon: TapIcon.plus,
                            gap: 6,
                            onPressed: actions.length >= actionLimit
                                ? null
                                : () => unawaited(model.open(context, null)),
                          ),
                        ),
                        DocNote(
                          '项目动作保存在项目根目录的 tap-code.json${path != null ? '（$path）' : ''}中，可纳入版本控制，供该项目的所有会话使用。从状态栏的「动作」运行时，命令在以动作命名的终端中执行；若命令仍在运行，将切换到该终端，否则在同一终端中重新执行。最多可添加 $actionLimit 个。',
                        ),
                        if (model.worktreeSetup &&
                            model.api != null &&
                            model.projectId != null &&
                            model.projectId!.isNotEmpty) ...[
                          SizedBox(height: 4 * k),
                          DocCard(
                            children: [
                              Entry(
                                label: 'Worktree 环境准备…',
                                value:
                                    worktreeSetupSummary(WorktreeSetupConfig.fromProjectSettings(doc.json)) ?? '尚未配置',
                                inset: false,
                                onTap: () => unawaited(
                                  showWorktreeSetupSheet(
                                    context,
                                    api: model.api!,
                                    projectId: model.projectId!,
                                    sessionId: model.hasWorktree ? model.sessionId : null,
                                    onChanged: () => unawaited(doc.reload()),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ],
                    ),
            ),
          ],
        );
      },
    );
  }
}

/// 一個動作的一頁：名稱、命令、圖示、順序、刪除。[name] 是 null 時是新的動作：填好名稱、命令並選好圖示後點擊「创建」保存。
///
/// 編輯既有動作時存檔要等一下才回來，這段時間裡又改的（打完字直接點圖示：輸入框失焦存一次、點圖示再存一次）要建立在這一頁手上最新
/// 的內容上，不能用還沒存好的檔案內容（會把剛改的名稱蓋回去）；存的時候帶上一次存進去的名稱，照它找到這個動作（見
/// putAction）。都存好之後，檔案在別處改過（另一台裝置）才照檔案的內容更新這一頁。
class ActionPage extends StatefulWidget {
  const ActionPage({super.key, required this.model, required this.name});

  final ActionsModel model;
  final String? name;

  @override
  State<ActionPage> createState() => _ActionPageState();
}

class _ActionPageState extends State<ActionPage> {
  late ProjectAction _draft;
  String? _problem;

  /// 這一頁上一次存進去的名稱（新的動作還沒存過是 null），與還沒存好的有幾項。
  String? _stored;
  var _pending = 0;
  var _creatingBusy = false;
  var _confirmDelete = false;
  var _deleting = false;
  String _seen = '';

  ConfigDoc get _doc => widget.model.doc;

  bool get _creating => _stored == null && widget.name == null;

  @override
  void initState() {
    super.initState();
    _stored = widget.name;
    _draft = _saved ?? (name: '', command: '', icon: ActionIcon.play);
    _seen = _savedText;
    _doc.addListener(_docChanged);
  }

  @override
  void dispose() {
    _doc.removeListener(_docChanged);
    super.dispose();
  }

  /// 這一頁的動作在檔案裡現在的樣子（照上一次存進去的名稱找）。
  ProjectAction? get _saved {
    final stored = _stored;
    if (stored == null) return null;
    return widget.model.actions.where((item) => item.name == stored).firstOrNull;
  }

  String get _savedText {
    final saved = _saved;
    return saved == null ? '' : '${saved.name}\n${saved.command}\n${saved.icon.name}';
  }

  /// 檔案變了：都存好了、內容跟這一頁看到的不一樣（別處改過）才照檔案更新這一頁。
  void _docChanged() {
    final text = _savedText;
    if (text == _seen) {
      setState(() {});
      return;
    }
    _seen = text;
    final saved = _saved;
    if (saved != null && _pending == 0) setState(() => _draft = saved);
  }

  int? get _index {
    final stored = _stored;
    if (stored == null) return null;
    final at = widget.model.actions.indexWhere((item) => item.name == stored);
    return at < 0 ? null : at;
  }

  String? _validate(ProjectAction candidate, {required bool allowEmpty}) {
    final actions = widget.model.actions;
    final except = _index;
    return (candidate.name.isNotEmpty || !allowEmpty ? nameProblem(candidate.name, actions, except) : null) ??
        (candidate.command.isNotEmpty || !allowEmpty ? commandProblem(candidate.command) : null);
  }

  /// 新建態即時更新草稿與校驗，不因輸入失焦或點圖示意外提交離開。
  void _updateDraft(ProjectAction next) {
    final wrong = _validate(next, allowEmpty: true);
    setState(() {
      _draft = next;
      _problem = wrong;
    });
  }

  /// 改了一項：新建態僅更新草稿與校驗，等點「创建」保存；既有動作照規矩即時自動保存。
  void _commit(ProjectAction next) {
    if (_creating) {
      _updateDraft(next);
      return;
    }
    setState(() => _draft = next);
    final wrong = _validate(next, allowEmpty: false);
    setState(() => _problem = wrong);
    if (wrong != null) return;
    final cleaned = (name: next.name.trim(), command: next.command.trim(), icon: next.icon);
    final previous = _stored;
    _stored = cleaned.name;
    _seen = '${cleaned.name}\n${cleaned.command}\n${cleaned.icon.name}';
    _pending += 1;
    unawaited(
      widget.model.edit((list) => putAction(list, cleaned, previous), cleaned.name).then((_) {
        _pending -= 1;
      }),
    );
  }

  /// 明示「创建」：先沖刷輸入框，校驗通過後寫入 tap-code.json 並切換至該動作的編輯頁。
  Future<void> _create() async {
    if (_creatingBusy || !_creating) return;
    AutoText.flush();
    final wrong = _validate(_draft, allowEmpty: false);
    if (wrong != null) {
      setState(() => _problem = wrong);
      return;
    }
    final cleaned = (name: _draft.name.trim(), command: _draft.command.trim(), icon: _draft.icon);
    setState(() {
      _creatingBusy = true;
      _problem = null;
    });
    _pending += 1;
    try {
      final result = await widget.model.edit((list) => putAction(list, cleaned, null), cleaned.name);
      if (!mounted) return;
      if (result.saved && result.at >= 0) {
        _stored = cleaned.name;
        _seen = '${cleaned.name}\n${cleaned.command}\n${cleaned.icon.name}';
        final navigator = Navigator.of(context);
        navigator.pop();
        unawaited(widget.model.open(navigator.context, cleaned.name));
      }
    } finally {
      _pending -= 1;
      if (mounted) setState(() => _creatingBusy = false);
    }
  }

  void _move(int step) {
    AutoText.flush();
    final name = _stored ?? _draft.name;
    unawaited(widget.model.edit((list) => moved(list, list.indexWhere((item) => item.name == name), step), name));
  }

  Future<void> _delete() async {
    if (_deleting) return;
    setState(() => _deleting = true);
    final name = _stored ?? _draft.name;
    try {
      final result = await widget.model.edit(
        (list) => [
          for (final item in list)
            if (item.name != name) item,
        ],
      );
      if (result.saved && mounted) Navigator.of(context).pop();
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final action = _draft;
    final creating = _creating;
    final index = _index;
    final count = widget.model.actions.length;
    final canCreate =
        creating &&
        !_creatingBusy &&
        action.name.trim().isNotEmpty &&
        action.command.trim().isNotEmpty &&
        _problem == null;
    return DocScroll(
      top: 14,
      children: [
        SaveStatus(doc: _doc, file: 'tap-code.json'),
        SizedBox(height: 12 * k),
        DocGate(
          doc: _doc,
          builder: (context) => Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 12 * k,
            children: [
              DocCard(
                children: [
                  Field(
                    label: '名称',
                    child: AutoText(
                      label: '名称',
                      value: action.name,
                      mono: false,
                      maxLength: nameChars,
                      placeholder: '例如：测试',
                      onChanged: creating
                          ? (name) => _updateDraft((name: name, command: _draft.command, icon: _draft.icon))
                          : null,
                      onCommit: (name) => _commit((name: name, command: _draft.command, icon: _draft.icon)),
                    ),
                  ),
                  Field(
                    label: '命令',
                    hint: '单行命令，在会话的项目目录中执行',
                    child: AutoText(
                      label: '命令',
                      value: action.command,
                      maxLength: commandChars,
                      placeholder: '例如：npm test',
                      onChanged: creating
                          ? (command) => _updateDraft((name: _draft.name, command: command, icon: _draft.icon))
                          : null,
                      onCommit: (command) => _commit((name: _draft.name, command: command, icon: _draft.icon)),
                    ),
                  ),
                  Field(
                    label: '图标',
                    child: Semantics(
                      label: '图标',
                      explicitChildNodes: true,
                      child: Wrap(
                        spacing: 6 * k,
                        runSpacing: 6 * k,
                        children: [
                          for (final icon in ActionIcon.values)
                            _IconChoice(
                              icon: icon,
                              chosen: action.icon == icon,
                              onTap: () {
                                AutoText.flush();
                                _commit((name: _draft.name, command: _draft.command, icon: icon));
                              },
                            ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
              if (_problem != null) FormError(_problem!),
              if (creating) ...[
                const DocNote('填写名称和命令，选择图标后点击「创建」保存至 tap-code.json。'),
                TapButton(
                  label: _creatingBusy ? '正在创建…' : '创建',
                  icon: TapIcon.plus,
                  iconSize: 15 * k,
                  primary: true,
                  block: true,
                  busy: _creatingBusy,
                  onPressed: canCreate ? () => unawaited(_create()) : null,
                ),
              ] else ...[
                Row(
                  spacing: 8 * k,
                  children: [
                    OutlineButton(
                      label: '上移',
                      icon: TapIcon.arrowUp,
                      height: 36,
                      onPressed: index == null || index == 0 ? null : () => _move(-1),
                    ),
                    OutlineButton(
                      label: '下移',
                      icon: TapIcon.arrowDown,
                      height: 36,
                      onPressed: index == null || index == count - 1 ? null : () => _move(1),
                    ),
                    const Spacer(),
                    if (!_confirmDelete)
                      TouchHitPad(
                        minWidth: 38,
                        minHeight: 38,
                        child: _DeleteButton(onTap: () => setState(() => _confirmDelete = true)),
                      ),
                  ],
                ),
                if (_confirmDelete)
                  Container(
                    padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 10 * k),
                    decoration: BoxDecoration(
                      color: c.panelBg,
                      border: Border.all(color: mix(c.destructive, 0.35, c.border), width: k),
                      borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 8 * k,
                      children: [
                        Text(
                          '确认删除动作「${action.name}」？此操作不会影响正在运行的终端。',
                          style: TapText.sans(11.6071, height: 17.4107, color: c.fg2),
                        ),
                        Wrap(
                          alignment: WrapAlignment.end,
                          spacing: 8 * k,
                          runSpacing: 6 * k,
                          children: [
                            TouchHitPad(
                              minWidth: 38,
                              minHeight: 38,
                              child: TapButton(
                                label: '取消',
                                small: true,
                                onPressed: _deleting ? null : () => setState(() => _confirmDelete = false),
                              ),
                            ),
                            if (_deleting)
                              const TapButton(label: '正在删除…', small: true, busy: true, onPressed: null)
                            else
                              TouchHitPad(
                                minWidth: 38,
                                minHeight: 38,
                                child: DangerButton(
                                  label: '确认删除',
                                  armKey: _stored ?? action.name,
                                  onPressed: () => unawaited(_delete()),
                                ),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

/// 一個圖示（`.action-icon`）：觸控 40 見方、圓角 8、1 的框；選中的是品牌色混框色的框、淡品牌底、品牌色的圖示。
class _IconChoice extends StatelessWidget {
  const _IconChoice({required this.icon, required this.chosen, required this.onTap});

  final ActionIcon icon;
  final bool chosen;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final size = UiScale.touchOf(context) ? 40.0 : 34 * 13 / 14 * k;
    return Semantics(
      container: true,
      inMutuallyExclusiveGroup: true,
      checked: chosen,
      label: actionIconLabels[icon],
      onTap: onTap,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          width: size,
          height: size,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: chosen ? c.brandSoft : null,
            border: Border.all(color: chosen ? mix(c.brand, 0.6, c.border) : c.border, width: k),
            borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
          ),
          child: TapIconView(actionIcons[icon]!, size: 16 * k, color: chosen ? c.brand : c.mutedFg),
        ),
      ),
    );
  }
}

/// 「删除动作」（`.text-button.is-danger`）：紅字、前面 14 的垃圾桶，觸控時至少 36 高；按著時是共用文字按鈕的品牌色薄染
/// （`.text-button:active`，字照舊是紅的）。
class _DeleteButton extends StatelessWidget {
  const _DeleteButton({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Semantics(
      container: true,
      button: true,
      label: '删除动作',
      onTap: onTap,
      excludeSemantics: true,
      child: PressFill(
        onTap: onTap,
        child: Container(
          height: 36 * k,
          padding: EdgeInsets.symmetric(horizontal: 8 * k),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 5 * k,
            children: [
              TapIconView(TapIcon.trash2, size: 14 * k, color: c.destructive),
              Text(
                '删除动作',
                style: TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w500, color: c.destructive),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 外框的小按鈕（`.button.is-small.is-outline`）：品牌色的字與圖示、品牌色 45% 的框、白底；觸控時 34 高（動作頁的工具列
/// 是 36），左右 10、圓角 7。按不下時淡到 0.45。
class OutlineButton extends StatefulWidget {
  const OutlineButton({
    super.key,
    required this.label,
    required this.icon,
    required this.onPressed,
    this.height = 34,
    this.gap = 7,
  });

  final String label;
  final TapIcon icon;
  final VoidCallback? onPressed;
  final double height;
  final double gap;

  @override
  State<OutlineButton> createState() => _OutlineButtonState();
}

class _OutlineButtonState extends State<OutlineButton> {
  var _down = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final enabled = widget.onPressed != null;
    return Semantics(
      container: true,
      button: true,
      enabled: enabled,
      label: widget.label,
      onTap: widget.onPressed,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: enabled ? (_) => setState(() => _down = true) : null,
        onTapUp: (_) => setState(() => _down = false),
        onTapCancel: () => setState(() => _down = false),
        onTap: widget.onPressed,
        child: Opacity(
          opacity: enabled ? 1 : 0.45,
          // 主題的掛勾樣式（`.button.is-small.is-outline`）。
          child: PartButton(
            variants: const {'small'},
            disabled: !enabled,
            active: _down,
            box: BoxDecoration(
              color: _down ? c.brandSoft : c.bg,
              border: Border.all(color: c.brand.withValues(alpha: 0.45), width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * k),
            ),
            foreground: c.brand,
            scale: k,
            builder: (context, decoration, part, ink) => Container(
              height: widget.height * k,
              padding: EdgeInsets.symmetric(horizontal: 10 * k),
              decoration: decoration,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: widget.gap * k,
                children: [
                  TapIconView(widget.icon, size: 14 * k, color: ink),
                  Text(
                    PartText.text(part, TapType.buttonCase.apply(widget.label)),
                    style: PartText.style(
                      part,
                      TapText.sans(
                        11.6071,
                        height: 17.4107,
                        weight: TapType.button,
                        letterSpacing: noSpacing,
                        color: c.brand,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
