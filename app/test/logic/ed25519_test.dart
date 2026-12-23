// Ed25519 驗證（lib/logic/ed25519.dart）：RFC 8032 第 7.1 節的測試向量與各種竄改。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/ed25519.dart';

// RFC 8032 第 7.1 節 TEST 1–3（公鑰、訊息、簽章）。
const _vectors = <(String, String, String)>[
  (
    'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a',
    '',
    'e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b',
  ),
  (
    '3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c',
    '72',
    '92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00',
  ),
  (
    'fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025',
    'af82',
    '6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a',
  ),
];

void main() {
  test('RFC 8032 的测试向量全部通过', () {
    for (final (pk, msg, sig) in _vectors) {
      expect(ed25519Verify(publicKey: hexBytes(pk), message: hexBytes(msg), signature: hexBytes(sig)), isTrue);
    }
  });

  test('改动消息、签章或公钥任一位元组即不通过', () {
    final (pk, msg, sig) = _vectors[2];
    final message = hexBytes(msg);
    final signature = hexBytes(sig);
    final key = hexBytes(pk);
    expect(ed25519Verify(publicKey: key, message: [...message, 0], signature: signature), isFalse);
    for (final index in [0, 31, 32, 63]) {
      final bad = [...signature]..[index] ^= 1;
      expect(
        ed25519Verify(publicKey: key, message: message, signature: bad),
        isFalse,
        reason: 'sig[$index]',
      );
    }
    final otherKey = [...key]..[5] ^= 0x10;
    expect(ed25519Verify(publicKey: otherKey, message: message, signature: signature), isFalse);
    // 用另一組向量的公鑰驗證同一個簽章。
    expect(ed25519Verify(publicKey: hexBytes(_vectors[0].$1), message: message, signature: signature), isFalse);
  });

  test('S 不小于 L（不规范的签章）与长度不对时不通过', () {
    final (pk, msg, sig) = _vectors[0];
    final signature = hexBytes(sig);
    // S + L：數學上是同一個點，但 RFC 8032 規定必須拒絕。
    final l = BigInt.parse('7237005577332262213973186563042994240857116359379907606001950938285454250989');
    var s = BigInt.zero;
    for (var i = 63; i >= 32; i--) {
      s = (s << 8) | BigInt.from(signature[i]);
    }
    var bumped = s + l;
    final malleable = [...signature];
    for (var i = 32; i < 64; i++) {
      malleable[i] = (bumped & BigInt.from(0xff)).toInt();
      bumped = bumped >> 8;
    }
    expect(ed25519Verify(publicKey: hexBytes(pk), message: hexBytes(msg), signature: malleable), isFalse);
    expect(
      ed25519Verify(publicKey: hexBytes(pk), message: hexBytes(msg), signature: signature.sublist(0, 63)),
      isFalse,
    );
    expect(ed25519Verify(publicKey: hexBytes(pk).sublist(1), message: hexBytes(msg), signature: signature), isFalse);
    // y ≥ p 的公鑰無法解壓縮。
    expect(ed25519Verify(publicKey: List.filled(32, 0xff), message: hexBytes(msg), signature: signature), isFalse);
  });
}
