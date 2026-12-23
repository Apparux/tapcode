// 送出後輸入框下一幀即清空、失敗放回原文（含保留組字、卸載後保留存檔）、送出期間不轉鍵給 CLI，
// 以及團隊頁不等刷新、宿主層排隊編輯與語言轉換選字恢復測試。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show BoxHeightStyle;

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/composer.dart'
    show HistoryState, emptyHistory, prependDraft, prependDraftValue, remember;
import 'package:tap_code/logic/keys.dart';
import 'package:tap_code/logic/send_confirm.dart' show SendConfirm, queueUnconfirmedNotice, unknownSendConfirm;
import 'package:tap_code/logic/team_session.dart' show LeaderTab;
import 'package:tap_code/pages/session/composer.dart';
import 'package:tap_code/pages/session/composer_pills.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/team/team_lead.dart';
import 'package:tap_code/pages/team/team_page.dart';
import 'package:tap_code/plugins/composer_addons.dart';
import 'package:tap_code/plugins/lang_convert/composer_addon.dart';
import 'package:tap_code/plugins/lang_convert/engine.dart' show ZhTwEngine;
import 'package:tap_code/plugins/lang_convert/load.dart';
import 'package:tap_code/plugins/lang_convert/sync.dart';
import 'package:tap_code/state/away_store.dart';
import 'package:tap_code/state/draft_store.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/teams.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'login_test.dart' show phone, wrap;

late ZhTwLoader _zhLoader;

class _CancelAddon extends ComposerAddon {
  _CancelAddon({this.gate});

  final Completer<String?>? gate;

  @override
  Future<String?> prepareSend(String text) async => gate == null ? null : await gate!.future;
}

class _ThrowingSnapshotAddon extends ComposerAddon {
  @override
  void snapshotForSend() => throw StateError('snapshot failed');
}

class _DeferredZhTwLoader extends ZhTwLoader {
  _DeferredZhTwLoader(this.gate);

  final Completer<ZhTwEngine> gate;

  @override
  Future<ZhTwEngine> load() async {
    state = ZhTwState.loading;
    notifyListeners();
    final built = await gate.future;
    engine = built;
    state = ZhTwState.ready;
    notifyListeners();
    return built;
  }
}

class _SlowSettingsApi extends Api {
  _SlowSettingsApi(this.gate) : super('http://fake', 't');

  final Completer<void> gate;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    await gate.future;
    if (path == '/plugins') return {'plugins': <Object>[]} as T;
    if (path == '/plugins/lang-convert/settings') {
      return {
        'settings': {'convertOnSend': '{"claude":true}'},
      } as T;
    }
    throw ApiError('未找到：$path', 404);
  }
}

class _FakeSpace extends ServerSpace {
  _FakeSpace(this.fake, {String address = 'http://fake'})
    : super(Server(id: 'local', name: '本机', address: address, token: 't')) {
    projects = const [Project(id: 'p1', name: 'web-app', path: '/srv/web-app')];
  }

  final Api fake;

  /// 對話紀錄等訂閱事件連線的監聽者：測試直接把推送交給它們。
  final listeners = <void Function(Map<String, dynamic> message)>[];

  @override
  Api get api => fake;

  @override
  void listen(void Function(Map<String, dynamic> message) listener) {
    listeners.add(listener);
    super.listen(listener);
  }

  @override
  void unlisten(void Function(Map<String, dynamic> message) listener) {
    listeners.remove(listener);
    super.unlisten(listener);
  }

  /// 模擬事件連線送來一則推送。
  void push(Map<String, dynamic> message) {
    for (final listener in [...listeners]) {
      listener(message);
    }
  }
}

class _TeamHostApi extends Api {
  _TeamHostApi({this.onPostMessage, this.onGetTeam}) : super('http://fake', 't');

  final Future<Object?> Function(Map<String, Object?> body)? onPostMessage;
  final Future<Map<String, Object?>> Function(String path)? onGetTeam;
  final posts = <(String, Object?)>[];

  /// 團隊發送（POST messages）用的等候時間。
  final messageWaits = <Duration>[];

  Map<String, Object?> get _defaultTeam => {
    'team': {
      'id': 'team_1',
      'projectId': 'p1',
      'name': '开发团队',
      'status': 'active',
      'createdAt': 1000,
      'updatedAt': 1000,
      'lastSeq': 1,
      'members': [
        {
          'sessionId': 's_lead',
          'displayName': '统筹',
          'role': 'leader',
          'agent': 'claude',
          'status': 'running',
          'liveState': 'idle',
          'useWorktree': false,
          'sortOrder': 0,
        },
      ],
    },
    'tasks': <Object?>[],
    'events': <Object?>[],
    'hasOlder': false,
    'hasMore': false,
  };

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    posts.add((path, body));
    if (path == '/teams/team_1/messages') messageWaits.add(wait);
    if (path == '/teams/team_1/messages' && onPostMessage != null) {
      return await onPostMessage!((body as Map? ?? const {}).cast<String, Object?>()) as T;
    }
    return {'targetName': '统筹', 'queued': false} as T;
  }

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    if (path.startsWith('/teams/team_1') && onGetTeam != null) {
      return await onGetTeam!(path) as T;
    }
    if (path.startsWith('/teams/team_1')) return _defaultTeam as T;
    if (path == '/plugins') return {'plugins': <Object>[]} as T;
    if (path == '/plugins/lang-convert/settings') return {'settings': null} as T;
    if (path.startsWith('/projects/p1/git')) return {'repo': false, 'dir': '/srv/web-app'} as T;
    return <String, Object?>{} as T;
  }
}

class _SessionHostApi extends Api {
  _SessionHostApi(
    String address, {
    this.onPostQueue,
    this.onPutQueue,
    this.onDeleteQueue,
    this.onGetSessions,
    this.onGetTranscript,
  }) : super(address, 't');

  final Future<Object?> Function(String path, Object? body)? onPostQueue;
  final Future<Object?> Function(String path, Object? body)? onPutQueue;
  final Future<Object?> Function(String path)? onDeleteQueue;
  final Future<List<Object?>> Function()? onGetSessions;
  final Future<Map<String, Object?>> Function()? onGetTranscript;
  var sessionReads = 0;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    if (path == '/sessions') {
      sessionReads++;
      if (onGetSessions != null) return await onGetSessions!() as T;
      return <Object?>[] as T;
    }
    if (path == '/plugins') return {'plugins': <Object>[]} as T;
    if (path == '/plugins/lang-convert/settings') return {'settings': null} as T;
    if (path.contains('/transcript')) {
      if (onGetTranscript != null && !path.contains('/transcript/')) return await onGetTranscript!() as T;
      return {'items': <Object?>[], 'hasMore': false} as T;
    }
    if (path.contains('/commands')) return {'commands': <Object?>[]} as T;
    if (path.contains('/git')) return {'repo': false, 'dir': '/srv/web-app'} as T;
    return <String, Object?>{} as T;
  }

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    if (onPostQueue != null && path.contains('/queue')) return await onPostQueue!(path, body) as T;
    return <String, Object?>{} as T;
  }

  @override
  Future<T> put<T>(String path, [Object? body]) async {
    if (onPutQueue != null && path.contains('/queue/')) return await onPutQueue!(path, body) as T;
    return <String, Object?>{} as T;
  }

  @override
  Future<T> delete<T>(String path) async {
    if (onDeleteQueue != null && path.contains('/queue/')) return await onDeleteQueue!(path) as T;
    return <String, Object?>{} as T;
  }
}

/// 最小測試 WebSocket：只回應 auth → attached + control(mine: true)，並可隨時推 status=exited 讓 Composer 換成 EndedCard。
class _MiniStreamServer {
  _MiniStreamServer._(this._server);

  final HttpServer _server;
  final _sockets = <WebSocket>[];
  final submitted = <String>[];
  var ackSubmit = false;
  late final StreamSubscription<HttpRequest> _sub;

  String get address => 'http://127.0.0.1:${_server.port}';

