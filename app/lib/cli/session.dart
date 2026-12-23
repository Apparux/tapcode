// 會話裡的設定：輸入卡上的審批模式、模型、思考強度與速度怎麼列、怎麼換。對應 web/src/cli/types.ts 的 CliSession、
// SessionDriver、SessionNow、ModelMenu、EffortMenu 與 web/src/SessionOptions.tsx 的 OptionOverride。
// 列什麼、選了怎麼換照各 CLI（claude_session.dart、codex_session.dart）：照常送出 CLI 的原生命令或按鍵，或在背景
// 替你走一次它自己的選單，不改任何設定檔。
import '../api/models.dart' show AgentModels;
import '../logic/cli_menu.dart';
import '../logic/option_slider.dart' show OptionItem;
import '../logic/transcript.dart' show CliStatus;

/// 剛在選項列改過、紀錄還沒寫到的設定：Claude Code 切模式不會馬上寫紀錄，Codex 要到下一輪才寫。先照改的結果
/// 顯示，紀錄更新後以紀錄為準。
class OptionOverride {
  const OptionOverride({this.mode, this.modeText, this.model, this.effort, this.fast});

  /// 審批模式（Claude Code 的 default、acceptEdits…，Codex 的權限模式）。
  final String? mode;

  /// 選單上選的名稱（對不上審批模式時照它顯示）。
  final String? modeText;
  final String? model;
  final String? effort;

  /// 剛切過快速模式（Codex 要到下一輪才寫進紀錄）。
  final bool? fast;

  /// 疊上一份（有寫的蓋過）。`clearModeText` 是認得的模式時拿掉選單上的名稱（網頁端的 `modeText: undefined`）。
  OptionOverride merge(OptionOverride patch, {bool clearModeText = false}) => OptionOverride(
    mode: patch.mode ?? mode,
    modeText: clearModeText ? patch.modeText : (patch.modeText ?? modeText),
    model: patch.model ?? model,
    effort: patch.effort ?? effort,
    fast: patch.fast ?? fast,
  );

  bool get isEmpty => mode == null && modeText == null && model == null && effort == null && fast == null;
}

/// 恢復時要帶回去的設定：這段對話最後的模型、審批模式與思考強度（沒記到的就不帶）。對應 web/src/sessionActions.ts 的
/// LastSettings。
class LastSettings {
  const LastSettings({this.model, this.mode, this.effort});

  final String? model;
  final String? mode;
  final String? effort;

  @override
  bool operator ==(Object other) =>
      other is LastSettings && other.model == model && other.mode == mode && other.effort == effort;

  @override
  int get hashCode => Object.hash(model, mode, effort);

  @override
  String toString() => 'LastSettings(model: $model, mode: $mode, effort: $effort)';
}

/// 換設定時 CLI 的適配器叫 Tap-Code 做的事。
abstract class SessionDriver {
  /// 送出一個斜杠命令，跟從輸入卡送出一樣。
  void run(String command);

  /// 只送出命令、不切換畫面；傳回有沒有送出去。
  Future<bool> send(String command);

  /// 在背景替你走一次 CLI 自己的選單：照 `pick` 一層一層選，走不下去時選單停在那一層讓你選。`sessionOnly` 是 CLI
  /// 選單上「只用于这个会话」那一項要不要選。
  void drive(String command, MenuItem? Function(CliMenu menu) pick, bool sessionOnly);

  /// 原生選單支援搜尋時，先輸入搜尋字串再按目前畫面上的項目；不靠清單總長猜方向鍵次數。
  void filterMenu(String command, String query, MenuItem? Function(CliMenu menu) pick) => drive(command, pick, false);

  /// 打開 CLI 自己的選單，在選單裡列出。
  void menu(String command);

  /// 送按鍵到終端。
  Future<void> keys(String data);

  /// 終端這一刻的畫面。
  List<String> screen();

  /// 「只用于这个会话」：這台裝置記著的選擇（網頁端的 sessionOnlyChoice）。
  bool get sessionOnly;

  /// 記下剛改的設定：紀錄寫到之前選項列先照它顯示（網頁端的 `override`；Dart 裡這個名稱會蓋掉 `@override`）。
  void remember(OptionOverride patch, {bool clearModeText = false});

  /// 要你處理的提示（讀不到、沒換成）：留在輸入卡上方，關掉才收起。
  void notice(String text);

  /// 做完了的回報（「已开启快速模式」）：幾秒後自己收起。
  void flash(String text);

  /// 改完了：輸出算是停下來了。
  void settle();

  /// 換模型、強度並重新連接這個會話（照啟動參數帶給 CLI，接著同一段對話）：只作用於這個會話，CLI 的共用設定
  /// 與其他會話不變。這一輪還沒做完時排定，做完再換。
  Future<void> reconnectWith({String? model, String? effort});
}

/// 選項列這一刻的設定（照紀錄、statusLine 與剛改的）。
class SessionNow {
  const SessionNow({
    required this.list,
    required this.model,
    required this.name,
    required this.override,
    this.status,
    this.effort,
    this.fast = false,
    this.listFailed = false,
    this.reconnectModel = false,
    this.serverLoading = false,
    this.serverError,
    this.retryServer,
  });

