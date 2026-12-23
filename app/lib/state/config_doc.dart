// 改了就存的設定檔（CLI 自己的 settings.json、專案裡的 .claude/settings.local.json、tap-code.json…）：每一頁照同一份讀，
// 改一項就把「那一項」套在最新的內容上存回去（在別處剛改過就重讀一次再套），存好了寫「已保存」，可以撤銷（把存之前的
// 內容寫回去）。對應 web/src/agentConfig.ts 的 useConfigDoc；同一個檔在總覽與那一頁共用同一份（由打開它們的頁面持有、
// 傳下去，網頁端靠 TanStack Query 的快取鍵）。存檔一次一個：連著改幾項時一項一項套在上一項存好的內容上，不會自己跟
// 自己衝突（`.claude/rules/web.md` 的「改了就存的頁面」）。
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../api/api.dart';
import '../logic/agent_files.dart';
import '../logic/agent_native.dart';
import 'auto_save.dart';

/// 一個設定檔怎麼讀、怎麼存（存好傳回新的版本）。
class DocSource {
  const DocSource({required this.load, required this.save, this.enabled = true});

  final Future<AgentFileOpened> Function() load;
  final Future<String> Function(String content, String etag) save;

  /// 不讀（沒有這個檔、舊的後端）。
  final bool enabled;
}

class ConfigDoc extends ChangeNotifier implements AutoSave {
  ConfigDoc(this.source, {this.onSaved}) {
    if (source.enabled) unawaited(reload());
  }

  final DocSource source;

  /// 存好之後（清單上的修改時間、總覽那一列跟著重讀）。
  final VoidCallback? onSaved;

  /// 讀到的原文與版本；還沒讀到是 null。
  AgentFileOpened? file;
  var loading = true;

  /// 讀不到的原因。
  String? loadError;
  @override
  var saving = false;

  /// 剛存好的時刻（毫秒，顯示「已保存」6 秒）。
  @override
  int? savedAt;

  /// 存不進去的原因。
  @override
  String? error;

  /// 存不進去的那一個修改（「重试」時照它再存一次）。只記讀取或寫入失敗的：修改本身丟錯（格式有误）再存一次也一樣，
  /// 撤銷失敗的也不重試。
  FutureOr<String> Function(String text)? _failed;
  @override
  bool get canRetry => error != null && _failed != null;
  var _editFailed = false;

  /// 存之前與存進去的內容：撤銷時檔案還是存進去的那樣才寫回去。
  ({String before, String after})? _undo;
  @override
  bool get canUndo => _undo != null;

  /// JSON 的設定檔讀出來的物件；讀不懂時是 null（不是 JSON 的檔不用）。
  JsonObject? get json => file == null ? null : parseSettings(file!.content);

  Future<void> _queue = Future.value();
  var _disposed = false;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// 重讀（在原文編輯器裡改過、別處改過）。
  Future<void> reload() async {
    if (!source.enabled) return;
    try {
      final opened = await source.load();
      file = opened;
      loadError = null;
    } on Object catch (failure) {
      loadError = '$failure';
    }
    loading = false;
    _notify();
  }

  /// 把一個修改套在最新的內容上存回去（存好了或不必存是 true）。修改丟錯（例如讀不懂）時照實寫出來、不存。
  Future<bool> write(FutureOr<String> Function(String text) edit) => _enqueue(() => _run(edit, false));

  /// settings.json 這類 JSON：照物件改。
  Future<bool> writeJson(JsonObject Function(JsonObject settings) edit) => write((text) {
    final settings = parseSettings(text);
    if (settings == null) throw const FormatException('设置文件格式有误，请在「原文」中修正');
    return settingsText(edit(settings));
  });

  /// 再存一次剛才存不進去的修改（套在最新的內容上）。
  @override
  Future<bool> retry() {
    final edit = _failed;
    if (edit == null) return Future.value(false);
    return write(edit);
  }

  /// 撤銷上一次存的（檔案之後又改過就不撤銷，照實寫）。
  @override
  void undo() {
    final saved = _undo;
    if (saved == null) return;
    unawaited(
      _enqueue(
        () => _run((text) {
          if (text != saved.after) throw const FormatException('之后又改过了，撤销不了');
          return saved.before;
        }, true),
      ),
    );
  }

