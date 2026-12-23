// 同一個網址換成 Flutter 網頁版時（後端的 TAP_CODE_MAIN_SITE=flutter），接手舊 React 網頁端
// 留在這個網站 localStorage 裡的登入與草稿：打開就是登入的狀態，寫到一半的話不丟。React 存的格式見 logic/react_handoff.dart。
// 只有網頁版做；Flutter 網頁版在自己的網址（另一個來源）時讀不到 React 的資料，這裡什麼都不做。
//
// - 憑據：Flutter 這邊還沒有記住的伺服器時，拿 React 存的那一把（與裝置 ID）連上給頁面的這台，確認可用就記住（React 只在勾著
//   「记住此设备」時存，這邊也當成記住）。React 那一份留著：切回 React 時仍是登入的狀態。那台說憑據不能用（401）時照 React 的
//   做法拿掉它；連不上、逾時就照舊顯示登入頁，下次打開再試。
// - 草稿、逐行評論、交叉審查的記號：每次打開都搬（切回 React 期間寫的也接得到）。這邊沒有的才放進來；搬好的（與內容本來就
//   一樣的）從 React 那邊拿掉，免得下次打開又放回來（送出之後清掉的草稿又出現）；兩邊都有、內容不同的留著 React 那一份，不丟字。
// - 系統通知：接手憑據時 React 開著「系统通知」就一起打開。瀏覽器的推送訂閱屬於 service worker 的登記，換成 Flutter 的 sw.js
//   之後還在，打開頁面時照舊交給後端一次（state/web_push.dart），後端的訂閱紀錄不動。
// - Flutter 這邊不再記住給頁面的那一台（退出登錄、關掉「记住此设备」、不記住地登入、憑據失效被移除）時，React 留下的憑據與草稿
//   一起拿掉（跟 React 的 forgetDevice 一樣），下次打開不會又接手登入。
import 'dart:async';
import 'dart:convert';

import '../api/address.dart';
import '../api/api.dart';
import '../logic/react_handoff.dart';
import '../platform/page.dart' as page;
import '../platform/platform.dart' show isWebApp, pageOrigin;
import 'prefs.dart';
import 'servers.dart';
import 'sign_in.dart';

/// 這個網站的 localStorage（測試換成 [MemoryBrowserStorage]）。
abstract class BrowserStorage {
  String? read(String key);
  void remove(String key);
  Iterable<String> get keys;
}

class _PageStorage implements BrowserStorage {
  const _PageStorage();

  @override
  String? read(String key) => page.localValue(key);

  @override
  void remove(String key) => page.removeLocalValue(key);

  @override
  Iterable<String> get keys => page.localKeys();
}

class MemoryBrowserStorage implements BrowserStorage {
  MemoryBrowserStorage([Map<String, String>? values]) : values = {...?values};

  final Map<String, String> values;

  @override
  String? read(String key) => values[key];

  @override
  void remove(String key) => values.remove(key);

  @override
  Iterable<String> get keys => values.keys;
}

/// 拿 React 的憑據連上 [address]：確認能用、知道那台是誰（不另外換成新的裝置憑據）。
typedef HandoffConnect = Future<Server> Function(String address, String token);

class ReactHandoff {
  ReactHandoff({
    required this.storage,
    required this.origin,
    required this.prefs,
    HandoffConnect? connect,
    this.timeout = const Duration(seconds: 15),
  }) : _connect = connect ?? ((address, token) => signIn(address, token, register: false, phone: false));

  /// 網頁版：給頁面的那一台；原生版沒有 React 留下的東西（null）。
  static ReactHandoff? forPage(Prefs prefs) {
    final origin = pageOrigin;
    if (!isWebApp || origin == null) return null;
    return ReactHandoff(storage: const _PageStorage(), origin: origin, prefs: prefs);
  }

  final BrowserStorage storage;

  /// 頁面的來源（`https://tap.example.com`），就是 React 存憑據時連的那一台。
  final String origin;
  final Prefs prefs;
  final HandoffConnect _connect;

  /// 連上那台最多等多久；超過就照舊顯示登入頁。
  final Duration timeout;

  bool _samePage(String address) {
    try {
      return normalizeAddress(address) == normalizeAddress(origin);
    } on FormatException {
      return false;
    }
  }

  /// 讀完記住的伺服器之後、登入頁或工作區出現之前（見 servers.dart 的 [Servers.adopt]）：傳回接手的那一台（要記住）；
  /// 沒有接手時是 null。草稿接到給頁面的那一台（剛接手的，或本來就記住的）。
  Future<Server?> adopt(List<Server> saved) async {
    final adopted = saved.isEmpty ? await _adoptCredential() : null;
    final target = adopted ?? saved.where((server) => _samePage(server.address)).firstOrNull;
    if (target != null) _adoptDrafts(target.id);
    return adopted;
  }

  Future<Server?> _adoptCredential() async {
    final token = reactCredential(storage.read(reactCredentialKey));
    if (token == null) return null;
    final Server server;
    try {
      server = await _connect(origin, token).timeout(timeout);
    } on ApiError catch (error) {
      // 那台不認這把憑據（已撤銷、已過期）：React 自己遇到也會拿掉（App.tsx 的 expired → forgetDevice）。草稿留著，登入後再接手。
      if (error.status == 401) {
        storage.remove(reactCredentialKey);
        storage.remove(reactDeviceKey);
      }
      return null;
    } catch (_) {
      // 連不上、逾時、協定版本不合：這次照舊顯示登入頁，下次打開再試。
      return null;
    }
    final device = storage.read(reactDeviceKey) ?? '';
    if (reactNotify(storage.read(reactPrefsKey))) prefs.notify = true;
    return device.isEmpty ? server : server.copyWith(device: device);
  }

  void _adoptDrafts(String server) {
    final entries = <String, String>{
      for (final key in [...storage.keys])
        if (key.startsWith(reactDraftPrefix)) key: ?storage.read(key),
    };
    if (entries.isEmpty) return;
    final found = readReactDrafts(entries);
    for (final session in prefs.drafts.adopt(server, found.drafts)) {
      storage.remove(reactDraftKey(session));
    }
    for (final MapEntry(key: session, value: comments) in found.comments.entries) {
      final mine = prefs.diffComments(session);
      if (mine.isEmpty) {
        prefs.setDiffComments(session, comments);
      } else if (jsonEncode(mine) != jsonEncode(comments)) {
        continue;
      }
      storage.remove(reactCommentsKey(session));
    }
    if (found.reviewsKept) {
      // 只是「處理到哪裡」的記號：兩邊都有時照這邊的。
      final mine = prefs.reviewMarks;
      if (found.reviews.keys.any((session) => !mine.containsKey(session))) {
        prefs.reviewMarks = {...found.reviews, ...mine};
      }
      storage.remove(reactReviewsKey);
    }
  }

  /// Flutter 這邊不再記住 [server]（見 servers.dart 的 [Servers.forgotten]）：是給頁面的那一台時，React 留下的憑據與草稿一起
  /// 拿掉（React 的 forgetDevice），下次打開不會又接手登入。
  void forget(Server server) {
    if (!_samePage(server.address)) return;
    storage.remove(reactCredentialKey);
    storage.remove(reactDeviceKey);
    for (final key in [...storage.keys]) {
      if (key.startsWith(reactDraftPrefix)) storage.remove(key);
    }
  }
}