  /// CLI 自己的模型清單（後端問它的，跟它的 /model 選單同一份）；還在讀、讀不到時是 null。
  final AgentModels? list;

  /// 問過了、確定讀不到模型清單（未登入、CLI 出錯）；還在讀時是 false。
  final bool listFailed;

  /// 後端的重新連接可以帶模型、強度（`/info` 的 `capabilities.reconnectModel`）：換模型只作用於這個會話。
  final bool reconnectModel;

  /// 伺服器資訊（`/info`）還在讀：[reconnectModel] 還不知道，不能當成舊的後端。
  final bool serverLoading;

  /// 讀伺服器資訊失敗的原因；[reconnectModel] 一樣不知道。
  final String? serverError;

  /// 再讀一次伺服器資訊。
  final void Function()? retryServer;

  /// 顯示的模型（「Opus 5.5 · 1M」）與它的名稱（「Opus 5.5」）。
  final String model;
  final String name;
  final CliStatus? status;
  final OptionOverride override;
  final String? effort;
  final bool fast;
}

/// 快速模式的開關（這個模型支援時才有）。
class FastToggle {
  const FastToggle({required this.checked, required this.title, required this.change});

  final bool checked;
  final String title;
  final void Function(bool on) change;
}

/// 模型的選單。
class ModelMenu {
  const ModelMenu({
    required this.title,
    required this.options,
    required this.select,
    this.fallback,
    this.terminal = false,
    this.value,
    this.fast,
    this.sessionOnly = false,
    this.other,
    this.otherLabel = '其他模型…',
    this.note,
    this.retry,
  });

  /// 讀不到模型清單時沒有選單：按鈕直接打開 CLI 自己的這個選單。
  final String? fallback;

  /// 只有原生互動面板可用時直接交給終端，不啟用尚未核對的選單解析。
  final bool terminal;
  final String title;
  final List<OptionItem> options;

  /// 打勾的那一項。
  final String? value;
  final FastToggle? fast;

  /// 底部加「只用于这个会话」開關（CLI 的選單可以只改這個會話）。
  final bool sessionOnly;

  /// 最後一列打開 CLI 自己的模型選單（「其他模型…」）。
  final String? other;

  /// [other] 那一列寫的字。
  final String otherLabel;

  /// 選單底部的說明（「正在读取模型列表…」、打開 CLI 自己的選單會有什麼影響）。
  final String? note;

  /// 有時最後一列是「重试」（例如讀不到伺服器資訊）。
  final void Function()? retry;
  final void Function(String value) select;
}

/// 強度的滑桿。
class EffortMenu {
  const EffortMenu({required this.options, required this.select, this.reset, this.sessionOnly = false});

  final List<OptionItem> options;

  /// 滑桿上「默认」的值；沒有時不能回到默认。
  final String? reset;
  final bool sessionOnly;
  final void Function(String value) select;
}

abstract class CliSession {
  const CliSession();

  /// 未核對互動式選單時，膠囊直接開啟 CLI 的終端面板。
  String? get modeCommand => null;
  String? get effortCommand => null;

  /// 紀錄裡讀不到思考強度時，仍在輸入卡上放一個「默认」的強度選單（讀不到時不知道支不支援的 CLI 不放）。
  bool get effortWhenUnknown => false;

  /// 審批模式的選單：能切的模式（照啟動參數與現在的模式）、要不要精簡成一項一行。
  ({List<OptionItem> options, bool compact}) modes(List<String> args, String? current);

  /// 切到這個審批模式。
  Future<void> setMode(SessionDriver driver, String mode);
  ModelMenu models(SessionDriver driver, SessionNow now);
  EffortMenu efforts(SessionDriver driver, SessionNow now);

  /// 在選單裡走完 CLI 的選單之後：記下新的設定，傳回提示「已切换：…」要列的名稱；沒寫的照選單上的名稱列出。
  ({OptionOverride? override, bool clearModeText, List<String> picked})? menuDone(
    String command,
    List<MenuStep> path,
  ) => null;

  /// 選單的中文（標題、選項）。
  MenuText? get menuText => null;

  /// 各 CLI 讀取自己的原生選單，控制器共用按鍵與確認流程。
  CliMenu? readMenu(List<String> lines) => parseMenu(lines);

  /// 某些 CLI 開啟互動面板仍回報 idle，對話頁須另讀原生畫面確認正在等待選擇。
  bool get monitorMenu => false;

  /// 原生紀錄沒有寫入、僅出現在終端中的明確錯誤，保留於對話頁提示。
  String? terminalNotice(List<String> lines) => null;

  /// 恢復、分叉、派工時帶回去的設定：這段對話最後用的模型、審批模式與強度。[line] 是 CLI 交給 statusLine 的資料
  /// （有的 CLI 才有），[status] 是紀錄寫的。
  LastSettings lastSettings({required OptionOverride override, Map<String, dynamic>? line, CliStatus? status});
}
