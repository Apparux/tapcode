// 配對的進度（api/pairing.dart 的 PairingProgress，對應網頁端 pairing.ts 存在分頁裡的那一份）：鑰匙做好、領到憑據時存下來
// （Servers.pairing，跟記住的伺服器存在同一個地方）；領到了卻一直確認不了（網路不穩）時進度留著，「重试」或重新打開 App
// 時接著用同一把鑰匙、同一份憑據登入，不再認領、領取；登入了、取消、後端說不行時清掉。後端換成假的（debugPairApi）。
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/pairing.dart';
import 'package:tap_code/pages/login.dart';
import 'package:tap_code/state/servers.dart';

import 'login_test.dart' show phone, wrap;

const _address = 'http://127.0.0.1:18091';
const _code = 'ABCD2345';

/// 假的後端：認領記下鑰匙的雜湊，領取照鑰匙對不對、允許了沒有回答；`/info` 可以換成連不上或憑據失效。
class _Backend {
  final requests = <String>[];
  String? verifier;
  var approved = true;
  var infoDown = false;
  var revoked = false;

  Object? answer(String method, String path, Object? body, String token) {
    requests.add('$method $path');
    final map = body is Map ? body : const {};
    switch (path) {
      case '/pair/claim':
        // 同一把鑰匙重送照樣回答；換了一把就是別的裝置（server/src/pairing.rs 的 claim）。
        final sent = map['verifier'] as String;
        if (verifier != null && verifier != sent) throw const ApiError('这个配对已经被其他设备使用，请在电脑上重新生成', 400);
        verifier = sent;
        return <String, dynamic>{'by': '预览的电脑', 'check': '0000', 'expiresAt': 0};
      case '/pair/collect':
        final digest = sha256.convert(utf8.encode(map['secret'] as String)).bytes;
        final hex = digest.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
        if (hex != verifier) throw const ApiError('这不是认领这个配对的设备', 400);
        return approved
            ? <String, dynamic>{'state': 'approved', 'token': 'device-token', 'device': 'dev-1'}
            : <String, dynamic>{'state': 'waiting'};
      case '/info':
        if (infoDown) throw const ApiError.unreachable();
        if (revoked || token != 'device-token') throw const ApiError('凭据无效', 401);
        return <String, dynamic>{'backendId': 'b1', 'name': 'nas-01', 'protocolVersion': 1, 'capabilities': {}};
    }
    throw ApiError('后端请求失败（404）', 404);
  }

  int count(String request) => requests.where((item) => item == request).length;
}

class _Api extends Api {
  _Api(this.backend, super.address, super.token);

  final _Backend backend;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async => backend.answer('GET', path, null, token) as T;

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async =>
      backend.answer('POST', path, body, token) as T;
}

/// 打開登入頁（[servers] 是這一次「打開 App」讀到的），用配對碼登入或接著上次的配對；連上的那一台寫進 [connected]。
Future<void> _open(WidgetTester tester, Servers? servers, List<Server> connected, {bool typeCode = true}) async {
  await phone(tester);
  await tester.pumpWidget(
    wrap(LoginPage(servers: servers, onConnect: (server, _) => connected.add(server)), Brightness.light),
  );
  await tester.pump();
  if (!typeCode) return;
  await tester.tap(find.text('用配对码登录'));
  await tester.pumpAndSettle();
  await tester.enterText(find.byType(EditableText).at(0), _address);
  await tester.tap(find.byType(EditableText).at(1));
  await tester.enterText(find.byType(EditableText).at(1), _code);
  await tester.pump();
  await tester.tap(find.bySemanticsLabel('配对'));
  await tester.pump();
}

/// 等確認憑據的重試用完（最多 2 分鐘，每次最多隔 5 秒）。
Future<void> _waitOut(WidgetTester tester) async {
  for (var i = 0; i < 30; i++) {
    await tester.pump(const Duration(seconds: 6));
  }
}

const _keptNote = '网络一直不稳，凭据已领取；网络恢复后点击「重试」或重新打开此应用，将继续登录。';

