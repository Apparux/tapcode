// 輸入卡的繁體轉換（語言轉換插件的 Dart 版）：送出鍵左邊的「转为繁体」與選項箭頭、輸入框下方的同步預覽、轉換後浮在輸入卡
// 右上方的提示（「已转为繁体 · 撤销」），與發送前自動轉換。對應 plugins/default/lang-convert/src/ZhTwComposer.tsx 與 zhtw.css；
// 數字照網頁端量的（app/tool/spec/measure.mjs 的 zhtw 情境，手機 402×874；`MENU=1` 選項、`CHOOSE=1` 寫法清單）。
// 送給 CLI 的小欄位（提問的「其他」、拒绝并说明，[ComposerContext.field]）也有：按鈕在輸入框右邊、預覽在下面。
// - 「转为繁体」：有選取時只轉選取的文字，否則轉整則草稿；反引號裡的程式碼不轉。轉完的提示帶「撤销」，按一次整筆還原。
// - 旁邊的箭頭（Claude Code、Codex 才有）打開選項：「发送前自动转为繁体」（只影響這個會話，一開始照設定裡這種 CLI 的
//   預設，見 sync.dart）、同步預覽、日常／正式寫法（後兩項存在伺服器上，手機與電腦共用）。
// - 同步預覽：新安裝預設關閉，既有未存過設定的部署維持開啟；開啟時一直在：草稿空著時說會顯示什麼、轉換還在載入時說一聲，有字就顯示轉換後的樣子（跟按
//   「转为繁体」、發送前自動轉換逐字相同），不用轉時註明「无需转换」，斜杠命令照原文。可以換寫法的詞畫點狀底線，點了在
//   那個詞上方列出寫法：選的只套用在這則草稿；同一個詞第二次選同一種非預設的寫法時，提議加進個人詞庫；也可以直接
//   「以后都这样转」或「从个人词库移除」。
// - 引擎與字典很大，只在需要時載入：輸入框拿到焦點、或草稿有漢字時，稍等一下再載入（load.dart）。
// - 輸入法組字中不轉換（會打斷注音、拼音的選字）。所有按鈕、選項都不搶輸入框的焦點（鍵盤不收起）。
// 設定頁在 settings_page.dart（設定 → 插件 → 语言转换）。
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show BoxHeightStyle;

import 'package:flutter/foundation.dart' show listEquals, mapEquals, setEquals;
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../pages/session/inspector_parts.dart' show InspIconButton;
import '../../state/plugins.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/float_portal.dart';
import '../../ui/form.dart' show TapSwitch, hitOf;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/press_fill.dart';
import '../../ui/ui_scale.dart';
import '../composer_addons.dart';
import 'engine.dart';
import 'load.dart';
import 'settings.dart' show encodePreview, resolvePreviewSetting, withZhPersonal, withZhPick, withZhRaw;
import 'sync.dart';
import 'text.dart';

/// 轉換後的提示：[whileDraft] 給了時只在草稿還是這個樣子時有效（「撤销」），草稿一變就收起。
typedef _Note = ({String text, bool error, (String, VoidCallback)? action, String? whileDraft});

/// 手機的介面縮放（網頁端的 `--u`）。
const _u = 13 / 14;

class LangConvertAddon extends ComposerAddon {
  LangConvertAddon(this.host, {ZhTwLoader? loader}) : _loader = loader ?? ZhTwLoader.shared {
    host.controller.addListener(_changed);
    host.focusNode.addListener(_focused);
    _loader.addListener(notifyListeners);
    zhSessionOverrides.addListener(notifyListeners);
    final api = host.api;
    if (api != null) {
      // 伺服器上的設定變了（設定頁保存、其他裝置改的、插件停用）：重讀。清單尚未載入或已停用時先不顯示按鈕，待讀完再更新。
      _store = pluginStoreOf(api)..addListener(_storeChanged);
      _revision = _store!.revision;
      _hadStoreList = _store!.list != null;
      if (_store!.active('lang-convert') != true) {
        settings = const ZhTwSettings(enabled: false);
      }
      _readSettings(api);
    }
    _engaged = host.focusNode.hasFocus;
    _draft = host.controller.text;
    _want();
  }

  final ComposerContext host;
  final ZhTwLoader _loader;

  /// 插件的設定（伺服器上的；還沒讀到時照預設）。
  ZhTwSettings settings = const ZhTwSettings();

  var _disposed = false;

  /// 那台的插件清單：伺服器上的插件或插件設定變了（[PluginStore.revision]）時重讀設定。
  PluginStore? _store;
  var _revision = 0;
  var _hadStoreList = false;

  /// 正在讀伺服器上的設定：剛建好插件立刻送出或修改設定時，先等它讀完再以完整設定為基準處理。
  Future<void>? _readingSettings;
  ZhTwStyle? _editedStyle;
  bool? _editedPreview;
  Map<String, String>? _editedPersonal;

  void _onRetryTick() {
    final api = host.api;
    if (!_disposed && api != null) _readSettings(api);
  }

  Future<void> _readSettings(Api api, {bool force = false}) {
    final reading = zhTwSettingsOf(api, force: force).then((value) {
      if (_disposed) return;
      settings = ZhTwSettings(
        enabled: value.enabled,
        taiwan: value.taiwan,
        style: _editedStyle ?? value.style,
        preview: _editedPreview ?? value.preview,
        convertOnSend: value.convertOnSend,
        personal: _editedPersonal ?? value.personal,
      );
      _editedStyle = null;
      _editedPreview = null;
      _editedPersonal = null;
      if (zhTwNeedsListRetry(api)) {
        // 清單暫時讀不到時交由該 Api 共用的指數退避計時器（2、4、8… 秒，上限 60 秒）重試，讀到後自動停止。
        zhTwWatchListRetry(api, _onRetryTick);
      } else {
        zhTwUnwatchListRetry(api, _onRetryTick);
      }
      _want();
      notifyListeners();
    });
    _readingSettings = reading;
    reading.whenComplete(() {
      if (identical(_readingSettings, reading)) _readingSettings = null;
    });
    return reading;
  }

  void _storeChanged() {
    final store = _store;
    if (store == null) return;
    final listArrived = !_hadStoreList && store.list != null;
    _hadStoreList = store.list != null;
    if (store.revision == _revision && !listArrived) return;
    _revision = store.revision;
    zhTwResetListRetry(store.api);
    _readSettings(store.api, force: true);
  }

  /// 輸入框拿到過焦點：開始需要轉換（趁閒置載入引擎）。
  var _engaged = false;
  Timer? _loadTimer;

  /// 「转为繁体」等著引擎載入。
  var _busy = false;
  _Note? _note;
  Timer? _noteTimer;
  late String _draft;

  /// 這則草稿點選過的寫法（原文 → 寫法）：預覽、轉換與傳送都用它。
  final Map<String, String> _choices = {};

  /// 送出時在清空輸入框前快照的 [_choices]：確保立即清空不影響本次轉換，失敗放回原文時也能還原。
  Map<String, String>? _pendingChoices;

  /// 沒有會話 ID（新會話的首頁）時在這裡切換的「发送前自动转为繁体」：只在這個輸入卡存在期間有效。
  bool? _own;

  String get _agent => host.agent;
  bool get _shell => _agent == 'shell';

  /// 這個會話切換過的「发送前自动转为繁体」；沒切換過是 null（照設定裡的預設）。
  bool? get _override {
    final session = host.sessionId;
    return session == null ? _own : zhSessionOverrides.of(session);
  }

  /// 「发送前自动转为繁体」：在輸入卡切換過照這個會話的，沒有就照設定裡這種 CLI 的預設（終端從不轉）。
  bool get autoConvert => canConvertOnSend(_agent) && (_override ?? settings.convertOnSend[_agent] ?? false);

  /// 同步預覽開著（終端沒有）。
  bool get _previewOpen => settings.active && settings.preview && !_shell;

  void _changed() {
    final text = host.controller.text;
    if (text == _draft) return;
    _draft = text;
    // 草稿清空（送出後）就忘掉這則草稿的選擇；草稿變了，「撤销」就不再適用。
    if (text.isEmpty) _choices.clear();
    final note = _note;
    if (note != null && note.whileDraft != null && note.whileDraft != text) _setNote(null);
    _want();
    notifyListeners();
  }

