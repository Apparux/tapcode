// 各會話寫到一半的草稿存在這台裝置（網頁端 web/src/storage.ts 的 loadDraft、saveDraft，存在 localStorage 的
// tap-code.draft.<會話>；App.tsx 的 drafts、changeDraft：記憶體裡一份，300 毫秒沒再改才寫進去，頁面藏起來時立刻寫）。新會話
// 首頁的第一句話用 `new`。只在「记住此设备」開著時讀寫檔案（凭据与未发送的草稿）：沒記住時只留在記憶體裡（App 開著的期間
// 照樣跨會話帶著，例如重新連接換到新會話）；關掉「记住此设备」時清掉存著的草稿（網頁端的 forgetDevice），再打開時把記憶體
// 裡的寫回去。存在 App 自己資料夾裡的 drafts.json（網頁版是 localStorage）。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart' show AppLifecycleListener;

import '../platform/platform.dart';
import 'servers.dart';

/// 新會話首頁的第一句話（網頁端 loadDraft('new')）。
const newSessionDraft = 'new';

class DraftStore {
  /// 讀這個檔（測試給假的檔）。
  DraftStore.from(LocalFile file) : _file = file, _stored = _read(file);

  /// 測試用：不寫檔。
  DraftStore.memory([Map<String, String>? stored]) : _file = null, _stored = {...?stored};

  static Future<DraftStore> load() async => DraftStore.from(await openLocal('drafts.json'));

  static Map<String, String> _read(LocalFile file) {
    final stored = <String, String>{};
    try {
      final text = file.read();
      final value = text == null ? null : jsonDecode(text);
      if (value is Map) {
        for (final MapEntry(:key, :value) in value.entries) {
          if (key is String && value is String && value.isNotEmpty) stored[key] = value;
        }
      }
    } catch (_) {
      // 讀不懂就當成沒有。
    }
    return stored;
  }

  final LocalFile? _file;

  /// 檔案裡的（記住此設備時才讀得到）。
  final Map<String, String> _stored;

  /// 這次打開 App 之後改過的（還沒寫進檔案的也在這裡）。
  final _memory = <String, String>{};

  /// 「记住此设备」開著沒有（main.dart 照本機那一台接上；測試裡一直是開著）。
  bool Function() remembered = () => true;

  Timer? _timer;
  AppLifecycleListener? _life;
  Servers? _servers;
  String? _local;

  String _key(String id) => _local == null ? id : '$_local/$id';

  bool _rememberKey(String key) {
    final slash = key.indexOf('/');
    return slash < 0 ? remembered() : (_servers?.remembered(key.substring(0, slash)) ?? remembered());
  }

  var _wasRemembered = true;

  /// 這個會話（或 [newSessionDraft]）的草稿：這次改過的照記憶體裡的，其他的照檔案裡的（沒記住此設備時是空的）。
  String text(String id) {
    final key = _key(id);
    return _memory[key] ?? (remembered() ? _stored[key] ?? '' : '');
  }

  /// 草稿改了：記憶體裡馬上換，300 毫秒沒再改才寫進檔案。
  void change(String id, String text) {
    final key = _key(id);
    if (_memory[key] == text) return;
    _memory[key] = text;
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 300), flush);
  }

  /// 接手別處留下的草稿（網頁版：React 網頁端存在這個網站的，見 state/react_handoff.dart）：[server] 是給頁面的那一台，
  /// [drafts] 是會話（或 [newSessionDraft]）→ 草稿。這邊沒有的才放進來、立即寫進檔案；傳回這邊已經是那段字的會話（放進來的
  /// 與本來就一樣的），呼叫的人照它拿掉別處的那一份。這邊已有不同的字時不動，也不算進去。
  Set<String> adopt(String server, Map<String, String> drafts) {
    final taken = <String>{};
    var changed = false;
    for (final MapEntry(key: id, :value) in drafts.entries) {
      if (value.isEmpty) continue;
      final key = '$server/$id';
      final mine = _memory[key] ?? _stored[key] ?? '';
      if (mine.isEmpty) {
        _stored[key] = value;
        _memory.remove(key);
        changed = true;
      } else if (mine != value) {
        continue;
      }
      taken.add(id);
    }
    if (changed) _file?.write(jsonEncode(_stored));
    return taken;
  }

  /// 馬上寫進檔案（App 藏到背景時、測試）；沒記住此設備時不寫。
  void flush() {
    _timer?.cancel();
    _timer = null;
    var changed = false;
    for (final MapEntry(:key, :value) in _memory.entries) {
      if (!_rememberKey(key)) continue;
      if (value.isEmpty) {
        changed = _stored.remove(key) != null || changed;
      } else if (_stored[key] != value) {
        _stored[key] = value;
        changed = true;
      }
    }
    if (changed) _file?.write(jsonEncode(_stored));
  }

  /// 跟著本機那一台的「记住此设备」：關掉時清掉檔案裡的草稿（記憶體裡的留著），打開時把記憶體裡的寫回去；App 藏到背景、
  /// 關掉之前先寫進去（網頁端的 pagehide、visibilitychange）。
  void watch(Servers servers) {
    _servers?.removeListener(_serversChanged);
    _servers = servers..addListener(_serversChanged);
    remembered = () {
      final local = _servers?.active;
      return local == null || _servers!.remembered(local.id);
    };
    _wasRemembered = remembered();
    _local = servers.active?.id;
    _migrate();
    _life ??= AppLifecycleListener(onHide: flush, onPause: flush, onDetach: flush);
  }

  void _serversChanged() {
    _migrate();
    final local = _servers?.active?.id;
    final now = remembered();
    // 本機換了（登出、換一台登入）：照新的那一台重新判斷，不清。
    if (local != _local) {
      flush();
      _local = local;
      _wasRemembered = now;
      return;
    }
    if (now == _wasRemembered) return;
    _wasRemembered = now;
    if (now) {
      flush();
    } else {
      _stored.removeWhere((key, _) => key.startsWith('$_local/'));
      _file?.write(jsonEncode(_stored));
    }
  }

  void _migrate() {
    final first = _servers?.list.firstOrNull?.id;
    if (first == null) return;
    var changed = false;
    // 舊版沒有根伺服器前綴，只移轉首台一次；刪掉原鍵，清空後重新開啟不會恢復舊草稿。
    for (final key in [..._stored.keys.where((key) => !key.contains('/'))]) {
      final value = _stored.remove(key)!;
      _stored.putIfAbsent('$first/$key', () => value);
      changed = true;
    }
    if (changed) _file?.write(jsonEncode(_stored));
  }
}