void main() {
  late _Backend backend;

  setUp(() {
    backend = _Backend();
    debugPairApi = (address, token, _) => _Api(backend, address, token);
  });
  tearDown(() => debugPairApi = null);

  test('進度的格式：存了讀得回來；格式不對的不用；只有鑰匙的過了期限不再接著做，領到了憑據的一直可以', () {
    final now = DateTime(2026, 11, 24, 9);
    final fresh = PairingProgress.start(_address, _code, now);
    expect(fresh.secret, hasLength(64));
    final collected = fresh.collected(Credential('device-token', 'dev-1'));
    final again = PairingProgress.fromJson(jsonDecode(jsonEncode(collected.toJson())))!;
    expect((again.address, again.code, again.secret, again.started), (_address, _code, fresh.secret, now));
    expect((again.credential!.token, again.credential!.device), ('device-token', 'dev-1'));
    expect(again.key.verifier, fresh.key.verifier);
    expect(PairingProgress.fromJson(jsonDecode(jsonEncode(fresh.toJson())))!.credential, isNull);
    for (final broken in [
      null,
      'x',
      {'address': _address, 'code': _code},
      {'address': _address, 'code': _code, 'secret': '', 'started': 1},
      {
        'address': _address,
        'code': _code,
        'secret': 's',
        'started': 1,
        'credential': {'token': ''},
      },
    ]) {
      expect(PairingProgress.fromJson(broken), isNull, reason: '$broken');
    }
    expect(fresh.matches(_address, _code), isTrue);
    expect(fresh.matches('http://127.0.0.1:18092', _code), isFalse);
    expect(fresh.matches(_address, 'ABCD2346'), isFalse);
    expect(fresh.resumableAt(now.add(const Duration(minutes: 5))), isTrue);
    expect(fresh.resumableAt(now.add(const Duration(minutes: 7))), isFalse);
    expect(collected.resumableAt(now.add(const Duration(days: 3))), isTrue);
  });

  test('打開時讀進度：過期的只有鑰匙那一份清掉；存、清都寫進存放的地方', () async {
    final stale = PairingProgress.start(_address, _code, clock.now().subtract(const Duration(minutes: 7)));
    final store = MemoryStore(null, stale);
    final servers = Servers(store);
    await servers.load();
    expect(servers.pairing, isNull);
    expect(await store.loadPairing(), isNull);

    final fresh = PairingProgress.start(_address, _code, clock.now());
    await servers.keepPairing(fresh);
    final reopened = Servers(store);
    await reopened.load();
    expect(reopened.pairing?.secret, fresh.secret);
    expect(reopened.pairingFor(_address, _code)?.secret, fresh.secret);
    expect(reopened.pairingFor(_address, 'ZZZZ2345'), isNull);
    await reopened.dropPairing();
    expect(await store.loadPairing(), isNull);
  });

  testWidgets('領到了、確認時網路一直不穩：進度留著，網路好了按「重试」用同一份憑據登入，不再認領、領取', (tester) async {
    final store = MemoryStore();
    final servers = Servers(store);
    await servers.load();
    backend.infoDown = true;
    final connected = <Server>[];
    await _open(tester, servers, connected);
    await _waitOut(tester);
    expect(find.text(_keptNote), findsOneWidget);
    expect(find.bySemanticsLabel('重试'), findsOneWidget);
    final saved = await store.loadPairing();
    expect((saved?.address, saved?.code, saved?.credential?.token), (_address, _code, 'device-token'));
    expect(backend.count('POST /pair/collect'), 1);
    await expectLater(find.byType(LoginPage), matchesGoldenFile('goldens/login_pair_kept_light.png'));

    backend.infoDown = false;
    await tester.tap(find.bySemanticsLabel('重试'));
    await tester.pump();
    await tester.pump();
    expect(
      [for (final server in connected) (server.id, server.name, server.address, server.token, server.device)],
      [('b1', 'nas-01', _address, 'device-token', 'dev-1')],
    );
    expect(backend.count('POST /pair/claim'), 1);
    expect(backend.count('POST /pair/collect'), 1);
    await tester.pump();
    expect(await store.loadPairing(), isNull);
    expect(servers.pairing, isNull);
  });

  testWidgets('重新打開 App：登入頁照存著的網址與配對碼接著那一次，直接確認憑據、登入', (tester) async {
    final first = Servers(MemoryStore());
    await first.load();
    backend.infoDown = true;
    await _open(tester, first, []);
    await _waitOut(tester);
    expect(find.text(_keptNote), findsOneWidget);
    await tester.pumpWidget(const SizedBox());

    // 「重新打開」：同一個存放的地方，新的一份清單與登入頁。
    final store = MemoryStore(null, first.pairing);
    final servers = Servers(store);
    await servers.load();
    backend.infoDown = false;
    final requests = backend.requests.length;
    final connected = <Server>[];
    await _open(tester, servers, connected, typeCode: false);
    await tester.pump();
    await tester.pump();
    expect([for (final server in connected) (server.address, server.token)], [(_address, 'device-token')]);
    expect(backend.requests.sublist(requests), ['GET /info']);
    await tester.pump();
    expect(await store.loadPairing(), isNull);
  });

  testWidgets('還在等允許時 App 被關掉：重新打開用同一把鑰匙再認領，核對數字一樣', (tester) async {
    final store = MemoryStore();
    final first = Servers(store);
    await first.load();
    backend.approved = false;
    await _open(tester, first, []);
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('等待确认…'), findsOneWidget);
    final check = tester.widget<PairCheck>(find.byType(PairCheck)).check;
    final verifier = backend.verifier;
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));

    final servers = Servers(store);
    await servers.load();
    final saved = servers.pairing!;
    expect(saved.credential, isNull);
    expect(saved.key.check, check);
    backend.approved = true;
    final connected = <Server>[];
    await _open(tester, servers, connected, typeCode: false);
    await tester.pump();
    await tester.pump();
    // 換了一把鑰匙的話後端會說「已经被其他设备使用」。
    expect(backend.verifier, verifier);
    expect(backend.count('POST /pair/claim'), 2);
    expect(connected.single.token, 'device-token');
  });

  testWidgets('改用访问凭据登录：不再接著這一次，進度清掉', (tester) async {
    final store = MemoryStore();
    final servers = Servers(store);
    await servers.load();
    backend.infoDown = true;
    await _open(tester, servers, []);
    await _waitOut(tester);
    expect(await store.loadPairing(), isNotNull);
    await tester.tap(find.text('改用访问凭据登录'));
    await tester.pumpAndSettle();
    expect(find.text('访问凭据'), findsOneWidget);
    expect(await store.loadPairing(), isNull);
  });

  testWidgets('領到的憑據失效了（401）：照實說要重新生成二維碼，進度清掉、沒有「重试」', (tester) async {
    final store = MemoryStore();
    final servers = Servers(store);
    await servers.load();
    backend.revoked = true;
    await _open(tester, servers, []);
    await tester.pump();
    await tester.pump();
    expect(find.text('领到的凭据已经失效，请在电脑上重新生成二维码。'), findsOneWidget);
    expect(find.bySemanticsLabel('重试'), findsNothing);
    expect(await store.loadPairing(), isNull);
  });

  testWidgets('沒有存進度的地方（設定裡直接連接的那一頁）：只能在這一頁「重试」，說明不提重新打開', (tester) async {
    backend.infoDown = true;
    final connected = <Server>[];
    await _open(tester, null, connected);
    await _waitOut(tester);
    expect(find.text('网络一直不稳，凭据已领取；网络恢复后点击「重试」，将继续登录。'), findsOneWidget);
    backend.infoDown = false;
    await tester.tap(find.bySemanticsLabel('重试'));
    await tester.pump();
    await tester.pump();
    expect(connected.single.token, 'device-token');
    expect(backend.count('POST /pair/collect'), 1);
  });

  testWidgets('一直連不上、還沒領到憑據：照網頁端說要重新生成二維碼，進度清掉', (tester) async {
    final store = MemoryStore();
    final servers = Servers(store);
    await servers.load();
    debugPairApi = (address, token, _) => _DownApi(address, token);
    await _open(tester, servers, []);
    for (var i = 0; i < 80; i++) {
      await tester.pump(const Duration(seconds: 6));
    }
    expect(find.text('网络一直连不上，请检查网络后在电脑上重新生成二维码。'), findsOneWidget);
    expect(find.bySemanticsLabel('重试'), findsNothing);
    expect(await store.loadPairing(), isNull);
  });

  test('說明的寫法：Flutter 網頁版的登入頁照網頁端寫重新整理；原生版寫「重试」與重新打開', () {
    expect(collectedNote(kept: true, web: true), '网络一直不稳，凭据已经领到；网络好了之后刷新这个页面会接着登录。');
    expect(collectedNote(kept: true, web: false), _keptNote);
    expect(collectedNote(kept: false, web: false), '网络一直不稳，凭据已领取；网络恢复后点击「重试」，将继续登录。');
    expect(collectedNote(kept: false, web: true), '网络一直不稳，凭据已领取；网络恢复后点击「重试」，将继续登录。');
  });
}

/// 一直連不上的後端。
class _DownApi extends Api {
  _DownApi(super.address, super.token);

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async => throw const ApiError.unreachable();

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async =>
      throw const ApiError.unreachable();
}
