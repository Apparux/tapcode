// OpenSSH SSHSIG 簽章（`ssh-keygen -Y sign` 產生的 .sig）的解析與驗證，只接受 Ed25519 與 SHA-512。
// 規格：https://github.com/openssh/openssh-portable/blob/master/PROTOCOL.sshsig
// 用戶端發佈附件的簽章規則：命名空間依平台區分
// （tap-code-update-macos、tap-code-update-windows），公鑰必須命中 App 內建的清單。
import 'dart:convert';
import 'dart:typed_data';

import 'ed25519.dart';

/// 簽章檔的大小上限：Ed25519 的 SSHSIG 實際約 300 位元組，超過即視為無效。
const sshSigMaxBytes = 64 * 1024;

/// 驗證結果；[ok] 為 false 時 [reason] 說明原因（只寫進日誌，不顯示在介面）。
class SshSigResult {
  const SshSigResult.ok() : ok = true, reason = '';
  const SshSigResult.fail(this.reason) : ok = false;

  final bool ok;
  final String reason;

  @override
  String toString() => ok ? 'ok' : 'fail: $reason';
}

class _Reader {
  _Reader(this.bytes);

  final Uint8List bytes;
  var offset = 0;

  bool get done => offset == bytes.length;

  int? uint32() {
    if (offset + 4 > bytes.length) return null;
    final value = ByteData.sublistView(bytes, offset, offset + 4).getUint32(0);
    offset += 4;
    return value;
  }

  Uint8List? string() {
    final length = uint32();
    if (length == null || length > bytes.length - offset) return null;
    final value = Uint8List.sublistView(bytes, offset, offset + length);
    offset += length;
    return value;
  }
}

Uint8List _sshString(List<int> value) {
  final out = BytesBuilder(copy: false);
  final length = ByteData(4)..setUint32(0, value.length);
  out.add(length.buffer.asUint8List());
  out.add(value);
  return out.toBytes();
}

bool _sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

/// 從 `ssh-ed25519 <base64> [註解]` 這一行取出公鑰的線上格式（string "ssh-ed25519" + string 32 位元組）。
Uint8List? parseEd25519PublicKeyLine(String line) {
  final parts = line.trim().split(RegExp(r'\s+'));
  if (parts.length < 2 || parts[0] != 'ssh-ed25519') return null;
  final Uint8List blob;
  try {
    blob = base64.decode(parts[1]);
  } on FormatException {
    return null;
  }
  final reader = _Reader(blob);
  final type = reader.string();
  final key = reader.string();
  if (type == null || utf8.decode(type, allowMalformed: true) != 'ssh-ed25519') return null;
  if (key == null || key.length != 32 || !reader.done) return null;
  return blob;
}

/// 取出 `-----BEGIN SSH SIGNATURE-----` 與 `-----END SSH SIGNATURE-----` 之間的內容並解碼。
Uint8List? _dearmor(String armored) {
  final lines = const LineSplitter().convert(armored.trim()).map((line) => line.trim()).toList();
  if (lines.length < 3) return null;
  if (lines.first != '-----BEGIN SSH SIGNATURE-----' || lines.last != '-----END SSH SIGNATURE-----') return null;
  final body = lines.sublist(1, lines.length - 1).join();
  if (body.isEmpty || !RegExp(r'^[A-Za-z0-9+/]+=*$').hasMatch(body)) return null;
  try {
    return base64.decode(body);
  } on FormatException {
    return null;
  }
}

/// 驗證 SSHSIG：[sha512Digest] 是被簽檔案的 SHA-512，[trustedKeyLines] 是內建的公鑰清單。
SshSigResult verifySshSig({
  required String armored,
  required List<int> sha512Digest,
  required String namespace,
  required List<String> trustedKeyLines,
}) {
  if (armored.length > sshSigMaxBytes) return const SshSigResult.fail('signature file too large');
  if (sha512Digest.length != 64) return const SshSigResult.fail('digest is not sha512');
  final blob = _dearmor(armored);
  if (blob == null) return const SshSigResult.fail('not an armored SSH signature');
  if (blob.length < 6 || ascii.decode(blob.sublist(0, 6), allowInvalid: true) != 'SSHSIG') {
    return const SshSigResult.fail('missing SSHSIG magic');
  }
  final reader = _Reader(Uint8List.sublistView(blob, 6));
  final version = reader.uint32();
  final publicKey = reader.string();
  final signedNamespace = reader.string();
  final reserved = reader.string();
  final hashAlgorithm = reader.string();
  final signature = reader.string();
  if (version == null ||
      publicKey == null ||
      signedNamespace == null ||
      reserved == null ||
      hashAlgorithm == null ||
      signature == null ||
      !reader.done) {
    return const SshSigResult.fail('truncated signature');
  }
  if (version != 1) return SshSigResult.fail('unsupported version $version');
  if (utf8.decode(signedNamespace, allowMalformed: true) != namespace) {
    return const SshSigResult.fail('namespace mismatch');
  }
  if (reserved.isNotEmpty) return const SshSigResult.fail('reserved field is not empty');
  final hashName = utf8.decode(hashAlgorithm, allowMalformed: true);
  if (hashName != 'sha512') return SshSigResult.fail('unsupported hash $hashName');

  final trusted = trustedKeyLines.map(parseEd25519PublicKeyLine).whereType<Uint8List>();
  if (!trusted.any((key) => _sameBytes(key, publicKey))) {
    return const SshSigResult.fail('public key is not trusted');
  }
  final keyReader = _Reader(publicKey);
  keyReader.string();
  final rawKey = keyReader.string()!;

  final sigReader = _Reader(signature);
  final sigType = sigReader.string();
  final rawSig = sigReader.string();
  if (sigType == null || utf8.decode(sigType, allowMalformed: true) != 'ssh-ed25519') {
    return const SshSigResult.fail('signature is not ssh-ed25519');
  }
  if (rawSig == null || rawSig.length != 64 || !sigReader.done) {
    return const SshSigResult.fail('malformed ed25519 signature');
  }

  final signed = BytesBuilder(copy: false)
    ..add(ascii.encode('SSHSIG'))
    ..add(_sshString(utf8.encode(namespace)))
    ..add(_sshString(const <int>[]))
    ..add(_sshString(ascii.encode('sha512')))
    ..add(_sshString(sha512Digest));
  if (!ed25519Verify(publicKey: rawKey, message: signed.toBytes(), signature: rawSig)) {
    return const SshSigResult.fail('ed25519 signature does not verify');
  }
  return const SshSigResult.ok();
}
