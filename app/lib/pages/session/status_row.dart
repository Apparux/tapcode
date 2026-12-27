// 會話底部的狀態列（輸入卡下面那一排，手機版）。對應網頁端：
// - web/src/SessionOptions.tsx 的 StatusRow（整排的排法）與 part === 'status'（額度、本机、上下文圈 contextRing）；
// - web/src/SessionView.tsx 的 statusLead（左邊：分支或資料夾、改動）、changesEntry、moreEntry 與 compactCount；
// - web/src/WorkspaceChips.tsx（資料夾、分支，BranchName 放不下時左右滑）、web/src/StatusMore.tsx（「更多」那一顆）、
//   web/src/StatusOverview.tsx（整体状况、本机 MachineStatus 與 MachineBars）、web/src/QuotaRing.tsx（額度圈）；
// - 樣式：styles.css 的 .session-status、.status-group（手機的覆寫）、.status-group.is-locked、.option-limit、
//   .option-context；git.css 的 .ws-chip；inspector.css 的 .status-changes；statusOverview.css；quotaRing.css；
//   statusPopover.css 的 .status-more。
// 數字照網頁端量的（402 寬的手機，介面縮放 13/14）：整排 24.14 高、左右留 2、兩組之間至少 12、組裡間隔 8；按鈕
// 左右留 7、圓角 999；字 11.14、行高 1.5；疊成兩行的小字 10、行高 1、兩行之間 1。
// 電腦版（滑鼠操作，整個畫面放大 14/13）：固定的 CSS 像素（內距、間隔、圖示、小點、細條、疊成兩行的小字）乘 cssPx，跟著
// 字級的（`calc(N * var(--u))`：整排的高、字級）照觸控的數寫（對齊網頁端 1280×860 尺寸）。分支那一顆的
// 圖示與名稱之間手機 3、電腦 4（git.css 只在手機版改成 3）。
// 點了冒出來的小框（StatusPopover：上下文、整体状况、本机、更多、分支選單、資料夾）還沒做：元件只收點按的回呼，
// `open` 是給之後的小框用的（點開時那一顆是淡灰底、字換成主要字色）。
// 直接鍵入時最左邊一顆按下的「直接键入」（點了返回輸入框），終端畫面時改動後面寫終端的大小（列×行）。
// 同時做的幾個方案之一時，分支後面一顆「方案 A」（web/src/CompareSheet.tsx 的 PlanChip、plans.css 的 .status-plan），點了打開
// 比较方案。電腦版的「▷ 动作」、設備鈕與插件按鈕（plugins.css 的 .plugin-chip）。
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../../api/models.dart' show Compare, Json, Session;
import '../../logic/context_detail.dart';
import '../../logic/git.dart';
import '../../logic/limits.dart';
import '../../logic/machine.dart';
import '../../logic/new_session.dart' show basename;
import '../../logic/marquee.dart';
import '../../logic/status_overview.dart';
import '../../logic/transcript.dart' show CliStatus;
import '../../logic/usage.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart' show mix;
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/status_gauges.dart';
import '../../ui/ui_scale.dart';

export '../../ui/status_gauges.dart'
    show ContextPie, ContextPiePainter, QuotaRing, QuotaRingPainter, modelWeekShare, quotaHigh;

/// 手機的介面縮放（網頁端的 `--u`：基準字號 13 ÷ 14）。
const _u = 13 / 14;

/// 整排與每一顆按鈕的高（`calc(26 * var(--u))`）。
const _height = 26 * _u;

/// 字級（`.session-status` 的 `calc(12 * var(--u))`）與行高（1.5）。
const _font = 12 * _u;
const _line = _font * 1.5;

/// 分支名稱（`.ws-chip.is-branch > .mono`：等寬字 `calc(11.5 * var(--u))`，行高 1.5；手機上最寬 12rem）。
const _branchFont = 11.5 * _u;
const _branchMax = 192.0;

/// 資料夾名稱最寬 9rem（`.ws-chip.is-folder > span`）。
const _folderMax = 144.0;

/// 疊成上下兩行的小字（`.status-stack`：`max(10px, calc(10 * var(--u)))`，行高 1）。
const _stackFont = 10.0;

const _transparent = Color(0x00000000);

/// JS 的 Math.round：剛好一半時往正無限大進位。
int _round(num value) {
  final down = value.floor();
  return value - down >= 0.5 ? down + 1 : down;
}

/// JS 印數字的寫法：整數不帶「.0」。
String _number(double value) => value.isFinite && value == value.truncateToDouble() ? '${value.toInt()}' : '$value';

/// 手機頂欄與狀態列的 +N −M 位置有限：一千以上寫成 1.2k（SessionView.tsx 的 compactCount）。
String compactCount(int count) =>
    count < 1000 ? '$count' : '${_number(double.parse((count / 1000).toStringAsFixed(count < 10000 ? 1 : 0)))}k';

/// statusLine 資料超過一小時就不算數（CLI 可能已經結束或換了設定）：SessionOptions.tsx 的 `fresh`。
Json? freshStatusLine(Json? line, [int? now]) {
  final at = line?['at'];
  if (at is! num || at == 0) return null;
  return (now ?? DateTime.now().millisecondsSinceEpoch) - at < 3600000 ? line : null;
}

/// 點開的是哪一顆（給之後的小框：那一顆畫成打開的樣子）。
enum StatusPart { folder, branch, pool, more, actions, devices, plugins, overview, machine, context, team, queue }

/// 右邊「更多」（⋯）那一顆要的資料（StatusMore.tsx）：手機上專案動作、插件、開發伺服器與連著的裝置收在這裡。
class StatusMoreInfo {
  const StatusMoreInfo({
    this.ports = const [],
    this.hidden,
    this.actions = false,
    this.devices = 0,
    this.plugins,
    this.files = false,
    this.directory = false,
  });

  final bool files;
  final bool directory;

  /// 正在聽的開發伺服器連接埠（DevStatus 的 ports）。
  final List<int> ports;

  /// 預覽收起來了（頁面還在原處）：那個連接埠。
  final int? hidden;

  /// 有「项目动作」（終端會話沒有）。
  final bool actions;

  /// 連著這個會話的裝置有幾台（SessionDevices.tsx 的 deviceSummary：會話串流的 devices 裡不同 `device` 的個數）。
  final int devices;

  /// 插件（usePluginSummary）：沒有插件功能時是 null；`loaded` 是清單讀到了，`active` 是啟用中的個數。
  final ({bool loaded, int active})? plugins;

  /// 有開發伺服器在跑（按鈕右上角一個品牌色小點）。
  bool get serving => ports.isNotEmpty || hidden != null;

  /// 什麼都沒有時不畫這一顆。
  bool get visible => serving || devices > 0 || plugins != null || actions || files || directory;

  /// 按鈕的名稱（`更多状态：…` 後面那一段）。
  List<String> get parts => [
    if (directory) '更改工作目录',
    if (files) '文件',
    if (hidden != null) '预览已收起（:$hidden）' else if (serving) '开发服务器 ${ports.map((port) => ':$port').join('、')}',
    if (actions) '项目动作',
    if (devices > 0) '$devices 台设备',
    if (plugins?.loaded == true) '${plugins!.active} 个插件启用中',
  ];
}

/// 「整体状况」那一顆要的資料（StatusOverview.tsx 的 props，加上它從頁面拿的會話清單與今天的花費）。
class OverviewInfo {
  const OverviewInfo({
    this.parts = const RingParts(),
    this.main,
    this.reset,
    this.working = 0,
    this.waiting = 0,
    this.costUsd,
  });

  /// 有自己額度的 CLI 的會話（SessionOptions.tsx 的 part === 'status'）：額度是整個帳號共用的，這個會話自己回報的
  /// （statusLine、Codex 的紀錄）只補伺服器（事件連線的 `quota`，`windows`）沒有記著的時間窗，會話剛開、很久
  /// 沒動也照樣顯示。`model` 是輸入卡上寫的模型（statusLine 有模型 ID 時用 ID）；`sessions` 是整個工作區的會話
  /// （數幾個在工作、在等你）；`costUsd` 是今天的花費（GET /usage?days=1 的 totals.today.costUsd，還沒讀到是 null）。
  factory OverviewInfo.session({
    required String agent,
    required List<Pace> windows,
    Json? line,
    CliStatus? status,
    String? model,
    List<Session> sessions = const [],
    double? costUsd,
    List<Limit> extraLimits = const [],
    int? now,
  }) {
    final at = now ?? DateTime.now().millisecondsSinceEpoch;
    final fresh = freshStatusLine(line, at);
    final limits = sessionQuotaLimits(
      agent: agent,
      windows: windows,
      freshLine: fresh,
      status: status,
      extraLimits: extraLimits,
      now: at,
    );
    final info = fresh?['model'];
    final id = info is Map ? info['id'] : null;
    final ring = statusRing(limits, id is String ? id : model);
    final counts = workCounts(sessions);
    final resetsAt = ring.main?.resetsAt;
    return OverviewInfo(
      parts: ring,
      main: ring.main,
      reset: resetsAt != null && resetsAt != 0 ? resetText(resetsAt, at) : null,
      working: counts.working,
      waiting: counts.waiting.length,
      costUsd: costUsd,
    );
  }

