// Worktree 環境準備（專案根目錄 tap-code.json 的 `worktree`）：依賴共享（`link`）、環境檔複製（`copy`）與信任門控的初始化
// 命令（`setup`）。純資料模型與前端校驗規則對齊後端 server/src/worktree/setup.rs。
import 'dart:async' show TimeoutException;

import 'package:flutter/foundation.dart';

import '../api/api.dart' show ApiError;
import '../api/models.dart' show Json, Session;

const worktreeSetupMaxPaths = 32;
const worktreeSetupMaxPathChars = 240;
const worktreeSetupMaxCommands = 10;
const worktreeSetupMaxCommandChars = 2000;

/// 建立或允許執行帶初始化命令的 Worktree 時的等待上限（後端初始化命令最長 120 秒，用戶端等待 180 秒）。
const worktreeCreateTimeout = Duration(seconds: 180);

/// 建立 Worktree 會話等待超過此時間時，顯示環境準備中提示。
const worktreePrepareHintDelay = Duration(seconds: 3);

const worktreePreparingHint = '正在准备 Worktree 环境…';
const worktreePendingNotice = '环境准备时间较长，完成后会话会显示在列表中';
const worktreeSavedUntrustedNotice = '已保存，初始化命令尚未允许执行';

/// 建立 Worktree 會話時等待逾時或中間代理連線中斷，重新查詢清單仍尚未見到新會話時的提示例外（非連線失敗，不自動重送）。
class WorktreeCreatePendingException implements Exception {
  const WorktreeCreatePendingException([this.message = worktreePendingNotice]);

  final String message;

  @override
  String toString() => message;
}

/// 判斷在 Worktree 環境準備頁點擊「保存」時是否應傳遞 `trustSetup: true`：
/// ① 載入時已是信任狀態（且保存後仍有初始化命令）；
/// ② 保存的初始化命令全部是使用者本次在本頁自行填寫的（載入時未允許的命令一條都不在其中）。
/// 其餘情況（含沒有命令時）一律傳回 `false`。
bool shouldTrustWorktreeSetupOnSave({
  required bool loadedTrusted,
  required Iterable<String> loadedSetup,
  required Iterable<String> savedSetup,
}) {
  final saved = [
    for (final item in savedSetup)
      if (item.trim().isNotEmpty) item.trim(),
  ];
  if (saved.isEmpty) return false;
  if (loadedTrusted) return true;
  final untrusted = {
    for (final item in loadedSetup)
      if (item.trim().isNotEmpty) item.trim(),
  };
  return saved.every((cmd) => !untrusted.contains(cmd));
}

const _blockingTransportCodes = {'cleartext_blocked', 'invalid_url', 'bad_certificate'};

/// 建立 Worktree 會話時是否屬於等待逾時或連線／中間代理中斷（會話可能仍在後端繼續建立）。
bool isWorktreeCreateIndeterminateError(Object error) {
  if (error is TimeoutException) return true;
  if (error is ApiError) {
    if (error.status == 0) {
      return error.code == null || !_blockingTransportCodes.contains(error.code);
    }
    return error.status == 502 || error.status == 503 || error.status == 504 || error.status == 524;
  }
  return false;
}

/// 重新讀取會話清單後，依專案與活躍 Worktree 名稱尋找本次剛建立的新會話（排除請求前已存在的會話與已移除的舊 Worktree）。
Session? findAdoptedWorktreeSession(
  Iterable<Session> sessions, {
  required String projectId,
  required String worktreeName,
  required Set<String> existingIds,
  required int startedAtMs,
}) {
  final target = worktreeName.trim();
  if (target.isEmpty) return null;
  Session? best;
  for (final session in sessions) {
    if (existingIds.contains(session.id)) continue;
    if (session.projectId != projectId) continue;
    final wt = session.worktree;
    if (wt == null || (wt.removedAt ?? 0) != 0 || wt.name != target) continue;
    if (session.createdAt < startedAtMs - 15000) continue;
    if (best == null || session.createdAt >= best.createdAt) {
      best = session;
    }
  }
  return best;
}

final _controlChar = RegExp(r'[\u0000-\u001f\u007f]');

List<String> _stringList(Object? value) => [
  if (value is List)
    for (final item in value)
      if (item is String && item.trim().isNotEmpty) item.trim(),
];

