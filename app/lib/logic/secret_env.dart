// 私密寫入專案根目錄 `.env`／`.env.*` 的純邏輯：連線安全檢查、鍵名與格式校驗、查詢／寫入回應模型與輸入框回執拼接。
// 模型結構故意不保存任何金鑰值，錯誤文案亦不得帶入使用者輸入的值、長度或雜湊。
import 'dart:convert' show utf8;

import 'package:flutter/foundation.dart' show immutable, kIsWeb;
import 'package:flutter/services.dart' show TextEditingValue, TextInputFormatter, TextRange;

import '../api/address.dart' show isDirectCoreApiBase;
import 'pair_link.dart' show isLoopbackHost;

/// 單筆金鑰值經去除頭尾空白後的 UTF-8 位元組上限（與後端 `MAX_SECRET_VALUE_BYTES` 一致：8 KB）。
const maxSecretEnvValueBytes = 8 * 1024;

/// 卡片固定顯示一次的邊界說明文案。
const secretEnvBoundaryNotice = '内容不进入对话与 AI。写入后，项目内的程序与 AI 仍可读取该文件。';

/// 目標環境檔在 Unix 上對群組或其他帳號可讀時的提醒文案。
const secretEnvOthersReadableNotice = '本机其他账号也可读取该文件';

final _ipv4Literal = RegExp(r'^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$');
final _secretKeyPattern = RegExp(r'^[A-Z_][A-Z0-9_]{0,127}$');
final _asciiWhitespaceEdge = RegExp(r'^[ \t\r\n]+|[ \t\r\n]+$');

const _blockedExactLoaderKeys = <String>{
  '_',
  'PATH',
  'PATHEXT',
  'COMSPEC',
  'SYSTEMROOT',
  'WINDIR',
  'USERPROFILE',
  'APPDATA',
  'LOCALAPPDATA',
  'PSMODULEPATH',
  'MANPATH',
  'INFOPATH',
  'CDPATH',
  'FPATH',
  'MAILPATH',
  'IFS',
  'ENV',
  'BASH_ENV',
  'ZDOTDIR',
  'SHELL',
  'SHELLOPTS',
  'BASHOPTS',
  'PROMPT_COMMAND',
  'PS4',
  'GLOBIGNORE',
  'HOME',
  'USER',
  'LOGNAME',
  'TMPDIR',
  'TMP',
  'TEMP',
  'PWD',
  'OLDPWD',
  'SHLVL',
  'NODE_OPTIONS',
  'NODE_PATH',
  'NODE_EXTRA_CA_CERTS',
  'NODE_REDIRECT_WARNINGS',
  'PYTHONPATH',
  'PYTHONSTARTUP',
  'PYTHONHOME',
  'PYTHONINSPECT',
  'PYTHONEXECUTABLE',
  'RUBYOPT',
  'RUBYLIB',
  'GEM_HOME',
  'GEM_PATH',
  'PERL5OPT',
  'PERL5LIB',
  'PERLLIB',
  'PHP_INI_SCAN_DIR',
  'JAVA_TOOL_OPTIONS',
  'JDK_JAVA_OPTIONS',
  '_JAVA_OPTIONS',
  'CLASSPATH',
  'RUSTC_WRAPPER',
  'RUSTC_WORKSPACE_WRAPPER',
  'RUSTFLAGS',
  'CARGO_BUILD_RUSTC',
  'CARGO_BUILD_RUSTC_WRAPPER',
  'CARGO_TARGET_DIR',
  'GOFLAGS',
  'CGO_CFLAGS',
  'CGO_LDFLAGS',
  'DOTNET_STARTUP_HOOKS',
  'COR_PROFILER',
  'CORECLR_PROFILER',
  'OPENSSL_CONF',
  'OPENSSL_ENGINES',
  'OPENSSL_MODULES',
  'SSL_CERT_FILE',
  'SSL_CERT_DIR',
  'CURL_CA_BUNDLE',
  'REQUESTS_CA_BUNDLE',
  'SSH_AUTH_SOCK',
  'SSH_ASKPASS',
  'SSH_ASKPASS_REQUIRE',
  'HTTP_PROXY',
  'HTTPS_PROXY',
  'ALL_PROXY',
  'NO_PROXY',
};

