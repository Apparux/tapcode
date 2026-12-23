// 標注草稿存在這台裝置（網頁端 web/src/feedbackDrafts.ts 與 PreviewFeedback.tsx 的 useFeedbackDraft）：說明、做的記號與截圖。
// 關掉標注、收起或關掉預覽、App 被系統收掉再打開都還在，送出後才清，三天沒動的自動清掉；依鍵分開（開發伺服器預覽是會話與連接埠，
// HTML 檔是 `file:<會話>:<路徑>`，見 logic/preview_feedback.dart）。網頁端文字放 localStorage、截圖放 IndexedDB；這裡文字放
// App 資料夾裡的 feedback-drafts.json（網頁版是 localStorage），截圖各放一個檔（base64，檔名照 feedback-drafts.json 記的編號）。
// 跟「记住此设备」無關（網頁端的忘記此設備也不清它）。記號找不找得到（live）不存：重新載入後要重新在頁面上找。
import 'dart:async';
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';

import '../logic/preview_feedback.dart';
import '../platform/platform.dart';

/// 一張截圖（網頁端 Draft 的 shot）：內容、檔名與型別；[auto] 是自動照的那時的記號（記號改了就重照），自己截的、上傳的、
/// 標過的、從這台裝置讀回來的沒有。
class FeedbackShot {
  const FeedbackShot(this.bytes, {this.name = 'preview.png', this.type = 'image/png', this.auto});

  final Uint8List bytes;
  final String name;
  final String type;
  final String? auto;
}

/// 一份草稿（PreviewFeedback.tsx 的 Draft）。
class FeedbackDraftData {
  const FeedbackDraftData({this.note = '', this.picks = const [], this.shot});

  static const empty = FeedbackDraftData();

  final String note;
  final List<Pick> picks;
  final FeedbackShot? shot;

  /// 有東西（說明、記號或截圖；網頁端的 filled）。
  bool get filled => note.trim().isNotEmpty || picks.isNotEmpty || shot != null;

  FeedbackDraftData copyWith({String? note, List<Pick>? picks, FeedbackShot? Function()? shot}) =>
      FeedbackDraftData(note: note ?? this.note, picks: picks ?? this.picks, shot: shot == null ? this.shot : shot());
}

/// 存著的草稿（App 打開以來的在記憶體裡，其他的從檔案讀回來）。
class FeedbackDrafts {
  FeedbackDrafts._(this._open);

  /// 這台裝置的那一份。
  static FeedbackDrafts shared = FeedbackDrafts._(openLocal);

  /// 測試用：不寫檔。
  FeedbackDrafts.memory() : _open = null;

  /// 測試用：檔案由 [open] 給（假的檔，量存進去的與過期的清掉）。
  @visibleForTesting
  FeedbackDrafts.files(Future<LocalFile> Function(String name) open) : _open = open;

  /// 測試換一份新的（每個測試從空的開始）。
  @visibleForTesting
  static void resetShared() => shared = FeedbackDrafts.memory();

  final Future<LocalFile> Function(String name)? _open;
  LocalFile? _index;

  /// 檔案裡的文字（說明與記號，含存的時刻）。
  final _texts = <String, ({String note, List<Pick> picks, int at})>{};

  /// 檔案裡的截圖：檔名的編號、檔名、型別、存的時刻。
  final _shots = <String, ({int id, String name, String type, int at})>{};
  var _nextShot = 1;

  /// 這一次打開 App 以來的草稿（網頁端 PreviewFeedback.tsx 的 drafts）。
  final _memory = <String, FeedbackDraftData>{};
  Future<void>? _loading;

  static const _indexName = 'feedback-drafts.json';
  static String _shotName(int id) => 'feedback-shot-$id.txt';

  /// 讀檔（第一次用時；順手清掉過期的，網頁端的 sweepText、sweepShots）。
  Future<void> load() => _loading ??= _read();

  Future<void> _read() async {
    final open = _open;
    if (open == null) return;
    try {
      final index = await open(_indexName);
      _index = index;
      final raw = index.read();
      final value = raw == null ? null : jsonDecode(raw);
      if (value is Map) {
        final now = clock.now().millisecondsSinceEpoch;
        final texts = value['texts'];
        if (texts is Map) {
          for (final MapEntry(:key, :value) in texts.entries) {
            if (key is! String || value is! Map || value['at'] is! num) continue;
            final at = (value['at'] as num).toInt();
            if (now - at > feedbackDraftTtl.inMilliseconds) continue;
            _texts[key] = (
              note: value['note'] is String ? value['note'] as String : '',
              picks: [
                for (final item in value['picks'] is List ? value['picks'] as List : const [])
                  if (Pick.of(item) case final pick?) pick.copyWith(),
              ],
              at: at,
            );
          }
        }
        final shots = value['shots'];
        if (shots is Map) {
          for (final MapEntry(:key, :value) in shots.entries) {
            if (key is! String || value is! Map || value['id'] is! num || value['at'] is! num) continue;
            final id = (value['id'] as num).toInt();
            if (id >= _nextShot) _nextShot = id + 1;
            final at = (value['at'] as num).toInt();
            if (now - at > feedbackDraftTtl.inMilliseconds) {
              // 過期的截圖檔清成空的（LocalFile 沒有刪除）。
              unawaited(_writeShot(id, ''));
              continue;
            }
            _shots[key] = (
              id: id,
              name: value['name'] is String ? value['name'] as String : 'preview.png',
              type: value['type'] is String ? value['type'] as String : 'image/png',
              at: at,
            );
          }
        }
        _save();
      }
    } catch (_) {
      // 讀不懂就當成沒有。
    }
  }

