// 純 Dart 的有狀態 raw deflate 解壓縮器（RFC 1951），供網頁版同步解開執行內核的 0x5A WebSocket 壓縮訊框。
// 一條連線共用一個實例與 32 KiB 滑動字典（跨訊框 sync flush 回溯），位元運算全程限制在 24 位元正整數內，
// 確保 dart2js（32 位元位元運算）與 dart2wasm／原生 VM 行為完全一致。
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import '../platform/socket.dart' show Inflater, packedMark;

const int _windowSize = 32768;
const int _windowMask = _windowSize - 1;
const int _rootBits = 9;
const int _subtableFlag = 0x1000000;

/// 8 位元反轉表（將 MSB-first 的 canonical Huffman 碼轉為 LSB-first 串流索引）。
final Uint8List _rev8 = _buildRev8();

Uint8List _buildRev8() {
  final table = Uint8List(256);
  for (var i = 0; i < 256; i++) {
    var v = i;
    var r = 0;
    for (var b = 0; b < 8; b++) {
      r = (r << 1) | (v & 1);
      v >>= 1;
    }
    table[i] = r;
  }
  return table;
}

/// 長度碼 257..285 的基準長度與額外位元數（RFC 1951 §3.2.5）。
const List<int> _lenBase = [
  3, 4, 5, 6, 7, 8, 9, 10, // 257..264
  11, 13, 15, 17, // 265..268
  19, 23, 27, 31, // 269..272
  35, 43, 51, 59, // 273..276
  67, 83, 99, 115, // 277..280
  131, 163, 195, 227, // 281..284
  258, // 285
];

const List<int> _lenExtra = [
  0, 0, 0, 0, 0, 0, 0, 0, // 257..264
  1, 1, 1, 1, // 265..268
  2, 2, 2, 2, // 269..272
  3, 3, 3, 3, // 273..276
  4, 4, 4, 4, // 277..280
  5, 5, 5, 5, // 281..284
  0, // 285
];

/// 距離碼 0..29 的基準距離與額外位元數（RFC 1951 §3.2.5）。
const List<int> _distBase = [
  1, 2, 3, 4, // 0..3
  5, 7, // 4..5
  9, 13, // 6..7
  17, 25, // 8..9
  33, 49, // 10..11
  65, 97, // 12..13
  129, 193, // 14..15
  257, 385, // 16..17
  513, 769, // 18..19
  1025, 1537, // 20..21
  2049, 3073, // 22..23
  4097, 6145, // 24..25
  8193, 12289, // 26..27
  16385, 24577, // 28..29
];

const List<int> _distExtra = [
  0, 0, 0, 0, // 0..3
  1, 1, // 4..5
  2, 2, // 6..7
  3, 3, // 8..9
  4, 4, // 10..11
  5, 5, // 12..13
  6, 6, // 14..15
  7, 7, // 16..17
  8, 8, // 18..19
  9, 9, // 20..21
  10, 10, // 22..23
  11, 11, // 24..25
  12, 12, // 26..27
  13, 13, // 28..29
];

/// 動態區塊碼長表（HCLEN）的讀取順序（RFC 1951 §3.2.7）。
const List<int> _codeLengthOrder = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15];

class _HuffmanTable {
  const _HuffmanTable(this.table, this.rootMask);

  static final _HuffmanTable empty = _HuffmanTable(Int32List(1), 0);

  final Int32List table;
  final int rootMask;
}

class RawDeflateInflater implements Inflater {
  Uint8List _window = Uint8List(_windowSize);
  int _winPos = 0;
  int _winFilled = 0;

  // 位元緩衝：始終保持 0 <= _bitCount <= 22，確保任何位移與遮罩皆為 24 位元以內的非負整數。
  int _bitBuf = 0;
  int _bitCount = 0;

  Uint8List _src = Uint8List(0);
  int _srcPos = 0;
  int _srcEnd = 0;
  bool _closed = false;

  late final _HuffmanTable _fixedLitTable = _buildFixedLitTable();
  late final _HuffmanTable _fixedDistTable = _buildFixedDistTable();

  // 複用動態 Huffman 長度工作陣列，避免每個動態區塊重覆配置。
  final Uint8List _clLengths = Uint8List(19);
  final Uint8List _dynLengths = Uint8List(320);

