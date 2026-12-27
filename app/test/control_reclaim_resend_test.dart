// 重新連線後取回輸入權與自動重送測試：
// 1. 團隊模式送出遇 409（用戶端原本認為輸入權在這台）：先重連串流取回輸入權，再自動重送一次（只重送一次），草稿不遺失。
// 2. 團隊模式真的被另一台裝置接管：重連後發現輸入權在另一台，不搶回（不送 takeover）、不重送，保留草稿並顯示切換入口。
// 3. 「切换到这台」在無聲斷線的舊連線上逾時無回應時：自動重連後再送一次 takeover 取得輸入權。
// 4. 沒有其他裝置時：不得顯示「另一台设备」「其他设备」這類說法。
// 5. 一般會話（經 `/queue` 與串流 `submit`）：原本認為輸入權在這台但被拒時，同樣重連取回並只重送一次。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/events.dart' show Link;
import 'package:tap_code/api/models.dart';
import 'package:tap_code/api/stream.dart' show SessionStream;
import 'package:tap_code/logic/view_prefs.dart' show ViewPrefsData;
import 'package:tap_code/pages/session/composer.dart' show Composer;
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/team/team_lead.dart' show TeamLeadSetup;
import 'package:tap_code/platform/platform.dart' show TapSocket;
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart' show ViewPrefs;

import 'flutter_test_config.dart' show testSans;
import 'reconnect_test.dart' show FakeApi;

class _RecordingApi extends FakeApi {
  final posts = <(String, Object?)>[];
  Future<Object?> Function(String path, Object? body)? onPost;

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    posts.add((path, body));
    if (onPost != null) {
      final out = await onPost!(path, body);
      if (out != null) return out as T;
    }
    return super.post<T>(path, body, wait);
  }
}

class _TestSpace extends ServerSpace {
  _TestSpace(
    this.fake, {
    Map<String, dynamic> features = const {'teamLeaderControl': true},
    Link initialLink = Link.online,
  }) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't')) {
    capabilities = features;
    link = initialLink;
  }

  final FakeApi fake;

  @override
  Api get api => fake;
}

class _ScriptedSocket implements TapSocket {
  _ScriptedSocket({
    required this.index,
    required this.grantOnConnect,
    required this.occupiedOnConnect,
    required this.devicesOnConnect,
    this.silentAfterConnect = false,
    this.onSubmit,
  });

  final int index;
  final bool grantOnConnect;
  final bool occupiedOnConnect;
  final List<Map<String, Object?>> devicesOnConnect;
  bool silentAfterConnect;
  final void Function(_ScriptedSocket socket, Map<String, dynamic> msg)? onSubmit;

  final _incoming = StreamController<Object>.broadcast();
  var _closed = false;
  var _controlling = false;
  final sentTypes = <String>[];

  @override
  Stream<Object> get messages => _incoming.stream;

  void emit(Map<String, Object?> payload) {
    if (_closed || _incoming.isClosed) return;
    _incoming.add(jsonEncode(payload));
  }

  @override
  void add(Object data) {
    if (_closed || data is! String) return;
    final msg = jsonDecode(data) as Map<String, dynamic>;
    final type = msg['type'] as String? ?? '';
    sentTypes.add(type);
    switch (type) {
      case 'auth':
        final wantAcquire = msg['acquire'] == true;
        if (wantAcquire && grantOnConnect) _controlling = true;
        scheduleMicrotask(() {
          final mine = grantOnConnect;
          emit({
            'type': 'attached',
            'session': {'status': 'running'},
            'attachmentId': 'att_$index',
            'latest': 0,
          });
          emit({'type': 'size', 'cols': 80, 'rows': 24});
          emit({'type': 'control', 'mine': mine, 'occupied': mine || occupiedOnConnect});
          emit({'type': 'devices', 'items': devicesOnConnect});
          emit({'type': 'status', 'status': 'running'});
        });
      case 'acquire':
        if (silentAfterConnect) return;
        if (grantOnConnect && !_controlling) {
          _controlling = true;
          scheduleMicrotask(() => emit({'type': 'control', 'mine': true, 'occupied': true}));
        }
      case 'takeover':
        if (silentAfterConnect) return;
        scheduleMicrotask(() => emit({'type': 'control', 'mine': true, 'occupied': true}));
      case 'ping':
        if (silentAfterConnect) return;
        scheduleMicrotask(() => emit({'type': 'pong'}));
      case 'submit':
        if (onSubmit != null) {
          onSubmit!(this, msg);
          return;
        }
        if (silentAfterConnect) return;
        scheduleMicrotask(() => emit({'type': 'input_ack', 'id': msg['id']}));
    }
  }

