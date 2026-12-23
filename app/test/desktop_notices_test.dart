// macOS 客户端的系統通知（lib/state/desktop_notices.dart）：「系统通知」開著、系統也已允許才連目前那台的通知串流；收到的每一則交給
// 原生那一層顯示（等你批准的單純權限請求帶「允许」「拒绝」）；斷線、太久沒有東西時重連，憑據失效時停下，換伺服器、重新登入時換
// 一條；點通知照 AppLinks 打開那台的那個會話，按下「允许」「拒绝」時經審批接口回應，沒有生效時換成說明原因的那一則。原生那一層、
// 串流與後端都是假的。
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/logic/app_link.dart';
import 'package:tap_code/platform/notice_channel.dart';
import 'package:tap_code/state/app_links.dart';
import 'package:tap_code/state/desktop_notices.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';

/// 假的原生那一層：記下顯示的每一則。
class _Platform implements NoticePlatform {
  var status = 'granted';
  var answer = 'granted';
  final shown = <Map<String, Object?>>[];
  void Function(Object? tap)? tap;

  @override
  Future<String> permission() async => status;

  @override
  Future<String> request() async => status = answer;

  @override
  Future<String?> show({
    required String id,
    required String title,
    required String body,
    required Map<String, String> info,
    bool actions = false,
    int? badge,
  }) async {
    shown.add({'id': id, 'title': title, 'body': body, 'info': info, 'actions': actions, 'badge': badge});
    return null;
  }

  @override
  Future<void> listen(void Function(Object? tap) tap) async => this.tap = tap;
}

/// 假的後端（會話清單與審批）：記下收到的請求。
class _Api extends Api {
  _Api(Server server, this.log, this.sessions, this.decide) : super(server.address, server.token);

  final List<String> log;
  final List<Object?> sessions;
  final Object? Function(String path, Object? body) decide;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    log.add('GET $address$path');
    return jsonDecode(jsonEncode(sessions)) as T;
  }

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    log.add('POST $address$path ${jsonEncode(body)}');
    final result = decide(path, body);
    if (result is ApiError) throw result;
    return jsonDecode(jsonEncode(result)) as T;
  }
}

/// 一條假的通知串流：測試往裡面寫 SSE 的字，關掉即後端結束串流。
class _Stream {
  _Stream(this.request);

  final http.BaseRequest request;
  final controller = StreamController<List<int>>();
  var cancelled = false;

  void send(String text) => controller.add(utf8.encode(text));
  void notice(Map<String, Object?> json) => send('data: ${jsonEncode(json)}\n\n');
}

class _Harness {
  _Harness({this.status = 200, Duration silence = const Duration(seconds: 60)}) {
    notices = DesktopNotices(
      platform: platform,
      supported: true,
      silence: silence,
      delay: (_) => Duration.zero,
      api: (server) => _Api(server, log, sessions, decide),
      client: () => MockClient.streaming((request, _) async {
        final stream = _Stream(request);
        stream.controller.onCancel = () => stream.cancelled = true;
        streams.add(stream);
        opened.add(stream);
        return http.StreamedResponse(stream.controller.stream, status);
      }),
    );
  }

  int status;
  final platform = _Platform();
  late final DesktopNotices notices;
  final streams = <_Stream>[];
  final log = <String>[];
  final sessions = <Object?>[];
  Object? Function(String path, Object? body) decide = (_, _) => const {'ok': true};
  final opened = StreamController<_Stream>.broadcast();

  Future<_Stream> next() => opened.stream.first.timeout(const Duration(seconds: 2));
}

const _a = Server(id: 'backend-a', name: '甲', address: 'http://a.test', token: 'token-a', selected: true);
const _b = Server(id: 'backend-b', name: '乙', address: 'http://b.test', token: 'token-b');

Future<void> _settle() async {
  for (var i = 0; i < 10; i += 1) {
    await Future<void>.delayed(Duration.zero);
  }
}

