// 設定「连接方式」的資料與規則（對應 `GET/PATCH /api/v1/system/connection-guidance`）：
// - tailnet：七種狀態照接口回的 `reason` 顯示，沒有時用這裡的預設說明；`private` 時才有網址，`serveExample` 只顯示、可複製。
// - 附近连接：記住的意圖（enabled）與實際生效（effective）分開寫；authority、指紋只在生效時有。
// - 修改：一律帶 `expectedRevision`，只送 enabled、interfaceId、instanceName、reselectPort（不送 host、URL、pin、金鑰）。
// - 錯誤：新契約的 `{code, error}` 照第 8.4 節的文案（platform/connect_bridge.dart 的 connectErrorMessage）。
// 畫面在 lib/pages/settings/connection_page.dart，測試在 test/connection_guidance_test.dart。
import '../api/api.dart' show ApiError;
import '../platform/connect_bridge.dart' show ConnectErrorCode, connectErrorMessage;
import 'nearby_fingerprint.dart' show fingerprintGroupsFromBase64Url;

/// tailnet 診斷的七種狀態（第 8.4 節 `tailnet.state`）。
enum TailnetState {
  notInstalled('not_installed', '未找到 Tailscale', '本机未找到 Tailscale 命令。'),
  notLoggedIn('not_logged_in', '未就绪', '本机 Tailscale 尚未就绪。'),
  notRunning('not_running', '未就绪', '本机 Tailscale 尚未就绪。'),
  noServe('no_serve', '尚未配置', '尚未配置 Tailscale Serve。'),
  private('private', '已配置私有访问', '本机已加入 tailnet。'),
  unverified('unverified', '无法确认', '无法确认 Tailscale Serve 是否指向执行内核。'),
  conflict('conflict', '需要处理', 'Tailscale Serve 或 Funnel 的设置存在冲突，请在服务器上检查。');

  // 小標籤不推定原因：同一個狀態後端有好幾種原因（not_logged_in 也可能是「尚未获得 Tailscale 网络管理员批准」，conflict
  // 只有一部分與 Funnel 公開入口有關），細節照接口的 reason 寫在下面。fallback 只在沒有 reason 時用（認不得的新狀態）。
  const TailnetState(this.wire, this.title, this.fallback);

  final String wire;

  /// 狀態的短標題（右側小標籤）。
  final String title;

  /// 接口沒有回 `reason` 時的說明。
  final String fallback;

  /// 認不得的狀態當成無法確認（不推定為私有）。
  static TailnetState parse(Object? raw) =>
      values.where((state) => state.wire == raw).firstOrNull ?? TailnetState.unverified;
}

class TailnetGuidance {
  const TailnetGuidance({required this.state, this.privateUrl, this.reason, this.cliVersion, this.serveExample});

  factory TailnetGuidance.fromJson(Map<String, dynamic> json) {
    final state = TailnetState.parse(json['state']);
    return TailnetGuidance(
      state: state,
      // 只在 private 時才有網址：其他狀態即使帶了也不顯示。
      privateUrl: state == TailnetState.private ? _text(json['privateUrl']) : null,
      reason: _text(json['reason']),
      cliVersion: _text(json['cliVersion']),
      serveExample: _text(json['serveExample']),
    );
  }

  final TailnetState state;
  final String? privateUrl;
  final String? reason;
  final String? cliVersion;
  final String? serveExample;

  /// 顯示的說明：接口的 `reason` 優先，`private` 有網址時寫第 3 節的原文。
  String get detail {
    if (reason case final text?) return text;
    if (state == TailnetState.private && privateUrl != null) return '本机已加入 tailnet，可通过 $privateUrl 访问';
    return state.fallback;
  }
}

class GuidanceInterface {
  const GuidanceInterface({required this.id, required this.label});

  final String id;
  final String label;
}

class NearbyGuidance {
  const NearbyGuidance({
    required this.enabled,
    required this.effective,
    this.interfaceId,
    this.port,
    this.instanceName,
    this.authority,
    this.spkiSha256,
    this.reason,
    this.reasonCode,
  });

