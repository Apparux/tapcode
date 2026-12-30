// 開發伺服器的預覽頁：對應 web/src/DevPreview.tsx 的 DevViewer、PreviewLogin.tsx 與 devPreview.css（數字照
// app/tool/spec/measure.mjs 的 devpreview 情境量的）。
// - 選了連接埠（狀態列、頂欄「⋯」的「预览开发服务器…」、交付卡的「打开预览」）就打開：用登入換一張一次性的票
//   （`POST /ports/{port}/open`），框裡載入帶票的預覽網址（預覽是另一個主機名稱，跟 Tap-Code 不同源，讀不到登入）。
// - 電腦上會話區夠寬時停靠在對話右邊（會話畫面排，左緣可以拖寬窄），不夠寬或手機上是全屏（畫在整個畫面上，淡入 160ms；
//   Esc 關閉）。上面一列：關閉、網址（點了改路徑）、手機尺寸（電腦）、重新加载（留在這一頁）、回到对话（預覽收起來，頁面、
//   捲動、表單都留著，狀態列的「返回预览」再打開）、停靠與全屏；窄的時候（手機、停靠得窄）只留返回與路徑，其餘收進「···」。
// - 預覽裡是 Tap-Code 自己的登入頁時，網址列下面一條「用这里的登录」（[PreviewLogin]）。
// - 會話在跑時上面一列有「标注」（PreviewFeedback.tsx，面板見 preview_feedback.dart）：第一次打開時下面冒出一句說明；按了先問
//   你（說明卡），同意後換一張開了標注的票（`bridge: true`，回到原本那一頁）重新載入，預覽頁多一段標注腳本。勾了「这个项目
//   以后打开预览时就加载」的專案一打開就帶標注腳本（記在這台裝置的偏好），「···」裡可以撤回（「不再自动加载标注」）。
// 原生的框裡先放一層 iframe（platform/frame_native.dart），開了
// 標注時那一層放在 Tap-Code 的來源（標注腳本只跟打開它的 Tap-Code 頁面說話）。
import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../api/pairing.dart' show PairingKey, deviceName;
import '../../logic/dev_preview.dart';
import '../../logic/preview_feedback.dart' show ComposerFeedback, devDraftKey;
import '../../state/feedback_bridge.dart';
import '../../state/feedback_drafts.dart';
import '../../state/prefs.dart';
import '../../theme/theme.dart';
import '../../ui/context_menu.dart';
import '../../ui/controls.dart';
import '../../ui/cursor_blink.dart';
import '../../ui/float_portal.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/title_tip.dart';
import '../../ui/ui_scale.dart';
import '../../ui/web_frame.dart';
import 'file_annotator.dart' show bridgeHeaders, bridgeShellOrigin;
import 'preview_feedback.dart';

/// 電腦上停靠在對話右邊（會話畫面量好放不放得下）：[docked] 現在停靠著，[canDock] 放得下（才有停靠與全屏的切換），
/// [onPrefer] 想停靠（true）或全屏（false），記在偏好裡（網頁端 PreviewDock 的 prefer、onPrefer）。手機上不給，一直是全屏。
typedef DevDock = ({bool docked, bool canDock, ValueChanged<bool> onPrefer});

class DevViewer extends StatefulWidget {
  const DevViewer({
    super.key,
    required this.api,
    required this.port,
    required this.mobile,
    required this.onClose,
    required this.onHide,
    this.hidden = false,
    this.dock,
    this.onFeedback,
    this.draftKey,
    this.project,
    this.prefs,
  });

  /// 會話所在的那台（連接埠在那台的程序樹裡；其他伺服器的經本機轉過去問那台）。
  final Api api;
  final int port;

  /// 標注好的回饋放進輸入卡（會話在跑時才有；沒給就沒有「标注」）。
  final Future<bool> Function(ComposerFeedback feedback)? onFeedback;

  /// 標注草稿的鍵（會話與連接埠，見 logic/preview_feedback.dart 的 devDraftKey）；沒給時照連接埠。
  final String? draftKey;

  /// 會話的專案：記住「這個專案的預覽一直加標注腳本」。
  final String? project;

  /// 記住的專案、第一次的說明看過沒有（這台裝置的偏好；測試裡沒給時只記在這一頁）。
  final Prefs? prefs;

  /// 手機版（網頁端的 mobile）：一直是全屏、上面一列一直是窄的排法、按鈕 44 見方。
  final bool mobile;

  /// 收起：預覽留著（頁面、捲動、表單都在），回到對話。
  final bool hidden;
  final DevDock? dock;

  /// 關掉（頁面不保留）。
  final VoidCallback onClose;

  /// 回到对话、收起预览（預覽留著，狀態列的「返回预览」再打開）。
  final VoidCallback onHide;

  @override
  State<DevViewer> createState() => DevViewerState();
}

class DevViewerState extends State<DevViewer> with SingleTickerProviderStateMixin {
  /// 預覽的來源（帶票的網址換到的）；還沒換到是 null。
  String? _origin;

  /// 載入哪個網址：第一次是帶票的網址，之後每次換頁（重新加载、網址列）都換一張新票；n 換了就重新建一個框。
  ({Uri src, int n})? _load;

  /// 打開的那一頁（網址列寫的；沒有標注腳本，看不到框裡自己換到哪一頁，跟網頁端沒開標注時一樣）。
  var _opened = '/';
  var _error = '';
  var _phone = false;

  /// 正在改網址列（輸入框裡的字）；沒在改是 null。
  String? _address;
  late final _addressField = TextEditingController();
  final _addressFocus = FocusNode(debugLabel: 'dev-address');

  /// 「···」開著。
  var _more = false;

  /// 跟框裡的頁面說話（「用这里的登录」把配對交給預覽裡的登入頁）。
  final _channel = FrameChannel();

  /// 預覽裡的登入頁說的「在／不在」（交給 [PreviewLogin]；收到就交，平台層不會在排版當中送來）。
  final _signals = StreamController<bool>.broadcast(sync: true);

  /// 全屏時 Esc 關閉（網頁端 useOverlay 的 onEscape）；焦點放在這裡（鍵盤收起）。
  final _focus = FocusNode(debugLabel: 'dev-viewer');

  /// 出現時淡入（`dialog.dev-viewer` 的 fade-in TapMotion.fast，每次從收起換回來也一樣）。
  late final _fade = AnimationController(vsync: this, duration: TapMotion.fast);
  late final _fadeCurve = CurvedAnimation(parent: _fade, curve: tapEase);

