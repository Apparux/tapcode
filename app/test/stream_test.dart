// 會話串流：照後端 server/src/stream.rs 的協定，用一個假的 WebSocket 伺服器驗證登入、回放與新輸出、輸入權、
// 送訊息與按鍵的確認、斷線重連從游標接著要，以及被斷開後不再重連。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show TargetPlatform;
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/pairing.dart' show clientLabelFor, deviceName;
import 'package:tap_code/api/stream.dart';
import 'package:tap_code/platform/platform.dart' show TapSocket;

/// 後端的輸出訊框（0x11、8 位元組的序號、資料）。
Uint8List output(int sequence, String text) {
  final data = utf8.encode(text);
  final frame = Uint8List(9 + data.length);
  frame[0] = 0x11;
  ByteData.sublistView(frame, 1, 9).setUint64(0, sequence);
  frame.setRange(9, frame.length, data);
  return frame;
}

/// 等到條件成立（最多 10 秒）。真的連一次本機的 WebSocket，build-01 同時跑好幾套測試（負載 11 到 15）時 3 秒不夠，
/// 偶爾逾時；條件成立就馬上往下走，平常不會等這麼久。
Future<void> until(bool Function() test) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!test()) {
    if (DateTime.now().isAfter(deadline)) throw TimeoutException('條件一直沒有成立');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  setUpAll(() => HttpOverrides.global = null);
  test('補齊超前而舊核心送出跨界合併框時，從補齊游標只接未顯示的尾段', () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    final afters = <int>[];
    final received = <String>[];
    late WebSocket peer;
    server.listen((request) async {
      final socket = peer = await WebSocketTransformer.upgrade(request);
      socket.listen((data) {
        if (data is! String || jsonDecode(data)['type'] != 'auth') return;
        final after = jsonDecode(data)['after'] as int;
        afters.add(after);
        socket.add(jsonEncode({'type': 'attached', 'latest': after == 0 ? 1 : 4}));
        socket.add(after == 0 ? output(1, 'a') : output(4, 'd'));
        socket.add(jsonEncode({'type': 'size', 'cols': 80, 'rows': 24}));
      });
    });
    final stream = SessionStream(
      address: 'http://127.0.0.1:${server.port}',
      token: 't',
      session: 's1',
      onChanged: () {},
      onOutput: (data, live) => received.add(utf8.decode(data)),
    );
    addTearDown(() async {
      stream.close();
      await server.close(force: true);
    });
    await until(() => received.isNotEmpty);
    stream.adoptFull(3);
    peer.add(output(4, 'bcd'));
    await until(() => received.length > 1);
    expect(received, ['a', 'd']);
    expect(afters, [0, 3]);
  });

  test('頁面自己說是什麼：原生版「Tap-Code 应用」，Flutter 網頁版「Tap-Code 网页应用」（跟「设备与登录」的名稱同一個說法）', () {
    expect(clientLabelFor(web: false), 'Tap-Code 应用');
    expect(clientLabelFor(web: true), 'Tap-Code 网页应用');
    // 測試跑的是原生版：裝置名稱的後半跟串流送的一樣。
    expect(deviceName(phone: true, platform: TargetPlatform.iOS), 'iPhone · ${clientLabelFor(web: false)}');
    expect(deviceName(phone: false, platform: TargetPlatform.macOS), 'Mac · ${clientLabelFor(web: false)}');
    expect(deviceName(phone: true, platform: TargetPlatform.android), 'Android · ${clientLabelFor(web: false)}');
  });

  test('等待區域只經這個會話的串流送：收到 screen 訊息就換成那一份，null 時清掉', () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      socket.listen((data) {
        if (data is! String || (jsonDecode(data) as Map)['type'] != 'auth') return;
        socket.add(
          jsonEncode({
            'type': 'attached',
            'attachmentId': 'a1',
            'latest': 0,
            'session': {'status': 'running'},
          }),
        );
        socket.add(jsonEncode({'type': 'size', 'cols': 120, 'rows': 36}));
        socket.add(jsonEncode({'type': 'status', 'status': 'running'}));
        socket.add(
          jsonEncode({
            'type': 'screen',
            'screen': {
              'fingerprint': 'fp-9',
              'generation': 4,
              'lines': ['Command', 'Run this command?'],
              'cols': 120,
              'keys': ['enter', 'esc'],
              'text': false,
            },
          }),
        );
        Timer(const Duration(milliseconds: 200), () => socket.add(jsonEncode({'type': 'screen', 'screen': null})));
      });
    });
    final stream = SessionStream(
      address: 'http://127.0.0.1:${server.port}',
      token: 'secret',
      session: 's1',
      onChanged: () {},
    );
    addTearDown(() async {
      stream.close();
      await server.close(force: true);
    });
    await until(() => stream.screen != null);
    expect(stream.screen!.fingerprint, 'fp-9');
    expect(stream.screen!.generation, 4);
    expect(stream.screen!.lines, ['Command', 'Run this command?']);
    expect(stream.screen!.keys, ['enter', 'esc']);
    expect(stream.screen!.text, isFalse);
    await until(() => stream.screen == null);
  });

  test('網址與訊框', () {
    expect(streamUrl('http://127.0.0.1:3001', 'a').toString(), 'ws://127.0.0.1:3001/api/v1/sessions/a/stream');
    expect(streamUrl('https://tap.example.com', 'b').toString(), 'wss://tap.example.com/api/v1/sessions/b/stream');
    final frame = decodeOutput(output(258, 'hi'))!;
    expect(frame.sequence, 258);
    // 超過 32 位元的序號（網頁版分兩半讀）。
    expect(decodeOutput(output(5 * 0x100000000 + 7, 'x'))!.sequence, 5 * 0x100000000 + 7);
    expect(utf8.decode(frame.data), 'hi');
    expect(decodeOutput(Uint8List.fromList([0x01, 0, 0])), isNull);
    expect(encodeInput(258, [0x1b]), [1, 0, 0, 1, 2, 0x1b]);
  });

  test('登入、回放與新輸出、取得輸入權、送訊息與按鍵等確認、斷線從游標接著要、被斷開後不再重連', () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    final auths = <Map<String, dynamic>>[];
    final received = <Object>[];
    server.listen((request) async {
      expect(request.uri.path, '/api/v1/sessions/s1/stream');
      final socket = await WebSocketTransformer.upgrade(request);
      final round = auths.length;
      socket.listen((data) async {
        if (data is List<int>) {
          // 按鍵：0x01、4 位元組的編號、資料。
          received.add(data);
          final id = ByteData.sublistView(Uint8List.fromList(data), 1, 5).getUint32(0);
          socket.add(jsonEncode({'type': 'input_ack', 'id': id}));
          return;
        }
        final message = jsonDecode(data as String) as Map<String, dynamic>;
        switch (message['type']) {
          case 'auth':
            auths.add(message);
            if (round == 1) {
              // 第二次連上：這頁在另一台設備上被斷開。
              socket.add(jsonEncode({'type': 'error', 'code': 'kicked', 'message': '这个页面已在另一台设备上断开'}));
              await socket.close();
              return;
            }
            socket.add(
              jsonEncode({
                'type': 'attached',
                'session': {'id': 's1', 'status': 'running'},
                'attachmentId': 'me',
                'latest': 2,
              }),
            );
            socket.add(output(1, 'a'));
            socket.add(output(2, 'b'));
            socket.add(jsonEncode({'type': 'size', 'cols': 120, 'rows': 40}));
            socket.add(jsonEncode({'type': 'control', 'mine': false, 'occupied': false}));
            socket.add(jsonEncode({'type': 'status', 'status': 'running', 'exitCode': null}));
          case 'acquire':
            received.add('acquire');
            socket.add(jsonEncode({'type': 'control', 'mine': true, 'occupied': true}));
            socket.add(
              jsonEncode({
                'type': 'devices',
                'items': [
                  {'id': 'me', 'device': 'd1', 'name': 'iPhone · Tap-Code 应用', 'active': true, 'controlling': true},
                ],
              }),
            );
            socket.add(output(3, 'c'));
          case 'submit':
            received.add(message);
            if (message['text'] == 'fail') {
              socket.add(
                jsonEncode({
                  'type': 'error',
                  'code': 'not_controller',
                  'message': '无法输入：请确认进程仍在运行且当前设备拥有控制权',
                  'id': message['id'],
                }),
              );
            } else if (message['text'] == 'hang') {
              // 不回確認就斷線：送出的那一方要知道狀態不明。
              await socket.close();
            } else if (message['text'] == 'old core') {
              // 舊版執行內核的確認不帶送出記錄 ID。
              socket.add(jsonEncode({'type': 'input_ack', 'id': message['id']}));
            } else {
              socket.add(jsonEncode({'type': 'input_ack', 'id': message['id'], 'origin': 'origin-${message['id']}'}));
            }
        }
      });
    });
    final outputs = <(String, bool)>[];
    final stream = SessionStream(
      address: 'http://127.0.0.1:${server.port}',
      token: 'secret',
      session: 's1',
      onChanged: () {},
      onOutput: (data, live) => outputs.add((utf8.decode(data), live)),
    );
    addTearDown(() async {
      stream.close();
      await server.close(force: true);
    });

    await until(() => stream.mine && stream.devices.isNotEmpty && outputs.length == 3);
    expect(auths.first['token'], 'secret');
    expect(auths.first['after'], 0);
    expect(auths.first['tail'], replayTail.bytes);
    expect(auths.first['tailLines'], replayTail.lines);
    expect(auths.first['client'], 'Tap-Code 应用');
    // 回放的兩段不是新輸出，接上之後來的才是。
    expect(outputs, [('a', false), ('b', false), ('c', true)]);
    expect(stream.link, StreamLink.online);
    expect(stream.selfId, 'me');
    expect(stream.size, (cols: 120, rows: 40));
    expect(stream.processStatus, 'running');
    expect(stream.devices.single.name, 'iPhone · Tap-Code 应用');
    expect(stream.devices.single.controlling, isTrue);
    expect(received.first, 'acquire');

    // 確認帶回送出記錄 ID：對話裡出現這一則時，紀錄項目的 origin.id 相同。
    expect(await stream.submit('修好登录页'), 'origin-1');
    await stream.send(utf8.encode('\x1b'));
    expect(received.whereType<Map<String, dynamic>>().first, {
      'type': 'submit',
      'id': 1,
      'text': '修好登录页',
      'enter': true,
    });
    expect(received.whereType<List<int>>().single, [1, 0, 0, 0, 2, 0x1b]);
    expect(await stream.submit('old core'), isNull);
    await expectLater(
      stream.submit('fail'),
      throwsA(isA<InputError>().having((error) => error.message, 'message', contains('控制权'))),
    );

    // 送出後沒等到確認就斷線：說狀態不明，然後從手上的游標（3）接著要、不再要最近一段。
    await expectLater(
      stream.submit('hang'),
      throwsA(isA<InputError>().having((error) => error.message, 'message', contains('发送状态未知'))),
    );
    await until(() => auths.length == 2);
    expect(auths[1]['after'], 3);
    expect(auths[1].containsKey('tail'), isFalse);

    // 被斷開：不再重連，送出的內容直接失敗。
    await until(() => stream.kicked && stream.link == StreamLink.offline);
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(auths, hasLength(2));
    await expectLater(stream.submit('x'), throwsA(isA<InputError>()));
  });

  test('回放等 PTY 的大小到了才交出去：先通知（大小已經換好、回放還沒交），再照順序交；斷在大小之前時游標退回、重連再要一次；記下缺口', () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    final auths = <Map<String, dynamic>>[];
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      final round = auths.length;
      socket.listen((data) async {
        if (data is! String) return;
        final message = jsonDecode(data) as Map<String, dynamic>;
        if (message['type'] != 'auth') return;
        auths.add(message);
        socket.add(jsonEncode({'type': 'attached', 'session': {}, 'attachmentId': 'me', 'latest': 3}));
        if (round == 0) {
          // 第一次：回放送到一半就斷了（還沒送大小）。
          socket.add(output(1, 'a'));
          socket.add(output(2, 'b'));
          await Future<void>.delayed(const Duration(milliseconds: 50));
          await socket.close();
          return;
        }
        // 第二次：較早的輸出沒有保留，照後端的順序送 gap、回放、大小、輸入權、狀態，再來一框新的。
        socket.add(jsonEncode({'type': 'gap', 'first': 1, 'latest': 3}));
        for (final sequence in [1, 2, 3]) {
          socket.add(output(sequence, 'r$sequence'));
        }
        socket.add(jsonEncode({'type': 'size', 'cols': 144, 'rows': 52}));
        socket.add(jsonEncode({'type': 'control', 'mine': true, 'occupied': true}));
        socket.add(jsonEncode({'type': 'status', 'status': 'running'}));
        socket.add(output(4, 'n4'));
      });
    });
    final events = <String>[];
    late final SessionStream stream;
    ({int cols, int rows})? lastSize;
    stream = SessionStream(
      address: 'http://127.0.0.1:${server.port}',
      token: 'secret',
      session: 's1',
      onChanged: () {
        if (stream.size != lastSize) {
          lastSize = stream.size;
          events.add('size ${stream.size!.cols}×${stream.size!.rows}');
        }
      },
      onOutput: (data, live) => events.add('${utf8.decode(data)}${live ? ' (new)' : ''}'),
      onReplay: () => events.add('replay'),
      tail: () => false,
    );
    addTearDown(() async {
      stream.close();
      await server.close(force: true);
    });
    await until(() => events.contains('n4 (new)'));
    // 第一次斷在大小之前：攢著的不交（不照錯的寬度解析），重連時游標退回去，從頭再要一次。
    expect(auths, hasLength(2));
    expect(auths[1]['after'], 0);
    // 第二次：先通知大小（畫面照它改終端），再交回放，之後新的照常。
    expect(events, ['replay', 'replay', 'size 144×52', 'r1', 'r2', 'r3', 'n4 (new)']);
    expect(stream.gap, greaterThan(0), reason: '記下缺口的那一刻，畫面看終端時提示');
  });

  test('萬一沒送大小：收到輸入權或狀態時照順序交出去', () async {
    for (final next in ['control', 'status']) {
      final server = await HttpServer.bind('127.0.0.1', 0);
      // 測試看過「先攢著」之後才讓假的後端送輸入權或狀態。
      final release = Completer<void>();
      server.listen((request) async {
        final socket = await WebSocketTransformer.upgrade(request);
        socket.listen((data) {
          if (data is! String || (jsonDecode(data) as Map)['type'] != 'auth') return;
          socket
            ..add(jsonEncode({'type': 'attached', 'session': {}, 'attachmentId': 'me', 'latest': 1}))
            ..add(output(1, 'a'));
          release.future.then((_) {
            socket.add(
              jsonEncode(
                next == 'control'
                    ? {'type': 'control', 'mine': true, 'occupied': true}
                    : {'type': 'status', 'status': 'running'},
              ),
            );
          });
        });
      });
      final outputs = <String>[];
      final stream = SessionStream(
        address: 'http://127.0.0.1:${server.port}',
        token: 'secret',
        session: 's1',
        onChanged: () {},
        onOutput: (data, _) => outputs.add(utf8.decode(data)),
      );
      // 收到那一框了（游標往前）：大小還沒到，先攢著。
      await until(() => stream.cursor == 1);
      expect(outputs, isEmpty, reason: '大小還沒到：先攢著（$next）');
      release.complete();
      await until(() => outputs.isNotEmpty);
      expect(outputs, ['a']);
      expect(stream.size, isNull);
      stream.close();
      await server.close(force: true);
    }
  });

  test('建構的當下不通知畫面（畫面在 initState 裡建它，那時還沒拿到這個物件）', () async {
    SessionStream? stream;
    var early = false;
    stream = SessionStream(
      address: 'http://127.0.0.1:1',
      token: 'secret',
      session: 's1',
      onChanged: () => early = early || stream == null,
    );
    expect(early, isFalse);
    await Future<void>.delayed(Duration.zero);
    expect(stream.link, isNot(StreamLink.online));
    stream.close();
    expect(early, isFalse);
  });

  test('第一次打開時別台握著輸入權：確認切換後才接管', () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    final received = <String>[];
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      socket.listen((data) {
        final message = jsonDecode(data as String) as Map<String, dynamic>;
        received.add(message['type'] as String);
        if (message['type'] == 'auth') {
          socket.add(jsonEncode({'type': 'attached', 'session': {}, 'attachmentId': 'me', 'latest': 0}));
          socket.add(jsonEncode({'type': 'control', 'mine': false, 'occupied': true}));
        }
        if (message['type'] == 'takeover') {
          socket.add(jsonEncode({'type': 'control', 'mine': true, 'occupied': true}));
        }
      });
    });
    final stream = SessionStream(
      address: 'http://127.0.0.1:${server.port}',
      token: 'secret',
      session: 's1',
      onChanged: () {},
    );
    addTearDown(() async {
      stream.close();
      await server.close(force: true);
    });
    await until(() => stream.occupied && !stream.mine);
    expect(received, isNot(contains('takeover')));
    stream.takeover();
    await until(() => stream.mine);
    expect(received, ['auth', 'acquire', 'takeover']);
    expect(stream.displaced, isFalse);
  });

  test('只看對話時只拿最近一段；要看終端時從頭接上拿完整的，握著的輸入權直接接管回來、中間不放掉', () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    final auths = <Map<String, dynamic>>[];
    final received = <String>[];
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      final round = auths.length;
      socket.listen((data) {
        final message = jsonDecode(data as String) as Map<String, dynamic>;
        received.add(message['type'] as String);
        switch (message['type']) {
          case 'auth':
            auths.add(message);
            socket.add(
              jsonEncode({
                'type': 'attached',
                'session': {'status': 'running'},
                'attachmentId': 'p$round',
                'latest': 1,
              }),
            );
            socket.add(output(1, round == 0 ? 'tail' : 'full'));
            // 第二次（完整的回放）：後端還記著剛關掉的舊連線握著輸入權。
            socket.add(jsonEncode({'type': 'control', 'mine': false, 'occupied': round > 0}));
            socket.add(jsonEncode({'type': 'status', 'status': 'running'}));
          case 'acquire':
          case 'takeover':
            socket.add(jsonEncode({'type': 'control', 'mine': true, 'occupied': true}));
        }
      });
    });
    var terminal = false;
    final outputs = <String>[];
    final mine = <bool>[];
    var replays = 0;
    late final SessionStream stream;
    stream = SessionStream(
      address: 'http://127.0.0.1:${server.port}',
      token: 'secret',
      session: 's1',
      onChanged: () => mine.add(stream.mine),
      onOutput: (data, _) => outputs.add(utf8.decode(data)),
      onReplay: () => replays++,
      tail: () => !terminal,
    );
    addTearDown(() async {
      stream.close();
      await server.close(force: true);
    });
    // 也等伺服器收到第二次的 acquire（跟下面的 takeover 同一個道理）：不然切到終端時它可能排在新連線的 auth 後面。
    await until(() => stream.mine && received.length == 3);
    expect(auths.single['tail'], replayTail.bytes);
    expect(stream.partial, isTrue);
    expect(outputs, ['tail']);
    // 切到終端：從頭接上、不要最近一段；接上時直接接管（不是要一次），收到 status 才算回放都到了。
    terminal = true;
    mine.clear();
    var loaded = 0;
    stream.loadAll(done: () => loaded++);
    expect(stream.partial, isFalse);
    // 輸入權一直算在這台，mine 不會變：要等接管的回覆到了（reclaiming 清掉）才算接回，這時伺服器已經收到 acquire。
    // 只等 mine 時在機器高負載下可能早一步檢查，須連同預期狀態一併等待。
    await until(() => loaded == 1 && !stream.reclaiming && stream.mine && stream.link == StreamLink.online);
    expect(auths, hasLength(2));
    expect(auths[1]['after'], 0);
    expect(auths[1].containsKey('tail'), isFalse);
    // 第一次：接上時要一次，輸入權空著（control）又要一次（跟網頁端一樣）；第二次接上只申請空位。
    expect(received, ['auth', 'acquire', 'acquire', 'auth', 'acquire']);
    expect(replays, 2);
    expect(outputs, ['tail', 'full']);
    // 接回的這段期間輸入權一直算在這台（終端不變唯讀、鍵盤不收起）。
    expect(mine, everyElement(isTrue));
    expect(stream.reclaiming, isFalse);
  });

  test('壓縮：登入時說解得開，後端之後的訊息放進同一條 deflate 串流（每則 sync flush）；太短的照原樣送，兩種都收', () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    Map<String, dynamic>? auth;
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      // 後端的壓縮串流（server/src/stream.rs 的 pack）：0x5A、種類、解開後的長度（大端 4 位元組）、sync flush 過的資料。
      final deflate = RawZLibFilter.deflateFilter(raw: true);
      List<int> pack(int kind, List<int> payload) {
        deflate.process(payload, 0, payload.length);
        final out = BytesBuilder()
          ..addByte(0x5a)
          ..addByte(kind);
        final length = ByteData(4)..setUint32(0, payload.length);
        out.add(length.buffer.asUint8List());
        for (List<int>? chunk = deflate.processed(flush: true); chunk != null; chunk = deflate.processed(flush: true)) {
          out.add(chunk);
        }
        return out.takeBytes();
      }

      socket.listen((data) {
        final message = jsonDecode(data as String) as Map<String, dynamic>;
        if (message['type'] != 'auth') return;
        auth = message;
        socket
          ..add(
            pack(0, utf8.encode(jsonEncode({'type': 'attached', 'session': {}, 'attachmentId': 'me', 'latest': 2}))),
          )
          ..add(pack(1, output(1, '你好 ' * 40)))
          ..add(output(2, 'raw'))
          ..add(pack(0, utf8.encode(jsonEncode({'type': 'size', 'cols': 62, 'rows': 48}))))
          ..add(jsonEncode({'type': 'control', 'mine': true, 'occupied': true}));
      });
    });
    final outputs = <String>[];
    final stream = SessionStream(
      address: 'http://127.0.0.1:${server.port}',
      token: 'secret',
      session: 's1',
      onChanged: () {},
      onOutput: (data, _) => outputs.add(utf8.decode(data)),
    );
    addTearDown(() async {
      stream.close();
      await server.close(force: true);
    });
    await until(() => stream.mine && stream.size != null);
    expect(auth!['deflate'], isTrue);
    expect(outputs, ['你好 ' * 40, 'raw']);
    expect(stream.size, (cols: 62, rows: 48));
    expect(stream.selfId, 'me');
  });

  test('增量續接遭遇回放缺口（after < first <= latest）時先觸發 onReplay 清空舊終端，避免疊寫重複行', () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    final auths = <Map<String, dynamic>>[];
    var round = 0;
    WebSocket? firstSocket;
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      final current = round++;
      if (current == 0) firstSocket = socket;
      socket.listen((data) {
        final message = jsonDecode(data as String) as Map<String, dynamic>;
        if (message['type'] != 'auth') return;
        auths.add(message);
        if (current == 0) {
          socket
            ..add(jsonEncode({'type': 'attached', 'session': {}, 'attachmentId': 'a1', 'latest': 2}))
            ..add(output(1, 'old-1\r\n'))
            ..add(output(2, 'old-2\r\n'))
            ..add(jsonEncode({'type': 'size', 'cols': 80, 'rows': 24}))
            ..add(jsonEncode({'type': 'control', 'mine': true, 'occupied': true}))
            ..add(jsonEncode({'type': 'status', 'status': 'running'}));
        } else {
          // 模擬環形回放已滾掉舊分段（after=2 < first=100 <= latest=101），後端回傳 gap + 全量剩餘回放。
          socket
            ..add(jsonEncode({'type': 'attached', 'session': {}, 'attachmentId': 'a2', 'latest': 101}))
            ..add(jsonEncode({'type': 'gap', 'first': 100, 'latest': 101, 'message': 'gap'}))
            ..add(jsonEncode({'type': 'resize', 'after': 99, 'cols': 80, 'rows': 24}))
            ..add(output(100, 'fresh-100\r\n'))
            ..add(output(101, 'fresh-101\r\n'))
            ..add(jsonEncode({'type': 'size', 'cols': 80, 'rows': 24}))
            ..add(jsonEncode({'type': 'control', 'mine': true, 'occupied': true}))
            ..add(jsonEncode({'type': 'status', 'status': 'running'}));
        }
      });
    });

    final events = <String>[];
    final stream = SessionStream(
      address: 'http://127.0.0.1:${server.port}',
      token: 'secret',
      session: 's1',
      onChanged: () {},
      onReplay: () => events.add('RESET'),
      onOutput: (data, _) => events.add(utf8.decode(data)),
      onResize: (cols, rows) => events.add('RESIZE:${cols}x$rows'),
      tail: () => false,
    );
    addTearDown(() async {
      stream.close();
      await server.close(force: true);
    });

    await until(() => stream.cursor == 2 && events.length == 3);
    expect(events, ['RESET', 'old-1\r\n', 'old-2\r\n']);

    // 觸發後端 resync_required 強制斷線重連。
    firstSocket!.add(jsonEncode({'type': 'resync_required'}));
    await firstSocket!.close();

    await until(() => stream.cursor == 101 && events.contains('fresh-101\r\n'));
    expect(auths, hasLength(2));
    expect(auths[1]['after'], 2);
    // 第二次增量續接收到 gap 時必須先 RESET，再照順序套用起始尺寸與新回放，不能不清空直接疊寫。
    expect(events, ['RESET', 'old-1\r\n', 'old-2\r\n', 'RESET', 'RESIZE:80x24', 'fresh-100\r\n', 'fresh-101\r\n']);
    expect(stream.partial, isFalse);
  });

  test('從頭連線（after == 0）遭遇較早輸出已丟棄的 gap 時不重複清空終端', () async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      socket.listen((data) {
        final message = jsonDecode(data as String) as Map<String, dynamic>;
        if (message['type'] != 'auth') return;
        socket
          ..add(jsonEncode({'type': 'attached', 'session': {}, 'attachmentId': 'a1', 'latest': 50}))
          ..add(jsonEncode({'type': 'gap', 'first': 40, 'latest': 50, 'message': 'gap'}))
          ..add(output(40, 'kept\r\n'))
          ..add(jsonEncode({'type': 'size', 'cols': 80, 'rows': 24}))
          ..add(jsonEncode({'type': 'status', 'status': 'running'}));
      });
    });

    var resets = 0;
    final outputs = <String>[];
    final stream = SessionStream(
      address: 'http://127.0.0.1:${server.port}',
      token: 'secret',
      session: 's1',
      onChanged: () {},
      onReplay: () => resets++,
      onOutput: (data, _) => outputs.add(utf8.decode(data)),
      tail: () => false,
    );
    addTearDown(() async {
      stream.close();
      await server.close(force: true);
    });

    await until(() => outputs.isNotEmpty);
    expect(resets, 1);
    expect(outputs, ['kept\r\n']);
    expect(stream.gap, greaterThan(0));
  });

  testWidgets('新連線回放較久時，不會套用上一條連線留下的輸入權舊狀態', (tester) async {
    final sockets = <_ManualSocket>[];
    addTearDown(() => SessionStream.debugConnect = null);
    SessionStream.debugConnect = (url, timeout) async {
      final s = _ManualSocket();
      sockets.add(s);
      return s;
    };

    final stream = SessionStream(address: 'http://127.0.0.1:9', token: 'secret', session: 's1', onChanged: () {});
    addTearDown(stream.close);

    await tester.pump();
    expect(sockets, hasLength(1));
    sockets[0]
      ..emit({
        'type': 'attached',
        'attachmentId': 'a1',
        'latest': 0,
        'session': {'status': 'running'},
      })
      ..emit({'type': 'size', 'cols': 80, 'rows': 24})
      ..emit({'type': 'control', 'mine': true, 'occupied': true})
      ..emit({'type': 'status', 'status': 'running'});
    await tester.pump();
    expect(stream.mine, isTrue);

    // 斷線重連：第二條連線回放很大，超過 3 秒仍未收到新的 control 訊息。
    await sockets[0].closeFromServer();
    await tester.pump(const Duration(seconds: 2));
    expect(sockets, hasLength(2));
    sockets[1]
      ..emit({
        'type': 'attached',
        'attachmentId': 'a2',
        'latest': 500,
        'session': {'status': 'running'},
      })
      ..emit({'type': 'size', 'cols': 80, 'rows': 24});
    await tester.pump(const Duration(milliseconds: 3500));

    expect(stream.mine, isFalse, reason: '尚未收到新連線的 control 前，不得沿用上一條連線的 mine=true');
  });

  testWidgets('前景可見會話無聲中斷後在時限內自動重連並取回輸入權；不可見會話不增加往返', (tester) async {
    final sockets = <_ManualSocket>[];
    addTearDown(() => SessionStream.debugConnect = null);
    SessionStream.debugConnect = (url, timeout) async {
      final s = _ManualSocket();
      sockets.add(s);
      s.onClientJson = (msg) {
        final idx = sockets.indexOf(s);
        if (msg['type'] == 'auth') {
          scheduleMicrotask(() {
            s
              ..emit({
                'type': 'attached',
                'attachmentId': 'att-$idx',
                'latest': 0,
                'session': {'status': 'running'},
              })
              ..emit({'type': 'size', 'cols': 80, 'rows': 24})
              ..emit({'type': 'control', 'mine': msg['acquire'] == true, 'occupied': msg['acquire'] == true})
              ..emit({'type': 'status', 'status': 'running'});
          });
        } else if (msg['type'] == 'ping' && !s.silentDrop) {
          scheduleMicrotask(() => s.emit({'type': 'pong'}));
        }
      };
      return s;
    };

    final stream = SessionStream(address: 'http://127.0.0.1:9', token: 'secret', session: 's1', onChanged: () {});
    addTearDown(stream.close);

    await tester.pump();
    await tester.pump();
    expect(sockets, hasLength(1));
    expect(stream.mine, isTrue);

    // 1. 看不到的會話（presence=false）：過 60 秒也不送 ping。
    stream.presence(false);
    await tester.pump(const Duration(seconds: 60));
    expect(sockets[0].pings, 0, reason: '看不到的會話不應定時送 ping 增加往返');

    // 2. 前景可見會話（presence=true）：第一條連線無聲中斷（不回 pong、也不觸發 onDone），應在心跳加逾時內自動重連並取回輸入權。
    stream.presence(true);
    sockets[0].silentDrop = true;
    await tester.pump(const Duration(seconds: 30));
    await tester.pump(const Duration(seconds: 5));

    expect(sockets.length, greaterThanOrEqualTo(2), reason: '無聲中斷後前景心跳逾時應主動重連');
    expect(stream.link, StreamLink.online);
    expect(stream.mine, isTrue, reason: '重連後應以同一頁識別與 acquire 自動取回輸入權');
  });
}

class _ManualSocket implements TapSocket {
  final _incoming = StreamController<Object>.broadcast();
  var _closed = false;
  var silentDrop = false;
  var pings = 0;
  void Function(Map<String, dynamic> msg)? onClientJson;

  @override
  Stream<Object> get messages => _incoming.stream;

  void emit(Map<String, Object?> json) {
    if (!_closed && !_incoming.isClosed) _incoming.add(jsonEncode(json));
  }

  @override
  void add(Object data) {
    if (_closed) return;
    if (data is String) {
      final map = jsonDecode(data) as Map<String, dynamic>;
      if (map['type'] == 'ping') pings++;
      onClientJson?.call(map);
    }
  }

  Future<void> closeFromServer() async {
    _closed = true;
    await _incoming.close();
  }

  @override
  Future<void> close() async {
    _closed = true;
    await _incoming.close();
  }
}
