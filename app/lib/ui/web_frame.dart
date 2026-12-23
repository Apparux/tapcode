// 放網頁、PDF 的框（右側欄「文件」的預覽：網頁端 Preview.tsx 的 Frame 裡那個 iframe；開發伺服器的預覽：DevPreview.tsx 的
// iframe，見 [WebFrame.dev]）。平台的框在 platform/frame.dart（原生是 WebView、網頁版是 iframe），這裡加上網頁端沙盒的規矩：
// - 框裡換網址照 logic/file_preview.dart 的 frameStep：同一個預覽底下的照常打開，點了外部連結交給系統的瀏覽器，頁面自己
//   跳的擋下（網頁端的 iframe 不能換掉整個頁面，新視窗開在新分頁）。開發伺服器的預覽照 logic/dev_preview.dart 的
//   devFrameStep（預覽在框裡的 iframe 那一層換頁，換掉整個框的照上面那一條）。
// - 腳本的 alert、confirm、prompt（網頁端的 allow-modals）用系統樣式的對話框。
// - 框裡的網頁捲到右邊、還能往左捲時，往右滑收起右側欄讓給網頁（ui/swipe_yield.dart）。
// - 框裡的輸入框用 WebView 自己的鍵盤（上方有系統的「完成」），App 不另加「收起键盘」那一列（ui/keyboard_bar.dart）。
// 測試環境沒有原生的 WebView：用 [debugFrameBuilder] 換成假的。
import 'package:clock/clock.dart';
import 'package:cupertino_ui/cupertino_ui.dart';

import '../logic/dev_preview.dart' show devFrameStep;
import '../logic/file_preview.dart';
import '../platform/frame.dart';
import '../platform/open_url.dart';
import '../theme/theme.dart';
import 'controls.dart';
import 'form.dart';
import 'keyboard_bar.dart' show ForeignKeyboard;
import 'sheet.dart';
import 'swipe_yield.dart';
import 'ui_scale.dart';

export '../platform/frame_spec.dart';

/// 測試換成假的框（Linux 上沒有 WebView）：給了就當這台有框、框裡也顯示得了 PDF。
@visibleForTesting
Widget Function(FrameSpec spec)? debugFrameBuilder;

/// 這台有沒有放網頁的框。
bool get webFramesAvailable => debugFrameBuilder != null || framesSupported;

/// 框裡顯示得了 PDF。
bool get pdfFramesAvailable => debugFrameBuilder != null || pdfInFrames;

/// 在瀏覽器裡跑的網頁版（PDF 不能顯示時寫明是瀏覽器的關係）。
const webFramesInBrowser = framesInBrowser;

/// 畫在別處的右側欄（從螢幕右緣拉出、還沒放手時畫在會話畫面裡的那一份）：框先空著，不開 WebView，放手推入那一頁才開。
class FrameStill extends InheritedWidget {
  const FrameStill({super.key, required super.child});

  static bool of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<FrameStill>() != null;

  @override
  bool updateShouldNotify(FrameStill oldWidget) => false;
}

/// 一個框，撐滿外層給的大小；換網址時外層要換 key。
class WebFrame extends StatefulWidget {
  const WebFrame({
    super.key,
    required this.url,
    required this.sandboxed,
    required this.title,
    required this.onLoad,
    required this.onError,
    this.dev = false,
    this.nested = false,
    this.onMessage,
    this.channel,
    this.shellOrigin,
    this.frameOrigin,
    this.bridge = false,
  });

  final Uri url;

  /// 開發伺服器的預覽（[url] 是帶票的預覽網址）：後端只讓 iframe 裡打開，原生的框裡先放一層 iframe（[FrameSpec.nested]），
  /// 換網址照 devFrameStep。
  final bool dev;

  /// 預覽放在一層 iframe 裡（HTML 檔的標注：標注腳本只跟上一層說話，見 [FrameSpec.nested]）；換網址照 frameStep。開發伺服器的
  /// 預覽（[dev]）一定是。
  final bool nested;