  // ── 標注（PreviewFeedback.tsx；網頁端 DevViewer 的 annotate、stage、bridged、notice、hint、autoBridge） ──

  /// 這個專案勾過「以后打开预览时就加载」：一打開就帶標注腳本，按「标注」不必重新載入。
  late bool _remembered = _rememberedNow();

  /// 「···」裡可以撤回「這個專案以後打開預覽就加載標注」（說明卡上勾的）。
  late bool _autoBridge = _remembered;

  /// 沒有偏好時（元件測試）記住的專案。
  static final _rememberedHere = <String>{};
  static var _hintedHere = false;

  /// 标注：off、先問你（consent）、開著（on）。
  var _annotate = _Annotate.off;

  /// 窄的時候分兩步：先做記號（bar），再寫說明（write）。
  var _step = FeedbackLayout.bar;

  /// 現在這個預覽有沒有標注腳本。
  late bool _bridged = _remembered;

  /// 開標注時重新載入了：寫明回到了哪一頁。
  var _notice = '';

  /// 第一次打開預覽時「标注」下面的說明。
  late bool _hint = widget.onFeedback != null && !(widget.prefs?.annotateHinted ?? _hintedHere);

  /// 預覽裡是 Tap-Code 的登入頁時網址列下面那一條（PreviewLogin）：出來時「标注」的說明先不顯示。
  var _loginBar = false;
  late FeedbackDraftHandle _draft = FeedbackDraftHandle(widget.draftKey ?? devDraftKey('', widget.port));
  late FeedbackBridge _bridge = FeedbackBridge(channel: _channel, draft: _draft);

  /// 「标注」那一顆（說明跟著它）。
  final _annotateLink = LayerLink();

  /// 預覽那一塊與標注面板在排法之間搬（左右、上下、寫說明時藏起預覽）：框不重新建立（票只能用一次）、面板的狀態留著。
  final _stageKey = GlobalKey(debugLabel: 'dev-stage');
  final _panelKey = GlobalKey(debugLabel: 'dev-panel');

  bool _rememberedNow() {
    if (widget.onFeedback == null) return false;
    final project = widget.project;
    final prefs = widget.prefs;
    if (prefs != null) return prefs.bridgeRemembered(project);
    return project != null && _rememberedHere.contains(project);
  }

  void _rememberBridge(String project, bool on) {
    final prefs = widget.prefs;
    if (prefs != null) {
      prefs.setBridgeRemembered(project, on);
    } else if (on) {
      _rememberedHere.add(project);
    } else {
      _rememberedHere.remove(project);
    }
  }

  /// 測試換一份新的（沒有偏好時記在這裡的專案、說明看過沒有）。
  @visibleForTesting
  static void resetMemory() {
    _rememberedHere.clear();
    _hintedHere = false;
  }

  @override
  void initState() {
    super.initState();
    _addressFocus.addListener(() {
      // 失焦就不改了（網頁端 onBlur）。
      if (!_addressFocus.hasFocus && _address != null && mounted) setState(() => _address = null);
    });
    if (!widget.hidden) _shown();
    unawaited(_start());
  }

  @override
  void didUpdateWidget(DevViewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 換了連接埠（預覽開著時又選了另一個）：照新的連接埠重新換票打開（網頁端 effect 照 port 重跑）。
    if (oldWidget.port != widget.port) {
      _origin = null;
      _load = null;
      _error = '';
      _opened = '/';
      _address = null;
      _bridge.dispose();
      _draft.dispose();
      _draft = FeedbackDraftHandle(widget.draftKey ?? devDraftKey('', widget.port));
      _bridge = FeedbackBridge(channel: _channel, draft: _draft);
      _remembered = _rememberedNow();
      _autoBridge = _remembered;
      _bridged = _remembered;
      _annotate = _Annotate.off;
      _step = FeedbackLayout.bar;
      _notice = '';
      unawaited(_start());
    }
    // 會話結束了（沒有輸入卡）：沒有「标注」。
    if (widget.onFeedback == null && _annotate != _Annotate.off) {
      _bridge.stopPicking();
      _annotate = _Annotate.off;
    }
    if (oldWidget.hidden && !widget.hidden) _shown();
    final wasFull = oldWidget.dock == null || !oldWidget.dock!.docked;
    if (_full && !wasFull && !widget.hidden) _takeFocus();
  }

  @override
  void dispose() {
    _bridge.dispose();
    _draft.dispose();
    _addressField.dispose();
    _addressFocus.dispose();
    _focus.dispose();
    _fadeCurve.dispose();
    _fade.dispose();
    unawaited(_signals.close());
    super.dispose();
  }

  bool get _full => widget.dock == null || !widget.dock!.docked;

  void _shown() {
    _fade.forward(from: 0);
    if (_full) _takeFocus();
  }

