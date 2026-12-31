// HTML 檔的標注：對應 web/src/FileAnnotator.tsx（`dialog.dev-viewer.file-annotator`，數字照 app/tool/spec/annotate.mjs 量的）。
// CLI 寫出來的網頁（右側欄「文件」與手機預覽那一頁的「标注」、對話裡寫出網頁那一步的「标注」）也能點元素、框一塊、手繪，每處寫
// 一句，附上畫好記號的截圖與頁面報錯，放進輸入卡（跟開發伺服器預覽的標注同一套，見 preview_feedback.dart）。
// 網頁在沙盒裡（不透明來源）：換一個開了標注的預覽網址（`POST /sessions/{id}/preview` 帶 `bridge: true`），後端在網頁的
// <head> 最前面加進標注腳本（server/src/preview.rs），它只用 postMessage 跟打開它的上一層說話：網頁版的上一層就是 App 的頁面；
// 原生版先載一頁只有一個 iframe 的外殼頁（放在 Tap-Code 的來源，請求的 Origin 也寫它，見 platform/frame_native.dart）。
// 全屏打開：電腦上標注面板在右邊一欄，窄的時候在下面、分兩步（先做記號，「下一步」再寫說明）。草稿照檔案存在這台裝置，
// 關掉再打開都還在。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../api/models.dart' show Json;
import '../../logic/files.dart' show relayPath;
import '../../logic/preview_feedback.dart';
import '../../state/feedback_bridge.dart';
import '../../state/feedback_drafts.dart';
import '../../state/workspace.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart' show Spinner;
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/title_tip.dart';
import '../../ui/ui_scale.dart';
import '../../ui/web_frame.dart';
import 'preview_feedback.dart';

/// 開了標注的預覽要說明是從哪個來源打開的（後端照請求的 Origin 決定標注腳本只跟誰說話，見 server/src/devproxy.rs 的
/// `origin_of`）：原生版是 App 連的那台的來源（外殼頁放在那裡）；網頁版由瀏覽器自己帶（iframe 就在 App 的頁面裡）。
Map<String, String> bridgeHeaders(Api api) => kIsWeb ? const {} : {'Origin': Uri.parse(api.address).origin};

/// 原生的外殼頁放在哪個來源（開了標注時）：App 連的那台的來源，跟 [bridgeHeaders] 的 Origin 一樣。
String bridgeShellOrigin(Api api) => Uri.parse(api.address).origin;

/// 全屏打開 HTML 檔的標注（`dialog.dev-viewer` 的 fade-in 160ms）。
Future<void> showFileAnnotator(
  BuildContext context, {
  required ServerSpace space,
  required String session,
  required String path,
  required bool mobile,
  required Future<bool> Function(ComposerFeedback feedback) onFeedback,
}) {
  // 全屏蓋住整個畫面：先收起鍵盤（網頁端 useOverlay 把焦點放進對話框）。
  FocusManager.instance.primaryFocus?.unfocus();
  return Navigator.of(context, rootNavigator: true).push<void>(
    PageRouteBuilder<void>(
      transitionDuration: TapMotion.fast,
      reverseTransitionDuration: TapMotion.fast,
      pageBuilder: (context, animation, _) => FileAnnotator(
        space: space,
        session: session,
        path: path,
        mobile: mobile,
        onFeedback: onFeedback,
        onClose: () => Navigator.of(context).pop(),
      ),
      transitionsBuilder: (context, animation, _, child) => FadeTransition(
        opacity: CurvedAnimation(parent: animation, curve: tapEase),
        child: child,
      ),
    ),
  );
}

class FileAnnotator extends StatefulWidget {
  const FileAnnotator({
    super.key,
    required this.space,
    required this.session,
    required this.path,
    required this.mobile,
    required this.onFeedback,
    required this.onClose,
  });

  final ServerSpace space;
  final String session;

  /// 網頁的路徑（絕對路徑或相對於專案）：送出的那段話照它寫。
  final String path;

  /// 手機版：標注面板一直在下面、分兩步。
  final bool mobile;

