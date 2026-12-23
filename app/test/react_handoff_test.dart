// 同一個網址換成 Flutter 網頁版時接手 React 網頁端留下的登入與草稿（lib/state/react_handoff.dart、servers.dart 的 adopt、forgotten）：
// 沒有記住的伺服器時照 React 的憑據登入、記住；草稿搬過來、React 那邊拿掉；不再記住時連 React 的一起拿掉。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/platform/platform.dart' show LocalFile;
import 'package:tap_code/state/draft_store.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/react_handoff.dart';
import 'package:tap_code/state/servers.dart';

class _File implements LocalFile {
  String? text;

  @override
  String? read() => text;

  @override
  void write(String text) => this.text = text;
}

const _origin = 'https://tap.example.com';
final _token = 'ab' * 32;
final _comment = {'id': 'c1', 'path': 'a.ts', 'line': 1, 'removed': false, 'code': 'x', 'note': '改名', 'at': 1};

/// React 記住此設備、開著系統通知、留下兩段草稿與一則評論的樣子。
Map<String, String> _react() => {
  'tap-code.credential': _token,
  'tap-code.device': 'd1',
  'tap-code.prefs': jsonEncode({'notify': true, 'uiSize': 13}),
  'tap-code.draft.s1': '写到一半',
  'tap-code.draft.new': '第一句话',
  'tap-code.draft.comments.s1': jsonEncode([_comment]),
  'tap-code.draft.reviews': jsonEncode({'r1': 'applied'}),
  'tap-code.sessionModes': '{}',
};

class _Setup {
  _Setup({Map<String, String>? react, this.fail}) : storage = MemoryBrowserStorage(react ?? _react());

  final MemoryBrowserStorage storage;
  final draftFile = _File();
  late final prefs = Prefs.memory({}, null, DraftStore.from(draftFile));
  final Object? fail;
  final calls = <String>[];

  late final handoff = ReactHandoff(
    storage: storage,
    origin: _origin,
    prefs: prefs,
    connect: (address, token) async {
      calls.add('$address $token');
      if (fail case final error?) throw error;
      return Server(id: 'b1', name: 'tap', address: address, token: token);
    },
  );

  Servers servers([List<Server>? saved]) =>
      Servers(MemoryStore(saved), adopt: handoff.adopt, forgotten: handoff.forget);

  Map<String, Object?> get drafts => draftFile.text == null ? {} : (jsonDecode(draftFile.text!) as Map).cast();
}

