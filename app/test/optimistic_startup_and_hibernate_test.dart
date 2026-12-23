// 新會話 0ms 樂觀首泡 + 啟動進度卡，以及已休眠／置頂停止會話直接打字自動喚醒測試。
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart' show Api;
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/chat_images.dart';
import 'package:tap_code/logic/subagents.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/composer.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/transcript_feed.dart';
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/markdown.dart';

import 'composer_test.dart' show phone;
import 'login_test.dart' show wrap;
import 'reconnect_test.dart' show FakeApi;
import 'test_now.dart';

int get _now => testNow;

class _DynamicFeed extends ChangeNotifier implements TranscriptSource {
  _DynamicFeed({this.loaded = false, List<TranscriptEvent> initial = const []})
    : _events = EventLog.of(initial),
      _timeline = buildTimeline(initial);

  @override
  bool loaded;
  EventLog _events;
  Timeline _timeline;
  @override
  String? get reason => _events.length == 0 ? 'unbound' : null;
  @override
  bool get more => false;
  @override
  bool get older => false;
  @override
  EventLog get events => _events;
  @override
  Timeline get timeline => _timeline;
  @override
  List<Subagent> get subagents => const [];
  @override
  Future<void> loadOlder() async {}
  @override
  Future<Uint8List> image(ChatImageRef ref, {bool thumb = true}) => Future.error(StateError('no image'));

  void update({required bool loaded, required List<TranscriptEvent> events}) {
    this.loaded = loaded;
    _events = EventLog.of(events);
    _timeline = buildTimeline(events);
    notifyListeners();
  }
}

