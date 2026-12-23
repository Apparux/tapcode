// 不回應 WebSocket 關閉握手的對端，仍須在 Dart 的五秒上限內確實斷開，再放行新連線。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/platform/platform.dart';

void main() {
  setUpAll(() => HttpOverrides.global = null);
  test('關閉屏障等待實際斷線；對端不回 close 時使用 SDK 強制關閉上限', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final ended = Completer<void>();
    Socket? peer;
    server.listen((socket) {
      peer = socket;
      var headers = '';
      var upgraded = false;
      socket.listen((bytes) {
        if (upgraded) return;
        headers += ascii.decode(bytes);
        if (!headers.contains('\r\n\r\n')) return;
        final key = RegExp(r'Sec-WebSocket-Key: ([^\r]+)', caseSensitive: false).firstMatch(headers)!.group(1)!;
        final accept = base64Encode(sha1.convert(ascii.encode('${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11')).bytes);
        upgraded = true;
        socket.write(
          'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: $accept\r\n\r\n',
        );
      }, onDone: ended.complete);
    });
    final socket = await connectSocket('ws://127.0.0.1:${server.port}', const Duration(seconds: 2));
    socket.messages.listen((_) {});
    final clock = Stopwatch()..start();
    unawaited(socket.close());
    await SocketClosures.drain().timeout(const Duration(seconds: 7));
    await ended.future.timeout(const Duration(seconds: 1));
    expect(clock.elapsed, lessThan(const Duration(seconds: 7)));
    peer?.destroy();
    await server.close();
  });
}
