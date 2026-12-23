// React 網頁端存在瀏覽器 localStorage 裡的登入憑據與未送出的草稿（web/src/storage.ts、diffComments.ts）。同一個網址換成 Flutter
// 網頁版之後（後端的 TAP_CODE_MAIN_SITE=flutter），打開時照這裡的格式讀過來，
// 接手的做法見 state/react_handoff.dart。
import 'dart:convert';

import 'diff_comments.dart';

/// 訪問憑據：裝置憑據或 token 本身（64 個十六進位字元）。React 只在「记住此设备」勾著時存。
const reactCredentialKey = 'tap-code.credential';

/// 裝置憑據的 ID（「设备与登录」裡的那一列）；用 token 直接登入、還沒換成裝置憑據時沒有。
const reactDeviceKey = 'tap-code.device';

/// 偏好（JSON）。這裡只讀 `notify`（「系统通知」是否開啟）。
const reactPrefsKey = 'tap-code.prefs';

/// 草稿都在這個前綴底下：`tap-code.draft.<會話>`（新會話頁的第一句話是 `new`），「改动」裡攢著的逐行評論
/// `tap-code.draft.comments.<會話>`（JSON 清單），交叉審查的記號 `tap-code.draft.reviews`（JSON 對照）。React 退出登錄、
/// 不記住此設備時整個前綴一起清掉（storage.ts 的 forgetDevice）。
const reactDraftPrefix = 'tap-code.draft.';
const _commentsPrefix = '${reactDraftPrefix}comments.';
const reactReviewsKey = '${reactDraftPrefix}reviews';

final _credential = RegExp(r'^[0-9a-f]{64}$');

/// 存著的憑據；不像憑據的（舊版、被改過的）當成沒有，跟 React 的 storedCredential 一樣。
String? reactCredential(String? value) => value != null && _credential.hasMatch(value) ? value : null;

/// React 開著「系统通知」嗎（偏好讀不懂時當成沒開）。
bool reactNotify(String? prefs) {
  if (prefs == null) return false;
  try {
    final value = jsonDecode(prefs);
    return value is Map && value['notify'] == true;
  } catch (_) {
    return false;
  }
}

/// 從 React 的草稿讀出來的（[readReactDrafts]）。
class ReactDrafts {
  const ReactDrafts({
    this.drafts = const {},
    this.comments = const {},
    this.reviews = const {},
    this.reviewsKept = false,
  });

  /// 會話（或 `new`）→ 草稿；空的不算。
  final Map<String, String> drafts;

  /// 會話 → 逐行評論（照 React 存的 JSON，讀不懂的那幾則拿掉，見 [DiffComment.fromJson]）。
  final Map<String, List<Object?>> comments;

  /// 審查的會話 → applied（已放進評論）或 sent（已交回去修）。
  final Map<String, String> reviews;

  /// 有交叉審查的記號（內容讀得懂）：接手之後可以拿掉 React 那一份。
  final bool reviewsKept;

  bool get isEmpty => drafts.isEmpty && comments.isEmpty && !reviewsKept;
}

/// [entries] 是 localStorage 裡 [reactDraftPrefix] 開頭的那幾項（鍵 → 值）。讀不懂的（JSON 格式有誤）略過：留在 React 那邊，不接手也不拿掉。
ReactDrafts readReactDrafts(Map<String, String> entries) {
  final drafts = <String, String>{};
  final comments = <String, List<Object?>>{};
  final reviews = <String, String>{};
  var reviewsKept = false;
  for (final MapEntry(:key, :value) in entries.entries) {
    if (!key.startsWith(reactDraftPrefix)) continue;
    if (key == reactReviewsKey) {
      try {
        final parsed = jsonDecode(value);
        if (parsed is! Map) continue;
        for (final MapEntry(key: session, value: mark) in parsed.entries) {
          if (session is String && (mark == 'applied' || mark == 'sent')) reviews[session] = mark as String;
        }
        reviewsKept = true;
      } catch (_) {}
    } else if (key.startsWith(_commentsPrefix)) {
      final session = key.substring(_commentsPrefix.length);
      if (session.isEmpty) continue;
      try {
        final parsed = jsonDecode(value);
        if (parsed is! List) continue;
        final kept = [
          for (final item in parsed)
            if (DiffComment.fromJson(item) != null) item as Object?,
        ];
        if (kept.isNotEmpty) comments[session] = kept;
      } catch (_) {}
    } else {
      final session = key.substring(reactDraftPrefix.length);
      if (session.isNotEmpty && value.isNotEmpty) drafts[session] = value;
    }
  }
  return ReactDrafts(drafts: drafts, comments: comments, reviews: reviews, reviewsKept: reviewsKept);
}

/// 會話 [session] 的草稿在 localStorage 的鍵。
String reactDraftKey(String session) => '$reactDraftPrefix$session';

/// 會話 [session] 的逐行評論在 localStorage 的鍵。
String reactCommentsKey(String session) => '$_commentsPrefix$session';