  /// 全屏時焦點放進預覽（網頁端 useOverlay 的 focus: 'self'）：輸入卡失焦、鍵盤收起，Esc 在這裡收得到。
  void _takeFocus() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !widget.hidden && _full) _focus.requestFocus();
    });
  }

  /// 換一張一次性的票，拿到預覽網址與會打開的那一頁（DevPreview.tsx 的 previewUrl）。[bridge]：這個預覽加標注腳本（要說明是
  /// 從哪個來源打開的，見 file_annotator.dart 的 bridgeHeaders）；[resume]：回到這個連接埠最後打開的那一頁（沒有的話用 path）。
  Future<({String url, String path})> _ticket(String path, {bool bridge = false, bool resume = false}) async {
    final body = {'path': path, 'bridge': bridge, 'resume': resume};
    final route = '/ports/${widget.port}/open';
    final json = bridge
        ? await widget.api.postWith<Map<String, dynamic>>(route, body, bridgeHeaders(widget.api))
        : await widget.api.post<Map<String, dynamic>>(route, body);
    return (url: json['url'] as String? ?? '', path: json['path'] as String? ?? path);
  }

  String _problem(Object error) => switch (error) {
    ApiError(:final message) when message.isNotEmpty => message,
    _ => '无法打开预览',
  };

  Future<void> _start() async {
    if (!webFramesAvailable) return;
    final port = widget.port;
    if (_error.isNotEmpty) setState(() => _error = '');
    try {
      final next = await _ticket('/', bridge: _remembered);
      final src = Uri.tryParse(next.url);
      final origin = previewOrigin(next.url);
      // 等的時候換了連接埠：這一張不算。
      if (!mounted || widget.port != port) return;
      if (src == null || origin == null) {
        setState(() => _error = '无法打开预览');
        return;
      }
      setState(() {
        _error = '';
        _origin = origin;
        _opened = next.path;
        _load = (src: src, n: 0);
      });
      // 記住的專案一打開就帶標注腳本：開始聽它（網頁端 useBridge 的 active）。
      if (_bridged) _bridge.start();
    } catch (error) {
      if (mounted && widget.port == port) setState(() => _error = _problem(error));
    }
  }

  /// 現在這一頁：標注腳本回報的網址（單頁應用換的路由也算），沒有的話是打開的那一頁。
  String get _current {
    final page = _bridge.page;
    return page != null ? previewPathOf(page.url) : _opened;
  }

  void _dismissHint() {
    if (!_hint) return;
    setState(() => _hint = false);
    final prefs = widget.prefs;
    if (prefs != null) {
      prefs.annotateHinted = true;
    } else {
      _hintedHere = true;
    }
  }

  /// 同意開標注（說明卡的「开启标注」）：換一張開了標注的票重新載入，回到這個連接埠最後打開的那一頁，不回首頁。
  Future<void> _startAnnotate() async {
    if (!webFramesAvailable) return;
    final port = widget.port;
    final project = widget.project;
    setState(() {
      // 說明卡上勾了「以后打开预览时就加载」：「···」裡馬上有撤回的那一項。
      _error = '';
      _autoBridge = widget.onFeedback != null && project != null && _rememberedNow();
      _annotate = _Annotate.on;
      _step = FeedbackLayout.bar;
    });
    try {
      final next = await _ticket(_current, bridge: true, resume: true);
      final src = Uri.tryParse(next.url);
      if (!mounted || widget.port != port) return;
      if (src == null) throw const ApiError('无法开启标注', 0);
      setState(() {
        _opened = next.path;
        _bridged = true;
        _notice = '开启标注重新载入了预览，回到 ${next.path}。';
        _load = (src: src, n: (_load?.n ?? 0) + 1);
      });
      _bridge.start();
    } catch (error) {
      if (!mounted || widget.port != port) return;
      setState(() {
        _annotate = _Annotate.off;
        _error = switch (error) {
          ApiError(:final message) when message.isNotEmpty => message,
          _ => '无法开启标注',
        };
      });
    }
  }

  void _toggleAnnotate() {
    _dismissHint();
    if (_annotate != _Annotate.off) {
      _bridge.stopPicking();
      setState(() => _annotate = _Annotate.off);
      return;
    }
    setState(() {
      _step = FeedbackLayout.bar;
      _annotate = _bridged ? _Annotate.on : _Annotate.consent;
    });
  }

  /// 撤回「這個專案以後打開預覽就加載標注」（開的時候還是在說明卡上勾）。
  void _stopAutoBridge() {
    final project = widget.project;
    if (project == null) return;
    _rememberBridge(project, false);
    setState(() => _autoBridge = false);
  }

  /// 放進輸入卡（網頁端 DevViewer 給 FeedbackPanel 的 onSend）：放好了收起標注。
  Future<bool> _sendFeedback(ComposerFeedback feedback) async {
    final send = widget.onFeedback;
    if (send == null) return false;
    final sent = await send(feedback);
    if (sent && mounted) {
      _bridge.stopPicking();
      setState(() {
        _annotate = _Annotate.off;
        _step = FeedbackLayout.bar;
        _notice = '';
      });
    }
    return sent;
  }

  /// 換頁（重新加载、網址列）：每次換一張新票再進來（Tap-Code 這邊直接改框的網址會被後端擋，見 devproxy.rs 的 embedded）。
  Future<void> _go(String path) async {
    if (!webFramesAvailable) return;
    if (_origin == null) {
      await _start();
      return;
    }
    final port = widget.port;
    setState(() {
      _opened = path;
      _error = '';
    });
    try {
      final next = await _ticket(path, bridge: _bridged);
      final src = Uri.tryParse(next.url);
      if (!mounted || src == null || widget.port != port) return;
      setState(() {
        _error = '';
        _load = (src: src, n: (_load?.n ?? 0) + 1);
      });
    } catch (error) {
      if (mounted && widget.port == port) setState(() => _error = _problem(error));
    }
  }

  /// 重新加载：留在這一頁（標注腳本回報的那一頁），載入好之後捲回原處；錯誤態也可直接解鎖重試。
  void _reload() {
    if (!webFramesAvailable) return;
    if (_error.isNotEmpty) setState(() => _error = '');
    if (_origin == null) {
      unawaited(_start());
      return;
    }
    _bridge.keepScroll();
    unawaited(_go(_current));
  }

  /// 頂層 Esc 分層退出：改網址 → 標注說明卡 → 取元素工具 → 寫說明步 → 標注面板 → 關閉預覽。
  void _handleEscape() {
    if (_address != null) {
      _cancelAddress();
      return;
    }
    if (_annotate == _Annotate.consent) {
      setState(() => _annotate = _Annotate.off);
      return;
    }
    if (_annotate == _Annotate.on) {
      if (_bridge.tool != null) {
        _bridge.stopPicking();
        return;
      }
      if (_step == FeedbackLayout.write) {
        setState(() => _step = FeedbackLayout.bar);
        return;
      }
      _bridge.stopPicking();
      setState(() => _annotate = _Annotate.off);
      return;
    }
    widget.onClose();
  }

  void _togglePhone() => setState(() => _phone = !_phone);

  void _editAddress() {
    final current = _current;
    _addressField.value = TextEditingValue(
      text: current,
      selection: TextSelection.collapsed(offset: current.length),
    );
    setState(() => _address = current);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _addressFocus.requestFocus();
    });
  }

  void _submitAddress() {
    final text = _addressField.text;
    setState(() => _address = null);
    unawaited(_go(typedPath(text, _origin)));
  }

  void _cancelAddress() {
    setState(() => _address = null);
    if (_full) _focus.requestFocus();
  }

  void _message(Map<String, Object?> data) {
    if (bridgeMessage(data)) {
      _bridge.handle(data);
      // 網址列照標注腳本回報的那一頁。
      if (mounted) setState(() {});
      return;
    }
    final signal = loginPageSignal(data);
    if (signal != null && !_signals.isClosed) _signals.add(signal);
  }

  /// 「不再自动加载标注」（記住過這個專案時才有；網頁端的 bridge 那一項）。
  MenuEntry _bridgeItem({required bool separated}) => MenuEntry(
    id: 'bridge',
    label: '不再自动加载标注',
    icon: TapIcon.shieldOff,
    hint: '这个项目',
    separated: separated,
    run: _stopAutoBridge,
  );

  /// 窄的時候收進「···」的操作（網頁端 menuItems）。
  List<MenuEntry> _menuItems() {
    final dock = widget.dock;
    final docked = dock?.docked ?? false;
    return [
      if (_load != null || _error.isNotEmpty)
        MenuEntry(id: 'reload', label: '重新加载', icon: TapIcon.rotateCw, run: _reload),
      if (!widget.mobile)
        MenuEntry(
          id: 'phone',
          label: _phone ? '铺满' : '手机尺寸',
          icon: _phone ? TapIcon.monitor : TapIcon.smartphone,
          run: _togglePhone,
        ),
      if (dock != null && dock.canDock)
        MenuEntry(
          id: 'mode',
          label: docked ? '全屏预览' : '停靠到右侧',
          icon: docked ? TapIcon.maximize2 : TapIcon.panelRight,
          run: () => dock.onPrefer(!docked),
        ),
      if (_autoBridge) _bridgeItem(separated: true),
      MenuEntry(id: 'close', label: '关闭预览', icon: TapIcon.x, hint: '页面不保留', separated: true, run: widget.onClose),
    ];
  }

  /// 「···」：在按鈕右緣往左 196、下面 4 打開（網頁端的 `rect.right - 196`），右邊放不下時貼著畫面右緣。寬的時候只有
  /// 「不再自动加载标注」（[compact] 是 false）。
  void _openMore(BuildContext button, {bool compact = true}) {
    if (_more) return;
    final rect = overlayRect(button);
    final k = cssPx(context);
    setState(() => _more = true);
    showContextMenu(
      button,
      x: rect.right - 196 * k,
      y: rect.bottom + 4 * k,
      flipY: rect.top - 4 * k,
      dropdown: true,
      items: compact ? _menuItems() : [_bridgeItem(separated: false)],
      onClose: () {
        if (mounted) setState(() => _more = false);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final dock = widget.dock;
    final docked = dock?.docked ?? false;
    final load = _load;
    final body = LayoutBuilder(
      builder: (context, box) {
        // 量預覽的寬度（CSS 像素）：放不下上面一列時收起次要的操作（COMPACT_BAR）；放不下右邊的標注面板時改成上下兩步
        // （SIDE_PANEL）。
        final compact = widget.mobile || box.maxWidth / k < previewCompactBar;
        final stacked = widget.mobile || box.maxWidth / k < feedbackSidePanel;
        final column = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _bar(context, compact: compact),
            if (load != null && _error.isEmpty)
              PreviewLogin(
                key: ValueKey((widget.port, load.n)),
                api: widget.api,
                port: widget.port,
                channel: _channel,
                signals: _signals.stream,
                onShown: (shown) {
                  if (mounted && _loginBar != shown) setState(() => _loginBar = shown);
                },
              ),
            Expanded(child: _body(context, box, stacked: stacked)),
          ],
        );
        final hint = _hint && widget.onFeedback != null && load != null && !_loginBar;
        if (!hint) return column;
        // 「标注」下面冒出的一句說明（`.dev-hint`：按鈕下面 8、右緣對齊）。
        return Stack(
          children: [
            Positioned.fill(child: column),
            Positioned(
              left: 0,
              top: 0,
              child: CompositedTransformFollower(
                link: _annotateLink,
                showWhenUnlinked: false,
                targetAnchor: Alignment.bottomRight,
                followerAnchor: Alignment.topRight,
                offset: Offset(0, 8 * k),
                child: AnnotateHint(onDismiss: _dismissHint),
              ),
            ),
          ],
        );
      },
    );
    final full = !docked;
    final page = Semantics(
      container: true,
      explicitChildNodes: true,
      label: '预览 ${widget.port} 端口',
      child: DecoratedBox(
        // 全屏與停靠的底都是 --surface（`dialog.dev-viewer`）；停靠時左邊一條框線。
        decoration: BoxDecoration(
          color: c.surface,
          border: docked
              ? Border(
                  left: BorderSide(color: c.border, width: k),
                )
              : null,
        ),
        child: Padding(
          padding: EdgeInsets.only(left: docked ? k : 0),
          child: body,
        ),
      ),
    );
    // 全屏：鍵盤打開時整頁在鍵盤上面（網頁端照可視範圍的高 --vv-height），Esc 分層退出，擋住後面（aria-modal）。停靠時這幾層照樣
    // 包著、不作用：樹的形狀不變，停靠與全屏之間搬過去時框不重新建立。
    final viewer = RouteBackScope(
      active: full && !widget.hidden,
      onPop: _handleEscape,
      child: CallbackShortcuts(
        bindings: full
            ? {const SingleActivator(LogicalKeyboardKey.escape): _handleEscape}
            : const <ShortcutActivator, VoidCallback>{},
        child: Focus(
          focusNode: _focus,
          canRequestFocus: full,
          child: Padding(
            padding: EdgeInsets.only(bottom: full ? MediaQuery.viewInsetsOf(context).bottom : 0),
            child: Builder(
              builder: (context) =>
                  BlockSemantics(blocking: full && (kIsWeb || FloatPortal.dockedOf(context)), child: page),
            ),
          ),
        ),
      ),
    );
    return Offstage(
      offstage: widget.hidden,
      child: TickerMode(
        enabled: !widget.hidden,
        child: FadeTransition(opacity: _fadeCurve, child: viewer),
      ),
    );
  }

  /// 上面一列（`.dev-bar`）。
  Widget _bar(BuildContext context, {required bool compact}) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final padding = MediaQuery.paddingOf(context);
    final dock = widget.dock;
    final docked = dock?.docked ?? false;
    final load = _load;
    // 手機、觸控的按鈕大一點（44），電腦 36（`.dev-icon`；`@media (max-width: 767px), (pointer: coarse)`）。
    final big = widget.mobile || UiScale.touchOf(context);
    final hideLabel = docked ? '收起预览' : '回到对话';
    final modeLabel = docked ? '全屏预览' : '停靠到右侧';
    final children = <Widget>[
      if (compact)
        // 窄的時候最左邊是「返回对话」（預覽留著）；停靠著時只有圖示。真的關掉在「···」裡。
        docked
            ? DevIcon(icon: TapIcon.panelRightClose, size: 18, label: hideLabel, big: big, onTap: widget.onHide)
            : DevIcon(
                icon: TapIcon.chevronLeft,
                size: 20,
                label: hideLabel,
                text: '返回对话',
                back: true,
                big: big,
                onTap: widget.onHide,
              )
      else
        DevIcon(icon: TapIcon.x, size: 18, label: '关闭预览', tip: '关闭预览（不保留页面状态）', big: big, onTap: widget.onClose),
      Expanded(child: _addressBar(context, compact: compact)),
      if (widget.onFeedback != null)
        CompositedTransformTarget(
          link: _annotateLink,
          child: DevIcon(
            icon: TapIcon.mousePointerClick,
            size: 17,
            label: '标注',
            text: '标注',
            on: _annotate != _Annotate.off,
            big: big,
            onTap: load == null ? null : _toggleAnnotate,
          ),
        ),
      if (compact)
        Builder(
          builder: (button) => DevIcon(
            icon: TapIcon.ellipsis,
            size: 18,
            label: '更多操作',
            on: _more,
            big: big,
            onTap: () => _openMore(button),
          ),
        )
      else ...[
        if (!widget.mobile)
          DevIcon(
            icon: _phone ? TapIcon.monitor : TapIcon.smartphone,
            size: 17,
            label: _phone ? '铺满' : '手机尺寸',
            tip: _phone ? '铺满' : '手机尺寸',
            on: _phone,
            big: big,
            onTap: _togglePhone,
          ),
        DevIcon(
          icon: TapIcon.rotateCw,
          size: 17,
          label: '重新加载',
          tip: '重新加载',
          big: big,
          onTap: load == null && _error.isEmpty ? null : _reload,
        ),
        DevIcon(
          icon: docked ? TapIcon.panelRightClose : TapIcon.minimize2,
          size: 17,
          label: hideLabel,
          tip: docked ? '收起预览（保留状态）' : '回到对话（保留状态）',
          big: big,
          onTap: widget.onHide,
        ),
        // 記住過這個專案時多一顆「···」，裡面只有「不再自动加载标注」。
        if (_autoBridge)
          Builder(
            builder: (button) => DevIcon(
              icon: TapIcon.ellipsis,
              size: 18,
              label: '更多操作',
              tip: '更多操作',
              on: _more,
              big: big,
              onTap: () => _openMore(button, compact: false),
            ),
          ),
        if (dock != null && dock.canDock)
          DevIcon(
            icon: docked ? TapIcon.maximize2 : TapIcon.panelRight,
            size: 17,
            label: modeLabel,
            tip: modeLabel,
            big: big,
            onTap: () => dock.onPrefer(!docked),
          ),
      ],
    ];
    return Container(
      // `.dev-bar`：上 max(6, 安全區)、左右 max(8, 安全區)、下 6，間隔 4，底下一條框線，底色 --bg。
      padding: EdgeInsets.fromLTRB(
        _max(8 * k, padding.left),
        _max(6 * k, padding.top),
        _max(8 * k, padding.right),
        6 * k,
      ),
      decoration: BoxDecoration(
        color: c.bg,
        border: Border(
          bottom: BorderSide(color: c.border, width: k),
        ),
      ),
      child: Row(spacing: 4 * k, children: children),
    );
  }

  static double _max(double a, double b) => a > b ? a : b;

  /// 網址列那一行字的高（12.5u 的 1.5 倍；Flutter 的行高取整數，直接給高才跟網頁端一樣：電腦 28.8、手機 27.4 高）。
  static const _line = 17.4107;

  /// 網址列（`.dev-address`）：主機淡一點（窄的時候不寫）、路徑是重點；點了改路徑（只能換預覽自己的頁面）。
  Widget _addressBar(BuildContext context, {required bool compact}) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final origin = _origin;
    final style = TapText.mono(11.6071, height: 17.4107, color: c.fg2);
    final radius = BorderRadius.circular(TapSizes.radiusSm * k);
    if (_address != null) {
      // `.dev-address-form .dev-address`：字靠左，外面一圈 2 的品牌色。
      return Padding(
        padding: EdgeInsets.symmetric(horizontal: 6 * k),
        child: CallbackShortcuts(
          bindings: {const SingleActivator(LogicalKeyboardKey.escape): _cancelAddress},
          child: Semantics(
            label: '页面地址（路径）',
            textField: true,
            child: Container(
              padding: EdgeInsets.symmetric(vertical: 5 * k, horizontal: 10 * k),
              decoration: BoxDecoration(
                color: c.muted,
                borderRadius: radius,
                border: Border.all(color: c.brand.withValues(alpha: 0.45), width: k),
                boxShadow: [BoxShadow(color: c.brand.withValues(alpha: 0.12), spreadRadius: 3 * k)],
              ),
              child: SizedBox(
                height: _line,
                child: CupertinoTextField(
                  cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                  controller: _addressField,
                  focusNode: _addressFocus,
                  decoration: null,
                  padding: EdgeInsets.zero,
                  style: style,
                  cursorColor: c.brand,
                  maxLines: 1,
                  autocorrect: false,
                  enableSuggestions: false,
                  keyboardType: TextInputType.url,
                  textInputAction: TextInputAction.go,
                  onSubmitted: (_) => _submitAddress(),
                ),
              ),
            ),
          ),
        ),
      );
    }
    final host = origin == null ? ':${widget.port}' : previewHost(origin);
    final current = _current;
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: 6 * k),
      child: FocusTap(
        onTap: origin == null ? null : _editAddress,
        radius: TapSizes.radiusSm * k,
        unit: k,
        child: Semantics(
          button: true,
          container: true,
          enabled: origin != null,
          label: '预览地址 $current，点一下改地址',
          excludeSemantics: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: origin == null ? null : _editAddress,
            child: Container(
              padding: EdgeInsets.symmetric(vertical: 4 * k, horizontal: 9 * k),
              decoration: BoxDecoration(
                color: c.muted,
                border: Border.all(color: c.border, width: k),
                borderRadius: radius,
              ),
              child: SizedBox(
                height: _line,
                child: LayoutBuilder(
                  builder: (context, box) {
                    final path = Text(
                      current,
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      style: style.copyWith(color: c.fg),
                    );
                    if (compact) return Center(child: path);
                    // 主機可以縮（省略號），路徑最多佔七成（`.dev-host`、`.dev-path`）。
                    return Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Flexible(
                          child: Text(
                            host,
                            maxLines: 1,
                            softWrap: false,
                            overflow: TextOverflow.ellipsis,
                            style: style.copyWith(color: c.mutedFg),
                          ),
                        ),
                        ConstrainedBox(
                          constraints: BoxConstraints(maxWidth: box.maxWidth * 0.7),
                          child: path,
                        ),
                      ],
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 預覽與標注面板（`.dev-body`）：開了標注時電腦上面板在右邊一欄，窄的時候在下面、分兩步（寫說明時預覽藏起來，不卸掉）。
  Widget _body(BuildContext context, BoxConstraints outer, {required bool stacked}) {
    final stage = KeyedSubtree(
      key: _stageKey,
      child: Stack(
        fit: StackFit.expand,
        children: [
          _stage(context, outer),
          if (_annotate == _Annotate.consent && widget.onFeedback != null)
            FeedbackConsent(
              remember: widget.project == null ? null : (on) => _rememberBridge(widget.project!, on),
              onAccept: () => unawaited(_startAnnotate()),
              onCancel: () => setState(() => _annotate = _Annotate.off),
            ),
        ],
      ),
    );
    final panel = _annotate == _Annotate.on && widget.onFeedback != null
        ? KeyedSubtree(
            key: _panelKey,
            child: FeedbackPanel(
              bridge: _bridge,
              phone: _phone || widget.mobile,
              layout: stacked ? _step : FeedbackLayout.side,
              notice: _notice,
              onStage: (step) => setState(() => _step = step),
              onClose: () {
                _bridge.stopPicking();
                setState(() => _annotate = _Annotate.off);
              },
              onSend: _sendFeedback,
            ),
          )
        : null;
    if (panel == null) return stage;
    if (!stacked) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: stage),
          panel,
        ],
      );
    }
    final writing = _step == FeedbackLayout.write;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: Stack(
            fit: StackFit.expand,
            children: [
              Offstage(offstage: writing, child: stage),
              if (writing) panel,
            ],
          ),
        ),
        if (!writing) panel,
      ],
    );
  }

  /// 預覽那一塊（`.dev-stage`）：讀取中、打不開的說明，或框；手機尺寸時是一支 390×844 的手機框（置中，四周 18）。
  Widget _stage(BuildContext context, BoxConstraints outer) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    if (!webFramesAvailable) {
      final text = TapText.sans(12.0714, height: 18.1071, color: c.mutedFg);
      return Center(
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: 16 * k),
          child: Text('本机暂不支持在应用内预览网页。', textAlign: TextAlign.center, style: text),
        ),
      );
    }
    final load = _load;
    if (_error.isNotEmpty || load == null) {
      final text = TapText.sans(12.0714, height: 18.1071, color: c.mutedFg);
      return Center(
        child: _error.isNotEmpty
            ? Padding(
                padding: EdgeInsets.symmetric(horizontal: 16 * k),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 12 * k,
                  children: [
                    Text(_error, textAlign: TextAlign.center, style: text),
                    TapButton(label: '重试', icon: TapIcon.rotateCw, small: true, onPressed: _reload),
                  ],
                ),
              )
            : Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 8 * k,
                children: [
                  Spinner(size: 16 * k, color: c.mutedFg),
                  Text('正在打开…', style: text),
                ],
              ),
      );
    }
    final frame = WebFrame(
      key: ValueKey((widget.port, load.n)),
      url: load.src,
      sandboxed: false,
      title: '开发服务器 ${widget.port}',
      dev: true,
      channel: _channel,
      onMessage: _message,
      // 開了標注：外殼頁放在 Tap-Code 的來源（標注腳本只跟它說話），iframe 每次載入完問一次標注腳本在不在。
      bridge: _bridged,
      shellOrigin: _bridged ? bridgeShellOrigin(widget.api) : null,
      onLoad: _bridged ? _bridge.hello : () {},
      onError: (message) {
        if (mounted) setState(() => _error = message.isEmpty ? '载入失败' : '载入失败：$message');
      },
    );
    if (!_phone) return ColoredBox(color: const Color(0xffffffff), child: frame);
    return LayoutBuilder(
      builder: (context, box) {
        // `.dev-stage.is-phone`：四周 18；框 390 寬、高 min(844, 撐滿)，圓角 radius-xl × 28/16，細邊框配浮層陰影。
        final pad = 18 * k;
        final width = 390 * k;
        final height = (box.maxHeight - pad * 2).clamp(0.0, 844 * k);
        final radius = BorderRadius.circular(TapSizes.radiusXl * 28 / 16 * k);
        final phone = Container(
          width: width,
          height: height,
          decoration: BoxDecoration(
            color: const Color(0xffffffff),
            border: Border.all(color: c.borderStrong, width: 2 * k, strokeAlign: BorderSide.strokeAlignOutside),
            borderRadius: radius,
            boxShadow: scaledShadows(theme.shadows.shadowOverlay, k),
          ),
          child: ClipRRect(borderRadius: radius, child: frame),
        );
        final room = box.maxWidth - pad * 2;
        // 放不下時左右捲（`overflow: auto`）。
        return Padding(
          padding: EdgeInsets.all(pad),
          child: room >= width
              ? Center(child: phone)
              : SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Center(child: phone),
                ),
        );
      },
    );
  }
}

