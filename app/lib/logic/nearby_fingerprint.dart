// 附近連線 TLS 公鑰指紋（DER SubjectPublicKeyInfo 的 SHA-256）編解碼與人工逐組核對狀態機。
// 人工核對規則：
// - QR 欄位使用無填充 base64url（32 bytes）；人工畫面將同一份 32 bytes 編為 64 個大寫十六進位字元，
//   分 8 組、每組 8 碼（保留前導零）。
// - 嚴格依序核對「第 N 组，共 8 组」（1 → 8），每組選「本组一致」或「不一致」；
//   不預勾、無全部確認，點擊格子僅切換檢視焦點，複製或貼上不推進，不能跳組確認。
// - 8 組全確認才可執行「验证并配对」；候選改變、按「不一致」或取消／重啟即清空全部進度。
import 'dart:convert';

import 'package:flutter/foundation.dart';

/// SPKI SHA-256 雜湊長度（32 位元組）。
const spkiSha256ByteLength = 32;

/// 人工逐組核對總組數。
const fingerprintGroupCount = 8;

/// 每組十六進位字元數（8 × 8 = 64 個大寫十六進位字元）。
const fingerprintGroupLength = 8;

/// 第 4 節原文：附近候選頁人工逐組核對的安全提示。
const nearbyManualVerifyNotice = '请从服务器本机或已配对的可信设备打开指纹。逐组核对全部 8 组；仅凭设备名称或前几位相同，无法确认身份。请勿按陌生人的指示确认。';

/// 第 4 節原文：已驗證路徑換金鑰時的阻擋文案（不提供「仍然连接」）。
const nearbyPinChangedMessage = '服务器指纹已变化。请在可信设备重新核对，或重新扫描配对码。';

/// base64url 字元檢查（不含空白、標準 +/ 或非法字元，容許無填充或一個可選 `=` 填充）。
final _base64UrlPattern = RegExp(r'^[A-Za-z0-9_-]{43}=?$');

/// 將 base64url 字串解碼為精確 32 位元組的 SPKI SHA-256；格式不符或長度非 32 位元組時回傳 null。
Uint8List? decodeSpkiSha256Base64Url(String raw, {bool allowPadding = true}) {
  final trimmed = raw.trim();
  if (!allowPadding && trimmed.contains('=')) return null;
  if (!_base64UrlPattern.hasMatch(trimmed)) return null;
  try {
    final normalized = base64Url.normalize(trimmed);
    final bytes = base64Url.decode(normalized);
    if (bytes.length != spkiSha256ByteLength) return null;
    // 反編回無填充 base64url 核對，拒絕尾端非零未使用位元的歧義編碼。
    final canonical = encodeSpkiSha256Base64Url(bytes);
    if (trimmed.replaceAll('=', '') != canonical) return null;
    return Uint8List.fromList(bytes);
  } on FormatException {
    return null;
  }
}

/// 將 32 位元組 SPKI SHA-256 編碼為無填充 base64url（QR 欄位格式）。
String encodeSpkiSha256Base64Url(List<int> bytes) {
  if (bytes.length != spkiSha256ByteLength) {
    throw ArgumentError.value(bytes.length, 'bytes.length', 'SPKI SHA-256 必須為 32 位元組');
  }
  return base64UrlEncode(bytes).replaceAll('=', '');
}

/// 檢查並正規化 base64url 編碼的 SPKI SHA-256（去填充）；無效時回傳 null。
String? normalizeSpkiSha256Base64Url(String raw, {bool allowPadding = true}) {
  final bytes = decodeSpkiSha256Base64Url(raw, allowPadding: allowPadding);
  return bytes == null ? null : encodeSpkiSha256Base64Url(bytes);
}

/// 將 32 位元組 SPKI SHA-256 編碼為 64 個大寫十六進位字元（保留前導零）。
String fingerprintHexOf(List<int> bytes) {
  if (bytes.length != spkiSha256ByteLength) {
    throw ArgumentError.value(bytes.length, 'bytes.length', 'SPKI SHA-256 必須為 32 位元組');
  }
  final buffer = StringBuffer();
  for (final byte in bytes) {
    buffer.write((byte & 0xff).toRadixString(16).padLeft(2, '0').toUpperCase());
  }
  return buffer.toString();
}

/// 將 32 位元組 SPKI SHA-256 分成 8 組、每組 8 個大寫十六進位字元（編號 1–8，保留前導零）。
List<String> fingerprintGroupsOfBytes(List<int> bytes) {
  final hex = fingerprintHexOf(bytes);
  return List<String>.unmodifiable([
    for (var i = 0; i < fingerprintGroupCount; i++)
      hex.substring(i * fingerprintGroupLength, (i + 1) * fingerprintGroupLength),
  ]);
}

/// 由 base64url 編碼的 SPKI SHA-256 轉成 8 組大寫十六進位字元；無效時回傳 null。
List<String>? fingerprintGroupsFromBase64Url(String spkiSha256) {
  final bytes = decodeSpkiSha256Base64Url(spkiSha256);
  return bytes == null ? null : fingerprintGroupsOfBytes(bytes);
}