  @override
  Object inflate(Uint8List frame) {
    if (_closed) throw const FormatException('压缩串流已关闭');
    if (frame.length < 6 || frame[0] != packedMark) {
      throw const FormatException('压缩的消息不完整');
    }
    final kind = frame[1];
    if (kind != 0 && kind != 1) {
      throw const FormatException('未知的压缩消息类型');
    }
    final expectedLength = ByteData.sublistView(frame, 2, 6).getUint32(0);
    final out = Uint8List(expectedLength);

    _src = frame;
    _srcPos = 6;
    _srcEnd = frame.length;

    var outPos = 0;
    var sawFinal = false;

    try {
      while (!sawFinal && (outPos < expectedLength || (_srcEnd - _srcPos) * 8 + _bitCount > 0)) {
        final bfinal = _readBits(1);
        final btype = _readBits(2);
        if (bfinal == 1) sawFinal = true;

        if (btype == 0) {
          outPos = _inflateStored(out, outPos, expectedLength);
        } else if (btype == 1) {
          outPos = _inflateCompressed(out, outPos, expectedLength, _fixedLitTable, _fixedDistTable);
        } else if (btype == 2) {
          final (litTable, distTable) = _readDynamicTables();
          outPos = _inflateCompressed(out, outPos, expectedLength, litTable, distTable);
        } else {
          throw const FormatException('无效的压缩区块类型');
        }
      }

      if (outPos != expectedLength) {
        throw const FormatException('压缩串流长度不符');
      }
      if (sawFinal) {
        // BFINAL 區塊結束後僅允許當前最後一個位元組內剩餘 0..7 個對齊填補位元。
        if ((_srcEnd - _srcPos) * 8 + _bitCount >= 8) {
          throw const FormatException('压缩串流尾部多余数据');
        }
        _bitBuf = 0;
        _bitCount = 0;
      } else if (_srcPos != _srcEnd || _bitCount != 0) {
        throw const FormatException('压缩串流未对齐结束');
      }
    } finally {
      _src = Uint8List(0);
      _srcPos = 0;
      _srcEnd = 0;
    }

    _appendToWindow(out);
    return kind == 0 ? utf8.decode(out) : out;
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _window = Uint8List(0);
    _winPos = 0;
    _winFilled = 0;
    _bitBuf = 0;
    _bitCount = 0;
  }

  int _readBits(int n) {
    if (n == 0) return 0;
    while (_bitCount < n) {
      if (_srcPos >= _srcEnd) throw const FormatException('压缩串流中断');
      _bitBuf |= (_src[_srcPos++] << _bitCount);
      _bitCount += 8;
    }
    final value = _bitBuf & ((1 << n) - 1);
    _bitBuf >>= n;
    _bitCount -= n;
    return value;
  }

  int _readAlignedByte() {
    if (_bitCount >= 8) {
      final b = _bitBuf & 0xFF;
      _bitBuf >>= 8;
      _bitCount -= 8;
      return b;
    }
    if (_srcPos >= _srcEnd) throw const FormatException('压缩串流中断');
    return _src[_srcPos++];
  }

  int _decodeSymbol(_HuffmanTable h) {
    while (_bitCount < 15 && _srcPos < _srcEnd) {
      _bitBuf |= (_src[_srcPos++] << _bitCount);
      _bitCount += 8;
    }
    var entry = h.table[_bitBuf & h.rootMask];
    if ((entry & _subtableFlag) != 0) {
      final subOffset = (entry >> 4) & 0xFFFFF;
      final subMask = (1 << (entry & 0xF)) - 1;
      entry = h.table[subOffset + ((_bitBuf >> _rootBits) & subMask)];
    }
    if (entry == 0) throw const FormatException('无效的压缩编码');
    final len = entry & 0x1F;
    if (_bitCount < len) throw const FormatException('压缩串流中断');
    _bitBuf >>= len;
    _bitCount -= len;
    return entry >> 5;
  }

  int _inflateStored(Uint8List out, int outPos, int expectedLength) {
    final skip = _bitCount & 7;
    if (skip > 0) {
      _bitBuf >>= skip;
      _bitCount -= skip;
    }
    final b0 = _readAlignedByte();
    final b1 = _readAlignedByte();
    final b2 = _readAlignedByte();
    final b3 = _readAlignedByte();
    final len = b0 | (b1 << 8);
    final nlen = b2 | (b3 << 8);
    if ((len ^ nlen) != 0xFFFF) {
      throw const FormatException('压缩数据校验失败');
    }
    if (_srcPos + len > _srcEnd) {
      throw const FormatException('压缩串流中断');
    }
    if (outPos + len > expectedLength) {
      throw const FormatException('压缩数据超出预期长度');
    }
    if (len > 0) {
      out.setRange(outPos, outPos + len, _src, _srcPos);
      _srcPos += len;
      outPos += len;
    }
    return outPos;
  }

