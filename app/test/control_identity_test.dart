import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/platform/socket.dart' show LocalFile;
import 'package:tap_code/state/control_identity.dart';

class _File implements LocalFile {
  String? text;
  @override
  String? read() => text;
  @override
  void write(String value) => text = value;
}

void main() {
  ControlKeys keys(
    ControlIdentity identity, {
    String address = 'https://a',
    String server = 'a',
    String base = '/api/v1',
    String session = 's1',
    String purpose = 'session',
  }) => identity.forStream(address: address, base: base, server: server, session: session, purpose: purpose);
  test('同安裝冷啟動續用串流身分；共用憑據的兩台裝置、不同核心與附屬終端仍獨立', () {
    final storage = _File();
    final a = ControlIdentity.stored(storage);
    final original = keys(a);
    expect(keys(ControlIdentity.stored(storage)), original);
    expect(keys(ControlIdentity.stored(_File())).ownerKey, isNot(original.ownerKey));
    expect(keys(a, base: '/api/v1/servers/b/api').ownerKey, isNot(original.ownerKey));
    expect(keys(a, server: 'b').ownerKey, isNot(original.ownerKey));
    expect(keys(a, address: 'https://b').ownerKey, isNot(original.ownerKey));
    expect(keys(a, session: 's2').ownerKey, original.ownerKey);
    expect(keys(a, session: 's2').page, isNot(original.page));
    expect(keys(a, purpose: 'shell-pane').page, isNot(original.page));
    expect(original.ownerKey, isNot(storage.text));
    expect(original.page, isNot(storage.text));
  });
  test('瀏覽器重新整理接回原分頁，複製分頁使用新的頁面身分，仍屬同一瀏覽器', () {
    final browser = _File(), tab = _File();
    final first = keys(ControlIdentity.stored(browser, tab: tab));
    expect(keys(ControlIdentity.stored(browser, tab: tab, restoredTab: true)), first);
    final copied = _File()..text = tab.text;
    final second = keys(ControlIdentity.stored(browser, tab: copied));
    expect(first.ownerKey, second.ownerKey);
    expect(first.page, isNot(second.page));
  });
}
