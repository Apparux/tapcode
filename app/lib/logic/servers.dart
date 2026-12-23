// 連上的其他伺服器（設定的「服务器」，後端見 server/src/servers.rs）：本機後端清單裡一台的資料、狀態的說法、會話欄
// 那台一組的標題與說明，與圖示、系統的寫法。對應 web/src/servers.ts（資料與說明）與 web/src/serverIcons.ts（圖示、
// 系統、主機名稱）；清單由工作區讀（lib/state/workspace.dart），各台的會話在會話欄裡各成一組。
import '../api/events.dart' show Link;
import '../api/models.dart' show Json;
import '../ui/icons.dart';

T? _as<T>(Object? value) => value is T ? value : null;

int? _int(Object? value) => value is num ? value.toInt() : null;

/// 正在配對：本機已向那台認領，等那台按「允许」。
class ServerPairing {
  const ServerPairing({required this.check, this.by, required this.expiresAt, this.error});

  factory ServerPairing.fromJson(Json json) => ServerPairing(
    check: _as<String>(json['check']) ?? '',
    by: _as<String>(json['by']),
    expiresAt: _int(json['expiresAt']) ?? 0,
    error: _as<String>(json['error']),
  );

  /// 兩邊畫面上要一樣的核對數字。
  final String check;

  /// 開配對的那台裝置。
  final String? by;
  final int expiresAt;

  /// 沒成功的原因（那台拒絕了、過期了）。
  final String? error;
}

/// 本機後端「服务器」清單裡的一台（`GET /servers`）。`state`：online、offline、unauthorized、pairing、unknown、
/// disconnected（使用者主動斷開了：不轉發、不收它的提醒，按「连接」恢復）。
class RemoteServer {
  const RemoteServer({
    required this.id,
    required this.name,
    required this.url,
    this.backendId,
    this.host,
    this.version,
    this.os,
    this.arch,
    this.icon,
    this.remoteName,
    this.remoteIcon,
    this.createdAt,
    required this.state,
    this.error,
    this.pairing,
    this.waiting = 0,
    this.kernelPool = false,
    this.kernelPoolReverse = false,
  });

  factory RemoteServer.fromJson(Json json) => RemoteServer(
    id: json['id'] as String,
    name: _as<String>(json['name']) ?? '',
    url: _as<String>(json['url']) ?? '',
    backendId: switch (_as<String>(json['backendId'])?.trim()) {
      final v? when v.isNotEmpty => v,
      _ => null,
    },
    host: _as<String>(json['host']),
    version: _as<String>(json['version']),
    os: _as<String>(json['os']),
    arch: _as<String>(json['arch']),
    icon: _as<String>(json['icon']),
    remoteName: _as<String>(json['remoteName']),
    remoteIcon: _as<String>(json['remoteIcon']),
    createdAt: _int(json['createdAt']),
    state: _as<String>(json['state']) ?? 'unknown',
    error: _as<String>(json['error']),
    pairing: json['pairing'] is Map ? ServerPairing.fromJson((json['pairing'] as Map).cast()) : null,
    waiting: _int(json['waiting']) ?? 0,
    kernelPool: json['kernelPool'] == true,
    kernelPoolReverse: json['kernelPoolReverse'] == true,
  );

  final String id;
  final String name;
  final String url;

  /// 對端執行內核的 `backendId`（連上過記下的；尚未連上或舊後端未回傳時為 null）。
  final String? backendId;
  final String? host;
  final String? version;

  /// 那台的系統與架構（連上時問它的 /info 記下的）。
  final String? os;
  final String? arch;

  /// 在本機給它選的圖示；沒選時照那台自己的（remoteIcon），再沒有照系統（見 [iconIdOf]）。
  final String? icon;

  /// 那台給自己取的名稱與圖示（它的「本机」那一頁改的）。
  final String? remoteName;
  final String? remoteIcon;
  final int? createdAt;
  final String state;
  final String? error;
  final ServerPairing? pairing;

  /// 那台卡在你身上的會話數（本機後端問那台的會話清單、或那台推來提醒時記下的）。
  final int waiting;