  /// 沒有自己額度的會話（終端、加進來的 CLI；SessionView.tsx 的 `<StatusOverview />`）：畫所有 CLI 裡用得最多的
  /// 短、長兩個時間窗（statusOverview.ts 的 quotaRing）。
  factory OverviewInfo.shared({required List<Pace> windows, List<Session> sessions = const [], double? costUsd}) {
    final shared = quotaRing(windows);
    final counts = workCounts(sessions);
    return OverviewInfo(
      parts: RingParts(short: shared.short, week: shared.long),
      working: counts.working,
      waiting: counts.waiting.length,
      costUsd: costUsd,
    );
  }

  /// 鈕上畫的額度圈（外圈本週、內圈 5 小時、外圈逆時針那一段是這個模型自己的本週）。
  final RingParts parts;

  /// 用得最多的那一段（statusRing 的 main）：只有一行數字時照它決定整顆鈕換不換提醒色。
  final Limit? main;

  /// 那一段什麼時候重置（「2 小时 10 分后重置」，寫在名稱裡第一圈後面）。
  final String? reset;

  /// 幾個會話在工作。
  final int working;

  /// 幾個會話在等你（按鈕右上角一個琥珀點）。
  final int waiting;

  /// 今天的花費（美元）。
  final double? costUsd;

  /// 鈕上畫的那幾段，照滑過時寫的順序：短的、本週、模型自己的。
  List<Limit> get shown => [?parts.short, ?parts.week, ?parts.model];

  /// 沒有額度、沒有會話在工作或等你、也還沒讀到今天的花費時不畫這一顆。
  bool get visible => shown.isNotEmpty || working > 0 || waiting > 0 || costUsd != null;

  /// 按鈕的名稱（`整体状况：…，点击查看详情` 中間那一段）。
  String get summary => statusSummary(
    working: working,
    waiting: waiting,
    arcs: shown,
    reset: reset,
    cost: costUsd == null ? null : formatUsd(costUsd!),
  );
}

/// 輸入卡下面的狀態列：左邊是分支（不是 git 倉庫時是資料夾）與改動，右邊是「更多」、整体状况、本机與上下文圈，
/// 各自成組；左邊固定在最左邊，右邊靠右。擠的時候先照 [foldOrder] 把右邊次要的收起（本机、設備、插件收進「更多」，團隊的
/// 任務與驗證隱藏），讓分支至少留 8 個等寬字，避免分支名被右側狀態項目擠掉；都收了還放不下才縮分支名稱。
/// 收了哪些經 [onFold] 告訴頁面，頁面把它們放進「更多」的小框。
/// `away`（輸入在另一台、還沒按「切换到这台」）：分支、資料夾、改動與上下文保持唯讀查看；會寫入執行端的操作（项目动作、插件）
/// 維持變灰鎖定；「更多」、額度與本机照常可點。
class StatusRow extends StatelessWidget {
  const StatusRow({
    super.key,
    this.git,
    this.projectName,
    this.projectPath,
    this.more,
    this.overview,
    this.machine,
    this.machineLabel = '本机',
    this.contextDetail,
    this.away = false,
    this.open,
    this.onFolder,
    this.onBranch,
    this.branchMenu,
    this.pool,
    this.onChanges,
    this.onMore,
    this.onOverview,
    this.onMachine,
    this.onContext,
    this.wrap,
    this.size,
    this.direct = false,
    this.modifiers = (ctrl: false, alt: false),
    this.onLeaveDirect,
    this.actions = false,
    this.onActions,
    this.dev,
    this.devices,
    this.onDevices,
    this.plugins,
    this.onPlugins,
    this.compare,
    this.onCompare,
    this.team,
    this.onFold,
    this.queue,
    this.onQueue,
  });

  /// 看終端時排隊中／⚡ 待插入／待送團隊訊息的提示：右邊最前面一顆小膠囊（[label] 如「排队 N 条」「团队通知 N 条」「团队任务 N 条」），
  /// 有發送失敗的用危險紅、全是待插入用品牌色閃電；點了浮出每一則（pages/session/terminal_queue.dart）。不排隊或看對話時是 null。
  final ({String label, bool failed, bool steerOnly})? queue;
  final VoidCallback? onQueue;

  /// 團隊模式的統籌會話：右邊最前面的團隊項目（pages/team/team_live.dart）：`live` 是活躍人數（點了打開
  /// 「团队现场」），`extra` 是任務與驗證（擠的時候隱藏，右側欄「团队」看得到），`pending` 是琥珀色的「N 待处理」（不收）。
  /// 輸入在另一台時照樣能點（團隊的發送接口與檢查器不需要輸入權）。
  final ({Widget live, Widget? extra, Widget? pending})? team;

  /// 擠的時候收起了哪些（[foldOrder] 的前幾個，沒收時是空的）；排版之後才知道，變了才叫。
  final ValueChanged<Set<StatusPart>>? onFold;

  /// 放不下時收起的順序：本机（資源）→ 設備 → 插件收進「更多」，接著隱藏團隊的任務與驗證。「整体状况」、上下文圈、
  /// 團隊的活躍人數與待處理、「更多」不收；都收了還放不下才縮分支名稱。
  static const foldOrder = [StatusPart.machine, StatusPart.devices, StatusPart.plugins, StatusPart.team];

  /// 左邊分支膠囊旁的共享副本同步狀態膠囊（僅當會話工作目錄屬於共享副本時傳入，普通會話為 null）。
  final Widget? pool;

  /// 電腦版：改動後面的「▷ 动作」（ActionsChip.tsx；終端會話沒有）。手機收在「更多」裡。
  final bool actions;
  final VoidCallback? onActions;

  /// 電腦版：「▷ 动作」後面的開發伺服器（`.status-dev`，dev_ports.dart 的 DevPortChip：`:5173`、「返回预览」）；手機收在
  /// 「更多」裡。
  final Widget? dev;

  /// 電腦版：右邊的設備鈕（SessionDevices.tsx）：幾台、名稱（「1 台设备连接此会话，…」）；沒有連著的裝置時是 null。
  final ({int machines, String summary})? devices;
  final VoidCallback? onDevices;

  /// 電腦版：設備鈕右邊的插件按鈕（PluginsMenu.tsx；`active` 是啟用中的個數，清單讀到之前只有圖示）；沒有插件功能時是
  /// null。手機收在「更多」裡。輸入在另一台時變灰、點不到（啟用、停用會影響正在用的那台）。
  final ({bool loaded, int active})? plugins;
  final VoidCallback? onPlugins;

  /// 同時做的幾個方案之一（會話的 compare）：分支後面一顆「方案 A」，點了 [onCompare] 打開比较方案。
  final Compare? compare;
  final VoidCallback? onCompare;

  /// 終端的大小（列×行）：看終端畫面時才寫（取正在看終端畫面的裝置中最寬的那台）。
  final ({int cols, int rows})? size;

  /// 直接鍵入中：最左邊一顆按下的「直接键入」，黏著 Ctrl、Alt 時後面寫出來；點了返回輸入框。
  final bool direct;
  final ({bool ctrl, bool alt}) modifiers;
  final VoidCallback? onLeaveDirect;

  /// 工作目錄的 git 狀態（GET /sessions/{id}/git、事件連線的 `git`）；不知道時是 null，這時分支與資料夾都不畫：只有
  /// 讀到了而且 `repo` 是 false（確定不是倉庫）才畫資料夾。頁面在重新讀取的空檔照 [GitFeed.known] 沿用上一次的。
  final GitStatus? git;

  /// 專案名稱；沒有時取 [projectPath] 的最後一段（在 worktree 裡工作的會話給 worktree 的目錄）。
  final String? projectName;
  final String? projectPath;

  /// 「更多」那一顆；null 或什麼都沒有時不畫。
  final StatusMoreInfo? more;

  /// 「整体状况」那一顆；null 時不畫。
  final OverviewInfo? overview;

  /// 那台機器的 CPU 與記憶體（GET /system/resources，網頁端每 10 秒問一次）；還沒量到時不畫「本机」。
  final MachineSummary? machine;

  /// 「本机」；其他伺服器的會話寫那台的名稱（沒有名稱時「服务器」）。
  final String machineLabel;

  /// 上下文用了多少（`contextDetail(freshStatusLine(line), status, line)`：statusLine 一小時內的優先，過期的只沿用
  /// 同一個模型的視窗大小）；null 時不畫上下文圈。
  final ContextDetail? contextDetail;
  final bool away;
  final StatusPart? open;

  /// 資料夾、分支：點了打開資料夾的小框、分支選單。
  final VoidCallback? onFolder;
  final VoidCallback? onBranch;

  /// 桌面分支按鈕的浮層需要控制這顆按鈕的點按與展開狀態。
  final Widget Function(Widget Function(bool open, VoidCallback toggle) anchor)? branchMenu;

  /// 改動：點了直接進右側欄的「改动」。
  final VoidCallback? onChanges;
  final VoidCallback? onMore;
  final VoidCallback? onOverview;
  final VoidCallback? onMachine;
  final VoidCallback? onContext;

  /// 把按鈕包起來（點了從它上方冒出小框，見 ui/status_popover.dart）；沒給的照原樣。
  final Widget Function(StatusPart part, Widget button)? wrap;

