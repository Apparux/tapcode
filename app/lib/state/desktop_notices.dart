// macOS 客户端的系統通知：Flutter 客户端經 `/push/stream` 訂閱並轉發系統通知。
// 照舊的 Tap-Code.app（macos/Sources/TapCode/Notifier.swift）：
// - 設定「通知」的「系统通知」開著、系統也已允許時，連著目前工作區那台伺服器（記住的伺服器裡選著的那一台）的通知串流；斷線時（後端
//   重啟、睡眠醒來）隔一段時間再連，越隔越久、最多 30 秒，一分鐘都沒有東西（後端每 20 秒一行註解）也當成斷線；換伺服器、重新登入
//   就換一條；憑據失效（401）時停下，等工作區換一把。
// - 要不要提醒全由後端判斷：任何一台裝置的頁面在眼前就不送（server/src/push.rs 的 quiet）。這個 App 在前景時照事件連線回報在眼前
//   （pages/workspace.dart 的 didChangeAppLifecycleState，macOS 換到別的程式時是 inactive，算不在眼前），所以只在視窗不在前景時收到。
// - 收到一則就顯示成系統通知：同一個會話同一個識別碼，新的取代舊的；程序坞圖示寫卡在你身上的會話數。本機會話等你批准時先問一次
//   會話清單，是單純的權限請求就加上「允许」「拒绝」（其他伺服器轉來的不加，回應要經那台）。
// - 點通知：打開那台伺服器的那個會話（AppLinks，跟點 Bark 通知的 tapcode:// 同一套「下一步」），這一輪完成的直接看交付卡。按下
//   「允许」「拒绝」：不打開視窗，經後端的審批接口回應；沒有生效時換成一則說明原因的通知。
// 原生那一層見 platform/notice_channel.dart。關掉視窗 App 就結束（macos/Runner/AppDelegate.swift），之後不再提醒。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;

import '../api/api.dart';
import '../api/events.dart' show backoff;
import '../api/models.dart' show Approval;
import '../logic/push_notice.dart';
import '../platform/notice_channel.dart';
import 'app_links.dart';
import 'prefs.dart';
import 'servers.dart';
import 'web_push.dart' show PushTest;

/// 一條通知串流的連線。
class _Link {
  _Link(this.server);

  final Server server;
  var stopped = false;
  var open = false;
  http.Client? client;
  void Function()? cancel;
  final _stopped = Completer<void>();

  void stop() {
    if (stopped) return;
    stopped = true;
    cancel?.call();
    client?.close();
    _stopped.complete();
  }
}

class DesktopNotices extends ChangeNotifier {
  DesktopNotices({
    NoticePlatform? platform,
    http.Client Function()? client,
    Api Function(Server server)? api,
    Duration Function(int attempt)? delay,
    this.silence = const Duration(seconds: 60),
    bool? supported,
  }) : _platform = platform ?? const NoticeChannel(),
       _newClient = client != null ? ((_) => client()) : ((server) => server.transport.client()),
       _api = api ?? ((server) => Api(server.connectAddress, server.token, '/api/v1', server.transport)),
       _delay = delay ?? backoff,
       supported = supported ?? NoticeChannel.supported;

  static final instance = DesktopNotices();

  /// 只有 macOS 版有（iOS 在背景會被暫停，網頁版用 Web Push）。
  final bool supported;

  final NoticePlatform _platform;

  /// 通知串流用的連線（一條一個，收掉時關掉它）。
  /// 通知串流的連線經那台的連線層開（測試換成假的）。
  final http.Client Function(Server server) _newClient;

  /// 問會話清單、回應審批用的（目前那台或發出通知的那台）。
  final Api Function(Server server) _api;
  final Duration Function(int attempt) _delay;

  /// 這麼久都沒有東西就當成斷線（後端每 20 秒一行註解）。
  final Duration silence;

  /// 系統的通知權限：default（還沒問過）、denied、granted。
  String get permission => _permission;
  var _permission = 'default';

  /// 連著哪一台的通知串流（還在連、等著重連的也算）；沒開、權限沒給時是 null。
  Server? get server => _link?.stopped == false ? _link?.server : null;

  /// 通知串流現在連著。
  bool get streaming => _link?.open == true;

  Servers? _servers;
  Prefs? _prefs;
  _Link? _link;
  AppLifecycleListener? _lifecycle;
  var _ready = Completer<Servers>();
  Future<void> _showing = Future.value();