  static Future<_MiniStreamServer> start(WidgetTester tester) async {
    final server = (await tester.runAsync(() => HttpServer.bind('127.0.0.1', 0)))!;
    final mini = _MiniStreamServer._(server);
    mini._sub = server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      mini._sockets.add(socket);
      socket.listen((data) {
        if (data is! String) return;
        final msg = jsonDecode(data) as Map<String, dynamic>;
        if (msg['type'] == 'auth') {
          socket.add(jsonEncode({'type': 'attached', 'session': {}, 'attachmentId': 'me', 'latest': 0}));
          socket.add(jsonEncode({'type': 'size', 'cols': 80, 'rows': 24}));
          socket.add(jsonEncode({'type': 'control', 'mine': true, 'occupied': false}));
        } else if (msg['type'] == 'submit') {
          mini.submitted.add((msg['text'] as String?) ?? '');
          if (mini.ackSubmit) {
            socket.add(jsonEncode({'type': 'submitted', 'id': msg['id']}));
          }
        }
      });
    });
    return mini;
  }

  void pushExited() {
    for (final socket in _sockets) {
      socket.add(jsonEncode({'type': 'status', 'status': 'exited', 'exitCode': 0}));
    }
  }

  void pushRunning() {
    for (final socket in _sockets) {
      socket.add(jsonEncode({'type': 'status', 'status': 'running'}));
    }
  }

  Future<void> close(WidgetTester tester) async {
    await tester.runAsync(() async {
      for (final socket in _sockets) {
        unawaited(socket.close());
      }
      _sockets.clear();
      await _sub.cancel();
      await _server.close(force: true);
    });
  }
}

/// 語言轉換同步預覽裡可換寫法的詞在畫面上的中心點（詞是 RichText 的 TextSpan，非獨立元件）。
Offset _previewWordCenter(WidgetTester tester, String word) {
  final paragraph = tester.renderObject<RenderParagraph>(
    find.byWidgetPredicate((widget) {
      if (widget is! RichText) return false;
      var choice = false;
      widget.text.visitChildren((span) {
        if (span is TextSpan && span.recognizer != null) choice = true;
        return !choice;
      });
      return choice;
    }),
  );
  final text = paragraph.text.toPlainText(includeSemanticsLabels: false);
  final at = text.indexOf(word);
  final box = paragraph
      .getBoxesForSelection(
        TextSelection(baseOffset: at, extentOffset: at + word.length),
        boxHeightStyle: BoxHeightStyle.max,
      )
      .first;
  return MatrixUtils.transformRect(paragraph.getTransformTo(null), box.toRect()).center;
}

