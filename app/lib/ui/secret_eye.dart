// 金鑰欄位右側的「显示／隐藏」眼睛：設定頁的密鑰、Auth Token、名稱像金鑰的環境變數預設遮起來，點擊才露出原文（旁人看得到
// 螢幕、截圖分享時不外洩）。只切換顯示，不改存著的值。
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';
import 'form.dart' show cssPx;
import 'icon.dart';
import 'key_focus.dart' show FocusTap;

/// 金鑰欄位的內容：遮起來時把字畫成圓點，實際的內容照舊（同登入頁的 MaskedController）。不用 `obscureText`：網頁版那是
/// 密碼欄位，瀏覽器與 iCloud 鑰匙圈會把金鑰存成這個網站的密碼，之後在新會話與會話底部的輸入框跳出自動填入。
class SecretController extends TextEditingController {
  SecretController({super.text});

  var _masked = false;

  /// 現在畫成圓點。
  bool get masked => _masked;

  set masked(bool value) {
    if (value == _masked) return;
    _masked = value;
    notifyListeners();
  }

  @override
  TextSpan buildTextSpan({required BuildContext context, TextStyle? style, required bool withComposing}) => _masked
      ? TextSpan(style: style, text: '•' * text.length)
      : super.buildTextSpan(context: context, style: style, withComposing: withComposing);
}

class SecretEye extends StatelessWidget {
  const SecretEye({super.key, required this.shown, required this.onToggle});

  /// 現在露出原文。
  final bool shown;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    // 鍵盤移得到（Tab、Enter），滑鼠移上去是手指游標；點擊範圍比圖示寬，手指不必點準那 14 像素。
    return FocusTap(
      onTap: onToggle,
      radius: TapSizes.radiusSm * k,
      unit: k,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onToggle,
          child: Semantics(
            // 自成一個節點：不併進外面輸入框的讀屏標籤。
            container: true,
            button: true,
            label: shown ? '隐藏密钥' : '显示密钥',
            excludeSemantics: true,
            onTap: onToggle,
            child: ConstrainedBox(
              constraints: BoxConstraints(minWidth: 28 * k),
              child: Padding(
                padding: EdgeInsets.all(4 * k),
                child: Center(
                  widthFactor: 1,
                  child: TapIconView(shown ? TapIcon.eyeOff : TapIcon.eye, size: 14 * k, color: c.mutedFg),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 只列出來看（清單、卡片上）的金鑰：只露最後四個字，太短的全遮（跟後端 `agents::masked` 一樣）。
String maskSecret(String value) {
  final chars = value.trim().runes.toList();
  if (chars.length <= 8) return '••••';
  return '••••${String.fromCharCodes(chars.sublist(chars.length - 4))}';
}
