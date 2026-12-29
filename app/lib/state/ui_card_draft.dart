// AI 輸出互動式卡片與會話輸入框的草稿連動狀態：
// - 只填入輸入框並聚焦，絕不自動送出；
// - 主包僅保留這份極薄的控制器與純文字過濾函式，不引用 `plugins/ui_cards/`，確保網頁版插件可獨立延遲分塊載入；
// - 剛點過某顆按鈕且使用者尚未手動改過該段文字時，再點另一顆按鈕直接替換該段；
// - 使用者自己已寫了字或手動改過後，一律換行附加在末尾，絕不覆蓋手寫草稿；
// - 使用者修改對應文字或送出清空輸入框後，自動清除按鈕與卡片的「已選」標記；
// - 沒有會話輸入框的地方（檔案預覽、匯出、複製為圖片、等待回答卡內）不掛載此 Scope，卡片不顯示互動按鈕。
import 'package:flutter/widgets.dart';

/// 單顆按鈕填入草稿的最大字元數。
const int maxUiCardDraftChars = 2000;

/// 驗證按鈕欲填入輸入框的文字是否安全合法：
/// - 必須為非空字串，且長度不超過 [maxUiCardDraftChars]；
/// - 去除前導空白後不得以 `/`、`!`、`#` 開頭（防止觸發斜線命令或 shell 快捷前綴）。
/// 通過時傳回原始字串，不通過時傳回 null（對應按鈕不顯示）。
String? validateUiCardDraftText(Object? raw) {
  if (raw is! String) return null;
  if (raw.trim().isEmpty || raw.length > maxUiCardDraftChars) return null;
  final trimmedLeft = raw.trimLeft();
  if (trimmedLeft.startsWith('/') || trimmedLeft.startsWith('!') || trimmedLeft.startsWith('#')) {
    return null;
  }
  return raw;
}

/// 草稿寫入計算結果。
class UiCardDraftInsertResult {
  const UiCardDraftInsertResult({required this.nextText, required this.trackedPrefix, required this.trackedInserted});

  final String nextText;
  final String trackedPrefix;
  final String trackedInserted;
}

/// 計算點擊卡片按鈕後的輸入框草稿內容：
/// - 若目前輸入框為空，直接填入 [insertText]；
/// - 若目前輸入框恰好等於「上一次點按鈕時的既有前綴 + 上一次按鈕填入的文字」（使用者未曾手動增刪），
///   則直接將上一次按鈕填入的那一段替換為新的 [insertText]；
/// - 其他所有情況（使用者自己寫了字，或手動修改過剛才填入的文字）一律在末尾換行附加，絕不覆蓋使用者草稿。
UiCardDraftInsertResult applyUiCardDraftInsert({
  required String currentDraft,
  required String insertText,
  String? trackedPrefix,
  String? trackedInserted,
}) {
  if (currentDraft.isEmpty) {
    return UiCardDraftInsertResult(nextText: insertText, trackedPrefix: '', trackedInserted: insertText);
  }
  if (trackedPrefix != null &&
      trackedInserted != null &&
      trackedInserted.isNotEmpty &&
      currentDraft == '$trackedPrefix$trackedInserted') {
    return UiCardDraftInsertResult(
      nextText: '$trackedPrefix$insertText',
      trackedPrefix: trackedPrefix,
      trackedInserted: insertText,
    );
  }
  final separator = currentDraft.endsWith('\n') ? '' : '\n';
  final prefix = '$currentDraft$separator';
  return UiCardDraftInsertResult(nextText: '$prefix$insertText', trackedPrefix: prefix, trackedInserted: insertText);
}

class UiCardDraftController extends ChangeNotifier {
  UiCardDraftController({required this.textController, this.onFocus}) {
    textController.addListener(_onDraftChanged);
  }

  final TextEditingController textController;
  final VoidCallback? onFocus;

  String? _trackedPrefix;
  String? _trackedInserted;
  String? _pickedButtonKey;
  String? _pickedCardKey;
  bool _applying = false;

  String? get pickedButtonKey => _pickedButtonKey;
  String? get pickedCardKey => _pickedCardKey;

  bool isButtonPicked(String buttonKey) => _pickedButtonKey != null && _pickedButtonKey == buttonKey;
  bool isCardPicked(String cardKey) => _pickedCardKey != null && _pickedCardKey == cardKey;

  /// 將安全文字填入輸入框並聚焦（只走草稿邏輯，不送出）。
  void insert({required String text, required String buttonKey, String? cardKey}) {
    final safe = validateUiCardDraftText(text);
    if (safe == null) return;
    final res = applyUiCardDraftInsert(
      currentDraft: textController.text,
      insertText: safe,
      trackedPrefix: _trackedPrefix,
      trackedInserted: _trackedInserted,
    );
    _applying = true;
    try {
      _trackedPrefix = res.trackedPrefix;
      _trackedInserted = res.trackedInserted;
      _pickedButtonKey = buttonKey;
      _pickedCardKey = cardKey;
      textController.value = TextEditingValue(
        text: res.nextText,
        selection: TextSelection.collapsed(offset: res.nextText.length),
      );
    } finally {
      _applying = false;
    }
    onFocus?.call();
    notifyListeners();
  }

  void _onDraftChanged() {
    if (_applying) return;
    if (_pickedButtonKey == null && _trackedInserted == null) return;
    final expected = (_trackedPrefix != null && _trackedInserted != null) ? '$_trackedPrefix$_trackedInserted' : null;
    if (expected == null || textController.text != expected) {
      _trackedPrefix = null;
      _trackedInserted = null;
      _pickedButtonKey = null;
      _pickedCardKey = null;
      notifyListeners();
    }
  }

  @override
  void dispose() {
    textController.removeListener(_onDraftChanged);
    super.dispose();
  }
}

/// 在對話回覆流內提供給互動式卡片讀取的輸入框草稿作用域。
class UiCardDraftScope extends InheritedWidget {
  const UiCardDraftScope({super.key, required this.controller, this.canInput = true, required super.child});

  /// 明確遮斷上層的輸入框草稿作用域（例如系統提問／審批等待卡內的 Markdown，不可渲染出互動式卡片按鈕）。
  const UiCardDraftScope.none({super.key, required super.child}) : controller = null, canInput = false;

  final UiCardDraftController? controller;
  final bool canInput;

  static UiCardDraftScope? maybeOf(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<UiCardDraftScope>();
    if (scope == null || scope.controller == null) return null;
    return scope;
  }

  @override
  bool updateShouldNotify(UiCardDraftScope oldWidget) =>
      oldWidget.controller != controller || oldWidget.canInput != canInput;
}