const _blockedLoaderKeyPrefixes = <String>['LD_', 'DYLD_', 'GLIBC_', 'GIT_', 'BASH_FUNC_', 'TAP_CODE_'];

/// 專案根目錄中單一環境檔的狀態摘要（只含鍵名，不含任何值）。
@immutable
class SecretEnvFileOption {
  const SecretEnvFileOption({
    required this.name,
    required this.exists,
    required this.keys,
    required this.duplicateKeys,
    required this.ignored,
    this.othersReadable = false,
    required this.available,
    this.reason,
  });

  factory SecretEnvFileOption.fromJson(Map<String, dynamic> json) => SecretEnvFileOption(
    name: json['name'] as String? ?? '.env',
    exists: json['exists'] as bool? ?? false,
    keys: [
      if (json['keys'] case final List<dynamic> list)
        for (final item in list)
          if (item is String && item.isNotEmpty) item,
    ],
    duplicateKeys: [
      if (json['duplicateKeys'] case final List<dynamic> list)
        for (final item in list)
          if (item is String && item.isNotEmpty) item,
    ],
    ignored: json['ignored'] as bool? ?? true,
    othersReadable: json['othersReadable'] as bool? ?? false,
    available: json['available'] as bool? ?? false,
    reason: switch (json['reason']) {
      final String text when text.trim().isNotEmpty => text.trim(),
      _ => null,
    },
  );

  final String name;
  final bool exists;
  final List<String> keys;
  final List<String> duplicateKeys;
  final bool ignored;
  final bool othersReadable;
  final bool available;
  final String? reason;
}

/// `GET /api/v1/sessions/{id}/secret-env` 的查詢結果。
@immutable
class SecretEnvInspection {
  const SecretEnvInspection({required this.available, this.reason, required this.isGit, required this.files});

  factory SecretEnvInspection.fromJson(Map<String, dynamic> json) => SecretEnvInspection(
    available: json['available'] as bool? ?? false,
    reason: switch (json['reason']) {
      final String text when text.trim().isNotEmpty => text.trim(),
      _ => null,
    },
    isGit: json['isGit'] as bool? ?? false,
    files: [
      if (json['files'] case final List<dynamic> list)
        for (final item in list)
          if (item is Map) SecretEnvFileOption.fromJson(item.cast<String, dynamic>()),
    ],
  );

  final bool available;
  final String? reason;
  final bool isGit;
  final List<SecretEnvFileOption> files;

  SecretEnvFileOption? fileNamed(String name) {
    for (final file in files) {
      if (file.name == name) return file;
    }
    return null;
  }
}

/// `POST /api/v1/sessions/{id}/secret-env` 的寫入結果（只含狀態、檔名與鍵名）。
@immutable
class SecretEnvSaved {
  const SecretEnvSaved({required this.status, required this.file, required this.name});

  factory SecretEnvSaved.fromJson(Map<String, dynamic> json) => SecretEnvSaved(
    status: json['status'] as String? ?? 'added',
    file: json['file'] as String? ?? '.env',
    name: json['name'] as String? ?? '',
  );

  final String status;
  final String file;
  final String name;

  bool get replaced => status == 'replaced';
}

