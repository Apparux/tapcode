// 對話搜尋的字形對照（網頁端 web/src/searchFolding.ts，插件的 tap.search.setFolding）：插件給一個載入「字 → 搜尋時當成的字」
// 的方法（例如繁體字對到簡體字），搜尋時兩邊都照它換過再比對，簡繁就視為相同。沒有插件接上時不換。
// 對照表多半很大：關鍵字有漢字時才載入，載過就留著（整個 App 一份）。
import 'package:flutter/foundation.dart';

typedef FoldingLoader = Future<Map<String, String>> Function();

/// 載入的方法、載好的對照表、正在載入的那一次。
class SearchFolding extends ChangeNotifier {
  FoldingLoader? _load;
  Map<String, String>? _map;
  Future<bool>? _loading;

  /// 插件宿主用：換上（或拿掉）對照表的載入方法；同一個方法再接一次不重來。
  void set(FoldingLoader? load) {
    if (identical(load, _load)) return;
    _load = load;
    _map = null;
    _loading = null;
    notifyListeners();
  }

  /// 載好的對照表；還沒載入或沒有插件時是 null。
  Map<String, String>? get map => _map;

  /// 有插件提供對照表。
  bool get canFold => _load != null;

  /// 載入對照表（同一時間只載一次）；載入失敗下次再試，只是不分簡繁。
  Future<bool> load() {
    final load = _load;
    if (load == null) return Future.value(false);
    if (_map != null) return Future.value(true);
    return _loading ??= load().then(
      (map) {
        if (!identical(load, _load)) return false;
        _map = map;
        notifyListeners();
        return true;
      },
      onError: (Object _) {
        _loading = null;
        return false;
      },
    );
  }
}

/// App 裡的那一份。
final searchFolding = SearchFolding();