/// 正規化相對路徑（反斜線轉正斜線、去除首尾空白與末尾斜線）。
String normalizeWorktreeSetupPath(String raw) {
  var text = raw.trim().replaceAll('\\', '/');
  while (text.endsWith('/')) {
    text = text.substring(0, text.length - 1);
  }
  return text;
}

bool _hasDrivePrefix(String path) =>
    (path.length >= 2 &&
        ((path.codeUnitAt(0) >= 0x41 && path.codeUnitAt(0) <= 0x5a) ||
            (path.codeUnitAt(0) >= 0x61 && path.codeUnitAt(0) <= 0x7a)) &&
        path.codeUnitAt(1) == 0x3a) ||
    path.contains(':');

/// 校驗單條 `link` 或 `copy` 相對路徑；合規時傳回 null，否則傳回原因。
String? validateWorktreeSetupPath(String raw) {
  if (_controlChar.hasMatch(raw)) return '路径不能包含控制字符';
  final normalized = raw.trim().replaceAll('\\', '/');
  if (normalized.startsWith('/') || _hasDrivePrefix(normalized)) {
    return '不能使用绝对路径或盘符路径';
  }
  final stripped = normalizeWorktreeSetupPath(raw);
  if (stripped.isEmpty) return '请输入相对路径';
  if (stripped.runes.length > worktreeSetupMaxPathChars) {
    return '路径长度不能超过 $worktreeSetupMaxPathChars 个字符';
  }
  for (final seg in stripped.split('/')) {
    if (seg.isEmpty || seg == '.' || seg == '..') {
      return '路径不能包含空路径段、. 或 ..';
    }
    final lower = seg.toLowerCase();
    if (lower == '.git' || lower == '.tap-code') {
      return '路径不能指向 .git 或 .tap-code';
    }
  }
  return null;
}

/// 兩條正規化相對路徑是否重疊（相同或互為父子目錄）。
bool worktreeSetupPathsOverlap(String a, String b) {
  final left = normalizeWorktreeSetupPath(a);
  final right = normalizeWorktreeSetupPath(b);
  if (left.isEmpty || right.isEmpty) return false;
  return left == right || left.startsWith('$right/') || right.startsWith('$left/');
}

/// 檢查 `link` 與 `copy` 清單之間是否存在重疊路徑。
String? validateWorktreeSetupOverlap(Iterable<String> link, Iterable<String> copy) {
  final links = [for (final item in link) normalizeWorktreeSetupPath(item)];
  for (final rawCopy in copy) {
    final c = normalizeWorktreeSetupPath(rawCopy);
    for (final l in links) {
      if (worktreeSetupPathsOverlap(c, l)) {
        return '复制路径「$c」与共享目录「$l」不能重叠';
      }
    }
  }
  return null;
}

/// 校驗單條 `setup` 初始化命令；合規時傳回 null。
String? validateWorktreeSetupCommand(String raw) {
  if (raw.contains('\n') || raw.contains('\r') || raw.contains('\u0000')) {
    return '命令不能包含换行';
  }
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '请输入初始化命令';
  if (trimmed.runes.length > worktreeSetupMaxCommandChars) {
    return '单条命令不能超过 $worktreeSetupMaxCommandChars 个字符';
  }
  return null;
}

@immutable
class WorktreeSetupConfig {
  const WorktreeSetupConfig({this.link = const [], this.copy = const [], this.setup = const []});

  factory WorktreeSetupConfig.fromJson(Json json) => WorktreeSetupConfig(
    link: [for (final item in _stringList(json['link'])) normalizeWorktreeSetupPath(item)],
    copy: [for (final item in _stringList(json['copy'])) normalizeWorktreeSetupPath(item)],
    setup: _stringList(json['setup']),
  );

  /// 從 `tap-code.json` 頂層物件讀取 `worktree` 設定（供 `ActionsSheet` 等顯示摘要）。
  factory WorktreeSetupConfig.fromProjectSettings(Map<String, Object?>? settings) {
    final wt = settings?['worktree'];
    if (wt is Map) {
      return WorktreeSetupConfig.fromJson(wt.cast<String, dynamic>());
    }
    return const WorktreeSetupConfig();
  }