/// 上面一列的按鈕（`.dev-icon`）：36 見方（手機、觸控 44），說明灰的圖示；滑鼠移上去、開著（`is-on`）時淡灰底、主要字色；
/// 按不下時淡（0.4）。有 [text] 的寬照內容：「返回对话」（`.is-text.is-back`：箭頭貼左邊、後面寫字，左 2 右 8）、「标注」
/// （`.is-text`：左右 10，圖示與字隔 4）。
class DevIcon extends StatefulWidget {
  const DevIcon({
    super.key,
    required this.icon,
    required this.size,
    required this.label,
    required this.onTap,
    this.tip,
    this.text,
    this.back = false,
    this.on = false,
    this.big = false,
  });

  final TapIcon icon;

  /// 圖示的大小（CSS 像素：X 與「···」18、其他 17、返回的箭頭 20）。
  final double size;
  final String label;
  final String? tip;
  final VoidCallback? onTap;
  final String? text;
  final bool back;
  final bool on;
  final bool big;

  @override
  State<DevIcon> createState() => _DevIconState();
}

class _DevIconState extends State<DevIcon> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final enabled = widget.onTap != null;
    // 滑過的樣子只給滑鼠（觸控點過不留著）。
    final lit = widget.on || (_hover && enabled && !UiScale.touchOf(context));
    final color = lit ? c.fg : c.fg2;
    final side = (widget.big ? 44.0 : 36.0) * k;
    final text = widget.text;
    final content = text == null
        ? Center(
            child: TapIconView(widget.icon, size: widget.size * k, color: color),
          )
        : Row(
            mainAxisSize: MainAxisSize.min,
            // 「返回对话」箭頭貼著字；「标注」（`.dev-icon.is-text`）圖示與字隔 4。
            spacing: widget.back ? 0 : 4 * k,
            children: [
              TapIconView(widget.icon, size: widget.size * k, color: color),
              Text(text, maxLines: 1, softWrap: false, style: TapText.sans(12.0714, height: 18.1071, color: color)),
            ],
          );
    final button = FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * 9 / 8 * k,
      unit: k,
      child: Semantics(
        button: true,
        container: true,
        enabled: enabled,
        label: widget.label,
        hint: widget.tip,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: Opacity(
              opacity: enabled ? 1 : 0.4,
              child: AnimatedContainer(
                duration: TapMotion.fast,
                width: text == null ? side : null,
                height: side,
                // 返回那一顆：左 2、右 8（`.dev-icon.is-back`）。
                padding: text == null
                    ? null
                    : widget.back
                    ? EdgeInsets.fromLTRB(2 * k, 0, 8 * k, 0)
                    : EdgeInsets.symmetric(horizontal: 10 * k),
                decoration: BoxDecoration(
                  color: lit ? c.muted : const Color(0x00000000),
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * 9 / 8 * k),
                ),
                child: content,
              ),
            ),
          ),
        ),
      ),
    );
    final tip = widget.tip;
    if (tip == null || tip.isEmpty) return button;
    return TitleTip(message: tip, child: button);
  }
}