  factory NearbyGuidance.fromJson(Map<String, dynamic> json) {
    final effective = json['effective'] == true;
    return NearbyGuidance(
      enabled: json['enabled'] == true,
      effective: effective,
      interfaceId: _text(json['interfaceId']),
      port: json['port'] is int ? json['port'] as int : null,
      instanceName: _text(json['instanceName']),
      // 兩者只在生效時才有意義（第 8.4 節）：未生效時即使帶了也不顯示指紋。
      authority: effective ? _text(json['authority']) : null,
      spkiSha256: effective ? _text(json['spkiSha256']) : null,
      reason: _text(json['reason']),
      reasonCode: effective ? null : _text(json['reasonCode']),
    );
  }

  /// 記住的意圖：使用者打開了「允许在局域网发现」。
  final bool enabled;

  /// 已綁好 TLS 並在所選網卡發布；不代表整個網路都連得到。
  final bool effective;
  final String? interfaceId;
  final int? port;
  final String? instanceName;
  final String? authority;
  final String? spkiSha256;
  final String? reason;

  /// 未生效的原因碼（第 8.4 節）；生效或停用時是 null。
  final String? reasonCode;

  /// 背景公告還沒完成（`announcing`）：設定頁每 2 秒重讀、最多 30 秒。
  bool get announcing => enabled && !effective && reasonCode == 'announcing';

  /// 執行內核停止自動重試的三種暫停（本地網路權限被拒、名稱衝突、所選接口不可用）：使用者處理好之後按「重新检查」
  /// 立刻重試一次（`POST …/connection-guidance/recheck`）。
  bool get recheckable =>
      enabled &&
      !effective &&
      const {'local_network_denied', 'name_conflict', 'invalid_interface'}.contains(reasonCode);

  /// 八組大寫十六進位指紋；未生效或格式不符時是 null（不顯示半份指紋）。
  List<String>? get fingerprint => switch (spkiSha256) {
    final value? => fingerprintGroupsFromBase64Url(value),
    null => null,
  };
}

/// 狀態小標籤的語氣。
enum GuidanceTone { success, warning, danger, neutral }

/// 附近連接目前的狀態（小標籤與說明）：設定已保存不等於已生效，未生效時寫原因。
({String label, String detail, GuidanceTone tone}) nearbyStatus(NearbyGuidance nearby) {
  if (!nearby.enabled) return (label: '已关闭', detail: '其他设备无法在局域网中发现此服务器。', tone: GuidanceTone.neutral);
  if (nearby.effective) {
    return (
      label: '已生效',
      detail: nearby.authority == null ? '已在所选接口发布附近服务。' : '已在 ${nearby.authority} 发布附近服务。',
      tone: GuidanceTone.success,
    );
  }
  // 正在發布不是失敗：中性的小標籤，頁面會自動重讀。
  if (nearby.announcing) return (label: '正在发布', detail: '正在发布附近服务。', tone: GuidanceTone.neutral);
  return (label: '未生效', detail: nearby.reason ?? '附近连接已开启，尚未生效。', tone: GuidanceTone.warning);
}

GuidanceTone tailnetTone(TailnetState state) => switch (state) {
  TailnetState.private => GuidanceTone.success,
  TailnetState.conflict => GuidanceTone.danger,
  TailnetState.unverified || TailnetState.noServe => GuidanceTone.warning,
  _ => GuidanceTone.neutral,
};

class ConnectionGuidance {
  const ConnectionGuidance({
    required this.revision,
    required this.interfaces,
    required this.warnings,
    required this.tailnet,
    required this.nearby,
  });

  factory ConnectionGuidance.fromJson(Map<String, dynamic> json) => ConnectionGuidance(
    revision: json['revision'] is int ? json['revision'] as int : 0,
    interfaces: _interfaces(json['interfaces']),
    warnings: [for (final item in json['warnings'] is List ? json['warnings'] as List : const []) ?_text(item)],
    tailnet: TailnetGuidance.fromJson(_map(json['tailnet'])),
    nearby: NearbyGuidance.fromJson(_map(json['nearby'])),
  );

  final int revision;
  final List<GuidanceInterface> interfaces;
  final List<String> warnings;
  final TailnetGuidance tailnet;
  final NearbyGuidance nearby;

