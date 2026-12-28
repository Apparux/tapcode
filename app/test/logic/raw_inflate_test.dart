import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/raw_inflate.dart';
import 'package:tap_code/platform/socket.dart' show packedMark;

/// 模擬執行內核 `server/src/stream.rs` 的有狀態 sync-flush 訊框封裝器（0x5A + kind + uint32BE 長度 + raw deflate）。
class _StatefulDeflater {
  _StatefulDeflater({int level = 1}) : _filter = RawZLibFilter.deflateFilter(raw: true, level: level);

  final RawZLibFilter _filter;

  Uint8List packText(String text) => packBytes(utf8.encode(text), kind: 0);

  Uint8List packBytes(List<int> payload, {int kind = 1}) {
    final data = payload is Uint8List ? payload : Uint8List.fromList(payload);
    _filter.process(data, 0, data.length);
    final out = BytesBuilder(copy: false)
      ..addByte(packedMark)
      ..addByte(kind);
    final header = ByteData(4)..setUint32(0, data.length);
    out.add(header.buffer.asUint8List());
    for (
      List<int>? chunk = _filter.processed(flush: true, end: false);
      chunk != null;
      chunk = _filter.processed(flush: true, end: false)
    ) {
      out.add(chunk);
    }
    return out.takeBytes();
  }
}

/// 單訊框（BFINAL = 1，`ZLibEncoder(raw: true)`）封裝輔助。
Uint8List _packSingleFinal(List<int> payload, {required int kind, int level = 6}) {
  final raw = ZLibEncoder(raw: true, level: level).convert(payload);
  final out = BytesBuilder(copy: false)
    ..addByte(packedMark)
    ..addByte(kind)
    ..add((ByteData(4)..setUint32(0, payload.length)).buffer.asUint8List())
    ..add(raw);
  return out.takeBytes();
}