  void _focused() {
    if (_engaged || !host.focusNode.hasFocus) return;
    _engaged = true;
    _want();
  }

  /// 開著預覽或自動轉換、輸入框拿過焦點或草稿裡有漢字：稍等一下再載入引擎（打第一個字之前多半已經好了；只是打開會話
  /// 看對話、不打字時不載入）。
  void _want() {
    final wanted =
        settings.active &&
        _loader.engine == null &&
        _loader.state != ZhTwState.loading &&
        !_shell &&
        (settings.preview || autoConvert) &&
        (_engaged || hasHan(_draft));
    if (!wanted || _loadTimer != null) return;
    _loadTimer = Timer(const Duration(milliseconds: 200), () {
      _loadTimer = null;
      if (!_disposed) _loader.load().ignore();
    });
  }

  void _setNote(_Note? note) {
    _noteTimer?.cancel();
    _note = note;
    if (note != null) {
      _noteTimer = Timer(Duration(milliseconds: note.action != null ? 6000 : 3000), () {
        if (_note == note) _setNote(null);
      });
    }
    if (!_disposed) notifyListeners();
  }

  /// 換掉草稿；[selection] 給了時放回選取範圍，沒給時游標在最後。
  void _replace(String text, TextRange? selection) {
    host.controller.value = TextEditingValue(
      text: text,
      selection: selection != null
          ? TextSelection(baseOffset: selection.start, extentOffset: selection.end)
          : TextSelection.collapsed(offset: text.length),
    );
  }

  /// 輸入框拿著焦點時的選取範圍。
  TextRange? get _selection {
    final selection = host.controller.selection;
    if (!host.focusNode.hasFocus || !selection.isValid) return null;
    return (start: selection.start, end: selection.end);
  }

  bool get _composing => host.controller.value.composing.isValid;

  /// 「转为繁体」：有選取時只轉選取的文字，否則轉整則草稿。
  Future<void> convertNow() async {
    if (_busy || _composing || !hasHan(host.controller.text)) return;
    var zh = _loader.engine;
    if (zh == null) {
      _busy = true;
      notifyListeners();
      try {
        zh = await _loader.load();
      } catch (_) {
        _setNote((text: '转换器加载失败，请稍后再试', error: true, action: null, whileDraft: null));
        return;
      } finally {
        _busy = false;
        if (!_disposed) notifyListeners();
      }
    }
    if (_disposed) return;
    // 載入期間可能又打了字：以當下的草稿與選取為準。
    final text = host.controller.text;
    final range = _selection;
    final result = convertDraft(text, draftConverter(zh, text, _choices, settings), range);
    if (result.edits.isEmpty) {
      _setNote((text: '没有需要转换的简体字或标点', error: false, action: null, whileDraft: null));
      return;
    }
    _replace(result.text, range == null ? null : mapSelection(result.edits, range));
    _setNote((text: '已转为繁体', error: false, action: ('撤销', () => _replace(text, range)), whileDraft: result.text));
  }

  @override
  void snapshotForSend() {
    _pendingChoices = {..._choices};
  }

  @override
  void finishSend({required bool sent}) {
    final saved = _pendingChoices;
    _pendingChoices = null;
    if (!sent && !_disposed && saved != null && saved.isNotEmpty) {
      _choices.addAll(saved);
      notifyListeners();
    }
  }

  /// 傳送前：開啟自動轉換時先把傳入的待送文字（不管選取）轉好，回傳要送出的文字。轉換器還沒載入就等它載入，
  /// 不重讀已被清空的輸入框，也不把結果寫回輸入框；載入失敗回傳 null，不送出（由輸入卡放回原文）。
  @override
  Future<String?> prepareSend(String text) async {
    final choices = _pendingChoices ?? {..._choices};
    if (_readingSettings case final reading?) {
      await reading;
    } else if (host.api != null && zhTwNeedsListRetry(host.api!)) {
      await _readSettings(host.api!, force: true);
    }
    if (_disposed) return null;
    if (!settings.active || !autoConvert || !hasHan(text) || isSlashCommand(text)) return text;
    var zh = _loader.engine;
    if (zh == null) {
      try {
        zh = await _loader.load();
      } catch (_) {
        _setNote((text: host.field ? '转换器加载失败，请稍后重试' : '转换器加载失败，消息没有发送', error: true, action: null, whileDraft: null));
        return null;
      }
      if (_disposed) return null;
      if (!hasHan(text) || isSlashCommand(text)) return text;
    }
    final result = convertDraft(text, draftConverter(zh, text, choices, settings), null);
    return result.text;
  }

  // ---- 選項與寫法（網頁端 useZhTw 的 setAutoConvert、choose、remember、forget） ----

  /// 「发送前自动转为繁体」：只影響這個會話（同一個會話的輸入卡與小欄位一起變）。
  void setAutoConvert(bool on) {
    final session = host.sessionId;
    if (session != null) {
      zhSessionOverrides.set(session, on);
    } else {
      _own = on;
      notifyListeners();
    }
  }

  Map<String, dynamic> _ensurePreviewKey(Map<String, dynamic>? current, Map<String, dynamic> next) {
    if (next.containsKey('preview')) return next;
    final preview = current != null ? resolvePreviewSetting(current) : settings.preview;
    return {...next, 'preview': encodePreview(preview)};
  }

  /// 存上伺服器（沒有那台的接口時只在這裡生效）；若初始設定尚在讀取中，先等讀取完成再合併補寫，避免誤寫未載入的預設值。
  void _save(Map<String, dynamic> Function(Map<String, dynamic>? current) change) {
    final api = host.api;
    if (api == null) return;
    unawaited(_pushChange(api, change));
  }

  Future<void> _pushChange(Api api, Map<String, dynamic> Function(Map<String, dynamic>? current) change) async {
    if (_readingSettings case final reading?) await reading;
    if (_disposed) return;
    await updateZhTwSettings(api, (current) => _ensurePreviewKey(current, change(current)));
  }

  /// 同步預覽開或關（存在伺服器上，手機與電腦共用）。
  void setPreview(bool on) {
    if (_readingSettings != null) _editedPreview = on;
    settings = settings.copyWith(preview: on);
    _want();
    notifyListeners();
    _save((current) => withZhRaw(current, 'preview', encodePreview(on)));
  }

  /// 日常或正式寫法（存在伺服器上）。
  void setStyle(ZhTwStyle style) {
    if (_readingSettings != null) _editedStyle = style;
    settings = settings.copyWith(style: style);
    notifyListeners();
    _save((current) => withZhRaw(current, 'style', style == ZhTwStyle.formal ? 'formal' : null));
  }

  void _setPersonal(String source, String? text) {
    final personal = {...settings.personal};
    if (text == null) {
      personal.remove(source);
    } else {
      personal[source] = text;
    }
    if (_readingSettings != null) _editedPersonal = personal;
    settings = settings.copyWith(personal: personal);
    notifyListeners();
    _save((current) => withZhPersonal(current, source, text));
  }

  /// 預覽裡選了一種寫法：只套用在這則草稿；第二次選同一種非預設寫法時提議記住。
  void choose(Piece piece, String text) {
    final usual = piece.options?.first;
    if (text == usual) {
      _choices.remove(piece.source);
    } else {
      _choices[piece.source] = text;
    }
    notifyListeners();
    if (text == usual || piece.reason == PieceReason.personal || settings.personal[piece.source] == text) return;
    final api = host.api;
    if (api == null) return;
    unawaited(_recordChoice(api, piece.source, text));
  }

  Future<void> _recordChoice(Api api, String source, String text) async {
    if (_readingSettings case final reading?) await reading;
    if (_disposed || settings.personal[source] == text) return;
    var count = 0;
    try {
      await updateZhTwSettings(api, (current) {
        final picked = withZhPick(current, source, text);
        count = picked.count;
        return _ensurePreviewKey(current, picked.settings);
      });
    } catch (_) {
      return;
    }
    if (_disposed || count != 2) return;
    _setNote((
      text: '以后“$source”都转成“$text”吗？',
      error: false,
      action: ('好', () => _setPersonal(source, text)),
      whileDraft: null,
    ));
  }

