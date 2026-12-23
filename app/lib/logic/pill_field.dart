// 輸入卡的輸入框裡的上傳小膠囊：草稿與輸入框裡的字互換。對應 web/src/pillDoc.ts（ProseMirror 的文件與草稿互換）。
// 草稿是純文字（送出、存草稿、插件看到的都是它，上傳引用是路徑本身）；輸入框裡每個上傳引用換成一個字元，畫成行內的小
// 膠囊（lib/pages/session/composer.dart）。一個引用一個字元，游標只能停在它前後、退格一次刪掉整個引用；字元用私用區的碼位，
// 同一個引用一直是同一個碼位：撤銷、重做、剪下再貼回輸入框都認得出是哪一個引用（不必比對前後的字）。
// 碼位放在 U+E900–U+EA4F：Nerd Font、Powerline 這類終端圖示字型用的是別的段落（從終端複製的字可能帶著它們）。
import 'composer.dart' show Pill, pillsFor, pillsOf;

/// 小膠囊用的碼位（含頭尾）。
const pillFirst = 0xE900;
const pillLast = 0xEA4F;

/// 草稿裡的位置與輸入框裡的位置互換、草稿與輸入框裡的字互換（每個輸入卡一份，記著哪個碼位是哪個引用）。
class PillCodes {
  final _codes = <String, int>{};
  final _refs = <int, String>{};
  var _next = pillFirst;

  /// 這個引用的碼位（第一次見到時給一個新的；用完一輪從頭換掉最早的）。
  int codeOf(String ref) {
    final known = _codes[ref];
    if (known != null) return known;
    final code = _next;
    _next = _next == pillLast ? pillFirst : _next + 1;
    final old = _refs[code];
    if (old != null) _codes.remove(old);
    _codes[ref] = code;
    _refs[code] = ref;
    return code;
  }

  /// 這個字元代表的引用；不是小膠囊時是 null。
  String? refOf(int code) => _refs[code];

  bool isPill(int code) => _refs.containsKey(code);

  /// 草稿 → 輸入框裡的字：每個上傳引用（[pillsOf] 認得的）換成它的碼位。
  String encode(String draft) {
    final pills = pillsOf(draft);
    if (pills.isEmpty) return draft;
    final out = StringBuffer();
    var at = 0;
    for (final pill in pills) {
      out
        ..write(draft.substring(at, pill.from))
        ..writeCharCode(codeOf(pill.ref));
      at = pill.to;
    }
    out.write(draft.substring(at));
    return out.toString();
  }

  /// 輸入框裡的字 → 草稿：小膠囊換回引用。
  String decode(String field) {
    if (!_hasPill(field)) return field;
    final out = StringBuffer();
    for (var i = 0; i < field.length; i++) {
      final code = field.codeUnitAt(i);
      final ref = _refs[code];
      if (ref != null) {
        out.write(ref);
      } else {
        out.writeCharCode(code);
      }
    }
    return out.toString();
  }

  bool _hasPill(String field) {
    for (var i = 0; i < field.length; i++) {
      if (_refs.containsKey(field.codeUnitAt(i))) return true;
    }
    return false;
  }

  /// 輸入框裡的位置 → 草稿裡的位置。
  int toDraft(String field, int offset) {
    final end = offset.clamp(0, field.length);
    var draft = 0;
    for (var i = 0; i < end; i++) {
      draft += _refs[field.codeUnitAt(i)]?.length ?? 1;
    }
    return draft + (offset - end);
  }

  /// 草稿裡的位置 → 輸入框裡的位置；落在引用中間的算到比較近的那一邊（一樣近時算前面）。
  int toField(String draft, int offset) {
    var shift = 0;
    for (final pill in pillsOf(draft)) {
      if (offset <= pill.from) break;
      if (offset < pill.to) {
        final before = offset - pill.from <= pill.to - offset;
        return pill.from - shift + (before ? 0 : 1);
      }
      shift += pill.ref.length - 1;
    }
    return offset - shift;
  }

  /// 輸入框裡的每顆小膠囊（照先後）：在輸入框裡的位置與它的名稱、在草稿裡的位置（圖片照第一次出現的順序寫「图片 N」）。
  List<({int index, Pill pill})> pillsIn(String field) {
    final found = <({int index, String ref, int from})>[];
    var draft = 0;
    for (var i = 0; i < field.length; i++) {
      final ref = _refs[field.codeUnitAt(i)];
      if (ref != null) found.add((index: i, ref: ref, from: draft));
      draft += ref?.length ?? 1;
    }
    final pills = pillsFor([for (final item in found) (ref: item.ref, from: item.from)]);
    return [for (final (n, item) in found.indexed) (index: item.index, pill: pills[n])];
  }
}