/// 預覽裡的 Tap-Code 登入頁那一條（PreviewLogin.tsx）：預覽裡是 Tap-Code 的登入頁時（它跟外面說「這裡是登入頁」），網址列
/// 下面冒出「用这里的登录」。按了才開一個配對，連同鑰匙只交給預覽的來源；它認領之後照鑰匙核對是它（核對數字一樣）才自動
/// 允許，給預覽一台自己的設備（「开发预览 :5173」，7 天）。這個連接埠以前給預覽的、已經過期的那幾台一起收掉。
class PreviewLogin extends StatefulWidget {
  const PreviewLogin({
    super.key,
    required this.api,
    required this.port,
    required this.channel,
    required this.signals,
    this.onShown,
  });

  final Api api;
  final int port;

  /// 交給預覽的頁面（只送給預覽的來源）。
  final FrameChannel channel;

  /// 預覽裡的登入頁說的「在」（true）與「不在了」（false）。
  final Stream<bool> signals;

  /// 這一條出來、收起了（網頁端的 onShown：出來時「标注」的說明先不顯示）。
  final ValueChanged<bool>? onShown;

  @override
  State<PreviewLogin> createState() => _PreviewLoginState();
}

/// 這一條的樣子：offer（「用这里的登录」）、busy（正在登录）、done（登录好了）、failed（没能登录）。
enum _Phase { offer, busy, done, failed }