void main() {
  setUpAll(() async {
    HttpOverrides.global = null;
    _zhLoader = ZhTwLoader(read: () => File('assets/zhtw/zhtw.json').readAsString());
    await _zhLoader.load();
  });
  setUp(zhSessionOverrides.clear);

  test('prependDraft 與 prependDraftValue：純空白不加多餘換行、保留游標位置與輸入法組字範圍', () {
    expect(prependDraft('原文', ''), '原文');
    expect(prependDraft('原文', '  \n\n '), '原文');
    expect(prependDraft('原文', '新打的字'), '原文\n新打的字');

    // 無新字或僅空白換行（且無組字）：直接放回原文，游標在最後。
    final blankRes = prependDraftValue(
      const TextEditingValue(text: ' \n ', selection: TextSelection.collapsed(offset: 2)),
      '原文',
    );
    expect(blankRes.text, '原文');
    expect(blankRes.selection, const TextSelection.collapsed(offset: 2));
    expect(blankRes.composing, TextRange.empty);

    // 有新字且游標在中間：selection 精確位移 prefix.length + 1。
    final midRes = prependDraftValue(
      const TextEditingValue(text: '新打的字', selection: TextSelection.collapsed(offset: 2)),
      '失败原文',
    );
    expect(midRes.text, '失败原文\n新打的字');
    expect(midRes.selection, const TextSelection.collapsed(offset: 7));
    expect(midRes.composing, TextRange.empty);

    // 輸入法拼音／注音組字中：composing 與 selection 同步位移 prefix.length + 1，不打斷組字。
    final composingRes = prependDraftValue(
      const TextEditingValue(
        text: '测试nihao',
        selection: TextSelection.collapsed(offset: 7),
        composing: TextRange(start: 2, end: 7),
      ),
      '失败原文',
    );
    expect(composingRes.text, '失败原文\n测试nihao');
    expect(composingRes.selection, const TextSelection.collapsed(offset: 12));
    expect(composingRes.composing, const TextRange(start: 7, end: 12));
  });

  testWidgets('送出後下一幀即清空（onSend 尚未回來），Enter 與按鈕一致，且送出歷史照舊記住', (tester) async {
    await phone(tester);
    final controller = TextEditingController();
    final focus = FocusNode();
    final history = ValueNotifier<HistoryState>(emptyHistory());
    var gate = Completer<bool>();
    final sent = <(String, bool)>[];

    await tester.pumpWidget(
      wrap(
        Align(
          alignment: Alignment.bottomCenter,
          child: Composer(
            agent: 'claude',
            controller: controller,
            focusNode: focus,
            canInput: true,
            blocked: '',
            busy: false,
            working: false,
            pending: false,
            history: history,
            onSend: (text, enter) async {
              sent.add((text, enter));
              final ok = await gate.future;
              if (ok) history.value = remember(history.value, text);
              return ok;
            },
            onInterrupt: () {},
          ),
        ),
        Brightness.light,
      ),
    );
    addTearDown(() {
      controller.dispose();
      focus.dispose();
      history.dispose();
    });

    final field = find.byType(CupertinoTextField);
    await tester.tap(field);
    await tester.enterText(field, '第一段长消息');
    await tester.pump();

    // 按鈕送出：下一幀已清空，此時 onSend 尚未完成。
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pump();
    expect(controller.text, isEmpty);
    expect(tester.widget<CupertinoTextField>(field).controller!.text, isEmpty);
    expect(gate.isCompleted, isFalse);

    gate.complete(true);
    await tester.pumpAndSettle();
    expect(sent, [('第一段长消息', true)]);
    expect(controller.text, isEmpty);
    expect(history.value.entries, ['第一段长消息']);

    // 鍵盤 Ctrl+Enter 送出：下一幀同樣已清空，且 ↑ 可取回送過的訊息。
    gate = Completer<bool>();
    await tester.enterText(field, '第二段回车发送');
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(controller.text, isEmpty);
    expect(gate.isCompleted, isFalse);

    gate.complete(true);
    await tester.pumpAndSettle();
    expect(sent.last, ('第二段回车发送', true));
    expect(history.value.entries, ['第一段长消息', '第二段回车发送']);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(controller.text, '第二段回车发送');
  });

  testWidgets('onSend 回 false、拋錯或插件取消時原文放回輸入框且游標在最後', (tester) async {
    await phone(tester);
    final controller = TextEditingController();
    final focus = FocusNode();
    var mode = 'false';
    var gate = Completer<bool>();

    Widget buildWith(List<ComposerAddon> addons) => Align(
      alignment: Alignment.bottomCenter,
      child: Composer(
        agent: 'claude',
        controller: controller,
        focusNode: focus,
        canInput: true,
        blocked: '',
        busy: false,
        working: false,
        pending: false,
        addons: addons,
        onSend: (text, enter) async {
          if (mode == 'throw') {
            await gate.future;
            throw StateError('network down');
          }
          return gate.future;
        },
        onInterrupt: () {},
      ),
    );

    await tester.pumpWidget(wrap(buildWith(const []), Brightness.light));
    addTearDown(() {
      controller.dispose();
      focus.dispose();
    });

    final field = find.byType(CupertinoTextField);
    await tester.enterText(field, '发送失败回退');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pump();
    expect(controller.text, isEmpty);

    gate.complete(false);
    await tester.pumpAndSettle();
    expect(controller.text, '发送失败回退');
    expect(controller.selection, const TextSelection.collapsed(offset: 6));

    mode = 'throw';
    gate = Completer<bool>();
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pump();
    expect(controller.text, isEmpty);

    gate.complete(true);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(controller.text, '发送失败回退');
    expect(controller.selection, const TextSelection.collapsed(offset: 6));

    final cancelGate = Completer<String?>();
    final cancelAddon = _CancelAddon(gate: cancelGate);
    addTearDown(cancelAddon.dispose);
    await tester.pumpWidget(wrap(buildWith([cancelAddon]), Brightness.light));
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pump();
    expect(controller.text, isEmpty);

    cancelGate.complete(null);
    await tester.pumpAndSettle();
    expect(controller.text, '发送失败回退');
    expect(controller.selection, const TextSelection.collapsed(offset: 6));
  });

  testWidgets('送出期間使用者又打字或組字中：成功保留新字，失敗放回原文且保留輸入法組字範圍', (tester) async {
    await phone(tester);
    final controller = TextEditingController();
    final focus = FocusNode();
    var gate = Completer<bool>();

    await tester.pumpWidget(
      wrap(
        Align(
          alignment: Alignment.bottomCenter,
          child: Composer(
            agent: 'claude',
            controller: controller,
            focusNode: focus,
            canInput: true,
            blocked: '',
            busy: false,
            working: false,
            pending: false,
            onSend: (_, _) => gate.future,
            onInterrupt: () {},
          ),
        ),
        Brightness.light,
      ),
    );
    addTearDown(() {
      controller.dispose();
      focus.dispose();
    });

    final field = find.byType(CupertinoTextField);
    // 1. 送出途中打了新字，送出成功：新字完整保留。
    await tester.enterText(field, '旧消息');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pump();
    expect(controller.text, isEmpty);

    await tester.enterText(field, '下一条正在打');
    await tester.pump();
    gate.complete(true);
    await tester.pumpAndSettle();
    expect(controller.text, '下一条正在打');

    // 2. 送出途中正在拼音組字，送出失敗：原文接在前面，composing 與 selection 同步位移且不被打斷。
    gate = Completer<bool>();
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pump();
    expect(controller.text, isEmpty);

    await tester.showKeyboard(field);
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '补充ni\u2006hao',
        selection: TextSelection.collapsed(offset: 8),
        composing: TextRange(start: 2, end: 8),
      ),
    );
    await tester.pump();
    expect(controller.value.composing, const TextRange(start: 2, end: 8));

    gate.complete(false);
    await tester.pumpAndSettle();
    expect(controller.text, '下一条正在打\n补充ni\u2006hao');
    const shift = '下一条正在打'.length + 1;
    expect(controller.value.composing, const TextRange(start: 2 + shift, end: 8 + shift));
    expect(controller.value.selection, const TextSelection.collapsed(offset: 8 + shift));
    final editable = tester.state<EditableTextState>(find.byType(EditableText));
    expect(editable.textEditingValue.composing, const TextRange(start: 2 + shift, end: 8 + shift));
  });

  testWidgets('送出期間輸入框已空時，不把 Enter、Esc、方向鍵、Tab 或換行鍵轉給 CLI（onPassKey）', (tester) async {
    await phone(tester);
    final controller = TextEditingController();
    final focus = FocusNode();
    final passed = <KeyId>[];
    final gate = Completer<bool>();

    await tester.pumpWidget(
      wrap(
        Align(
          alignment: Alignment.bottomCenter,
          child: Composer(
            agent: 'claude',
            controller: controller,
            focusNode: focus,
            canInput: true,
            blocked: '',
            busy: false,
            working: false,
            pending: false,
            onPassKey: passed.add,
            onSend: (_, _) => gate.future,
            onInterrupt: () {},
          ),
        ),
        Brightness.light,
      ),
    );
    addTearDown(() {
      controller.dispose();
      focus.dispose();
    });

    final field = find.byType(CupertinoTextField);
    await tester.tap(field);
    await tester.enterText(field, '发出去');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pump();
    expect(controller.text, isEmpty);

    // 送出期間（_sending == true）：所有按鍵與螢幕鍵盤換行皆不得轉給 CLI，且空輸入框按換行直接吞掉不留空行。
    for (final key in [
      LogicalKeyboardKey.enter,
      LogicalKeyboardKey.escape,
      LogicalKeyboardKey.arrowUp,
      LogicalKeyboardKey.arrowDown,
      LogicalKeyboardKey.tab,
    ]) {
      await tester.sendKeyEvent(key);
    }
    await tester.enterText(field, '\n');
    await tester.pump();
    expect(passed, isEmpty);
    expect(controller.text, isEmpty, reason: '送出期間在空輸入框按換行不應留下空行');

    // 送出完成後按鍵恢復正常轉給 CLI。
    gate.complete(true);
    await tester.pumpAndSettle();
    expect(controller.text, isEmpty);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(passed, [KeyId.enter]);
  });

  testWidgets('語言轉換（含預覽挑選寫法與上傳小膠囊）：下一幀清空，失敗後原文與挑過的寫法皆恢復，重送套用挑過寫法', (tester) async {
    await phone(tester);
    final controller = TextEditingController();
    final focus = FocusNode();
    final addon = LangConvertAddon(
      ComposerContext(agent: 'claude', controller: controller, focusNode: focus),
      loader: _zhLoader,
    )..settings = const ZhTwSettings(preview: true, convertOnSend: {'claude': true});
    final sent = <String>[];
    var gate = Completer<bool>();

    await tester.pumpWidget(
      wrap(
        Overlay(
          initialEntries: [
            OverlayEntry(
              builder: (context) => ColoredBox(
                color: TapTheme.colorsOf(context).bg,
                child: Align(
                  alignment: Alignment.bottomCenter,
                  child: Composer(
                    agent: 'claude',
                    controller: controller,
                    focusNode: focus,
                    canInput: true,
                    blocked: '',
                    busy: false,
                    working: false,
                    pending: false,
                    addons: [addon],
                    onSend: (text, _) async {
                      sent.add(text);
                      return gate.future;
                    },
                    onInterrupt: () {},
                  ),
                ),
              ),
            ),
          ],
        ),
        Brightness.light,
      ),
    );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      addon.dispose();
      controller.dispose();
      focus.dispose();
    });

    const pastedDraft =
        '别删依赖，请检查@.tap-code/uploads/shot-1a2b3c.png并报告评分卡\n<pasted_content id="9ecf">\n1. 完整指令\n</pasted_content>';
    controller.text = pastedDraft;
    await tester.pump();
    expect(find.byType(ComposerPill), findsOneWidget);
    expect(find.semantics.byLabel('別，原文“别”，点选可换写法'), findsOne);

    // 在同步預覽把「别」挑選為「彆」。
    await tester.tapAt(_previewWordCenter(tester, '別'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.bySemanticsLabel('彆'));
    await tester.pump();
    await tester.pump();
    expect(find.semantics.byLabel('彆，原文“别”，点选可换写法'), findsOne);

    // 第一次送出（模擬失敗）：下一幀輸入框、小膠囊與預覽清空；失敗後原文與挑過的「彆」一起恢復！
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pump();
    expect(controller.text, isEmpty);
    expect(find.byType(ComposerPill), findsNothing);
    expect(find.text('输入的文字会在这里显示成繁体'), findsOneWidget);
    expect(gate.isCompleted, isFalse);

    gate.complete(false);
    await tester.pumpAndSettle();
    expect(controller.text, pastedDraft);
    expect(find.byType(ComposerPill), findsOneWidget);
    expect(find.semantics.byLabel('彆，原文“别”，点选可换写法'), findsOne, reason: '失敗放回後預覽挑過的寫法必須恢復');

    // 第二次送出（成功）：套用恢復的「彆」與小膠囊引用前後空白，且不再寫回輸入框。
    gate = Completer<bool>();
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pump();
    expect(controller.text, isEmpty);
    expect(find.text('输入的文字会在这里显示成繁体'), findsOneWidget);

    gate.complete(true);
    await tester.pumpAndSettle();
    expect(controller.text, isEmpty);
    expect(sent.last, startsWith('彆刪依賴'));
    expect(sent.last, contains(' @.tap-code/uploads/shot-1a2b3c.png '));
  });

  testWidgets('語言轉換引擎非同步載入中送出不覆寫新字；讀設定期間被釋放統一回 null 不送出未轉文字', (tester) async {
    await phone(tester);
    final engineGate = Completer<ZhTwEngine>();
    final slowLoader = _DeferredZhTwLoader(engineGate);
    final controller = TextEditingController();
    final focus = FocusNode();
    final addon = LangConvertAddon(
      ComposerContext(agent: 'claude', controller: controller, focusNode: focus),
      loader: slowLoader,
    )..settings = const ZhTwSettings(convertOnSend: {'claude': true});
    final sent = <String>[];

    await tester.pumpWidget(
      wrap(
        Align(
          alignment: Alignment.bottomCenter,
          child: Composer(
            agent: 'claude',
            controller: controller,
            focusNode: focus,
            canInput: true,
            blocked: '',
            busy: false,
            working: false,
            pending: false,
            addons: [addon],
            onSend: (text, _) async {
              sent.add(text);
              return true;
            },
            onInterrupt: () {},
          ),
        ),
        Brightness.light,
      ),
    );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      addon.dispose();
      controller.dispose();
      focus.dispose();
    });

    final field = find.byType(CupertinoTextField);
    await tester.enterText(field, '这个项目的代码');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pump();

    expect(controller.text, isEmpty);
    await tester.enterText(field, '新打的草稿');
    await tester.pump();

    engineGate.complete(_zhLoader.engine!);
    await tester.pump();
    await tester.pump();
    expect(sent, ['這個專案的程式碼']);
    expect(controller.text, '新打的草稿');

    // 讀設定期間插件被釋放時，prepareSend 統一回傳 null 不送出未轉換原文。
    final settingsGate = Completer<void>();
    final disposingController = TextEditingController(text: '这个项目');
    final disposingFocus = FocusNode();
    final disposingAddon = LangConvertAddon(
      ComposerContext(
        agent: 'claude',
        controller: disposingController,
        focusNode: disposingFocus,
        api: _SlowSettingsApi(settingsGate),
      ),
      loader: _zhLoader,
    );
    final preparing = disposingAddon.prepareSend('这个项目');
    disposingAddon.dispose();
    settingsGate.complete();
    expect(await preparing, isNull);
    disposingController.dispose();
    disposingFocus.dispose();
  });

  testWidgets('排隊、插話、儲存修改三種動作：下一幀清空、失敗放回原文、送出期間打字不被覆蓋', (tester) async {
    await phone(tester);
    final controller = TextEditingController();
    final focus = FocusNode();
    var queueGate = Completer<bool>();
    var steerGate = Completer<bool>();
    var saveGate = Completer<bool>();
    final queued = <String>[];
    final steered = <String>[];
    final saved = <String>[];

    Widget build({int? editing}) => Align(
      alignment: Alignment.bottomCenter,
      child: Composer(
        agent: 'claude',
        controller: controller,
        focusNode: focus,
        canInput: true,
        blocked: '',
        busy: true,
        working: true,
        pending: false,
        editing: editing,
        onSend: (_, _) async => true,
        onQueue: (text) async {
          queued.add(text);
          return queueGate.future;
        },
        onSteer: (text) async {
          steered.add(text);
          return steerGate.future;
        },
        onSaveEdit: (text) async {
          saved.add(text);
          return saveGate.future;
        },
        onInterrupt: () {},
      ),
    );

    await tester.pumpWidget(wrap(build(), Brightness.light));
    addTearDown(() {
      controller.dispose();
      focus.dispose();
    });

    final field = find.byType(CupertinoTextField);
    await tester.enterText(field, '排队的任务');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('加入队列'));
    await tester.pump();
    expect(controller.text, isEmpty);
    expect(queueGate.isCompleted, isFalse);

    queueGate.complete(false);
    await tester.pumpAndSettle();
    expect(queued, ['排队的任务']);
    expect(controller.text, '排队的任务');

    queueGate = Completer<bool>();
    await tester.tap(find.bySemanticsLabel('加入队列'));
    await tester.pump();
    expect(controller.text, isEmpty);
    queueGate.complete(true);
    await tester.pumpAndSettle();
    expect(controller.text, isEmpty);

    await tester.enterText(field, '立刻插入');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('插入当前回合'));
    await tester.pump();
    expect(controller.text, isEmpty);
    expect(steerGate.isCompleted, isFalse);

    steerGate.complete(false);
    await tester.pumpAndSettle();
    expect(steered, ['立刻插入']);
    expect(controller.text, '立刻插入');

    steerGate = Completer<bool>();
    await tester.tap(find.bySemanticsLabel('插入当前回合'));
    await tester.pump();
    await tester.enterText(field, '插话期间的新字');
    await tester.pump();
    steerGate.complete(true);
    await tester.pumpAndSettle();
    expect(controller.text, '插话期间的新字');

    await tester.pumpWidget(wrap(build(editing: 1), Brightness.light));
    await tester.enterText(field, '改后的排队消息');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('保存'));
    await tester.pump();
    expect(controller.text, isEmpty);
    expect(saveGate.isCompleted, isFalse);

    saveGate.complete(false);
    await tester.pumpAndSettle();
    expect(saved, ['改后的排队消息']);
    expect(controller.text, '改后的排队消息');

    saveGate = Completer<bool>();
    await tester.tap(find.bySemanticsLabel('保存'));
    await tester.pump();
    expect(controller.text, isEmpty);
    saveGate.complete(true);
    await tester.pumpAndSettle();
    expect(controller.text, isEmpty);
  });

  test('TeamController.sendMessage：POST 成功後立刻回傳並解鎖 sending，不等背景 refresh 完成', () async {
    final stuckRefresh = Completer<Map<String, Object?>>();
    var getCount = 0;
    final api = _TeamHostApi(
      onGetTeam: (path) {
        getCount++;
        return stuckRefresh.future;
      },
      onPostMessage: (_) async => {'targetName': '统筹', 'queued': false},
    );
    final space = _FakeSpace(api);
    final controller = TeamController(space: space, teamId: 'team_1');
    addTearDown(() {
      controller.dispose();
      space.dispose();
    });

    // 若仍 await refresh，這裡會在 200ms 內超時失敗，確保送出後不阻塞在刷新請求上。
    final result = await controller.sendMessage('发给统筹的长消息').timeout(const Duration(milliseconds: 200));
    expect(result.targetName, '统筹');
    expect(result.queued, isFalse);
    expect(controller.sending, isFalse);
    expect(getCount, 1);
  });

  testWidgets('TeamScreen 宿主層：送出失敗提示並放回原文；送出中切走（卸載）失敗保留存檔、成功清空存檔', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final drafts = DraftStore.memory();
    final prefs = Prefs.memory(null, AwayStore.memory(), drafts);
    late Completer<Object?> postGate;
    final api = _TeamHostApi(onPostMessage: (_) => postGate.future);
    final space = _FakeSpace(api);
    addTearDown(space.dispose);

    Widget buildTeam() => MaterialApp(
      debugShowCheckedModeBanner: false,
      builder: (context, child) => UiScale(
        touch: false,
        child: TapThemeScope(brightness: Brightness.light, child: child!),
      ),
      home: TeamScreen(
        teamId: 'team_1',
        space: space,
        prefs: prefs,
        plugins: const [],
        onOpenSession: (_) {},
        onArchived: () {},
      ),
    );

    // 1. 停留頁面上送出失敗：顯示錯誤提示並把原文放回輸入框。
    postGate = Completer<Object?>();
    await tester.pumpWidget(buildTeam());
    await tester.pumpAndSettle();

    final field = find.descendant(of: find.byType(Composer), matching: find.byType(EditableText));
    await tester.tap(field);
    await tester.enterText(field, '留在本页失败的原文');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pump();
    expect(tester.widget<Composer>(find.byType(Composer)).controller.text, isEmpty);
    // 送出途中存檔必須保護原文，不得被清成空字串。
    expect(drafts.text('team:team_1'), '留在本页失败的原文');

    postGate.completeError(const ApiError('团队发送失败', 500));
    await tester.pumpAndSettle();
    expect(find.textContaining('团队发送失败'), findsOneWidget);
    expect(tester.widget<Composer>(find.byType(Composer)).controller.text, '留在本页失败的原文');

    // 2. 送出中切走（整棵 TeamScreen 卸載）後 POST 失敗：存檔保留原文，回來自動載入輸入框。
    postGate = Completer<Object?>();
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pump();
    expect(drafts.text('team:team_1'), '留在本页失败的原文');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    postGate.completeError(const ApiError('断网了', 0));
    await tester.pump();
    expect(drafts.text('team:team_1'), '留在本页失败的原文');
    // 結果未知：先對照時間線（預設 15 秒），時間線沒有這則才算沒送出，存檔仍是原文。
    await tester.pump(const Duration(seconds: 16));
    expect(drafts.text('team:team_1'), '留在本页失败的原文');

    await tester.pumpWidget(buildTeam());
    await tester.pumpAndSettle();
    expect(tester.widget<Composer>(find.byType(Composer)).controller.text, '留在本页失败的原文');

    // 3. 送出中切走，重新打開改寫存檔（仍含原文）後舊請求才失敗：不得用舊快照覆蓋改寫過的新內容。
    postGate = Completer<Object?>();
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    drafts.change('team:team_1', '留在本页失败的原文（重开后已改写）');
    postGate.completeError(const ApiError('旧请求失败', 500));
    await tester.pump();
    expect(drafts.text('team:team_1'), '留在本页失败的原文（重开后已改写）');

    // 4. 送出中切走後 POST 成功：存檔清空、_afterSend 不在已釋放控制器上重建插件，回來輸入框為空。
    await tester.pumpWidget(buildTeam());
    await tester.pumpAndSettle();
    await tester.enterText(field, '切走后成功的原文');
    await tester.pump();
    postGate = Completer<Object?>();
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pump();
    expect(drafts.text('team:team_1'), '切走后成功的原文');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    postGate.complete({'targetName': '统筹', 'queued': false});
    await tester.pump();
    expect(drafts.text('team:team_1'), isEmpty);

    await tester.pumpWidget(buildTeam());
    await tester.pumpAndSettle();
    expect(tester.widget<Composer>(find.byType(Composer)).controller.text, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('snapshotForSend 拋錯時不殘留宿主待送狀態；TeamLead 釋放後呼叫 asked／showTab／afterSend 不拋錯', (tester) async {
    await phone(tester);
    final controller = TextEditingController(text: '保持不变的原文');
    final focus = FocusNode();
    final events = <String>[];
    final addon = _ThrowingSnapshotAddon();

    late BuildContext hostContext;
    await tester.pumpWidget(
      wrap(
        Builder(
          builder: (context) {
            hostContext = context;
            return Align(
              alignment: Alignment.bottomCenter,
              child: Composer(
                agent: 'claude',
                controller: controller,
                focusNode: focus,
                canInput: true,
                blocked: '',
                busy: false,
                working: false,
                pending: false,
                addons: [addon],
                onSendStarted: (o) => events.add('start:$o'),
                onSendSettled: (o, ok) => events.add('settle:$o:$ok'),
                onSend: (_, _) async => true,
                onInterrupt: () {},
              ),
            );
          },
        ),
        Brightness.light,
      ),
    );
    addTearDown(() {
      addon.dispose();
      controller.dispose();
      focus.dispose();
    });

    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pump();
    expect(events, isEmpty, reason: '前置 snapshotForSend 拋錯時不應呼叫 onSendStarted 或殘留待送狀態');
    expect(controller.text, '保持不变的原文');

    // TeamLead 釋放後收到收尾呼叫不得觸發已釋放 ChangeNotifier 例外。
    final leadDraft = TextEditingController();
    final leadFocus = FocusNode();
    final api = _TeamHostApi();
    final space = _FakeSpace(api);
    final lead = TeamLead(
      space: space,
      setup: TeamLeadSetup(teamId: 'team_1', onOpenSession: (_) {}, onArchived: () {}),
      draft: leadDraft,
      focus: leadFocus,
      contextOf: () => hostContext,
      onMissing: (_) {},
      reveal: (_) {},
      openInspector: (_, {verifyJob}) {},
    );
    addTearDown(() {
      leadDraft.dispose();
      leadFocus.dispose();
      space.dispose();
    });
    lead.dispose();
    expect(() => lead.asked(), returnsNormally);
    expect(() => lead.showTab(LeaderTab.team), returnsNormally);
    expect(() => lead.afterSend(), returnsNormally);
  });

  testWidgets('SessionScreen 宿主層：送出中 CLI 結束換成 EndedCard 與卸載整頁時失敗不丟原文；排隊編輯成功放回原草稿與 404 分支', (tester) async {
    await phone(tester);
    final streamServer = await _MiniStreamServer.start(tester);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await streamServer.close(tester);
    });

    final drafts = DraftStore.memory();
    final prefs = Prefs.memory(null, AwayStore.memory(), drafts);
    var postQueueGate = Completer<Object?>();
    var putQueueGate = Completer<Object?>();
    final api = _SessionHostApi(
      streamServer.address,
      onPostQueue: (_, _) => postQueueGate.future,
      onPutQueue: (_, _) => putQueueGate.future,
    );
    final space = _FakeSpace(api, address: streamServer.address);
    addTearDown(space.dispose);

    Session makeSession({String status = 'running', List<Map<String, Object?>> queue = const []}) => Session.fromJson({
      'id': 's1',
      'projectId': 'p1',
      'title': '工作中的会话',
      'agent': 'claude',
      'createdAt': 1,
      'status': status,
      'cli': {'state': 'busy', 'since': 5},
      'queue': queue,
    });

    Widget buildScreen(Session session) => wrap(
      SessionScreen(
        session: session,
        space: space,
        now: 10,
        waiting: 0,
        visible: true,
        onMenu: () {},
        onMissing: (_) {},
        prefs: prefs,
      ),
      Brightness.light,
    );

    // 1. 排隊編輯（_saveEdit）：成功後放回編輯前草稿並保留中途新打的字（含組字不打斷），404 放回改好的原文並提示。
    final queuedSession = makeSession(
      queue: [
        {'id': 'q1', 'text': '旧的排队消息', 'createdAt': 2, 'state': 'queued', 'automatic': false},
      ],
    );
    await tester.pumpWidget(buildScreen(queuedSession));
    for (var i = 0; i < 30 && !tester.widget<Composer>(find.byType(Composer)).canInput; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect(tester.widget<Composer>(find.byType(Composer)).canInput, isTrue);

    final field = find.descendant(of: find.byType(Composer), matching: find.byType(EditableText));
    await tester.tap(field);
    await tester.enterText(field, '编辑前的草稿');
    await tester.pump();

    // 展開排隊卡點編輯。
    await tester.tap(find.bySemanticsLabel('编辑'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('编辑排队的第 1 条'), findsOneWidget);
    expect(tester.widget<Composer>(find.byType(Composer)).controller.text, '旧的排队消息');

    // 先測 404 分支：下一幀清空，回 404 後顯示提示並放回改好的原文。
    await tester.enterText(field, '已修改但被删掉的消息');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('保存'));
    await tester.pump();
    expect(tester.widget<Composer>(find.byType(Composer)).controller.text, isEmpty);

    putQueueGate.completeError(const ApiError('not found', 404));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('这条已经发出或删除，改好的内容还在输入框里'), findsOneWidget);
    expect(tester.widget<Composer>(find.byType(Composer)).controller.text, '已修改但被删掉的消息');

    // 再測成功分支：編輯前先有草稿，保存途中輸入法組字中，保存成功放回「编辑前草稿\n新組字」且保留 composing。
    await tester.enterText(field, '原本写的草稿');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('编辑'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.enterText(field, '新改好的排队消息');
    await tester.pump();

    putQueueGate = Completer<Object?>();
    await tester.tap(find.bySemanticsLabel('保存'));
    await tester.pump();
    expect(tester.widget<Composer>(find.byType(Composer)).controller.text, isEmpty);

    await tester.showKeyboard(field);
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '补充zhong',
        selection: TextSelection.collapsed(offset: 7),
        composing: TextRange(start: 2, end: 7),
      ),
    );
    await tester.pump();

    putQueueGate.complete(<String, Object?>{});
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    final afterSave = tester.widget<Composer>(find.byType(Composer)).controller.value;
    expect(afterSave.text, '原本写的草稿\n补充zhong');
    const prevShift = '原本写的草稿'.length + 1;
    expect(afterSave.composing, const TextRange(start: 2 + prevShift, end: 7 + prevShift));

    // 2. 送出中 CLI 結束把 Composer 換成 EndedCard，POST /queue 失敗：SessionScreen 仍放回控制器與存檔。
    await tester.enterText(field, '结束前发出的排队原文');
    await tester.pump();
    postQueueGate = Completer<Object?>();
    await tester.tap(find.bySemanticsLabel('加入队列'));
    await tester.pump();
    expect(tester.widget<Composer>(find.byType(Composer)).controller.text, isEmpty);
    expect(drafts.text('s1'), '结束前发出的排队原文');

    // 推送 CLI 結束，Composer 被 EndedCard 替換掉。
    streamServer.pushExited();
    for (var i = 0; i < 30 && find.byType(EndedCard).evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect(find.byType(EndedCard), findsOneWidget);
    expect(find.byType(Composer), findsNothing);

    // 此時 POST /queue 失敗回傳：原文同時留在存檔與宿主 _draft 控制器裡。
    postQueueGate.completeError(const ApiError('会话已结束', 409));
    await tester.pump();
    await tester.pump();
    expect(drafts.text('s1'), '结束前发出的排队原文');

    // 不重建 SessionScreen，由同一狀態收到 running 切回 Composer：直接驗證宿主把原文放回了 _draft 控制器本身。
    streamServer.pushRunning();
    for (var i = 0; i < 30 && find.byType(Composer).evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect(find.byType(Composer), findsOneWidget);
    expect(tester.widget<Composer>(find.byType(Composer)).controller.text, '结束前发出的排队原文');

    // 3. 整棵 SessionScreen 在送出中卸載，POST /queue 失敗：存檔保留原文，重新掛載時回到輸入框。
    await tester.enterText(field, '切走前发出的排队原文');
    await tester.pump();
    postQueueGate = Completer<Object?>();
    await tester.tap(find.bySemanticsLabel('加入队列'));
    await tester.pump();
    expect(tester.widget<Composer>(find.byType(Composer)).controller.text, isEmpty);
    expect(drafts.text('s1'), '切走前发出的排队原文');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    postQueueGate.completeError(const ApiError('断网失败', 0));
    await tester.pump();
    expect(drafts.text('s1'), '切走前发出的排队原文');
    // 結果未知：先對照排隊清單（預設 15 秒），清單沒有這則才算沒排進，存檔仍是原文。
    await tester.pump(const Duration(seconds: 16));
    expect(drafts.text('s1'), '切走前发出的排队原文');

    await tester.pumpWidget(buildScreen(makeSession()));
    await tester.pump();
    expect(tester.widget<Composer>(find.byType(Composer)).controller.text, '切走前发出的排队原文');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 11));
  });

  testWidgets('WebSocket submit 未回確認時整頁卸載：已送出的原文不殘留於存檔，送出期間補打的新字保留', (tester) async {
    await phone(tester);
    final streamServer = await _MiniStreamServer.start(tester);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await streamServer.close(tester);
    });

    final drafts = DraftStore.memory();
    final prefs = Prefs.memory(null, AwayStore.memory(), drafts);
    final api = _SessionHostApi(streamServer.address);
    final space = _FakeSpace(api, address: streamServer.address);
    addTearDown(space.dispose);

    final idleSession = Session.fromJson({
      'id': 's_ws',
      'projectId': 'p1',
      'title': '空闲会话',
      'agent': 'claude',
      'createdAt': 1,
      'status': 'running',
      'cli': {'state': 'idle', 'since': 5},
    });

    Widget buildIdle() => wrap(
      SessionScreen(
        session: idleSession,
        space: space,
        now: 10,
        waiting: 0,
        visible: true,
        onMenu: () {},
        onMissing: (_) {},
        prefs: prefs,
      ),
      Brightness.light,
    );

    final field = find.descendant(of: find.byType(Composer), matching: find.byType(EditableText));

    // 1. 送出後 WebSocket submit 尚未回確認就整頁卸載：存檔清空，重進後輸入框為空。
    await tester.pumpWidget(buildIdle());
    for (var i = 0; i < 30 && !tester.widget<Composer>(find.byType(Composer)).canInput; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect(tester.widget<Composer>(find.byType(Composer)).canInput, isTrue);

    await tester.tap(field);
    await tester.enterText(field, '通过WebSocket发出的原文');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pump();
    expect(tester.widget<Composer>(find.byType(Composer)).controller.text, isEmpty);
    for (var i = 0; i < 30 && streamServer.submitted.isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect(streamServer.submitted, ['通过WebSocket发出的原文']);

    // 在未收到 submitted 確認前整頁卸載（等同點「新会话」或關閉分頁）。
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(drafts.text('s_ws'), isEmpty, reason: 'WebSocket submit 途中卸載不得把已送出的原文留在存檔');

    await tester.pumpWidget(buildIdle());
    for (var i = 0; i < 30 && !tester.widget<Composer>(find.byType(Composer)).canInput; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect(tester.widget<Composer>(find.byType(Composer)).controller.text, isEmpty);

    // 2. 送出途中輸入新字後整頁卸載：只去掉已送出原文，保留送出期間補打的新字。
    await tester.tap(field);
    await tester.enterText(field, '第二条WS消息');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pump();
    expect(tester.widget<Composer>(find.byType(Composer)).controller.text, isEmpty);

    await tester.enterText(field, '送出期间补打的新草稿');
    await tester.pump();
    for (var i = 0; i < 30 && streamServer.submitted.length < 2; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(drafts.text('s_ws'), '送出期间补打的新草稿');

    await tester.pumpWidget(buildIdle());
    await tester.pump();
    expect(tester.widget<Composer>(find.byType(Composer)).controller.text, '送出期间补打的新草稿');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 11));
  });

  group('結果未知（逾時、連線中斷）時對照後端', () {
    tearDown(() => unknownSendConfirm = const SendConfirm());

    Map<String, Object?> teamWith(_TeamHostApi api, List<Map<String, Object?>> events) {
      final team = Map<String, Object?>.of(api._defaultTeam);
      team['events'] = events;
      return team;
    }

    List<Map<String, Object?>> landedEvents(String text) => [
      {
        'seq': 2,
        'teamId': 'team_1',
        'kind': 'user_msg',
        'sessionId': 's_lead',
        'payload': {'text': text, 'targetSessionId': 's_lead', 'targetName': '统筹'},
        'createdAt': 2000,
      },
      {
        'seq': 3,
        'teamId': 'team_1',
        'kind': 'system',
        'sessionId': 's_lead',
        'payload': {'text': '成员「统筹」正在工作，消息已加入队列，这一轮结束后送出'},
        'createdAt': 2001,
      },
    ];

    test('TeamController.sendMessage：逾時但時間線已有這則時視為已送出（含排隊），不重送', () async {
      unknownSendConfirm = const SendConfirm(window: Duration(milliseconds: 60), interval: Duration(milliseconds: 10));
      var landed = false;
      late final _TeamHostApi api;
      api = _TeamHostApi(
        onPostMessage: (_) async {
          // 後端已排進佇列，但回應沒有及時回到頁面。
          landed = true;
          throw const ApiError.unreachable();
        },
        onGetTeam: (path) async =>
            path.contains('afterSeq=') && landed ? teamWith(api, landedEvents('逾时但已排队的消息')) : api._defaultTeam,
      );
      final space = _FakeSpace(api);
      final controller = TeamController(space: space, teamId: 'team_1');
      addTearDown(() {
        controller.dispose();
        space.dispose();
      });
      await controller.refresh();

      final result = await controller.sendMessage('逾时但已排队的消息');
      expect(api.messageWaits, [TeamController.sendWait]);
      expect(result.targetName, '统筹');
      expect(result.queued, isTrue);
      expect(controller.sending, isFalse);
      expect(api.posts.where((post) => post.$1 == '/teams/team_1/messages'), hasLength(1));
    });

    test('TeamController.sendMessage：時間線一直沒有這則才照失敗處理；後端回了錯誤時不對照', () async {
      unknownSendConfirm = const SendConfirm(window: Duration(milliseconds: 100), interval: Duration(milliseconds: 10));
      var afterReads = 0;
      Object failure = const ApiError.unreachable();
      final api = _TeamHostApi(
        onPostMessage: (_) async => throw failure,
        onGetTeam: (path) async {
          if (path.contains('afterSeq=')) afterReads++;
          // 時間線上只有更早送出的同一句（序號不在送出之後），不算這一次。
          return {
            ...(_TeamHostApi()._defaultTeam),
            'events': [
              {
                'seq': 1,
                'teamId': 'team_1',
                'kind': 'user_msg',
                'sessionId': 's_lead',
                'payload': {'text': '没有送达的消息'},
                'createdAt': 1000,
              },
            ],
          };
        },
      );
      final space = _FakeSpace(api);
      final controller = TeamController(space: space, teamId: 'team_1');
      addTearDown(() {
        controller.dispose();
        space.dispose();
      });
      await controller.refresh();

      await expectLater(
        controller.sendMessage('没有送达的消息'),
        throwsA(isA<ApiError>().having((error) => error.status, 'status', 0)),
      );
      expect(afterReads, greaterThanOrEqualTo(2));
      expect(controller.sending, isFalse);

      afterReads = 0;
      failure = const ApiError('团队发送失败', 500);
      await expectLater(
        controller.sendMessage('没有送达的消息'),
        throwsA(isA<ApiError>().having((error) => error.status, 'status', 500)),
      );
      expect(afterReads, 0);
    });

    testWidgets('TeamScreen：發送逾時但後端已排進佇列時輸入框保持清空、不提示失敗', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final drafts = DraftStore.memory();
      final prefs = Prefs.memory(null, AwayStore.memory(), drafts);
      var landed = false;
      late final _TeamHostApi api;
      api = _TeamHostApi(
        onPostMessage: (_) async {
          landed = true;
          throw const ApiError.unreachable();
        },
        onGetTeam: (path) async => landed ? teamWith(api, landedEvents('统筹工作中发出的长消息')) : api._defaultTeam,
      );
      final space = _FakeSpace(api);
      addTearDown(space.dispose);

      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          builder: (context, child) => UiScale(
            touch: false,
            child: TapThemeScope(brightness: Brightness.light, child: child!),
          ),
          home: TeamScreen(
            teamId: 'team_1',
            space: space,
            prefs: prefs,
            plugins: const [],
            onOpenSession: (_) {},
            onArchived: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      final field = find.descendant(of: find.byType(Composer), matching: find.byType(EditableText));
      await tester.tap(field);
      await tester.enterText(field, '统筹工作中发出的长消息');
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('发送'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(tester.widget<Composer>(find.byType(Composer)).controller.text, isEmpty);
      expect(drafts.text('team:team_1'), isEmpty);
      expect(find.textContaining('无法连接执行内核'), findsNothing);
      expect(find.textContaining('已加入 统筹 的会话队列'), findsOneWidget);
      expect(api.posts.where((post) => post.$1 == '/teams/team_1/messages'), hasLength(1));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('SessionScreen：排隊逾時時以排隊清單為準，已排進保持清空，沒排進才放回原文', (tester) async {
      await phone(tester);
      final streamServer = await _MiniStreamServer.start(tester);
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await streamServer.close(tester);
      });

      final drafts = DraftStore.memory();
      final prefs = Prefs.memory(null, AwayStore.memory(), drafts);
      final queue = <Map<String, Object?>>[
        // 送出前就有一則同文字的排隊項目：不能把它當成這次排進去的。
        {'id': 'old', 'text': '工作中发出的排队消息', 'at': 1, 'state': 'pending'},
      ];
      var accept = true;
      var posts = 0;
      Map<String, Object?> sessionJson() => {
        'id': 's1',
        'projectId': 'p1',
        'title': '工作中的会话',
        'agent': 'claude',
        'createdAt': 1,
        'status': 'running',
        'cli': {'state': 'busy', 'since': 5},
        'queue': List<Map<String, Object?>>.of(queue),
      };
      final api = _SessionHostApi(
        streamServer.address,
        onPostQueue: (_, body) async {
          posts++;
          // 後端收下（或沒收下）之後，回應沒有及時回到頁面。
          if (accept) queue.add({'id': 'new$posts', 'text': (body as Map)['text'], 'at': 2, 'state': 'pending'});
          throw const ApiError.unreachable();
        },
        onGetSessions: () async => [sessionJson()],
      );
      final space = _FakeSpace(api, address: streamServer.address);
      addTearDown(space.dispose);

      await tester.pumpWidget(
        wrap(
          SessionScreen(
            session: Session.fromJson(sessionJson()),
            space: space,
            now: 10,
            waiting: 0,
            visible: true,
            onMenu: () {},
            onMissing: (_) {},
            prefs: prefs,
          ),
          Brightness.light,
        ),
      );
      for (var i = 0; i < 30 && !tester.widget<Composer>(find.byType(Composer)).canInput; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
      final field = find.descendant(of: find.byType(Composer), matching: find.byType(EditableText));

      // 1. 已排進：第一次對照就找到新的項目，輸入框保持清空、不提示失敗。
      await tester.tap(field);
      await tester.enterText(field, '工作中发出的排队消息');
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('加入队列'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.widget<Composer>(find.byType(Composer)).controller.text, isEmpty);
      expect(drafts.text('s1'), isEmpty);
      expect(find.textContaining('无法连接执行内核'), findsNothing);
      expect(posts, 1);

      // 2. 沒排進：對照期滿（15 秒）清單仍只有舊項目，才放回原文並提示。
      accept = false;
      final readsBefore = api.sessionReads;
      await tester.enterText(field, '工作中发出的排队消息');
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('加入队列'));
      await tester.pump();
      expect(tester.widget<Composer>(find.byType(Composer)).controller.text, isEmpty);
      await tester.pump(const Duration(seconds: 5));
      // 對照期間不放回原文。
      expect(tester.widget<Composer>(find.byType(Composer)).controller.text, isEmpty);
      await tester.pump(const Duration(seconds: 11));
      await tester.pump();
      expect(tester.widget<Composer>(find.byType(Composer)).controller.text, '工作中发出的排队消息');
      expect(find.text(queueUnconfirmedNotice), findsOneWidget);
      expect(find.textContaining('无法连接执行内核'), findsNothing);
      expect(api.sessionReads - readsBefore, greaterThanOrEqualTo(10));
      expect(posts, 2);

      // 收掉頁面後讓串流的重連計時器走完，不留未結束的計時器。
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 11));
    });

    test('TeamController.sendMessage：前一則同文字已送出、背景刷新失敗時，下一則逾時不誤認成前一則', () async {
      unknownSendConfirm = const SendConfirm(window: Duration(milliseconds: 100), interval: Duration(milliseconds: 10));
      late final _TeamHostApi api;
      final sent = landedEvents('继续').first;
      var sends = 0;
      var failRefresh = false;
      api = _TeamHostApi(
        onPostMessage: (_) async {
          sends++;
          if (sends == 1) {
            // 第一則送出成功；接著的背景刷新失敗，手上的時間線停在送出之前。
            failRefresh = true;
            return {'event': sent, 'targetName': '统筹', 'queued': false};
          }
          // 第二則沒有到後端。
          throw const ApiError.unreachable();
        },
        onGetTeam: (path) async {
          if (!path.contains('afterSeq=')) return api._defaultTeam;
          if (failRefresh) {
            failRefresh = false;
            throw const ApiError('读取失败', 500);
          }
          final after = int.parse(Uri.parse('http://fake$path').queryParameters['afterSeq']!);
          return teamWith(api, [if ((sent['seq'] as int) > after) sent]);
        },
      );
      final space = _FakeSpace(api);
      final controller = TeamController(space: space, teamId: 'team_1');
      addTearDown(() {
        controller.dispose();
        space.dispose();
      });
      await controller.refresh();

      await controller.sendMessage('继续');
      await pumpEventQueue();
      expect(failRefresh, isFalse);
      await expectLater(
        controller.sendMessage('继续'),
        throwsA(isA<ApiError>().having((error) => error.status, 'status', 0)),
      );
      expect(api.messageWaits, [TeamController.sendWait, TeamController.sendWait]);
    });

    testWidgets('SessionScreen：前一則同文字排進成功（推送未到），下一則逾時沒到後端時放回原文並提示無法確認', (tester) async {
      await phone(tester);
      final streamServer = await _MiniStreamServer.start(tester);
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await streamServer.close(tester);
      });

      final drafts = DraftStore.memory();
      final prefs = Prefs.memory(null, AwayStore.memory(), drafts);
      // 後端的排隊清單；頁面拿到的會話資料一直是送出前的（推送還沒到）。
      final backendQueue = <Map<String, Object?>>[];
      var posts = 0;
      Map<String, Object?> sessionJson(List<Map<String, Object?>> queue) => {
        'id': 's1',
        'projectId': 'p1',
        'title': '工作中的会话',
        'agent': 'claude',
        'createdAt': 1,
        'status': 'running',
        'cli': {'state': 'busy', 'since': 5},
        'queue': List<Map<String, Object?>>.of(queue),
      };
      final api = _SessionHostApi(
        streamServer.address,
        onPostQueue: (_, body) async {
          posts++;
          if (posts == 1) {
            final item = {'id': 'q1', 'text': (body as Map)['text'], 'at': 2, 'state': 'pending'};
            backendQueue.add(item);
            return item;
          }
          // 第二則逾時，根本沒到後端。
          throw const ApiError.unreachable();
        },
        onGetSessions: () async => [sessionJson(backendQueue)],
      );
      final space = _FakeSpace(api, address: streamServer.address);
      addTearDown(space.dispose);

      await tester.pumpWidget(
        wrap(
          SessionScreen(
            session: Session.fromJson(sessionJson(const [])),
            space: space,
            now: 10,
            waiting: 0,
            visible: true,
            onMenu: () {},
            onMissing: (_) {},
            prefs: prefs,
          ),
          Brightness.light,
        ),
      );
      for (var i = 0; i < 30 && !tester.widget<Composer>(find.byType(Composer)).canInput; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
      final field = find.descendant(of: find.byType(Composer), matching: find.byType(EditableText));

      await tester.tap(field);
      await tester.enterText(field, '继续');
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('加入队列'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.widget<Composer>(find.byType(Composer)).controller.text, isEmpty);
      expect(posts, 1);

      await tester.enterText(field, '继续');
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('加入队列'));
      await tester.pump();
      expect(tester.widget<Composer>(find.byType(Composer)).controller.text, isEmpty);
      // 對照期間清單裡只有第一則（q1，送出成功時已記下），不算這一則；期滿放回原文並提示無法確認。
      await tester.pump(const Duration(seconds: 16));
      await tester.pump();
      expect(tester.widget<Composer>(find.byType(Composer)).controller.text, '继续');
      expect(find.text(queueUnconfirmedNotice), findsOneWidget);
      expect(posts, 2);
      expect(api.sessionReads, greaterThanOrEqualTo(10));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 11));
    });

    // 對話紀錄的一頁（照後端 /transcript 的格式）與一則你的訊息。
    Map<String, Object?> transcriptPage(int start, int cursor, List<Map<String, Object?>> events) => {
      'parser': 1,
      'available': true,
      'agentSessionId': 'a1',
      'start': start,
      'cursor': cursor,
      'size': cursor,
      'more': false,
      'events': events,
    };
    Map<String, Object?> userEvent(String uuid, String text, int at) => {
      'kind': 'user',
      'uuid': uuid,
      'at': at,
      'text': text,
    };
    Map<String, Object?> queueSession(List<Map<String, Object?>> queue) => {
      'id': 's1',
      'projectId': 'p1',
      'title': '工作中的会话',
      'agent': 'claude',
      'createdAt': 1,
      'status': 'running',
      'cli': {'state': 'busy', 'since': 5},
      'queue': List<Map<String, Object?>>.of(queue),
    };

    Future<Finder> openQueueSession(WidgetTester tester, _FakeSpace space, Prefs prefs, Session session) async {
      await tester.pumpWidget(
        wrap(
          SessionScreen(
            session: session,
            space: space,
            now: 10,
            waiting: 0,
            visible: true,
            onMenu: () {},
            onMissing: (_) {},
            prefs: prefs,
          ),
          Brightness.light,
        ),
      );
      for (var i = 0; i < 30 && !tester.widget<Composer>(find.byType(Composer)).canInput; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
      expect(tester.widget<Composer>(find.byType(Composer)).canInput, isTrue);
      return find.descendant(of: find.byType(Composer), matching: find.byType(EditableText));
    }

    testWidgets('SessionScreen：送出時對話尚未載入、對照期間載入的舊紀錄有同一句，仍不算已排進', (tester) async {
      await phone(tester);
      final streamServer = await _MiniStreamServer.start(tester);
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await streamServer.close(tester);
      });
      final prefs = Prefs.memory(null, AwayStore.memory(), DraftStore.memory());
      final transcriptGate = Completer<Map<String, Object?>>();
      var posts = 0;
      final api = _SessionHostApi(
        streamServer.address,
        onPostQueue: (_, _) async {
          posts++;
          // 請求沒有到後端。
          throw const ApiError.unreachable();
        },
        onGetSessions: () async => [queueSession(const [])],
        // 對話紀錄到送出之後才讀到。
        onGetTranscript: () => transcriptGate.future,
      );
      final space = _FakeSpace(api, address: streamServer.address);
      addTearDown(space.dispose);
      final field = await openQueueSession(tester, space, prefs, Session.fromJson(queueSession(const [])));

      await tester.tap(field);
      await tester.enterText(field, '继续');
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('加入队列'));
      await tester.pump();
      expect(tester.widget<Composer>(find.byType(Composer)).controller.text, isEmpty);

      // 對照期間對話紀錄載入：更早之前你送過同一句。
      transcriptGate.complete(transcriptPage(0, 100, [userEvent('u_old', '继续', 1000)]));
      await tester.pump(const Duration(seconds: 2));
      expect(tester.widget<Composer>(find.byType(Composer)).controller.text, isEmpty);

      await tester.pump(const Duration(seconds: 14));
      await tester.pump();
      expect(tester.widget<Composer>(find.byType(Composer)).controller.text, '继续');
      expect(find.text(queueUnconfirmedNotice), findsOneWidget);
      expect(posts, 1);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 11));
    });

    testWidgets('SessionScreen：排隊清單原本就有同一句，對照期間它送進 CLI 出現在對話，仍不算這一則已排進', (tester) async {
      await phone(tester);
      final streamServer = await _MiniStreamServer.start(tester);
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await streamServer.close(tester);
      });
      final prefs = Prefs.memory(null, AwayStore.memory(), DraftStore.memory());
      final backendQueue = <Map<String, Object?>>[
        {'id': 'q0', 'text': '继续', 'at': 1, 'state': 'pending'},
      ];
      var posts = 0;
      final api = _SessionHostApi(
        streamServer.address,
        onPostQueue: (_, _) async {
          posts++;
          // 這一則沒有到後端。
          throw const ApiError.unreachable();
        },
        onGetSessions: () async => [queueSession(backendQueue)],
        onGetTranscript: () async => transcriptPage(0, 100, const []),
      );
      final space = _FakeSpace(api, address: streamServer.address);
      addTearDown(space.dispose);
      final field = await openQueueSession(tester, space, prefs, Session.fromJson(queueSession(backendQueue)));

      await tester.tap(field);
      await tester.enterText(field, '继续');
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('加入队列'));
      await tester.pump();
      expect(tester.widget<Composer>(find.byType(Composer)).controller.text, isEmpty);

      // 對照期間原本排著的 q0 送進 CLI：離開排隊清單，對話接著出現同一句。
      backendQueue.clear();
      space.push({
        'type': 'transcript',
        'id': 's1',
        'page': transcriptPage(100, 200, [userEvent('u_q0', '继续', 2000)]),
      });
      await tester.pump(const Duration(seconds: 2));
      expect(tester.widget<Composer>(find.byType(Composer)).controller.text, isEmpty);

      await tester.pump(const Duration(seconds: 14));
      await tester.pump();
      expect(tester.widget<Composer>(find.byType(Composer)).controller.text, '继续');
      expect(find.text(queueUnconfirmedNotice), findsOneWidget);
      expect(posts, 1);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 11));
    });

    testWidgets('SessionScreen：打開頁面時伺服器快照已帶排隊訊息，列在輸入卡上方待發送清單（對話無排隊氣泡），能編輯也能刪除', (tester) async {
      await phone(tester);
      final streamServer = await _MiniStreamServer.start(tester);
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await streamServer.close(tester);
      });
      final prefs = Prefs.memory(null, AwayStore.memory(), DraftStore.memory());
      final putCalls = <(String, Object?)>[];
      final deleteCalls = <String>[];
      final initialQueue = <Map<String, Object?>>[
        {'id': 'q-snap-1', 'text': '快照里的待发消息', 'at': 1, 'state': 'pending'},
        {'id': 'q-snap-2', 'text': '旧状态字段排队消息', 'at': 2, 'state': 'queued'},
      ];
      final api = _SessionHostApi(
        streamServer.address,
        onPutQueue: (path, body) async {
          putCalls.add((path, body));
          return <String, Object?>{};
        },
        onDeleteQueue: (path) async {
          deleteCalls.add(path);
          return <String, Object?>{};
        },
      );
      final space = _FakeSpace(api, address: streamServer.address);
      addTearDown(space.dispose);

      final field = await openQueueSession(tester, space, prefs, Session.fromJson(queueSession(initialQueue)));

      // 兩則快照排隊訊息列在輸入卡上方的待發送清單，對話裡不畫「排队中」氣泡。
      expect(find.text('排队 2 条 · 这一轮结束后依次发送'), findsOneWidget);
      expect(find.textContaining('快照里的待发消息', findRichText: true), findsOneWidget);
      expect(find.textContaining('旧状态字段排队消息', findRichText: true), findsOneWidget);
      expect(find.textContaining('排队中 ·'), findsNothing);
      expect(find.bySemanticsLabel('编辑'), findsNWidgets(2));
      expect(find.bySemanticsLabel('删除'), findsNWidgets(2));

      // 編輯第一則：輸入框載入原文，修改後送出 PUT。
      await tester.tap(find.bySemanticsLabel('编辑').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.widget<Composer>(find.byType(Composer)).controller.text, '快照里的待发消息');
      await tester.enterText(field, '已编辑的快照消息');
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('保存'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(putCalls, hasLength(1));
      expect(putCalls.single.$1, '/sessions/s1/queue/q-snap-1');
      expect(putCalls.single.$2, {'text': '已编辑的快照消息'});

      // 刪除第二則（state: 'queued'）：送出 DELETE，對話裡不出現「已发送」。
      await tester.tap(find.bySemanticsLabel('删除').last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(deleteCalls, ['/sessions/s1/queue/q-snap-2']);
      expect(find.text('已发送'), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 11));
    });
  });
}