  Widget _wrap(StatusPart part, Widget button) => wrap?.call(part, button) ?? button;

  @override
  Widget build(BuildContext context) => _FoldScope(onFold: onFold, builder: _build);

  Widget _build(BuildContext context, _FoldState fold) {
    final folded = fold.folded;
    final git = this.git;
    final named = projectName ?? '';
    final name = named.isNotEmpty ? named : (projectPath == null || projectPath!.isEmpty ? '' : basename(projectPath!));
    final repo = git != null && git.repo;
    final head = git?.head;
    final label = git?.branch ?? (head != null && head.isNotEmpty ? shortHash(head) : '');
    final sum = repo ? totals(git.files) : (added: 0, removed: 0);
    final size = this.size;
    final px = cssPx(context);
    // 倉庫裡左下角固定是分支（資料夾名稱已經寫在頂欄）；確定不是倉庫時才放資料夾，還不知道（git 是 null）時兩個都不畫
    // （以前 git 狀態還沒回來就畫資料夾，切回會話時分支閃成資料夾）。
    final chip = git != null && !repo && name.isNotEmpty
        ? _wrap(StatusPart.folder, _FolderChip(name: name, open: open == StatusPart.folder, onTap: onFolder))
        : repo && label.isNotEmpty
        ? branchMenu?.call((open, toggle) => _BranchChip(git: git, label: label, open: open, onTap: toggle)) ??
              _wrap(
                StatusPart.branch,
                _BranchChip(git: git, label: label, open: open == StatusPart.branch, onTap: onBranch),
              )
        : null;
    final lead = <Widget>[
      if (direct) _DirectButton(modifiers: modifiers, onTap: onLeaveDirect),
      ?chip,
      if (pool case final poolChip?) _wrap(StatusPart.pool, poolChip),
      if (compare case final compare?) PlanChip(compare: compare, onTap: onCompare),
      if (repo && (git.files.isNotEmpty || git.truncated))
        _ChangesButton(
          added: sum.added,
          removed: sum.removed,
          files: git.files.length,
          truncated: git.truncated,
          onTap: onChanges,
        ),
      if (actions)
        _Locked(
          locked: away,
          child: _wrap(StatusPart.actions, _ActionsChip(open: open == StatusPart.actions, onTap: onActions)),
        ),
      ?dev,
      if (size != null)
        Semantics(
          label: '终端尺寸 ${size.cols}×${size.rows}',
          excludeSemantics: true,
          child: Text(
            '${size.cols}×${size.rows}',
            style: TapText.mono(10.6786, height: 16, color: TapTheme.colorsOf(context).mutedFg),
          ),
        ),
    ];
    // 分支那一顆至少留多寬：名稱最多 8 個等寬字（`main`、`team/xx…` 的開頭看得到），加上圖示、小箭頭與左右的空間；名稱
    // 本來就短時照它自己的寬。資料夾同樣照這個寬算。
    final keep = chip == null
        ? 0.0
        : repo
        ? _keepWidth(
            context,
            label,
            px,
            counts: [if (git.ahead > 0) '↑${git.ahead}', if (git.behind > 0) '↓${git.behind}'],
            dot: git.operation != null || git.files.any((file) => file.kind == 'conflicted'),
          )
        : _keepWidth(context, name, px);
    final mobile = UiScale.mobileOf(context);
    return Padding(
      // .session-status 的 margin-top: 2px（跟輸入卡之間就隔這 2；電腦上是 CSS 像素）。
      padding: EdgeInsets.only(top: 2 * px),
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: direct && mobile ? 34.0 : _height),
        child: ClipRect(
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: 2 * px),
            child: LayoutBuilder(
              builder: (context, box) {
                // 桌面寬裕空間下為額度與上下文加上精簡微標籤，不依賴 folded 狀態避免折疊抖動。
                final showLabels = !mobile && box.maxWidth >= 600 * px;
                return _FoldRow(
                  gap: 12 * px,
                  trailGap: 8 * px,
                  keep: keep,
                  probe: fold.probe,
                  onFold: fold.report,
                  children: [
                    // 左邊縮到底還放不下就切掉，不蓋到右邊（手機的 .session-status > .status-group:first-child）。資料夾或
                    // 分支那一顆最窄只留圖示（左右 7 加圖示 13），再擠就切掉後面的。非控制端仍可唯讀查看分支與改動。
                    ClipRect(
                      child: _ShrinkRow(
                        gap: 8 * px,
                        shrink: chip == null ? null : lead.indexOf(chip),
                        minShrink: 27 * px,
                        probe: fold.probe,
                        children: lead,
                      ),
                    ),
                    ..._right(folded, px, showLabels: showLabels),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  /// 右邊那一組。`folded` 只用在「更多」的名稱（收起的那幾個也寫進去）；收不收由 [_FoldRow] 照寬度決定，不看它。
  List<Widget> _right(Set<StatusPart> folded, double px, {bool showLabels = false}) {
    final more = this.more;
    final overview = this.overview;
    final detail = contextDetail;
    final machine = this.machine;
    final lines = machineLines(machine);
    final team = this.team;
    // 「更多」：本來就有東西時一直在；本來沒有時，收起了別的才出現。沒給 [more] 或沒接 [onFold]（收起的放不進「更多」
    // 的小框）的頁面不收。
    final hasMore = more != null && onFold != null;
    // 收起的那幾顆只是不畫，焦點樹裡還在：照收起的集合排除，Tab 不會停在看不見的按鈕上（比排版晚一格）。
    Widget focus(StatusPart part, Widget child) => ExcludeFocus(excluding: folded.contains(part), child: child);
    return [
      if (queue case final queue?)
        _FoldItem(
          child: _wrap(
            StatusPart.queue,
            _QueueChip(
              label: queue.label,
              failed: queue.failed,
              steerOnly: queue.steerOnly,
              open: open == StatusPart.queue,
              onTap: onQueue,
            ),
          ),
        ),
      if (team != null) _FoldItem(child: team.live),
      if (team?.extra case final extra?)
        _FoldItem(part: hasMore ? StatusPart.team : null, gap: 4 * px, child: focus(StatusPart.team, extra)),
      if (team?.pending case final pending?) _FoldItem(gap: 4 * px, child: pending),
      if (more != null)
        _FoldItem(
          more: true,
          always: more.visible,
          child: _wrap(
            StatusPart.more,
            _MoreButton(
              info: more,
              folded: folded,
              machineLabel: machineLabel,
              open: open == StatusPart.more,
              onTap: onMore,
            ),
          ),
        ),
      if (devices case final devices?)
        _FoldItem(
          part: hasMore ? StatusPart.devices : null,
          child: focus(
            StatusPart.devices,
            _wrap(
              StatusPart.devices,
              _DevicesChip(
                machines: devices.machines,
                summary: devices.summary,
                open: open == StatusPart.devices,
                onTap: onDevices,
              ),
            ),
          ),
        ),
      if (plugins case final plugins?)
        _FoldItem(
          part: hasMore ? StatusPart.plugins : null,
          child: focus(
            StatusPart.plugins,
            _Locked(
              locked: away,
              child: _wrap(
                StatusPart.plugins,
                _PluginsChip(
                  loaded: plugins.loaded,
                  active: plugins.active,
                  open: open == StatusPart.plugins,
                  onTap: onPlugins,
                ),
              ),
            ),
          ),
        ),
      if (overview != null && overview.visible)
        _FoldItem(
          child: _wrap(
            StatusPart.overview,
            _OverviewButton(
              info: overview,
              open: open == StatusPart.overview,
              showLabel: showLabels,
              onTap: onOverview,
            ),
          ),
        ),
      if (machine != null && lines != null)
        _FoldItem(
          part: hasMore ? StatusPart.machine : null,
          child: focus(
            StatusPart.machine,
            _wrap(
              StatusPart.machine,
              _MachineButton(
                label: machineLabel,
                summary: summaryText(machine) ?? '',
                lines: lines,
                open: open == StatusPart.machine,
                onTap: onMachine,
              ),
            ),
          ),
        ),
      if (detail != null)
        _FoldItem(
          child: _wrap(
            StatusPart.context,
            _ContextButton(detail: detail, open: open == StatusPart.context, showLabel: showLabels, onTap: onContext),
          ),
        ),
    ];
  }
}

/// 字的樣式：照 CSS 的行高把多出來的空間平分在上下（half-leading），疊成兩行的小字（行高 1）才對得上網頁端。
TextStyle _text(
  Color color, {
  double size = _font,
  double height = _line,
  FontWeight weight = FontWeight.w400,
  bool tabular = true,
}) => TapText.sans(size, height: height, weight: weight, color: color).copyWith(
  leadingDistribution: TextLeadingDistribution.even,
  fontFeatures: tabular ? const [FontFeature.tabularFigures()] : null,
);

/// 輸入在另一台時變灰、點不到（styles.css 的 .status-group.is-locked、.status-pop-anchor.is-locked）：強調色換成
/// 說明灰、淡到 0.32、`inert`（點不到、讀屏也略過）。變灰時 260ms 淡出；切回這台時網頁端沒有過場，直接變回來。
class _Locked extends StatelessWidget {
  const _Locked({required this.locked, required this.child});

  final bool locked;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final grey = c.mutedFg;
    final soft = mix(grey, 0.12, _transparent);
    return AnimatedOpacity(
      duration: locked ? TapMotion.panel : Duration.zero,
      curve: tapEase,
      opacity: locked ? 0.32 : 1,
      child: IgnorePointer(
        ignoring: locked,
        child: ExcludeSemantics(
          excluding: locked,
          // 一直包著 TapTheme（不變灰時照原樣）：樹的形狀不變，裡面的狀態（分支名稱的滑動）不會重來。
          child: TapTheme(
            colors: locked
                ? c.copyWith(
                    brand: grey,
                    brandFill: grey,
                    primary: grey,
                    brandSoft: soft,
                    success: grey,
                    warning: grey,
                    warningSoft: soft,
                    destructive: grey,
                    destructiveFill: grey,
                  )
                : c,
            shadows: theme.shadows,
            dark: theme.dark,
            tones: theme.tones,
            look: theme.look,
            child: child,
          ),
        ),
      ),
    );
  }
}

/// 狀態列上的一顆膠囊鈕：26u 高、左右留 7、圓角 999、字是說明灰（.ws-chip、.status-changes、.option-limit、
/// .option-context、.status-more）。`pressable`：按住時淡灰底（只有 .ws-chip、.status-changes 有 :active）；
/// `open`：點開了小框（aria-expanded、.is-open）：淡灰底、字換成主要字色。`badge` 照整顆鈕的右上角擺（小點）。
/// `padding` 與 `badge` 的位置是 CSS 像素，電腦上在這裡乘 cssPx。
class _Pill extends StatefulWidget {
  const _Pill({
    required this.label,
    required this.onTap,
    required this.color,
    required this.builder,
    this.open = false,
    this.pressable = false,
    this.padding = const EdgeInsets.symmetric(horizontal: 7),
    this.width,
    this.badge,
    this.height = _height,
    this.radius,
  });

  /// 高（多半是整排的高；插件按鈕照字高，是 null）與圓角（沒給是膠囊，--radius-pill）。
  final double? height;
  final double? radius;

  /// 無障礙的名稱（網頁端的 aria-label）。
  final String label;
  final VoidCallback? onTap;

  /// 平常的字色（超標時是提醒色）；打開時換成主要字色。
  final Color color;
  final Widget Function(Color color) builder;
  final bool open;
  final bool pressable;
  final EdgeInsets padding;
  final double? width;
  final ({double top, double right, Widget child})? badge;

  @override
  State<_Pill> createState() => _PillState();
}

class _PillState extends State<_Pill> {
  var _down = false;
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    // 滑鼠移上去：淡灰底、字換主要字色（各鈕的 `:hover`，只給滑鼠：`@media (hover: hover)`）。
    final hover = _hover && widget.onTap != null && !UiScale.touchOf(context);
    final lit = widget.open || hover || (widget.pressable && _down);
    final badge = widget.badge;
    final px = cssPx(context);
    final pill = Container(
      height: widget.height,
      width: widget.width,
      padding: widget.padding * px,
      decoration: BoxDecoration(
        color: lit ? c.muted : null,
        borderRadius: BorderRadius.circular(widget.radius ?? TapSizes.radiusPill),
      ),
      child: widget.builder(widget.open || hover ? c.fg : widget.color),
    );
    return FocusTap(
      onTap: widget.onTap,
      radius: widget.radius ?? TapSizes.radiusPill,
      unit: px,
      onPress: widget.pressable ? (down) => setState(() => _down = down) : null,
      child: Semantics(
        button: true,
        enabled: widget.onTap != null,
        label: widget.label,
        excludeSemantics: true,
        child: MouseRegion(
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: widget.pressable ? (_) => setState(() => _down = true) : null,
            onTapCancel: widget.pressable ? () => setState(() => _down = false) : null,
            onTapUp: widget.pressable ? (_) => setState(() => _down = false) : null,
            onTap: widget.onTap,
            child: badge == null
                ? pill
                : Stack(
                    clipBehavior: Clip.none,
                    children: [
                      pill,
                      Positioned(top: badge.top * px, right: badge.right * px, child: badge.child),
                    ],
                  ),
          ),
        ),
      ),
    );
  }
}

/// 疊成上下兩行的小字（.status-stack）：靠右對齊（個位數的跟兩位數的百分號對齊），兩行之間 1。每一行照網頁端給固定的高
/// （字級 10、行高 1）、字在裡面上下置中：Flutter 把行高取整數，電腦上 10 個 CSS 像素（放大前 9.29）會排成 9，不給高的話
/// 兩行之間、上下都差一點。
class _Stack extends StatelessWidget {
  const _Stack({required this.lines});

  final List<Widget> lines;

  // 直接放在鈕裡時（改動）高度是整顆鈕的：上下置中（justify-content: center）。
  @override
  Widget build(BuildContext context) {
    final px = cssPx(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.end,
      spacing: 1 * px,
      children: [
        for (final line in lines)
          SizedBox(
            height: _stackFont * px,
            child: Align(alignment: Alignment.centerRight, widthFactor: 1, child: line),
          ),
      ],
    );
  }
}

/// 展開的小箭頭（.ws-caret）：淡一點（0.7），右邊多貼近邊緣 2；打開時轉半圈（180ms）。
class _Caret extends StatelessWidget {
  const _Caret({required this.color, required this.open});

  final Color color;
  final bool open;

  @override
  Widget build(BuildContext context) => AnimatedRotation(
    turns: open ? 0.5 : 0,
    duration: TapMotion.normal,
    curve: tapEase,
    child: Opacity(
      opacity: 0.7,
      child: TapIconView(TapIcon.chevronDown, size: 11 * cssPx(context), stroke: 2, color: color),
    ),
  );
}

/// 電腦版的「▷ 动作」（`.ws-chip.is-actions`）：播放圖示、「动作」、小箭頭；點了在旁邊列出這個專案的動作。
class _ActionsChip extends StatelessWidget {
  const _ActionsChip({required this.open, required this.onTap});

  final bool open;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = cssPx(context);
    return _Pill(
      label: '项目动作',
      onTap: onTap,
      color: c.mutedFg,
      open: open,
      pressable: true,
      // 小箭頭往右多出 2（`.ws-caret` 的 margin-right: -2px）。
      padding: const EdgeInsets.only(left: 7, right: 5),
      builder: (color) => Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 4 * px,
        children: [
          TapIconView(TapIcon.play, size: 13 * px, color: color),
          Text('动作', style: _text(color)),
          _Caret(color: color, open: open),
        ],
      ),
    );
  }
}