  /// 「以后都这样转」：加進個人詞庫，這則草稿的選擇就不必再記。
  void remember(Piece piece) {
    _choices.remove(piece.source);
    _setPersonal(piece.source, piece.text);
    _setNote((text: '已加入个人词库：${piece.source} → ${piece.text}', error: false, action: null, whileDraft: null));
  }

  /// 「从个人词库移除」。
  void forget(Piece piece) => _setPersonal(piece.source, null);

  /// 上一次的預覽（草稿、引擎、設定、選過的寫法都沒變時沿用）。
  ({String draft, ZhTwEngine engine, ZhTwSettings settings, Map<String, String> choices, DraftPreview preview})?
  _previewCache;

  DraftPreview _previewFor(ZhTwEngine zh) {
    final cache = _previewCache;
    if (cache != null &&
        cache.draft == _draft &&
        identical(cache.engine, zh) &&
        identical(cache.settings, settings) &&
        _sameChoices(cache.choices, _choices)) {
      return cache.preview;
    }
    final preview = previewOf(zh, _draft, _choices, settings);
    _previewCache = (draft: _draft, engine: zh, settings: settings, choices: {..._choices}, preview: preview);
    return preview;
  }

  static bool _sameChoices(Map<String, String> a, Map<String, String> b) =>
      a.length == b.length && a.entries.every((entry) => b[entry.key] == entry.value);

  @override
  Widget? note(BuildContext context) {
    final note = _note;
    if (note == null || !settings.active) return null;
    return _NoteView(note: note, onClose: () => _setNote(null));
  }

  @override
  Widget? preview(BuildContext context) {
    if (!_previewOpen) return null;
    final failure = _loader.state == ZhTwState.failed ? (_loader.error ?? '未知错误') : null;
    final zh = _loader.engine;
    final empty = _draft.trim().isEmpty;
    return _PreviewView(
      addon: this,
      failure: failure,
      onRetry: () => _loader.load().ignore(),
      empty: empty,
      preview: empty || zh == null ? null : _previewFor(zh),
      draft: _draft,
      field: host.field,
    );
  }

  @override
  Widget? action(BuildContext context) {
    if (!settings.active) return null;
    return _ConvertKeys(addon: this, busy: _busy, canConvert: hasHan(_draft), more: canConvertOnSend(_agent));
  }

  @override
  String get menuPluginId => 'lang-convert';

  @override
  Widget? menu(BuildContext context) => settings.active ? _Options(addon: this, embedded: true) : null;

  @override
  void dispose() {
    _disposed = true;
    _store?.removeListener(_storeChanged);
    host.controller.removeListener(_changed);
    host.focusNode.removeListener(_focused);
    _loader.removeListener(notifyListeners);
    zhSessionOverrides.removeListener(notifyListeners);
    _loadTimer?.cancel();
    _noteTimer?.cancel();
    if (host.api case final api?) zhTwUnwatchListRetry(api, _onRetryTick);
    super.dispose();
  }
}

/// 網頁端的固定 CSS 像素：電腦上乘 desktopPx（整個畫面放大過）。
double _px(BuildContext context) => UiScale.touchOf(context) ? 1.0 : desktopPx;

/// 浮出小框（選項、寫法清單）的外框：白底、細框、圓角 10、浮起的陰影，四周留 4。
Decoration _panel(BuildContext context) {
  final theme = TapTheme.of(context);
  final px = _px(context);
  return BoxDecoration(
    color: theme.colors.bg,
    border: Border.all(color: theme.colors.border, width: px),
    borderRadius: BorderRadius.circular(TapSizes.radiusMd * px),
    boxShadow: theme.shadows.shadowOverlay,
  ).withInset(theme.shadows.overlayInset);
}

/// 冒出來（`rise-in`：160ms，從下面 6 淡入）。
class _Rise extends StatefulWidget {
  const _Rise({required this.child});

  final Widget child;

  @override
  State<_Rise> createState() => _RiseState();
}

class _RiseState extends State<_Rise> with SingleTickerProviderStateMixin {
  late final _enter = AnimationController(vsync: this, duration: TapMotion.fast)..forward();
  late final _curve = CurvedAnimation(parent: _enter, curve: tapEase);

  @override
  void dispose() {
    _enter.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FadeTransition(
    opacity: _curve,
    child: AnimatedBuilder(
      animation: _curve,
      builder: (context, child) => Transform.translate(offset: Offset(0, 6 * (1 - _curve.value)), child: child),
      child: widget.child,
    ),
  );
}

/// 開著時按 Esc 收起（網頁端的 useDismiss）。
class _Escape {
  _Escape(this.onClose);

  final VoidCallback onClose;

  KeyEventResult _key(KeyEvent event) {
    if (event.logicalKey != LogicalKeyboardKey.escape || event is KeyUpEvent) return KeyEventResult.ignored;
    onClose();
    return KeyEventResult.handled;
  }

  void listen(bool on) {
    if (on) {
      FocusManager.instance.addEarlyKeyEventHandler(_key);
    } else {
      FocusManager.instance.removeEarlyKeyEventHandler(_key);
    }
  }
}

/// 輸入框下方的同步預覽（`.zhtw-preview`）：淡灰底、左邊一個「文A」，字 13×縮放、行高 1.6，最多三行高，再多就捲。可以換
/// 寫法的詞點了在它上方浮出寫法清單（`.zhtw-chooser`）。
class _PreviewView extends StatefulWidget {
  const _PreviewView({
    required this.addon,
    required this.failure,
    required this.onRetry,
    required this.empty,
    required this.preview,
    required this.draft,
    required this.field,
  });

  final LangConvertAddon addon;
  final String? failure;
  final VoidCallback onRetry;
  final bool empty;
  final DraftPreview? preview;
  final String draft;

  /// 送給 CLI 的小欄位：預覽在輸入框下面 6、左右跟輸入框對齊（輸入卡是下面 2、左右離框 10）。
  final bool field;

  @override
  State<_PreviewView> createState() => _PreviewViewState();
}

/// 點開的那一個詞：第幾段、它在預覽框裡的位置（框的左上角算起）。
typedef _Open = ({int index, Piece piece, Rect rect});

class _PreviewViewState extends State<_PreviewView> with SingleTickerProviderStateMixin {
  final _portal = FloatPortalController();
  final _group = Object();
  final _wrap = GlobalKey();
  final _text = GlobalKey();
  final _choices = GlobalKey();
  late final _escape = _Escape(_close);
  _Open? _open;

  /// 滑鼠停在哪個詞上（照詞往外留的點擊範圍算，見 [_RenderChoices.choiceAt]）。
  int? _hover;

  /// 可以換寫法的詞的點擊（一個詞一個，重畫時沿用）。
  final _taps = <int, TapGestureRecognizer>{};

  /// 這一次畫出來的詞（第幾段、在字裡的範圍）：點在詞外面留的那一圈時照它打開寫法清單。
  final _pieces = <int, ({Piece piece, int start, int end})>{};

  /// 每個詞的淡底亮到哪（0–1）：滑過、打開的詞 150 毫秒淡入，離開的淡出（網頁端 `transition: background-color 150ms`）。
  final _fade = <int, double>{};
  late final _fader = createTicker(_fadeStep);
  Duration _fadeAt = Duration.zero;

  /// 該亮的詞：滑過的與打開了寫法清單的。
  Set<int> get _lit => {?_hover, ?_open?.index};

  /// 亮的詞換了：淡入淡出（減少動態效果時直接換）。
  void _relight() {
    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) {
      _fader.stop();
      setState(
        () => _fade
          ..clear()
          ..addAll({for (final index in _lit) index: 1.0}),
      );
      return;
    }
    if (_fader.isActive) return;
    _fadeAt = Duration.zero;
    _fader.start();
  }

  void _fadeStep(Duration elapsed) {
    final step = (elapsed - _fadeAt).inMicroseconds / 150000;
    _fadeAt = elapsed;
    final lit = _lit;
    var moving = false;
    setState(() {
      for (final index in {..._fade.keys, ...lit}) {
        final target = lit.contains(index) ? 1.0 : 0.0;
        final now = _fade[index] ?? 0.0;
        final next = target > now ? math.min(target, now + step) : math.max(target, now - step);
        if (next == 0) {
          _fade.remove(index);
        } else {
          _fade[index] = next;
        }
        if (next != target) moving = true;
      }
    });
    if (!moving) _fader.stop();
  }

