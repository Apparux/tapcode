// 打開外部網址：網頁端的 `<a target="_blank">`（對話裡的連結、PR 與 CI、完整的更新说明、文件的「在新窗口打开」、
// 复制输出裡的網址）。iOS、macOS 交給系統（預設的瀏覽器，或處理那種網址的 App），Flutter 網頁版開新分頁
// （url_launcher；網頁版要在點擊當下打開，呼叫前不能先等別的事）。打不開時（網址不完整、沒有 App 能處理）照以前的做法
// 把網址放進剪貼簿並提示，使用者可以自己貼到瀏覽器。
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:url_launcher/url_launcher.dart';

import '../ui/git_notice.dart';

/// 實際交給系統打開的那一步；測試換成假的。傳回打開了沒有。
@visibleForTesting
Future<bool> Function(Uri uri) urlLauncher = _launch;

Future<bool> _launch(Uri uri) => launchUrl(uri, mode: LaunchMode.externalApplication, webOnlyWindowName: '_blank');

/// 不交給系統的協定：會在這台裝置上執行或讀檔（網頁端 markdown-it 的 validateLink 也不收 javascript:、vbscript:、
/// data:；file:// 指的是伺服器上的檔案，不是這台的）。
const _refused = {'javascript', 'vbscript', 'data', 'file'};

/// 能交給系統打開的網址：要有協定（`//主機/…` 補上 https:）；其他（`#段落`、相對路徑、上面那幾種協定）是 null。
Uri? externalUri(String url) {
  final text = url.trim();
  final uri = Uri.tryParse(text.startsWith('//') ? 'https:$text' : text);
  if (uri == null || !uri.hasScheme || _refused.contains(uri.scheme.toLowerCase())) return null;
  // http、https 要有主機（`https:foo` 這類寫錯的不算）。
  if ((uri.scheme == 'http' || uri.scheme == 'https') && uri.host.isEmpty) return null;
  return uri;
}

/// 提示的字：打不開、已經放進剪貼簿。
const openFailedNotice = '无法打开链接，已复制网址';

/// 嘗試交給系統開啟 [url]；無法解析或無對應應用可處理時回傳 false，由呼叫端自行決定後續回應。
Future<bool> tryOpenUrl(String url) async {
  final uri = externalUri(url);
  if (uri == null) return false;
  try {
    return await urlLauncher(uri);
  } catch (_) {
    return false;
  }
}

/// 打開 [url]；打不開時複製網址並提示。
Future<void> openUrl(BuildContext context, String url) async {
  if (await tryOpenUrl(url)) return;
  await Clipboard.setData(ClipboardData(text: url));
  if (context.mounted) showGitNotice(context, openFailedNotice);
}