void main() {
  test('沒有記住的伺服器：照 React 的憑據與裝置 ID 登入並記住，草稿、評論、審查記號搬過來，系統通知跟著打開', () async {
    final setup = _Setup();
    final servers = setup.servers();
    await servers.load();
    expect(setup.calls, ['$_origin $_token']);
    expect(servers.list.single.id, 'b1');
    expect(servers.list.single.token, _token);
    expect(servers.list.single.device, 'd1');
    expect(servers.remembered('b1'), isTrue);
    expect(setup.prefs.notify, isTrue);
    expect(setup.drafts, {'b1/s1': '写到一半', 'b1/new': '第一句话'});
    expect(setup.prefs.diffComments('s1'), [_comment]);
    expect(setup.prefs.reviewMarks, {'r1': 'applied'});
    // 搬好的從 React 那邊拿掉；憑據留著（切回 React 時仍是登入的狀態），別的不碰。
    expect(
      setup.storage.values.keys,
      unorderedEquals(['tap-code.credential', 'tap-code.device', 'tap-code.prefs', 'tap-code.sessionModes']),
    );
    // 存進去的是記住的那一份：重新打開不必再接手。
    final again = _Setup(react: setup.storage.values);
    final reopened = Servers(MemoryStore(servers.list), adopt: again.handoff.adopt);
    await reopened.load();
    expect(again.calls, isEmpty);
  });

  test('那台不認這把憑據（401）：照 React 的做法拿掉，顯示登入頁；草稿留著', () async {
    final setup = _Setup(fail: const ApiError('凭据无效', 401));
    final servers = setup.servers();
    await servers.load();
    expect(servers.list, isEmpty);
    expect(servers.loaded, isTrue);
    expect(setup.storage.values.containsKey('tap-code.credential'), isFalse);
    expect(setup.storage.values.containsKey('tap-code.device'), isFalse);
    expect(setup.storage.values['tap-code.draft.s1'], '写到一半');
    expect(setup.prefs.notify, isFalse);
  });

  test('連不上：這次顯示登入頁，React 的東西都不動，下次打開再試', () async {
    final setup = _Setup(fail: const ApiError.unreachable());
    final servers = setup.servers();
    await servers.load();
    expect(servers.list, isEmpty);
    expect(setup.storage.values, _react());
    final retry = _Setup(react: setup.storage.values);
    final later = retry.servers();
    await later.load();
    expect(later.list.single.id, 'b1');
  });

  test('本來就記住給頁面的那一台：不再登入，只搬草稿；這邊已有不同的字時兩邊都留著', () async {
    final setup = _Setup(react: {..._react(), 'tap-code.draft.s2': 'React 写的', 'tap-code.draft.s3': '一样的'});
    setup.draftFile.text = jsonEncode({'b1/s2': 'Flutter 写的', 'b1/s3': '一样的'});
    final prefs = Prefs.memory({}, null, DraftStore.from(setup.draftFile));
    final handoff = ReactHandoff(
      storage: setup.storage,
      origin: _origin,
      prefs: prefs,
      connect: (_, _) => throw StateError('不該再登入'),
    );
    final mine = Server(id: 'b1', name: 'tap', address: _origin, token: 'mine');
    final servers = Servers(MemoryStore([mine]), adopt: handoff.adopt);
    await servers.load();
    expect(servers.list.single.token, 'mine');
    expect(prefs.notify, isFalse, reason: '只在接手憑據時跟著 React 打開');
    expect(setup.drafts, {'b1/s1': '写到一半', 'b1/new': '第一句话', 'b1/s2': 'Flutter 写的', 'b1/s3': '一样的'});
    expect(setup.storage.values['tap-code.draft.s2'], 'React 写的');
    expect(setup.storage.values.containsKey('tap-code.draft.s3'), isFalse);
    expect(setup.storage.values.containsKey('tap-code.draft.s1'), isFalse);
  });

  test('別的網址的伺服器不接 React 的草稿', () async {
    final setup = _Setup();
    final other = Server(id: 'x', name: 'other', address: 'https://other.example.com', token: 't');
    final servers = setup.servers([other]);
    await servers.load();
    expect(setup.calls, isEmpty);
    expect(setup.drafts, isEmpty);
    expect(setup.storage.values, _react());
  });

  test('不再記住給頁面的那一台：React 留下的憑據與草稿一起拿掉，偏好留著', () async {
    for (final forget in <Future<void> Function(Servers servers)>[
      (servers) => servers.remove('b1'),
      (servers) => servers.setRemember('b1', false),
      (servers) => servers.add(Server(id: 'b1', name: 'tap', address: _origin, token: 'new'), remember: false),
    ]) {
      final setup = _Setup(react: {..._react(), 'tap-code.draft.s9': '冲突的'});
      setup.draftFile.text = jsonEncode({'b1/s9': '这边的'});
      final servers = Servers(
        MemoryStore([Server(id: 'b1', name: 'tap', address: _origin, token: _token)]),
        forgotten: setup.handoff.forget,
      );
      await servers.load();
      await forget(servers);
      expect(setup.storage.values.keys, unorderedEquals(['tap-code.prefs', 'tap-code.sessionModes']));
    }
    // 別的網址的那一台不碰這個網站的。
    final setup = _Setup();
    final servers = Servers(
      MemoryStore([Server(id: 'x', name: 'other', address: 'https://other.example.com', token: 't')]),
      forgotten: setup.handoff.forget,
    );
    await servers.load();
    await servers.remove('x');
    expect(setup.storage.values, _react());
  });
}
