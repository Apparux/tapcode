// 會話裡、輸入卡上方的重新連接提示。對應 web/src/ReconnectNote.tsx（樣式是 web/src/agents.css 的 `.dock-note.is-reconnect`
// 疊在 styles.css 的 `.dock-note` 上：手機版下面隔 6、內距 5 4 5 10，電腦版隔 8、內距 7 6 7 12；這些與框線、圓角、圖示都是
// 寫死的 CSS 像素，滑鼠操作時乘 desktopPx）：設定 → Agent 改了程序、環境變數或啟動參數，或 CLI 更新了（執行檔
// 換了），這個 CLI 還在用舊的。這一輪做完了可以現在重新連接（接著同一段對話用新的設定、新的版本重開）；還在工作就只能
// 排定，做完由後端自己做，不打斷現在這一輪。各狀態與字見 lib/logic/agent_launch.dart。
// 忽略的是哪一次由會話畫面記（提示在不在，像素寵物要跟著讓位）。
import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../api/models.dart';
import '../../logic/agent_launch.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/ui_scale.dart';
import 'composer.dart' show agentName;
import 'inspector_parts.dart' show InspIconButton;

/// 重新連接最久等多久：後端先結束舊的 CLI（最多十幾秒），再開新的、看它撐過剛啟動那一下（網頁端的請求不設時限）。
const reconnectWait = Duration(seconds: 40);

/// 提示看不看得到（會話畫面照它決定像素寵物要不要讓位）：有重新連接的事，而且不是忽略過的那一次。
bool reconnectShown(Session session, {required bool dismissed}) {
  final phase = reconnectPhase(session);
  return phase != null && !(dismissed && (phase == ReconnectPhase.ready || phase == ReconnectPhase.working));
}

class ReconnectNote extends StatefulWidget {
  const ReconnectNote({
    super.key,
    required this.session,
    required this.api,
    required this.dismissed,
    required this.onDismiss,
    required this.onReplaced,
    this.pendingTarget,
    this.onCancelled,
    this.disabled = false,
  });

  final Session session;

  /// 會話所屬那台的接口。
  final Api api;

  /// 這一次（這個設定、這個版本）的提示忽略過了：做完了、還在工作時不再提示；設定又改了、CLI 又更新了再提示。
  final bool dismissed;
  final VoidCallback onDismiss;

  /// 現在就換好了：取代它的新會話（工作區換過去）。
  final ValueChanged<Session> onReplaced;

  /// 排定中的模型切換目標（例如 `Gemini Neon (High)`），有值時在提示條寫明目標。
  final String? pendingTarget;

  /// 取消排定成功後的回呼（供呼叫端清除本機記下的切換目標）。
  final VoidCallback? onCancelled;

  /// 輸入權在別台：這台不能動它的 CLI。
  final bool disabled;

  @override
  State<ReconnectNote> createState() => _ReconnectNoteState();
}

class _ReconnectNoteState extends State<ReconnectNote> {
  /// 這台剛按了重新連接，還沒回來。
  var _busy = false;

  /// 這台按了之後沒成功的原因。
  var _error = '';

  String get _path => '/sessions/${Uri.encodeComponent(widget.session.id)}/reconnect';

