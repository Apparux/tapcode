// 一種接好的 CLI 的適配器：框架只照這裡問，不比對 CLI 的 ID。對應 web/src/cli/types.ts 的 Cli。
// 目前有會話欄用得到的（名稱、通用標題、圖示、吉祥物）、會話裡的設定（session.dart）、新会话頁開始時的設定與配置
// 能設的（options.dart）與命令（斜杠命令、「+」的常用命令、選單命令）；終端畫面、設定頁之後照網頁端一樣放進來。
import 'dart:ui' show Color;

import '../api/models.dart' show ApprovalQuestion;
import '../logic/composer.dart' show SlashCommand;
import '../state/cli_menu_controller.dart' show QuestionAnswer;
import '../ui/icons.dart' show TapIcon;
import 'options.dart';
import 'session.dart';

/// CLI 的圖示（單色或漸層路徑、官方圖片素材）。路徑格式對應 web/src/cli/types.ts 的 mark。
class CliMark {
  const CliMark({required this.viewBox, required this.path, this.fill, this.evenOdd = false, this.gradient})
    : asset = null;

  /// 官方點陣素材保留原始漸層，不以單色路徑近似。
  const CliMark.image(this.asset) : viewBox = '', path = '', fill = null, evenOdd = false, gradient = null;

  final String? asset;

  final String viewBox;
  final String path;
  final String? fill;
  final bool evenOdd;

  /// 由上而下的漸層：起點、終點與各個停點（位置、顏色）。
  final ({List<double> from, List<double> to, List<(double, String)> stops})? gradient;
}

/// 「+」裡的常用命令：名稱短一點，命令本身照 CLI 的寫法放在右邊。對應 web/src/cli/types.ts 的 QuickCommand。
class QuickCommand {
  const QuickCommand({required this.command, required this.label, required this.icon});

  final String command;
  final String label;
  final TapIcon icon;
}

/// 打開選單的命令從輸入卡上哪個選項彈出。
enum MenuChip { model, mode }

/// 打開一般選擇選單的命令：在面板裡列出、由 Tap-Code 替你選。對應 web/src/cli/types.ts 的 `menus` 一項。
class CliMenuCommand {
  const CliMenuCommand({required this.command, this.chip});

  final String command;
  final MenuChip? chip;
}

/// 回到某一輪之前選了的動作是哪一種結果（web/src/cli/types.ts 的 RewindOutcome）：恢復代碼、恢復對話、兩者、從這裡總結、
/// 總結到這裡、算了。
enum RewindOutcome { code, conversation, both, summarizeFrom, summarizeTo, cancel }

/// 每一輪「⋯」的「回到这一轮之前」（CLI 的訊息清單，Claude Code 的 /rewind）。對應 web/src/cli/types.ts 的 CliRewind。
class CliRewind {
  const CliRewind({required this.command, required this.cursor, required this.outcome, required this.note});

  /// 打開訊息清單的命令。
  final String command;

  /// 清單裡游標所在的那一列；沒有清單時傳回 null。
  final ({int row, String text})? Function(List<String> screen) cursor;

  /// 選了的動作（動作選單上的英文名稱）是哪一種結果；不認得的是 null。
  final RewindOutcome? Function(String label) outcome;

  /// 動作選單底下的說明（恢復代碼不包括哪些）。
  final String note;
}

/// 按鈕與說明的補充（對應 web/src/cli/types.ts 的 `notes`）。目前搬了額度的；交叉審查、回顧卡、提醒的用到時再搬。
class CliNotes {
  const CliNotes({this.limits, this.bell, this.review, this.contextLimit});

  /// 額度小框「i」說明的最後一句（Claude Code：「Opus、Fable 的单独额度用完时才显示。」）。
  final String? limits;

  /// 設定的「通知」→「让 CLI 发出提醒」裡怎麼讓這個 CLI 響鈴或發通知（「`…`」括起來的是程式碼）。
  final String? bell;

  /// 「交叉审查」那一頁上說這個 CLI 審查時能做什麼、不能做什麼（「Codex 用只读沙盒，不会停下来问你」）。
  final String? review;

  /// 會話「上下文」浮層中「当前会话上下文上限」分段按鈕下方的說明。
  final String? contextLimit;
}

class CliAdapter {
  const CliAdapter({
    required this.id,
    required this.name,
    this.short,
    required this.titles,
    required this.mark,
    required this.mascot,
    this.mascotName = '',
    this.mainPetScale = 1,
    this.note,
    this.modeLabels = const {},
    this.modeShort = const {},
    this.session,
    this.options,
    this.profile,
    this.pixelAccent,
    this.commands = const [],
    this.quick = const [],
    this.menus = const [],
    this.context,
    this.notes = const CliNotes(),
    this.limitResets = false,
    this.fileRef = _plainPath,
    this.continueArgs = const [],
    this.resumeArgs = _noArgs,
    this.resumeHint = '',
    required this.recoveryArgs,
    this.freshArgs = _sameArgs,
    this.forkArgs = _forkSame,
    this.isResumeArg = _noResumeArg,
    this.supportsFork = true,
    this.asideArgs = _sameArgs,
    this.reviewArgs = const [],
    this.automationModes = const [],
    this.displayHook = false,
    this.releaseToTerminal = false,
    this.screenApprovals = false,
    this.turnTasks = false,
    this.stopAfterDeny = false,
    this.hooksTrust,
    this.questions,
    this.settingsDoc = 'settings',
    this.settingsFiles = const [],
    this.hooksNote = '',
    this.shadowsEnv,
    this.reportsSpeed = false,
    this.rewind,
    this.inputText = _noInput,
    this.compacting,
    this.limitNotice,
  });