  void _hovering(int? index) {
    if (index == _hover) return;
    setState(() => _hover = index);
    _relight();
  }

  /// 游標、手指在預覽框裡的哪個詞上（照詞往外留的點擊範圍）。
  int? _choiceAt(Offset global) {
    final render = _choices.currentContext?.findRenderObject();
    if (render is! _RenderChoices || !render.attached || !render.hasSize) return null;
    return render.choiceAt(render.globalToLocal(global));
  }

  /// 點在詞外面留的那一圈（點在字上的由那個詞自己的點擊接走）：一樣打開或收起寫法清單。
  void _tapAround(Offset global) {
    final index = _choiceAt(global);
    final found = index == null ? null : _pieces[index];
    if (found == null) return;
    _toggle(index!, found.piece, found.start, found.end);
  }

  @override
  void didUpdateWidget(_PreviewView old) {
    super.didUpdateWidget(old);
    // 草稿或寫法一變，原本那個詞可能不在了：收起；滑過的淡底也清掉（詞的順序換了，游標下一次移動再算）。
    if (!identical(old.preview, widget.preview)) {
      if (_open != null) WidgetsBinding.instance.addPostFrameCallback((_) => _close());
      _hover = null;
      _fade.removeWhere((index, _) => index != _open?.index);
    }
  }

  @override
  void dispose() {
    _escape.listen(false);
    _fader.dispose();
    for (final tap in _taps.values) {
      tap.dispose();
    }
    super.dispose();
  }

  void _close() {
    if (!mounted || _open == null) return;
    _escape.listen(false);
    _portal.hide();
    setState(() => _open = null);
    _relight();
  }

