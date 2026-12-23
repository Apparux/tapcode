// 安裝身分與頁面身分只用於通過驗證後的輸入權續接。保留私有亂數，不存憑據或會話控制狀態。
import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../logic/control_reclaim.dart' show newPageKey;
import '../platform/platform.dart';

typedef ControlKeys = ({String ownerKey, String page});

class ControlIdentity {
  ControlIdentity._(this._seed, this._tab);
  final String _seed;
  final String _tab;
  static final _valid = RegExp(r'^[0-9a-f]{32}$');
  static ControlIdentity current = ControlIdentity._(newPageKey(), isWebApp ? newPageKey() : '');

  static String _key(LocalFile? file, {bool reuse = true}) {
    final text = reuse ? file?.read() : null;
    if (text != null && _valid.hasMatch(text)) return text;
    final key = newPageKey();
    file?.write(key);
    return key;
  }

  factory ControlIdentity.stored(LocalFile installation, {LocalFile? tab, bool restoredTab = false}) =>
      ControlIdentity._(_key(installation), tab == null ? '' : _key(tab, reuse: restoredTab));

  static Future<void> initialize() async {
    try {
      final file = await openLocal('control-installation');
      current = ControlIdentity.stored(
        file,
        tab: isWebApp ? await openSession('control-tab') : null,
        restoredTab: restoresBrowserTab,
      );
    } catch (_) {
      // 系統拒絕存取或處於無痕模式時，此次執行仍有獨立的亂數身分。
    }
  }

  ControlKeys forStream({
    required String address,
    required String base,
    required String server,
    required String session,
    required String purpose,
  }) {
    final hmac = Hmac(sha256, utf8.encode(_seed));
    String derive(List<String> fields) => hmac.convert(utf8.encode(jsonEncode(fields))).toString().substring(0, 32);
    return (
      ownerKey: derive(['owner', address, base, server]),
      page: derive(['page', address, base, server, session, purpose, _tab]),
    );
  }
}