  /// 原生的外殼頁放在哪個來源、框裡的頁面的來源、轉標注腳本的訊息（見 [FrameSpec.shellOrigin]、[FrameSpec.frameOrigin]、
  /// [FrameSpec.bridge]）。
  final String? shellOrigin;
  final String? frameOrigin;
  final bool bridge;

  /// 框裡的頁面對外面說的話（見 [FrameHost.onMessage]）。
  final ValueChanged<Map<String, Object?>>? onMessage;

  /// 要跟框裡的頁面說話時給（見 [FrameChannel]）。
  final FrameChannel? channel;

  /// 網頁是 true、PDF 是 false（見 [FrameSpec.sandboxed]）。
  final bool sandboxed;
  final String title;

  /// 第一次載入完。
  final VoidCallback onLoad;

  /// 整個框載入失敗（系統給的說明，可能是空的）。
  final ValueChanged<String> onError;

  @override
  State<WebFrame> createState() => _WebFrameState();
}

class _WebFrameState extends State<WebFrame> {
  /// 最後一次在框裡放開手指的時刻（Flutter 看得到框裡的觸碰時）。
  DateTime? _released;

  /// 交給瀏覽器的時刻（看不到點擊的平台照它設上限）。
  final _handed = <DateTime>[];

  /// 框裡的網頁橫向捲到哪裡（iOS 會報）。
  var _scrollX = 0.0;

  var _loaded = false;

  /// 整個框要換網址時，是不是使用者點的。
  bool get _tapped {
    final now = clock.now();
    if (framePointers || debugFrameBuilder != null) {
      final released = _released;
      return released != null && now.difference(released) < tapWindow;
    }
    // macOS：滑鼠點擊直接送給 WKWebView。新視窗由 WebKit 照點擊擋，其他的當成點了，交給瀏覽器的次數有上限。
    return handOffAllowed(_handed, now);
  }

  bool _navigate(Uri url, bool mainFrame) {
    final step = widget.dev
        ? devFrameStep(url, widget.url, mainFrame: mainFrame, tapped: _tapped)
        : frameStep(url, widget.url, mainFrame: mainFrame, tapped: _tapped);
    switch (step) {
      case FrameStep.stay:
        return true;
      case FrameStep.outside:
        // 一次點擊只交出去一次（頁面在同一次點擊裡又開新視窗的不算）。
        _released = null;
        _handed.add(clock.now());
        // 上限只看最近的三次。
        if (_handed.length > 3) _handed.removeAt(0);
        if (mounted) openUrl(context, '$url');
        return false;
      case FrameStep.block:
        return false;
    }
  }

  void _loadedOnce() {
    if (_loaded) return;
    _loaded = true;
    widget.onLoad();
  }