  /// 在 runApp 之前：開始收點通知、按按鈕（點通知打開 App 的那一次先拿走），讀一次權限。
  Future<void> listen() async {
    if (!supported) return;
    try {
      await _platform.listen(_received);
    } catch (error) {
      debugPrint('读取启动时的通知操作失败：$error');
    }
    await refresh();
  }

  /// 跟著目前工作區那台伺服器（記住的伺服器裡選著的那一台，工作區的根）與「系统通知」的開關。回到前景時重讀權限（可能在系統設定裡改過）。
  void watch(Servers servers, Prefs prefs) {
    if (!supported) return;
    _servers?.removeListener(_follow);
    _prefs?.removeListener(_follow);
    _servers = servers..addListener(_follow);
    _prefs = prefs..addListener(_follow);
    _lifecycle ??= AppLifecycleListener(onResume: () => unawaited(refresh()));
    if (_ready.isCompleted) _ready = Completer<Servers>();
    if (servers.loaded) {
      _ready.complete(servers);
    } else {
      void loaded() {
        if (!servers.loaded) return;
        servers.removeListener(loaded);
        if (!_ready.isCompleted && identical(_servers, servers)) _ready.complete(servers);
      }

      servers.addListener(loaded);
    }
    _follow();
  }

  /// 重讀系統的通知權限。
  Future<void> refresh() async {
    try {
      _setPermission(await _platform.permission());
    } catch (_) {
      // 原生那邊沒有這個通道（舊的殼）：當成還沒問過。
    }
  }

  /// 向系統要權限（設定「系统通知」打開的當下），傳回之後的權限。
  Future<String> request() async {
    final result = await _platform.request();
    _setPermission(result);
    return result;
  }

  void _setPermission(String value) {
    if (value == _permission) return;
    _permission = value;
    _follow();
    notifyListeners();
  }

  /// 設定「测试通知」：後端送一則測試通知到通知串流（連著它的 App 各顯示一則；server/src/push.rs 的 test，`local`）。
  Future<PushTest> test(Api api) async {
    final json = await api.post<Map<String, dynamic>>('/push/test', {'local': true});
    return (ok: json['ok'] == true, status: null, reason: json['reason'] as String?);
  }

  /// 開關、權限、目前的伺服器改變時：換一條連線，或收掉。
  void _follow() {
    final active = _servers?.active;
    final target = _prefs?.notify == true && _permission == 'granted' && active != null && !active.needsReverify
        ? active
        : null;
    final link = _link;
    if (link != null &&
        target != null &&
        link.server.id == target.id &&
        link.server.connectAddress == target.connectAddress &&
        link.server.activeRoute == target.activeRoute &&
        link.server.token == target.token) {
      return;
    }
    if (link == null && target == null) return;
    link?.stop();
    _link = target == null ? null : _Link(target);
    if (_link case final next?) unawaited(_run(next));
    notifyListeners();
  }

  Future<void> _run(_Link link) async {
    var attempt = 0;
    while (!link.stopped) {
      final client = link.client = _newClient(link.server);
      try {
        final request = http.Request('GET', Uri.parse('${link.server.connectAddress}/api/v1/push/stream'))
          ..headers['Authorization'] = 'Bearer ${link.server.token}'
          ..headers['Accept'] = 'text/event-stream';
        if (Api.userAgent case final agent?) request.headers['User-Agent'] = agent;
        final response = await client.send(request).timeout(Api.timeout);
        if (link.stopped) {
          // 等回應的期間已收掉（關掉開關、換伺服器）。
          unawaited(response.stream.drain<void>().catchError((Object _) {}));
          return;
        }
        if (response.statusCode == 401) {
          // 憑據失效：工作區會回到登入頁或換一把（換過才重連，見 _follow），這裡不再一直試。
          unawaited(response.stream.drain<void>().catchError((Object _) {}));
          link.stop();
          notifyListeners();
          return;
        }
        if (response.statusCode == 200) {
          attempt = 0;
          await _read(link, response.stream);
        } else {
          unawaited(response.stream.drain<void>().catchError((Object _) {}));
        }
      } catch (_) {
        // 連不上、斷線、太久沒有東西：隔一段時間再連。
      } finally {
        client.close();
        link.cancel = null;
        if (link.open) {
          link.open = false;
          notifyListeners();
        }
      }
      if (link.stopped) return;
      await Future.any([Future<void>.delayed(_delay(attempt)), link._stopped.future]);
      attempt += 1;
    }
  }