class _TestSpace extends ServerSpace {
  _TestSpace(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final FakeApi fake;

  @override
  FakeApi get api => fake;
}

void main() {
  testWidgets('新會話第 0 幀顯示樂觀首條氣泡與啟動進度卡，不顯示「还没有对话」；首條事件抵達後無縫切換不重複', (tester) async {
    await phone(tester);
    final feed = _DynamicFeed(loaded: false);
    var trusted = 0;
    var openedTerminal = 0;

    Widget buildView({bool connecting = true, String? startupPrompt}) => wrap(
      Builder(
        builder: (context) => ColoredBox(
          color: TapTheme.colorsOf(context).bg,
          child: Conversation(
            feed: feed,
            agent: 'claude',
            live: false,
            running: true,
            pendingInitialPrompt: '优化启动首屏体验',
            startupConnecting: connecting,
            startupPrompt: startupPrompt,
            onStartupTerminal: () => openedTerminal++,
            onStartupTrust: () => trusted++,
            onMissing: (_) {},
            reply: (text, image) => MarkdownView(text, image: image),
          ),
        ),
      ),
      Brightness.light,
    );

    // 第 0 幀（feed.loaded == false）：不閃「正在读取对话记录…」或「还没有对话」，立即顯示氣泡與連接進度。
    await tester.pumpWidget(buildView(connecting: true));
    await tester.pump();
    expect(find.text('优化启动首屏体验'), findsOneWidget);
    expect(find.text('正在连接会话进程…'), findsOneWidget);
    expect(find.textContaining('还没有对话'), findsNothing);
    expect(find.text('正在读取对话记录…'), findsNothing);

    // 串流已連上、等待 CLI 環境就緒。
    feed.update(loaded: true, events: const []);
    await tester.pumpWidget(buildView(connecting: false));
    await tester.pump();
    expect(find.text('正在准备 Claude Code 会话环境，即将送达首条消息…'), findsOneWidget);
    expect(find.textContaining('要到第一轮开始才会写下对话记录'), findsNothing);

    // CLI 停在目錄信任確認：琥珀色提示 +「允许并继续」+「查看终端」。
    await tester.pumpWidget(buildView(connecting: false, startupPrompt: 'trust'));
    await tester.pump();
    expect(find.text('CLI 正在等待目录信任或启动确认'), findsOneWidget);
    await tester.tap(find.text('允许并继续'));
    await tester.pump();
    expect(trusted, 1);
    await tester.tap(find.text('查看终端'));
    await tester.pump();
    expect(openedTerminal, 1);

    // 真實 UserEvent 落入逐字稿：啟動進度卡消失，且畫面僅有單一使用者氣泡（零重複）。
    feed.update(
      loaded: true,
      events: [UserEvent(uuid: 'u1', at: _now, text: '优化启动首屏体验')],
    );
    await tester.pump();
    expect(find.text('优化启动首屏体验'), findsOneWidget);
    expect(find.text('CLI 正在等待目录信任或启动确认'), findsNothing);
    expect(find.textContaining('正在准备'), findsNothing);
  });

  testWidgets('已休眠會話開放輸入框並顯示休眠提示條，發送訊息即帶 initialPrompt 自動喚醒接續', (tester) async {
    await phone(tester);
    final launches = <Map<String, dynamic>>[];
    final queueCalls = <(String, Object?)>[];
    final fake = FakeApi()
      ..answer = (method, path) {
        if (path == '/sessions/s-hib/transcript') {
          return {'events': const <Object>[], 'more': false, 'cursor': 0};
        }
        return null;
      };
    // 攔截 POST /sessions（模擬新後端直接將 initialPrompt 排入 queue）。
    final space = _RecordingSpace(
      fake,
      onPost: (path, body) {
        if (path == '/sessions') {
          final map = (body! as Map).cast<String, dynamic>();
          launches.add(map);
          final prompt = map['initialPrompt'] as String?;
          return {
            'id': 's-awake',
            'projectId': map['projectId'],
            'title': '休眠的对话',
            'agent': map['agent'],
            'createdAt': _now,
            'status': 'running',
            if (prompt != null && prompt.isNotEmpty)
              'queue': [
                {'id': 'q-init', 'text': prompt, 'at': _now, 'state': 'pending', 'source': 'user'},
              ],
          };
        }
        if (path.endsWith('/queue')) {
          queueCalls.add((path, body));
          return {'id': 'q-fallback', 'text': (body! as Map)['text'], 'at': _now};
        }
        return const <String, Object?>{};
      },
    )..projects = [const Project(id: 'p1', name: 'Tap-Code', path: '/srv/tap')];
    addTearDown(space.dispose);

    final hibernated = Session.fromJson({
      'id': 's-hib',
      'projectId': 'p1',
      'title': '休眠的对话',
      'agent': 'claude',
      'createdAt': _now - 60000,
      'status': 'exited',
      'hibernated': true,
      'agentSessionId': 'claude-conv-42',
    });

    final launched = <Session>[];
    await tester.pumpWidget(
      wrap(
        SessionScreen(
          session: hibernated,
          space: space,
          now: _now,
          waiting: 0,
          visible: true,
          prefs: Prefs.memory(),
          onMenu: () {},
          onMissing: (_) {},
          onLaunched: launched.add,
        ),
        Brightness.light,
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));

    // 顯示休眠狀態條與「立即唤醒」，不顯示鎖死的 EndedCard（「会话已结束」）。
    expect(find.text('会话已休眠（当前不占内存） · 发送消息即自动唤醒并接续'), findsOneWidget);
    expect(find.text('立即唤醒'), findsOneWidget);
    expect(find.text('发送消息自动唤醒会话…'), findsOneWidget);
    expect(find.byType(Composer), findsOneWidget);

    await tester.enterText(find.byType(EditableText).first, '继续完成唤醒测试');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pump(const Duration(milliseconds: 200));

    expect(launches, hasLength(1));
    expect(launches.single['replaces'], 's-hib');
    expect(launches.single['args'], ['--resume', 'claude-conv-42']);
    expect(launches.single['initialPrompt'], '继续完成唤醒测试');
    // 新後端已將 initialPrompt 排入佇列，不需額外呼叫 /queue。
    expect(queueCalls, isEmpty);
    expect(launched.map((s) => s.id), ['s-awake']);
    expect(launched.single.queue.single.text, '继续完成唤醒测试');

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 11));
  });
}

class _RecordingApi extends FakeApi {
  _RecordingApi(this.onPostCall);

  final Object? Function(String path, Object? body) onPostCall;

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    final res = onPostCall(path, body);
    return jsonDecode(jsonEncode(res)) as T;
  }
}

class _RecordingSpace extends _TestSpace {
  _RecordingSpace(super.base, {required Object? Function(String path, Object? body) onPost})
    : _recording = _RecordingApi(onPost)..answer = base.answer;

  final _RecordingApi _recording;

  @override
  FakeApi get api => _recording;
}
