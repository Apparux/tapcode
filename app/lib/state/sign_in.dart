// 用訪問憑據登入一台伺服器：登入頁（lib/pages/login.dart）與設定「服务器」的「直接连接」
// （lib/pages/settings/direct_server.dart）共用。對應網頁端 web/src/Login.tsx 的 submit 與 devices.ts 的 registerDevice。
import '../api/address.dart';
import '../api/api.dart';
import '../api/pairing.dart';
import '../logic/compat.dart';
import '../platform/platform.dart' show isWebApp;
import 'notice_feeds.dart' show ownClientVersion;
import 'servers.dart';

/// 連到 [address]（使用者填的網址）確認憑據能用，傳回要記住的那一台。[register]（記住此設備）時換成這台裝置自己的
/// 憑據（可以在那台的「设备与登录」裡單獨登出），存的不是 token 本身。[check] 在換憑據之前看那台是誰（已經加過、
/// 不是要重新登入的那一台時丟出 [FormatException]，不留下多餘的裝置憑據）。網址、協定不對時丟出 [FormatException]，
/// 連不上、憑據不對時丟出 [ApiError]。
Future<Server> signIn(
  String address,
  String token, {
  required bool register,
  required bool phone,
  void Function(Info info)? check,
}) async {
  final root = normalizeAddress(address);
  final api = Api(root, token);
  final info = await Info.read(api);
  if (info.backendId.isEmpty) throw const FormatException('此执行内核的协议版本不兼容');
  final compat = assessServerCompat(
    compat: info.compat,
    protocolVersion: info.protocolVersion,
    coreVersion: info.version,
    isWeb: isWebApp,
  );
  if (compat.isBlocked) {
    final ownCh = ownClientChannel(version: ownClientVersion);
    throw FormatException(compat.describe(clientVersion: ownClientVersion, clientChannel: ownCh));
  }
  check?.call(info);
  final device = register && info.capabilities['devices'] == true
      ? await registerDevice(api, deviceName(phone: phone))
      : null;
  return Server(
    id: info.backendId,
    name: info.label.isEmpty ? hostOf(root) : info.label,
    address: root,
    token: device?.token ?? token,
    device: device?.device ?? '',
  );
}

/// 撤銷這台裝置在那台的憑據（退出登錄、移除直接連接的那一台、領到了卻用不上的憑據）：盡量做，連不上就算了
/// （那台的「设备与登录」裡還能手動移除）。用 token 直接登入的沒有裝置憑據，問那台這份憑據是不是裝置的。
Future<void> revokeDevice(Server server) async {
  final api = Api(server.connectAddress, server.token, '/api/v1', server.transport);
  var id = server.device;
  if (id.isEmpty) {
    try {
      final credential = await api.get<Map<String, dynamic>>('/credential');
      if (credential['kind'] == 'device') id = credential['id'] as String? ?? '';
    } catch (_) {}
  }
  if (id.isEmpty) return;
  try {
    await api.delete<Object?>('/devices/${Uri.encodeComponent(id)}');
  } catch (_) {}
}
