// 「团队规则」頁（「团队设置与归档」→「团队规则」）：只有使用者在頁面上改，統筹的
// CLI 只能看。分組：验证与分批、汇报、Git、进度与交接、团队守则（成員記憶體上限在執行內核層級設定，這裡不放「资源」）。
// 每條的說明照執行內核目前的行為寫：只有「发起验证」「按固定格式汇报」由執行內核檢查，其餘只寫進角色說明（分批只寫進
// 統筹的說明）；執行內核連說明都不寫的「检测直接连接编译机」先不顯示。
//
// 更改自動保存：開關與選項按下就存；文字欄離開欄位（單行欄也可以按回車）時存，組字中不存，正在編輯的欄位不被改寫。
// 每次保存都以執行內核最新的規則為底稿，只換這一次改到的欄位。頂上的狀態列寫「更改自动保存」「正在保存…」
// 「已保存」「保存失败：…」，欄位格式有誤時寫原因、不存。舊團隊（沒有存過規則）顯示「当前团队沿用默认规则」與
// 「启用推荐规则」；執行內核還沒有這個功能時寫「当前执行内核不支持」。手機上是從右側滑入的一頁（showLevel），不用底部彈出。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';

import '../../logic/team_rules.dart';
import '../../state/teams.dart';
import '../../theme/theme.dart';
import '../../ui/agent_pages.dart' show DocScroll, SaveState, SettingsSection, SettingSwitch, StatusLine, setX;
import '../../ui/controls.dart';
import '../../ui/float_portal.dart' show RouteBackScope;
import '../../ui/form.dart' show cssPx;
import '../../ui/sheet.dart' show showSheet;
import '../../ui/page_sheet.dart' show showPageSheet;
import '../../ui/ui_scale.dart';
import '../session/addon_field.dart' show AddonField, FieldAddons, fieldAddonsFor;
import 'team_tap.dart' show TeamChoice;

/// 「已保存」顯示多久後換回平常那一行。
const _savedShown = Duration(seconds: 6);

/// 由執行內核檢查的條目、只寫進角色說明的條目，說明最後接的那一句。
const teamRuleChecked = '由执行内核检查。';
const teamRuleHintOnly = '仅作为提示写入角色说明。';
const teamRuleLeaderHintOnly = '仅作为提示写入统筹的说明。';

/// 打開「团队规则」：手機上從右側滑入、左上角返回「团队设置与归档」；電腦上疊一個對話框。
Future<void> openTeamRules(BuildContext context, TeamController controller) {
  Widget page(BuildContext _) => TeamRulesPage(controller: controller);
  if (UiScale.mobileOf(context)) {
    final navigator = Navigator.of(context);
    return showPageSheet<void>(
      context,
      title: '团队规则',
      back: '团队设置与归档',
      // 右上角「关闭」收起整疊：規則這一頁與底下的「团队设置与归档」。
      onClose: () => navigator
        ..pop()
        ..pop(),
      builder: page,
    );
  }
  return showSheet<void>(context, title: '团队规则', width: 560, builder: page);
}

class TeamRulesPage extends StatefulWidget {
  const TeamRulesPage({super.key, required this.controller});

  final TeamController controller;

  @override
  State<TeamRulesPage> createState() => _TeamRulesPageState();
}

/// 頁面上的文字欄。
enum _Field { protect, authorName, authorEmail, handoff, notes }

class _TeamRulesPageState extends State<TeamRulesPage> {
  TeamController get _team => widget.controller;

  final _text = {for (final field in _Field.values) field: TextEditingController()};

  /// 每一欄上一次照執行內核的規則填進去的字：執行內核的值變了才換欄位裡的字，保存失敗、還沒存的字不被蓋掉。
  final _base = <_Field, String>{};

  /// 正在編輯（有焦點）的欄位：不改寫它的字。
  final _focused = <_Field>{};

  /// 每一欄的位置（鍵盤升起時把聚焦的整欄捲到看得見）。
  final _fieldKeys = {for (final field in _Field.values) field: GlobalKey(debugLabel: 'team-rule-${field.name}')};

  /// 上一次看到的鍵盤高度：升起時把聚焦的欄位捲到鍵盤上方。
  var _keyboard = 0.0;

  /// 欄位格式有誤的原因；有的時候不存，狀態列寫第一個原因。
  final _invalid = <_Field, String>{};
  var _invalidLeaveGuard = false;
  var _allowInvalidPop = false;
  Timer? _savedTimer;
  int? _savedShownFor;

