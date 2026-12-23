// SSHSIG 驗證（lib/logic/sshsig.dart）：以臨時產生的兩把測試金鑰（私鑰已刪除）用 `ssh-keygen -Y sign` 產生的簽章為準，
// 另核對 App 內建的公鑰（lib/logic/client_update_pubkeys.dart）與 app/signing/client-update-pubkeys.txt 一致。
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/client_update_pubkeys.dart';
import 'package:tap_code/logic/sshsig.dart';

/// 測試金鑰 A、B 的公鑰（只用於測試）。
const testKeyA = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICn/G/Y/XAGPwBilDwrLM2IcAIkonOLlJD7ZdSXCcmj7';
const testKeyB = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEdu7UVrZPl6xLfh2ofUaQhGl6O876aSGKKMNtaD/7GV';

/// 被簽的檔案：第一行加 2000 行固定內容（82031 位元組），測試時重新產生。
List<int> fixturePayload() {
  final text = StringBuffer('Tap-Code Windows setup fixture\n');
  for (var i = 1; i <= 2000; i++) {
    text.write('line ${i.toString().padLeft(5, '0')} of the fake installer payload\n');
  }
  return utf8.encode(text.toString());
}

const fixtureSha256 = 'af22d80aafbe45effd2762ca47301240a9892790ece49e56d381e0e5c236d12c';

/// 金鑰 A、命名空間 tap-code-update-windows。
const sigWindowsA = '''-----BEGIN SSH SIGNATURE-----
U1NIU0lHAAAAAQAAADMAAAALc3NoLWVkMjU1MTkAAAAgKf8b9j9cAY/AGKUPCsszYhwAiS
ic4uUkPtl1JcJyaPsAAAAXdGFwLWNvZGUtdXBkYXRlLXdpbmRvd3MAAAAAAAAABnNoYTUx
MgAAAFMAAAALc3NoLWVkMjU1MTkAAABAKtDvc60Yxf0NqlCC4WxU03UhctpStLRooQnmJU
F7vaeK4NCWVeC0Vf6j4gaoQwafYv2OK6jM8plo/uxFY+KaBA==
-----END SSH SIGNATURE-----
''';

/// 金鑰 A、命名空間 tap-code-update-macos。
const sigMacosA = '''-----BEGIN SSH SIGNATURE-----
U1NIU0lHAAAAAQAAADMAAAALc3NoLWVkMjU1MTkAAAAgKf8b9j9cAY/AGKUPCsszYhwAiS
ic4uUkPtl1JcJyaPsAAAAVdGFwLWNvZGUtdXBkYXRlLW1hY29zAAAAAAAAAAZzaGE1MTIA
AABTAAAAC3NzaC1lZDI1NTE5AAAAQEmi8jy0TAMEesj6KJ3FeUWEuD16F4TM1OwvB3J65a
K1mTVsrKKOOLT5sk4z9swCr9l3a78RI+rOEqdEqbn2vAk=
-----END SSH SIGNATURE-----
''';

/// 金鑰 B、命名空間 tap-code-update-windows。
const sigWindowsB = '''-----BEGIN SSH SIGNATURE-----
U1NIU0lHAAAAAQAAADMAAAALc3NoLWVkMjU1MTkAAAAgR27tRWtk+XrEt+Hah9RpCEaXo7
zvppIYoow21oP/sZUAAAAXdGFwLWNvZGUtdXBkYXRlLXdpbmRvd3MAAAAAAAAABnNoYTUx
MgAAAFMAAAALc3NoLWVkMjU1MTkAAABAgsvc1MIrGkenK8bkJ1oJyDThD7gRKHIRgGsuag
I8a3f+FVTllTfzO90eYD3T0yYTVUYyWVPnaEmCN6ZQ1YB8AA==
-----END SSH SIGNATURE-----
''';

void main() {
  final payload = fixturePayload();
  final digest = crypto.sha512.convert(payload).bytes;

  SshSigResult verify(String sig, {String namespace = windowsUpdateNamespace, List<String>? keys, List<int>? hash}) =>
      verifySshSig(
        armored: sig,
        sha512Digest: hash ?? digest,
        namespace: namespace,
        trustedKeyLines: keys ?? [testKeyA],
      );

  test('测试夹具与 ssh-keygen 签署的内容一致', () {
    expect(payload, hasLength(82031));
    expect(crypto.sha256.convert(payload).toString(), fixtureSha256);
  });

  test('受信任的公钥与正确的命名空间通过', () {
    expect(verify(sigWindowsA).ok, isTrue);
    expect(verify(sigMacosA, namespace: 'tap-code-update-macos').ok, isTrue);
  });

  test('轮替期间同时信任两把公钥时，任一把的签章都通过', () {
    expect(verify(sigWindowsA, keys: [testKeyB, testKeyA]).ok, isTrue);
    expect(verify(sigWindowsB, keys: [testKeyB, testKeyA]).ok, isTrue);
  });

  test('macOS 的签章不能用于 Windows（命名空间不同）', () {
    final result = verify(sigMacosA);
    expect(result.ok, isFalse);
    expect(result.reason, contains('namespace'));
  });

  test('不在内建清单中的公钥不通过', () {
    final result = verify(sigWindowsB);
    expect(result.ok, isFalse);
    expect(result.reason, contains('not trusted'));
    expect(verify(sigWindowsA, keys: const []).ok, isFalse);
  });

  test('文件内容改动后不通过', () {
    final tampered = [...payload]..[100] ^= 1;
    expect(verify(sigWindowsA, hash: crypto.sha512.convert(tampered).bytes).ok, isFalse);
    expect(verify(sigWindowsA, hash: crypto.sha256.convert(payload).bytes).ok, isFalse);
  });

  test('签章文件格式有误时不通过', () {
    expect(verify('').ok, isFalse);
    expect(verify(sigWindowsA.replaceFirst('BEGIN SSH SIGNATURE', 'BEGIN PGP SIGNATURE')).ok, isFalse);
    expect(verify(sigWindowsA.replaceFirst('U1NIU0lH', 'U1NIU0lI')).ok, isFalse);
    final lines = const LineSplitter().convert(sigWindowsA);
    // 截掉最後一行內容（簽章被截斷）。
    expect(verify([...lines.take(lines.length - 2), lines.last].join('\n')).ok, isFalse);
    // 改動簽章本體的一個字元。
    final body = lines[3];
    final flipped = body.replaceRange(10, 11, body[10] == 'A' ? 'B' : 'A');
    expect(verify([...lines.take(3), flipped, ...lines.skip(4)].join('\n')).ok, isFalse);
    expect(verify('${sigWindowsA}x' * 300).ok, isFalse);
  });

  test('App 内建的公钥与 app/signing/client-update-pubkeys.txt 一致，最多两把', () {
    final lines = File('signing/client-update-pubkeys.txt')
        .readAsLinesSync()
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty && !line.startsWith('#'))
        .map((line) => line.split(RegExp(r'\s+')).take(2).join(' '))
        .toList();
    expect(clientUpdatePublicKeys, lines);
    expect(clientUpdatePublicKeys.length, inInclusiveRange(1, 2));
    for (final key in clientUpdatePublicKeys) {
      expect(parseEd25519PublicKeyLine(key), isNotNull, reason: key);
    }
    expect(windowsUpdateNamespace, 'tap-code-update-windows');
  });
}
