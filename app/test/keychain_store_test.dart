// 記住的伺服器存在哪裡（state/servers.dart 的 KeychainStore）：鑰匙圈能用時存在鑰匙圈；macOS 的臨時簽名版沒有鑰匙圈的權限
// （-34018），改存在 App 自己的資料夾；之後重新簽名、鑰匙圈能用了，搬回鑰匙圈、檔案清空。其他錯誤照樣丟出。
import 'dart:io';

import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/pairing.dart';
import 'package:tap_code/platform/platform.dart' show LocalFile, privateFileAt;
import 'package:tap_code/state/servers.dart';

class _File implements LocalFile {
  String? text;

  @override
  String? read() => text;

  @override
  void write(String value) => text = value;
}

/// 假的鑰匙圈：`status` 不是 null 時每個動作都照 flutter_secure_storage_darwin 的寫法丟出那個錯誤碼。
class _Keychain extends FlutterSecureStorage {
  _Keychain({this.status});

  int? status;
  final values = <String, String>{};

  void _check() {
    final code = status;
    if (code == null) return;
    throw PlatformException(code: 'Unexpected security result code', message: 'Code: $code', details: code);
  }

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    _check();
    return values[key];
  }

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    _check();
    if (value == null) {
      values.remove(key);
    } else {
      values[key] = value;
    }
  }

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    _check();
    values.remove(key);
  }
}

const _server = Server(id: 'b1', name: '本机', address: 'http://127.0.0.1:3001', token: 'secret');

