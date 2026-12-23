// 寫到一半的草稿存在這台（lib/state/draft_store.dart，網頁端 storage.ts 的 loadDraft、saveDraft 與 App.tsx 的 changeDraft）：
// 記憶體裡馬上換、300 毫秒沒再改才寫進檔案；記住此設備時才讀寫檔案；關掉「记住此设备」時清掉存著的、打開時把記憶體裡的
// 寫回去；重新連接換上新執行時草稿跟過去（logic/succession.dart 的 adoptions）。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/succession.dart';
import 'package:tap_code/platform/platform.dart' show LocalFile;
import 'package:tap_code/state/draft_store.dart';
import 'package:tap_code/state/servers.dart';

class _File implements LocalFile {
  _File([this.text]);

  String? text;
  var writes = 0;

  @override
  String? read() => text;

  @override
  void write(String text) {
    this.text = text;
    writes++;
  }
}

Map<String, Object?> _json(_File file) => (jsonDecode(file.text!) as Map).cast<String, Object?>();

Session _session(String id, {String? replaces, Map<String, Object?>? reconnect, int createdAt = 1}) =>
    Session.fromJson({
      'id': id,
      'projectId': 'p1',
      'agent': 'claude',
      'createdAt': createdAt,
      'status': 'running',
      'replaces': ?replaces,
      'reconnect': ?reconnect,
    });

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('讀檔裡的草稿；改了記憶體裡馬上換，300 毫秒沒再改才寫進檔案；清空的拿掉', () async {
    final file = _File(jsonEncode({'s1': '写到一半', 'bad': 3}));
    final drafts = DraftStore.from(file);
    expect(drafts.text('s1'), '写到一半');
    expect(drafts.text('s2'), '');
    drafts.change('s2', '新');
    drafts.change('s2', '新的草稿');
    expect(drafts.text('s2'), '新的草稿');
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(file.writes, 0);
    drafts.change('s1', '');
    await Future<void>.delayed(const Duration(milliseconds: 450));
    expect(file.writes, 1);
    expect(_json(file), {'s2': '新的草稿'});
    // 沒改就不再寫。
    drafts.flush();
    expect(file.writes, 1);
  });

  test('沒記住此設備：不讀不寫檔案，記憶體裡的照樣在', () async {
    final file = _File(jsonEncode({'s1': '存着的'}));
    final drafts = DraftStore.from(file)..remembered = () => false;
    expect(drafts.text('s1'), '');
    drafts.change(newSessionDraft, '第一句话');
    await Future<void>.delayed(const Duration(milliseconds: 450));
    expect(drafts.text(newSessionDraft), '第一句话');
    expect(file.writes, 0);
  });

  test('關掉「记住此设备」清掉存著的草稿，打開時把記憶體裡的寫回去；換一台本機不清', () async {
    final local = const Server(id: 'local', name: '本机', address: 'http://a', token: 't');
    final servers = Servers(MemoryStore([local]));
    await servers.load();
    final file = _File(jsonEncode({'s1': '存着的'}));
    final drafts = DraftStore.from(file)..watch(servers);
    drafts.change('s2', '这次写的');
    drafts.flush();
    expect(_json(file), {'local/s1': '存着的', 'local/s2': '这次写的'});
    await servers.setRemember('local', false);
    expect(_json(file), isEmpty);
    expect(drafts.text('s1'), '');
    expect(drafts.text('s2'), '这次写的');
    await servers.setRemember('local', true);
    expect(_json(file), {'local/s2': '这次写的'});
    // 本機換了一台（登出後換一台登入）：不清。
    await servers.remove('local');
    await servers.add(const Server(id: 'other', name: '另一台', address: 'http://b', token: 't'), remember: false);
    expect(_json(file), {'local/s2': '这次写的'});
  });

  test('舊草稿只移轉首台；清空後重新開啟不恢復，其他伺服器不讀取舊草稿', () async {
    const a = Server(id: 'a', name: '甲', address: 'http://a', token: 'a');
    const b = Server(id: 'b', name: '乙', address: 'http://b', token: 'b', selected: true);
    final servers = Servers(MemoryStore([a, b]));
    await servers.load();
    final file = _File(jsonEncode({'new': '舊草稿', 'a/kept': '已分區草稿'}));
    final drafts = DraftStore.from(file)..watch(servers);
    expect(drafts.text('new'), '');
    await servers.select('a');
    expect(drafts.text('new'), '舊草稿');
    drafts.change('new', '');
    drafts.flush();
    final reopened = DraftStore.from(file)..watch(servers);
    expect(reopened.text('new'), '');
    expect(reopened.text('kept'), '已分區草稿');
    expect(_json(file).containsKey('new'), isFalse);
    servers.dispose();
  });

  test('重新連接換上的新執行交出一次（這台按的、舊的在重新連接或已經換好）；一般的恢復不算', () {
    final succession = Succession();
    final restored = [_session('old'), _session('new', replaces: 'old', createdAt: 2)];
    expect(succession.adoptions(restored), isEmpty);
    final done = [
      _session('old', reconnect: {'done': true}),
      _session('new', replaces: 'old', createdAt: 2),
    ];
    expect(succession.adoptions(done), [(from: 'old', to: 'new')]);
    expect(succession.adoptions(done), isEmpty);
    succession.reconnected.add('newer');
    final mine = [...done, _session('newer', replaces: 'new', createdAt: 3)];
    expect(succession.adoptions(mine), [(from: 'new', to: 'newer')]);
  });
}