/// 格式化完整八組指紋供純文字複製（只含八組指紋，不含配對碼）。
String formatFingerprintForCopy(List<String> groups) => groups.join(' ');

/// 人工逐組核對的不可變進度狀態。
/// 進度僅綁定於特定 `(probeId, serviceId, candidateKey, spkiSha256)`，並嚴格要求依序 1 → 8 逐組確認，不可跳組。
@immutable
class FingerprintCheckProgress {
  FingerprintCheckProgress._({
    required this.probeId,
    required this.serviceId,
    required this.candidateKey,
    required this.spkiSha256,
    required List<String> groups,
    required List<bool> confirmed,
    required this.focusedIndex,
  }) : groups = List<String>.unmodifiable(groups),
       confirmed = List<bool>.unmodifiable(confirmed);

  /// 以未確認初始狀態開始逐組核對（全部 8 組皆不預勾，聚焦第 1 組）。
  factory FingerprintCheckProgress.initial({
    required String probeId,
    required String serviceId,
    required String candidateKey,
    required String spkiSha256,
  }) {
    final normalized = normalizeSpkiSha256Base64Url(spkiSha256);
    if (normalized == null) {
      throw ArgumentError.value(spkiSha256, 'spkiSha256', '無效的 SPKI SHA-256（base64url）');
    }
    final groups = fingerprintGroupsFromBase64Url(normalized)!;
    return FingerprintCheckProgress._(
      probeId: probeId,
      serviceId: serviceId,
      candidateKey: candidateKey,
      spkiSha256: normalized,
      groups: groups,
      confirmed: List<bool>.filled(fingerprintGroupCount, false),
      focusedIndex: 0,
    );
  }

  final String probeId;
  final String serviceId;

  /// 開始探測當下記下的候選識別鍵（`serviceId|authority`），不依賴橋接回傳的位址字串格式。
  final String candidateKey;
  final String spkiSha256;
  final List<String> groups;
  final List<bool> confirmed;

  /// 目前畫面檢視焦點（0..7）；點擊格子只改變此檢視焦點，不可跳組確認。
  final int focusedIndex;

  /// 已依序確認的組數（0..8）。
  int get confirmedCount => confirmed.where((item) => item).length;

  /// 只有 8 組全數依序確認後才允許按下「验证并配对」。
  bool get allConfirmed => confirmedCount == fingerprintGroupCount;

  /// 下一個必須按順序確認的組別索引（0..7）；全部確認時為 -1。
  int get nextConfirmIndex => confirmed.indexOf(false);

  /// 目前檢視焦點是否正好落在下一個待確認組別上。
  bool get isViewingNextToConfirm => !allConfirmed && focusedIndex == nextConfirmIndex;

  /// 順序核對提示文字（1 起算）：「第 N 组，共 8 组」（對應下一個待確認組）。
  String get nextConfirmLabel =>
      allConfirmed ? '已核对全部 $fingerprintGroupCount 组' : '第 ${nextConfirmIndex + 1} 组，共 $fingerprintGroupCount 组';

  /// 下一個待確認組的 8 位大寫十六進位字串；全部確認時回傳最後一組。
  String get nextConfirmValue => allConfirmed ? groups.last : groups[nextConfirmIndex];

  /// 檢查候選與指紋是否仍為同一次核對；服務識別、候選鍵或 32 bytes 指紋任一改變即視為不同候選。
  bool matchesCandidate({required String serviceId, required String candidateKey, required String spkiSha256}) {
    final normalized = normalizeSpkiSha256Base64Url(spkiSha256);
    return normalized != null &&
        this.serviceId == serviceId &&
        this.candidateKey == candidateKey &&
        this.spkiSha256 == normalized;
  }

  /// 切換焦點檢視其他組別（僅切換檢視焦點，不改變任何確認狀態，也無法跳組確認）。
  FingerprintCheckProgress focus(int index) {
    if (index < 0 || index >= fingerprintGroupCount || index == focusedIndex) return this;
    return FingerprintCheckProgress._(
      probeId: probeId,
      serviceId: serviceId,
      candidateKey: candidateKey,
      spkiSha256: spkiSha256,
      groups: groups,
      confirmed: confirmed,
      focusedIndex: index,
    );
  }

  /// 嚴格依序確認下一組（[nextConfirmIndex]），並自動將焦點移至下一個待確認組。
  /// 不提供跳組確認、全部確認或批次推進方法。
  FingerprintCheckProgress confirmNext() {
    final target = nextConfirmIndex;
    if (target < 0) return this;
    final nextConfirmed = [...confirmed];
    nextConfirmed[target] = true;
    final following = nextConfirmed.indexOf(false);
    return FingerprintCheckProgress._(
      probeId: probeId,
      serviceId: serviceId,
      candidateKey: candidateKey,
      spkiSha256: spkiSha256,
      groups: groups,
      confirmed: nextConfirmed,
      focusedIndex: following >= 0 ? following : fingerprintGroupCount - 1,
    );
  }
}