  final List<String> link;
  final List<String> copy;
  final List<String> setup;

  bool get isEmpty => link.isEmpty && copy.isEmpty && setup.isEmpty;

  Json toJson({bool trustSetup = true}) => {'link': link, 'copy': copy, 'setup': setup, 'trustSetup': trustSetup};

  @override
  bool operator ==(Object other) =>
      other is WorktreeSetupConfig &&
      listEquals(other.link, link) &&
      listEquals(other.copy, copy) &&
      listEquals(other.setup, setup);

  @override
  int get hashCode => Object.hash(Object.hashAll(link), Object.hashAll(copy), Object.hashAll(setup));
}

/// 校驗整份 `WorktreeSetupConfig`；合規時傳回 null。
String? validateWorktreeSetupConfig(WorktreeSetupConfig config) {
  if (config.link.length > worktreeSetupMaxPaths) {
    return '共享目录最多填写 $worktreeSetupMaxPaths 个路径';
  }
  if (config.copy.length > worktreeSetupMaxPaths) {
    return '复制环境文件最多填写 $worktreeSetupMaxPaths 个路径';
  }
  if (config.setup.length > worktreeSetupMaxCommands) {
    return '初始化命令最多填写 $worktreeSetupMaxCommands 条';
  }
  for (final item in config.link) {
    final err = validateWorktreeSetupPath(item);
    if (err != null) return '共享目录「$item」：$err';
  }
  for (final item in config.copy) {
    final err = validateWorktreeSetupPath(item);
    if (err != null) return '复制路径「$item」：$err';
  }
  final overlap = validateWorktreeSetupOverlap(config.link, config.copy);
  if (overlap != null) return overlap;
  for (final cmd in config.setup) {
    final err = validateWorktreeSetupCommand(cmd);
    if (err != null) return err;
  }
  return null;
}

/// 簡短摘要（例如 `共享 1 · 复制 1 · 命令 1`）；未設定時傳回 null。
String? worktreeSetupSummary(WorktreeSetupConfig? config) {
  if (config == null || config.isEmpty) return null;
  final parts = <String>[
    if (config.link.isNotEmpty) '共享 ${config.link.length}',
    if (config.copy.isNotEmpty) '复制 ${config.copy.length}',
    if (config.setup.isNotEmpty) '命令 ${config.setup.length}',
  ];
  return parts.isEmpty ? null : parts.join(' · ');
}

@immutable
class WorktreeSetupCandidates {
  const WorktreeSetupCandidates({this.link = const [], this.copy = const []});

  factory WorktreeSetupCandidates.fromJson(Json json) => WorktreeSetupCandidates(
    link: [for (final item in _stringList(json['link'])) normalizeWorktreeSetupPath(item)],
    copy: [for (final item in _stringList(json['copy'])) normalizeWorktreeSetupPath(item)],
  );

  final List<String> link;
  final List<String> copy;
}

@immutable
class WorktreeSetupState {
  const WorktreeSetupState({
    required this.config,
    required this.candidates,
    required this.trusted,
    required this.commandsHash,
  });

  factory WorktreeSetupState.fromJson(Json json) => WorktreeSetupState(
    config: json['config'] is Map
        ? WorktreeSetupConfig.fromJson((json['config'] as Map).cast<String, dynamic>())
        : const WorktreeSetupConfig(),
    candidates: json['candidates'] is Map
        ? WorktreeSetupCandidates.fromJson((json['candidates'] as Map).cast<String, dynamic>())
        : const WorktreeSetupCandidates(),
    trusted: json['trusted'] != false,
    commandsHash: json['commandsHash'] is String ? json['commandsHash'] as String : '',
  );

  final WorktreeSetupConfig config;
  final WorktreeSetupCandidates candidates;
  final bool trusted;
  final String commandsHash;
}

@immutable
class WorktreeTrustReply {
  const WorktreeTrustReply({required this.trusted, this.setupState, this.setupError});

  factory WorktreeTrustReply.fromJson(Json json) => WorktreeTrustReply(
    trusted: json['trusted'] == true,
    setupState: json['setupState'] is String ? json['setupState'] as String : null,
    setupError: json['setupError'] is String ? json['setupError'] as String : null,
  );

  final bool trusted;
  final String? setupState;
  final String? setupError;
}