  Future<void> _alert(String message) async {
    if (!mounted) return;
    await showSheet<void>(
      context,
      title: '提示',
      builder: (context) {
        final c = TapTheme.colorsOf(context);
        final k = cssPx(context);
        return Padding(
          padding: EdgeInsets.fromLTRB(20 * k, 14 * k, 20 * k, 20 * k),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 16 * k,
            children: [
              Text(message, style: TapText.sans(12.5357, height: 19, color: c.fg)),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [TapButton(label: '确定', primary: true, onPressed: () => Navigator.of(context).pop())],
              ),
            ],
          ),
        );
      },
    );
  }

  Future<bool> _confirm(String message) async {
    if (!mounted) return false;
    final result = await showSheet<bool>(
      context,
      title: '确认',
      builder: (context) {
        final c = TapTheme.colorsOf(context);
        final k = cssPx(context);
        return Padding(
          padding: EdgeInsets.fromLTRB(20 * k, 14 * k, 20 * k, 20 * k),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 16 * k,
            children: [
              Text(message, style: TapText.sans(12.5357, height: 19, color: c.fg)),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                spacing: 8 * k,
                children: [
                  TapButton(label: '取消', onPressed: () => Navigator.of(context).pop(false)),
                  TapButton(label: '确定', primary: true, onPressed: () => Navigator.of(context).pop(true)),
                ],
              ),
            ],
          ),
        );
      },
    );
    return result ?? false;
  }

  Future<String?> _prompt(String message, String value) async {
    if (!mounted) return null;
    return showSheet<String>(
      context,
      title: '输入',
      builder: (context) => _PromptDialog(message: message, value: value),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (FrameStill.of(context)) return const SizedBox.expand();
    final spec = FrameSpec(
      url: widget.url,
      sandboxed: widget.sandboxed,
      title: widget.title,
      nested: widget.dev || widget.nested,
      channel: widget.channel,
      shellOrigin: widget.shellOrigin,
      frameOrigin: widget.frameOrigin,
      bridge: widget.bridge,
      host: FrameHost(
        onLoad: _loadedOnce,
        onError: widget.onError,
        onNavigate: _navigate,
        onScroll: (x) => _scrollX = x,
        onAlert: _alert,
        onConfirm: _confirm,
        onPrompt: _prompt,
        onMessage: widget.onMessage,
      ),
    );
    return SwipeYield(
      // 網頁捲到右邊、還能往左捲：往右滑是捲網頁，不是收起右側欄（網頁端 panelDrag.ts 的 scrollsBack）。
      yields: () => _scrollX > 0.5,
      // 框一按下就接手（手勢競技場叫不退它）：沒讓給網頁的那一劃，往右滑收起照舊跟著手指。
      native: true,
      child: Listener(
        onPointerUp: (_) => _released = clock.now(),
        // 框裡的輸入框用 WebView 自己的鍵盤：鍵盤上方不加 App 的「收起键盘」（點了也收不起）。
        child: ForeignKeyboard(child: _Unscaled(child: (debugFrameBuilder ?? buildFrame)(spec))),
      ),
    );
  }
}

/// 框裡的網頁照畫面上的點排（網頁端的 iframe 不跟著介面縮放）。電腦版、或改了「界面字号」時整個畫面縮放過（ui_scale.dart
/// 放大 14/13 這類），平台的框也跟著縮放：框裡的 CSS 像素變成畫面上的 14/13 倍，網頁會照窄 7% 的寬度排
/// （例如 400 寬的框裡 innerWidth 僅約 371）。這裡把框排成縮放前的大小再反過來縮回去，畫面上
/// 佔的地方不變，框裡的 innerWidth 就是畫面上的寬。
class _Unscaled extends StatelessWidget {
  const _Unscaled({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final scale = UiScale.scaleOf(context);
    if (scale == 1) return child;
    return LayoutBuilder(
      builder: (context, box) {
        if (!box.hasBoundedWidth || !box.hasBoundedHeight) return child;
        return OverflowBox(
          alignment: Alignment.topLeft,
          minWidth: box.maxWidth * scale,
          maxWidth: box.maxWidth * scale,
          minHeight: box.maxHeight * scale,
          maxHeight: box.maxHeight * scale,
          child: Transform.scale(scale: 1 / scale, alignment: Alignment.topLeft, child: child),
        );
      },
    );
  }
}

/// 腳本的 prompt：說明、一個輸入框（帶網頁給的預設值）、取消與确定。輸入框的控制器跟著對話框收掉（關的動畫還在用它）。
class _PromptDialog extends StatefulWidget {
  const _PromptDialog({required this.message, required this.value});

  final String message;
  final String value;

  @override
  State<_PromptDialog> createState() => _PromptDialogState();
}

class _PromptDialogState extends State<_PromptDialog> {
  late final _field = TextEditingController(text: widget.value);
  final _focus = FocusNode(debugLabel: 'WebFramePrompt');

  @override
  void dispose() {
    _field.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(20 * k, 14 * k, 20 * k, 20 * k),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 14 * k,
        children: [
          Text(widget.message, style: TapText.sans(12.5357, height: 19, color: c.fg)),
          FieldBox(
            controller: _field,
            focus: _focus,
            autofocus: true,
            onSubmitted: (_) => Navigator.of(context).pop(_field.text),
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            spacing: 8 * k,
            children: [
              TapButton(label: '取消', onPressed: () => Navigator.of(context).pop()),
              TapButton(label: '确定', primary: true, onPressed: () => Navigator.of(context).pop(_field.text)),
            ],
          ),
        ],
      ),
    );
  }
}