/// 電腦版的設備鈕（`.session-devices`）：電腦與手機的圖示、幾台；點了列出連著的裝置。
class _DevicesChip extends StatelessWidget {
  const _DevicesChip({required this.machines, required this.summary, required this.open, required this.onTap});

  final int machines;
  final String summary;
  final bool open;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = cssPx(context);
    return _Pill(
      label: '$summary，查看设备',
      onTap: onTap,
      color: c.mutedFg,
      open: open,
      builder: (color) => Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 4 * px,
        children: [
          TapIconView(TapIcon.monitorSmartphone, size: 13 * px, color: color),
          Text('$machines', style: _text(color)),
        ],
      ),
    );
  }
}

/// 看終端時排隊中的訊息（「排队 2 条」，時鐘圖示）：說明灰，有發送失敗的那一則時用危險紅；點了浮出每一則。
class _QueueChip extends StatelessWidget {
  const _QueueChip({
    required this.label,
    required this.failed,
    this.steerOnly = false,
    required this.open,
    required this.onTap,
  });

  final String label;
  final bool failed;
  final bool steerOnly;
  final bool open;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = cssPx(context);
    final detail = failed
        ? '，有发送失败'
        : steerOnly
        ? '，插入当前回合'
        : '';
    final icon = failed
        ? TapIcon.circleAlert
        : steerOnly
        ? TapIcon.zap
        : TapIcon.clock;
    final color = failed
        ? c.destructive
        : steerOnly
        ? c.brand
        : c.mutedFg;
    return _Pill(
      label: '$label$detail，查看',
      onTap: onTap,
      color: color,
      open: open,
      builder: (color) => Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 4 * px,
        children: [
          TapIconView(icon, size: 13 * px, color: color),
          Text(label, style: _text(color)),
        ],
      ),
    );
  }
}

/// 電腦版的插件按鈕（plugins.css 的 `.plugin-chip`）：拼圖圖示、啟用中的個數（清單讀到之前只有圖示）；字 11.5×縮放、
/// 上下 2 左右 6、圓角 --radius-xs × 6/5，照字高（比整排矮）；點開、滑過時淡灰底、主要字色。點了列出裝好的插件。
class _PluginsChip extends StatelessWidget {
  const _PluginsChip({required this.loaded, required this.active, required this.open, required this.onTap});

  final bool loaded;
  final int active;
  final bool open;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = cssPx(context);
    const size = 11.5 * _u;
    // 比整排矮：在那一排裡上下置中（那一排的 Row 是置中對齊）。
    return _Pill(
      label: '插件：$active 个启用中',
      onTap: onTap,
      color: c.mutedFg,
      open: open,
      height: null,
      radius: TapSizes.radiusXs * 6 / 5 * px,
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      builder: (color) => Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 4 * px,
        children: [
          TapIconView(TapIcon.puzzle, size: 13 * px, color: color),
          if (loaded)
            Text(
              '$active',
              style: _text(color, size: size, height: size * 1.5),
            ),
        ],
      ),
    );
  }
}