class _PreviewLoginState extends State<PreviewLogin> {
  ({_Phase phase, String text})? _state;

  /// 預覽裡現在是不是登入頁（它最後說的）。
  var _here = false;
  StreamSubscription<bool>? _listen;
  Timer? _settle;

  /// 交出配對之後最多等它認領這麼久（平常一秒內就認領了）與多久看一次。
  static const _claimWindow = Duration(seconds: 15);
  static const _claimPoll = Duration(milliseconds: 600);

  @override
  void initState() {
    super.initState();
    _listen = widget.signals.listen(_signal);
  }

  @override
  void dispose() {
    unawaited(_listen?.cancel());
    _settle?.cancel();
    // 換頁、關掉時這一條收起了：告訴預覽頁（不在拆掉的這一格裡改它）。
    final shown = widget.onShown;
    if (_reported && shown != null) WidgetsBinding.instance.addPostFrameCallback((_) => shown(false));
    super.dispose();
  }

  /// 上次告訴預覽頁的（這一條出來了沒有）。
  var _reported = false;

  void _report() {
    final shown = _state != null;
    if (shown == _reported) return;
    _reported = shown;
    widget.onShown?.call(shown);
  }

  /// 預覽裡的登入頁說它在、不在了（登入了、換頁了）。正在登入、剛登入好的時候不理。
  void _signal(bool here) {
    _here = here;
    final current = _state;
    if (current != null && (current.phase == _Phase.busy || current.phase == _Phase.done)) return;
    setState(() => _state = here ? (current ?? (phase: _Phase.offer, text: '')) : null);
    _report();
  }