  /// 每一輪「⋯」的「回到这一轮之前」（CLI 的 /rewind）；沒有的 CLI 不提供。
  final CliRewind? rewind;

  /// 終端畫面上它輸入框裡的字（回到某一輪之前，CLI 把原本的提問放回它的輸入框時讀）；畫面上不是輸入框時傳回 null。
  final String? Function(List<String> screen) inputText;

  /// 只讀取 CLI 當前畫面的壓縮狀態，不把終端內容轉成對話紀錄。
  final bool Function(List<String> screen)? compacting;

  /// 讀取 CLI 當前終端畫面尾部的限額錯誤提示（CLI 觸發限額但未寫入逐字稿時的對話模式兜底提示）。
  final String? Function(List<String> screen)? limitNotice;

  /// 紀錄只在快速模式時寫速度（Claude Code）：沒寫就是 Standard，「详情」照樣寫速度。其他 CLI 的紀錄寫了速度（Codex 的
  /// service_tier）才寫。
  final bool reportsSpeed;

  /// 會話記的 CLI ID（`claude`、`codex`）。
  final String id;

  /// 給人看的名稱。
  final String name;

  /// 簡稱（網頁端適配器的 `short`：「Claude」「Codex」），寫在「Claude 正在工作，git 操作可能和它冲突」這類短句裡。
  final String? short;

  /// 它沒有對話主題時設的通用終端標題（「✳ Claude Code」），不當成會話的標題（見 logic/title.dart）。
  final List<String> titles;
  final CliMark mark;

  /// 吉祥物（輸入卡上走來走去的像素圖、會話欄的圖示）：`crab`、`codex`。
  final String mascot;

  /// 吉祥物的名稱（設定的「外观」→「像素小图」的說明：「Claude Code 是像素小螃蟹」）。
  final String mascotName;

  /// 主代理寵物的尺寸補償；官方圖的留白較多時放大，子代理沿用共用尺寸。
  final double mainPetScale;

  /// 選 CLI 時的一句說明（新會話頁的 CLI 選單）。
  final String? note;

  /// 審批模式的名稱（照 CLI 自己的英文，使用者覺得比翻譯直覺）與輸入卡上放不下時的簡稱；不在表裡的照原樣。
  /// 對應網頁端適配器的 `session.modeLabel(mode, short)`。
  final Map<String, String> modeLabels;
  final Map<String, String> modeShort;

  /// 會話裡的設定（審批模式、模型、強度、速度）怎麼列、怎麼換；沒有的 CLI（終端）不畫這些選單。
  final CliSession? session;

  /// 新会话頁開始時的審批模式、模型、強度、速度怎麼列、怎麼寫成啟動參數（網頁端適配器的 `options`）；沒有的 CLI
  /// 不畫這些選單。
  final CliOptions? options;

  /// 設定 → Agent 的配置能設的模型、強度、審批模式（網頁端適配器的 `profile`）：新会话頁「配置」選單的摘要照它寫。
  final CliProfile? profile;

  /// 強度的像素滑桿照 CLI 上色（不隨主題變，網頁端 styles.css 的 --pixel-accent、--pixel-accent-strong）：
  /// 方塊與確認鍵的顏色。
  final (Color, Color)? pixelAccent;

  /// 上傳的檔案怎麼放進訊息（網頁端的 fileRef）：Claude Code 用 @路徑直接帶進對話，其他的放路徑讓它自己去讀。
  final String Function(String path) fileRef;

  /// 內建的斜杠命令（輸入提示與命令面板）；`source` 由 logic/composer.dart 的 slashCommands 補上。
  final List<SlashCommand> commands;

  /// 「+」裡的常用命令（CLI 沒有的不列）。
  final List<QuickCommand> quick;

  /// 打開一般選擇選單的命令：在面板裡列出、由 Tap-Code 替你選；`chip` 是從輸入卡上哪個選項彈出。
  final List<CliMenuCommand> menus;

  /// 到終端看上下文明細的命令與按鈕上的字。
  final ({String command, String label})? context;

  /// 按鈕與說明的補充。
  final CliNotes notes;

  /// 額度的小框裡能查詢、使用帳號的用量重置（後端問 CLI 自己，見 server/src/resets.rs）。
  final bool limitResets;

  /// 「继续最近的对话」：由 CLI 自己接續該項目最近一次對話的參數（Claude Code 的 `--continue`）。
  final List<String> continueArgs;