/// 不是 git 倉庫時的資料夾（.ws-chip.is-folder）：資料夾圖示、名稱（最寬 9rem，放不下加省略號）、小箭頭。
class _FolderChip extends StatelessWidget {
  const _FolderChip({required this.name, required this.open, required this.onTap});

  final String name;
  final bool open;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = cssPx(context);
    return _Pill(
      label: '文件夹：$name',
      onTap: onTap,
      color: c.mutedFg,
      open: open,
      pressable: true,
      padding: const EdgeInsets.only(left: 7, right: 5),
      // 只縮名稱；擠到只剩圖示時小箭頭切掉（`overflow: hidden`），不疊到旁邊。
      builder: (color) => _ShrinkRow(
        gap: 4 * px,
        shrink: 1,
        children: [
          TapIconView(TapIcon.folder, size: 13 * px, color: color),
          ConstrainedBox(
            // 9rem 是固定的 CSS 像素。
            constraints: BoxConstraints(maxWidth: _folderMax * px),
            child: Text(
              name,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: _text(color, tabular: false),
            ),
          ),
          _Caret(color: color, open: open),
        ],
      ),
    );
  }
}

/// 分支（.ws-chip.is-branch）：分支圖示（游離 HEAD 是提交圖示）、名稱（等寬字、放不下時左右滑）、領先與落後數、
/// 合併或變基停在一半（或有衝突）時一個紅點、小箭頭。圖示與字之間手機上 3、電腦 4。
class _BranchChip extends StatelessWidget {
  const _BranchChip({required this.git, required this.label, required this.open, required this.onTap});

  final GitStatus git;
  final String label;
  final bool open;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    // 游離 HEAD：沒有分支名稱、只有提交（網頁端的 `!status.branch && !!status.head`）。
    final detached = (git.branch ?? '').isEmpty && (git.head ?? '').isNotEmpty;
    final conflicts = git.files.where((file) => file.kind == 'conflicted').length;
    final alert = git.operation != null || conflicts > 0;
    final count = _text(c.fg2, weight: FontWeight.w500);
    final px = cssPx(context);
    return _Pill(
      label:
          '${detached ? '游离 HEAD' : '分支'}：$label${git.ahead != 0 ? '，领先 ${git.ahead}' : ''}'
          '${git.behind != 0 ? '，落后 ${git.behind}' : ''}${git.operation != null ? '，有进行中的合并或变基' : ''}',
      onTap: onTap,
      color: c.mutedFg,
      open: open,
      pressable: true,
      padding: const EdgeInsets.only(left: 7, right: 5),
      // 只縮名稱（`.ws-chip > span`；其餘 flex-shrink: 0）；擠到只剩圖示時後面的切掉（`overflow: hidden`），不疊到旁邊。
      builder: (color) => _ShrinkRow(
        // 手機版的 `.ws-chip.is-branch { gap: 3px }`，其餘照 `.ws-chip` 的 4。
        gap: (UiScale.mobileOf(context) ? 3 : 4) * px,
        shrink: 1,
        children: [
          TapIconView(detached ? TapIcon.gitCommitHorizontal : TapIcon.gitBranch, size: 13 * px, color: color),
          _BranchName(
            label: label,
            style: TapText.mono(
              _branchFont,
              height: _branchFont * 1.5,
              color: c.fg2,
            ).copyWith(leadingDistribution: TextLeadingDistribution.even),
          ),
          if (git.ahead > 0) Text('↑${git.ahead}', style: count),
          if (git.behind > 0) Text('↓${git.behind}', style: count),
          if (alert)
            Container(
              width: 6 * px,
              height: 6 * px,
              decoration: BoxDecoration(color: c.destructiveFill, shape: BoxShape.circle),
            ),
          _Caret(color: color, open: open),
        ],
      ),
    );
  }
}

/// 分支名稱：放不下時左右慢慢滑過去再滑回來（兩頭各停一下），看得到完整的名稱；放得下就不動（WorkspaceChips.tsx 的
/// BranchName、git.css 的 ws-marquee）。滑的時候不加省略號（省略號會跟著跑）。系統要求減少動態效果時不滑。被擠得不到
/// 2.5 個字寬時不滑，收成省略號（git.css 的 data-squeezed）。
class _BranchName extends StatefulWidget {
  const _BranchName({required this.label, required this.style});

  final String label;
  final TextStyle style;

  @override
  State<_BranchName> createState() => _BranchNameState();
}

