// 一台伺服器上的插件清單（裝了沒、啟用沒），對應 web/src/plugins/state.ts、sync.ts 與 api.ts 的 pluginApi。以伺服器為準，
// 手機與電腦共用：插件市場的操作完成後換上伺服器回傳的整份；其他裝置改了插件或插件的設定，事件連線送 `plugins`，
// 插件宿主（lib/plugins/host.dart）叫 [PluginStore.remoteChanged] 重讀，插件也照 [PluginStore.revision] 重讀自己的設定。
import 'package:flutter/foundation.dart';

import '../api/api.dart';
import '../logic/plugins.dart';

class PluginStore extends ChangeNotifier {
  PluginStore(this.api);

  final Api api;

  /// 上次讀到的清單；還沒讀到是 null。
  PluginList? list;

  /// 讀不到的原因（還沒讀到清單時顯示）。
  String? error;

  /// 伺服器上的插件或插件設定可能變了（其他裝置改的、連線剛接上）就加一：插件照它重讀自己的設定。
  int revision = 0;

  Future<void>? _loading;

  /// 讀清單（同一時間只讀一次）；讀不到就沿用上次的。
  Future<void> refresh() => _loading ??= _refresh().whenComplete(() => _loading = null);

  Future<void> _refresh() async {
    try {
      _apply(await api.get<Map<String, dynamic>>('/plugins'));
    } catch (failure) {
      if (list == null) {
        error = failure is ApiError ? failure.message : '$failure';
        notifyListeners();
      }
    }
  }

  /// 伺服器上的插件或插件設定變了：重讀清單，插件重讀自己的設定。
  void remoteChanged() {
    revision++;
    notifyListeners();
    refresh();
  }

  void _apply(Map<String, dynamic> json) {
    list = PluginList.fromJson(json);
    error = null;
    notifyListeners();
  }

  static String _path(String id) => '/plugins/${Uri.encodeComponent(id)}';

  /// 安裝（預設插件與自己做的插件都裝在伺服器上）；失敗時丟出 [ApiError]。
  Future<void> install(String id) async => _apply(await api.post<Map<String, dynamic>>('${_path(id)}/install'));

  /// 卸載：插件資料夾與設定都留著，重新安裝時還原。
  Future<void> uninstall(String id) async => _apply(await api.delete<Map<String, dynamic>>(_path(id)));

  /// 啟用或停用。
  Future<void> setEnabled(String id, bool enabled) async =>
      _apply(await api.patch<Map<String, dynamic>>(_path(id), {'enabled': enabled}));

  /// 插件存在伺服器上的設定（`plugin-data/<id>/settings.json`）；還沒存過是 null。
  Future<Map<String, dynamic>?> settings(String id) async {
    final json = await api.get<Map<String, dynamic>>('${_path(id)}/settings');
    return (json['settings'] as Map?)?.cast<String, dynamic>();
  }

  /// 整份換掉插件的設定。
  Future<void> saveSettings(String id, Map<String, dynamic> settings) =>
      api.put<Object?>('${_path(id)}/settings', {'settings': settings});

  /// App 裡的 Dart 版在作用（裝了、啟用著）；還沒讀到清單時是 null。不看 supported：那是說網頁端插件的 JS 程式檔這一版
  /// 能不能執行（例如還沒建置 dist），App 跑的是自己帶的 Dart 版。
  bool? active(String id) {
    final current = list;
    if (current == null) return null;
    final entry = current.byId(id);
    return entry != null && entry.installed && entry.enabled;
  }
}

/// 各台的插件清單（同一個 [Api] 一份）。
final _stores = Expando<PluginStore>();

PluginStore pluginStoreOf(Api api) => _stores[api] ??= PluginStore(api);