  /// 對端執行內核是否支援核心池共享資料夾（`capabilities.kernelPool`）。
  final bool kernelPool;

  /// 對端執行內核是否支援反向多路通道與遠端任務編排（`capabilities.kernelPoolReverse`）。
  final bool kernelPoolReverse;
}

/// 中轉伺服器是否因連續閒置（未打開會話）被自動斷開（而非使用者手動點擊斷開）。
bool isIdleDisconnected(RemoteServer? server) {
  if (server == null || server.state != 'disconnected') return false;
  final err = server.error ?? '';
  return err.contains('未打开') || err.contains('自动断开');
}

const serverStates = {
  'online': '已连接',
  'offline': '无法连接',
  'unauthorized': '登录已失效',
  'pairing': '等待确认',
  'unknown': '尚未连接',
  'disconnected': '已断开连接',
};

/// 狀態點的顏色（跟會話欄底部的連線狀態同一套：綠、紅、琥珀，其餘灰）。
enum ServerTone { online, offline, denied, idle }

ServerTone stateTone(RemoteServer server) {
  final pairing = server.pairing;
  if (pairing != null) return pairing.error != null ? ServerTone.offline : ServerTone.idle;
  return switch (server.state) {
    'online' => ServerTone.online,
    'offline' => ServerTone.offline,
    'unauthorized' => ServerTone.denied,
    _ => ServerTone.idle,
  };
}

/// 會話欄裡那台一組的連線狀態換成狀態點的顏色（Sidebar.tsx 的 serverSection）。
ServerTone linkTone(Link link) => switch (link) {
  Link.online => ServerTone.online,
  Link.offline => ServerTone.offline,
  Link.denied => ServerTone.denied,
  _ => ServerTone.idle,
};

/// 會話欄裡那台一組的標題上，連上之外的狀態（連上了不寫，只有狀態點）。
const groupLinks = <Link, String?>{
  Link.online: null,
  Link.connecting: '连接中',
  Link.offline: '连接中断',
  Link.denied: '登录已失效',
  Link.disconnected: '已断开',
};

/// 會話欄裡那台的一組，連不上、登入失效時標題下面寫的原因：連不上的原因照本機後端記下的（設定的清單裡也是
/// 這一句），沒有時寫正在重試。連上了、正在連時不寫。
/// [direct]：直接連接的那台（App 才有）：失效的是這台裝置自己的憑據，在設定的「服务器」裡那台的一頁重新登入。
String? groupNote(Link link, RemoteServer server, {bool direct = false}) {
  if (link == Link.denied) return direct ? '此设备在这台服务器上的登录已失效，请重新登录。' : '本机在这台服务器上的登录已失效，请重新连接。';
  if (link == Link.disconnected) {
    final error = server.error;
    if (!direct && error != null && error.isNotEmpty) return '$error。点击「连接」即可恢复。';
    return '已断开连接，不显示这台的会话，也不接收它的提醒。';
  }
  if (link != Link.offline) return null;
  final error = server.error;
  return error != null && error.isNotEmpty ? '无法连接：$error。正在重试…' : '无法连接，正在重试…';
}

/// 設定清單裡一台的說明：有問題時寫問題；沒有時寫系統、版本與在等你的數量（都不知道時寫網址）。
List<String> serverMeta(RemoteServer server) {
  final problem =
      server.pairing != null ||
      server.state == 'offline' ||
      server.state == 'unauthorized' ||
      server.state == 'disconnected';
  if (problem) return [serverNote(server)];
  final version = server.version;
  final parts = [
    ?systemText(server.os, server.arch),
    if (version != null && version.isNotEmpty) 'Tap-Code $version',
    if (server.waiting > 0) '${server.waiting} 个在等你',
  ];
  return parts.isNotEmpty ? parts : [serverNote(server)];
}

