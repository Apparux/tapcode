// 一個會話攢著的逐行評論（各處共用同一份：電腦的右側欄與手機的那一頁看到的一致）。對應 web/src/diffComments.ts 的
// useDiffComments、addComments、removeCommentsBy；存在這台裝置的偏好裡（沒有偏好可存時只記在記憶體裡）。
import 'package:flutter/foundation.dart';

import '../logic/diff_comments.dart';
import 'prefs.dart';

class DiffNotes extends ChangeNotifier {
  DiffNotes._(this._prefs, this.session)
    : _list = [for (final item in _prefs?.diffComments(session) ?? const <Object?>[]) ?DiffComment.fromJson(item)];

  static final _stores = <(Prefs?, String), DiffNotes>{};

  /// 這個會話的那一份（同一個偏好、同一個會話是同一份）。
  static DiffNotes of(Prefs? prefs, String session) => _stores[(prefs, session)] ??= DiffNotes._(prefs, session);

  final Prefs? _prefs;
  final String session;
  List<DiffComment> _list;

  List<DiffComment> get list => _list;

  void _update(List<DiffComment> next) {
    if (identical(next, _list)) return;
    _list = next;
    _prefs?.setDiffComments(session, [for (final item in next) item.toJson()]);
    notifyListeners();
  }

  void put(CommentDraft draft) => _update(putComment(_list, draft));

  /// 一次放進好幾條（交叉審查的意見）：同一行已經有的換掉。
  void addAll(Iterable<CommentDraft> drafts) => _update(drafts.fold(_list, putComment));

  void remove(String id) {
    if (_list.any((item) => item.id == id)) _update([..._list.where((item) => item.id != id)]);
  }

  /// 拿掉某個審查放進來的意見（交回原會話修了之後）。
  void removeBy(String by) {
    if (_list.any((item) => item.by == by)) _update([..._list.where((item) => item.by != by)]);
  }

  void clear() {
    if (_list.isNotEmpty) _update(const []);
  }
}
