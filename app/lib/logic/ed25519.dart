// Ed25519 簽章驗證（RFC 8032 第 5.1.7 節），只做驗證、不做簽章。
// Windows 的 CNG 沒有 Ed25519，倉庫也不引入新的密碼學套件，因此照 RFC 8032 第 6 節的參考實作以 BigInt 移植；
// 雜湊用已是直接相依的 package:crypto。只在原生平台（Windows 用戶端自更新）使用，網頁版不會呼叫。
// 驗證採 RFC 8032 的等式 [S]B = R + [k]A（不乘 cofactor）：拒絕 S ≥ L、無法解壓縮的 R 或 A。
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

final BigInt _p = (BigInt.one << 255) - BigInt.from(19);
final BigInt _l = (BigInt.one << 252) + BigInt.parse('27742317777372353535851937790883648493');
final BigInt _d = (BigInt.from(-121665) * BigInt.from(121666).modInverse(_p)) % _p;
final BigInt _sqrtM1 = BigInt.two.modPow((_p - BigInt.one) ~/ BigInt.from(4), _p);

/// 擴充座標 (X, Y, Z, T)，x = X/Z、y = Y/Z、x·y = T/Z。
typedef _Point = (BigInt, BigInt, BigInt, BigInt);

final _Point _neutral = (BigInt.zero, BigInt.one, BigInt.one, BigInt.zero);

final _Point _base = () {
  final y = (BigInt.from(4) * BigInt.from(5).modInverse(_p)) % _p;
  final x = _recoverX(y, 0)!;
  return (x, y, BigInt.one, (x * y) % _p);
}();

_Point _add(_Point p, _Point q) {
  final a = ((p.$2 - p.$1) * (q.$2 - q.$1)) % _p;
  final b = ((p.$2 + p.$1) * (q.$2 + q.$1)) % _p;
  final c = (BigInt.two * p.$4 * q.$4 * _d) % _p;
  final d = (BigInt.two * p.$3 * q.$3) % _p;
  final e = b - a;
  final f = d - c;
  final g = d + c;
  final h = b + a;
  return ((e * f) % _p, (g * h) % _p, (f * g) % _p, (e * h) % _p);
}

_Point _mul(BigInt scalar, _Point point) {
  var result = _neutral;
  var addend = point;
  var s = scalar;
  while (s > BigInt.zero) {
    if (s.isOdd) result = _add(result, addend);
    addend = _add(addend, addend);
    s = s >> 1;
  }
  return result;
}

bool _equal(_Point p, _Point q) =>
    (p.$1 * q.$3 - q.$1 * p.$3) % _p == BigInt.zero && (p.$2 * q.$3 - q.$2 * p.$3) % _p == BigInt.zero;

BigInt? _recoverX(BigInt y, int sign) {
  if (y >= _p) return null;
  final x2 = ((y * y - BigInt.one) * (_d * y * y + BigInt.one).modInverse(_p)) % _p;
  if (x2 == BigInt.zero) {
    return sign == 0 ? BigInt.zero : null;
  }
  var x = x2.modPow((_p + BigInt.from(3)) ~/ BigInt.from(8), _p);
  if ((x * x - x2) % _p != BigInt.zero) x = (x * _sqrtM1) % _p;
  if ((x * x - x2) % _p != BigInt.zero) return null;
  if ((x.isOdd ? 1 : 0) != sign) x = _p - x;
  return x;
}

BigInt _littleEndian(List<int> bytes) {
  var value = BigInt.zero;
  for (var i = bytes.length - 1; i >= 0; i--) {
    value = (value << 8) | BigInt.from(bytes[i]);
  }
  return value;
}

_Point? _decompress(List<int> bytes) {
  if (bytes.length != 32) return null;
  var y = _littleEndian(bytes);
  final sign = (y >> 255).toInt();
  y = y & ((BigInt.one << 255) - BigInt.one);
  final x = _recoverX(y, sign);
  if (x == null) return null;
  return (x, y, BigInt.one, (x * y) % _p);
}

/// 以 32 位元組的公鑰驗證 64 位元組的 Ed25519 簽章；任何格式錯誤一律回 false。
bool ed25519Verify({required List<int> publicKey, required List<int> message, required List<int> signature}) {
  if (publicKey.length != 32 || signature.length != 64) return false;
  final a = _decompress(publicKey);
  if (a == null) return false;
  final rBytes = signature.sublist(0, 32);
  final r = _decompress(rBytes);
  if (r == null) return false;
  final s = _littleEndian(signature.sublist(32));
  if (s >= _l) return false;
  final digest = crypto.sha512.convert(<int>[...rBytes, ...publicKey, ...message]).bytes;
  final k = _littleEndian(digest) % _l;
  return _equal(_mul(s, _base), _add(r, _mul(k, a)));
}

/// 測試用：把十六進位字串轉成位元組。
Uint8List hexBytes(String hex) {
  final clean = hex.replaceAll(RegExp(r'\s'), '');
  final out = Uint8List(clean.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(clean.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}
