// 模型能力的請求生命週期與選項列接線，避免把顯示別名或短暫故障當成 High 上限。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/stream.dart';
import 'package:tap_code/logic/backend_info.dart' show BackendInfo;
import 'package:tap_code/logic/transcript.dart' show CliStatus;
import 'package:tap_code/pages/session/session_options.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/session_terminal.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/ui/option_menu.dart';

import 'composer_test.dart' show phone;
import 'login_test.dart' show wrap;
import 'reconnect_test.dart' show FakeApi;

class Space extends ServerSpace {
  Space(this.fake) : super(const Server(id: 'local', name: '测试', address: 'http://fake', token: 'test'));
  final FakeApi fake;
  @override
  Api get api => fake;
}

final catalog = <String, dynamic>{
  'models': [
    {
      'id': 'other/gpt-6.2',
      'name': '其他供应商',
      'efforts': [
        {'id': 'high'},
      ],
    },
    {
      'id': 'chosen/gpt-6.2',
      'name': '供应商自定义名称',
      'efforts': [
        {'id': 'low'},
        {'id': 'high'},
        {'id': 'ultra'},
      ],
    },
  ],
};

SessionOptions makeOptions(FakeApi api, {String agent = 'codex'}) {
  final stream = SessionStream(address: 'http://fake', token: 'test', session: 's1', onChanged: () {})..close();
  final terminal = SessionTerminal();
  final options = SessionOptions(
    space: Space(api),
    agent: agent,
    stream: stream,
    terminal: terminal,
    prefs: null,
    onRun: (_) async => true,
    onNotice: (_) {},
    onFlash: (_) {},
    onSettle: () {},
  );
  addTearDown(() {
    options.dispose();
    terminal.dispose();
    options.space.dispose();
  });
  return options;
}

