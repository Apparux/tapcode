// 「标注这个画面…」（會話頂欄「⋯」與搜尋面板的「标注这个画面」；網頁端 web/src/SelfAnnotate.tsx）：截下 App 現在的畫面
// （ui/app_shot.dart），打開圖片標注（session/image_markup.dart）畫記號；按「完成」時跟網頁端「放进输入框」一樣，截圖
// 上傳、那段話（logic/preview_feedback.dart 的 feedbackText，畫面照 logic/self_annotate.dart 的 screenOf 寫）放進這個會話的
// 輸入卡，按「取消」什麼都不放。
// 與 DOM 網頁端不同：DOM 網頁端在頁面上直接點元素、框一塊、手繪，
// 每處寫一句再放進輸入框，CLI 拿到每處的選擇器與頁面的報錯；App 是 Flutter 畫的，沒有元素與選擇器，改成先截圖、在圖上用
// 圖片標注的工具畫，要改什麼寫在輸入卡裡。截圖前先等標注入口的選單、搜尋面板收完、鍵盤收下去（settleForShot）。
import 'package:flutter/widgets.dart';

import '../logic/preview_feedback.dart' show ComposerFeedback, FeedbackDraft, PreviewPage, feedbackText;
import '../logic/self_annotate.dart';
import '../theme/theme.dart';
import '../ui/app_shot.dart';
import '../ui/toast.dart';
import '../ui/ui_scale.dart';
import 'session/image_markup.dart';

/// 測試用：換掉「等選單收完、截圖」那一步（真的截圖要等引擎畫成圖，另外在 test/app_shot_test.dart 測）。
@visibleForTesting
Future<AppShotImage?> Function(BuildContext context)? debugSelfShot;

/// 截圖放進輸入卡時的檔名（網頁端照的截圖叫 preview.png；畫了記號的是 preview-标注.png）。
const selfShotName = 'preview.png';

/// 截下現在的畫面、打開圖片標注；按「完成」時把截圖與那段話交給 [onFeedback]（放進 [session] 的輸入卡；丟出的原因寫在
/// 標注的畫面上），按「取消」什麼都不交。截不成時提示一聲。
Future<void> showSelfAnnotate(
  BuildContext context, {
  required String session,
  required Future<void> Function(ComposerFeedback feedback) onFeedback,
}) async {
  final shot = await (debugSelfShot ?? _shoot)(context);
  if (!context.mounted) return;
  if (shot == null) {
    // 網頁端截不成時寫「截图失败」（annotate/marker.ts）；App 自己的提醒照 worktree 的樣子有「×」。
    showToast(context, '截图失败', close: '关闭提示');
    return;
  }
  // 寫在那段話裡的是截圖這一刻的畫面：深淺色、手機版或電腦版的排法。
  final screen = screenOf(sessionHash(session), TapTheme.of(context).dark ? 'dark' : 'light');
  final phone = UiScale.mobileOf(context);
  await showImageMarkup(
    context,
    load: () async => shot.png,
    name: selfShotName,
    plain: true,
    onDone: (bytes, name, type) => onFeedback(
      ComposerFeedback(
        image: bytes,
        name: name,
        type: type,
        // 沒有記號、沒有報錯、沒有「要改什么」：網頁端 feedbackText 在這時寫的那幾行（「画面」，不寫頁面網址）。
        compose: (image) => feedbackText(
          FeedbackDraft(
            note: '',
            page: PreviewPage('', shot.width, shot.height),
            picks: const [],
            phone: phone,
            screen: screen,
          ),
          image,
        ),
      ),
    ),
  );
}

Future<AppShotImage?> _shoot(BuildContext context) async {
  await settleForShot(context);
  if (!context.mounted) return null;
  final view = View.maybeOf(context);
  return captureAppShot(devicePixelRatio: view?.devicePixelRatio ?? 1, colors: TapTheme.colorsOf(context));
}
