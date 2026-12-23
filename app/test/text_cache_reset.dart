// 清除引擎的段落與字型快取（SkParagraph ParagraphCache）：
// SkParagraph 照文字與字型、字級、行高、字距記下排好的字，鍵裡沒有 half-leading（TextStyle 的 leadingDistribution），
// 同一程序內前一個測試（例如手機版）排過同一段字後，下一個測試（例如電腦版）排到同段字時基線可能差零點幾像素，造成整檔跑與
// 只跑部分項目時的截圖對不上。dart:ui 沒有清它的接口，登記字型（loadFontFromList）時引擎會清掉整份字型與段落的快取，
// 這裡每次登記同一個不含任何字的空字型。
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';

/// 只有 .notdef 的空字型（596 位元組，fontTools 的 FontBuilder 產生，不含任何字）。
final _emptyFont = base64Decode(
  'AAEAAAAKAIAAAwAgT1MvMkD2QTgAAAEoAAAAYGNtYXAADABGAAABjAAAACxnbHlmAAAAAAAAAbwAAAABaGVhZC2AYZgAAACsAAAANmhoZWEDIgEuAAAA5AAA'
  'ACRobXR4AfQAAAAAAYgAAAAEbG9jYQAAAAAAAAG4AAAABG1heHAAAgACAAABCAAAACBuYW1l2DyXYQAAAcAAAABvcG9zdAADAAAAAAIwAAAAJAABAAAAAQAA'
  'DeQmA18PPPUAAwPoAAAAAOc1EFwAAAAA5zUQXAAAAAAAAAAAAAAAAwACAAAAAAAAAAEAAAMg/zgAAAH0AAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAEAAAAB'
  'AAAAAAAAAAAAAgAAAAAAAAAAAAAAAAAAAAAAAwH0AZAABQAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAPz8/PwAA'
  'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAB9AAAAAAAAgAAAAMAAAAUAAMAAQAAABQABAAYAAAAAgACAAAAAP//AAD//wABAAAAAAAAAAAAAAAA'
  'AAQANgABAAAAAAABAAwAAAABAAAAAAACAAcADAADAAEECQABABgAEwADAAEECQACAA4AK1Rlc3RBbGxSZXNldFJlZ3VsYXIAVABlAHMAdABBAGwAbABSAGUA'
  'cwBlAHQAUgBlAGcAdQBsAGEAcgAAAgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAA=',
);

var _checked = false;

/// 清掉引擎的段落快取，並在每個程序首次呼叫時驗證登記字型確能清除快取。
Future<void> clearTextCaches() async {
  Future<void> clear() => ui.loadFontFromList(_emptyFont, fontFamily: 'TestAllReset');
  if (!_checked) {
    _checked = true;
    // 每個程序確認一次清得掉（引擎換版後登記字型不再清快取時，這裡失敗，不讓截圖又一個一個對不上）：清過的快取裡先照
    // even 排，清掉再照 proportional 排，基線要跟一開始照 proportional 排的一樣。
    double baseline(TextLeadingDistribution leading) {
      final painter = TextPainter(
        text: TextSpan(
          text: 'TestAllReset',
          style: TextStyle(fontFamily: 'Inter', fontSize: 10, height: 3, leadingDistribution: leading),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      final baseline = painter.computeDistanceToActualBaseline(TextBaseline.alphabetic);
      painter.dispose();
      return baseline;
    }

    await clear();
    final fresh = baseline(TextLeadingDistribution.proportional);
    await clear();
    final even = baseline(TextLeadingDistribution.even);
    await clear();
    final again = baseline(TextLeadingDistribution.proportional);
    if (even == fresh || again != fresh) {
      throw StateError('登記字型沒有清掉引擎的段落快取（$fresh、$even、$again），見 test/text_cache_reset.dart 的 clearTextCaches');
    }
  }
  await clear();
}