  /// 讀一條連上的串流，到它結束、出錯、太久沒有東西，或連線收掉。
  Future<void> _read(_Link link, Stream<List<int>> body) {
    final done = Completer<void>();
    void finish() {
      if (!done.isCompleted) done.complete();
    }

    final subscription = body
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .timeout(silence)
        .transform(const SseDecoder())
        .listen(
          (data) {
            final notice = PushNotice.parse(data);
            if (notice != null && !link.stopped) _enqueue(notice, link.server);
          },
          onError: (Object _) => finish(),
          onDone: finish,
          cancelOnError: true,
        );
    link.cancel = () {
      unawaited(subscription.cancel());
      finish();
    };
    link.open = true;
    notifyListeners();
    return done.future;
  }

  /// 照收到的順序顯示（等你的那一則要先問會話清單，不讓後到的「完成了」被它蓋掉）。
  void _enqueue(PushNotice notice, Server server) {
    _showing = _showing.then((_) => _show(notice, server)).catchError((Object error) {
      debugPrint('系统通知显示失败：$error');
    });
  }

  Future<void> _show(PushNotice notice, Server server) async {
    String? session;
    String? approval;
    if (notice.waitingSession case final id?) {
      try {
        final list = await _api(server).get<List<dynamic>>('/sessions');
        for (final item in list) {
          if (item is! Map || item['id'] != id || item['approval'] is! Map) continue;
          final request = Approval.fromJson((item['approval'] as Map).cast<String, dynamic>());
          if (decidableApproval(request)) (session, approval) = (id, request.id);
        }
      } catch (_) {
        // 問不到：照舊顯示，只是沒有按鈕。
      }
    }
    final failure = await _platform.show(
      id: notice.tag,
      title: notice.title,
      body: notice.body,
      info: noticeInfo(notice, server.id, session: session, approval: approval),
      actions: approval != null,
      badge: notice.badge,
    );
    if (failure != null) debugPrint('系统通知未显示：$failure');
  }

  void _received(Object? raw) {
    final tap = NoticeTap.fromChannel(raw);
    if (tap == null) return;
    switch (tap.action) {
      case NoticeAction.open:
        if (tap.link case final link?) AppLinks.instance.open(link);
      case NoticeAction.allow || NoticeAction.deny:
        unawaited(_decide(tap));
    }
  }

  /// 通知上按下「允许」或「拒绝」：照會話裡的卡片回應（POST /sessions/<會話>/approvals/<請求>）。沒有生效（已經在別處處理過、
  /// 後端連不上）時換成一則說明原因的通知。點通知打開 App 的那一次，記住的伺服器可能還沒讀好：等它讀好。
  Future<void> _decide(NoticeTap tap) async {
    final decision = tap.decision;
    if (decision == null) return;
    final allow = tap.action == NoticeAction.allow;
    final servers = await _ready.future
        .then<Servers?>((servers) => servers)
        .timeout(const Duration(seconds: 10), onTimeout: () => null);
    final server = servers?.list.where((server) => server.id == tap.server).firstOrNull;
    String? failure;
    if (server == null) {
      failure = '此设备未保存该服务器';
    } else {
      try {
        await _api(server).post<Object?>(
          '/sessions/${Uri.encodeComponent(decision.session)}/approvals/${Uri.encodeComponent(decision.approval)}',
          {'decision': allow ? 'allow' : 'deny'},
        );
      } on ApiError catch (error) {
        failure = error.message;
      } catch (error) {
        failure = '$error';
      }
    }
    if (failure == null) return;
    debugPrint('通知上的「${allow ? '允许' : '拒绝'}」未生效：$failure');
    await _platform.show(
      id: decision.session,
      title: tap.title,
      body: decisionFailure(allow, failure),
      info: {'server': tap.server, 'url': tap.info['url'] ?? '/'},
    );
  }

  @visibleForTesting
  void reset() {
    _link?.stop();
    _link = null;
    _servers?.removeListener(_follow);
    _prefs?.removeListener(_follow);
    _servers = null;
    _prefs = null;
    _lifecycle?.dispose();
    _lifecycle = null;
    _ready = Completer<Servers>();
    _permission = 'default';
  }
}