  void _set(({_Phase phase, String text})? next) {
    if (!mounted) return;
    setState(() => _state = next);
    _report();
    _settle?.cancel();
    // 登入好了說一聲，過一會兒自己收起（那時又是登入頁的話，例如在預覽裡退出了，換回「用这里的登录」）。
    if (next?.phase == _Phase.done) {
      _settle = Timer(const Duration(seconds: 6), () {
        if (!mounted) return;
        setState(() => _state = _here ? (phase: _Phase.offer, text: '') : null);
        _report();
      });
    }
  }

  String _message(Object failure) => switch (failure) {
    ApiError(:final message) when message.isNotEmpty => message,
    String text when text.isNotEmpty => text,
    _ => '登录失败',
  };

  Future<void> _login() async {
    if (!widget.channel.attached) return;
    final api = widget.api;
    _set((phase: _Phase.busy, text: ''));
    String? open;
    try {
      final phone = MediaQuery.sizeOf(context).shortestSide < 600;
      final key = PairingKey.create();
      final opened = await api.post<Map<String, dynamic>>('/pairings', {'by': deviceName(phone: phone)});
      final id = opened['id'] as String? ?? '';
      open = id;
      // 只送給預覽的來源：框裡換成別的網站就收不到。
      widget.channel.post(pairIntoMessage(opened['code'] as String? ?? '', key.secret));
      final until = DateTime.now().add(_claimWindow);
      for (;;) {
        await Future<void>.delayed(_claimPoll);
        if (!mounted) return;
        final status = await api.get<Map<String, dynamic>>('/pairings/${Uri.encodeComponent(id)}');
        final claim = status['claim'];
        if (status['state'] == 'claimed' && claim is Map) {
          // 不是交出去的那把鑰匙認領的：不給。
          if (claim['check'] != key.check) {
            await api.post<Object?>('/pairings/${Uri.encodeComponent(id)}/reject', {}).catchError((_) => null);
            open = null;
            throw '有别的设备先认领了这次登录，已经拒绝；再试一次';
          }
          final approved = await api.post<Map<String, dynamic>>('/pairings/${Uri.encodeComponent(id)}/approve', {
            'name': previewDeviceName(widget.port),
            'validDays': previewLoginDays,
          });
          open = null;
          unawaited(_revokeStale(approved['name'] as String? ?? '', approved['token'] as String? ?? ''));
          _set((phase: _Phase.done, text: approved['name'] as String? ?? previewDeviceName(widget.port)));
          return;
        }
        if (status['state'] != 'waiting') throw '这次登录已经失效，再试一次';
        if (DateTime.now().isAfter(until)) {
          throw '预览里的 Tap-Code 没有来认领：它连的多半是另一个 Tap-Code 执行内核，这里的登录只对同一个执行内核有效';
        }
      }
    } catch (failure) {
      _set((phase: _Phase.failed, text: _message(failure)));
    } finally {
      // 沒有允許的配對收掉（失敗了、關掉預覽了）。
      final left = open;
      if (left != null) {
        unawaited(api.delete<Object?>('/pairings/${Uri.encodeComponent(left)}').catchError((_) => null));
      }
    }
  }