void main() {
  test('同時請求合併，失敗後可重試，後續失敗保留成功能力清單', () async {
    var now = DateTime(2026, 11, 20);
    await withClock(Clock(() => now), () async {
      final fake = FakeApi()..hold = Completer<void>();
      fake.answer = (_, _) => const ApiError('测试故障', 503);
      final options = makeOptions(fake);
      final first = options.ensureModels();
      expect(identical(options.ensureModels(), first), isTrue);
      fake.hold!.complete();
      await first;
      expect(options.models, isNull);
      expect(fake.requests, hasLength(1));
      now = now.add(const Duration(seconds: 6));
      fake.answer = (_, _) => catalog;
      await options.ensureModels();
      expect(options.models!.models.last.efforts.last.id, 'ultra');
      final successful = options.models;
      now = now.add(const Duration(minutes: 2));
      fake.answer = (_, _) => const ApiError('测试故障', 503);
      await options.ensureModels();
      expect(identical(options.models, successful), isTrue);
      now = now.add(const Duration(seconds: 6));
      fake.answer = (_, _) => {'models': []};
      await options.ensureModels();
      expect(identical(options.models, successful), isTrue);
    });
  });

  testWidgets('清單較晚回覆且顯示名稱不同時，開著的強度選單仍依紀錄完整 ID 更新至 Ultra', (tester) async {
    await phone(tester);
    final fake = FakeApi()..hold = Completer<void>();
    fake.answer = (_, _) => catalog;
    final options = makeOptions(fake)
      ..observe(CliStatus(model: 'chosen/gpt-6.2', modelName: '不同的显示名称', effort: 'high'));
    await tester.pumpWidget(
      wrap(
        Align(
          alignment: Alignment.bottomCenter,
          child: ListenableBuilder(
            listenable: options,
            builder: (context, _) => options.modelPair(context, (
              mode: null,
              model: '不同的显示名称',
              effort: 'high',
              fast: false,
            ), disabled: false)!,
          ),
        ),
        Brightness.light,
      ),
    );
    final finder = find.byWidgetPredicate((widget) => widget is OptionMenu && widget.label == '思考强度');
    expect(tester.widget<OptionMenu>(finder).options.last.value, 'high');
    await tester.tap(find.bySemanticsLabel('思考强度：High'));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      fake.hold!.complete();
      await options.ensureModels();
    });
    await tester.pumpAndSettle();
    expect(tester.widget<OptionMenu>(finder).options.map((item) => item.value), ['low', 'high', 'ultra']);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('agy 的模型選單照伺服器資訊分成讀取中、讀取失敗（可重試）與舊後端，前兩種不提供 /model', (tester) async {
    await phone(tester);
    final infoReads = <String>[];
    final fake = FakeApi()
      ..answer = (method, path) {
        if (path == '/info') {
          infoReads.add(method);
          return {
            'backendId': 'b1',
            'capabilities': {'reconnectModel': true},
          };
        }
        return const {'models': <Object>[]};
      };
    final options = makeOptions(fake, agent: 'agy');
    final space = options.space;
    Widget pair() => wrap(
      Align(
        alignment: Alignment.bottomCenter,
        child: ListenableBuilder(
          listenable: Listenable.merge([options, space]),
          builder: (context, _) => options.modelPair(context, (
            mode: null,
            model: 'Gemini 4 Neon (High)',
            effort: 'high',
            fast: false,
          ), disabled: false)!,
        ),
      ),
      Brightness.light,
    );
    final finder = find.byWidgetPredicate((widget) => widget is OptionMenu && widget.label == '模型');
    OptionMenu menu() => tester.widget<OptionMenu>(finder);

    // 1. 還沒讀到 /info：寫讀取中，不提供任何入口。
    await tester.pumpWidget(pair());
    expect(menu().note, '正在读取服务器信息…');
    expect(menu().actions, isEmpty);

    // 2. 讀取失敗：寫原因、可以重試，不提供 /model；重試讀到新後端後不再寫這一句。
    space.infoError = '连接失败';
    space.notifyListeners();
    await tester.pump();
    expect(menu().note, contains('无法读取服务器信息：连接失败'));
    expect(menu().actions.map((action) => action.label), ['重试']);
    await tester.runAsync(() async {
      menu().actions.single.run();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
    await tester.pump();
    expect(infoReads, ['GET']);
    expect(space.infoError, isNull);
    expect(space.capabilities['reconnectModel'], isTrue);
    expect(menu().note, isNot(contains('服务器')));

    // 3. 讀到了但不支援（舊的後端）：維持說明與標明會改預設的終端入口。
    space.capabilities = const {};
    space.info = BackendInfo.fromJson(const {'backendId': 'old'});
    space.notifyListeners();
    await tester.pump();
    expect(menu().note, contains('不支持仅为本会话切换模型'));
    expect(menu().actions.single.label, contains('同时更改新会话的默认模型'));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('紀錄裡沒有推理強度時，Codex 仍有「默认」的強度選單，列出每個模型都有的三種；Claude Code 不放', (tester) async {
    await phone(tester);
    final fake = FakeApi()
      ..answer = (_, _) => {
        'models': [
          {'id': 'astra/gpt-6.3-astra', 'name': 'GPT-6.3-Astra'},
        ],
      };
    Widget pair(SessionOptions options) => wrap(
      Align(
        alignment: Alignment.bottomCenter,
        child: ListenableBuilder(
          listenable: options,
          builder: (context, _) => options.modelPair(context, (
            mode: null,
            model: 'GPT-6.3-Astra',
            effort: null,
            fast: false,
          ), disabled: false)!,
        ),
      ),
      Brightness.light,
    );
    final finder = find.byWidgetPredicate((widget) => widget is OptionMenu && widget.label == '思考强度');
    final codex = makeOptions(fake)..observe(CliStatus(model: 'astra/gpt-6.3-astra'));
    await tester.pumpWidget(pair(codex));
    await tester.runAsync(() => codex.ensureModels());
    await tester.pump();
    expect(find.bySemanticsLabel('思考强度：默认'), findsOneWidget);
    expect(tester.widget<OptionMenu>(finder).options.map((item) => item.value), ['low', 'medium', 'high']);

    final claude = makeOptions(fake, agent: 'claude')..observe(CliStatus(model: 'haiku'));
    await tester.pumpWidget(pair(claude));
    expect(finder, findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
