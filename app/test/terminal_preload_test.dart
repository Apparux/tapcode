// 在背景補齊終端（state/terminal_preload.dart）：影子終端（state/session_terminal.dart 的 beginShadow）、排程與換上、
// 補不成時加倍間隔再補與有人在等時從頭重新接上（網頁端 web/src/terminalPreload.test.ts 的案例，預期值不改），以及另開
// 一條只收不送的連線拿完整的回放（api/stream.dart 的 fetchFull），照後端 server/src/stream.rs 的協定用一個假的 WebSocket
// 伺服器驗。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/stream.dart';
import 'package:tap_code/state/session_terminal.dart';
import 'package:tap_code/state/terminal_preload.dart';

import 'stream_test.dart' show output, until;

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

String _screen(SessionTerminal terminal) => terminal.screen().join('\n');

/// 等影子終端排著的都解析完（真的計時器：一段一段讓出時間）。
Future<void> _settle(SessionTerminal terminal) async {
  if (terminal.shadowSettled) return;
  final done = Completer<void>();
  terminal.onShadowSettled = done.complete;
  await done.future.timeout(const Duration(seconds: 10));
}

/// 假的那一條連線：記下有沒有收掉，回呼由測試叫。
class _FakeReplay implements FullReplay {
  _FakeReplay(this.onSize, this.onFrame, this.onGap, this.onReplayed, this.onFailed);

  final void Function(int cols, int rows) onSize;
  final void Function(int sequence, Uint8List data) onFrame;
  final void Function() onGap;
  final void Function() onReplayed;
  final void Function() onFailed;
  var closed = false;

  @override
  void close() => closed = true;
}