  /// 開啟時要用的網卡：記住的那張還在清單裡就用它；沒有記住的而且只有一張時用那一張；否則要使用者先選（null）。
  String? get interfaceForEnable {
    final remembered = nearby.interfaceId;
    if (remembered != null && interfaces.any((item) => item.id == remembered)) return remembered;
    if (interfaces.length == 1) return interfaces.single.id;
    return null;
  }
}

/// PATCH 的本文（第 8.4 節）：只放附近連接的意圖，不帶 host、URL、IP、pin、金鑰或 Serve 命令。
Map<String, Object?> nearbyPatch({
  required int revision,
  required bool enabled,
  String? interfaceId,
  String? instanceName,
  bool reselectPort = false,
}) => {
  'expectedRevision': revision,
  'nearby': {
    'enabled': enabled,
    'interfaceId': ?interfaceId,
    'instanceName': ?instanceName,
    // 關閉時同時換埠是 400：只在開啟時才帶。
    if (reselectPort && enabled) 'reselectPort': true,
  },
};

/// 保存逾時後重新讀取到 [after]：revision 比送出時的 [revision] 新，而且記住的意圖跟送出的一致，就當成已保存（後端可能已經
/// 提交，只是回應沒有在時間內回來）。沒給的欄位不比。
bool patchLanded(
  ConnectionGuidance after, {
  required int revision,
  required bool enabled,
  String? interfaceId,
  String? instanceName,
}) =>
    after.revision > revision &&
    after.nearby.enabled == enabled &&
    (interfaceId == null || after.nearby.interfaceId == interfaceId) &&
    (instanceName == null || after.nearby.instanceName == instanceName);

/// 實例名稱：1–40 個字元、不含控制字元，DNS-SD 標籤不超過 63 bytes（第 8.4 節）。合格時傳回 null。
String? validateInstanceName(String raw) {
  final name = raw.trim();
  if (name.isEmpty) return '请输入名称';
  if (name.runes.any((rune) => rune < 0x20 || (rune >= 0x7f && rune < 0xa0))) return '不能包含换行或控制字符';
  if (name.runes.length > 40) return '不能超过 40 个字符';
  if (_utf8Length(name) > 63) return '名称过长，请缩短';
  return null;
}

int _utf8Length(String text) {
  var bytes = 0;
  for (final rune in text.runes) {
    bytes += rune < 0x80
        ? 1
        : rune < 0x800
        ? 2
        : rune < 0x10000
        ? 3
        : 4;
  }
  return bytes;
}

/// 讀取或修改失敗時給使用者看的原因：新契約的代碼照第 8.4 節文案，連不上照 Api 的說法，其餘照後端的 `error`。
String guidanceErrorMessage(Object error) {
  if (error is ApiError) {
    final code = error.code;
    if (code != null && code.isNotEmpty) return connectErrorMessage(code, fallback: error.message);
    if (error.status == 404) return '此服务器尚未提供连接方式设置';
    return error.message;
  }
  return '$error';
}

/// 修改失敗的代碼（沒有時是 null）：`revision_changed` 要先刷新，`port_in_use` 提供「重新选择端口」。
String? guidanceErrorCode(Object error) => error is ApiError ? error.code : null;

bool isRevisionChanged(Object error) => guidanceErrorCode(error) == ConnectErrorCode.revisionChanged;
bool isPortInUse(Object error) => guidanceErrorCode(error) == ConnectErrorCode.portInUse;

/// 「朗读指纹」念的文字：組號及每個字元逐一讀出、保留前導零（第 4 節第 1 步）。字元之間用頓號，語音引擎不會把幾個字元
/// 連成一個詞或一個數。
String fingerprintSpeech(List<String> groups) =>
    [for (final (index, group) in groups.indexed) '第 ${index + 1} 组：${group.split('').join('、')}。'].join(' ');

String? _text(Object? raw) {
  if (raw is! String) return null;
  final text = raw.trim();
  return text.isEmpty ? null : text;
}

List<GuidanceInterface> _interfaces(Object? raw) {
  final list = <GuidanceInterface>[];
  for (final item in raw is List ? raw : const []) {
    if (item is! Map) continue;
    final id = _text(item['id']);
    if (id != null) list.add(GuidanceInterface(id: id, label: _text(item['label']) ?? id));
  }
  return list;
}

Map<String, dynamic> _map(Object? raw) => raw is Map ? raw.cast<String, dynamic>() : const {};