  int _inflateCompressed(
    Uint8List out,
    int outPos,
    int expectedLength,
    _HuffmanTable litTable,
    _HuffmanTable distTable,
  ) {
    while (true) {
      final sym = _decodeSymbol(litTable);
      if (sym < 256) {
        if (outPos >= expectedLength) {
          throw const FormatException('压缩数据超出预期长度');
        }
        out[outPos++] = sym;
      } else if (sym == 256) {
        return outPos;
      } else if (sym <= 285) {
        final lenIdx = sym - 257;
        final copyLen = _lenBase[lenIdx] + _readBits(_lenExtra[lenIdx]);
        if (outPos + copyLen > expectedLength) {
          throw const FormatException('压缩数据超出预期长度');
        }
        final distSym = _decodeSymbol(distTable);
        if (distSym >= 30) {
          throw const FormatException('无效的压缩距离');
        }
        final distance = _distBase[distSym] + _readBits(_distExtra[distSym]);
        if (distance <= 0 || distance > _windowSize || distance > _winFilled + outPos) {
          throw const FormatException('压缩回溯距离越界');
        }

        if (distance <= outPos) {
          final srcIdx = outPos - distance;
          if (distance >= copyLen) {
            out.setRange(outPos, outPos + copyLen, out, srcIdx);
          } else if (distance == 1) {
            out.fillRange(outPos, outPos + copyLen, out[srcIdx]);
          } else {
            for (var i = 0; i < copyLen; i++) {
              out[outPos + i] = out[srcIdx + i];
            }
          }
          outPos += copyLen;
        } else {
          final fromWin = distance - outPos;
          final winCopy = math.min(copyLen, fromWin);
          final wIdx = (_winPos + _windowSize - fromWin) & _windowMask;
          final first = math.min(winCopy, _windowSize - wIdx);
          out.setRange(outPos, outPos + first, _window, wIdx);
          if (winCopy > first) {
            out.setRange(outPos + first, outPos + winCopy, _window, 0);
          }
          outPos += winCopy;
          final rem = copyLen - winCopy;
          if (rem > 0) {
            // 剩餘部分跨過視窗邊界接上本訊框開頭剛解出的位元組（此時 outPos == distance）。
            for (var i = 0; i < rem; i++) {
              out[outPos + i] = out[i];
            }
            outPos += rem;
          }
        }
      } else {
        throw const FormatException('无效的压缩符号');
      }
    }
  }

  (_HuffmanTable, _HuffmanTable) _readDynamicTables() {
    final hlit = _readBits(5) + 257;
    final hdist = _readBits(5) + 1;
    final hclen = _readBits(4) + 4;
    if (hlit > 286 || hdist > 30) {
      throw const FormatException('无效的动态编码表参数');
    }

    _clLengths.fillRange(0, 19, 0);
    for (var i = 0; i < hclen; i++) {
      _clLengths[_codeLengthOrder[i]] = _readBits(3);
    }
    final clTable = _buildTable(_clLengths, 0, 19);

    final total = hlit + hdist;
    _dynLengths.fillRange(0, total, 0);
    var idx = 0;
    while (idx < total) {
      final sym = _decodeSymbol(clTable);
      if (sym < 16) {
        _dynLengths[idx++] = sym;
      } else if (sym == 16) {
        if (idx == 0) throw const FormatException('无效的编码长度重复');
        final rep = 3 + _readBits(2);
        if (idx + rep > total) throw const FormatException('编码长度超出范围');
        final prev = _dynLengths[idx - 1];
        _dynLengths.fillRange(idx, idx + rep, prev);
        idx += rep;
      } else if (sym == 17) {
        final rep = 3 + _readBits(3);
        if (idx + rep > total) throw const FormatException('编码长度超出范围');
        _dynLengths.fillRange(idx, idx + rep, 0);
        idx += rep;
      } else if (sym == 18) {
        final rep = 11 + _readBits(7);
        if (idx + rep > total) throw const FormatException('编码长度超出范围');
        _dynLengths.fillRange(idx, idx + rep, 0);
        idx += rep;
      } else {
        throw const FormatException('无效的编码长度符号');
      }
    }

    if (_dynLengths[256] == 0) {
      throw const FormatException('缺少区块结束符号');
    }

    final litTable = _buildTable(_dynLengths, 0, hlit);
    final distTable = _buildTable(_dynLengths, hlit, hdist);
    return (litTable, distTable);
  }

