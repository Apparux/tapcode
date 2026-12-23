// 部署後讓開著的網頁版換成新版（網頁端 web/src/update.ts 的 noteServerBuild、updateNotice.ts 的 parseUpdated、updatedText）：比的是
// app/ 的建置號（app/build-web.sh 編進頁面的 TAP_CODE_CLIENT_BUILD，與寫進 version.json 的 build_number；跟 IPA、macOS 版同一套）。
import 'dart:convert';

/// 看得出建置號的才比：自己建、讀不到 git 的建置是空的或 0。
bool comparableBuild(String build) => build.isNotEmpty && build != '0';

/// 部署的那一份跟這一頁編進去的不同：部署了新版（回到上一版也算，一樣要換）。
bool clientOutdated(String own, String? deployed) =>
    comparableBuild(own) && deployed != null && comparableBuild(deployed) && deployed != own;

/// 為了換版本重新載入：記在 sessionStorage 的內容（載入後提示「已更新到 …」，可附此次更新的目標版本）。
String updatedMark(int now, {String? version}) => jsonEncode({
  'kind': 'reload',
  'at': now,
  if (version != null && version.trim().isNotEmpty) 'version': version.trim(),
});

/// 解析剛為了換版本重新載入寫入的標記（兩分鐘內有效），同時還原可選的版本字串。
({bool took, String? version}) parseUpdatedMark(String? text, int now) {
  try {
    final value = jsonDecode(text ?? 'null');
    if (value is! Map) return (took: false, version: null);
    final at = value['at'];
    final ok = value['kind'] == 'reload' && at is num && now - at <= 120000;
    if (!ok) return (took: false, version: null);
    final ver = value['version'];
    return (took: true, version: ver is String && ver.trim().isNotEmpty ? ver.trim() : null);
  } on FormatException {
    return (took: false, version: null);
  }
}

/// 剛為了換版本重新載入（兩分鐘內記的）：載入後提示一聲。
bool tookUpdated(String? text, int now) => parseUpdatedMark(text, now).took;

/// 換好之後提示的一句：「已更新到 0.3.0」；看不出版本時不寫版本號。
String updatedText(String? version) => version != null && version.isNotEmpty ? '已更新到 $version' : '已更新到新版本';