void main() {
  group('RawDeflateInflater', () {
    test('解開空訊息、短字串與單訊框 BFINAL 區塊（固定與動態 Huffman）', () {
      final deflater = _StatefulDeflater();
      final inflater = RawDeflateInflater();

      expect(inflater.inflate(deflater.packText('')), '');
      expect(inflater.inflate(deflater.packText('ok')), 'ok');
      expect(inflater.inflate(deflater.packText('会话已连接 · 终端 120×40 🚀')), '会话已连接 · 终端 120×40 🚀');
      expect(
        inflater.inflate(deflater.packBytes([0x11, 0, 0, 0, 0, 0, 0, 0, 1, 0x1b, 0x5b, 0x33, 0x32, 0x6d])),
        Uint8List.fromList([0x11, 0, 0, 0, 0, 0, 0, 0, 1, 0x1b, 0x5b, 0x33, 0x32, 0x6d]),
      );
      inflater.close();

      // 獨立 ZLibEncoder(raw: true) 產生的 BFINAL=1 單框也能解開。
      final singleInflater = RawDeflateInflater();
      expect(singleInflater.inflate(_packSingleFinal(utf8.encode('hello'), kind: 0, level: 1)), 'hello');
      final medium = utf8.encode('{"type":"attached","modes":"?2004h"}\n' * 120);
      expect(singleInflater.inflate(_packSingleFinal(medium, kind: 1, level: 9)), Uint8List.fromList(medium));
      singleInflater.close();
    });

    test('解開 1.5 MB 含中文與表情符號的大型 JSON 訊息', () {
      final deflater = _StatefulDeflater(level: 1);
      final inflater = RawDeflateInflater();

      final buf = StringBuffer('{"type":"transcript","items":[');
      var index = 0;
      while (buf.length < 1550000) {
        if (index > 0) buf.write(',');
        buf.write(
          '{"id":"turn-$index","role":"assistant","text":"第 $index 段编译输出：正在检查渲染树与滑动视窗，状态正常 ✅ — '
          'path=/srv/workspace/module_${index % 37}/view.dart","tokens":${128 + (index % 512)}}',
        );
        index++;
      }
      buf.write(']}');
      final largeJson = buf.toString();
      expect(utf8.encode(largeJson).length, greaterThan(1500000));

      final packed = deflater.packText(largeJson);
      expect(packed.length, lessThan(utf8.encode(largeJson).length ~/ 4));
      final decoded = inflater.inflate(packed);
      expect(decoded, largeJson);
      inflater.close();
    });

    test('跨多訊框維持 32 KiB 環形滑動字典並支援重疊 RLE 回溯', () {
      for (final level in [1, 6, 9]) {
        final deflater = _StatefulDeflater(level: level);
        final inflater = RawDeflateInflater();

        // 建立橫跨多個訊框、總量超過 256 KiB 的重複 ANSI 終端輸出，強制觸發 32 KiB 環形視窗回繞與跨框長距離回溯。
        final dictionarySeed = List<String>.generate(
          90,
          (i) =>
              '\x1b[38;5;${(i % 216) + 16}m[build ${i.toString().padLeft(3, '0')}] '
              'Compiling package:tap_code/pages/session/view_$i.dart (${'═' * ((i % 29) + 4)})\x1b[0m\r\n',
        ).join();

        final frames = <Uint8List>[
          utf8.encode(dictionarySeed),
          // 緊接重複前訊框末端與開頭區段，驗證跨訊框 32 KiB 內回溯。
          utf8.encode(dictionarySeed.substring(dictionarySeed.length ~/ 2) + '=' * 1024),
          // 連續推入多框使環形緩衝區多次繞過 32768 邊界。
          for (var round = 0; round < 16; round++)
            utf8.encode(
              '--- round $round ---\r\n'
              '${' ' * 300}\x1b[1;32m✓ passed\x1b[0m\r\n'
              '$dictionarySeed',
            ),
        ];

        for (final expected in frames) {
          final wire = deflater.packBytes(expected, kind: 1);
          final actual = inflater.inflate(wire) as Uint8List;
          expect(actual, expected, reason: 'level=$level 跨訊框滑動字典解碼須逐位元組相符');
        }
        inflater.close();
      }
    });

    test('不可壓縮隨機二進位資料（stored blocks）與壓縮訊框交錯解碼', () {
      final rng = Random(0x5A120);
      final deflater = _StatefulDeflater(level: 1);
      final inflater = RawDeflateInflater();

      // > 65535 位元組的不可壓縮隨機資料會迫使 deflate 拆成多個 Type 0 stored 區塊再接 sync-flush 空區塊。
      final randomA = Uint8List.fromList(List<int>.generate(90000, (_) => rng.nextInt(256)));
      final compressible = utf8.encode('交替出現的高重複終端狀態列 · 等待輸入\n' * 600);
      final randomB = Uint8List.fromList(List<int>.generate(70000, (_) => rng.nextInt(256)));

      expect(inflater.inflate(deflater.packBytes(randomA, kind: 1)), randomA);
      expect(inflater.inflate(deflater.packBytes(compressible, kind: 0)), utf8.decode(compressible));
      expect(inflater.inflate(deflater.packBytes(randomB, kind: 1)), randomB);
      // 再驗證解過 stored 區塊後，滑動字典仍能供後續訊框正確回溯。
      final tailSlice = Uint8List.sublistView(randomB, randomB.length - 12000);
      expect(inflater.inflate(deflater.packBytes(tailSlice, kind: 1)), tailSlice);

      inflater.close();
    });

    test('損壞或不完整的訊框皆拋出 FormatException，關閉後拒絕繼續解碼', () {
      // 1) 長度不足 6 位元組或開頭標記錯誤。
      expect(() => RawDeflateInflater().inflate(Uint8List.fromList([0x5a, 0, 0])), throwsFormatException);
      expect(() => RawDeflateInflater().inflate(Uint8List.fromList([0x11, 0, 0, 0, 0, 0])), throwsFormatException);

      // 2) 未知的 kind。
      expect(() => RawDeflateInflater().inflate(Uint8List.fromList([0x5a, 2, 0, 0, 0, 0])), throwsFormatException);

      // 3) 保留區塊型別 BTYPE = 3（binary 110 -> bfinal=0, btype=3）。
      expect(
        () => RawDeflateInflater().inflate(Uint8List.fromList([0x5a, 1, 0, 0, 0, 1, 0x06])),
        throwsFormatException,
      );

      // 4) Stored 區塊 LEN / NLEN 校驗不符。
      final badStored = Uint8List.fromList([0x5a, 1, 0, 0, 0, 1, 0x00, 0x01, 0x00, 0x00, 0x00, 0x41]);
      expect(() => RawDeflateInflater().inflate(badStored), throwsFormatException);

      // 5) 宣告長度與實際解出長度不符（過短／過長）或壓縮內容被截斷。
      final valid = _StatefulDeflater().packText('验证截断与长度失配' * 20);
      final truncated = Uint8List.sublistView(valid, 0, valid.length - 6);
      expect(() => RawDeflateInflater().inflate(truncated), throwsFormatException);

      final wrongShorterLen = Uint8List.fromList(valid);
      ByteData.sublistView(wrongShorterLen, 2, 6).setUint32(0, 4);
      expect(() => RawDeflateInflater().inflate(wrongShorterLen), throwsFormatException);

      final wrongLongerLen = Uint8List.fromList(valid);
      ByteData.sublistView(wrongLongerLen, 2, 6).setUint32(0, 99999);
      expect(() => RawDeflateInflater().inflate(wrongLongerLen), throwsFormatException);

      // 6) 跨訊框字典遺失（拿第二框直接餵給全新的解壓器，觸發回溯距離超出已填視窗）。
      final deflater = _StatefulDeflater(level: 6);
      final phrase = '跨框回溯字典參考內容 — Tap-Code WebSocket stream ' * 80;
      deflater.packText(phrase); // 第一框寫入壓縮端字典但故意不餵給 freshInflater
      final frame2 = deflater.packText(phrase);
      expect(() => RawDeflateInflater().inflate(frame2), throwsFormatException);

      // 7) close() 後呼叫 inflate 立即拋出 FormatException。
      final closedInflater = RawDeflateInflater()..close();
      expect(() => closedInflater.inflate(valid), throwsFormatException);
    });
  });
}