void main() {
  setUpAll(() => HttpOverrides.global = null);
  group('影子終端', () {
    // 用真的計時器（testWidgets 的假時間會在一次 pump 裡把零延遲的計時器都跑完，看不出有沒有分段讓出時間）。
    test('寫進去不動看得到的畫面；分好幾段解析、段與段之間讓出時間；解析完才能換上，換上只通知一次；新來的輸出照常寫原本那一份', () async {
      final terminal = SessionTerminal(cols: 40, rows: 5);
      terminal.write(_bytes('tail\r\n'));
      var notified = 0;
      terminal.addListener(() => notified++);
      terminal.beginShadow();
      expect(terminal.shadowing, isTrue);
      // 300 KB：一段解析 64 KB，要好幾段。
      terminal.writeShadow(_bytes('${'x' * 38}\r\n' * 7700));
      terminal.writeShadow(_bytes('full\r\n'));
      expect(terminal.shadowSettled, isFalse, reason: '不在寫的當下解析');
      expect(_screen(terminal), contains('tail'), reason: '看得到的照舊是原本那一份');
      // 新來的輸出照常寫原本那一份（讀選單的看得到）。
      terminal.write(_bytes('live\r\n'), live: true);
      expect(_screen(terminal), contains('live'));
      // 等一次零延遲的計時器：只解析了一段（64 KB），還沒完。
      await Future<void>.delayed(Duration.zero);
      expect(terminal.shadowSettled, isFalse, reason: '一段解析不完，讓出時間給畫面');
      await _settle(terminal);
      expect(terminal.shadowSettled, isTrue);
      notified = 0;
      terminal.commitShadow();
      expect(notified, 1);
      expect(terminal.shadowing, isFalse);
      expect(_screen(terminal), contains('full'));
      expect(_screen(terminal), isNot(contains('tail')));
      // 換上之後照常寫。
      terminal.write(_bytes('after\r\n'), live: true);
      expect(_screen(terminal), contains('after'));
    });

    test('影子終端照那一條收到的 PTY 大小解析：改大小排在先寫進去的輸出後面（前面的照原本的寬度、後面的照新的）', () async {
      final terminal = SessionTerminal(cols: 40, rows: 5);
      terminal.beginShadow();
      // 補齊那一條收到 PTY 的大小（還沒寫輸出）：馬上改。
      terminal.resizeShadow(10, 5);
      // 「移到第 20 欄」照解析當下的寬度停在最後一欄：10 欄時 y 在第 10 格，20 欄時在第 20 格。
      terminal.writeShadow(_bytes('x\x1b[20Gy\r\n'));
      // 輸出還排著：大小排在它後面，前面那一段照 10 欄解析，後面的照 20 欄。
      terminal.resizeShadow(20, 5);
      terminal.writeShadow(_bytes('p\x1b[20Gq\r\n'));
      expect((terminal.cols, terminal.rows), (40, 5), reason: '看得到的這一份不動');
      await _settle(terminal);
      terminal.commitShadow();
      expect((terminal.cols, terminal.rows), (20, 5), reason: '照那一條收到的大小');
      expect(terminal.screen().take(2).toList(), ['x${' ' * 8}y', 'p${' ' * 18}q']);
    });

    test('補的期間這一份收到新的 PTY 大小：影子終端不跟著改（另一條的輸出對不上），換上時照這一份的', () async {
      final terminal = SessionTerminal(cols: 40, rows: 5);
      terminal.beginShadow();
      terminal.resizeShadow(40, 5);
      terminal.resize(60, 8);
      terminal.writeShadow(_bytes('shadow\r\n'));
      await _settle(terminal);
      terminal.commitShadow();
      expect(terminal.terminal.viewWidth, 60);
      expect(terminal.terminal.viewHeight, 8);
      expect((terminal.cols, terminal.rows), (60, 8));
      // 這一份還沒收到大小（預設的 120×40）、那一條收到了：換上時照那一條的。
      final fresh = SessionTerminal();
      fresh.beginShadow();
      fresh.resizeShadow(144, 52);
      fresh.writeShadow(_bytes('wide\r\n'));
      await _settle(fresh);
      fresh.commitShadow();
      expect((fresh.cols, fresh.rows), (144, 52));
      expect(fresh.terminal.viewWidth, 144);
    });

    test('取消之後寫不進去、改大小與換上沒有作用', () async {
      final terminal = SessionTerminal(cols: 40, rows: 5);
      terminal.beginShadow();
      terminal.cancelShadow();
      terminal.writeShadow(_bytes('lost\r\n'));
      terminal.resizeShadow(80, 10);
      terminal.commitShadow();
      expect(_screen(terminal), isNot(contains('lost')));
      expect((terminal.cols, terminal.rows), (40, 5));
    });
  });

  // testWidgets 的 pump() 不帶時間時不推時間：零延遲的計時器（影子終端一段一段解析）要 pump(Duration.zero) 才會跑。
  group('排程與換上', () {
    late SessionTerminal terminal;
    late List<_FakeReplay> replays;
    late int cursor;
    late List<int> adopted;
    late int committed;
    late List<bool> gaps;
    late List<String> fallbacks;
    late TerminalPreload preload;

    /// [fallback]：補不成又有人在等時照以前的做法從頭重新接上（記下、馬上當成回放到齊）。
    TerminalPreload make({bool fallback = false}) => TerminalPreload(
      terminal: terminal,
      fetch: ({required onSize, required onFrame, required onGap, required onReplayed, required onFailed}) {
        final replay = _FakeReplay(onSize, onFrame, onGap, onReplayed, onFailed);
        replays.add(replay);
        return replay;
      },
      cursor: () => cursor,
      adopt: adopted.add,
      fallback: fallback
          ? (done) {
              fallbacks.add('fallback');
              done();
            }
          : null,
      onCommitted: (gap) {
        committed++;
        gaps.add(gap);
      },
    );

    setUp(() {
      terminal = SessionTerminal(cols: 40, rows: 5)..write(_bytes('tail\r\n'));
      replays = [];
      cursor = 3;
      adopted = [];
      committed = 0;
      gaps = [];
      fallbacks = [];
      preload = make();
    });

    testWidgets('停在這個會話 1.5 秒才開始補；快速滑過的不補', (tester) async {
      preload.schedule(wanted: true, visible: true);
      await tester.pump(preloadDelay - const Duration(milliseconds: 1));
      expect(replays, isEmpty);
      // 還沒到就換到別的會話：不補。
      preload.schedule(wanted: false, visible: false);
      await tester.pump(preloadDelay * 3);
      expect(replays, isEmpty);
      preload.schedule(wanted: true, visible: true);
      // 畫面重畫又檢查一次：照第一次排的時間，不重新計時。
      await tester.pump(preloadDelay ~/ 2);
      preload.schedule(wanted: true, visible: true);
      await tester.pump(preloadDelay ~/ 2);
      expect(replays, hasLength(1));
      expect(preload.busy, isTrue);
    });

    testWidgets('回放到齊、追上這一條收到的輸出、解析完才換上；換上後這一條從補齊的序號接著寫，收掉那一條', (tester) async {
      preload.start();
      final replay = replays.single;
      replay.onFrame(1, _bytes('one\r\n'));
      replay.onFrame(2, _bytes('two\r\n'));
      replay.onReplayed();
      // 這一條已經收到 3：還沒追上，不換。
      await tester.pump(Duration.zero);
      expect(committed, 0);
      expect(_screen(terminal), contains('tail'));
      replay.onFrame(3, _bytes('three\r\n'));
      await tester.pump(Duration.zero);
      await tester.pump(Duration.zero);
      expect(committed, 1);
      expect(adopted, [3]);
      expect(replay.closed, isTrue);
      expect(preload.busy, isFalse);
      expect(_screen(terminal), allOf(contains('one'), contains('three')));
      expect(_screen(terminal), isNot(contains('tail')));
    });

    testWidgets('切到終端時還沒補完：照舊畫著最近那一段，補齊了才呼叫等著的；補不成取消影子終端，下次再補', (tester) async {
      var opened = 0;
      preload.schedule(wanted: true, visible: true);
      await tester.pump(const Duration(milliseconds: 1500));
      preload.start(() => opened++);
      expect(replays, hasLength(1), reason: '已經在補：等它，不另開');
      replays.single.onFailed();
      expect(terminal.shadowing, isFalse);
      expect(opened, 0);
      expect(preload.busy, isFalse);
      expect(_screen(terminal), contains('tail'));
      // 下次再補：這次補成。
      preload.start(() => opened++);
      final replay = replays.last;
      cursor = 1;
      replay.onFrame(1, _bytes('full\r\n'));
      replay.onReplayed();
      await tester.pump(Duration.zero);
      await tester.pump(Duration.zero);
      expect(opened, 1);
      expect(_screen(terminal), contains('full'));
    });

    testWidgets('等解析時會話那一條又收到新的輸出：等這一條也收到再換', (tester) async {
      cursor = 2;
      preload.start();
      final replay = replays.single;
      replay.onFrame(1, _bytes('a\r\n'));
      replay.onFrame(2, _bytes('b\r\n'));
      replay.onReplayed();
      cursor = 3;
      await tester.pump(Duration.zero);
      await tester.pump(Duration.zero);
      expect(committed, 0);
      replay.onFrame(3, _bytes('c\r\n'));
      await tester.pump(Duration.zero);
      await tester.pump(Duration.zero);
      expect(committed, 1);
      expect(adopted, [3]);
    });

    testWidgets('重複、倒退的序號不寫兩次', (tester) async {
      cursor = 2;
      preload.start();
      final replay = replays.single;
      replay.onFrame(2, _bytes('b'));
      replay.onFrame(2, _bytes('b'));
      replay.onFrame(1, _bytes('a'));
      replay.onReplayed();
      await tester.pump(Duration.zero);
      await tester.pump(Duration.zero);
      expect(committed, 1);
      expect(_screen(terminal).trim(), 'b');
    });

    testWidgets('補不成：丟掉影子終端，照舊畫著最近那一段，隔一陣子再補（連著補不成隔得更久，補成了歸零）', (tester) async {
      preload.schedule(wanted: true, visible: true);
      await tester.pump(preloadDelay);
      replays[0].onFrame(1, _bytes('a\r\n'));
      replays[0].onFailed();
      expect(terminal.shadowing, isFalse);
      expect(preload.busy, isFalse);
      expect(_screen(terminal), contains('tail'));
      // 畫面每畫一次都檢查一次：照補不成之後排的時間，不重新計時，也不照 1.5 秒再補。
      preload.schedule(wanted: true, visible: true);
      await tester.pump(retryDelay(1) - const Duration(milliseconds: 1));
      preload.schedule(wanted: true, visible: true);
      expect(replays, hasLength(1));
      await tester.pump(const Duration(milliseconds: 1));
      expect(replays, hasLength(2));
      // 連著補不成：隔得更久。
      replays[1].onFailed();
      await tester.pump(retryDelay(1));
      expect(replays, hasLength(2));
      await tester.pump(retryDelay(2) - retryDelay(1));
      expect(replays, hasLength(3));
      // 補成了：之後再補照 1.5 秒。
      cursor = 1;
      replays[2].onFrame(1, _bytes('full\r\n'));
      replays[2].onReplayed();
      await tester.pump(Duration.zero);
      await tester.pump(Duration.zero);
      expect(committed, 1);
      preload.schedule(wanted: true, visible: true);
      await tester.pump(preloadDelay);
      expect(replays, hasLength(4));
      preload.cancel();
    });

    testWidgets('補不成又有人在等（切到終端、複製輸出）：照以前的做法從頭重新接上', (tester) async {
      preload = make(fallback: true);
      var opened = 0;
      preload.start(() => opened++);
      replays[0].onFailed();
      expect(fallbacks, ['fallback']);
      expect(opened, 1);
      expect(terminal.shadowing, isFalse);
      await tester.pump(const Duration(minutes: 1));
      expect(replays, hasLength(1));
    });

    testWidgets('不看這個會話了就取消：連線收掉、影子終端丟掉，之後送來的不理', (tester) async {
      preload.start();
      preload.schedule(wanted: false, visible: false);
      expect(replays[0].closed, isTrue);
      expect(terminal.shadowing, isFalse);
      replays[0].onSize(80, 24);
      replays[0].onFrame(1, _bytes('a'));
      replays[0].onGap();
      replays[0].onReplayed();
      replays[0].onFailed();
      await tester.pump(Duration.zero);
      expect(committed, 0);
      expect(_screen(terminal), contains('tail'));
      expect((terminal.cols, terminal.rows), (40, 5));
      await tester.pump(const Duration(minutes: 1));
      expect(replays, hasLength(1));
    });

    testWidgets('有人在等時，換到別的會話也照補', (tester) async {
      var opened = 0;
      cursor = 0;
      preload.start(() => opened++);
      preload.schedule(wanted: false, visible: false);
      expect(replays[0].closed, isFalse);
      replays[0].onReplayed();
      await tester.pump(Duration.zero);
      expect(opened, 1);
    });

    testWidgets('已經在補：再要一次就一起等，換上後都呼叫；同一個等著的只記一次', (tester) async {
      var first = 0;
      var second = 0;
      void shown() => first++;
      cursor = 0;
      preload.start(shown);
      preload.start(shown);
      preload.start(() => second++);
      expect(replays, hasLength(1));
      replays[0].onReplayed();
      await tester.pump(Duration.zero);
      expect(first, 1);
      expect(second, 1);
    });

    testWidgets('那一條收到的 PTY 大小照順序交給影子終端；前面的輸出沒有保留時，換上時告訴畫面', (tester) async {
      cursor = 1;
      preload.start();
      final replay = replays.single;
      replay.onGap();
      replay.onSize(144, 52);
      replay.onFrame(1, _bytes('wide\r\n'));
      replay.onReplayed();
      await tester.pump(Duration.zero);
      await tester.pump(Duration.zero);
      expect(committed, 1);
      expect(gaps, [true]);
      expect((terminal.cols, terminal.rows), (144, 52));
      // 下一次沒有缺口。
      cursor = 2;
      preload.start();
      replays.last.onFrame(2, _bytes('next\r\n'));
      replays.last.onReplayed();
      await tester.pump(Duration.zero);
      await tester.pump(Duration.zero);
      expect(gaps, [true, false]);
    });
  });

  test('隔多久再補：從 3 秒起每次加倍，最多一分鐘', () {
    expect(retryDelay(1), const Duration(milliseconds: 3000));
    expect(retryDelay(2), const Duration(milliseconds: 6000));
    expect(retryDelay(20), const Duration(milliseconds: 60000));
    // 次數再多也不會溢位（整數的 2 的 64 次方會變成 0）。
    expect(retryDelay(100), const Duration(milliseconds: 60000));
  });

  test('另開一條只收不送的連線拿完整的回放：不帶 tail、不要輸入權；這一條照舊；「设备」略過那一條；換上後從補齊的序號接著寫', () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    final auths = <Map<String, dynamic>>[];
    final fetchSent = <String>[];
    final sockets = <WebSocket>[];
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      final round = sockets.length;
      sockets.add(socket);
      socket.listen((data) {
        if (data is! String) return;
        final message = jsonDecode(data) as Map<String, dynamic>;
        if (round == 1) fetchSent.add(message['type'] as String);
        switch (message['type']) {
          case 'auth':
            auths.add(message);
            final fetch = round == 1;
            socket.add(
              jsonEncode({
                'type': 'attached',
                'session': {'id': 's1', 'status': 'running'},
                'attachmentId': fetch ? 'fetch' : 'me',
                'latest': 3,
              }),
            );
            // 背景那一條：較早的輸出沒有保留（後端只留最近的），接上時先送 gap。
            if (fetch) socket.add(jsonEncode({'type': 'gap', 'first': 1, 'latest': 3}));
            // 這一條只拿了最近一段（3），背景那一條從頭拿（1、2、3）。
            for (final sequence in fetch ? [1, 2, 3] : [3]) {
              socket.add(output(sequence, 'f$sequence '));
            }
            socket.add(jsonEncode({'type': 'size', 'cols': 120, 'rows': 40}));
            socket.add(jsonEncode({'type': 'control', 'mine': !fetch, 'occupied': true}));
            socket.add(jsonEncode({'type': 'status', 'status': 'running'}));
          case 'acquire':
            socket.add(jsonEncode({'type': 'control', 'mine': true, 'occupied': true}));
        }
      });
    });
    final received = <String>[];
    final stream = SessionStream(
      address: 'http://127.0.0.1:${server.port}',
      token: 't',
      identity: (ownerKey: 'fixture-owner', page: 'fixture-page'),
      session: 's1',
      onChanged: () {},
      onOutput: (data, live) => received.add(utf8.decode(data)),
    );
    await until(() => stream.link == StreamLink.online && stream.mine && stream.cursor == 3);
    expect(stream.partial, isTrue);
    expect(auths.single['tail'], isNotNull);
    final frames = <int>[];
    final events = <String>[];
    var replayed = false;
    final replay = stream.fetchFull(
      onSize: (cols, rows) => events.add('size $cols×$rows'),
      onFrame: (sequence, data) {
        frames.add(sequence);
        events.add('$sequence');
      },
      onGap: () => events.add('gap'),
      onReplayed: () => replayed = true,
      onFailed: () => fail('不應失敗'),
    );
    await until(() => replayed);
    expect(frames, [1, 2, 3]);
    // 回放等那一條收到的 PTY 大小到了才交出去（後端先送回放、再送大小）：先交大小，影子終端照它解析。
    expect(events, ['gap', 'size 120×40', '1', '2', '3']);
    expect(stream.gap, 0, reason: '這一條沒有缺口');
    expect(auths, hasLength(2));
    expect(auths.first['ownerKey'], 'fixture-owner');
    expect(auths.first['page'], 'fixture-page');
    expect(auths.last.containsKey('ownerKey'), isFalse);
    expect(auths.last.containsKey('page'), isFalse);
    expect(auths.last['after'], 0);
    expect(auths.last.containsKey('tail'), isFalse, reason: '從頭要完整的');
    expect(fetchSent, ['auth'], reason: '只收不送：不要輸入權、不回報畫面大小與在不在眼前');
    expect(stream.link, StreamLink.online, reason: '這一條照舊在線');
    expect(stream.mine, isTrue, reason: '輸入權照舊');
    // 「设备」略過背景那一條。
    sockets.first.add(
      jsonEncode({
        'type': 'devices',
        'items': [
          {'id': 'me', 'device': 'd', 'name': '这台'},
          {'id': 'fetch', 'device': 'd', 'name': '这台'},
        ],
      }),
    );
    await until(() => stream.devices.isNotEmpty);
    expect([for (final device in stream.devices) device.id], ['me']);
    // 新來的輸出兩條都收到；換上補齊的（到 4）之後，這一條不再寫 4，接著寫 5。
    for (final socket in sockets) {
      socket.add(output(4, 'f4 '));
    }
    await until(() => frames.contains(4) && stream.cursor == 4);
    stream.adoptFull(4);
    replay.close();
    expect(stream.partial, isFalse);
    received.clear();
    sockets.first.add(output(4, 'f4 '));
    sockets.first.add(output(5, 'f5 '));
    await until(() => received.isNotEmpty);
    expect(received, ['f5 ']);
    await until(() => sockets[1].closeCode != null);
    stream.close();
    await server.close(force: true);
  });
}