/// 判斷輸入的網址或 `host[:port]` 是否指向 Tailscale 位址（`100.64.0.0/10`、`fd7a:115c:a1e0::/48`、`::ffff:100.64.0.0/10`、`*.ts.net`）。
bool isTailscaleHost(String input) {
  final trimmed = input.trim();
  if (trimmed.isEmpty) return false;
  final schemeSplit = trimmed.indexOf('://');
  final authority = (schemeSplit >= 0 ? trimmed.substring(schemeSplit + 3) : trimmed).split(RegExp(r'[/?#]')).first;
  if (authority.isEmpty || authority.contains('@')) return false;

  String host;
  if (authority.startsWith('[')) {
    final close = authority.indexOf(']');
    if (close <= 1) return false;
    host = authority.substring(1, close);
  } else {
    final firstColon = authority.indexOf(':');
    final lastColon = authority.lastIndexOf(':');
    if (firstColon != lastColon) {
      host = authority;
    } else if (firstColon > 0) {
      host = authority.substring(0, firstColon);
    } else {
      host = authority;
    }
  }

  final lowered = host.toLowerCase();
  if (lowered.isEmpty) return false;
  final unzoned = lowered.contains('%') ? lowered.substring(0, lowered.indexOf('%')) : lowered;
  final cleanHost = unzoned.endsWith('.') ? unzoned.substring(0, unzoned.length - 1) : unzoned;
  if (cleanHost.endsWith('.ts.net') && cleanHost.length > '.ts.net'.length) {
    return true;
  }

  if (_ipv4Literal.hasMatch(cleanHost)) {
    try {
      final bytes = Uri.parseIPv4Address(cleanHost);
      return bytes[0] == 100 && (bytes[1] & 0xc0) == 0x40;
    } on FormatException {
      return false;
    }
  }

  if (cleanHost.contains(':')) {
    try {
      final bytes = Uri.parseIPv6Address(cleanHost);
      final isUla =
          bytes[0] == 0xfd &&
          bytes[1] == 0x7a &&
          bytes[2] == 0x11 &&
          bytes[3] == 0x5c &&
          bytes[4] == 0xa1 &&
          bytes[5] == 0xe0;
      if (isUla) return true;
      final isMappedTailscaleV4 =
          bytes.take(10).every((b) => b == 0) &&
          bytes[10] == 0xff &&
          bytes[11] == 0xff &&
          bytes[12] == 100 &&
          (bytes[13] & 0xc0) == 0x40;
      return isMappedTailscaleV4;
    } on FormatException {
      return false;
    }
  }

  return false;
}

/// 檢查目前會話的連線是否允許送出私密值：
/// - 拒絕多伺服器中轉（`/servers/{id}/api`）；
/// - 允許 `https://`；
/// - 允許指向本機迴環或 Tailscale 的 `http://`；
/// - 其他明文 `http://`（例如局域網或公網 IP）停用保存並說明原因。
({bool allowed, String? reason}) checkSecretEnvTransport({
  required String address,
  required String apiBase,
  bool? isWebOverride,
  Uri? webUriOverride,
}) {
  if (!isDirectCoreApiBase(apiBase)) {
    return (allowed: false, reason: '当前通过中转连接远程机器，无法确认全程加密，请直接连接该机器或改用 HTTPS、Tailscale 连接后再保存。');
  }

  final trimmed = address.trim();
  final isWeb = isWebOverride ?? kIsWeb;
  final Uri? uri;
  if (trimmed.isNotEmpty) {
    uri = Uri.tryParse(trimmed);
  } else if (isWeb) {
    uri = webUriOverride ?? Uri.base;
  } else {
    uri = null;
  }

  if (uri == null || !uri.hasScheme || uri.host.isEmpty || uri.userInfo.isNotEmpty) {
    return (allowed: false, reason: '当前连接地址无法确认为加密或本机连接，已停用保存。');
  }

  final scheme = uri.scheme.toLowerCase();
  if (scheme == 'https') {
    return (allowed: true, reason: null);
  }
  if (scheme == 'http') {
    final target = uri.toString();
    if (isLoopbackHost(target) || isTailscaleHost(target)) {
      return (allowed: true, reason: null);
    }
    return (allowed: false, reason: '当前连接使用未加密的 HTTP，为防止密钥在网络中明文传输，已停用保存。请改用 HTTPS、Tailscale 或本机回环连接。');
  }

  return (allowed: false, reason: '当前连接地址无法确认为加密或本机连接，已停用保存。');
}