  /// 這個連接埠以前給預覽、已經過期的那幾台收掉（還能用的不動）。
  Future<void> _revokeStale(String name, String keep) async {
    try {
      final tokens = await widget.api.get<List<dynamic>>('/tokens');
      final stale = staleLogins<Map>(
        [
          for (final item in tokens)
            if (item is Map) item,
        ],
        name,
        keep,
        now: DateTime.now().millisecondsSinceEpoch,
        id: (item) => item['id'] as String? ?? '',
        label: (item) => item['label'] as String? ?? '',
        expiresAt: (item) => (item['expiresAt'] as num?)?.toInt(),
      );
      for (final item in stale) {
        await widget.api
            .delete<Object?>('/tokens/${Uri.encodeComponent(item['id'] as String)}')
            .catchError((_) => null);
      }
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final state = _state;
    if (state == null) return const SizedBox.shrink();
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final padding = MediaQuery.paddingOf(context);
    final phase = state.phase;
    final title = switch (phase) {
      _Phase.offer => '预览里是 Tap-Code 的登录页',
      _Phase.busy => '正在登录预览里的 Tap-Code…',
      _Phase.done => '预览里的 Tap-Code 登录好了',
      _Phase.failed => '没能登录预览里的 Tap-Code',
    };
    final note = switch (phase) {
      _Phase.offer => '不用凭据，预览得到自己的一台设备，$previewLoginDays 天有效',
      _Phase.busy => '把一次性的配对交给预览，它认领之后这里自动允许',
      _Phase.done => '设备「${state.text}」，$previewLoginDays 天后要再登录一次；在「设置 → 设备与登录」里可以退出',
      _Phase.failed => state.text,
    };
    final closeLabel = phase == _Phase.offer ? '不用了' : '关闭';
    return Semantics(
      container: true,
      liveRegion: true,
      explicitChildNodes: true,
      child: Container(
        // `.dev-login`：上下 8、左 max(12, 安全區)、右 max(8, 安全區)，間隔 10；底色是品牌色薄染，底下一條帶品牌色的線。
        padding: EdgeInsets.fromLTRB(
          padding.left > 12 * k ? padding.left : 12 * k,
          8 * k,
          padding.right > 8 * k ? padding.right : 8 * k,
          8 * k,
        ),
        decoration: BoxDecoration(
          color: phase == _Phase.failed ? mix(c.destructive, 0.08, c.bg) : mix(c.brandSoft, 0.7, c.bg),
          border: Border(
            bottom: BorderSide(color: mix(phase == _Phase.failed ? c.destructive : c.brand, 0.28, c.border), width: k),
          ),
        ),
        child: Row(
          spacing: 10 * k,
          children: [
            if (phase == _Phase.busy)
              Spinner(size: 15 * k, color: c.brand, stroke: 1.75)
            else
              TapIconView(TapIcon.keyRound, size: 15 * k, color: phase == _Phase.failed ? c.destructive : c.brand),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: k,
                children: [
                  Text(
                    title,
                    style: TapText.sans(
                      12.0714,
                      height: 18.1071,
                      weight: FontWeight.w600,
                      color: phase == _Phase.failed ? c.destructive : c.fg,
                    ),
                  ),
                  Text(note, style: TapText.sans(11.1429, height: 16.1571, color: c.fg2)),
                ],
              ),
            ),
            if (phase == _Phase.offer || phase == _Phase.failed)
              TapButton(
                label: phase == _Phase.offer ? '用这里的登录' : '再试一次',
                small: true,
                primary: true,
                onPressed: () => unawaited(_login()),
              ),
            if (phase != _Phase.busy) _LoginClose(label: closeLabel, onTap: () => _set(null)),
          ],
        ),
      ),
    );
  }
}

/// 那一條最右邊的「×」（`.dev-login-close`：30 見方、圓角 radius-sm，說明灰；滑鼠移上去淡灰底、主要字色）。
class _LoginClose extends StatefulWidget {
  const _LoginClose({required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  State<_LoginClose> createState() => _LoginCloseState();
}

class _LoginCloseState extends State<_LoginClose> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    // 網頁端 `.dev-login-close:hover` 沒有限定滑鼠；App 照其他按鈕只給滑鼠。
    final lit = _hover && !UiScale.touchOf(context);
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * k,
      unit: k,
      child: Semantics(
        button: true,
        container: true,
        label: widget.label,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: Container(
              width: 30 * k,
              height: 30 * k,
              decoration: BoxDecoration(
                color: lit ? c.muted : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: Center(
                child: TapIconView(TapIcon.x, size: 15 * k, color: lit ? c.fg : c.mutedFg),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 标注的三種狀態（網頁端 DevViewer 的 annotate）。
enum _Annotate { off, consent, on }