  @override
  Future<void> close() async {
    _closed = true;
    await _incoming.close();
  }
}

const _now = 1_800_000_000_000;

Map<String, Object?> _teamDetail() => {
  'id': 'team_1',
  'name': '连接恢复组',
  'projectId': 'p1',
  'status': 'active',
  'createdAt': _now - 200000,
  'updatedAt': _now,
  'lastSeq': 1,
  'hasOlder': false,
  'stats': {'totalTasks': 0, 'doneTasks': 0, 'runningMembers': 0, 'waitingApprovals': 0, 'blockedTasks': 0},
  'members': [
    {
      'sessionId': 's_lead',
      'displayName': '统筹',
      'role': 'leader',
      'useWorktree': false,
      'sortOrder': 0,
      'agent': 'claude',
      'status': 'running',
      'liveState': 'idle',
    },
  ],
  'tasks': const <Object>[],
  'events': const <Object>[],
};

Map<String, Object?> _emptyTranscript() => {
  'parser': 1,
  'available': true,
  'agentSessionId': 'a1',
  'start': 0,
  'cursor': 10,
  'size': 10,
  'more': false,
  'events': const <Object>[],
};

Session _session({String id = 's_lead', String cliState = 'idle'}) => Session.fromJson({
  'id': id,
  'projectId': 'p1',
  'title': '测试会话',
  'agent': 'claude',
  'createdAt': 1,
  'status': 'running',
  'cli': {'state': cliState, 'since': 5},
  'hooks': ['approvals', 'statusline', 'display'],
});

Widget _buildScreen(
  _RecordingApi api, {
  required _TestSpace space,
  Session? session,
  bool team = true,
  bool visible = true,
}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, child) => UiScale(
    touch: false,
    child: ViewPrefs(
      data: const ViewPrefsData(uiSize: 14, chatSize: 15, enterSends: true, keybar: false, mascots: false),
      child: TapThemeScope(
        brightness: Brightness.light,
        child: DefaultTextStyle.merge(
          style: const TextStyle(fontFamily: testSans),
          child: child!,
        ),
      ),
    ),
  ),
  home: SessionScreen(
    session: session ?? _session(),
    space: space,
    now: _now,
    waiting: 0,
    visible: visible,
    onMenu: () {},
    onMissing: (_) {},
    teamLead: team ? TeamLeadSetup(teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {}) : null,
  ),
);

Future<void> _typeAndEnter(WidgetTester tester, String text) async {
  final field = find.descendant(of: find.byType(Composer), matching: find.byType(EditableText));
  await tester.tap(field);
  await tester.pump();
  await tester.enterText(field, text);
  await tester.pump();
  await tester.sendKeyEvent(LogicalKeyboardKey.enter);
  await tester.pump();
}

String _composerText(WidgetTester tester) {
  final field = tester.widget<EditableText>(
    find.descendant(of: find.byType(Composer), matching: find.byType(EditableText)),
  );
  return field.controller.text;
}

