// 會話目錄的 git 狀態（分支、改動的檔案、領先落後）：看得到這個會話時，CLI 改了檔案、或 .git 裡有變化
// （提交、暫存、切分支），後端就重讀並從事件連線送來（follow {id, git: true}），不輪詢。推送一直沒來
// （事件連線還沒連上、舊的後端）時用一般請求讀一次。對應 web/src/git.ts 的 useGitStatus 與 transcriptFeed.ts 的 followGit。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'workspace.dart';

/// 每台伺服器、每個路徑最後一次讀到的 git 狀態：看不見的會話會丟掉它的 [GitFeed]，再看到時重建，新的那份在推送或讀取
/// 回來之前是 null。狀態列照這一份沿用上一次確定的分支或資料夾，避免在重新載入空檔閃爍成資料夾名稱。
/// 只留最近的 [_knownLimit] 個路徑。
final _known = Expando<Map<String, Map<String, dynamic>>>('git-known');
const _knownLimit = 200;

class GitFeed extends ChangeNotifier {
  GitFeed(this.space, String session) : projectId = null, _session = session {
    space.listen(_message);
    space.onReady(_follow);
    _follow();
    _fallback = Timer(const Duration(seconds: 2), _fetch);
  }

  /// 專案目錄的 git 狀態（團隊頁使用，不依賴某個會話）：直接請求 `/projects/{id}/git`，
  /// 若同時提供執行於專案根目錄的會話 [session]，亦會訂閱即時推送並在變更時同步刷新。
  GitFeed.project(this.space, String this.projectId, {String? session}) : _session = session ?? '' {
    space.listen(_message);
    space.onReady(_follow);
    if (_session.isNotEmpty) _follow();
    unawaited(_fetch());
  }

  final ServerSpace space;
  final String? projectId;
  String _session;

  String get session => _session;

  String get _statusPath => projectId != null
      ? '/projects/${Uri.encodeComponent(projectId!)}/git'
      : '/sessions/${Uri.encodeComponent(_session)}/git';

  /// 專案模式下動態接上或更換專案根目錄會話以接收即時推送。
  void attachSession(String? next) {
    if (_closed || projectId == null) return;
    final target = next ?? '';
    if (target == _session) return;
    if (_session.isNotEmpty) space.send({'type': 'unfollow', 'id': _session, 'git': true});
    _session = target;
    if (_session.isNotEmpty) _follow();
  }

  /// 後端給的 git 狀態（web/src/git.ts 的 GitStatus）；還沒拿到是 null。
  Map<String, dynamic>? get status => _status;
  set status(Map<String, dynamic>? value) {
    _status = value;
    if (value == null) return;
    _failed = false;
    final known = _known[space] ??= {};
    known.remove(_statusPath);
    known[_statusPath] = value;
    if (known.length > _knownLimit) known.remove(known.keys.first);
  }

  Map<String, dynamic>? _status;

  /// 這一份還沒拿到時，沿用同一台伺服器、同一個路徑上一次讀到的（重建、重新連線、讀取失敗之後）。都沒有時：讀取失敗過
  /// （後端 git 逾時或倉庫損壞時回錯誤）當成不是倉庫，狀態列畫資料夾；還在等第一次的結果時是 null，分支與資料夾
  /// 都不畫。只給畫面沿用，寫入操作與比對仍以 [status] 為準。
  Map<String, dynamic>? get known => remembered ?? (_failed ? const {'repo': false, 'files': <Object>[]} : null);

  /// 這一份，或同一台、同一個路徑上一次讀到的；讀取失敗時的退路（當成不是倉庫）不算。右側欄「改动」用它：有上一次的
  /// 就照樣列出來（另外寫讀不到最新的），沒有時顯示錯誤與「重试」。
  Map<String, dynamic>? get remembered => _status ?? _known[space]?[_statusPath];

  /// 讀取失敗過，而且之後還沒讀到。
  bool get failed => _failed;
  var _failed = false;

  /// 狀態變過幾次（推送來的內容不同、寫入操作之後）：右側欄的對比分支、diff、提交圖照它重讀（網頁端改動一變就讓其他 git
  /// 查詢失效重讀）。
  var revision = 0;

  /// 正在重讀（右側欄「改动」的「重新读取」轉圈）。
  var loading = false;

  /// 讀不到 git 狀態的原因（「重新读取」失敗時寫在右側欄）。
  String? error;
  Timer? _fallback;
  var _closed = false;

  void _follow() {
    if (!_closed && _session.isNotEmpty) space.send({'type': 'follow', 'id': _session, 'git': true});
  }

  void _message(Map<String, dynamic> message) {
    if (_closed || _session.isEmpty || message['type'] != 'git' || message['id'] != _session) return;
    final value = message['status'];
    if (value is! Map) return;
    _fallback?.cancel();
    final next = value.cast<String, dynamic>();
    if (status == null || !_same(status!, next)) revision++;
    status = next;
    error = null;
    notifyListeners();
  }

  static bool _same(Map<String, dynamic> a, Map<String, dynamic> b) => jsonEncode(a) == jsonEncode(b);

  /// 寫入操作之後（網頁端的 settleGit）：換上後端回傳的新狀態；沒有時只讓其他讀取重讀。
  void settle([Map<String, dynamic>? next]) {
    if (_closed) return;
    if (next != null) {
      status = next;
      // 拿到新的狀態：之前讀取失敗的原因不再適用（「改动」照 error 判斷是不是沿用舊的）。
      error = null;
    }
    revision++;
    notifyListeners();
  }

  /// 使用者按「重新读取」（網頁端的 refreshGit）：git 狀態平常靠推送更新，這裡直接重讀一次；其他讀取跟著重讀。
  Future<void> refresh() async {
    if (_closed) return;
    loading = true;
    notifyListeners();
    try {
      final value = await space.api.get<Map<String, dynamic>>(_statusPath);
      if (_closed) return;
      status = value;
      error = null;
    } catch (failure) {
      if (_closed) return;
      error = '$failure';
      _failed = true;
    } finally {
      if (!_closed) {
        loading = false;
        revision++;
        notifyListeners();
      }
    }
  }

  Future<void> _fetch() async {
    if (_closed || (projectId == null && status != null)) return;
    try {
      final value = await space.api.get<Map<String, dynamic>>(_statusPath);
      if (_closed || (projectId == null && status != null)) return;
      if (status == null || !_same(status!, value)) revision++;
      status = value;
      error = null;
      notifyListeners();
    } catch (failure) {
      // 讀不到（後端只在確定不是倉庫時回 repo: false，其他失敗回錯誤）：有上一次的就沿用，沒有時狀態列寫資料夾的名稱；
      // 右側欄「改动」照 [error] 寫原因與「重试」，不一直停在「正在读取」。
      if (_closed) return;
      _failed = true;
      error = '$failure';
      notifyListeners();
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _fallback?.cancel();
    space.unlisten(_message);
    space.offReady(_follow);
    if (_session.isNotEmpty) space.send({'type': 'unfollow', 'id': _session, 'git': true});
  }

  @override
  void dispose() {
    close();
    super.dispose();
  }
}
