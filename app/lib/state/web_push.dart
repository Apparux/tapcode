// 系統推送（Web Push，網頁端 web/src/push.ts）：頁面關著、手機鎖屏時也收得到「需要你」與「这一轮完成了」。推不推、推什麼都由後端
// 判斷（任何一台裝置的頁面在眼前就不推，server/src/push.rs）；這裡只負責向瀏覽器訂閱、把訂閱交給後端，以及關掉時取消。訂閱綁在
// 這台裝置的訪問憑據上，撤銷憑據時後端一併刪除。通知由 app/web/sw.js 顯示，點了經 `open` 訊息回到 `#/s/<會話>`。
// 只有網頁版做（原生版沒有 APNs，iPhone 使用通知渠道的 Bark）。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../api/api.dart';
import '../logic/page_route.dart';
import '../platform/page.dart' as page;
import '../platform/platform.dart' show isWebApp;
import '../logic/app_link.dart';
import 'app_links.dart';
import 'prefs.dart';
import 'workspace.dart';

/// 測試推送的結果：推送服務拒絕時帶回狀態碼與原因（例如 Apple 不收聯絡方式）。
typedef PushTest = ({bool ok, int? status, String? reason});

/// 後端給的公鑰（base64url，不帶 `=`）。
Uint8List fromBase64Url(String text) => base64Url.decode(base64Url.normalize(text));

/// 「测试推送」那一列寫的結果（網頁端 NotifySetting.tsx 的 test）。
String pushTestText(PushTest result) => result.ok
    ? '已发送，几秒内会收到'
    : result.status != null
    ? '推送服务没有接受（${result.status}）：${result.reason ?? '原因不明'}'
    : result.reason ?? '发送失败';

class WebPush extends ChangeNotifier {
  WebPush._();

  static final instance = WebPush._();

  /// 這台裝置現在有推送訂閱（交給後端了）。
  bool get active => _active;
  var _active = false;

  void _setActive(bool value) {
    if (_active == value) return;
    _active = value;
    notifyListeners();
  }

  Future<Uint8List?>? _key;
  Future<void>? _subscribing;

  /// 後端的 VAPID 公鑰；舊版後端沒有推送時是 null。
  Future<Uint8List?> _serverKey(Api api) => _key ??= api
      .get<Map<String, dynamic>>('/push/key')
      .then<Uint8List?>(
        (json) => fromBase64Url(json['publicKey'] as String),
        onError: (Object error) {
          _key = null;
          if (error is ApiError && error.status == 404) return null;
          throw error;
        },
      );

  /// 向瀏覽器訂閱並交給後端。重複呼叫也安全：同一份訂閱在後端只會更新；同時呼叫（設定的開關與打開頁面時的同步）共用同一次，
  /// 不會在換訂閱的途中交錯。
  Future<void> subscribe(Api api) => _subscribing ??= _subscribe(api).whenComplete(() => _subscribing = null);

  Future<void> _subscribe(Api api) async {
    final key = await _serverKey(api);
    if (key == null) throw StateError('执行内核版本不支持推送');
    final subscription = await page.pushSubscribe(key);
    await api.post<Object?>('/push/subscriptions', subscription);
    _setActive(true);
  }

  /// 關掉提醒或退出登錄：先請後端刪掉，再取消瀏覽器的訂閱。
  Future<void> unsubscribe(Api api) async {
    if (!isWebApp) return;
    _setActive(false);
    // 正在訂閱（剛打開又馬上關掉）：等它做完再取消，免得取消之後又交給後端。
    try {
      await _subscribing;
    } catch (_) {}
    final endpoint = await page.pushEndpoint();
    if (endpoint == null) return;
    try {
      await api.deleteWith<Object?>('/push/subscriptions', {'endpoint': endpoint});
    } catch (_) {}
    await page.pushUnsubscribe();
  }

  /// 推一則測試通知到這台裝置。
  Future<PushTest> test(Api api) async {
    final endpoint = await page.pushEndpoint();
    if (endpoint == null) return (ok: false, status: null, reason: '这台设备还没有订阅推送');
    final json = await api.post<Map<String, dynamic>>('/push/test', {'endpoint': endpoint});
    return (ok: json['ok'] == true, status: (json['status'] as num?)?.toInt(), reason: json['reason'] as String?);
  }

  Workspace? _workspace;
  Prefs? _prefs;
  ServerSpace? _space;
  var _watching = false;

  /// 網頁版：登記 service worker、聽它送來的訊息；本機（給這個頁面的那台）每換一次（打開頁面、登入）確認一次訂閱。
  void watch(Workspace workspace, Prefs prefs) {
    if (!isWebApp) return;
    _prefs = prefs;
    _workspace?.removeListener(_follow);
    _workspace = workspace..addListener(_follow);
    _follow();
    if (_watching) return;
    _watching = true;
    unawaited(page.registerWorker());
    page.watchWorkerMessages(_message);
  }

  void _follow() {
    final space = _workspace?.spaces.where((space) => !space.direct && space.relay == null).firstOrNull;
    if (identical(space, _space)) return;
    _space = space;
    _sync();
  }

  /// 提醒開著、權限也給了：確認訂閱還在並交給後端（後端重建了資料、瀏覽器換了訂閱都會補上）。
  void _sync() {
    final api = _space?.api;
    if (api == null) return;
    if (_prefs?.notify != true || page.notificationPermission != 'granted' || page.pushUnavailable() != null) {
      _setActive(false);
      return;
    }
    unawaited(subscribe(api).catchError((Object _) => _setActive(false)));
  }

  /// service worker 送來的：推送服務換了訂閱（`push-renew`，再交一次），或點了通知（`open`，換到那個會話）。
  void _message(Map<String, Object?> data) {
    switch (data['type']) {
      case 'push-renew':
        _sync();
      case 'open':
        final url = data['url'];
        if (url is! String) return;
        if (notificationPool(url) case final pool?) AppLinks.instance.open(AppLink.pool(pool));
        final route = notificationRoute(url);
        if (route != null) AppLinks.instance.openSession(route.session, result: route.result);
    }
  }
}
