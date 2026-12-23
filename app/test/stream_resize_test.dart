// 回放裡記著的改大小（server/src/replay.rs 的 Resize、stream.rs 的 resize 訊息）：照後端的順序送 attached、回放開頭的大小、
// 輸出與夾在中間的改大小、size、control、status，會話的串流（api/stream.dart 的 SessionStream）與在背景補齊的那一條
// （ReplayFetch，寫進影子終端）照順序改終端的大小再解析，最後的畫面跟照同樣順序餵給 xterm.js 的一樣（參考答案是
// tool/spec/reflow-cases.mjs 的 shell-resized-in-order：bash 照當時的寬度重畫提示符，寬窄來回幾次）。照以前只照 PTY 現在的
// 大小解析的不一樣（多清掉或多留下提示符的一兩行）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/stream.dart';
import 'package:tap_code/state/session_terminal.dart';

import 'stream_test.dart' show output, until;
import 'terminal_reflow_test.dart' show snapshot;

/// 參考答案裡的情境：起始的大小、照順序的步驟（寫入或改大小）、最後的畫面。
({int cols, int rows, List<Map<String, dynamic>> steps, Map<String, dynamic> last}) _case(String name) {
  final cases = (jsonDecode(File('test/fixtures/reflow_cases.json').readAsStringSync()) as List<dynamic>)
      .cast<Map<String, dynamic>>();
  final item = cases.firstWhere((item) => item['name'] == name);
  return (
    cols: item['cols'] as int,
    rows: item['rows'] as int,
    steps: (item['steps'] as List<dynamic>).cast<Map<String, dynamic>>(),
    last: ((item['dumps'] as List<dynamic>).last as Map).cast<String, dynamic>(),
  );
}

/// 後端照這個情境送的（stream.rs 的 handle）：attached、回放開頭的大小（第 0 框之後）、每一段輸出一框、改大小記在當時最後
/// 一框之後（跟上一次一樣大的不記）、最後的 size、control、status。`sizes` 為假時像舊版的後端，不送 resize。
List<Object> _messages(String name, {bool sizes = true}) {
  final scene = _case(name);
  var sequence = 0;
  var current = (scene.cols, scene.rows);
  final replay = <Object>[
    if (sizes) jsonEncode({'type': 'resize', 'after': 0, 'cols': scene.cols, 'rows': scene.rows}),
  ];
  for (final step in scene.steps) {
    final write = step['write'] as String?;
    if (write != null) {
      replay.add(output(++sequence, write));
      continue;
    }
    final size = (step['resize'] as List<dynamic>).cast<int>();
    if ((size[0], size[1]) == current) continue;
    current = (size[0], size[1]);
    if (sizes) replay.add(jsonEncode({'type': 'resize', 'after': sequence, 'cols': size[0], 'rows': size[1]}));
  }
  return [
    jsonEncode({'type': 'attached', 'session': {}, 'attachmentId': 'me', 'latest': sequence}),
    ...replay,
    jsonEncode({'type': 'size', 'cols': current.$1, 'rows': current.$2}),
    jsonEncode({'type': 'control', 'mine': false, 'occupied': true}),
    jsonEncode({'type': 'status', 'status': 'running'}),
  ];
}

/// 假的後端：每一條連線登入後照順序送 `messages`。
Future<HttpServer> _serve(List<Object> messages) async {
  final server = await HttpServer.bind('127.0.0.1', 0);
  server.listen((request) async {
    final socket = await WebSocketTransformer.upgrade(request);
    socket.listen((data) {
      if (data is! String || (jsonDecode(data) as Map)['type'] != 'auth') return;
      messages.forEach(socket.add);
    });
  });
  return server;
}

/// 會話畫面那樣接：輸出寫進終端，回放裡記著的改大小照順序改（`ordered` 為假時像以前，不接），通知時照 PTY 的大小。
Future<SessionTerminal> _watch(HttpServer server, {required bool ordered}) async {
  final terminal = SessionTerminal();
  late final SessionStream stream;
  stream = SessionStream(
    address: 'http://127.0.0.1:${server.port}',
    token: 'secret',
    session: 's1',
    onChanged: () {
      if (stream.size case final size?) terminal.resize(size.cols, size.rows);
    },
    onOutput: (data, live) => terminal.write(data, live: live),
    onResize: ordered ? terminal.resize : null,
    tail: () => false,
  );
  addTearDown(stream.close);
  await until(() => stream.processStatus == 'running');
  return terminal;
}

void main() {
  setUpAll(() => HttpOverrides.global = null);
  const name = 'shell-resized-in-order';

  test('會話的串流照順序改大小再解析：最後的畫面跟照同樣順序餵給 xterm.js 的一樣；照以前只照現在的大小解析的不一樣', () async {
    final want = _case(name).last;
    final server = await _serve(_messages(name));
    addTearDown(() => server.close(force: true));
    final ordered = snapshot(await _watch(server, ordered: true));
    expect(ordered.lines, (want['lines'] as List<dynamic>).cast<String>());
    expect(ordered.cursor, (want['cursor'] as List<dynamic>).cast<int>());
    // 沒接 onResize（以前的做法）：回放整段照 PTY 現在的大小解析，提示符多清或多留。
    final old = snapshot(await _watch(server, ordered: false));
    expect(old.lines, isNot((want['lines'] as List<dynamic>).cast<String>()));
  });

  test('舊版的後端不送 resize：照以前，回放照 PTY 現在的大小解析（接了 onResize 也一樣）', () async {
    final server = await _serve(_messages(name, sizes: false));
    addTearDown(() => server.close(force: true));
    final legacy = await _watch(server, ordered: true);
    final before = await _watch(server, ordered: false);
    expect(snapshot(legacy).lines, snapshot(before).lines);
    expect((legacy.cols, legacy.rows), (100, 24));
  });

  test('在背景補齊的那一條也照順序改影子終端的大小再解析，換上之後跟 xterm.js 的一樣', () async {
    final want = _case(name).last;
    final server = await _serve(_messages(name));
    addTearDown(() => server.close(force: true));
    final stream = SessionStream(
      address: 'http://127.0.0.1:${server.port}',
      token: 'secret',
      session: 's1',
      onChanged: () {},
      tail: () => true,
    );
    addTearDown(stream.close);
    final terminal = SessionTerminal()..beginShadow();
    var replayed = false;
    final replay = stream.fetchFull(
      onSize: terminal.resizeShadow,
      onFrame: (_, data) => terminal.writeShadow(data),
      onGap: () {},
      onReplayed: () => replayed = true,
      onFailed: () {},
    );
    addTearDown(replay.close);
    await until(() => replayed);
    if (!terminal.shadowSettled) {
      final settled = Completer<void>();
      terminal.onShadowSettled = settled.complete;
      await settled.future.timeout(const Duration(seconds: 10));
    }
    terminal.commitShadow();
    final got = snapshot(terminal);
    expect(got.lines, (want['lines'] as List<dynamic>).cast<String>());
    expect(got.cursor, (want['cursor'] as List<dynamic>).cast<int>());
    expect((terminal.cols, terminal.rows), (100, 24));
  });
}