  /// 這一份草稿：這次改過的照記憶體裡的，其他的照檔案裡的文字（截圖要另外讀，見 [read]）；讀檔之前、沒有時是 null。
  FeedbackDraftData? peek(String key) {
    final kept = _memory[key];
    if (kept != null) return kept;
    final saved = _texts[key];
    if (saved == null) return null;
    final restored = FeedbackDraftData(note: saved.note, picks: saved.picks);
    _memory[key] = restored;
    return restored;
  }

  /// 讀好檔案再看：截圖從它的檔讀回來（記憶體裡沒有時，網頁端的 loadShot）。
  Future<FeedbackDraftData> read(String key) async {
    await load();
    final current = peek(key) ?? FeedbackDraftData.empty;
    if (current.shot != null) return current;
    final shot = await _readShot(key);
    if (shot == null) return current;
    final latest = _memory[key] ?? current;
    if (latest.shot != null) return latest;
    final next = latest.copyWith(shot: () => shot);
    _memory[key] = next;
    return next;
  }

  Future<FeedbackShot?> _readShot(String key) async {
    final saved = _shots[key];
    final open = _open;
    if (saved == null || open == null) return null;
    try {
      final text = (await open(_shotName(saved.id))).read();
      if (text == null || text.isEmpty) return null;
      return FeedbackShot(base64Decode(text), name: saved.name, type: saved.type);
    } catch (_) {
      return null;
    }
  }

  /// 改了草稿（網頁端 useFeedbackDraft 的 update）：記憶體裡馬上換；說明、記號改了寫進檔案（空的刪掉），截圖換了另外寫。
  void put(String key, FeedbackDraftData next) {
    final before = _memory[key] ?? peek(key) ?? FeedbackDraftData.empty;
    _memory[key] = next;
    final now = clock.now().millisecondsSinceEpoch;
    if (next.note != before.note || !identical(next.picks, before.picks)) {
      if (next.note.trim().isEmpty && next.picks.isEmpty) {
        _texts.remove(key);
      } else {
        _texts[key] = (note: next.note, picks: next.picks, at: now);
      }
      _save();
    }
    if (!identical(next.shot, before.shot)) unawaited(_putShot(key, next.shot, now));
  }

  /// 送出了、清空草稿（網頁端的 clear：文字與截圖都清掉）。
  void drop(String key) {
    _memory.remove(key);
    final hadText = _texts.remove(key) != null;
    final shot = _shots.remove(key);
    if (shot != null) unawaited(_writeShot(shot.id, ''));
    if (hadText || shot != null) _save();
  }

  Future<void> _putShot(String key, FeedbackShot? shot, int now) async {
    final old = _shots.remove(key);
    if (shot == null) {
      if (old != null) {
        unawaited(_writeShot(old.id, ''));
        _save();
      }
      return;
    }
    final id = old?.id ?? _nextShot++;
    _shots[key] = (id: id, name: shot.name, type: shot.type, at: now);
    _save();
    await _writeShot(id, base64Encode(shot.bytes));
  }

  Future<void> _writeShot(int id, String text) async {
    final open = _open;
    if (open == null) return;
    try {
      (await open(_shotName(id))).write(text);
    } catch (_) {
      // 存不了就只留在記憶體裡。
    }
  }

  void _save() {
    final index = _index;
    if (index == null) return;
    try {
      index.write(
        jsonEncode({
          'texts': {
            for (final MapEntry(:key, :value) in _texts.entries)
              key: {
                'note': value.note,
                'picks': [for (final pick in value.picks) pick.toSaved()],
                'at': value.at,
              },
          },
          'shots': {
            for (final MapEntry(:key, :value) in _shots.entries)
              key: {'id': value.id, 'name': value.name, 'type': value.type, 'at': value.at},
          },
        }),
      );
    } catch (_) {
      // 存不了（空間滿了）就只留在記憶體裡。
    }
  }
}

/// 一個預覽（或一個 HTML 檔）的標注草稿（網頁端 useFeedbackDraft 傳回的 draft、update、clear、filled）：畫面聽它重畫。
class FeedbackDraftHandle extends ChangeNotifier {
  FeedbackDraftHandle(this.key, {FeedbackDrafts? store}) : _store = store ?? FeedbackDrafts.shared {
    _draft = _store.peek(key) ?? FeedbackDraftData.empty;
    // 檔案還沒讀、截圖在另一個檔：讀好了換上（這段時間改過的照改過的，截圖沒有時才補上）。
    unawaited(
      _store.read(key).then((saved) {
        if (_disposed) return;
        final kept = _store.peek(key) ?? saved;
        if (!identical(kept, _draft)) {
          _draft = kept;
          notifyListeners();
        }
      }),
    );
  }

  final String key;
  final FeedbackDrafts _store;
  late FeedbackDraftData _draft;
  var _disposed = false;

  FeedbackDraftData get draft => _draft;

  bool get filled => _draft.filled;

  /// 改一部分（網頁端的 update：給新值或照現在的算）。
  void update(FeedbackDraftData Function(FeedbackDraftData current) change) {
    final next = change(_store.peek(key) ?? _draft);
    _draft = next;
    _store.put(key, next);
    if (!_disposed) notifyListeners();
  }

  /// 送出了、清空草稿。
  void clear() {
    _store.drop(key);
    _draft = FeedbackDraftData.empty;
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