/// 一台的說明（設定的清單）：沒有問題時寫網址，有問題時寫是什麼問題。
String serverNote(RemoteServer server) {
  final pairing = server.pairing;
  if (pairing?.error case final error?) return error;
  if (pairing != null) return serverStates['pairing']!;
  if (server.state == 'offline') {
    final error = server.error;
    return error != null && error.isNotEmpty ? '无法连接：$error' : '无法连接';
  }
  if (server.state == 'unauthorized') return serverStates['unauthorized']!;
  if (server.state == 'disconnected') return serverStates['disconnected']!;
  if (server.waiting > 0) return '${server.waiting} 个在等你';
  return server.url.replaceFirst(RegExp(r'^https?://'), '').replaceFirst(RegExp(r'/$'), '');
}

/// 伺服器的圖示（本機的、連上的其他伺服器的）：在設定的「服务器」裡選，會話欄那台那一列、設定的清單照它畫。
/// ID 跟後端 server/src/identity.rs 的 ICONS 一樣。
const serverIcons = <({String id, String label, TapIcon icon})>[
  (id: 'server', label: '服务器', icon: TapIcon.server),
  (id: 'laptop', label: '笔记本电脑', icon: TapIcon.laptop),
  (id: 'monitor', label: '台式机', icon: TapIcon.monitor),
  (id: 'cloud', label: '云主机', icon: TapIcon.cloud),
  (id: 'hard-drive', label: '存储设备', icon: TapIcon.hardDrive),
  (id: 'cpu', label: '主机', icon: TapIcon.cpu),
  (id: 'box', label: '容器', icon: TapIcon.box),
  (id: 'house', label: '家中设备', icon: TapIcon.house),
];

/// 沒選圖示時照系統：macOS 是筆電，其他是伺服器。
String defaultIcon(String? os) => os == 'macos' ? 'laptop' : 'server';

/// 一台畫哪個圖示：本機給它選的，再來是那台給自己選的，都沒有時照系統。
String iconIdOf({String? icon, String? remoteIcon, String? os}) {
  String? known(String? id) => id != null && serverIcons.any((item) => item.id == id) ? id : null;
  return known(icon) ?? known(remoteIcon) ?? defaultIcon(os);
}

TapIcon iconOf(String id) => serverIcons.where((item) => item.id == id).firstOrNull?.icon ?? TapIcon.server;

/// 一台的圖示（[iconIdOf] 照它的欄位）。
TapIcon serverIcon(RemoteServer server) =>
    iconOf(iconIdOf(icon: server.icon, remoteIcon: server.remoteIcon, os: server.os));

/// 系統與架構：「macOS · Apple 芯片」「Linux · x86_64」；都不知道時是 null。
String? systemText(String? os, String? arch) {
  const names = {'macos': 'macOS', 'linux': 'Linux', 'windows': 'Windows'};
  final system = os != null && os.isNotEmpty ? (names[os] ?? os) : null;
  final chip = arch == 'aarch64'
      ? (os == 'macos' ? 'Apple 芯片' : 'ARM64')
      : arch == 'x86_64'
      ? 'x86_64'
      : arch;
  final text = [system, chip].where((part) => part != null && part.isNotEmpty).join(' · ');
  return text.isEmpty ? null : text;
}

/// 主機名稱的第一段（`mac.local` → `mac`），當沒有取名時的名稱。
String? shortHost(String? host) {
  if (host == null || host.isEmpty) return null;
  final first = host.split('.').first;
  return first.isNotEmpty ? first : host;
}

/// 本機的名稱：取過名的寫名稱，沒有時寫主機名稱的第一段。
String localName({String? name, String? host}) =>
    (name != null && name.isNotEmpty ? name : null) ?? shortHost(host) ?? '本机';

/// 已經跑了多久：「3 天 2 小时」「5 小时」「12 分钟」，不到一分鐘寫「不到 1 分钟」。
String uptimeText(int since, int now) {
  final minutes = ((now - since) < 0 ? 0 : now - since) ~/ 60000;
  if (minutes < 1) return '不到 1 分钟';
  final days = minutes ~/ 1440;
  final hours = (minutes % 1440) ~/ 60;
  if (days > 0) return hours > 0 ? '$days 天 $hours 小时' : '$days 天';
  if (hours > 0) return '$hours 小时';
  return '$minutes 分钟';
}