/// 將鍵名輸入中的 ASCII 小寫英文字母轉為大寫（保留游標位置與其他字元以供格式提示）。
String normalizeSecretKeyInput(String raw) {
  final units = raw.codeUnits;
  var changed = false;
  for (final u in units) {
    if (u >= 0x61 && u <= 0x7a) {
      changed = true;
      break;
    }
  }
  if (!changed) return raw;
  return String.fromCharCodes([for (final u in units) (u >= 0x61 && u <= 0x7a) ? (u - 0x20) : u]);
}

/// 輸入時自動將 ASCII 小寫字母轉成大寫。
class SecretKeyUpperCaseFormatter extends TextInputFormatter {
  const SecretKeyUpperCaseFormatter();

  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    final upper = normalizeSecretKeyInput(newValue.text);
    if (upper == newValue.text) return newValue;
    return TextEditingValue(text: upper, selection: newValue.selection, composing: TextRange.empty);
  }
}

/// 是否為影響程式載入或執行環境而被禁止寫入的系統變數名稱。
bool isBlockedSecretKeyName(String name) {
  if (_blockedExactLoaderKeys.contains(name)) return true;
  for (final prefix in _blockedLoaderKeyPrefixes) {
    if (name.startsWith(prefix)) return true;
  }
  return false;
}

/// 校驗環境變數名稱；合法回傳 null，否則回傳可直接顯示的簡體中文說明。
String? validateSecretKeyName(String raw, {List<String> duplicateKeys = const []}) {
  final trimmed = normalizeSecretKeyInput(raw.trim());
  if (trimmed.isEmpty) return '请输入变量名称';
  if (trimmed.length > 128) return '变量名称不能超过 128 个字符';
  final first = trimmed.codeUnitAt(0);
  if (first >= 0x30 && first <= 0x39) {
    return '变量名称不能以数字开头';
  }
  if (!_secretKeyPattern.hasMatch(trimmed)) {
    return '变量名称格式有误，仅允许大写英文字母、数字与下划线';
  }
  if (isBlockedSecretKeyName(trimmed)) {
    return '不允许写入影响程序加载或运行环境的变量名称';
  }
  if (duplicateKeys.contains(trimmed)) {
    return '目标文件中存在重复的同名键（$trimmed），请先在文件编辑器中整理';
  }
  return null;
}

/// 校驗要寫入的金鑰內容；絕不將原值、長度或片段拼入錯誤訊息。
String? validateSecretValueInput(String raw) {
  final trimmed = raw.replaceAll(_asciiWhitespaceEdge, '');
  if (trimmed.isEmpty) return '请输入内容';
  if (utf8.encode(trimmed).length > maxSecretEnvValueBytes) {
    return '内容超过 8 KB 上限，请改用文件编辑';
  }
  if (trimmed.contains('\n') || trimmed.contains('\r')) {
    return '内容不能包含换行，请改用文件编辑';
  }
  if (trimmed.contains("'")) {
    return '内容包含单引号，请改用文件编辑';
  }
  for (final rune in trimmed.runes) {
    if (rune == 0 || (rune < 0x20) || (rune >= 0x7f && rune <= 0x9f)) {
      return '内容包含控制字符，请改用文件编辑';
    }
  }
  return null;
}

/// 保存成功後插入聊天輸入框的單行回執。
String secretReceiptLine({required String name, required String file}) => '已写入 $name → $file';

/// 將寫入回執接在現有草稿後面（已有草稿時另起一行，不覆蓋既有內容、不自動送出）。
String appendSecretReceiptToDraft(String currentDraft, {required String name, required String file}) {
  final line = secretReceiptLine(name: name, file: file);
  if (currentDraft.isEmpty) return line;
  if (currentDraft.endsWith('\n')) return '$currentDraft$line';
  return '$currentDraft\n$line';
}