Future<(Servers, Prefs)> _watch(_Harness harness, {bool notify = true}) async {
  final servers = Servers(MemoryStore([_a, _b]));
  await servers.load();
  final prefs = Prefs.memory(notify ? {'notify': true} : null);
  await harness.notices.listen();
  harness.notices.watch(servers, prefs);
  return (servers, prefs);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(AppLinks.instance.reset);

  test('「系统通知」關著、權限沒給時不連；打開之後連目前那台的通知串流，帶憑據', () async {
    final harness = _Harness()..platform.status = 'default';
    final (_, prefs) = await _watch(harness, notify: false);
    await _settle();
    expect(harness.streams, isEmpty);
    expect(harness.notices.server, isNull);

    // 打開開關時先要權限（設定的「系统通知」），允許後才連。
    prefs.notify = true;
    await _settle();
    expect(harness.streams, isEmpty);
    final first = harness.next();
    expect(await harness.notices.request(), 'granted');
    final stream = await first;
    expect(stream.request.url.toString(), 'http://a.test/api/v1/push/stream');
    expect(stream.request.headers['Authorization'], 'Bearer token-a');
    expect(stream.request.headers['Accept'], 'text/event-stream');
    expect(harness.notices.server?.id, 'backend-a');
    await _settle();
    expect(harness.notices.streaming, isTrue);

    // 關掉：收掉連線。
    prefs.notify = false;
    await _settle();
    expect(stream.cancelled, isTrue);
    expect(harness.notices.server, isNull);
    harness.notices.reset();
  });

  test('收到的每一則照順序顯示：等你批准的單純權限請求帶「允许」「拒绝」，其他的不帶', () async {
    final harness = _Harness();
    harness.sessions.addAll([
      {
        'id': 's1',
        'approval': {'id': 'a1', 'tool': 'Bash', 'summary': 'npm ci'},
      },
      {
        'id': 's2',
        'approval': {
          'id': 'a2',
          'tool': 'AskUserQuestion',
          'summary': '',
          'questions': [
            {'question': '用哪一个？', 'options': <Object?>[]},
          ],
        },
      },
    ]);
    final first = harness.next();
    await _watch(harness);
    final stream = await first;
    stream.send(':\n\n');
    stream.notice({
      'title': '修复登录 · Claude Code',
      'body': '等你批准 · 运行 npm ci',
      'tag': 's1',
      'url': '/#/s/s1',
      'event': 'needs_you',
      'badge': 2,
    });
    stream.notice({'title': '提问 · Claude Code', 'body': '等你回答 · 用哪一个？', 'tag': 's2', 'url': '/#/s/s2', 'badge': 2});
    stream.notice({
      'title': '修复登录 · Claude Code',
      'body': '完成了 · 修复完成',
      'tag': 's1',
      'url': '/#/s/s1?result',
      'badge': 1,
    });
    stream.notice({'title': '另一台 · 乙', 'body': '在等你回应', 'tag': 'r1:s9', 'url': '/#/s/s9', 'relayed': true, 'badge': 1});
    stream.send('data: 不是 JSON\n\n');
    stream.notice({'title': 'Tap-Code', 'body': '测试通知：这台设备收得到推送', 'tag': 'tap-code-test', 'url': '/'});
    await _settle();
    expect(harness.platform.shown, [
      {
        'id': 's1',
        'title': '修复登录 · Claude Code',
        'body': '等你批准 · 运行 npm ci',
        'info': {'server': 'backend-a', 'url': '/#/s/s1', 'session': 's1', 'approval': 'a1'},
        'actions': true,
        'badge': 2,
      },
      {
        'id': 's2',
        'title': '提问 · Claude Code',
        'body': '等你回答 · 用哪一个？',
        'info': {'server': 'backend-a', 'url': '/#/s/s2'},
        'actions': false,
        'badge': 2,
      },
      {
        'id': 's1',
        'title': '修复登录 · Claude Code',
        'body': '完成了 · 修复完成',
        'info': {'server': 'backend-a', 'url': '/#/s/s1?result'},
        'actions': false,
        'badge': 1,
      },
      {
        'id': 'r1:s9',
        'title': '另一台 · 乙',
        'body': '在等你回应',
        'info': {'server': 'backend-a', 'url': '/#/s/s9'},
        'actions': false,
        'badge': 1,
      },
      {
        'id': 'tap-code-test',
        'title': 'Tap-Code',
        'body': '测试通知：这台设备收得到推送',
        'info': {'server': 'backend-a', 'url': '/'},
        'actions': false,
        'badge': null,
      },
    ]);
    // 只有本機會話等你的那兩則會問會話清單（轉來的、完成的、測試通知不問）。
    expect(harness.log, ['GET http://a.test/sessions', 'GET http://a.test/sessions']);
    harness.notices.reset();
  });

  test('後端結束串流（重啟）、太久沒有東西時重連；伺服器回錯誤時也再試', () async {
    final harness = _Harness(silence: const Duration(milliseconds: 300));
    var next = harness.next();
    await _watch(harness);
    final first = await next;
    next = harness.next();
    await first.controller.close();
    final second = await next;
    second.notice({'title': '甲', 'tag': 's1', 'url': '/#/s/s1?result'});
    await _settle();
    expect(harness.platform.shown.single['body'], '');

    // 一直沒有東西（連註解都沒有）：當成斷線。
    next = harness.next();
    final third = await next;
    expect(second.cancelled, isTrue);
    expect(third.request.url, second.request.url);
    expect(harness.streams, hasLength(3));

    // 回 502（反向代理還連不上後端）：再試。
    harness.status = 502;
    next = harness.next();
    await third.controller.close();
    await next;
    harness.status = 200;
    await harness.next();
    expect(harness.streams.length, greaterThanOrEqualTo(5));
    harness.notices.reset();
  });

  test('憑據失效（401）時停下；重新登入（換成新的憑據）、換伺服器時換一條', () async {
    final harness = _Harness(status: 401);
    final first = harness.next();
    final (servers, _) = await _watch(harness);
    await first;
    await _settle();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(harness.streams, hasLength(1));
    expect(harness.notices.server, isNull);

    harness.status = 200;
    var next = harness.next();
    await servers.add(_a.copyWith(token: 'token-a2'), remember: true);
    final renewed = await next;
    expect(renewed.request.headers['Authorization'], 'Bearer token-a2');

    next = harness.next();
    await servers.select(_b.id);
    final other = await next;
    expect(other.request.url.toString(), 'http://b.test/api/v1/push/stream');
    await _settle();
    expect(renewed.cancelled, isTrue);
    expect(harness.notices.server?.id, 'backend-b');
    harness.notices.reset();
  });

  test('點通知：照 AppLinks 打開那台伺服器的那個會話，這一輪完成的直接看交付卡', () async {
    final harness = _Harness();
    await _watch(harness);
    harness.platform.tap!({
      'action': 'open',
      'title': '修复登录 · Claude Code',
      'info': {'server': 'backend-b', 'url': '/#/s/s7?result'},
    });
    expect(AppLinks.instance.pending, const AppLink(session: 's7', servers: ['backend-b'], result: true));
    AppLinks.instance.done();
    // 沒有會話的（測試通知）：只把視窗叫到前面（原生那邊做）。
    harness.platform.tap!({
      'action': 'open',
      'info': {'server': 'backend-a', 'url': '/'},
    });
    expect(AppLinks.instance.pending, isNull);
    harness.notices.reset();
  });

  test('按下「允许」「拒绝」：經發出通知的那台的審批接口回應；沒有生效時換成說明原因的那一則', () async {
    final harness = _Harness();
    await _watch(harness);
    harness.platform.tap!({
      'action': 'allow',
      'title': '修复登录 · Claude Code',
      'info': {'server': 'backend-b', 'url': '/#/s/s1', 'session': 's1', 'approval': 'a1'},
    });
    await _settle();
    expect(harness.log, ['POST http://b.test/sessions/s1/approvals/a1 {"decision":"allow"}']);
    expect(harness.platform.shown, isEmpty);

    harness.decide = (_, _) => const ApiError('该请求已处理', 409);
    harness.platform.tap!({
      'action': 'deny',
      'title': '修复登录 · Claude Code',
      'info': {'server': 'backend-a', 'url': '/#/s/s1', 'session': 's1', 'approval': 'a1'},
    });
    await _settle();
    expect(harness.log.last, 'POST http://a.test/sessions/s1/approvals/a1 {"decision":"deny"}');
    expect(harness.platform.shown, [
      {
        'id': 's1',
        'title': '修复登录 · Claude Code',
        'body': '拒绝未生效：该请求已处理',
        'info': {'server': 'backend-a', 'url': '/#/s/s1'},
        'actions': false,
        'badge': null,
      },
    ]);

    // 這台裝置沒有記住那台伺服器。
    harness.platform.tap!({
      'action': 'allow',
      'title': '甲',
      'info': {'server': 'backend-x', 'url': '/#/s/s1', 'session': 's1', 'approval': 'a1'},
    });
    await _settle();
    expect(harness.platform.shown.last['body'], '允许未生效：此设备未保存该服务器');
    harness.notices.reset();
  });

  test('點通知打開 App 的那一次：記住的伺服器讀好之後才回應', () async {
    final harness = _Harness();
    await harness.notices.listen();
    harness.platform.tap!({
      'action': 'allow',
      'title': '甲',
      'info': {'server': 'backend-a', 'url': '/#/s/s1', 'session': 's1', 'approval': 'a1'},
    });
    await _settle();
    expect(harness.log, isEmpty);
    final servers = Servers(MemoryStore([_a]));
    harness.notices.watch(servers, Prefs.memory());
    await servers.load();
    await _settle();
    expect(harness.log, ['POST http://a.test/sessions/s1/approvals/a1 {"decision":"allow"}']);
    harness.notices.reset();
  });

  test('「测试通知」送到通知串流（local）；不是 macOS 時什麼都不做', () async {
    final harness = _Harness();
    await _watch(harness);
    final result = await harness.notices.test(_Api(_a, harness.log, const [], (_, _) => const {'ok': true}));
    expect(result.ok, isTrue);
    expect(harness.log.last, 'POST http://a.test/push/test {"local":true}');
    harness.notices.reset();

    final other = DesktopNotices(platform: _Platform(), supported: false);
    await other.listen();
    other.watch(Servers(MemoryStore([_a])), Prefs.memory({'notify': true}));
    expect(other.server, isNull);
  });
}