  /// 正在由 `_adopt()` 寫入遠端規則文字時為 true，避免觸發程式改字自動保存。
  var _adopting = false;

  /// 團隊守則上一次看到的內容（區分游標移動與實際文字變動，供失焦狀態下點擊「转为繁体」／「撤销」即時保存）。
  var _lastNotesText = '';

  /// 下一次修改的底稿（執行內核最新的一份；舊團隊照預設）。
  TeamRules get _latest => _team.rulesLatest ?? TeamRules.legacy();

  /// 團隊守則欄的語言轉換插件：僅提供手動「转为繁体」與同步預覽，不於保存時強制覆寫共用原文；
  /// 各成員實際收到規則時，由執行內核依該成員 CLI 是否開啟自動轉換分別處理。
  late final FieldAddons _notesAddons = fieldAddonsFor(api: _team.space.api, agent: '');

  @override
  void initState() {
    super.initState();
    _team.watchRules();
    _team.addListener(_changed);
    _text[_Field.notes]!.addListener(_onNotesControllerChanged);
    _adopt();
  }

  @override
  void dispose() {
    _team.removeListener(_changed);
    _team.unwatchRules();
    _savedTimer?.cancel();
    _text[_Field.notes]!.removeListener(_onNotesControllerChanged);
    // 離開頁面時還沒存的字照樣存（格式有誤的不存）；這時不能再重建畫面。
    _saveFields(_Field.values, rebuild: false, ignoreComposing: true);
    for (final field in _text.values) {
      field.dispose();
    }
    super.dispose();
  }

  void _onNotesControllerChanged() {
    final current = _text[_Field.notes]!.text;
    if (current == _lastNotesText) return;
    _lastNotesText = current;
    if (_adopting || !mounted) return;
    setState(() => _validate(_Field.notes));
    // 失焦狀態下點擊「转为繁体」或「撤销」直接改動文字時立即自動保存。
    if (!_focused.contains(_Field.notes)) {
      _saveFields([_Field.notes], ignoreComposing: true);
    }
  }

  void _changed() {
    if (!mounted) return;
    _adopt();
    _armSaved();
    setState(() {});
  }

  static String _textOf(_Field field, TeamRules rules) => switch (field) {
    _Field.protect => rules.gitProtect.join(', '),
    _Field.authorName => rules.gitAuthor?.name ?? '',
    _Field.authorEmail => rules.gitAuthor?.email ?? '',
    _Field.handoff => rules.handoffPath ?? '',
    _Field.notes => rules.notes,
  };

  /// 照執行內核的規則更新文字欄：只換值變了的欄位，有焦點的不換。
  void _adopt() {
    if (_team.rules == null) return;
    final rules = _latest;
    _adopting = true;
    try {
      for (final field in _Field.values) {
        final value = _textOf(field, rules);
        if (_base[field] == value) continue;
        _base[field] = value;
        if (_focused.contains(field)) continue;
        final controller = _text[field]!;
        if (controller.text != value) controller.text = value;
        if (field == _Field.notes) _lastNotesText = controller.text;
        _invalid.remove(field);
      }
    } finally {
      _adopting = false;
    }
  }

  /// 「已保存」顯示 6 秒後換回平常那一行。
  void _armSaved() {
    final saved = _team.rulesSavedAt;
    if (saved == null || saved == _savedShownFor) return;
    _savedShownFor = saved;
    _savedTimer?.cancel();
    _savedTimer = Timer(_savedShown, () {
      if (mounted) setState(() {});
    });
  }

  /// 存一個開關或選項：套在最新的底稿上，只換這一欄。
  void _edit(TeamRules Function(TeamRules rules) change) {
    unawaited(_team.saveRules(change(_latest)));
    setState(() {});
  }

  /// 檢查一欄的字，記下格式有誤的原因（作者的兩欄一起判斷）。
  void _validate(_Field field) {
    String text(_Field f) => _text[f]!.text;
    switch (field) {
      case _Field.authorName || _Field.authorEmail:
        _invalid
          ..remove(_Field.authorName)
          ..remove(_Field.authorEmail);
        final error = parseAuthor(text(_Field.authorName), text(_Field.authorEmail)).error;
        if (error != null) _invalid[field] = error;
      case _Field.protect:
        final error = parseProtectedBranches(text(field)).map(branchNameError).whereType<String>().firstOrNull;
        if (error == null) {
          _invalid.remove(field);
        } else {
          _invalid[field] = error;
        }
      case _Field.handoff || _Field.notes:
        final error = field == _Field.handoff ? handoffPathError(text(field)) : notesError(text(field));
        if (error == null) {
          _invalid.remove(field);
        } else {
          _invalid[field] = error;
        }
    }
    if (_invalid.isEmpty) _invalidLeaveGuard = false;
  }