  void _appendToWindow(Uint8List out) {
    final n = out.length;
    if (n >= _windowSize) {
      _window.setRange(0, _windowSize, out, n - _windowSize);
      _winPos = 0;
      _winFilled = _windowSize;
    } else if (n > 0) {
      final first = math.min(n, _windowSize - _winPos);
      _window.setRange(_winPos, _winPos + first, out, 0);
      if (n > first) {
        _window.setRange(0, n - first, out, first);
      }
      _winPos = (_winPos + n) & _windowMask;
      _winFilled = math.min(_windowSize, _winFilled + n);
    }
  }

  static _HuffmanTable _buildFixedLitTable() {
    final lengths = Uint8List(288);
    lengths.fillRange(0, 144, 8);
    lengths.fillRange(144, 256, 9);
    lengths.fillRange(256, 280, 7);
    lengths.fillRange(280, 288, 8);
    return _buildTable(lengths, 0, 288);
  }

  static _HuffmanTable _buildFixedDistTable() {
    final lengths = Uint8List(32)..fillRange(0, 32, 5);
    return _buildTable(lengths, 0, 32);
  }

  static int _reverseBits(int code, int len) {
    final r16 = (_rev8[code & 0xFF] << 8) | _rev8[(code >> 8) & 0xFF];
    return r16 >> (16 - len);
  }

  static _HuffmanTable _buildTable(Uint8List lengths, int offset, int count) {
    final blCount = Int32List(16);
    var maxLen = 0;
    var totalCodes = 0;
    for (var i = 0; i < count; i++) {
      final len = lengths[offset + i];
      if (len > 0) {
        if (len > 15) throw const FormatException('压缩编码长度越界');
        blCount[len]++;
        totalCodes++;
        if (len > maxLen) maxLen = len;
      }
    }
    if (totalCodes == 0) return _HuffmanTable.empty;

    var left = 1;
    for (var bits = 1; bits <= maxLen; bits++) {
      left = (left << 1) - blCount[bits];
      if (left < 0) throw const FormatException('压缩编码表溢出');
    }
    if (left > 0 && !(totalCodes == 1 && maxLen == 1)) {
      throw const FormatException('压缩编码表不完整');
    }

    final nextCode = Int32List(16);
    var code = 0;
    for (var bits = 1; bits <= maxLen; bits++) {
      code = (code + blCount[bits - 1]) << 1;
      nextCode[bits] = code;
    }

    final rootBits = maxLen <= _rootBits ? maxLen : _rootBits;
    final rootSize = 1 << rootBits;

    if (maxLen <= _rootBits) {
      final table = Int32List(rootSize);
      for (var s = 0; s < count; s++) {
        final len = lengths[offset + s];
        if (len == 0) continue;
        final rev = _reverseBits(nextCode[len]++, len);
        final entry = (s << 5) | len;
        final step = 1 << len;
        for (var idx = rev; idx < rootSize; idx += step) {
          table[idx] = entry;
        }
      }
      return _HuffmanTable(table, rootSize - 1);
    }

    final revs = Int32List(count);
    final subBits = Uint8List(rootSize);
    for (var s = 0; s < count; s++) {
      final len = lengths[offset + s];
      if (len == 0) continue;
      final rev = _reverseBits(nextCode[len]++, len);
      revs[s] = rev;
      if (len > _rootBits) {
        final low = rev & (rootSize - 1);
        final extra = len - _rootBits;
        if (extra > subBits[low]) subBits[low] = extra;
      }
    }

    var totalSize = rootSize;
    final headers = Int32List(rootSize);
    for (var low = 0; low < rootSize; low++) {
      final sb = subBits[low];
      if (sb > 0) {
        headers[low] = _subtableFlag | (totalSize << 4) | sb;
        totalSize += 1 << sb;
      }
    }

    final table = Int32List(totalSize);
    table.setRange(0, rootSize, headers);

    for (var s = 0; s < count; s++) {
      final len = lengths[offset + s];
      if (len == 0) continue;
      final rev = revs[s];
      final entry = (s << 5) | len;
      if (len <= _rootBits) {
        final step = 1 << len;
        for (var idx = rev; idx < rootSize; idx += step) {
          table[idx] = entry;
        }
      } else {
        final hdr = table[rev & (rootSize - 1)];
        final subOffset = (hdr >> 4) & 0xFFFFF;
        final subSize = 1 << (hdr & 0xF);
        final step = 1 << (len - _rootBits);
        for (var idx = rev >> _rootBits; idx < subSize; idx += step) {
          table[subOffset + idx] = entry;
        }
      }
    }

    return _HuffmanTable(table, rootSize - 1);
  }
}