  /// 點了一個詞：再點一次同一個收起；不然量出它在預覽框裡的位置，在上方打開寫法清單。
  void _toggle(int index, Piece piece, int start, int end) {
    if (_open?.index == index) {
      _close();
      return;
    }
    final paragraph = _text.currentContext?.findRenderObject();
    final wrap = _wrap.currentContext?.findRenderObject();
    if (paragraph is! RenderParagraph || wrap is! RenderBox) return;
    // 網頁端的詞是 inline-block：框是整個行框高（寫法清單的底邊在它上方 6）。
    final boxes = paragraph.getBoxesForSelection(
      TextSelection(baseOffset: start, extentOffset: end),
      boxHeightStyle: BoxHeightStyle.max,
    );
    if (boxes.isEmpty) return;
    final rect = boxes.map((box) => box.toRect()).reduce((a, b) => a.expandToInclude(b));
    final transform = paragraph.getTransformTo(wrap);
    if (_open == null) _escape.listen(true);
    setState(() => _open = (index: index, piece: piece, rect: MatrixUtils.transformRect(transform, rect)));
    _portal.show();
    _relight();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = _px(context);
    final style = TapText.sans(12.0714, height: 19.3143, color: c.fg2);
    final hint = style.copyWith(color: c.mutedFg);
    final failure = widget.failure;
    final preview = widget.preview;
    final margin = widget.field ? EdgeInsets.only(top: 6 * px) : EdgeInsets.fromLTRB(10 * px, 2 * px, 10 * px, 4 * px);
    Widget lead = TapIconView(TapIcon.languages, size: 13 * px, color: c.mutedFg);
    Widget body;
    if (failure != null) {
      // 轉換沒載入：說原因，旁邊可以重試。
      return Padding(
        padding: margin,
        child: Container(
          padding: EdgeInsets.symmetric(horizontal: 10 * px, vertical: 5 * px),
          decoration: BoxDecoration(
            color: mix(c.destructive, 0.09, const Color(0x00000000)),
            borderRadius: BorderRadius.circular(TapSizes.radiusSm * px),
          ),
          child: Row(
            spacing: 7 * px,
            children: [
              TapIconView(TapIcon.circleAlert, size: 13 * px, color: c.destructive),
              Expanded(
                child: Text.rich(
                  TextSpan(
                    children: [
                      const TextSpan(text: '转换没有载入：'),
                      TextSpan(
                        text: failure,
                        style: TapText.mono(11.1429, color: c.mutedFg),
                      ),
                    ],
                  ),
                  style: style,
                ),
              ),
              TapTextButton(label: '重试', onPressed: widget.onRetry),
            ],
          ),
        ),
      );
    }
    if (preview == null) {
      // 草稿空著、或轉換還在載入：框照樣在，說會顯示什麼。
      if (!widget.empty) lead = Spinner(size: 13 * px, color: c.mutedFg, stroke: 1.75);
      body = Text(widget.empty ? '输入的文字会在这里显示成繁体' : '正在载入转换…', style: hint);
    } else {
      final slash = isSlashCommand(widget.draft);
      final note = slash
          ? '斜杠命令原样发送'
          : !preview.converted && previewText(preview.nodes) == widget.draft
          ? '无需转换'
          : null;
      final spans = <InlineSpan>[];
      final choices = <_Choice>[];
      _pieces.clear();
      var offset = 0;
      for (final (index, node) in preview.nodes.indexed) {
        switch (node.kind) {
          case PreviewKind.lineBreak:
            spans.add(const TextSpan(text: '\n'));
            offset += 1;
          case PreviewKind.code:
            spans.add(
              TextSpan(
                text: node.text,
                style: TapText.mono(11.1429, color: c.mutedFg),
              ),
            );
            offset += node.text.length;
          case PreviewKind.text:
            spans.add(TextSpan(text: node.text));
            offset += node.text.length;
          case PreviewKind.choice:
            // 可以換寫法的詞：選過的或來自個人詞庫的是品牌色的字。底線、滑過與打開時的淡底由 [_ChoiceText] 自己畫；點在
            // 字上由這個詞的點擊接走（也是它的無障礙名稱與動作），點在字外面留的那一圈由外層的 [_tapAround] 接。
            final piece = node.piece!;
            final start = offset;
            final end = offset + node.text.length;
            final chosen = piece.chosen || piece.reason == PieceReason.personal;
            final tap = _taps.putIfAbsent(index, TapGestureRecognizer.new)
              ..onTap = () => _toggle(index, piece, start, end);
            choices.add((index: index, start: start, end: end, chosen: chosen));
            _pieces[index] = (piece: piece, start: start, end: end);
            spans.add(
              TextSpan(
                text: node.text,
                recognizer: tap,
                semanticsLabel: '${node.text}，原文“${piece.source}”，点选可换写法',
                mouseCursor: SystemMouseCursors.click,
                style: chosen ? TextStyle(color: c.brand) : null,
              ),
            );
            offset = end;
        }
      }
      if (note != null) {
        spans.add(
          WidgetSpan(
            alignment: PlaceholderAlignment.baseline,
            baseline: TextBaseline.alphabetic,
            child: Padding(
              padding: EdgeInsets.only(left: 8 * px),
              child: Text(note, style: TapText.sans(10.6786, height: 17.0857, color: c.mutedFg)),
            ),
          ),
        );
      }
      body = _ChoiceText(
        key: _choices,
        choices: choices,
        fade: {for (final MapEntry(:key, :value) in _fade.entries) key: Curves.ease.transform(value)},
        lit: _lit,
        colors: (
          fill: mix(c.fg, 0.07, const Color(0x00000000)),
          dot: c.mutedFg.withValues(alpha: c.mutedFg.a * 0.75),
          litDot: c.fg,
          chosen: c.brand,
        ),
        px: px,
        pixelRatio: MediaQuery.maybeDevicePixelRatioOf(context) ?? 1,
        child: Text.rich(
          TextSpan(children: spans),
          key: _text,
          style: style,
        ),
      );
    }
    final box = Container(
      key: _wrap,
      constraints: BoxConstraints(maxHeight: 3 * 19.3143 + 10 * px),
      decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * px)),
      // 可以換寫法的詞往外多留一圈點擊範圍（網頁端 `.zhtw-choice::after` 往外上下 6、左右 2，被預覽框裁掉）：滑過與點在
      // 那一圈裡都算那個詞。點在字上由詞自己的點擊接走，這一層只接字外面的。
      child: MouseRegion(
        cursor: _hover != null ? SystemMouseCursors.click : MouseCursor.defer,
        onHover: (event) => _hovering(_choiceAt(event.position)),
        onExit: (_) => _hovering(null),
        child: GestureDetector(
          behavior: HitTestBehavior.translucent,
          excludeFromSemantics: true,
          onTapUp: (details) => _tapAround(details.globalPosition),
          child: NotificationListener<ScrollNotification>(
            // 捲動預覽時收起寫法清單（網頁端的 onScroll）。
            onNotification: (_) {
              if (_open != null) _close();
              return false;
            },
            child: SingleChildScrollView(
              padding: EdgeInsets.symmetric(horizontal: 10 * px, vertical: 5 * px),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 7 * px,
                children: [
                  // 圖示對齊第一行字的中間（`margin-top: calc(0.8em - 6.5px)`）。名稱放在圖示上：有名稱的容器在 iOS 上是一整
                  // 塊，裡面可以換寫法的詞點不到。
                  Padding(
                    padding: EdgeInsets.only(top: 12.0714 * 0.8 - 6.5 * px),
                    child: Semantics(label: '转成繁体后的样子', child: lead),
                  ),
                  Expanded(child: body),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    return Padding(
      padding: margin,
      child: FloatPortal.layoutBuilder(
        controller: _portal,
        onPop: _close,
        overlayChildBuilder: _layer,
        child: TapRegion(groupId: _group, child: box),
      ),
    );
  }

  /// 寫法清單：左邊對著那個詞（不超出預覽框的左右），底邊在詞的上方 6。
  Widget _layer(BuildContext context, OverlayChildLayoutInfo info) {
    final open = _open;
    if (open == null) return const SizedBox.shrink();
    final px = _px(context);
    final wrap = MatrixUtils.transformRect(info.childPaintTransform, Offset.zero & info.childSize);
    return Positioned.fill(
      child: CustomSingleChildLayout(
        delegate: _ChooserPlace(
          left: wrap.left + open.rect.left,
          bottom: wrap.top + open.rect.top - 6 * px,
          min: wrap.left,
          max: wrap.right,
          minWidth: 176 * _u,
          maxWidth: math.min(288 * _u, wrap.width),
        ),
        child: TextFieldTapRegion(
          child: TapRegion(
            groupId: _group,
            onTapOutside: (_) => _close(),
            child: _Rise(
              child: _Chooser(
                piece: open.piece,
                onChoose: (option) {
                  widget.addon.choose(open.piece, option);
                  _close();
                },
                onKeep: () {
                  if (open.piece.reason == PieceReason.personal) {
                    widget.addon.forget(open.piece);
                  } else {
                    widget.addon.remember(open.piece);
                  }
                  _close();
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 寫法清單的位置：左邊對著詞、放不下時往左挪（不超出預覽框），底邊在 [bottom]；寬照內容，在 [minWidth]–[maxWidth]。
class _ChooserPlace extends SingleChildLayoutDelegate {
  _ChooserPlace({
    required this.left,
    required this.bottom,
    required this.min,
    required this.max,
    required this.minWidth,
    required this.maxWidth,
  });

  final double left;
  final double bottom;
  final double min;
  final double max;
  final double minWidth;
  final double maxWidth;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints(minWidth: math.min(minWidth, maxWidth), maxWidth: maxWidth, maxHeight: math.max(0.0, bottom));

  @override
  Offset getPositionForChild(Size size, Size child) =>
      Offset(math.max(min, math.min(left, max - child.width)), bottom - child.height);

  @override
  bool shouldRelayout(_ChooserPlace old) =>
      old.left != left ||
      old.bottom != bottom ||
      old.min != min ||
      old.max != max ||
      old.minWidth != minWidth ||
      old.maxWidth != maxWidth;
}

/// 點一個詞打開的寫法清單（`.zhtw-chooser`）：上面「原文 X」，每種寫法一列（選著的打勾，第一種寫「默认」），最下面
/// 「以后都这样转」或「从个人词库移除」。
class _Chooser extends StatelessWidget {
  const _Chooser({required this.piece, required this.onChoose, required this.onKeep});

  final Piece piece;
  final ValueChanged<String> onChoose;
  final VoidCallback onKeep;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = _px(context);
    final options = piece.options ?? const <String>[];
    final small = TapText.sans(12 * _u, height: 12 * _u * 1.5, color: c.mutedFg);
    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Container(
        padding: EdgeInsets.all(4 * px),
        decoration: _panel(context),
        child: IntrinsicWidth(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: EdgeInsets.symmetric(horizontal: 8 * px, vertical: 4 * px),
                child: Row(
                  spacing: 10 * px,
                  children: [
                    Text('原文', style: small),
                    Flexible(
                      child: Text(piece.source, style: small.copyWith(color: c.fg2)),
                    ),
                  ],
                ),
              ),
              for (final (index, option) in options.indexed)
                _Row(
                  label: option,
                  selected: option == piece.text,
                  height: hitOf(context),
                  onTap: () => onChoose(option),
                  // 勾、寫法（間隔 8），第一種的「默认」靠右、前面至少留 12。
                  child: Row(
                    children: [
                      Opacity(
                        opacity: option == piece.text ? 1 : 0,
                        child: TapIconView(TapIcon.check, size: 14 * px, stroke: 2, color: c.brand),
                      ),
                      SizedBox(width: 8 * px),
                      Expanded(
                        child: Text(
                          option,
                          style: TapText.sans(14.5 * _u, height: 14.5 * _u * 1.5, color: c.fg),
                        ),
                      ),
                      if (index == 0)
                        Padding(
                          padding: EdgeInsets.only(left: 12 * px),
                          child: Text(
                            '默认',
                            style: TapText.sans(11.5 * _u, height: 11.5 * _u * 1.5, color: c.mutedFg),
                          ),
                        ),
                    ],
                  ),
                ),
              Container(
                margin: EdgeInsets.only(top: 4 * px),
                padding: EdgeInsets.only(top: 4 * px),
                decoration: BoxDecoration(
                  border: Border(
                    top: BorderSide(color: c.border, width: px),
                  ),
                ),
                child: _Row(
                  label: piece.reason == PieceReason.personal ? '从个人词库移除' : '以后都这样转',
                  height: 30 * _u,
                  muted: true,
                  onTap: onKeep,
                  child: Text(
                    piece.reason == PieceReason.personal ? '从个人词库移除' : '以后都这样转',
                    style: TapText.sans(12.5 * _u, height: 12.5 * _u * 1.5, color: c.mutedFg),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 清單的一列（`.zhtw-option`、`.zhtw-chooser-foot button`）：至少 [height] 高、左右留 8、圓角 6，按著或滑過時淡灰底。
class _Row extends StatefulWidget {
  const _Row({
    required this.label,
    required this.height,
    required this.onTap,
    required this.child,
    this.selected,
    this.muted = false,
  });

  final String label;
  final double height;
  final VoidCallback onTap;
  final Widget child;

  /// 寫法清單的一種寫法：選著沒有（無障礙的 checked）；最下面那一顆是 null。
  final bool? selected;

  /// 最下面那一顆：滑過時字換成主要字色。
  final bool muted;

  @override
  State<_Row> createState() => _RowState();
}

class _RowState extends State<_Row> {
  var _down = false;
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = _px(context);
    final lit = _down || _over;
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusXs * 6 / 5 * px,
      unit: px,
      onPress: (down) => setState(() => _down = down),
      child: Semantics(
        container: true,
        button: widget.selected == null,
        inMutuallyExclusiveGroup: widget.selected != null ? true : null,
        checked: widget.selected,
        label: widget.label,
        excludeSemantics: true,
        onTap: widget.onTap,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _over = true),
          onExit: (_) => setState(() => _over = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (_) => setState(() => _down = true),
            onTapCancel: () => setState(() => _down = false),
            onTapUp: (_) => setState(() => _down = false),
            onTap: widget.onTap,
            excludeFromSemantics: true,
            child: Container(
              constraints: BoxConstraints(minHeight: widget.height),
              padding: EdgeInsets.symmetric(horizontal: 8 * px),
              alignment: Alignment.centerLeft,
              decoration: BoxDecoration(
                color: lit ? c.muted : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusXs * 6 / 5 * px),
              ),
              child: widget.muted && lit
                  ? DefaultTextStyle.merge(
                      style: TextStyle(color: c.fg),
                      child: widget.child,
                    )
                  : widget.child,
            ),
          ),
        ),
      ),
    );
  }
}

/// 送出鍵左邊的「转为繁体」與選項箭頭（`.zhtw-convert`）：兩個工具鍵併成一組（左鍵是 `.tool-button.is-icon`：手機版 31.6
/// 見方，其他時候 28；右鍵觸控 24 寬、滑鼠 18），跟送出鍵隔 6（小欄位裡在輸入框右邊，不隔）。開著「发送前自动转为繁体」
/// 時左鍵淡品牌底、品牌色。箭頭打開選項（`.zhtw-menu`）：從箭頭上方 10 升起，右邊對齊這組鍵，左邊超出畫面時往右挪回來。
class _ConvertKeys extends StatefulWidget {
  const _ConvertKeys({required this.addon, required this.busy, required this.canConvert, required this.more});

  final LangConvertAddon addon;
  final bool busy;
  final bool canConvert;

  /// 有選項箭頭（Claude Code、Codex 才有）。
  final bool more;

  @override
  State<_ConvertKeys> createState() => _ConvertKeysState();
}

class _ConvertKeysState extends State<_ConvertKeys> {
  final _portal = FloatPortalController();
  final _group = Object();
  late final _escape = _Escape(() => _close(escape: true));
  var _open = false;

  /// 選項箭頭、選項裡的第一列（用鍵盤打開時焦點移到這裡）、整個選項（看焦點在不在裡面）。
  final _more = TapFocusNode(debugLabel: '语言转换选项');
  final _first = TapFocusNode(debugLabel: '发送前自动转换');
  final _panel = FocusNode(debugLabel: '语言转换选项面板', canRequestFocus: false, skipTraversal: true);

  @override
  void dispose() {
    _escape.listen(false);
    _more.dispose();
    _first.dispose();
    _panel.dispose();
    super.dispose();
  }

  void _toggle() {
    if (_open) {
      _close();
      return;
    }
    _escape.listen(true);
    setState(() => _open = true);
    _portal.show();
    // 用鍵盤打開（Enter、空白鍵）時把焦點移進選項的第一列；用指標打開時焦點留在輸入框（網頁端 ZhTwConvert 的
    // keyboardOpen）。
    if (KeyModality.instance.keyboard.value) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _open) _first.requestFocus();
      });
    }
  }

  /// [escape]：按 Esc 收起、焦點在選項裡時，焦點回到選項箭頭（網頁端 useDismiss 的那一段）。
  void _close({bool escape = false}) {
    if (!mounted || !_open) return;
    final back = escape && _panel.hasFocus;
    _escape.listen(false);
    _portal.hide();
    setState(() => _open = false);
    if (back) _more.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final px = _px(context);
    // 跟輸入卡的「+」同一種工具鍵：手機版一個觸控高（--hit），其他時候 28（電腦上是 CSS 像素；以前一律 31.6，電腦版的
    // 輸入卡因此高了 2）。
    final side = UiScale.mobileOf(context) ? 31.6 : 28 * px;
    final radius = Radius.circular(TapSizes.radiusSm * 7 / 8 * px);
    final addon = widget.addon;
    final on = addon.autoConvert;
    final more = widget.more;
    final keys = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _Key(
          label: '转为繁体',
          width: side,
          height: side,
          radius: BorderRadius.horizontal(left: radius, right: more ? Radius.zero : radius),
          enabled: widget.canConvert && !widget.busy,
          on: on,
          onTap: addon.convertNow,
          child: widget.busy
              ? Spinner(size: 15 * px, color: c.mutedFg)
              : TapIconView(TapIcon.languages, size: 16 * px, color: on ? c.brand : c.mutedFg),
        ),
        if (more)
          _Key(
            label: '语言转换选项',
            width: touch ? 24 : 18 * desktopPx,
            height: side,
            radius: BorderRadius.horizontal(right: radius),
            enabled: true,
            pressed: _open,
            focusNode: _more,
            onTap: _toggle,
            child: TapIconView(TapIcon.chevronUp, size: 14 * px, color: _open ? c.fg : c.mutedFg),
          ),
      ],
    );
    return Padding(
      padding: EdgeInsets.only(right: addon.host.field ? 0 : 6 * px),
      // 按這組鍵不讓輸入框失去焦點（網頁端在 pointerdown 擋下預設）。
      // Tab 的順序照網頁端的 DOM：「转为繁体」、選項箭頭，接著是浮在上面的選項（`.zhtw-menu` 緊接在箭頭後面）。照位置排
      // 的話選項在輸入卡上方，會排到輸入框前面去。
      child: TextFieldTapRegion(
        child: FocusTraversalGroup(
          policy: OrderedTraversalPolicy(),
          child: FloatPortal.layoutBuilder(
            controller: _portal,
            onPop: _close,
            overlayChildBuilder: _layer,
            // 兩個鍵排第一（OrderedTraversalPolicy 先排有順序的，沒寫的排最後）。
            child: TapRegion(
              groupId: _group,
              child: FocusTraversalOrder(order: const NumericFocusOrder(0), child: keys),
            ),
          ),
        ),
      ),
    );
  }

  Widget _layer(BuildContext context, OverlayChildLayoutInfo info) {
    if (!_open) return const SizedBox.shrink();
    final px = _px(context);
    final anchor = MatrixUtils.transformRect(info.childPaintTransform, Offset.zero & info.childSize);
    final width = math.min(296 * _u, info.overlaySize.width - 16 * px);
    // 從這組鍵的右邊往左展開；左邊超出畫面時往右挪回來（離左邊 8）。
    final left = math.max(8 * px, anchor.right - width);
    return Positioned(
      left: left,
      bottom: info.overlaySize.height - anchor.top + 10 * px,
      width: width,
      child: TextFieldTapRegion(
        child: TapRegion(
          groupId: _group,
          onTapOutside: (_) => _close(),
          child: _Rise(
            child: FocusTraversalOrder(
              order: const NumericFocusOrder(1),
              child: FocusTraversalGroup(
                child: Focus(
                  focusNode: _panel,
                  includeSemantics: false,
                  child: ListenableBuilder(
                    listenable: widget.addon,
                    builder: (context, _) => _Options(addon: widget.addon, first: _first),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 選項（`.zhtw-menu`）：「发送前自动转为繁体」「同步预览」兩個開關，臺灣用語時另有「写法」（日常、正式）。
class _Options extends StatelessWidget {
  const _Options({required this.addon, this.first, this.embedded = false});

  final LangConvertAddon addon;

  /// 第一列的焦點（用鍵盤打開時移到這裡）。
  final FocusNode? first;
  final bool embedded;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = _px(context);
    final settings = addon.settings;
    final strong = TapText.sans(13.5 * _u, height: 13.5 * _u * 1.5, weight: FontWeight.w500, color: c.fg);
    final small = TapText.sans(12 * _u, height: 12 * _u * 1.5, color: c.mutedFg);
    Widget switchRow(String title, String hint, bool on, VoidCallback onTap, {FocusNode? focusNode}) =>
        _SwitchRow(title: title, hint: hint, on: on, strong: strong, small: small, onTap: onTap, focusNode: focusNode);
    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Container(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.6),
        padding: EdgeInsets.all(4 * px),
        decoration: embedded ? null : _panel(context),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (embedded)
                Semantics(
                  button: true,
                  label: '转为繁体',
                  enabled: !addon._busy && !addon._composing && hasHan(addon._draft),
                  excludeSemantics: true,
                  onTap: !addon._busy && !addon._composing && hasHan(addon._draft) ? addon.convertNow : null,
                  child: PressFill(
                    excludeFromSemantics: true,
                    onTap: !addon._busy && !addon._composing && hasHan(addon._draft) ? addon.convertNow : null,
                    child: Padding(
                      padding: EdgeInsets.symmetric(horizontal: 10 * px, vertical: 12 * px),
                      child: Row(
                        spacing: 10 * px,
                        children: [
                          if (addon._busy)
                            Spinner(size: 16 * px, color: c.mutedFg)
                          else
                            TapIconView(TapIcon.languages, size: 16 * px, color: c.brand),
                          Text('转为繁体', style: strong),
                        ],
                      ),
                    ),
                  ),
                ),
              if (canConvertOnSend(addon._agent)) ...[
                switchRow(
                  '发送前自动转为繁体',
                  addon.host.field && addon.host.sessionId == null
                      ? '默认值在设置里改。斜杠命令、反引号里的代码与文件引用不转'
                      : '只影响这个会话；默认值在设置里改。斜杠命令、反引号里的代码与文件引用不转',
                  addon.autoConvert,
                  () => addon.setAutoConvert(!addon.autoConvert),
                  focusNode: first,
                ),
                switchRow(
                  '同步预览',
                  '草稿有简体时在输入框下方显示转成繁体的结果，点有下划线的词可以换写法',
                  settings.preview,
                  () => addon.setPreview(!settings.preview),
                ),
                Container(
                  margin: EdgeInsets.only(top: 4 * px),
                  padding: EdgeInsets.fromLTRB(10 * px, 8 * px, 4 * px, 4 * px),
                  decoration: BoxDecoration(
                    border: Border(
                      top: BorderSide(color: c.border, width: px),
                    ),
                  ),
                  child: Row(
                    spacing: 12 * px,
                    children: [
                      Text('写法', style: strong),
                      Expanded(
                        child: Container(
                          padding: EdgeInsets.all(2 * px),
                          decoration: BoxDecoration(
                            color: c.muted,
                            borderRadius: BorderRadius.circular(TapSizes.radiusSm * px),
                          ),
                          child: Row(
                            spacing: 2 * px,
                            children: [
                              for (final (style, label, hint) in const [
                                (ZhTwStyle.everyday, '日常', '台、優化、打開'),
                                (ZhTwStyle.formal, '正式', '臺、最佳化、開啟'),
                              ])
                                Expanded(
                                  child: _StyleOption(
                                    label: label,
                                    hint: hint,
                                    selected: settings.style == style,
                                    onTap: () => addon.setStyle(style),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// 一列開關（`.zhtw-switch-row`）：左邊名稱與說明，右邊開關（`.zhtw-switch`，跟設定頁的開關同一個樣子）；整列都能點。
class _SwitchRow extends StatefulWidget {
  const _SwitchRow({
    required this.title,
    required this.hint,
    required this.on,
    required this.strong,
    required this.small,
    required this.onTap,
    this.focusNode,
  });

  final String title;
  final String hint;
  final bool on;
  final TextStyle strong;
  final TextStyle small;
  final VoidCallback onTap;
  final FocusNode? focusNode;

  @override
  State<_SwitchRow> createState() => _SwitchRowState();
}

class _SwitchRowState extends State<_SwitchRow> {
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = _px(context);
    // 整列是一顆按鈕（`button.zhtw-switch-row`，role="switch"）：Tab 移得到、Enter／空白鍵切換，外框跟著列的圓角。
    return FocusTap(
      onTap: widget.onTap,
      focusNode: widget.focusNode,
      radius: TapSizes.radiusSm * 7 / 8 * px,
      unit: px,
      child: Semantics(
        container: true,
        toggled: widget.on,
        label: widget.title,
        hint: widget.hint,
        excludeSemantics: true,
        onTap: widget.onTap,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _over = true),
          onExit: (_) => setState(() => _over = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            excludeFromSemantics: true,
            child: Container(
              padding: EdgeInsets.fromLTRB(10 * px, 8 * px, 8 * px, 8 * px),
              decoration: BoxDecoration(
                color: _over ? c.muted : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * px),
              ),
              child: Row(
                spacing: 12 * px,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(widget.title, style: widget.strong),
                        SizedBox(height: 2 * px),
                        Text(widget.hint, style: widget.small),
                      ],
                    ),
                  ),
                  TapSwitch(on: widget.on),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 寫法的一種（`.zhtw-style [role='radio']`）：名稱與例子上下兩行，選著的白底、主要字色、淡淡的陰影。
class _StyleOption extends StatelessWidget {
  const _StyleOption({required this.label, required this.hint, required this.selected, required this.onTap});

  final String label;
  final String hint;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final px = _px(context);
    // 每一種寫法是一顆按鈕（`button[role=radio]`，不是 radio 輸入框）：每一個都停，外框跟著圓角。
    return FocusTap(
      onTap: onTap,
      radius: TapSizes.radiusXs * 6 / 5 * px,
      unit: px,
      child: Semantics(
        container: true,
        inMutuallyExclusiveGroup: true,
        checked: selected,
        label: label,
        excludeSemantics: true,
        onTap: onTap,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          excludeFromSemantics: true,
          child: Container(
            padding: EdgeInsets.fromLTRB(4 * px, 4 * px, 4 * px, 5 * px),
            decoration: BoxDecoration(
              color: selected ? (theme.dark ? c.borderStrong : c.panelBg) : null,
              borderRadius: BorderRadius.circular(TapSizes.radiusXs * 6 / 5 * px),
              boxShadow: selected
                  ? [
                      BoxShadow(
                        color: theme.dark ? const Color(0x4d000000) : const Color(0x1a141413),
                        offset: Offset(0, px),
                        blurRadius: 2 * px,
                      ),
                    ]
                  : null,
            ),
            child: Column(
              spacing: px,
              children: [
                Text(
                  label,
                  style: TapText.sans(
                    12.5 * _u,
                    height: 12.5 * _u * 1.5,
                    weight: FontWeight.w500,
                    color: selected ? c.fg : c.fg2,
                  ),
                ),
                Text(
                  hint,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(10.5 * _u, height: 10.5 * _u * 1.5, color: c.mutedFg),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 輸入卡上的工具鍵（`.tool-button`）：按著時淡灰底；按不下時淡到 0.4；[pressed] 是打開了選項（淡灰底）。
class _Key extends StatefulWidget {
  const _Key({
    required this.label,
    required this.width,
    required this.height,
    required this.radius,
    required this.enabled,
    required this.onTap,
    required this.child,
    this.on = false,
    this.pressed = false,
    this.focusNode,
  });

  final String label;
  final double width;
  final double height;
  final BorderRadius radius;
  final bool enabled;
  final bool on;
  final bool pressed;
  final VoidCallback onTap;
  final Widget child;
  final FocusNode? focusNode;

  @override
  State<_Key> createState() => _KeyState();
}

class _KeyState extends State<_Key> {
  var _down = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final enabled = widget.enabled;
    final down = _down || widget.pressed;
    return FocusTap(
      onTap: widget.onTap,
      enabled: enabled,
      focusNode: widget.focusNode,
      radius: widget.radius.topLeft.x > widget.radius.topRight.x ? widget.radius.topLeft.x : widget.radius.topRight.x,
      onPress: (down) => setState(() => _down = down),
      child: Semantics(
        container: true,
        button: true,
        enabled: enabled,
        expanded: widget.label == '语言转换选项' ? widget.pressed : null,
        label: widget.label,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: enabled ? (_) => setState(() => _down = true) : null,
          onTapCancel: () => setState(() => _down = false),
          onTapUp: (_) => setState(() => _down = false),
          onTap: enabled ? widget.onTap : null,
          child: Opacity(
            opacity: enabled ? 1 : 0.4,
            child: Container(
              width: widget.width,
              height: widget.height,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: widget.on
                    ? (down ? mix(c.brand, 0.16, const Color(0x00000000)) : c.brandSoft)
                    : (down ? c.muted : null),
                borderRadius: widget.radius,
              ),
              child: widget.child,
            ),
          ),
        ),
      ),
    );
  }
}

/// 轉換後的提示（`.zhtw-note`）：白底、細框、浮起的陰影，字 12.5×縮放；右邊「撤销」這類動作與關閉鈕。失敗時紅字、淡紅框。
class _NoteView extends StatelessWidget {
  const _NoteView({required this.note, required this.onClose});

  final _Note note;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final px = _px(context);
    final action = note.action;
    return Semantics(
      container: true,
      liveRegion: true,
      child: Container(
        padding: EdgeInsets.fromLTRB(12 * px, 3 * px, 3 * px, 3 * px),
        decoration: BoxDecoration(
          color: c.bg,
          border: Border.all(
            color: note.error ? mix(c.destructive, 0.35, const Color(0x00000000)) : c.border,
            width: px,
          ),
          borderRadius: BorderRadius.circular(TapSizes.radiusMd * px),
          boxShadow: theme.shadows.shadowFloat,
        ).withInset(theme.shadows.floatInset),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 2 * px,
          children: [
            Flexible(
              child: Padding(
                padding: EdgeInsets.only(right: 4 * px),
                child: Text(
                  note.text,
                  style: TapText.sans(11.6071, height: 17.4107, color: note.error ? c.destructive : c.fg2),
                ),
              ),
            ),
            if (action != null)
              Semantics(
                container: true,
                child: TapTextButton(
                  label: action.$1,
                  height: 26 * px,
                  onPressed: () {
                    action.$2();
                    onClose();
                  },
                ),
              ),
            // 宿主的 `.icon-button.is-small`：26 見方、14 的叉；按著時 --muted 的底、--fg 的叉（`.icon-button:active`），
            // 以前按著不變色。
            InspIconButton(icon: TapIcon.x, label: '关闭提示', small: true, size: 14, onTap: onClose),
          ],
        ),
      ),
    );
  }
}

/// 預覽裡一個可以換寫法的詞：第幾段、在字裡的範圍、選過了沒有（選過的、來自個人詞庫的是品牌色實線）。
typedef _Choice = ({int index, int start, int end, bool chosen});

/// 詞的顏色：滑過與打開時的淡底、點線、滑過與打開時的點線、選過的實線。
typedef _ChoiceColors = ({Color fill, Color dot, Color litDot, Color chosen});

/// 預覽那一段字與裡面可以換寫法的詞（網頁端 `.zhtw-choice`：inline-block 的按鈕、圓角 3、`::after` 往外上下 6 左右 2；
/// zhtw-choice.mjs、zhtw-zoom.mjs 量的）：
/// - 滑過、打開時的淡底（--fg 7%）：整個行框高、字的寬、圓角 3，照 [fade]（0–1，淡入淡出）。
/// - 點線底線：上緣在基線下 4、粗 1.5（Chromium 取整畫成 2）、一點 2 隔 2，從字的左緣往左 1 起；淡灰 75%，滑過與打開時
///   字色；選過的、來自個人詞庫的是品牌色實線。底線先畫、再畫字（CSS 的底線在字的下面）。
/// - [choiceAt]：點擊範圍是每個詞那一塊往外上下 6、左右 2，重疊時後面的詞在上面（網頁端的 `::after` 照順序疊）。
class _ChoiceText extends SingleChildRenderObjectWidget {
  const _ChoiceText({
    super.key,
    required this.choices,
    required this.fade,
    required this.lit,
    required this.colors,
    required this.px,
    required this.pixelRatio,
    required super.child,
  });

  final List<_Choice> choices;

  /// 每個詞的淡底亮到哪（0–1，已經照 ease 換算）；沒列的不亮。
  final Map<int, double> fade;

  /// 滑過、打開的詞（點線換成字色，不漸變，跟網頁端一樣只有底色有過場）。
  final Set<int> lit;
  final _ChoiceColors colors;

  /// 網頁端的 CSS 像素在這裡是多少（電腦上 desktopPx）。
  final double px;
  final double pixelRatio;

  @override
  _RenderChoices createRenderObject(BuildContext context) => _RenderChoices()..apply(this);

  @override
  void updateRenderObject(BuildContext context, _RenderChoices renderObject) => renderObject.apply(this);
}

class _RenderChoices extends RenderProxyBox {
  List<_Choice> _choices = const [];
  Map<int, double> _fade = const {};
  Set<int> _lit = const {};
  _ChoiceColors? _colors;
  double _px = 1;
  double _pixelRatio = 1;

  /// 基線離每一行頂端多遠（第一行量的；預覽的字一樣大、一樣的行高，每一行都一樣）。
  double _baseline = 0;

  void apply(_ChoiceText widget) {
    if (listEquals(widget.choices, _choices) &&
        mapEquals(widget.fade, _fade) &&
        setEquals(widget.lit, _lit) &&
        widget.colors == _colors &&
        widget.px == _px &&
        widget.pixelRatio == _pixelRatio) {
      return;
    }
    _choices = widget.choices;
    _fade = widget.fade;
    _lit = widget.lit;
    _colors = widget.colors;
    _px = widget.px;
    _pixelRatio = widget.pixelRatio;
    markNeedsPaint();
  }

  @override
  void performLayout() {
    final paragraph = child;
    if (paragraph == null) {
      size = constraints.smallest;
      return;
    }
    paragraph.layout(constraints, parentUsesSize: true);
    size = paragraph.size;
    _baseline = paragraph.getDistanceToBaseline(TextBaseline.alphabetic, onlyReal: true) ?? 0;
  }

  /// 每個詞在每一行的那一塊：整個行框高（網頁端的詞是 inline-block）、字的寬；換了行的詞每一行一塊。
  List<({_Choice choice, Rect rect})> _blocks() {
    final paragraph = child;
    if (paragraph is! RenderParagraph || !paragraph.hasSize) return const [];
    final blocks = <({_Choice choice, Rect rect})>[];
    for (final choice in _choices) {
      final boxes = paragraph.getBoxesForSelection(
        TextSelection(baseOffset: choice.start, extentOffset: choice.end),
        boxHeightStyle: BoxHeightStyle.max,
      );
      Rect? line;
      for (final box in boxes) {
        final rect = box.toRect();
        if (line != null && (line.top - rect.top).abs() < 0.5) {
          line = line.expandToInclude(rect);
          continue;
        }
        if (line != null) blocks.add((choice: choice, rect: line));
        line = rect;
      }
      if (line != null) blocks.add((choice: choice, rect: line));
    }
    return blocks;
  }

  /// [local] 落在哪個詞的點擊範圍裡（這一層的座標，可以在框外：預覽框的留白也算）。
  int? choiceAt(Offset local) {
    int? found;
    for (final block in _blocks()) {
      final area = Rect.fromLTRB(
        block.rect.left - 2 * _px,
        block.rect.top - 6 * _px,
        block.rect.right + 2 * _px,
        block.rect.bottom + 6 * _px,
      );
      if (area.contains(local)) found = block.choice.index;
    }
    return found;
  }

  /// 對齊裝置像素（Chromium 把底線畫在整像素上）。
  double _snap(double value) => (value * _pixelRatio).roundToDouble() / _pixelRatio;

  @override
  void paint(PaintingContext context, Offset offset) {
    final colors = _colors;
    if (colors != null && _choices.isNotEmpty) {
      final canvas = context.canvas;
      final blocks = _blocks();
      for (final block in blocks) {
        final amount = _fade[block.choice.index] ?? 0;
        if (amount <= 0) continue;
        canvas.drawRRect(
          RRect.fromRectAndRadius(block.rect.shift(offset), Radius.circular(3 * _px)),
          Paint()..color = colors.fill.withValues(alpha: colors.fill.a * amount),
        );
      }
      // 底線不做反鋸齒，落在整像素上：粗 2（1.5 取整），一點 2 隔 2，從字的左緣往左 1 起、到右緣往左 1 為止。
      final thick = 2 * _px;
      for (final block in blocks) {
        final choice = block.choice;
        final paint = Paint()
          ..isAntiAlias = false
          ..color = choice.chosen ? colors.chosen : (_lit.contains(choice.index) ? colors.litDot : colors.dot);
        final rect = block.rect.shift(offset);
        final top = _snap(rect.top + _baseline + 4 * _px);
        if (choice.chosen) {
          canvas.drawRect(Rect.fromLTRB(rect.left, top, rect.right, top + thick), paint);
          continue;
        }
        final end = rect.right - thick / 2;
        for (var x = rect.left - thick / 2; x < end; x += 2 * thick) {
          canvas.drawRect(Rect.fromLTRB(x, top, math.min(x + thick, end), top + thick), paint);
        }
      }
    }
    super.paint(context, offset);
  }
}