  void _revealFirstInvalid() {
    final first = _invalid.keys.firstOrNull;
    if (first == null) return;
    final target = _fieldKeys[first]?.currentContext;
    if (target == null || !target.mounted) return;
    unawaited(Scrollable.ensureVisible(target, alignment: 0.2, duration: const Duration(milliseconds: 180)));
  }

  /// 把幾欄的字存起來：格式有誤、組字中、跟執行內核最新的一樣的不送；要送的套在最新的底稿上一次送出。
  /// [ignoreComposing]：離開欄位時照樣存（失焦本身就結束組字；外層的失焦通知比文字欄自己清掉組字範圍早到，照組字範圍
  /// 略過的話，這一欄要等離開頁面才存）。
  void _saveFields(Iterable<_Field> fields, {bool rebuild = true, bool ignoreComposing = false}) {
    final base = _latest;
    final next = _withFields(base, fields, ignoreComposing: ignoreComposing);
    if (!next.sameShown(base)) unawaited(_team.saveRules(next));
    if (rebuild && mounted) setState(() {});
  }

  /// 把幾欄的字套在 [base] 上（格式有誤的欄不套；沒有 [ignoreComposing] 時組字中的欄也不套）。
  TeamRules _withFields(TeamRules base, Iterable<_Field> fields, {bool ignoreComposing = false}) {
    var next = base;
    for (final field in fields) {
      final controller = _text[field]!;
      if (!ignoreComposing && controller.value.composing.isValid) continue;
      _validate(field);
      if (_invalid.containsKey(field)) continue;
      next = switch (field) {
        _Field.protect => next.withGitProtect(parseProtectedBranches(controller.text)),
        _Field.authorName || _Field.authorEmail => next.withGitAuthor(
          parseAuthor(_text[_Field.authorName]!.text, _text[_Field.authorEmail]!.text).author,
        ),
        _Field.handoff => next.withHandoffPath(controller.text.trim().isEmpty ? null : controller.text.trim()),
        _Field.notes => next.withNotes(controller.text.trimRight()),
      };
    }
    return next;
  }