class _BranchNameState extends State<_BranchName> with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(vsync: this);

  /// 現在照著滑的距離與一輪的時間；放得下時是 null。
  ({int shift, double seconds})? _slide;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  /// 這一格最後一次排版要的滑法：同一格裡可能排兩次（狀態列先試排、收起右邊次要的之後再排），只照最後一次，不然中間那次
  /// 會把正在滑的停下、從頭再滑。
  ({int shift, double seconds})? _want;
  var _scheduled = false;

  /// 量完才知道要不要滑：排版之後再換動畫（排版時不能動 AnimationController）。
  void _follow(({int shift, double seconds})? slide) {
    _want = slide;
    if (_scheduled || slide == _slide) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      final slide = _want;
      if (!mounted || slide == _slide) return;
      _slide = slide;
      if (slide == null) {
        _controller.stop();
        _controller.value = 0;
      } else {
        _controller.duration = Duration(milliseconds: (slide.seconds * 1000).round());
        _controller.repeat();
      }
    });
  }

  /// 一輪裡的位置（git.css 的 ws-marquee）：0–15% 停在原處、15–45% 滑過去、45–60% 停、60–90% 滑回來、
  /// 90–100% 停；每一段 ease-in-out。
  static double _offset(double t, int shift) {
    if (t < 0.15) return 0;
    if (t < 0.45) return shift * Curves.easeInOut.transform((t - 0.15) / 0.30);
    if (t < 0.60) return shift.toDouble();
    if (t < 0.90) return shift * (1 - Curves.easeInOut.transform((t - 0.60) / 0.30));
    return 0;
  }

  @override
  Widget build(BuildContext context) {
    final style = DefaultTextStyle.of(context).style.merge(widget.style);
    final scaler = MediaQuery.textScalerOf(context);
    final still = MediaQuery.disableAnimationsOf(context);
    // 最寬：手機版 12rem，電腦版 10rem（git.css 的 `.ws-chip.is-branch > .mono`；rem 是固定的 CSS 像素）。
    final cap = (UiScale.mobileOf(context) ? _branchMax : 160.0) * (UiScale.touchOf(context) ? 1.0 : desktopPx);
    return LayoutBuilder(
      builder: (context, constraints) {
        final painter = TextPainter(
          text: TextSpan(text: widget.label, style: style),
          textDirection: TextDirection.ltr,
          textScaler: scaler,
          maxLines: 1,
        )..layout();
        final full = painter.width;
        painter.dispose();
        final box = math.min(full, math.min(constraints.maxWidth, cap));
        // 被擠得不到 2.5 個字寬（手機上直接鍵入時左邊多一顆「直接键入」）：不滑（滑起來只看得到「ıai」這樣一小段），
        // 收成省略號（網頁端的 data-squeezed）。
        if (squeezed(full - box, box, scaler.scale(style.fontSize ?? _branchFont))) {
          _follow(null);
          return SizedBox(
            width: box,
            child: Text(
              widget.label,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: widget.style,
            ),
          );
        }
        _follow(still ? null : marquee(full - box));
        return SizedBox(
          width: box,
          child: ClipRect(
            child: OverflowBox(
              alignment: Alignment.centerLeft,
              minWidth: 0,
              maxWidth: double.infinity,
              fit: OverflowBoxFit.deferToChild,
              child: AnimatedBuilder(
                animation: _controller,
                builder: (context, child) {
                  final slide = _slide;
                  return Transform.translate(
                    offset: Offset(slide == null ? 0 : _offset(_controller.value, slide.shift), 0),
                    child: child,
                  );
                },
                child: Text(widget.label, maxLines: 1, softWrap: false, style: widget.style),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 改動（.status-changes）：有行數時上下疊放，二進位檔等沒有行數的改動則寫「改动」。
/// 點了直接進「改动」。
class _ChangesButton extends StatelessWidget {
  const _ChangesButton({
    required this.added,
    required this.removed,
    required this.files,
    required this.truncated,
    required this.onTap,
  });

  final int added;
  final int removed;
  final int files;
  final bool truncated;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final changed = added != 0 || removed != 0;
    final px = cssPx(context);
    TextStyle stack(Color color) =>
        _text(color, size: _stackFont * px, height: _stackFont * px, weight: FontWeight.w500);
    return _Pill(
      label: changed ? '改动：新增 $added 行、删除 $removed 行' : '改动：$files${truncated ? '+' : ''} 个文件',
      onTap: onTap,
      color: c.mutedFg,
      pressable: true,
      builder: (color) => changed
          ? _Stack(
              lines: [
                if (added > 0) Text('+${compactCount(added)}', style: stack(c.success)),
                if (removed > 0) Text('−${compactCount(removed)}', style: stack(c.destructive)),
              ],
            )
          : Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 5 * px,
              children: [
                TapIconView(TapIcon.fileDiff, size: 13 * px, color: color),
                Text('$files${truncated ? '+' : ''}', style: _text(color)),
              ],
            ),
    );
  }
}

/// 會話狀態列上的「方案 A」（`.status-plan`）：品牌色的字、Columns3 圖示，按著（滑鼠移上去）淡品牌底；統籌的寫「统筹」，
/// 還在等各方案做完時加「 · 等各方案做完」。
class PlanChip extends StatefulWidget {
  const PlanChip({super.key, required this.compare, required this.onTap});

  final Compare compare;
  final VoidCallback? onTap;

  @override
  State<PlanChip> createState() => _PlanChipState();
}

class _PlanChipState extends State<PlanChip> {
  var _lit = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final compare = widget.compare;
    final brief = compare.brief != null && compare.brief!.isNotEmpty;
    final text = compare.lead ? '统筹${brief ? ' · 等各方案做完' : ''}' : '方案 ${compare.plan}';
    final px = cssPx(context);
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusPill,
      unit: px,
      onPress: (down) => setState(() => _lit = down),
      child: Semantics(
        button: true,
        container: true,
        label: compare.lead ? '统筹 ${compare.plans} 个方案，打开比较' : '方案 ${compare.plan}，共 ${compare.plans} 个方案，打开比较',
        onTap: widget.onTap,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _lit = true),
          onExit: (_) => setState(() => _lit = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (_) => setState(() => _lit = true),
            onTapCancel: () => setState(() => _lit = false),
            onTapUp: (_) => setState(() => _lit = false),
            onTap: widget.onTap,
            child: Container(
              height: _height,
              padding: EdgeInsets.symmetric(horizontal: 7 * px),
              decoration: BoxDecoration(
                color: _lit ? c.brandSoft : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusPill),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 4 * px,
                children: [
                  TapIconView(TapIcon.columns3, size: 13 * px, color: c.brand),
                  Text(text, maxLines: 1, style: _text(c.brand)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 手機上的「更多」（.status-more）：30u 寬的⋯；有開發伺服器在跑時右上角一個品牌色小點。
class _MoreButton extends StatelessWidget {
  const _MoreButton({
    required this.info,
    required this.folded,
    required this.machineLabel,
    required this.open,
    required this.onTap,
  });

  final StatusMoreInfo info;

  /// 擠的時候收進來的（本机／遠端伺服器、設備、插件；團隊的任務與驗證只隱藏，不寫）。
  final Set<StatusPart> folded;
  final String machineLabel;
  final bool open;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = cssPx(context);
    return _Pill(
      label:
          '更多状态：${[...info.parts, if (folded.contains(StatusPart.devices) && info.devices == 0) '设备', if (folded.contains(StatusPart.plugins) && info.plugins == null) '插件', if (folded.contains(StatusPart.machine)) machineLabel].join('，')}',
      onTap: onTap,
      color: c.mutedFg,
      open: open,
      padding: EdgeInsets.zero,
      width: 30 * _u,
      badge: info.serving
          ? (
              top: 3,
              right: 5,
              child: Container(
                width: 6 * px,
                height: 6 * px,
                decoration: BoxDecoration(color: c.brand, shape: BoxShape.circle),
              ),
            )
          : null,
      builder: (color) => Center(
        child: TapIconView(TapIcon.ellipsis, size: 16 * px, color: color),
      ),
    );
  }
}

/// 「整体状况」（.option-limit.status-overview）：額度圈與旁邊疊兩行的數字（上面 5 小時、下面本週，模型自己的
/// 每週額度是品牌色；哪一行用到八成以上哪一行換提醒色）；只有一個時間窗時一行、整顆鈕換色。有會話在等你時右上角
/// 一個琥珀點（外圈一道 2 的底色，跟背景分開）。
class _OverviewButton extends StatelessWidget {
  const _OverviewButton({required this.info, required this.open, this.showLabel = false, required this.onTap});

  final OverviewInfo info;
  final bool open;
  final bool showLabel;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final warn = mix(c.warning, 0.7, c.fg);
    final numbers = stackedQuota(info.parts);
    final main = info.main;
    final high = numbers.length < 2 && main != null && main.usedPercent >= quotaHigh;
    final hasQuota = QuotaRing.drawn(info.parts) || numbers.isNotEmpty;
    final px = cssPx(context);
    return _Pill(
      label: '整体状况：${info.summary}，点击查看详情',
      onTap: onTap,
      color: high ? warn : c.mutedFg,
      open: open,
      badge: info.waiting > 0
          ? (
              top: 1,
              right: 1,
              child: Container(
                width: 7 * px,
                height: 7 * px,
                decoration: BoxDecoration(
                  color: c.warning,
                  shape: BoxShape.circle,
                  boxShadow: [BoxShadow(color: c.sessionBg, spreadRadius: 2 * px)],
                ),
              ),
            )
          : null,
      builder: (color) => Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 4 * px,
        children: [
          if (showLabel && hasQuota)
            Text(
              '额度',
              style: _text(c.mutedFg, size: _stackFont * px, height: _stackFont * px, tabular: false),
            ),
          if (QuotaRing.drawn(info.parts)) QuotaRing(parts: info.parts, color: color),
          if (numbers.length > 1)
            _Stack(
              lines: [
                for (final line in numbers)
                  Text(
                    '${_round(line.limit.usedPercent)}%',
                    style: _text(
                      line.limit.usedPercent >= quotaHigh
                          ? warn
                          : line.model
                          ? c.brand
                          : color,
                      size: _stackFont * px,
                      height: _stackFont * px,
                    ),
                  ),
              ],
            )
          else if (numbers.length == 1)
            Text('${_round(numbers.first.limit.usedPercent)}%', style: _text(color)),
          // 沒有額度可畫（還沒回報、用金鑰）又有會話在等你時要有本體，不然只剩角上那個點
          if (!hasQuota && info.waiting > 0) TapIconView(TapIcon.gauge, size: 14 * px, color: color),
        ],
      ),
    );
  }
}

/// 「本机」（.option-limit.status-machine）：CPU 與記憶體兩條細條，旁邊疊兩行小字（上面 CPU、下面記憶體），用到
/// 85% 以上的那一行換成提醒的顏色。
class _MachineButton extends StatelessWidget {
  const _MachineButton({
    required this.label,
    required this.summary,
    required this.lines,
    required this.open,
    required this.onTap,
  });

  final String label;
  final String summary;
  final List<MachineLine> lines;
  final bool open;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final warn = mix(c.warning, 0.7, c.fg);
    final px = cssPx(context);
    final mobile = UiScale.mobileOf(context);
    return _Pill(
      label: '$label：$summary，点击查看详情',
      onTap: onTap,
      color: c.mutedFg,
      open: open,
      builder: (color) => Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 4 * px,
        children: [
          // 兩條細條（.overview-bars）：3 寬、13 高、間隔 2。
          Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 2 * px,
            children: [
              for (final line in lines)
                _MachineBar(value: line.value, color: line.high ? mix(c.warning, 0.8, c.fg) : color),
            ],
          ),
          // 手機版窄寬度下改為單行清晰閱讀基線（與相鄰「上下文 3%」齊平），避免 9px 上下疊字擠壓。
          if (mobile)
            Text.rich(
              TextSpan(
                children: [
                  for (final (index, line) in lines.indexed) ...[
                    if (index > 0) TextSpan(text: '/', style: _text(color.withValues(alpha: 0.55))),
                    TextSpan(
                      text: index < lines.length - 1 ? line.text.replaceFirst('%', '') : line.text,
                      style: _text(line.high ? warn : color),
                    ),
                  ],
                ],
              ),
              maxLines: 1,
              softWrap: false,
            )
          else
            _Stack(
              lines: [
                for (final line in lines)
                  Text(
                    line.text,
                    style: _text(line.high ? warn : color, size: _stackFont * px, height: _stackFont * px),
                  ),
              ],
            ),
        ],
      ),
    );
  }
}

/// 一條細條：底是字色的兩成二，照用了幾成從下面填上來（至少 4%，看得出這一條在）。
class _MachineBar extends StatelessWidget {
  const _MachineBar({required this.value, required this.color});

  final double value;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final px = cssPx(context);
    final radius = BorderRadius.circular(1.5 * px);
    return SizedBox(
      width: 3 * px,
      height: 13 * px,
      child: ClipRRect(
        borderRadius: radius,
        child: DecoratedBox(
          decoration: BoxDecoration(color: mix(color, 0.22, _transparent)),
          child: Align(
            alignment: Alignment.bottomCenter,
            child: FractionallySizedBox(
              widthFactor: 1,
              heightFactor: math.min(100, math.max(4, value)) / 100,
              child: DecoratedBox(
                decoration: BoxDecoration(color: color, borderRadius: radius),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 上下文（.option-context）：實心圓（用了多少，扇形就塗多大，跟旁邊額度的空心圈分得開）與百分比；八成以上換成
/// 提醒的顏色。
class _ContextButton extends StatelessWidget {
  const _ContextButton({required this.detail, required this.open, this.showLabel = false, required this.onTap});

  final ContextDetail detail;
  final bool open;
  final bool showLabel;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final high = detail.percent >= 80;
    final px = cssPx(context);
    return _Pill(
      label: '上下文已用 ${detail.percent}%，查看详情',
      onTap: onTap,
      color: high ? mix(c.warning, 0.7, c.fg) : c.mutedFg,
      open: open,
      builder: (color) => Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 5 * px,
        children: [
          if (showLabel)
            Text(
              '上下文',
              style: _text(c.mutedFg, size: _stackFont * px, height: _stackFont * px, tabular: false),
            ),
          ContextPie(percent: detail.percent, color: color, high: high),
          Text('${detail.percent}%', style: _text(color)),
        ],
      ),
    );
  }
}

/// 直接鍵入時狀態列最左邊那一顆（`.status-direct`，按下的樣子：淡品牌底、品牌色字）：點了返回輸入框。
class _DirectButton extends StatelessWidget {
  const _DirectButton({required this.modifiers, required this.onTap});

  final ({bool ctrl, bool alt}) modifiers;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final mobile = UiScale.mobileOf(context);
    final style = TapText.sans(11.1429, weight: mobile ? FontWeight.w500 : FontWeight.w400, color: c.brand);
    final armed = [if (modifiers.ctrl) ' · Ctrl', if (modifiers.alt) ' · Alt'].join();
    final px = cssPx(context);
    // 網頁端是 `<button aria-pressed>`：一顆按鈕。Flutter 的語意沒有「按下的按鈕」，加 toggled 會變成開關（網頁版的
    // role="switch"、iOS 讀成開關），所以只標按鈕。
    return FocusTap(
      onTap: onTap,
      radius: TapSizes.radiusPill,
      unit: px,
      child: Semantics(
        container: true,
        button: true,
        label: '返回输入框',
        excludeSemantics: true,
        onTap: onTap,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Container(
            height: mobile ? 34.0 : 26 * 13 / 14,
            padding: EdgeInsets.symmetric(horizontal: 8 * px),
            decoration: BoxDecoration(
              color: c.brandSoft,
              border: mobile ? Border.all(color: c.brand.withValues(alpha: 0.28), width: px) : null,
              borderRadius: BorderRadius.circular(TapSizes.radiusPill),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 4 * px,
              children: [
                TapIconView(TapIcon.keyboard, size: 13 * px, color: c.brand),
                Text.rich(
                  TextSpan(
                    text: mobile ? '返回输入' : '直接键入中',
                    children: [
                      if (armed.isNotEmpty)
                        TextSpan(
                          text: armed,
                          style: TextStyle(fontWeight: tapWeight(FontWeight.w600)),
                        ),
                      if (!mobile) const TextSpan(text: ' · 返回输入框'),
                    ],
                  ),
                  style: style,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 一排（狀態列左邊那一組、資料夾與分支那一顆的裡面）：照順序排、隔 [gap]，上下置中。放不下時只縮 [shrink] 那一個
/// （CSS 裡只有它 flex-shrink: 1），縮到 [minShrink] 為止；再放不下就照排，超出這一排的部分切掉（網頁端的
/// `overflow: hidden`），不像 Row 那樣算溢出（以前 375 寬的手機上直接鍵入時分支那一顆裡面溢出，小箭頭疊到改動數上）。
class _ShrinkRow extends MultiChildRenderObjectWidget {
  const _ShrinkRow({required this.gap, required this.shrink, this.minShrink = 0, this.probe, required super.children});

  final double gap;

  /// 狀態列左邊那一組：排版時把不縮的那幾個加間隔共多寬記在這裡，給 [_FoldRow] 算分支還剩多少。
  final _LeadProbe? probe;

  /// 會縮的那一個在 children 裡的位置；null 時都照自己的寬。
  final int? shrink;
  final double minShrink;

  @override
  _RenderShrinkRow createRenderObject(BuildContext context) => _RenderShrinkRow(gap, shrink, minShrink)..probe = probe;

  @override
  void updateRenderObject(BuildContext context, _RenderShrinkRow renderObject) {
    renderObject
      ..gap = gap
      ..shrink = shrink
      ..minShrink = minShrink
      ..probe = probe;
  }
}

class _ShrinkData extends ContainerBoxParentData<RenderBox> {}

class _RenderShrinkRow extends RenderBox
    with ContainerRenderObjectMixin<RenderBox, _ShrinkData>, RenderBoxContainerDefaultsMixin<RenderBox, _ShrinkData> {
  _RenderShrinkRow(this._gap, this._shrink, this._minShrink);

  double _gap;
  set gap(double value) {
    if (value == _gap) return;
    _gap = value;
    markNeedsLayout();
  }

  int? _shrink;
  set shrink(int? value) {
    if (value == _shrink) return;
    _shrink = value;
    markNeedsLayout();
  }

  double _minShrink;
  set minShrink(double value) {
    if (value == _minShrink) return;
    _minShrink = value;
    markNeedsLayout();
  }

  _LeadProbe? probe;

  /// 排起來比這一排寬（要切掉超出的部分）。
  var _overflows = false;
  final _clip = LayerHandle<ClipRectLayer>();

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _ShrinkData) child.parentData = _ShrinkData();
  }

  @override
  void performLayout() {
    final children = getChildrenAsList();
    final loose = BoxConstraints(maxHeight: constraints.maxHeight);
    // 先照自己的寬排不縮的，剩下的寬給會縮的那一個（至少 minShrink）。
    var others = _gap * math.max(0, children.length - 1);
    for (final (index, child) in children.indexed) {
      if (index == _shrink) continue;
      child.layout(loose, parentUsesSize: true);
      others += child.size.width;
    }
    probe?.others = others;
    final shrink = _shrink;
    if (shrink != null && shrink >= 0 && shrink < children.length) {
      children[shrink].layout(
        loose.copyWith(maxWidth: math.max(_minShrink, constraints.maxWidth - others)),
        parentUsesSize: true,
      );
    }
    var width = 0.0;
    var height = 0.0;
    for (final (index, child) in children.indexed) {
      width += child.size.width + (index > 0 ? _gap : 0);
      height = math.max(height, child.size.height);
    }
    size = constraints.constrain(Size(width, height));
    _overflows = width > size.width + 0.01;
    var x = 0.0;
    for (final child in children) {
      (child.parentData! as _ShrinkData).offset = Offset(x, (size.height - child.size.height) / 2);
      x += child.size.width + _gap;
    }
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (!_overflows) {
      _clip.layer = null;
      defaultPaint(context, offset);
      return;
    }
    _clip.layer = context.pushClipRect(
      needsCompositing,
      offset,
      Offset.zero & size,
      defaultPaint,
      oldLayer: _clip.layer,
    );
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void dispose() {
    _clip.layer = null;
    super.dispose();
  }
}

/// 狀態列左邊那一組量到的：不縮的那幾個（直接鍵入、改動、動作、開發伺服器、終端尺寸）加上間隔共多寬。
class _LeadProbe {
  double others = 0;
}

/// 分支（或資料夾）那一顆至少留多寬：名稱最多 8 個等寬字，加上左右 7／5、圖示 13、小箭頭 11 與其間的間隔（手機 3、
/// 電腦 4）；分支領先、落後的數字（[counts]）與合併停在一半的紅點（[dot]）也在這一顆裡、不會縮，一併算進去。名稱本來就
/// 短時照它自己的寬（例如 `main`）。只用來決定要不要收右邊次要的，實際的寬仍由 [_ShrinkRow] 照剩下的空間給。
double _keepWidth(BuildContext context, String name, double px, {List<String> counts = const [], bool dot = false}) {
  if (name.isEmpty) return 0;
  final scaler = MediaQuery.textScalerOf(context);
  double width(String text, TextStyle style) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: TextDirection.ltr,
      textScaler: scaler,
      maxLines: 1,
    )..layout();
    final value = painter.width;
    painter.dispose();
    return value;
  }

  final mono = TapText.mono(_branchFont, height: _branchFont * 1.5);
  final count = _text(const Color(0xff000000), weight: FontWeight.w500);
  final gap = (UiScale.mobileOf(context) ? 3 : 4) * px;
  final parts = [
    math.min(width(name, mono), width('00000000', mono)),
    for (final text in counts) width(text, count),
    if (dot) 6 * px,
  ];
  // 圖示、名稱、數字、紅點、小箭頭依序排，每兩個之間一段間隔。
  return parts.fold<double>(0, (sum, part) => sum + part) + (7 + 5 + 13 + 11) * px + gap * (parts.length + 1);
}

/// 記住 [_FoldRow] 收起了哪些：排版之後才知道，下一格重畫「更多」的名稱並告訴頁面（頁面把它們放進「更多」的小框）。
class _FoldScope extends StatefulWidget {
  const _FoldScope({required this.onFold, required this.builder});

  final ValueChanged<Set<StatusPart>>? onFold;
  final Widget Function(BuildContext context, _FoldState fold) builder;

  @override
  State<_FoldScope> createState() => _FoldScopeState();
}

/// 給 [StatusRow] 畫的時候用：目前收起的、量左邊那一組用的（跟著這一格，不每次重建：左邊沒重排時沿用上次量的）、排版後回報。
typedef _FoldState = ({Set<StatusPart> folded, _LeadProbe probe, ValueChanged<Set<StatusPart>> report});

class _FoldScopeState extends State<_FoldScope> {
  var _folded = const <StatusPart>{};
  final _probe = _LeadProbe();

  /// 這一格還沒回報過：第一次一定告訴頁面（即使是空的）。StatusRow 換了外層（例如離開直接鍵入時拿掉 PullUp）會整個
  /// 重建，頁面還記著上一格收起的，不先告訴它就會在「更多」裡多列一次已經回到原位的本机、設備、插件。
  var _first = true;

  void _report(Set<StatusPart> folded) {
    if (!mounted) return;
    final first = _first;
    _first = false;
    if (setEquals(folded, _folded)) {
      if (first) widget.onFold?.call(folded);
      return;
    }
    setState(() => _folded = folded);
    widget.onFold?.call(folded);
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, (folded: _folded, probe: _probe, report: _report));
}

/// 狀態列右邊的一個項目：[part] 不是 null 的擠的時候可以收（照 [StatusRow.foldOrder]）；[more] 是「更多」那一顆，[always]
/// 是它本來就有東西（沒有時只在收了別的之後才出現）。
class _FoldItem extends ParentDataWidget<_FoldData> {
  const _FoldItem({this.part, this.more = false, this.always = false, this.gap, required super.child});

  final StatusPart? part;
  final bool more;
  final bool always;

  /// 跟前一個之間的間隔；null 時照 [_FoldRow.trailGap]（團隊的幾段之間是 4，跟原本同一排時一樣）。
  final double? gap;

  @override
  void applyParentData(RenderObject renderObject) {
    final data = renderObject.parentData! as _FoldData;
    if (data.part == part && data.more == more && data.always == always && data.gap == gap) return;
    data
      ..part = part
      ..more = more
      ..always = always
      ..gap = gap;
    renderObject.parent?.markNeedsLayout();
  }

  @override
  Type get debugTypicalAncestorWidgetClass => _FoldRow;
}

class _FoldData extends ContainerBoxParentData<RenderBox> {
  StatusPart? part;
  bool more = false;
  bool always = false;
  double? gap;

  /// 這一次排版收起了（不畫、點不到、讀屏略過）。
  bool hidden = false;
}

/// 整排狀態列：第一個是左邊那一組（照剩下的寬給，像 Flexible），其餘是右邊的項目（照自己的寬、靠右）。左邊的分支放不下
/// [keep] 寬時，照 [StatusRow.foldOrder] 一個一個收起右邊次要的，直到放得下或沒有可收的；收了東西時「更多」一定在。收起了
/// 哪些在排版之後經 [onFold] 告訴 [_FoldScope]。
class _FoldRow extends MultiChildRenderObjectWidget {
  const _FoldRow({
    required this.gap,
    required this.trailGap,
    required this.keep,
    required this.probe,
    required this.onFold,
    required super.children,
  });

  /// 左右兩組之間至少隔多少（`.session-status` 的 gap 12）。
  final double gap;

  /// 右邊項目之間的間隔（8）。
  final double trailGap;
  final double keep;
  final _LeadProbe probe;
  final ValueChanged<Set<StatusPart>> onFold;

  @override
  _RenderFoldRow createRenderObject(BuildContext context) => _RenderFoldRow(gap, trailGap, keep, probe, onFold);

  @override
  void updateRenderObject(BuildContext context, _RenderFoldRow renderObject) {
    renderObject
      ..gap = gap
      ..trailGap = trailGap
      ..keep = keep
      ..probe = probe
      ..onFold = onFold;
  }
}

class _RenderFoldRow extends RenderBox
    with ContainerRenderObjectMixin<RenderBox, _FoldData>, RenderBoxContainerDefaultsMixin<RenderBox, _FoldData> {
  _RenderFoldRow(this._gap, this._trailGap, this._keep, this.probe, this.onFold);

  double _gap;
  set gap(double value) {
    if (value == _gap) return;
    _gap = value;
    markNeedsLayout();
  }

  double _trailGap;
  set trailGap(double value) {
    if (value == _trailGap) return;
    _trailGap = value;
    markNeedsLayout();
  }

  double _keep;
  set keep(double value) {
    if (value == _keep) return;
    _keep = value;
    markNeedsLayout();
  }

  _LeadProbe probe;
  ValueChanged<Set<StatusPart>> onFold;

  /// 已收起的項目放回去前要多出的寬：跟右邊項目之間的間隔一樣（8 個 CSS 像素）。
  double get _hysteresis => _trailGap;

  /// 上一次告訴 [onFold] 的（沒變就不再叫）；null 是還沒告訴過，第一次排版一定告訴。
  Set<StatusPart>? _reported;

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _FoldData) child.parentData = _FoldData();
  }

  static _FoldData _data(RenderBox child) => child.parentData! as _FoldData;

  @override
  void performLayout() {
    final children = getChildrenAsList();
    final loose = BoxConstraints(maxHeight: constraints.maxHeight);
    final width = constraints.hasBoundedWidth ? constraints.maxWidth : double.infinity;
    if (children.isEmpty) {
      size = constraints.constrain(Size.zero);
      return;
    }
    final lead = children.first;
    final trail = children.skip(1).toList();
    for (final child in trail) {
      child.layout(loose, parentUsesSize: true);
    }
    final folded = <StatusPart>{};
    final hasMore = trail.any((child) => _data(child).more);
    // 沒有寬的（團隊那一段剛好沒東西）當成不在，不多佔一個間隔。
    bool shown(RenderBox child) {
      final data = _data(child);
      if (child.size.width <= 0) return false;
      if (data.more) return data.always || folded.isNotEmpty;
      return data.part == null || !folded.contains(data.part);
    }

    double gapBefore(RenderBox child) => _data(child).gap ?? _trailGap;

    double trailWidth() {
      var sum = 0.0;
      var first = true;
      for (final child in trail.where(shown)) {
        sum += child.size.width + (first ? 0 : gapBefore(child));
        first = false;
      }
      return sum;
    }

    double room() {
      final right = trailWidth();
      return width - right - (right > 0 ? _gap : 0);
    }

    // 先照全部都在排一次左邊，量出不縮的那幾個多寬；分支留不到 [keep] 時再照順序收。
    lead.layout(loose.copyWith(maxWidth: math.max(0, room())), parentUsesSize: true);
    if (hasMore && _keep > 0 && width.isFinite) {
      final need = probe.others + _keep;
      for (final part in StatusRow.foldOrder) {
        // 上一次已經收起的，要多出 [_hysteresis] 才放回去：本机的百分比位數一變按鈕就變寬一點，卡在邊界時不會反覆收起
        // 又出現。
        final slack = (_reported?.contains(part) ?? false) ? _hysteresis : 0;
        if (room() >= need + slack - 0.01) break;
        // 只收畫得出來的（手機上團隊的任務與驗證那一段本來就沒有寬）。
        if (trail.any((child) => _data(child).part == part && child.size.width > 0)) folded.add(part);
      }
      if (folded.isNotEmpty) lead.layout(loose.copyWith(maxWidth: math.max(0, room())), parentUsesSize: true);
    }
    var height = lead.size.height;
    var changed = false;
    for (final child in trail) {
      final hidden = !shown(child);
      if (_data(child).hidden != hidden) changed = true;
      _data(child).hidden = hidden;
      if (!hidden) height = math.max(height, child.size.height);
    }
    // 收起或放回去：讀屏樹也要跟著換（只排版不會重建，原本看得到的按鈕會留在讀屏裡）。
    if (changed) markNeedsSemanticsUpdate();
    final right = trailWidth();
    final natural = lead.size.width + (right > 0 ? _gap + right : 0);
    size = constraints.constrain(Size(width.isFinite ? width : natural, height));
    _data(lead).offset = Offset(0, (size.height - lead.size.height) / 2);
    var x = size.width - right;
    var first = true;
    for (final child in trail) {
      final data = _data(child);
      if (data.hidden) {
        data.offset = Offset(size.width, 0);
        continue;
      }
      if (!first) x += gapBefore(child);
      first = false;
      data.offset = Offset(x, (size.height - child.size.height) / 2);
      x += child.size.width;
    }
    final reported = _reported;
    if (reported == null || !setEquals(folded, reported)) {
      _reported = folded;
      final report = onFold;
      SchedulerBinding.instance.addPostFrameCallback((_) => report(folded));
    }
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    var child = firstChild;
    while (child != null) {
      final data = _data(child);
      if (!data.hidden) context.paintChild(child, data.offset + offset);
      child = data.nextSibling;
    }
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    var child = lastChild;
    while (child != null) {
      final data = _data(child);
      if (!data.hidden) {
        final hit = result.addWithPaintOffset(
          offset: data.offset,
          position: position,
          hitTest: (result, transformed) => child!.hitTest(result, position: transformed),
        );
        if (hit) return true;
      }
      child = data.previousSibling;
    }
    return false;
  }

  @override
  void visitChildrenForSemantics(RenderObjectVisitor visitor) {
    visitChildren((child) {
      if (!_data(child as RenderBox).hidden) visitor(child);
    });
  }
}