  /// 標注好的回饋放進輸入卡。
  final Future<bool> Function(ComposerFeedback feedback) onFeedback;
  final VoidCallback onClose;

  @override
  State<FileAnnotator> createState() => _FileAnnotatorState();
}

class _FileAnnotatorState extends State<FileAnnotator> {
  Uri? _url;
  String _error = '';
  var _stage = FeedbackLayout.bar;
  final _channel = FrameChannel();
  late final _draft = FeedbackDraftHandle(fileDraftKey(widget.session, widget.path));
  late final _bridge = FeedbackBridge(channel: _channel, draft: _draft);
  final _focus = FocusNode(debugLabel: 'file-annotator');

  /// 網頁那一塊與標注面板在排法之間搬（左右、上下、寫說明時藏起網頁）：框不重新建立、面板的狀態留著（網頁端只換 CSS）。
  final _stageKey = GlobalKey(debugLabel: 'annotator-stage');
  final _panelKey = GlobalKey(debugLabel: 'annotator-panel');

  String get _name {
    final parts = widget.path.split('/');
    return parts.last.isEmpty ? widget.path : parts.last;
  }

  @override
  void initState() {
    super.initState();
    unawaited(_open());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  @override
  void dispose() {
    _bridge.dispose();
    _draft.dispose();
    _focus.dispose();
    super.dispose();
  }

  /// 換一個開了標注的預覽網址（網頁才加標注腳本）；連上的其他伺服器給的換成經本機轉過去的。
  Future<void> _open() async {
    // 第 1 節：外部瀏覽器與 WebView 沒有內嵌 tailnet 或局域網釘選路由，橋接路徑或無原網址時直接提示不支援。
    if (widget.space.server.usesBridgedRoute || widget.space.server.address.isEmpty) {
      setState(() => _error = '当前连接方式暂不支持网页标注，请通过原网址连接后再试');
      return;
    }
    if (!webFramesAvailable) {
      setState(() => _error = '本机暂不支持在应用内标注网页。');
      return;
    }
    final api = widget.space.api;
    try {
      final link = await api.postWith<Json>('/sessions/${Uri.encodeComponent(widget.session)}/preview', {
        'path': widget.path,
        'bridge': true,
      }, bridgeHeaders(api));
      if (!mounted) return;
      final url = Uri.parse(widget.space.server.address)
          .resolve(relayPath(link['url'] as String? ?? '', widget.space.relay));
      setState(() => _url = url);
      // 沙盒裡的網頁來源是 "null"：開始聽標注腳本（網頁端 useBridge 的 active）。
      _bridge.start();
    } catch (problem) {
      if (!mounted) return;
      setState(() => _error = problem is ApiError && problem.message.isNotEmpty ? problem.message : '无法打开网页');
    }
  }

  Future<bool> _send(ComposerFeedback feedback) async {
    final sent = await widget.onFeedback(feedback);
    if (sent && mounted) widget.onClose();
    return sent;
  }

  void _handleEscape() {
    if (_bridge.tool != null) {
      _bridge.stopPicking();
      return;
    }
    if (_stage == FeedbackLayout.write) {
      setState(() => _stage = FeedbackLayout.bar);
      return;
    }
    widget.onClose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): _handleEscape},
      child: Focus(
        focusNode: _focus,
        child: Semantics(
          container: true,
          explicitChildNodes: true,
          scopesRoute: true,
          label: '标注 $_name',
          child: ColoredBox(
            // `dialog.dev-viewer`：底是 --surface；鍵盤打開時整頁在鍵盤上面（網頁端照可視範圍的高）。
            color: c.surface,
            child: Padding(
              padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
              child: LayoutBuilder(
                builder: (context, box) {
                  // 比 SIDE_PANEL 窄時標注面板放在網頁下面、分兩步。
                  final stacked = widget.mobile || box.maxWidth / k < feedbackSidePanel;
                  final writing = stacked && _stage == FeedbackLayout.write;
                  final url = _url;
                  final stage = KeyedSubtree(key: _stageKey, child: _stageView(context));
                  final panel = url == null
                      ? null
                      : KeyedSubtree(
                          key: _panelKey,
                          child: FeedbackPanel(
                            bridge: _bridge,
                            phone: widget.mobile,
                            layout: stacked ? _stage : FeedbackLayout.side,
                            file: widget.path,
                            onStage: (stage) => setState(() => _stage = stage),
                            onClose: widget.onClose,
                            onSend: _send,
                            // 頂欄已有「关闭标注」×，寫說明態移除重複的 × 按鈕。
                            showClose: !writing,
                          ),
                        );
                  final Widget body;
                  if (!stacked) {
                    body = Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(child: stage),
                        ?panel,
                      ],
                    );
                  } else {
                    // 寫說明時網頁先藏起來（不卸掉，記號還在），整頁給說明與鍵盤用。
                    body = Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              Offstage(offstage: writing, child: stage),
                              if (writing) ?panel,
                            ],
                          ),
                        ),
                        if (!writing) ?panel,
                      ],
                    );
                  }
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _bar(context),
                      Expanded(child: body),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 上面一列（`.dev-bar`）：關閉標注（草稿留在這台裝置）、檔名（路徑常常很長，寫檔名）。
  Widget _bar(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final padding = MediaQuery.paddingOf(context);
    final big = widget.mobile || UiScale.touchOf(context);
    return Container(
      padding: EdgeInsets.fromLTRB(
        math.max(8 * k, padding.left),
        math.max(6 * k, padding.top),
        math.max(8 * k, padding.right),
        6 * k,
      ),
      decoration: BoxDecoration(
        color: c.bg,
        border: Border(
          bottom: BorderSide(color: c.border, width: k),
        ),
      ),
      child: Row(
        spacing: 4 * k,
        children: [
          DevIcon(icon: TapIcon.x, size: 18, label: '关闭标注', big: big, onTap: widget.onClose),
          Expanded(
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: 6 * k),
              child: Semantics(
                label: widget.path,
                excludeSemantics: true,
                child: Container(
                  padding: EdgeInsets.symmetric(vertical: 5 * k, horizontal: 10 * k),
                  decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
                  child: SizedBox(
                    height: 17.4107,
                    child: LayoutBuilder(
                      builder: (context, box) => Center(
                        child: ConstrainedBox(
                          // `.dev-path` 最多佔七成（手機上不限）。
                          constraints: BoxConstraints(maxWidth: widget.mobile ? box.maxWidth : box.maxWidth * 0.7),
                          child: Text(
                            _name,
                            maxLines: 1,
                            softWrap: false,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.mono(11.6071, height: 17.4107, color: c.fg),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 網頁那一塊（`.dev-stage`）：讀取中、打不開的說明，或框（白底）。
  Widget _stageView(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final url = _url;
    final text = TapText.sans(12.0714, height: 18.1071, color: c.mutedFg);
    if (_error.isNotEmpty || url == null || !webFramesAvailable) {
      final message = _error.isNotEmpty ? _error : (!webFramesAvailable ? '本机暂不支持在应用内标注网页。' : '');
      return Center(
        child: message.isNotEmpty
            ? Padding(
                padding: EdgeInsets.symmetric(horizontal: 16 * k),
                child: Text(message, textAlign: TextAlign.center, style: text),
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
    return ColoredBox(
      color: const Color(0xffffffff),
      child: WebFrame(
        key: ValueKey(url),
        url: url,
        sandboxed: true,
        title: _name,
        nested: true,
        bridge: true,
        shellOrigin: bridgeShellOrigin(widget.space.api),
        frameOrigin: 'null',
        channel: _channel,
        onMessage: _bridge.handle,
        onLoad: _bridge.hello,
        onError: (message) {
          if (mounted) setState(() => _error = message.isEmpty ? '载入失败' : '载入失败：$message');
        },
      ),
    );
  }
}

/// 標注頂欄的按鈕（`.dev-icon`）：36 見方（手機、觸控 44），說明灰的圖示；滑鼠移上去、開著（`is-on`）時淡灰底、主要字色；
/// 按不下時淡（0.4）。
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