  /// 這一輪做完了就現在做（傳回取代它的新會話）；還在工作就排定（後端回 pending）。
  Future<void> _reconnect() async {
    setState(() {
      _busy = true;
      _error = '';
    });
    try {
      final result = await widget.api.post<Map<String, dynamic>>(_path, const {}, reconnectWait);
      final next = result['session'];
      if (next is Map) widget.onReplaced(Session.fromJson(next.cast<String, dynamic>()));
    } catch (error) {
      if (mounted) setState(() => _error = error is ApiError ? error.message : '$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 取消排定的重新連接。
  Future<void> _cancel() async {
    setState(() => _error = '');
    try {
      await widget.api.delete<Object?>(_path);
      widget.onCancelled?.call();
    } catch (error) {
      if (mounted) setState(() => _error = error is ApiError ? error.message : '$error');
    }
  }

  @override
  Widget build(BuildContext context) {
    final session = widget.session;
    final phase = reconnectPhase(session);
    if (phase == null || !reconnectShown(session, dismissed: widget.dismissed)) return const SizedBox.shrink();
    final c = TapTheme.colorsOf(context);
    const clear = Color(0x00000000);
    final running = phase == ReconnectPhase.running || _busy;
    final failed = phase == ReconnectPhase.failed || _error.isNotEmpty;
    final text = reconnectText(
      session,
      phase,
      name: agentName(session.agent),
      busy: _busy,
      error: _error,
      pendingTarget: widget.pendingTarget,
    );
    final actions = reconnectActions(session, phase, busy: _busy, error: _error);
    final accent = failed ? c.destructive : c.brand;
    final k = cssPx(context);
    final mobile = UiScale.mobileOf(context);
    // `.dock-note`：12.5 × 介面縮放（觸控 13/14）的字、行高 1.55，字放在行的正中間（CSS 的 half-leading）。
    final style = TapText.sans(
      11.6071,
      height: 17.9911,
      color: c.fg2,
    ).copyWith(leadingDistribution: TextLeadingDistribution.even);
    final disabled = widget.disabled;
    // 按鈕各自是語意樹裡的一個節點（不跟提示的字併在一起，照名稱點得到）。
    final buttons = <Widget>[
      if (actions.reconnect case final label?)
        Semantics(
          container: true,
          child: TapTextButton(
            label: label,
            weight: FontWeight.w600,
            lineHeight: 1.55,
            onPressed: disabled ? null : _reconnect,
          ),
        ),
      if (actions.cancel)
        Semantics(
          container: true,
          child: TapTextButton(
            label: '取消',
            weight: FontWeight.w600,
            lineHeight: 1.55,
            onPressed: disabled ? null : _cancel,
          ),
        ),
      if (actions.dismiss) _DismissButton(onTap: widget.onDismiss),
    ];
    return Semantics(
      container: true,
      liveRegion: true,
      child: Container(
        margin: EdgeInsets.only(bottom: (mobile ? 6 : 8) * k),
        padding: mobile
            ? EdgeInsets.fromLTRB(10 * k, 5 * k, 4 * k, 5 * k)
            : EdgeInsets.fromLTRB(12 * k, 7 * k, 6 * k, 7 * k),
        decoration: BoxDecoration(
          color: failed ? mix(c.destructive, 0.07, clear) : c.brandSoft,
          border: Border.all(color: failed ? mix(c.destructive, 0.35, clear) : mix(c.brand, 0.3, clear), width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
        ),
        child: LayoutBuilder(
          builder: (context, box) {
            final stacked = box.maxWidth / k < 440;
            final message = Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 圖示對著第一行（往下 3 × 介面縮放）。
                Padding(
                  padding: const EdgeInsets.only(top: 2.7857),
                  child: running
                      ? Spinner(size: 14 * k, color: accent, stroke: 1.75)
                      : TapIconView(failed ? TapIcon.triangleAlert : TapIcon.rotateCw, size: 14 * k, color: accent),
                ),
                SizedBox(width: 7 * k),
                Expanded(
                  child: Text.rich(
                    TextSpan(
                      children: [
                        TextSpan(
                          text: text.lead,
                          style: style.copyWith(
                            fontWeight: tapWeight(FontWeight.w600),
                            color: failed ? c.destructive : mix(c.brand, 0.7, c.fg),
                          ),
                        ),
                        if (text.rest.isNotEmpty) TextSpan(text: text.rest),
                      ],
                    ),
                    style: style,
                  ),
                ),
              ],
            );
            final actionRow = Row(
              mainAxisSize: stacked ? MainAxisSize.max : MainAxisSize.min,
              mainAxisAlignment: stacked ? MainAxisAlignment.end : MainAxisAlignment.start,
              children: [
                for (final (index, button) in buttons.indexed) ...[if (index > 0) SizedBox(width: 2 * k), button],
              ],
            );
            if (stacked) {
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 6 * k,
                children: [message, if (buttons.isNotEmpty) actionRow],
              );
            }
            return Row(
              children: [
                Expanded(child: message),
                if (buttons.isNotEmpty) ...[SizedBox(width: 10 * k), actionRow],
              ],
            );
          },
        ),
      ),
    );
  }
}

/// 忽略這一次（`.icon-button.is-small`：視覺 26 見方、15 的 ×；觸控透過 TouchHitPad 擴至 36×36 熱區）。
class _DismissButton extends StatelessWidget {
  const _DismissButton({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final touch = UiScale.touchOf(context);
    return TouchHitPad(
      minWidth: touch ? 36 : 0,
      minHeight: touch ? 36 : 0,
      child: InspIconButton(icon: TapIcon.x, label: '忽略，这次不重新连接', small: true, onTap: onTap),
    );
  }
}