  Future<bool> _enqueue(Future<bool> Function() job) {
    final next = _queue.then((_) => job());
    _queue = next.then((_) {}, onError: (_) {});
    return next;
  }

  String _message(Object failure) => failure is FormatException ? failure.message : '$failure';

  Future<bool> _run(FutureOr<String> Function(String text) edit, bool undoing) async {
    final ok = await _attempt(edit, undoing);
    _failed = ok || undoing || _editFailed ? null : edit;
    return ok;
  }

  Future<bool> _attempt(FutureOr<String> Function(String text) edit, bool undoing) async {
    saving = true;
    error = null;
    _editFailed = false;
    _notify();
    for (var attempt = 0; ; attempt++) {
      AgentFileOpened current;
      try {
        final cached = file;
        current = attempt == 0 && cached != null ? cached : await source.load();
        file = current;
      } on Object catch (failure) {
        saving = false;
        error = _message(failure);
        _notify();
        return false;
      }
      String next;
      try {
        // 結構化設定由後端轉換，仍放在同一個保存佇列內，版本衝突時才會以最新原文重套該項修改。
        next = await edit(current.content);
      } on Object catch (failure) {
        saving = false;
        _editFailed = true;
        error = _message(failure);
        _notify();
        return false;
      }
      if (next == current.content) {
        saving = false;
        _notify();
        return true;
      }
      try {
        final etag = await source.save(next, current.etag);
        file = current.saved(next, etag);
        saving = false;
        savedAt = DateTime.now().millisecondsSinceEpoch;
        _undo = undoing ? null : (before: current.content, after: next);
        _notify();
        onSaved?.call();
        return true;
      } on ApiError catch (failure) {
        // 在別處剛改過：重讀一次，把這一項套在新的內容上再存。
        if (failure.status == 409 && attempt == 0) continue;
        saving = false;
        error = failure.message;
        _notify();
        return false;
      } on Object catch (failure) {
        saving = false;
        error = _message(failure);
        _notify();
        return false;
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// 一疊頁面（「管理会话」的總覽與它推進去的幾頁）共用的設定檔：同一個鍵一份（網頁端同一個查詢鍵一份快取），
/// 最上層那一頁收起時一起收掉。
class DocCache {
  final _docs = <String, ConfigDoc>{};

  ConfigDoc get(String key, DocSource Function() source, {VoidCallback? onSaved}) =>
      _docs.putIfAbsent(key, () => ConfigDoc(source(), onSaved: onSaved));

  /// 在原文編輯器裡改了設定檔：每一頁讀的都重讀。
  void reloadAll() {
    for (final doc in _docs.values) {
      unawaited(doc.reload());
    }
  }

  void dispose() {
    for (final doc in _docs.values) {
      doc.dispose();
    }
    _docs.clear();
  }
}

/// 會話專案裡的一個設定檔（`/sessions/{id}/settings/{file}`）。
DocSource sessionDoc(Api api, String session, String file) => DocSource(
  load: () async => AgentFileOpened.fromJson(await api.get<Map<String, dynamic>>(sessionSettingsPath(session, file))),
  save: (content, etag) async {
    final result = await api.put<Map<String, dynamic>>(sessionSettingsPath(session, file), {
      'content': content,
      'etag': etag,
      'force': false,
    });
    return result['etag'] is String ? result['etag'] as String : '';
  },
);

/// CLI 自己的一個設定檔（`/agents/{id}/files/{file}`；會話所屬那台的，其他伺服器的經本機後端轉過去）。
DocSource agentDoc(Api api, String agent, String file) => DocSource(
  load: () async => AgentFileOpened.fromJson(await api.get<Map<String, dynamic>>(agentFilePath(agent, file))),
  save: (content, etag) async {
    final result = await api.put<Map<String, dynamic>>(agentFilePath(agent, file), {
      'content': content,
      'etag': etag,
      'force': false,
    });
    return result['etag'] is String ? result['etag'] as String : '';
  },
);
