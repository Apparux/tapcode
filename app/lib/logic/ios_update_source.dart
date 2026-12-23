// iOS 簽名工具（SideStore / AltStore）更新來源的頻道網址、三態探測與開啟工具邏輯。
import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;

import '../platform/open_url.dart' show tryOpenUrl;
import 'compat.dart' show normalizeChannel, publicReleaseRepo;

/// 支援訂閱來源的 iOS 簽名工具。
enum IosSigningTool {
  sideStore(scheme: 'sidestore', displayName: 'SideStore'),
  altStore(scheme: 'altstore', displayName: 'AltStore');

  const IosSigningTool({required this.scheme, required this.displayName});

  final String scheme;
  final String displayName;
}

/// 依更新頻道決定公開倉庫的 iOS 簽名工具來源網址；
/// 簽名工具不允許同一來源含兩個同識別碼應用，正式版與預覽版各自獨立，開發版不含來源（回傳 null）。
String? iosSigningSourceUrlForChannel(String channel) => switch (normalizeChannel(channel)) {
  'stable' => 'https://raw.githubusercontent.com/$publicReleaseRepo/main/ios-source.json',
  'preview' => 'https://raw.githubusercontent.com/$publicReleaseRepo/main/ios-source-preview.json',
  _ => null,
};

/// 產生加入指定簽名工具來源的深層連結（來源網址經 URI 編碼）：
/// - SideStore：`sidestore://source?url=<encodeURIComponent(來源網址)>`
/// - AltStore：`altstore://source?url=<encodeURIComponent(來源網址)>`
String iosSigningSourceSubscribeUrl(IosSigningTool tool, String sourceUrl) =>
    '${tool.scheme}://source?url=${Uri.encodeQueryComponent(sourceUrl)}';

/// 產生加入指定簽名工具來源的 [Uri]。
Uri iosSigningSourceSubscribeUri(IosSigningTool tool, String sourceUrl) =>
    Uri.parse(iosSigningSourceSubscribeUrl(tool, sourceUrl));

/// 來源檔探測結果：僅 HTTP 404 視為尚未發佈，其餘網路錯誤、逾時或異常狀態歸為暫時無法讀取。
enum IosSigningSourceProbeResult { available, notFound, unreachable }

/// 簽名工具來源的探測狀態。
enum IosSigningSourceStatus { checking, available, notFound, unreachable }

/// 結合頻道與探測結果後，畫面應呈現的來源狀態。
enum IosSigningSourceMode { devExcluded, checking, available, notFound, unreachable }

/// 依目前選擇的更新頻道與探測狀態決定來源區塊的呈現模式。
/// 簽名工具來源只提供公開倉庫的正式版與預覽版，開發版頻道不啟用來源訂閱。
IosSigningSourceMode resolveIosSigningSourceMode({required String channel, required IosSigningSourceStatus status}) {
  if (iosSigningSourceUrlForChannel(channel) == null) return IosSigningSourceMode.devExcluded;
  return switch (status) {
    IosSigningSourceStatus.checking => IosSigningSourceMode.checking,
    IosSigningSourceStatus.available => IosSigningSourceMode.available,
    IosSigningSourceStatus.notFound => IosSigningSourceMode.notFound,
    IosSigningSourceStatus.unreachable => IosSigningSourceMode.unreachable,
  };
}

/// 測試覆寫來源探測函式，避免測試發出真實網路請求。
@visibleForTesting
Future<IosSigningSourceProbeResult> Function(Uri uri)? debugIosSigningSourceProber;

/// 測試覆寫探測用的 HTTP 用戶端工廠。
@visibleForTesting
http.Client Function()? debugIosSigningSourceHttpClientFactory;

/// 探測指定頻道的 iOS 簽名工具來源檔：
/// - HTTP 200 且為含 `apps` 清單的 JSON 物件 → [IosSigningSourceProbeResult.available]
/// - HTTP 404 → [IosSigningSourceProbeResult.notFound]
/// - 其他狀態碼、網路異常、逾時或格式無效 → [IosSigningSourceProbeResult.unreachable]
Future<IosSigningSourceProbeResult> probeIosSigningSource({
  required String channel,
  Duration timeout = const Duration(seconds: 6),
}) async {
  final sourceUrl = iosSigningSourceUrlForChannel(channel);
  if (sourceUrl == null) return IosSigningSourceProbeResult.notFound;
  final uri = Uri.tryParse(sourceUrl);
  if (uri == null || !uri.hasScheme) return IosSigningSourceProbeResult.unreachable;
  final custom = debugIosSigningSourceProber;
  if (custom != null) {
    try {
      return await custom(uri);
    } catch (_) {
      return IosSigningSourceProbeResult.unreachable;
    }
  }
  final client = (debugIosSigningSourceHttpClientFactory ?? http.Client.new)();
  try {
    final resp = await client.get(uri, headers: const {'Accept': 'application/json'}).timeout(timeout);
    if (resp.statusCode == 404) return IosSigningSourceProbeResult.notFound;
    if (resp.statusCode != 200) return IosSigningSourceProbeResult.unreachable;
    final decoded = jsonDecode(resp.body);
    return decoded is Map && decoded['apps'] is List
        ? IosSigningSourceProbeResult.available
        : IosSigningSourceProbeResult.unreachable;
  } catch (_) {
    return IosSigningSourceProbeResult.unreachable;
  } finally {
    client.close();
  }
}

/// 僅嘗試開啟使用者指定的簽名工具（不自動退回另一個工具）；未安裝或呼叫失敗時回傳 false。
Future<bool> openIosSigningSource(IosSigningTool tool, String sourceUrl) =>
    tryOpenUrl(iosSigningSourceSubscribeUrl(tool, sourceUrl));
