// 右側欄的 git 讀取與寫入。對應 web/src/git.ts 的 gitFetch、postGit、useGitRunner：錯誤帶著類型與 git 的原文（GitError），
// 介面才能依類型給下一步；寫入同一時間只做一個（busy 是正在做的操作），做完把後端回的新狀態交給 GitFeed，其他讀取
// （對比分支、diff、提交圖）照 GitFeed 的 revision 重讀。
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../api/api.dart';
import '../logic/git.dart';
import 'git_feed.dart';
import 'workspace.dart';

/// 會話的 git 路徑（`/sessions/<id>/git`）。
String gitBase(String session) => '/sessions/${Uri.encodeComponent(session)}/git';

/// 讀一個 git 接口；失敗時丟出 GitError。
Future<T> gitGet<T>(ServerSpace space, String path) async {
  try {
    return await space.api.get<T>(path, wait: const Duration(seconds: 30));
  } on ApiError catch (error) {
    throw GitError.fromBody(error.body, error.message);
  }
}

/// 讀一個可能尚未在舊版執行內核實作的 git 接口：HTTP 404/405 回傳 null，其餘錯誤照常丟出 GitError。
Future<T?> gitGetOrNullIfMissing<T>(ServerSpace space, String path) async {
  try {
    return await space.api.get<T>(path, wait: const Duration(seconds: 30));
  } on ApiError catch (error) {
    if (error.status == 404 || error.status == 405) return null;
    throw GitError.fromBody(error.body, error.message);
  }
}

class GitRunner extends ChangeNotifier {
  GitRunner(this.space, this.session, this.feed);

  final ServerSpace space;
  final String session;

  /// 做完之後換上新狀態的那一份（會話看不到時可能是 null）。
  GitFeed? feed;

  /// 正在做的操作（按鈕照它轉圈）；沒有是 null。
  String? busy;
  var _disposed = false;

  /// 送出一個寫入操作（[action] 是 [gitActions] 的鍵）；失敗時丟出 GitError。[label] 是轉圈的那一顆（預設是 action）。
  Future<GitDone> run(String action, [Map<String, Object?> body = const {}, String? label]) async {
    if (busy != null) throw const GitError('上一个 git 操作还没做完', GitErrorKind.locked);
    busy = label ?? action;
    notifyListeners();
    try {
      // 推送、拉取要連遠端，可能比一般請求久得多。
      final json = await space.api.post<Map<String, dynamic>>(
        '${gitBase(session)}/${gitActions[action]}',
        body,
        const Duration(minutes: 3),
      );
      final done = GitDone.fromJson(json);
      final feed = this.feed;
      feed?.settle(done.status);
      // 寫入成功、後端接著讀狀態逾時時不帶 status：另外重讀一次，不留著寫入前的清單。
      if (feed != null && done.status == null) unawaited(feed.refresh());
      return done;
    } on ApiError catch (error) {
      feed?.settle();
      throw GitError.fromBody(error.body, error.message);
    } finally {
      busy = null;
      if (!_disposed) notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