  /// 舊團隊按「启用推荐规则」：正在保存時不送（剛離開的欄位正在存，存好之後規則已啟用、這顆按鈕就收起）；送出時把欄位
  /// 裡已經打好的字一併套上，不會被推薦規則的空白欄位蓋掉。
  void _enableRecommended() {
    if (_team.rulesBusy) return;
    unawaited(_team.saveRules(_withFields(TeamRules.recommended(), _Field.values, ignoreComposing: true)));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    if (keyboard > _keyboard && _focused.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _revealFocused());
    }
    _keyboard = keyboard;
  }

  /// 把聚焦的整欄捲到看得見：文字欄自己只顧到游標那一行，多行的守則底下幾行與外框會留在鍵盤下面。
  void _revealFocused() {
    if (!mounted) return;
    for (final field in _focused) {
      final target = _fieldKeys[field]?.currentContext;
      if (target == null || !target.mounted) continue;
      unawaited(
        Scrollable.ensureVisible(
          target,
          alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
          duration: TapMotion.fast,
        ),
      );
    }
  }

  void _focusChanged(_Field field, bool focused) {
    if (focused) {
      _focused.add(field);
      // 鍵盤已經在時換到另一欄：同樣捲到看得見。
      if (_keyboard > 0) WidgetsBinding.instance.addPostFrameCallback((_) => _revealFocused());
      return;
    }
    _focused.remove(field);
    _saveFields([field], ignoreComposing: true);
  }

  /// 頂上一行的狀態。
  (SaveState, String) _status() {
    final invalid = _invalid.values.firstOrNull;
    if (invalid != null) return (SaveState.error, invalid);
    if (_team.rulesBusy) return (SaveState.saving, '正在保存…');
    final error = _team.rulesError;
    if (error != null) return (SaveState.error, '保存失败：$error');
    final saved = _team.rulesSavedAt;
    if (saved != null && clock.now().millisecondsSinceEpoch - saved < _savedShown.inMilliseconds) {
      return (SaveState.ok, '已保存');
    }
    return (SaveState.idle, '更改自动保存');
  }

  Widget _textRule(
    _Field field, {
    required String label,
    required String? note,
    required String placeholder,
    bool mono = false,
    int lines = 1,
    TextInputType keyboard = TextInputType.text,
    FieldAddons? addons,
  }) {
    return _TextRule(
      key: _fieldKeys[field],
      label: label,
      note: note,
      controller: _text[field]!,
      placeholder: placeholder,
      mono: mono,
      lines: lines,
      keyboard: keyboard,
      addons: addons,
      invalid: _invalid.containsKey(field),
      onChanged: () => setState(() => _validate(field)),
      onFocusChange: (focused) => _focusChanged(field, focused),
      // 單行欄按回車就存；多行的守則裡回車是換行，離開欄位時才存。
      onSubmitted: lines == 1 ? () => _saveFields([field]) : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    // 鍵盤升起時整頁讓出鍵盤的高（與「团队设置与归档」、成員詳情相同）：捲動區的底停在鍵盤上緣，聚焦的整欄捲到看得見
    // （didChangeDependencies），打字時游標所在的行由文字欄自己顧，其餘內容仍可捲動；鍵盤收起後恢復。捲動區不畫到鍵盤底下，否則文字欄把被
    // 鍵盤蓋住的地方也當成看得見，不往上捲。鍵盤在時底部的安全區已在鍵盤下面，不再另外留（同設定頁的做法）。
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    return RouteBackScope(
      active: _invalid.isNotEmpty && !_allowInvalidPop,
      allPlatforms: true,
      onPop: () {
        if (_invalid.isNotEmpty) {
          setState(() => _invalidLeaveGuard = true);
          WidgetsBinding.instance.addPostFrameCallback((_) => _revealFirstInvalid());
        }
      },
      child: Padding(
        padding: EdgeInsets.only(bottom: keyboard),
        child: MediaQuery.removePadding(
          context: context,
          removeBottom: keyboard > 0,
          child: Builder(builder: _content),
        ),
      ),
    );
  }

  Widget _content(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final state = _team.rules;
    if (state == null) {
      return DocScroll(
        top: 14,
        children: [
          Padding(
            padding: EdgeInsets.symmetric(horizontal: (setX + 1) * k, vertical: 12 * k),
            child: Text(
              _team.rulesKnown ? '当前执行内核不支持团队规则。更新执行内核后可在此设置。' : '正在读取团队规则…',
              style: TapText.sans(12.5, height: 19, color: c.mutedFg),
            ),
          ),
        ],
      );
    }
    final rules = _latest;
    final (saveState, saveText) = _status();
    // 有沒存完的更改時先不顯示「启用推荐规则」，免得兩份互相蓋掉。
    final legacy = state.legacy && !_team.rulesBusy;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 頂部固定狀態列：捲動到下方守則時仍能看到保存結果與校驗錯誤。
        Container(
          padding: EdgeInsets.symmetric(horizontal: (setX + 4) * k, vertical: 10 * k),
          decoration: BoxDecoration(
            color: c.panelBg,
            border: Border(
              bottom: BorderSide(color: c.border, width: k),
            ),
          ),
          child: StatusLine(state: saveState, text: saveText),
        ),
        if (_invalidLeaveGuard && _invalid.isNotEmpty)
          Container(
            key: const ValueKey('team-rules-invalid-guard'),
            padding: EdgeInsets.symmetric(horizontal: (setX + 4) * k, vertical: 8 * k),
            decoration: BoxDecoration(
              color: c.warning.withValues(alpha: 0.12),
              border: Border(
                bottom: BorderSide(color: c.warning.withValues(alpha: 0.35), width: k),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 6 * k,
              children: [
                Text(
                  '存在格式有误且尚未保存的字段，离开将丢失这些修改。',
                  style: TapText.sans(11.4, height: 16.0, weight: FontWeight.w500, color: c.warning),
                ),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  spacing: 8 * k,
                  children: [
                    TapButton(
                      label: '留在此页修改',
                      small: true,
                      onPressed: () {
                        setState(() => _invalidLeaveGuard = false);
                        _revealFirstInvalid();
                      },
                    ),
                    TapButton(
                      label: '放弃修改并离开',
                      small: true,
                      quietDanger: true,
                      onPressed: () {
                        setState(() {
                          _invalidLeaveGuard = false;
                          _allowInvalidPop = true;
                        });
                        Navigator.of(context).pop();
                      },
                    ),
                  ],
                ),
              ],
            ),
          ),
        Expanded(
          child: DocScroll(
            top: 14,
            children: [
              if (legacy) ...[_LegacyNotice(onEnable: _enableRecommended), SizedBox(height: 18 * k)],
              SettingsSection(
                title: '验证与分批',
                children: [
                  _Choices<TeamVerifyWho>(
                    title: '发起验证',
                    note: '成员执行 team verify 时，按此设置决定是否允许。$teamRuleChecked',
                    items: const [(TeamVerifyWho.leader, '仅统筹'), (TeamVerifyWho.anyone, '所有成员')],
                    value: rules.verifyWho,
                    onChanged: (who) => _edit((r) => r.withVerifyWho(who)),
                  ),
                  SettingSwitch(
                    title: '按批次派发任务',
                    note: '统筹派发任务时须指定批次。$teamRuleLeaderHintOnly',
                    value: rules.batchRequired,
                    onChanged: (on) => _edit((r) => r.withBatchRequired(on)),
                  ),
                  SettingSwitch(
                    title: '只修改负责的文件',
                    note: '成员只修改派工写明负责的文件，确需改动其他文件时在汇报中写明。$teamRuleHintOnly',
                    value: rules.fileOwnership != TeamFileOwnership.off,
                    onChanged: (on) =>
                        _edit((r) => r.withFileOwnership(on ? TeamFileOwnership.warn : TeamFileOwnership.off)),
                  ),
                ],
              ),
              SizedBox(height: 18 * k),
              SettingsSection(
                title: '汇报',
                children: [
                  SettingSwitch(
                    title: '按固定格式汇报',
                    note: '完成任务时须依次填写提交编号、改动内容、验证、未覆盖与注意事项。$teamRuleChecked',
                    value: rules.reportStructured,
                    onChanged: (on) => _edit((r) => r.withReportStructured(on)),
                  ),
                ],
              ),
              SizedBox(height: 18 * k),
              SettingsSection(
                title: 'Git',
                note: '本组规则仅作为提示写入成员的角色说明，执行内核不检查 Git 操作。',
                children: [
                  _textRule(
                    _Field.protect,
                    label: '受保护的分支',
                    note: '成员不得在这些分支上提交或合并。多个分支以逗号分隔，@default 表示默认分支。$teamRuleHintOnly',
                    placeholder: '例如：@default, release',
                    mono: true,
                  ),
                  SettingSwitch(
                    title: '不推送到远程仓库',
                    note: teamRuleHintOnly,
                    value: rules.gitNoPush,
                    onChanged: (on) => _edit((r) => r.withGitNoPush(on)),
                  ),
                  _textRule(_Field.authorName, label: '提交作者名称', note: null, placeholder: '例如：Your Name'),
                  _textRule(
                    _Field.authorEmail,
                    label: '提交作者邮箱',
                    note: '成员提交时使用的作者；名称与邮箱均留空则不写入。$teamRuleHintOnly',
                    placeholder: '例如：name@example.com',
                    mono: true,
                    keyboard: TextInputType.emailAddress,
                  ),
                ],
              ),
              SizedBox(height: 18 * k),
              SettingsSection(
                title: '进度与交接',
                children: [
                  _Choices<int?>(
                    title: '汇报进度的间隔',
                    note: '成员工作期间按此间隔用 team report 汇报当前进度。$teamRuleHintOnly',
                    items: [for (final minutes in teamRulesProgressPresets) (minutes, progressLabel(minutes))],
                    value: rules.progressMinutes,
                    onChanged: (minutes) => _edit((r) => r.withProgressMinutes(minutes)),
                  ),
                  _textRule(
                    _Field.handoff,
                    label: '交接文件',
                    note: '工作树内的相对路径，{task} 替换为任务编号；成员在该文件记录当前进度与交接内容。$teamRuleHintOnly',
                    placeholder: '例如：.tap-code/handoff/{task}.md',
                    mono: true,
                  ),
                ],
              ),
              SizedBox(height: 18 * k),
              SettingsSection(
                title: '团队守则',
                children: [
                  _textRule(
                    _Field.notes,
                    label: '团队守则',
                    note:
                        '写入成员的角色说明，例如提交信息的格式、汇报使用的语言；所用 CLI 已开启“发送前自动转为繁体”的成员收到时转为繁体，其他成员收到原文。离开输入框时保存。$teamRuleHintOnly'
                        '（${_text[_Field.notes]!.text.runes.length} / $teamRulesNotesLimit）',
                    placeholder: '例如：提交信息只写功能与改动；预览脚本最多调整两轮。',
                    lines: 6,
                    addons: _notesAddons,
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 舊團隊：沿用預設規則的說明與「启用推荐规则」。
class _LegacyNotice extends StatelessWidget {
  const _LegacyNotice({required this.onEnable});

  final VoidCallback onEnable;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.all(12 * k),
      decoration: BoxDecoration(
        color: c.muted,
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8 * k,
        children: [
          Text(
            '当前团队沿用默认规则',
            style: TapText.sans(12.5, height: 18.5, weight: FontWeight.w600, color: c.fg),
          ),
          Text(
            '默认规则：仅统筹可以发起验证，汇报须按固定格式填写，其余规则未启用。启用后，规则写入成员与统筹的角色说明。',
            style: TapText.sans(11.6, height: 17.5, color: c.fg2),
          ),
          TapButton(label: '启用推荐规则', small: true, primary: true, onPressed: onEnable),
        ],
      ),
    );
  }
}

/// 一條規則的單選（名稱、說明、一排小按鈕），放在卡片裡。
class _Choices<T> extends StatelessWidget {
  const _Choices({
    required this.title,
    required this.note,
    required this.items,
    required this.value,
    required this.onChanged,
  });

  final String title;
  final String note;
  final List<(T, String)> items;
  final T value;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 10 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 6 * k,
        children: [
          Text(title, style: TapText.sans(13, height: 19.5, color: c.fg)),
          Text(note, style: TapText.sans(11.1429, height: 17.2714, color: c.mutedFg)),
          Semantics(
            label: title,
            container: true,
            explicitChildNodes: true,
            child: Wrap(
              spacing: 6 * k,
              runSpacing: 6 * k,
              children: [
                for (final (item, label) in items)
                  TeamChoice(
                    label: label,
                    selected: item == value,
                    onTap: item == value ? null : () => onChanged(item),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 一條文字規則：欄位、說明；焦點進出交給頁面（離開時存），單行欄按回車也存；格式有誤時外框標紅。
class _TextRule extends StatelessWidget {
  const _TextRule({
    super.key,
    required this.label,
    required this.note,
    required this.controller,
    required this.placeholder,
    required this.onChanged,
    required this.onFocusChange,
    this.onSubmitted,
    this.mono = false,
    this.lines = 1,
    this.keyboard = TextInputType.text,
    this.invalid = false,
    this.addons,
  });

  final String label;
  final String? note;
  final TextEditingController controller;
  final String placeholder;
  final VoidCallback onChanged;
  final ValueChanged<bool> onFocusChange;
  final VoidCallback? onSubmitted;
  final bool mono;
  final int lines;
  final TextInputType keyboard;
  final bool invalid;
  final FieldAddons? addons;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final submit = onSubmitted;
    Widget field = Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: onFocusChange,
      child: addons != null
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 6 * k,
              children: [
                ExcludeSemantics(
                  child: Text(
                    label,
                    style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: c.fg2),
                  ),
                ),
                Semantics(
                  container: true,
                  child: AddonField(
                    controller: controller,
                    label: label,
                    placeholder: placeholder,
                    addons: addons,
                    minHeight: 132 * k,
                    maxLength: 100000,
                    onChanged: (_) => onChanged(),
                  ),
                ),
              ],
            )
          : LabeledField(
              label: label,
              controller: controller,
              placeholder: placeholder,
              mono: mono,
              lines: lines,
              keyboard: keyboard,
              onChanged: (_) => onChanged(),
              onSubmitted: submit == null ? null : (_) => submit(),
            ),
    );
    if (invalid) {
      field = Container(
        padding: EdgeInsets.all(6 * k),
        decoration: BoxDecoration(
          color: c.destructive.withValues(alpha: 0.04),
          border: Border.all(color: c.destructive, width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
        ),
        child: field,
      );
    }
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 10 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          field,
          if (note case final note?) Text(note, style: TapText.sans(11.1429, height: 17.2714, color: c.mutedFg)),
        ],
      ),
    );
  }
}
