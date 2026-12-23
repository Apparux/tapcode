// 交叉審查做完了寫了什麼、意見處理到哪裡（各處共用同一份：審查那一列與被審查的任務那一列同時看得到）。對應
// web/src/crossReview.ts 的 useReviewOutcome（做完了才讀那段對話，又被要求再看一次時跟著重讀）、useReviewMark、
// useApplyFindings（意見放進被審查的會話「改动」裡的評論，每次審查一次）與 markSent（交回去修了，評論裡這次的意見拿掉）。
import 'package:flutter/foundation.dart';

import '../api/api.dart';
import '../api/models.dart';
import '../logic/cross_review.dart';
import 'diff_notes.dart';
import 'prefs.dart';
import 'workspace.dart';

/// 審查寫了什麼：照「哪一次審查、CLI 這次空下來的時刻、會話的狀態」記一份，做完了才讀；讀完通知聽著的畫面。
class ReviewOutcomes extends ChangeNotifier {
  ReviewOutcomes._();

  static final instance = ReviewOutcomes._();

  final _results = <String, ReviewOutcome>{};

  /// 測試用：清掉讀過的結果。
  @visibleForTesting
  void clear() => _results.clear();

  static String _key(Session review) => '${review.id}\n${review.cli?.since ?? 0}\n${review.status}';

  /// 這次審查讀到的結論；還沒做完是 null（不讀）。第一次問時開始讀（讀的期間是 loading）。
  ReviewOutcome? of(ServerSpace space, Session review) {
    if (!reviewDone(review)) return null;
    final key = _key(review);
    final known = _results[key];
    if (known != null) return known;
    const loading = (loading: true, failed: false, findings: <Finding>[], clean: false);
    _results[key] = loading;
    _read(space, review.id, key);
    return loading;
  }

  Future<void> _read(ServerSpace space, String id, String key) async {
    ReviewOutcome result;
    try {
      final page = await space.api.get<Map<String, dynamic>>('/sessions/${Uri.encodeComponent(id)}/transcript');
      final events = page['events'];
      final read = readReview(reviewText(events is List ? events : const []));
      result = (loading: false, failed: false, findings: read.findings, clean: read.clean);
    } on ApiError {
      result = (loading: false, failed: true, findings: const <Finding>[], clean: false);
    } catch (_) {
      result = (loading: false, failed: true, findings: const <Finding>[], clean: false);
    }
    _results[key] = result;
    notifyListeners();
  }
}

/// 意見處理到哪裡（這台裝置，網頁端的 ReviewMark）：存在偏好裡，沒有偏好可存時只記在記憶體裡。
class ReviewMarks extends ChangeNotifier {
  ReviewMarks._(this._prefs) : _marks = _prefs?.reviewMarks ?? {};

  static final _stores = <Prefs?, ReviewMarks>{};

  static ReviewMarks of(Prefs? prefs) => _stores[prefs] ??= ReviewMarks._(prefs);

  /// 測試用：清掉記憶體裡的那一份。
  @visibleForTesting
  static void reset() => _stores.clear();

  final Prefs? _prefs;
  Map<String, String> _marks;

  ReviewMark? markOf(String id) => switch (_marks[id]) {
    'applied' => ReviewMark.applied,
    'sent' => ReviewMark.sent,
    _ => null,
  };

  void mark(String id, ReviewMark value) {
    if (_marks[id] == value.name) return;
    _marks = {..._marks, id: value.name};
    _prefs?.reviewMarks = _marks;
    notifyListeners();
  }

  /// 審查做完了：意見放進被審查的會話（現在是 [target]，恢復過的換了 ID）「改动」裡的評論，每次審查一次。
  void apply(Session review, List<Finding> findings, String target, [List<Map<String, dynamic>> agents = const []]) {
    if (markOf(review.id) != null) return;
    DiffNotes.of(_prefs, target).addAll(findingComments(findings, reviewLabel(review, agents)));
    mark(review.id, ReviewMark.applied);
  }

  /// 交回去修了：記下來，評論裡這次審查的意見拿掉（已經寫進那句話了）。
  void sent(Session review, String target, [List<Map<String, dynamic>> agents = const []]) {
    DiffNotes.of(_prefs, target).removeBy(reviewLabel(review, agents));
    mark(review.id, ReviewMark.sent);
  }
}
