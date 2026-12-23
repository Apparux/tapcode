// 部署後讓開著的網頁版換成新版（網頁端 web/src/update.ts）：頁面跟這一份部署的 version.json（app/build-web.sh 寫的 build_number）
// 比對編進去的建置號，不同就是部署了新版。
// - 什麼時候問：打開頁面時、事件連線（重新）連上時（部署會讓連線斷一下）、後端說前端換了新版時（事件的 `version`：後端看的是
//   React 網頁端的 version.json，同一次部署一起換，這裡只當成「該問一次」）、回到前景時。不定時來問。
// - 回到前景、手上沒有正在做的事（正在打字、設定或設定檔有沒保存的修改）時自己重新載入，草稿本來就存著；做不到時會話欄底部
//   提示「网页客户端可更新 · 重新载入」，收起的會話欄多一顆鍵，設定「客户端」多一列「新版网页客户端」，由你決定。同一個新版只自己
//   換一次（換了還是舊的，例如拿到快取的頁面，就留給提示）。自己換的那一次，載入後提示「已更新到 …」。
// 原生版不做（新版本由使用者到發佈頁面下載）。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../logic/client_update.dart';
import '../platform/page.dart' as page;
import '../platform/platform.dart' show isWebApp;
import 'workspace.dart';

class ClientUpdate extends ChangeNotifier {
  ClientUpdate({
    required this.build,
    Future<String?> Function()? fetch,
    bool Function()? visible,
    VoidCallback? reloadPage,
    bool Function()? typing,
    String? Function(String key)? read,
    void Function(String key, String? value)? write,
  }) : _fetch = fetch ?? page.fetchDeployedBuild,
       _visible = visible ?? (() => page.pageVisible),
       _reloadPage = reloadPage ?? page.reloadPage,
       _typing = typing ?? _textFocused,
       _read = read ?? page.sessionValue,
       _write = write ?? page.setSessionValue;

  static final instance = ClientUpdate(build: const String.fromEnvironment('TAP_CODE_CLIENT_BUILD'));

  /// 這一頁編進去的建置號。
  final String build;

  final Future<String?> Function() _fetch;
  final bool Function() _visible;
  final VoidCallback _reloadPage;
  final bool Function() _typing;
  final String? Function(String key) _read;
  final void Function(String key, String? value) _write;

  /// 為了哪一個新版自己重新載入過（這個分頁）。
  static const _reloadedKey = 'tap-code.app.reloaded-for';

  /// 為了換版本重新載入（載入後提示「已更新到 …」）。
  static const _updatedKey = 'tap-code.app.updated';

  /// 部署了新版（這一頁還是舊的）。
  bool get ready => _ready;
  var _ready = false;

  /// 現在不適合重新載入的原因（設定、設定檔有沒保存的修改）：登記的人照自己的狀態回答。
  final _holds = <Object, bool Function()>{};

  void holdWhile(Object key, bool Function() active) => _holds[key] = active;

  void release(Object key) => _holds.remove(key);

  /// 手上有正在做的事：正在打字，或有登記的未保存修改。
  bool get busy => _typing() || _holds.values.any((active) => active());

  static bool _textFocused() =>
      FocusManager.instance.primaryFocus?.context?.findAncestorStateOfType<EditableTextState>() != null;

  /// 問一次部署的版本；[returning]（剛回到前景）時能換就直接換。
  Future<void> check({bool returning = false}) async {
    if (!_visible()) return;
    note(await _fetch(), returning: returning);
  }

  /// 部署的建置號是 [deployed]：跟這一頁不同就記下來。
  void note(String? deployed, {bool returning = false}) {
    if (!clientOutdated(build, deployed)) return;
    if (!_ready) {
      _ready = true;
      notifyListeners();
    }
    if (returning && _visible() && !busy) _reloadFor(deployed!);
  }

  void _reloadFor(String deployed) {
    if (_read(_reloadedKey) == deployed) return;
    _write(_reloadedKey, deployed);
    _write(_updatedKey, updatedMark(DateTime.now().millisecondsSinceEpoch));
    _reloadPage();
  }

  /// 點了「重新载入」：直接換（草稿本來就存著）。
  void reload() => _reloadPage();

  /// 為了套用更新重新載入：寫入 `_updatedKey`（可附此次更新的目標版本）後再重新載入，
  /// 讓重新載入後的工作區以 [takeUpdated] 顯示「已更新到 …」。
  void reloadAfterUpdate({String? version, VoidCallback? reloadPage}) {
    _write(_updatedKey, updatedMark(DateTime.now().millisecondsSinceEpoch, version: version));
    (reloadPage ?? _reloadPage)();
  }

  /// 最近一次 [takeUpdated] 讀到的目標版本（未指定時為 null，改由工作區使用 `/info` 的版本）。
  String? get updatedVersion => _updatedVersion;
  String? _updatedVersion;

  /// 剛為了換版本自己重新載入（取了就清掉）：工作區照它提示「已更新到 …」。
  bool takeUpdated() {
    final text = _read(_updatedKey);
    if (text == null) return false;
    _write(_updatedKey, null);
    final parsed = parseUpdatedMark(text, DateTime.now().millisecondsSinceEpoch);
    _updatedVersion = parsed.took ? parsed.version : null;
    return parsed.took;
  }

  Workspace? _workspace;
  ServerSpace? _space;
  var _watching = false;

  /// 網頁版：開始留意新版（打開頁面時問一次，之後照事件連線與回到前景）。
  void watch(Workspace workspace) {
    if (!isWebApp) return;
    _workspace?.removeListener(_follow);
    _workspace = workspace..addListener(_follow);
    _follow();
    if (_watching) return;
    _watching = true;
    page.watchPageVisibility((visible) {
      // 回到前景：問一次，部署了就趁這時換成新版（使用者剛回來，還沒開始做事）。
      if (visible) unawaited(check(returning: true));
    });
    unawaited(check());
  }

  /// 本機（給這個頁面的那台）換了：改聽那一台的事件連線。
  void _follow() {
    final space = _workspace?.spaces.where((space) => !space.direct && space.relay == null).firstOrNull;
    if (identical(space, _space)) return;
    _space?.unlisten(_message);
    _space?.offReady(_connected);
    _space = space;
    space?.listen(_message);
    space?.onReady(_connected);
  }

  void _message(Map<String, dynamic> message) {
    if (message['type'] == 'version') unawaited(check());
  }

  /// 事件連線（重新）連上：斷線多半是部署了新版，問一次。
  void _connected() => unawaited(check());
}
