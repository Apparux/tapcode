// 程式碼編輯器的上色結果：整份文件交給「代码高亮」插件的規則（plugins/code_highlight/highlight.dart，highlight.js）算出
// 一段一段的分類，記成照位置排好的幾段。打字時先照改動平移（改在某一段裡面的，那一段跟著長，不閃成沒有顏色），停手後
// 再整份重算。
import 'dart:typed_data';

import '../plugins/code_highlight/highlight.dart';

/// 上好色的幾段（位置照整份文件算）。
class CodeTokens {
  CodeTokens._(this._starts, this._ends, this._styles);

  static final empty = CodeTokens._(Int32List(0), Int32List(0), Uint8List(0));

  /// 插件切好的幾段（從頭接到尾）換成有顏色、斜體、粗體的那幾段。
  factory CodeTokens.fromRuns(List<HlRun> runs) {
    final starts = <int>[];
    final ends = <int>[];
    final styles = <int>[];
    var at = 0;
    for (final run in runs) {
      final style = _encode(run.kind, run.italic, run.bold);
      if (style != 0 && run.text.isNotEmpty) {
        if (ends.isNotEmpty && ends.last == at && styles.last == style) {
          ends[ends.length - 1] = at + run.text.length;
        } else {
          starts.add(at);
          ends.add(at + run.text.length);
          styles.add(style);
        }
      }
      at += run.text.length;
    }
    return CodeTokens._(Int32List.fromList(starts), Int32List.fromList(ends), Uint8List.fromList(styles));
  }

  final Int32List _starts;
  final Int32List _ends;
  final Uint8List _styles;

  int get length => _starts.length;

  static int _encode(HlKind? kind, bool italic, bool bold) =>
      (kind == null ? 0 : kind.index + 1) | (italic ? 0x10 : 0) | (bold ? 0x20 : 0);

  /// 第一個結尾在 [offset] 之後的那一段。
  int _firstEndingAfter(int offset) {
    var low = 0;
    var high = _ends.length;
    while (low < high) {
      final middle = (low + high) >> 1;
      if (_ends[middle] <= offset) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    return low;
  }

  /// [from]–[to] 之間的幾段（切在範圍裡）。
  List<({int start, int end, HlKind? kind, bool italic, bool bold})> within(int from, int to) {
    final out = <({int start, int end, HlKind? kind, bool italic, bool bold})>[];
    for (var index = _firstEndingAfter(from); index < _starts.length && _starts[index] < to; index++) {
      final style = _styles[index];
      final kind = style & 0x0f;
      out.add((
        start: _starts[index] < from ? from : _starts[index],
        end: _ends[index] > to ? to : _ends[index],
        kind: kind == 0 ? null : HlKind.values[kind - 1],
        italic: style & 0x10 != 0,
        bold: style & 0x20 != 0,
      ));
    }
    return out;
  }

  /// [offset] 那個字的分類（不在任何一段裡時是 null）。
  HlKind? kindAt(int offset) {
    final index = _firstEndingAfter(offset);
    if (index >= _starts.length || _starts[index] > offset) return null;
    final kind = _styles[index] & 0x0f;
    return kind == 0 ? null : HlKind.values[kind - 1];
  }

  /// 照一次改動（[start] 起刪掉 [removed] 個字、放進 [inserted] 個字）平移：改動前面的不動、後面的照差值平移；改在某一段
  /// 裡面的，那一段跟著長（新打的字先用那一段的顏色）；被刪掉的那幾段拿掉。
  CodeTokens shifted(int start, int removed, int inserted) {
    final delta = inserted - removed;
    final cut = start + removed;
    final starts = <int>[];
    final ends = <int>[];
    final styles = <int>[];
    for (var index = 0; index < _starts.length; index++) {
      var from = _starts[index];
      var to = _ends[index];
      if (to <= start) {
        // 整段在改動前面。
      } else if (from >= cut) {
        from += delta;
        to += delta;
      } else if (from < start) {
        // 改動從這一段裡面開始：這一段包住新打的字。
        to = to > cut ? to + delta : start + inserted;
      } else {
        // 這一段的開頭被刪掉了：剩下的部分接在新打的字後面。
        if (to <= cut) continue;
        from = start + inserted;
        to += delta;
      }
      if (to <= from) continue;
      starts.add(from);
      ends.add(to);
      styles.add(_styles[index]);
    }
    return CodeTokens._(Int32List.fromList(starts), Int32List.fromList(ends), Uint8List.fromList(styles));
  }
}