void main() {
  late Map<String, _File> files;
  Future<LocalFile> open(String name) async => files.putIfAbsent(name, _File.new);

  setUp(() => files = {});

  test('鑰匙圈能用：存在鑰匙圈，不寫檔案', () async {
    final keychain = _Keychain();
    final store = KeychainStore(storage: keychain, open: open);
    expect(await store.load(), isEmpty);
    await store.save([_server]);
    expect(keychain.values['tap-code.servers'], contains('"token":"secret"'));
    expect(files['servers']?.text, isNull);
    expect(store.inFile, isFalse);
    final again = await KeychainStore(storage: keychain, open: open).load();
    expect([for (final s in again) (s.id, s.token)], [('b1', 'secret')]);
  });

  test('臨時簽名的 macOS 版（-34018）：改存在 App 的資料夾，下次打開讀得回來', () async {
    final keychain = _Keychain(status: -34018);
    final store = KeychainStore(storage: keychain, open: open);
    expect(await store.load(), isEmpty);
    expect(store.inFile, isTrue);
    await store.save([_server]);
    expect(files['servers']?.text, contains('"token":"secret"'));
    final again = await KeychainStore(storage: keychain, open: open).load();
    expect([for (final s in again) (s.id, s.token)], [('b1', 'secret')]);
  });

  test('讀的時候還沒問過、存的時候才遇到 -34018：也改存檔案', () async {
    final keychain = _Keychain();
    final store = KeychainStore(storage: keychain, open: open);
    await store.load();
    keychain.status = -34018;
    await store.save([_server]);
    expect(store.inFile, isTrue);
    expect(files['servers']?.text, contains('"id":"b1"'));
  });

  test('重新簽名後鑰匙圈能用了：搬進鑰匙圈、檔案清空', () async {
    final keychain = _Keychain(status: -34018);
    await KeychainStore(storage: keychain, open: open).save([_server]);
    keychain.status = null;
    final store = KeychainStore(storage: keychain, open: open);
    final loaded = await store.load();
    expect([for (final s in loaded) s.id], ['b1']);
    expect(store.inFile, isFalse);
    expect(keychain.values['tap-code.servers'], contains('"id":"b1"'));
    expect(files['servers']?.text, '');
  });

  // 登入頁進行中的配對（鑰匙與領到還沒確認可用的憑據，見 test/pairing_resume_test.dart）跟記住的伺服器存在同一個地方。
  test('進行中的配對：存在鑰匙圈的另一項，清掉時刪掉那一項', () async {
    final keychain = _Keychain();
    final store = KeychainStore(storage: keychain, open: open);
    await store.load();
    final progress = PairingProgress(
      address: 'http://127.0.0.1:3001',
      code: 'ABCD2345',
      secret: 'key',
      started: DateTime(2026, 11, 24, 9),
      credential: Credential('device-token', 'dev-1'),
    );
    await store.savePairing(progress);
    expect(keychain.values['tap-code.pairing'], contains('"token":"device-token"'));
    expect(files['pairing']?.text, isNull);
    final again = await KeychainStore(storage: keychain, open: open).loadPairing();
    expect((again?.code, again?.credential?.token), ('ABCD2345', 'device-token'));
    await store.savePairing(null);
    expect(keychain.values.containsKey('tap-code.pairing'), isFalse);
    expect(await store.loadPairing(), isNull);
  });

  test('進行中的配對，臨時簽名的 macOS 版（-34018）：存在 App 資料夾的 pairing，清掉是寫成空的', () async {
    final keychain = _Keychain(status: -34018);
    final store = KeychainStore(storage: keychain, open: open);
    expect(await store.loadPairing(), isNull);
    expect(store.inFile, isTrue);
    await store.savePairing(
      PairingProgress(address: 'http://a', code: 'ABCD2345', secret: 'key', started: DateTime(2026)),
    );
    expect(files['pairing']?.text, contains('"secret":"key"'));
    expect((await KeychainStore(storage: keychain, open: open).loadPairing())?.secret, 'key');
    await store.savePairing(null);
    expect(files['pairing']?.text, '');
  });

  test('重新安裝後第一次打開：記住的伺服器與進行中的配對都清掉（先讀哪一項都一樣），之後不再清', () async {
    final keychain = _Keychain();
    keychain.values['tap-code.servers'] = '[]';
    keychain.values['tap-code.pairing'] = '{"address":"http://a","code":"ABCD2345","secret":"key","started":1}';
    final store = KeychainStore(storage: keychain, open: open);
    expect(await store.loadPairing(), isNull);
    expect(keychain.values, isEmpty);
    expect(files['tap-code.installed']?.text, '');
    await store.savePairing(
      PairingProgress(address: 'http://a', code: 'ABCD2345', secret: 'key', started: DateTime(2026)),
    );
    expect((await KeychainStore(storage: keychain, open: open).loadPairing())?.secret, 'key');
  });

  test('其他鑰匙圈的錯誤照樣丟出（Servers.load 當成沒有記住的伺服器）', () async {
    final keychain = _Keychain(status: -25308);
    final store = KeychainStore(storage: keychain, open: open);
    await expectLater(store.load(), throwsA(isA<PlatformException>()));
    expect(store.inFile, isFalse);
    final servers = Servers(store);
    await servers.load();
    expect(servers.loaded, isTrue);
    expect(servers.list, isEmpty);
  });

  // 存在檔案裡時檔案未加密：權限設為只有目前的系統使用者讀得到（0600）。
  group('存放憑據的檔案權限', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('tap-private-'));
    tearDown(() => dir.deleteSync(recursive: true));
    int mode(String name) => File('${dir.path}/$name').statSync().mode & 0x1FF;
    Future<LocalFile> openPrivate(String name) async => privateFileAt(File('${dir.path}/$name'));

    test('臨時簽名的 macOS 版（-34018）：記住的伺服器、進行中的配對與開發版權杖的檔案都是 0600', () async {
      final store = KeychainStore(storage: _Keychain(status: -34018), open: openPrivate);
      await store.save([_server]);
      await store.savePairing(
        PairingProgress(address: 'http://a', code: 'ABCD2345', secret: 'key', started: DateTime(2026)),
      );
      await store.saveClientDevToken('ghp_secret');
      expect(store.inFile, isTrue);
      expect(File('${dir.path}/servers').readAsStringSync(), contains('"token":"secret"'));
      for (final name in ['servers', 'pairing', 'client-dev-token']) {
        expect(mode(name), 0x180, reason: name);
      }
      expect(
        await KeychainStore(storage: _Keychain(status: -34018), open: openPrivate).loadClientDevToken(),
        'ghp_secret',
      );
    });

    test('舊版留下、別的使用者讀得到的檔案：打開時改成 0600，內容不變', () async {
      File('${dir.path}/servers').writeAsStringSync('[]');
      Process.runSync('chmod', ['644', '${dir.path}/servers']);
      expect(mode('servers'), 0x1A4);
      final file = await openPrivate('servers');
      expect(mode('servers'), 0x180);
      expect(file.read(), '[]');
    });
  }, skip: !(Platform.isLinux || Platform.isMacOS));
}