  /// 恢復某段歷史對話的參數（Claude Code 的 `--resume <id>`）。
  final List<String> Function(String id) resumeArgs;

  /// 歷史對話清單上的說明（「claude --resume」）。
  final String resumeHint;

  /// 結束後的恢復（`args` 是原本啟動時帶的，`conversation` 是對上的 CLI 對話）：原本的參數照樣帶上，模型、審批模式、
  /// 強度換成這段對話最後用的；有對上的對話就精確恢復那一段，沒有就接最近的。
  final List<String> Function(List<String> args, String? conversation, LastSettings last) recoveryArgs;

  /// 派給新會話：照恢復的參數，但開一段新的對話（不接著原本的）。
  final List<String> Function(List<String> recovery) freshArgs;

  /// 分叉：照恢復的參數，從那段對話另開一段（另寫一份新的紀錄）。
  final List<String> Function(List<String> recovery, String conversation) forkArgs;

  /// 有已核對的啟動參數可在背景建立獨立分叉；只有互動式 /fork 時不提供分叉與順便問。
  final bool supportsFork;

  /// CLI 自己的恢復旗標；避免將尚未產生主題的恢復會話誤當成空白會話刪除。
  final bool Function(String arg) isResumeArg;

  /// 順便問：從分叉的參數拿掉權限相關的，改成唯讀。
  final List<String> Function(List<String> fork) asideArgs;

  /// 交叉審查、順便問的唯讀參數。
  final List<String> reviewArgs;

  /// 定時任務的審批模式（值、名稱、說明；第一個是預設）：沒人在旁邊，預設讓安全的操作自動執行，停下來等批准的在
  /// 收件箱裡看得到。對應網頁端適配器的 `automationModes`。
  final List<({String value, String label, String note})> automationModes;

  /// 提問前的說明由 MessageDisplay hook 交來（沒掛上時提問卡上提醒重新連接）。對應網頁端適配器的 `displayHook`。
  final bool displayHook;

  /// 審批改到終端裡處理時，先讓 hook 放手（Codex 等 hook 回了才在終端問）。
  final bool releaseToTerminal;

  /// 權限確認與提問可以由執行內核讀終端畫面、建審批卡並代按（agy）。那台執行內核宣告支援時
  /// （[screenApprovalsOwned]），頁面不再自己把這類面板接手成可以按的卡片，只提示到終端裡選。
  final bool screenApprovals;

  /// 任務清單只在一輪裡有效（agy 的 update_steps：每一輪重列整份，它自己的清單也只在一輪工作中顯示）：那一輪收尾、
  /// 或你送出下一則提問而清單沒再動過時，沒走完的任務也不再列在輸入卡上方（CLI 忘了最後把每一步標成完成時，不會一直
  /// 掛著）。Claude Code 的 TaskCreate 清單會跨輪留著，不設。
  final bool turnTasks;

  /// 拒絕的 hook 決定停不下這一輪（Codex 收到拒絕會接著做）：沒寫理由的拒絕交回之後，由 Tap-Code 按中斷鍵，跟其他 CLI
  /// 一樣停下來等你。
  final bool stopAfterDeny;

  /// 啟動時問要不要信任新的 hook（Codex）：等你的卡片上的說明（`prompt`）與按鈕底下的小字（`rule`）。對應網頁端適配器的
  /// `settings.hooksTrust`。
  final ({String prompt, String rule})? hooksTrust;

  /// 提問由 Tap-Code 在終端裡替你選的（Codex）：卡片上的答案（題目照順序）換成每一題在終端裡要選的。不回答是停下這一輪
  /// （按中斷鍵），不必換。對應網頁端適配器的 `questions.answers`。
  final List<QuestionAnswer> Function(List<ApprovalQuestion> questions, Map<String, Object> answers)? questions;

  /// 它自己的設定檔（設定檔清單裡的 ID）：Claude Code 的 settings.json 是 settings、Codex 的 config.toml 是 config。對應
  /// 網頁端適配器的 `settings.doc`。
  final String settingsDoc;

  /// 設定 → Agent 的「设置」底下另外列的設定檔（ID 與名稱），設定檔原文排在最後。對應 `settings.files`。
  final List<(String, String)> settingsFiles;

  /// Tap-Code 的 hook 頁的說明：怎麼掛上、會不會寫進它的設定檔。對應 `settings.hooksNote`。
  final String hooksNote;

  /// CLI 自己的設定檔會蓋過配置帶的同名環境變數（Claude Code 的 settings.json env）：那個檔的名稱。對應網頁端適配器的
  /// `profile.shadowsEnv`。
  final String? shadowsEnv;

  String modeLabel(String mode, {bool short = false}) => (short ? modeShort[mode] : null) ?? modeLabels[mode] ?? mode;
}

bool _noResumeArg(String arg) => false;

String _plainPath(String path) => path;

String? _noInput(List<String> screen) => null;

List<String> _noArgs(String id) => const [];

List<String> _sameArgs(List<String> args) => args;

List<String> _forkSame(List<String> recovery, String conversation) => recovery;