void main() {
  tearDown(() => SessionStream.debugConnect = null);

  testWidgets('團隊模式：原本認為輸入權在這台但送出遇 409 時，自動重連取回輸入權並只重送一次', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final sockets = <_ScriptedSocket>[];
    SessionStream.debugConnect = (url, timeout) async {
      final idx = sockets.length;
      final socket = _ScriptedSocket(
        index: idx,
        grantOnConnect: true,
        occupiedOnConnect: true,
        devicesOnConnect: [
          {'id': 'att_$idx', 'device': 'dev_mac', 'name': 'Mac · Tap-Code 应用', 'active': true, 'controlling': true},
        ],
        silentAfterConnect: idx == 0,
      );
      sockets.add(socket);
      return socket;
    };

    var postCount = 0;
    final api = _RecordingApi()
      ..answer = ((method, path) => switch ((method, path)) {
        ('GET', '/sessions/s_lead/transcript') => _emptyTranscript(),
        ('GET', final p) when p.startsWith('/teams/team_1') => _teamDetail(),
        _ => null,
      })
      ..onPost = (path, body) async {
        if (path == '/teams/team_1/messages') {
          postCount++;
          // 模擬執行內核剛重啟：第一條串流已無聲失效，首次 HTTP 送出回 409 尚未取得輸入權；重連取回輸入權後第二次放行。
          if (postCount == 1 || sockets.length < 2) {
            throw const ApiError('当前设备尚未取得输入权，请先切换到这台', 409, {
              'code': 'control_required',
              'error': '当前设备尚未取得输入权，请先切换到这台',
            });
          }
          return {
            'event': {
              'seq': 2,
              'teamId': 'team_1',
              'kind': 'user_msg',
              'sessionId': 's_lead',
              'createdAt': _now,
              'payload': {'text': (body! as Map)['text']},
            },
            'targetSessionId': 's_lead',
            'targetName': '统筹',
            'queued': false,
          };
        }
        return null;
      };
    final space = _TestSpace(api);

    await tester.pumpWidget(_buildScreen(api, space: space));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(sockets, hasLength(1));

    await _typeAndEnter(tester, '继续推进任务');
    await tester.pump(const Duration(milliseconds: 200));

    expect(sockets.length, 2, reason: '送出被拒且原本握著輸入權時應立即重連串流');
    expect(postCount, 2, reason: '取回輸入權後應自動重送一次且僅重送一次');
    expect(_composerText(tester), isEmpty, reason: '自動重送成功後輸入框應已清空');
  });

  testWidgets('團隊模式：真的被另一台接管時不搶回也不重送，保留草稿並顯示切換入口', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final sockets = <_ScriptedSocket>[];
    SessionStream.debugConnect = (url, timeout) async {
      final idx = sockets.length;
      final socket = _ScriptedSocket(
        index: idx,
        // 第一條連線原本握著輸入權但之後無聲中斷；重連的第二條連線回報已被另一台 iPhone 接管。
        grantOnConnect: idx == 0,
        occupiedOnConnect: true,
        devicesOnConnect: idx == 0
            ? [
                {'id': 'att_0', 'device': 'dev_mac', 'name': 'Mac · Tap-Code 应用', 'active': true, 'controlling': true},
              ]
            : [
                {'id': 'att_1', 'device': 'dev_mac', 'name': 'Mac · Tap-Code 应用', 'active': true, 'controlling': false},
                {
                  'id': 'att_iphone',
                  'device': 'dev_iphone',
                  'name': 'iPhone · Tap-Code 应用',
                  'active': true,
                  'controlling': true,
                },
              ],
        silentAfterConnect: idx == 0,
      );
      sockets.add(socket);
      return socket;
    };

    var postCount = 0;
    final api = _RecordingApi()
      ..answer = ((method, path) => switch ((method, path)) {
        ('GET', '/sessions/s_lead/transcript') => _emptyTranscript(),
        ('GET', final p) when p.startsWith('/teams/team_1') => _teamDetail(),
        _ => null,
      })
      ..onPost = (path, body) async {
        if (path == '/teams/team_1/messages') {
          postCount++;
          throw const ApiError('输入权属于其他设备，请先切换到这台', 409, {'code': 'control_required', 'error': '输入权属于其他设备，请先切换到这台'});
        }
        return null;
      };
    final space = _TestSpace(api);

    await tester.pumpWidget(_buildScreen(api, space: space));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    await _typeAndEnter(tester, '不要丢失这段草稿');
    await tester.pump(const Duration(milliseconds: 200));

    expect(sockets.length, 2);
    expect(sockets[1].sentTypes, isNot(contains('takeover')), reason: '另一台握著輸入權時不得自動送 takeover 搶回');
    expect(postCount, 1, reason: '未能取回輸入權時不得重送');
    expect(_composerText(tester), '不要丢失这段草稿', reason: '草稿不得遺失');
    expect(find.text('输入权属于 iPhone · Tap-Code 应用'), findsOneWidget);
    expect(find.text('切换到这台'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('「切换到这台」在無聲中斷的舊連線上無回應時，重新連線後再接管一次；單一裝置不顯示「另一台设备」', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final sockets = <_ScriptedSocket>[];
    SessionStream.debugConnect = (url, timeout) async {
      final idx = sockets.length;
      final socket = _ScriptedSocket(
        index: idx,
        grantOnConnect: false,
        occupiedOnConnect: false,
        devicesOnConnect: [
          {'id': 'att_$idx', 'device': 'dev_mac', 'name': 'Mac · Tap-Code 应用', 'active': true, 'controlling': false},
        ],
        // 第一條連線在連上後無聲失效（忽略 takeover），第二條連線正常回應 takeover。
        silentAfterConnect: idx == 0,
      );
      sockets.add(socket);
      return socket;
    };

    final api = _RecordingApi()
      ..answer = (method, path) => switch ((method, path)) {
        ('GET', '/sessions/s_lead/transcript') => _emptyTranscript(),
        ('GET', final p) when p.startsWith('/teams/team_1') => _teamDetail(),
        _ => null,
      };
    final space = _TestSpace(api);

    await tester.pumpWidget(_buildScreen(api, space: space));
    await tester.pump();
    await tester.pump(const Duration(seconds: 4));

    // 只有這一台裝置時，不得出現「另一台设备」「其他设备」字樣。
    expect(find.textContaining('另一台设备'), findsNothing);
    expect(find.textContaining('其他设备'), findsNothing);
    expect(find.text('切换到这台'), findsOneWidget);

    await tester.tap(find.text('切换到这台'));
    await tester.pump();
    // 沒有其他裝置握著時直接送 takeover（或點確認）；舊連線無回應後應在時限內重連並於新連線再送 takeover。
    if (find.text('确认切换').evaluate().isNotEmpty) {
      await tester.tap(find.text('确认切换'));
      await tester.pump();
    }
    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(seconds: 1));

    expect(sockets.length, 2, reason: 'takeover 逾時無回應時應重連串流再接管一次');
    expect(sockets[1].sentTypes, contains('takeover'));
    expect(find.text('切换到这台'), findsNothing, reason: '重新連線並接管後應已取得輸入權');
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('一般會話：忙碌排入 `/queue` 遇 409 且原本握著輸入權時，重連取回並自動重送一次', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final sockets = <_ScriptedSocket>[];
    SessionStream.debugConnect = (url, timeout) async {
      final idx = sockets.length;
      final socket = _ScriptedSocket(
        index: idx,
        grantOnConnect: true,
        occupiedOnConnect: true,
        devicesOnConnect: [
          {'id': 'att_$idx', 'device': 'dev_mac', 'name': 'Mac · Tap-Code 应用', 'active': true, 'controlling': true},
        ],
        silentAfterConnect: idx == 0,
      );
      sockets.add(socket);
      return socket;
    };

    var queuePosts = 0;
    final api = _RecordingApi()
      ..answer = ((method, path) => switch ((method, path)) {
        ('GET', '/sessions/s_plain/transcript') => _emptyTranscript(),
        _ => null,
      })
      ..onPost = (path, body) async {
        if (path == '/sessions/s_plain/queue') {
          queuePosts++;
          if (queuePosts == 1 || sockets.length < 2) {
            throw const ApiError('控制权保留在另一台设备，请先切换到这台', 409, {
              'code': 'input_control_required',
              'error': '控制权保留在另一台设备，请先切换到这台',
            });
          }
          return {'id': 'q_ok', 'text': (body! as Map)['text'], 'state': 'pending'};
        }
        return null;
      };
    final space = _TestSpace(api);

    await tester.pumpWidget(
      _buildScreen(
        api,
        space: space,
        session: _session(id: 's_plain', cliState: 'busy'),
        team: false,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    await _typeAndEnter(tester, '排入下一轮');
    await tester.pump(const Duration(milliseconds: 200));

    expect(sockets.length, 2);
    expect(queuePosts, 2, reason: '一般會話排隊被拒後重連取回輸入權，應自動重送一次');
    expect(_composerText(tester), isEmpty);
  });

  testWidgets('一般會話：串流 submit 回 not_controller 且原本握著輸入權時，重連取回並自動重送一次', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    var submitCalls = 0;
    final sockets = <_ScriptedSocket>[];
    SessionStream.debugConnect = (url, timeout) async {
      final idx = sockets.length;
      final socket = _ScriptedSocket(
        index: idx,
        grantOnConnect: true,
        occupiedOnConnect: true,
        devicesOnConnect: [
          {'id': 'att_$idx', 'device': 'dev_mac', 'name': 'Mac · Tap-Code 应用', 'active': true, 'controlling': true},
        ],
        onSubmit: (sock, msg) {
          submitCalls++;
          if (idx == 0) {
            scheduleMicrotask(
              () => sock.emit({
                'type': 'error',
                'id': msg['id'],
                'code': 'not_controller',
                'message': '当前设备未持有输入权，请先切换到这台',
              }),
            );
            return;
          }
          scheduleMicrotask(() => sock.emit({'type': 'input_ack', 'id': msg['id']}));
        },
      );
      sockets.add(socket);
      return socket;
    };

    final api = _RecordingApi()
      ..answer = ((method, path) => switch ((method, path)) {
        ('GET', '/sessions/s_idle/transcript') => _emptyTranscript(),
        _ => null,
      });
    final space = _TestSpace(api);

    await tester.pumpWidget(
      _buildScreen(
        api,
        space: space,
        session: _session(id: 's_idle', cliState: 'idle'),
        team: false,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    await _typeAndEnter(tester, '直接送入空闲会话');
    await tester.pump(const Duration(milliseconds: 200));

    expect(sockets.length, 2);
    expect(submitCalls, 2, reason: 'submit 被 not_controller 拒絕後重連取回輸入權，應只重送一次');
    expect(_composerText(tester), isEmpty);
  });

  testWidgets('事件連線恢復在線時，前景可見會話立即探測重連無聲斷線串流；不可見會話不增加往返', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final sockets = <_ScriptedSocket>[];
    SessionStream.debugConnect = (url, timeout) async {
      final idx = sockets.length;
      final socket = _ScriptedSocket(
        index: idx,
        grantOnConnect: true,
        occupiedOnConnect: true,
        devicesOnConnect: [
          {'id': 'att_$idx', 'device': 'dev_mac', 'name': 'Mac · Tap-Code 应用', 'active': true, 'controlling': true},
        ],
        // 第一條連線無聲失效（不回 pong），後續重連正常。
        silentAfterConnect: idx == 0,
      );
      sockets.add(socket);
      return socket;
    };

    final api = _RecordingApi()
      ..answer = ((method, path) => switch ((method, path)) {
        ('GET', '/sessions/s_lead/transcript') => _emptyTranscript(),
        ('GET', final p) when p.startsWith('/teams/team_1') => _teamDetail(),
        _ => null,
      });
    final space = _TestSpace(api);

    // 1. 先以不可見（Offstage 快取會話）掛載：事件連線斷開再恢復時不得送 ping。
    await tester.pumpWidget(_buildScreen(api, space: space, visible: false));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(sockets, hasLength(1));

    space
      ..link = Link.offline
      ..notifyListeners();
    await tester.pump();
    space
      ..link = Link.online
      ..notifyListeners();
    await tester.pump(const Duration(seconds: 5));
    expect(sockets[0].sentTypes.where((t) => t == 'ping'), isEmpty, reason: '不可見會話在事件連線恢復時不應送 ping');
    expect(sockets, hasLength(1));

    // 2. 切為前景可見：事件連線斷開再恢復為在線時立即送 ping，4 秒無回應即自動重連並取回輸入權。
    await tester.pumpWidget(_buildScreen(api, space: space, visible: true));
    await tester.pump();
    space
      ..link = Link.offline
      ..notifyListeners();
    await tester.pump();
    space
      ..link = Link.online
      ..notifyListeners();
    await tester.pump();
    expect(sockets[0].sentTypes, contains('ping'), reason: '前景可見會話在事件連線恢復時應立即送 ping');
    await tester.pump(const Duration(seconds: 5));
    expect(sockets, hasLength(2), reason: 'ping 無回應後應自動重連串流');
  });

  testWidgets('在事件連線已斷線期間打開會話頁，第一次通知即為恢復在線時，同樣立即探測並重連無聲斷線串流', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final sockets = <_ScriptedSocket>[];
    SessionStream.debugConnect = (url, timeout) async {
      final idx = sockets.length;
      final socket = _ScriptedSocket(
        index: idx,
        grantOnConnect: true,
        occupiedOnConnect: true,
        devicesOnConnect: [
          {'id': 'att_$idx', 'device': 'dev_mac', 'name': 'Mac · Tap-Code 应用', 'active': true, 'controlling': true},
        ],
        silentAfterConnect: idx == 0,
      );
      sockets.add(socket);
      return socket;
    };

    final api = _RecordingApi()
      ..answer = ((method, path) => switch ((method, path)) {
        ('GET', '/sessions/s_lead/transcript') => _emptyTranscript(),
        ('GET', final p) when p.startsWith('/teams/team_1') => _teamDetail(),
        _ => null,
      });
    // 打開會話頁當下 space.link 已是 offline；第一次變更通知就是恢復為 online。
    final space = _TestSpace(api, initialLink: Link.offline);

    await tester.pumpWidget(_buildScreen(api, space: space, visible: true));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(sockets, hasLength(1));
    expect(sockets[0].sentTypes, isNot(contains('ping')));

    space
      ..link = Link.online
      ..notifyListeners();
    await tester.pump();
    expect(sockets[0].sentTypes, contains('ping'), reason: '斷線期間開啟後首次收到恢復在線通知，不得因延遲初始化漏掉探測');
    await tester.pump(const Duration(seconds: 5));
    expect(sockets, hasLength(2), reason: '探測無回應後應自動重連並取回輸入權');
  });

  testWidgets('重連後若第二次送出仍回 409，只重送一次不迴圈，保留草稿且單一裝置不顯示「另一台设备」', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final sockets = <_ScriptedSocket>[];
    SessionStream.debugConnect = (url, timeout) async {
      final idx = sockets.length;
      final socket = _ScriptedSocket(
        index: idx,
        grantOnConnect: true,
        occupiedOnConnect: true,
        devicesOnConnect: [
          {'id': 'att_$idx', 'device': 'dev_mac', 'name': 'Mac · Tap-Code 应用', 'active': true, 'controlling': true},
        ],
      );
      sockets.add(socket);
      return socket;
    };

    var postCount = 0;
    final api = _RecordingApi()
      ..answer = ((method, path) => switch ((method, path)) {
        ('GET', '/sessions/s_lead/transcript') => _emptyTranscript(),
        ('GET', final p) when p.startsWith('/teams/team_1') => _teamDetail(),
        _ => null,
      })
      ..onPost = (path, body) async {
        if (path == '/teams/team_1/messages') {
          postCount++;
          throw const ApiError('控制权保留在另一台设备，请先切换到这台', 409, {
            'code': 'control_required',
            'error': '控制权保留在另一台设备，请先切换到这台',
          });
        }
        return null;
      };
    final space = _TestSpace(api);

    await tester.pumpWidget(_buildScreen(api, space: space));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    await _typeAndEnter(tester, '最多重送一次');
    await tester.pump(const Duration(milliseconds: 200));

    expect(postCount, 2, reason: '初次送出 + 重連後重送一次，共 2 次，不得無限重試');
    expect(_composerText(tester), '最多重送一次', reason: '重送仍失敗時必須保留草稿');
    expect(find.textContaining('另一台设备'), findsNothing, reason: '場上只有本裝置時不得顯示「另一台设备」');
    expect(find.textContaining('其他设备'), findsNothing, reason: '場上只有本裝置時不得顯示「其他设备」');
    expect(find.text('当前设备尚未取得输入权'), findsOneWidget);
    expect(find.text('当前设备尚未取得输入权，请先切换到这台'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
  });
}
