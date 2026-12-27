// 核心池 A／B 端資料模型、狀態文案、規則驗證、敏感路徑辨識與 HTTP 接口封裝。
// 接口欄位以 main 上 server/src/pool/{http,shares,transactions,resolve,peers,snapshot,replicas,pushes,flows}.rs 為準；
// 狀態與錯誤文案與後端共享資料夾接口對齊。
import 'package:flutter/foundation.dart';

import '../api/api.dart';
import '../api/models.dart' show Session;
import 'git.dart' show GitOperation, GitStatus;
import 'paths.dart';
import 'session_list.dart' show visibleSessions;

/// 常用排除預設。
const poolExcludePresets = <String>[
  'node_modules/',
  'target/',
  'build/',
  'dist/',
  '*.log',
  '.DS_Store',
  '.env',
  '.env.*',
];

/// 後端限制常數（對齊 server/src/pool/shares.rs 與 snapshot.rs）。
const poolShareNameMax = 60;
const poolExcludeRuleMaxCount = 500;
const poolExcludeRuleMaxLen = 256;

/// 較耗時的掃描、建立、寫回與重建歷史操作逾時。
const poolLongTimeout = Duration(seconds: 60);

/// 副本首次取得（git clone）與遠端池化執行：新版後端先回 202、之後查進度（見 [PoolTransfer]），舊版後端一次等到底（它的上限是
/// 120 秒，加上啟動緩衝）。
const poolCloneTimeout = Duration(seconds: 135);

/// 推送本地改動回來源：先提交、再經 git push 等來源寫回，可能要幾十秒；與首次取得同級別逾時。
const poolPushTimeout = Duration(seconds: 135);

T? _as<T>(Object? value) => value is T ? value : null;
int? _int(Object? value) => value is num ? value.toInt() : null;
List<String> _strings(Object? value) => [
  if (value is List)
    for (final item in value)
      if (item is String) item,
];

/// A 端共享資料夾檢視（`ShareView`，server/src/pool/shares.rs:52）。
class PoolShare {
  const PoolShare({
    required this.id,
    required this.name,
    required this.path,
    required this.state,
    this.excludes = const [],
    this.useGitignore = false,
    this.epoch = 1,
    this.peers = const [],
    this.head,
    this.appliedCommit,
    this.blockedTx,
    this.createdAt = 0,
    this.updatedAt = 0,
    this.branch,
    this.versioned,
    this.syncState,
  });

  factory PoolShare.fromJson(Map<String, dynamic> json) => PoolShare(
    id: _as<String>(json['id']) ?? '',
    name: _as<String>(json['name']) ?? '',
    path: _as<String>(json['path']) ?? '',
    state: _as<String>(json['state']) ?? 'active',
    excludes: _strings(json['excludes']),
    useGitignore: json['useGitignore'] == true,
    epoch: _int(json['epoch']) ?? 1,
    peers: _strings(json['peers']),
    head: _as<String>(json['head']),
    appliedCommit: _as<String>(json['appliedCommit']),
    blockedTx: _as<String>(json['blockedTx']),
    createdAt: _int(json['createdAt']) ?? 0,
    updatedAt: _int(json['updatedAt']) ?? 0,
    branch: _as<String>(json['branch']),
    versioned: json['versioned'] is bool ? json['versioned'] as bool : null,
    syncState: _as<String>(json['syncState']),
  );

  final String id;
  final String name;
  final String path;

  /// `active` | `paused` | `blocked` | `missing`
  final String state;
  final List<String> excludes;
  final bool useGitignore;
  final int epoch;
  final List<String> peers;
  final String? head;
  final String? appliedCommit;
  final String? blockedTx;
  final int createdAt;
  final int updatedAt;

  /// 目前共享的分支名（來源暫停或舊版核心時為 null）。
  final String? branch;

  /// 來源資料夾是否為 Git 倉庫（`false` 表示非 Git 本地資料夾；舊版核心省略時為 null）。
  final bool? versioned;

  /// `active` | `paused_detached` | `paused_rebase`；未知或舊版核心時為 null。
  final String? syncState;

  bool get isBlocked => state == 'blocked';
  bool get isPaused => state == 'paused';
  bool get isMissing => state == 'missing';
  bool get isActive => state == 'active';
  bool get isSourcePaused => isPoolSyncPaused(syncState);
  bool get isUnversioned => versioned == false;
}

/// `GET /pool/shares` 回傳內容。
class PoolSharesList {
  const PoolSharesList({required this.shares, required this.writable});

  factory PoolSharesList.fromJson(Map<String, dynamic> json) => PoolSharesList(
    shares: [
      if (json['shares'] is List)
        for (final item in json['shares'] as List)
          if (item is Map) PoolShare.fromJson(item.cast<String, dynamic>()),
    ],
    writable: json['writable'] == true,
  );

  final List<PoolShare> shares;
  final bool writable;

  bool get hasBlocked => shares.any((s) => s.isBlocked);
}

/// A 端已登記的執行內核（`GET /pool/peers`，server/src/pool/peers.rs:22）。
class PoolPeer {
  const PoolPeer({
    required this.backendId,
    required this.name,
    this.version = '',
    this.seenAt = 0,
    this.deviceValid = true,
    this.serverId,
    this.reverseCapable = false,
    this.connected = true,
  });

  factory PoolPeer.fromJson(Map<String, dynamic> json) => PoolPeer(
    backendId: _as<String>(json['backendId']) ?? '',
    name: _as<String>(json['name']) ?? '',
    version: _as<String>(json['version']) ?? '',
    seenAt: _int(json['seenAt']) ?? 0,
    deviceValid: json['deviceValid'] != false,
    serverId: switch (_as<String>(json['serverId'])?.trim()) {
      final v? when v.isNotEmpty => v,
      _ => null,
    },
    reverseCapable: json['reverseCapable'] == true,
    connected: json['connected'] != false,
  );

  final String backendId;
  final String name;
  final String version;
  final int seenAt;
  final bool deviceValid;

  /// 當此對端同時存在於 A 的已新增遠端伺服器清單（`servers`）時對應的 `serverId`。
  final String? serverId;

  /// 此對端是否支援主導端外連反向多路通道（`capabilities.kernelPoolReverse`）。
  final bool reverseCapable;

  /// 目前是否與本機保持連線。
  final bool connected;
}

/// 開始等對方登記時已登記的執行內核（ID → 裝置憑據是否有效），之後照它找出新登記的。
Map<String, bool> poolPeerBaseline(List<PoolPeer> peers) => {
  for (final peer in peers)
    if (peer.backendId.isNotEmpty) peer.backendId: peer.deviceValid,
};

/// [baseline] 之後新登記的執行內核：之前沒有的，或之前憑據已失效、重新配對後有效的。最近一次登記也會更新 `seenAt`，
/// 但讀取共享時同樣會更新，不能拿來判斷。
List<PoolPeer> newlyRegisteredPeers(Map<String, bool> baseline, List<PoolPeer> peers) => [
  for (final peer in peers)
    if (peer.backendId.isNotEmpty && peer.deviceValid && baseline[peer.backendId] != true) peer,
];

/// 網址的主機是否只有本機連得到（`localhost`、`127.0.0.0/8`、`::1` 與對應到 127 的 IPv6）：
/// 填給另一台執行內核也連不上，共享文件夹的「本机网址」要提醒對方換一個位址。
bool isLoopbackAddress(String address) {
  final host = (Uri.tryParse(address.trim())?.host ?? '').toLowerCase();
  if (host.isEmpty) return false;
  if (host == 'localhost' || host.endsWith('.localhost')) return true;
  try {
    return Uri.parseIPv4Address(host).first == 127;
  } on FormatException {
    // 不是 IPv4，往下試 IPv6。
  }
  try {
    final bytes = Uri.parseIPv6Address(host);
    final leading = bytes.sublist(0, 10).every((byte) => byte == 0);
    final loopback = leading && bytes.sublist(10, 15).every((byte) => byte == 0) && bytes[15] == 1;
    final mapped = leading && bytes[10] == 0xff && bytes[11] == 0xff && bytes[12] == 127;
    return loopback || mapped;
  } on FormatException {
    return false;
  }
}

/// 預覽條目（`PreviewEntry`，server/src/pool/snapshot.rs:221）。
class PoolPreviewEntry {
  const PoolPreviewEntry({
    required this.path,
    required this.kind,
    required this.bytes,
    this.files,
    this.executable = false,
  });

  factory PoolPreviewEntry.fromJson(Map<String, dynamic> json) => PoolPreviewEntry(
    path: _as<String>(json['path']) ?? '',
    kind: _as<String>(json['kind']) ?? 'file',
    bytes: _int(json['bytes']) ?? 0,
    files: _int(json['files']),
    executable: json['executable'] == true,
  );

  final String path;

  /// `dir` | `file`
  final String kind;
  final int bytes;
  final int? files;
  final bool executable;

  bool get isDir => kind == 'dir';
}

/// 預覽結果（`POST /pool/shares/preview`，server/src/pool/snapshot.rs:234）。
/// 若後端回傳 `sensitive` 則直接使用；否則由前兩層 `entries` 依疑似敏感檔名規則辨識。
class PoolPreview {
  const PoolPreview({
    required this.files,
    required this.bytes,
    required this.excluded,
    this.gitignoreExcluded = 0,
    this.gitignoreExcludedSamples = const [],
    required this.tooLarge,
    required this.unsupported,
    required this.sensitive,
    required this.entries,
  });

  factory PoolPreview.fromJson(Map<String, dynamic> json) {
    final entries = [
      if (json['entries'] is List)
        for (final item in json['entries'] as List)
          if (item is Map) PoolPreviewEntry.fromJson(item.cast<String, dynamic>()),
    ];
    final hasSensitiveField = json['sensitive'] is List;
    final sensitive = hasSensitiveField
        ? _strings(json['sensitive'])
        : detectSensitivePaths([
            for (final e in entries)
              if (!e.isDir) e.path,
          ]);
    return PoolPreview(
      files: _int(json['files']) ?? 0,
      bytes: _int(json['bytes']) ?? 0,
      excluded: _int(json['excluded']) ?? 0,
      gitignoreExcluded: _int(json['gitignoreExcluded']) ?? 0,
      gitignoreExcludedSamples: _strings(json['gitignoreExcludedSamples']),
      tooLarge: _int(json['tooLarge']) ?? 0,
      unsupported: _int(json['unsupported']) ?? 0,
      sensitive: sensitive,
      entries: entries,
    );
  }

  final int files;
  final int bytes;
  final int excluded;
  final int gitignoreExcluded;
  final List<String> gitignoreExcludedSamples;
  final int tooLarge;
  final int unsupported;
  final List<String> sensitive;
  final List<PoolPreviewEntry> entries;
}

/// 檔案版本摘要（`Blob`，server/src/pool/journal.rs:46）。
class PoolBlob {
  const PoolBlob({required this.mode, required this.oid, required this.bytes});

  static PoolBlob? fromJson(Object? json) {
    if (json is! Map) return null;
    final map = json.cast<String, dynamic>();
    return PoolBlob(mode: _int(map['mode']) ?? 0, oid: _as<String>(map['oid']) ?? '', bytes: _int(map['bytes']) ?? 0);
  }

  final int mode;
  final String oid;
  final int bytes;

  /// POSIX 0o100755（33261）表示可執行檔。
  bool get executable => (mode & 0x49) != 0;
}

/// 寫回事務裡的單筆檔案項目（`Item` 或衝突展開項目，server/src/pool/resolve.rs:224）。
class PoolTxItem {
  const PoolTxItem({
    required this.path,
    this.before,
    this.after,
    this.state,
    this.reason,
    this.currentBytes,
    this.currentModifiedAt,
    this.selectable,
  });

  factory PoolTxItem.fromJson(Map<String, dynamic> json) => PoolTxItem(
    path: _as<String>(json['path']) ?? '',
    before: PoolBlob.fromJson(json['before']),
    after: PoolBlob.fromJson(json['after']),
    state: _as<String>(json['state']),
    reason: _as<String>(json['reason']),
    currentBytes: _int(json['currentBytes']),
    currentModifiedAt: _int(json['currentModifiedAt']),
    selectable: _as<bool>(json['selectable']),
  );

  final String path;
  final PoolBlob? before;
  final PoolBlob? after;

  /// 衝突檢視時為 `applied` | `conflict` | `pending`；歷史清單通常為 null。
  final String? state;
  final String? reason;
  final int? currentBytes;
  final int? currentModifiedAt;

  /// 衝突的檔能不能單獨選擇採用哪一方；null 是舊版執行內核，沒有逐檔選擇與內容對照。
  final bool? selectable;

  /// 依 `before`/`after` 判斷變動類型。
  String get changeKind {
    if (before == null && after != null) return 'added';
    if (before != null && after == null) return 'deleted';
    if (before != null && after != null && before!.oid == after!.oid && before!.mode != after!.mode) {
      return 'mode';
    }
    return 'modified';
  }

  String get changeLabel => switch (changeKind) {
    'added' => '新增',
    'deleted' => '删除',
    'mode' => '权限变更',
    _ => '修改',
  };
}

/// 寫回事務詳情裡來源資料夾目前狀態（`source`，server/src/pool/transactions.rs:124）。
class PoolSourceBranchInfo {
  const PoolSourceBranchInfo({this.branch, this.versioned, this.syncState});

  static PoolSourceBranchInfo? fromJson(Object? json) {
    if (json is! Map) return null;
    final map = json.cast<String, dynamic>();
    return PoolSourceBranchInfo(
      branch: _as<String>(map['branch']),
      versioned: map['versioned'] is bool ? map['versioned'] as bool : null,
      syncState: _as<String>(map['syncState']),
    );
  }

  final String? branch;
  final bool? versioned;
  final String? syncState;
}

/// 停下或放棄寫回後留在共享資料夾裡的暫存檔（`leftovers[]`，server/src/pool/writeback.rs:1245）。
class PoolTxLeftover {
  const PoolTxLeftover({required this.path, required this.file, required this.kind, required this.occupied});

  factory PoolTxLeftover.fromJson(Map<String, dynamic> json) => PoolTxLeftover(
    path: _as<String>(json['path']) ?? '',
    file: _as<String>(json['file']) ?? '',
    kind: _as<String>(json['kind']) ?? '',
    occupied: json['occupied'] == true,
  );

  final String path;
  final String file;

  /// `original`（移開的原內容）| `incoming`（尚未放上的新內容）
  final String kind;
  final bool occupied;

  String describe() => switch (kind) {
    'original' when !occupied => '$path 的原内容在 $file，原位置目前没有文件，请自行改回原来的名称。',
    'original' => '$path 的原内容在 $file。',
    'incoming' => '$path 尚未写入的新内容在 $file，确认不需要后可以删除。',
    _ => '$path（$file）',
  };
}

/// `recovery_required` 事務詳情畫面應呈現的分支（由上往下取第一個符合）。
enum PoolRecoveryViewMode {
  /// 來源已回到事務分支，且正在等待或有未完成的處理方式：可「继续写回」。
  canContinue,

  /// `seen` 與 `abandonSeen` 同時有值（例如升級前沒有記錄分支的舊寫回遇到 Git 來源）：
  /// 照一般衝突畫面顯示四種處理方式，並另外提供「放弃写回」。
  conflictOrAbandon,

  /// 找不到共享資料夾（可能尚未掛載），可於不再使用時「放弃写回」。
  missingFolderAbandon,

  /// 來源不在事務分支上且允許放棄寫回：顯示暫停提示、「放弃写回」與「重试」。
  pausedAbandon,

  /// `seen` 為 null 但有明確 `reason`：直接顯示原因，僅提供刷新。
  blockedReasonOnly,

  /// 一般衝突畫面：顯示四種處理方式。
  normalConflict,
}

const poolMissingFolderReason = '找不到共享的文件夹，可能尚未挂载';

/// 依詳情欄位優先順序決定 `recovery_required` 事務詳情的畫面分支。
PoolRecoveryViewMode poolRecoveryViewMode(PoolTransaction tx) {
  final txBranch = tx.branch?.trim() ?? '';
  final sourceBranch = tx.source?.branch?.trim() ?? '';
  final sameBranch = txBranch.isNotEmpty && sourceBranch.isNotEmpty && sourceBranch == txBranch;
  if (sameBranch && (tx.waiting || (tx.unfinished != null && tx.unfinished!.isNotEmpty))) {
    return PoolRecoveryViewMode.canContinue;
  }
  final seen = tx.seen?.trim() ?? '';
  final abandonSeen = tx.abandonSeen?.trim() ?? '';
  if (seen.isNotEmpty && abandonSeen.isNotEmpty) {
    return PoolRecoveryViewMode.conflictOrAbandon;
  }
  if (abandonSeen.isNotEmpty && tx.reason?.trim() == poolMissingFolderReason) {
    return PoolRecoveryViewMode.missingFolderAbandon;
  }
  if (abandonSeen.isNotEmpty) {
    return PoolRecoveryViewMode.pausedAbandon;
  }
  final reason = tx.reason?.trim() ?? '';
  if (seen.isEmpty && reason.isNotEmpty) {
    return PoolRecoveryViewMode.blockedReasonOnly;
  }
  return PoolRecoveryViewMode.normalConflict;
}

/// 單筆寫回事務（`TransactionSummary` 與 `GET /pool/shares/{id}/transactions/{tx}` 詳情）。
class PoolTransaction {
  const PoolTransaction({
    required this.id,
    required this.shareId,
    required this.state,
    this.resolution,
    this.oldCommit,
    this.newCommit,
    this.backendId,
    this.deviceId,
    this.session,
    this.stream,
    this.items = const [],
    this.message,
    this.createdAt = 0,
    this.updatedAt = 0,
    this.writable = false,
    this.seen,
    this.skipped = const [],
    this.theirs = const [],
    this.artifacts = false,
    this.artifactsPath,
    this.artifactsExpireAt,
    this.reason,
    this.branch,
    this.source,
    this.waiting = false,
    this.unfinished,
    this.abandonSeen,
    this.leftovers,
  });

  factory PoolTransaction.fromJson(Map<String, dynamic> json) => PoolTransaction(
    id: _as<String>(json['id']) ?? '',
    shareId: _as<String>(json['shareId']) ?? '',
    state: _as<String>(json['state']) ?? '',
    resolution: _as<String>(json['resolution']),
    oldCommit: _as<String>(json['old']),
    newCommit: _as<String>(json['new']),
    backendId: _as<String>(json['backendId']),
    deviceId: _as<String>(json['deviceId']),
    session: _as<String>(json['session']),
    stream: _as<String>(json['stream']),
    items: [
      if (json['items'] is List)
        for (final item in json['items'] as List)
          if (item is Map) PoolTxItem.fromJson(item.cast<String, dynamic>()),
    ],
    message: _as<String>(json['message']),
    createdAt: _int(json['createdAt']) ?? 0,
    updatedAt: _int(json['updatedAt']) ?? 0,
    writable: json['writable'] == true,
    seen: _as<String>(json['seen']),
    skipped: _strings(json['skipped']),
    theirs: _strings(json['theirs']),
    artifacts: json['artifacts'] == true,
    artifactsPath: _as<String>(json['artifactsPath']),
    artifactsExpireAt: _int(json['artifactsExpireAt']),
    reason: _as<String>(json['reason']),
    branch: _as<String>(json['branch']),
    source: PoolSourceBranchInfo.fromJson(json['source']),
    waiting: json['waiting'] == true,
    unfinished: _as<String>(json['unfinished']),
    abandonSeen: _as<String>(json['abandonSeen']),
    // `leftovers` 為 null 表示讀不到共享資料夾，絕不可正規化成空清單或顯示成「没有」。
    leftovers: json['leftovers'] is List
        ? [
            for (final item in json['leftovers'] as List)
              if (item is Map) PoolTxLeftover.fromJson(item.cast<String, dynamic>()),
          ]
        : null,
  );

  final String id;
  final String shareId;

  /// `prepared` | `accepted` | `applying` | `synced` | `aborted` | `recovery_required` | `resolved` | `abandoned`
  final String state;

  /// `retry` | `apply_b` | `keep_a` | `restore` | `abandoned`
  final String? resolution;
  final String? oldCommit;
  final String? newCommit;
  final String? backendId;
  final String? deviceId;
  final String? session;
  final String? stream;
  final List<PoolTxItem> items;
  final String? message;
  final int createdAt;
  final int updatedAt;
  final bool writable;
  final String? seen;
  final List<String> skipped;

  /// 逐檔選擇時採用對方版本的檔案。
  final List<String> theirs;
  final bool artifacts;
  final String? artifactsPath;
  final int? artifactsExpireAt;
  final String? reason;
  final String? branch;
  final PoolSourceBranchInfo? source;
  final bool waiting;

  /// 上次已選但尚未做完的處理方式：`retry` | `apply_b` | `keep_a` | `restore` | null。
  final String? unfinished;

  /// 放棄寫回時要帶回的識別；null 表示目前不能放棄，不顯示按鈕。
  final String? abandonSeen;

  /// 留在共享資料夾裡的暫存檔；null 表示目前無法讀取資料夾。
  final List<PoolTxLeftover>? leftovers;

  bool get isRecoveryRequired => state == 'recovery_required';
  bool get isAbandoned => state == 'abandoned';
  String get displayBranch => (branch != null && branch!.trim().isNotEmpty) ? branch!.trim() : 'main';

  List<PoolTxItem> get conflictItems => [
    for (final i in items)
      if (i.state == 'conflict') i,
  ];
  List<PoolTxItem> get appliedItems => [
    for (final i in items)
      if (i.state == 'applied') i,
  ];
  List<PoolTxItem> get pendingItems => [
    for (final i in items)
      if (i.state == 'pending') i,
  ];
}

/// `POST /pool/shares/{id}/transactions/{tx}/abandon` 回傳內容。
class PoolAbandonResult {
  const PoolAbandonResult({required this.id, required this.state, this.message, this.leftovers});

  factory PoolAbandonResult.fromJson(Map<String, dynamic> json) => PoolAbandonResult(
    id: _as<String>(json['id']) ?? '',
    state: _as<String>(json['state']) ?? 'abandoned',
    message: _as<String>(json['message']),
    leftovers: json['leftovers'] is List
        ? [
            for (final item in json['leftovers'] as List)
              if (item is Map) PoolTxLeftover.fromJson(item.cast<String, dynamic>()),
          ]
        : null,
  );

  final String id;
  final String state;
  final String? message;
  final List<PoolTxLeftover>? leftovers;
}

/// `GET /pool/shares/{id}` 回傳內容（`ShareDetail`，server/src/pool/shares.rs:89）。
class PoolShareDetail {
  const PoolShareDetail({required this.share, required this.transactions, required this.writable});

  factory PoolShareDetail.fromJson(Map<String, dynamic> json) => PoolShareDetail(
    share: PoolShare.fromJson(json),
    transactions: [
      if (json['transactions'] is List)
        for (final item in json['transactions'] as List)
          if (item is Map) PoolTransaction.fromJson(item.cast<String, dynamic>()),
    ],
    writable: json['writable'] == true,
  );

  final PoolShare share;
  final List<PoolTransaction> transactions;
  final bool writable;
}

/// `GET /pool/shares/{id}/transactions` 分頁回傳內容。
class PoolTxPage {
  const PoolTxPage({required this.transactions, this.nextBefore});

  factory PoolTxPage.fromJson(Map<String, dynamic> json) => PoolTxPage(
    transactions: [
      if (json['transactions'] is List)
        for (final item in json['transactions'] as List)
          if (item is Map) PoolTransaction.fromJson(item.cast<String, dynamic>()),
    ],
    nextBefore: _as<String>(json['nextBefore']),
  );

  final List<PoolTransaction> transactions;
  final String? nextBefore;
}

/// `POST /pool/shares/{id}/transactions/{tx}/resolve` 回傳內容。
class PoolResolveResult {
  const PoolResolveResult({
    required this.id,
    required this.state,
    this.resolution,
    this.head,
    this.skipped = const [],
    this.theirs = const [],
  });

  factory PoolResolveResult.fromJson(Map<String, dynamic> json) => PoolResolveResult(
    id: _as<String>(json['id']) ?? '',
    state: _as<String>(json['state']) ?? '',
    resolution: _as<String>(json['resolution']),
    head: _as<String>(json['head']),
    skipped: _strings(json['skipped']),
    theirs: _strings(json['theirs']),
  );

  final String id;
  final String state;
  final String? resolution;
  final String? head;
  final List<String> skipped;

  /// 逐檔選擇時採用對方版本的檔案。
  final List<String> theirs;
}

/// 一個檔案的差異。衝突檔案（`GET …/transactions/{tx}/diff`）：`-` 是本機目前的內容，`+` 是推送過來的內容；推送前的改動
/// （`push-preview` 帶 `path`）：`-` 是目前的提交，`+` 是工作目錄。
class PoolFileDiff {
  const PoolFileDiff({required this.kind, this.text = '', this.truncated = false});

  factory PoolFileDiff.fromJson(Map<String, dynamic> json) => PoolFileDiff(
    kind: _as<String>(json['kind']) ?? 'text',
    text: _as<String>(json['diff']) ?? '',
    truncated: json['truncated'] == true,
  );

  /// `text` | `binary` | `too_large` | `same`
  final String kind;
  final String text;
  final bool truncated;

  /// 沒有文字可對照時的說明；`same` 的說明照畫面各自寫。
  String? get note => switch (kind) {
    'binary' => '二进制文件，无法显示差异。',
    'too_large' => '文件超过 1 MB，不显示差异。',
    _ => null,
  };
}

/// 事件連線收到的 `{type: "pool", ...}` 通知（server/src/events.rs:338-343、pool/flows.rs:17-27）。
class PoolEvent {
  const PoolEvent({this.refresh = false, this.shareId, this.tx, this.replicaId, this.stream, this.state});

  static PoolEvent? fromMessage(Map<String, dynamic> message) {
    if (message['type'] != 'pool') return null;
    return PoolEvent(
      refresh: message['refresh'] == true,
      shareId: _as<String>(message['shareId']),
      tx: _as<String>(message['tx']),
      replicaId: _as<String>(message['replicaId']),
      stream: _as<String>(message['stream']),
      state: _as<String>(message['state']),
    );
  }

  final bool refresh;
  final String? shareId;
  final String? tx;
  final String? replicaId;
  final String? stream;
  final String? state;

  bool get affectsShares => refresh || shareId != null;
  bool get affectsReplicas => refresh || replicaId != null;
}

/// B 端來源伺服器摘要（`GET /pool/replicas` 的 `servers[]`，server/src/pool/http.rs:376）。
class PoolSourceServer {
  const PoolSourceServer({
    required this.id,
    required this.name,
    this.backendId = '',
    required this.connected,
    required this.paired,
  });

  factory PoolSourceServer.fromJson(Map<String, dynamic> json) => PoolSourceServer(
    id: _as<String>(json['id']) ?? '',
    name: _as<String>(json['name']) ?? '',
    backendId: _as<String>(json['backendId']) ?? '',
    connected: json['connected'] == true,
    paired: json['paired'] == true,
  );

  final String id;
  final String name;

  /// 來源執行內核的識別；經反向通道登記的來源以它當 [id]，同一台可能另有一筆自己添加的伺服器。舊版後端沒有時是空字串。
  final String backendId;

  /// 同一台來源的共同識別。
  String get machine => backendId.isNotEmpty ? backendId : id;

  /// 來源主動連回來的登記（不是自己添加的伺服器）。
  bool get isReverse => id == backendId;
  final bool connected;
  final bool paired;
}

/// 來源伺服器回傳的可用共享項目（`GET /pool/servers/{id}/available`，server/src/pool/peers.rs:32）。
class PoolAvailableShare {
  const PoolAvailableShare({
    required this.id,
    required this.name,
    required this.state,
    this.epoch = 1,
    this.head,
    this.branch,
    this.versioned,
    this.syncState,
  });

  factory PoolAvailableShare.fromJson(Map<String, dynamic> json) => PoolAvailableShare(
    id: _as<String>(json['id']) ?? '',
    name: _as<String>(json['name']) ?? '',
    state: _as<String>(json['state']) ?? 'active',
    epoch: _int(json['epoch']) ?? 1,
    head: _as<String>(json['head']),
    branch: _as<String>(json['branch']),
    versioned: json['versioned'] is bool ? json['versioned'] as bool : null,
    syncState: _as<String>(json['syncState']),
  );

  final String id;
  final String name;

  /// `active` | `paused` | `blocked` | `missing`
  final String state;
  final int epoch;
  final String? head;
  final String? branch;
  final bool? versioned;
  final String? syncState;

  bool get isSourcePaused => isPoolSyncPaused(syncState);
  bool get isUnversioned => versioned == false;
}

/// B 端一次推送收據（`pool_pushes`，server/src/pool/pushes.rs:23）。
class PoolPush {
  const PoolPush({
    required this.stream,
    required this.replicaId,
    this.session,
    this.tx,
    required this.state,
    this.message,
    this.createdAt = 0,
    this.updatedAt = 0,
    this.commit,
    this.items,
    this.resolution,
  });

  factory PoolPush.fromJson(Map<String, dynamic> json) => PoolPush(
    stream: _as<String>(json['stream']) ?? '',
    replicaId: _as<String>(json['replicaId']) ?? '',
    session: _as<String>(json['session']),
    tx: _as<String>(json['tx']),
    state: _as<String>(json['state']) ?? 'unknown',
    message: _as<String>(json['message']),
    createdAt: _int(json['createdAt']) ?? 0,
    updatedAt: _int(json['updatedAt']) ?? 0,
    commit: _as<String>(json['commit']),
    items: _int(json['items']),
    resolution: _as<String>(json['resolution']),
  );

  final String stream;
  final String replicaId;
  final String? session;
  final String? tx;

  /// `synced` | `applying` | `conflict` | `resolved` | `not_received` | `unknown`
  final String state;
  final String? message;
  final int createdAt;
  final int updatedAt;
  final String? commit;
  final int? items;
  final String? resolution;

  bool get isSynced => state == 'synced';
  bool get needsRecheck => state == 'unknown' || state == 'applying';
}

/// B 端副本本地工作區相對 origin 的狀態（`GET /pool/replicas` 每一筆的 `local`）。
class PoolReplicaLocal {
  const PoolReplicaLocal({
    this.dirty = 0,
    this.ahead = 0,
    this.behind = 0,
    this.canFastForward = false,
    this.unrelated = false,
  });

  static PoolReplicaLocal? fromJson(Object? json) {
    if (json is! Map) return null;
    final map = json.cast<String, dynamic>();
    return PoolReplicaLocal(
      dirty: _int(map['dirty']) ?? 0,
      ahead: _int(map['ahead']) ?? 0,
      behind: _int(map['behind']) ?? 0,
      canFastForward: map['canFastForward'] == true,
      unrelated: map['unrelated'] == true,
    );
  }

  /// 未提交改動的檔案數。
  final int dirty;

  /// 本地領先 origin 的提交數（尚未推送）。
  final int ahead;

  /// 本地落後 origin 的提交數（已取得、尚未合入）。
  final int behind;
  final bool canFastForward;

  /// 本地分支與來源同名分支沒有共同歷史（來源撤下後重新建立）。
  final bool unrelated;

  /// 有可以推送回來源的改動（未提交的檔或未推送的提交）。
  bool get hasLocalChanges => dirty > 0 || ahead > 0;
}

/// B 端共享副本（`pool_replicas` + `latestPush`，server/src/pool/replicas.rs:38、http.rs:357）。
class PoolReplica {
  const PoolReplica({
    required this.id,
    required this.serverId,
    required this.folderId,
    required this.name,
    required this.path,
    required this.state,
    this.epoch = 1,
    this.createdAt = 0,
    this.clonedAt,
    this.checkedAt,
    this.serverName = '',
    this.sourceEpoch,
    this.remoteHead,
    this.branch,
    this.head,
    this.hasUpdate = false,
    this.error,
    this.needsConfirmation = false,
    this.latestPush,
    this.local,
    this.sourceChanged = false,
    this.quickSync = false,
    this.sourceBranch,
    this.sourceVersioned,
    this.sourcePaused,
    this.sourceState,
    this.branchFromSource,
    this.queuedPush,
    this.queuesPush = false,
  });

  factory PoolReplica.fromJson(Map<String, dynamic> json) => PoolReplica(
    id: _as<String>(json['id']) ?? '',
    serverId: _as<String>(json['serverId']) ?? '',
    folderId: _as<String>(json['folderId']) ?? '',
    name: _as<String>(json['name']) ?? '',
    path: _as<String>(json['path']) ?? '',
    state: _as<String>(json['state']) ?? 'not_cloned',
    epoch: _int(json['epoch']) ?? 1,
    createdAt: _int(json['createdAt']) ?? 0,
    clonedAt: _int(json['clonedAt']),
    checkedAt: _int(json['checkedAt']),
    serverName: _as<String>(json['serverName']) ?? '',
    sourceEpoch: _int(json['sourceEpoch']),
    remoteHead: _as<String>(json['remoteHead']),
    branch: _as<String>(json['branch']),
    head: _as<String>(json['head']),
    hasUpdate: json['hasUpdate'] == true,
    error: _as<String>(json['error']),
    needsConfirmation: json['needsConfirmation'] == true,
    latestPush: json['latestPush'] is Map
        ? PoolPush.fromJson((json['latestPush'] as Map).cast<String, dynamic>())
        : null,
    local: PoolReplicaLocal.fromJson(json['local']),
    sourceChanged: json['sourceChanged'] == true,
    // 新後端每一筆都帶 `local`（可能是 null）與 `sourceChanged`；舊後端兩個都沒有，也沒有一鍵更新與推送的接口。
    quickSync: json.containsKey('local') || json['sourceChanged'] is bool,
    sourceBranch: _as<String>(json['sourceBranch']),
    sourceVersioned: json['sourceVersioned'] is bool ? json['sourceVersioned'] as bool : null,
    sourcePaused: json['sourcePaused'] is bool ? json['sourcePaused'] as bool : null,
    sourceState: _as<String>(json['sourceState']),
    branchFromSource: json['branchFromSource'] is bool ? json['branchFromSource'] as bool : null,
    queuedPush: json['queuedPush'] is Map
        ? PoolQueuedPush.fromJson((json['queuedPush'] as Map).cast<String, dynamic>())
        : null,
    queuesPush: json.containsKey('queuedPush'),
  );

  final String id;
  final String serverId;
  final String folderId;
  final String name;
  final String path;

  /// `not_cloned` | `cloning` | `ready` | `disconnected` | `disabled` | `paused` | `blocked` | `revoked` | `missing` | `rebuilt`
  final String state;
  final int epoch;
  final int createdAt;
  final int? clonedAt;
  final int? checkedAt;
  final String serverName;
  final int? sourceEpoch;
  final String? remoteHead;
  final String? branch;
  final String? head;
  final bool hasUpdate;
  final String? error;
  final bool needsConfirmation;
  final PoolPush? latestPush;

  /// 本地工作區相對 origin 的狀態；尚未取得、不在分支上或讀不到時是 null。
  final PoolReplicaLocal? local;

  /// 來源有尚未取得的改動（還不知道幾個提交）；為 true 時 [hasUpdate] 也是 true。
  final bool sourceChanged;

  /// 後端支援一鍵更新（`POST /pool/replicas/{id}/update`）與推送（`.../push`）：照 `local`、`sourceChanged` 欄位在不在判斷。
  final bool quickSync;

  /// 來源目前所在分支（舊版來源省略時為 null）。
  final String? sourceBranch;

  /// 來源是否為 Git 倉庫（`false` 表示非 Git 本地資料夾；舊版省略時為 null）。
  final bool? sourceVersioned;

  /// 來源是否暫停同步。
  final bool? sourcePaused;

  /// 來源暫停同步時的具體狀態（例如 `paused_no_git`、`paused_detached`、`paused_rebase`、`paused_other`；舊版省略時為 null）。
  final String? sourceState;

  /// 本地分支是否來自來源（後端若明確帶出時優先採用；null 時依 `local != null` 輔助判斷）。
  final bool? branchFromSource;

  /// 離線時記下、等來源恢復連線再送出的推送。
  final PoolQueuedPush? queuedPush;

  /// 後端支援離線時先記下推送（照 `queuedPush` 欄位在不在判斷）。
  final bool queuesPush;

  /// 已記下的推送包含目前全部的改動：沒有新的可以再推。
  bool get pushQueued =>
      queuedPush != null && queuedPush!.waiting && queuedPush!.commit == head && (local?.dirty ?? 0) == 0;

  bool get isCloned => clonedAt != null;
  bool get isNotCloned => state == 'not_cloned';
  bool get isCloning => state == 'cloning';
  bool get isReady => state == 'ready';
  bool get isBlocked => state == 'blocked';
  bool get isDisconnected => state == 'disconnected';
  bool get isRevoked => state == 'revoked';
  bool get isRebuilt => state == 'rebuilt';
  bool get hasUnknownPush => latestPush?.needsRecheck == true;
  bool get isSourcePaused => sourcePaused == true || isPoolSyncPaused(sourceState);
  bool get isSourceUnversioned => sourceVersioned == false;
  bool get isUnrelated => local?.unrelated == true;

  /// 顯示用分支名：優先本地分支，再來來源分支，舊版都缺時退回 `main`。
  String get displayBranch {
    if (branch != null && branch!.isNotEmpty) return branch!;
    if (sourceBranch != null && sourceBranch!.isNotEmpty) return sourceBranch!;
    return 'main';
  }

  /// 有效的來源分支名（舊版來源省略時為 `main`）。
  String get effectiveSourceBranch => (sourceBranch != null && sourceBranch!.isNotEmpty) ? sourceBranch! : 'main';
}

/// `GET /pool/replicas` 回傳內容（server/src/pool/http.rs:379）。
class PoolReplicasList {
  const PoolReplicasList({required this.replicas, required this.servers, required this.writable});

  factory PoolReplicasList.fromJson(Map<String, dynamic> json) => PoolReplicasList(
    replicas: [
      if (json['replicas'] is List)
        for (final item in json['replicas'] as List)
          if (item is Map) PoolReplica.fromJson(item.cast<String, dynamic>()),
    ],
    servers: [
      if (json['servers'] is List)
        for (final item in json['servers'] as List)
          if (item is Map) PoolSourceServer.fromJson(item.cast<String, dynamic>()),
    ],
    writable: json['writable'] == true,
  );

  final List<PoolReplica> replicas;
  final List<PoolSourceServer> servers;
  final bool writable;
}

/// `POST /pool/replicas/{id}/update` 的結果：取得最新版本並快進。
class PoolUpdateResult {
  const PoolUpdateResult({this.replica, required this.result, this.files = 0});

  factory PoolUpdateResult.fromJson(Map<String, dynamic> json) => PoolUpdateResult(
    replica: json['replica'] is Map ? PoolReplica.fromJson((json['replica'] as Map).cast<String, dynamic>()) : null,
    result: _as<String>(json['result']) ?? 'updated',
    files: _int(json['files']) ?? 0,
  );

  final PoolReplica? replica;

  /// `updated` | `up_to_date`
  final String result;

  /// 這次更新改動的檔案數。
  final int files;

  bool get upToDate => result == 'up_to_date';
}

/// `POST /pool/replicas/{id}/push` 的結果：有未提交改動時先全部提交（[committed]），再推送回來源（[push] 與 `latestPush` 同格式）。
class PoolPushResult {
  const PoolPushResult({this.replica, this.committed = false, this.push, this.queued});

  factory PoolPushResult.fromJson(Map<String, dynamic> json) => PoolPushResult(
    replica: json['replica'] is Map ? PoolReplica.fromJson((json['replica'] as Map).cast<String, dynamic>()) : null,
    committed: json['committed'] == true,
    push: json['push'] is Map ? PoolPush.fromJson((json['push'] as Map).cast<String, dynamic>()) : null,
    queued: json['queued'] is Map ? PoolQueuedPush.fromJson((json['queued'] as Map).cast<String, dynamic>()) : null,
  );

  final PoolReplica? replica;
  final bool committed;
  final PoolPush? push;

  /// 連不上來源，已記下等恢復連線再送出；這時 [push] 是 null。
  final PoolQueuedPush? queued;
}

/// 離線時記下的推送（後端 server/src/pool/queued.rs）：只送出 [commit] 為止的改動。
class PoolQueuedPush {
  const PoolQueuedPush({required this.commit, required this.branch, this.createdAt = 0, this.error});

  factory PoolQueuedPush.fromJson(Map<String, dynamic> json) => PoolQueuedPush(
    commit: _as<String>(json['commit']) ?? '',
    branch: _as<String>(json['branch']) ?? '',
    createdAt: _int(json['createdAt']) ?? 0,
    error: _as<String>(json['error']),
  );

  final String commit;
  final String branch;
  final int createdAt;

  /// 恢復連線後沒推成的原因，不會再自動重試；還在等時是 null。
  final String? error;

  bool get waiting => error == null;
}

/// 連不上來源時能不能先記下推送：副本已取得、有本地改動、沒有和來源分叉，而且還沒把目前的改動都記下。
bool poolCanQueuePush(PoolReplica replica) =>
    replica.queuesPush &&
    replica.isCloned &&
    !replica.isRebuilt &&
    !replica.isRevoked &&
    !replica.needsConfirmation &&
    !replica.isSourcePaused &&
    !replica.isUnrelated &&
    !replica.pushQueued &&
    replica.local?.hasLocalChanges == true &&
    !poolDiverged(replica);

/// `POST /pool/replicas/{id}/switch`（或 `/pool/remote/{serverId}/replicas/{replicaId}/switch`）的結果。
class PoolSwitchResult {
  const PoolSwitchResult({
    this.replica,
    required this.result,
    this.files = 0,
    this.note,
    this.archivedBranch,
    this.reason,
  });

  factory PoolSwitchResult.fromJson(Map<String, dynamic> json) => PoolSwitchResult(
    replica: json['replica'] is Map ? PoolReplica.fromJson((json['replica'] as Map).cast<String, dynamic>()) : null,
    result: _as<String>(json['result']) ?? 'switched',
    files: _int(json['files']) ?? 0,
    note: _as<String>(json['note']),
    archivedBranch: _as<String>(json['archivedBranch']),
    reason: _as<String>(json['reason']),
  );

  final PoolReplica? replica;

  /// `switched` | `up_to_date`
  final String result;
  final int files;

  /// `ahead` | `diverged` | `update_failed` | null
  final String? note;

  /// 無共同歷史時，舊分支被改名保留的名稱。
  final String? archivedBranch;

  /// `note == 'update_failed'` 時的說明。
  final String? reason;

  bool get upToDate => result == 'up_to_date';
}

/// `POST /pool/execute` 的分支選擇（來源切換分支時，由使用者決定切換到來源分支或沿用副本目前分支）。
class PoolBranchChoice {
  const PoolBranchChoice({required this.mode, required this.branch});

  /// `follow`（切換副本到來源分支）| `keep`（繼續使用副本目前分支）
  final String mode;
  final String branch;

  Map<String, Object?> toJson() => {'mode': mode, 'branch': branch};

  String get signature => '$mode|$branch';
}

/// `POST /pool/execute` 回 409 `branch_choice` 時帶回的兩邊分支名。
class PoolBranchChoicePrompt {
  const PoolBranchChoicePrompt({required this.replicaBranch, required this.sourceBranch});

  final String replicaBranch;
  final String sourceBranch;

  static PoolBranchChoicePrompt? fromApiError(Object error) {
    if (error is! ApiError || error.status != 409 || error.code != 'branch_choice') return null;
    final body = error.body;
    if (body is! Map) return null;
    final branches = body['branches'];
    if (branches is! Map) return null;
    final replica = _as<String>(branches['replica'])?.trim() ?? '';
    final source = _as<String>(branches['source'])?.trim() ?? '';
    if (replica.isEmpty || source.isEmpty) return null;
    return PoolBranchChoicePrompt(replicaBranch: replica, sourceBranch: source);
  }
}

/// 舊副本封存確認中，每個尚未推送的本地分支與提交數（對齊 server/src/pool/execute.rs `UnpushedBranch`）。
class PoolUnpushedBranch {
  const PoolUnpushedBranch({required this.branch, required this.commits});

  factory PoolUnpushedBranch.fromJson(Map<String, dynamic> json) =>
      PoolUnpushedBranch(branch: _as<String>(json['branch']) ?? '', commits: _int(json['commits']) ?? 0);

  final String branch;
  final int commits;

  Map<String, Object?> toJson() => {'branch': branch, 'commits': commits};
}

/// 封存舊副本並重新取得時，帶回給後端的確認快照（對齊 server/src/pool/execute.rs `ArchiveConfirm`）。
class PoolArchiveConfirm {
  const PoolArchiveConfirm({required this.epoch, this.sessions = 0, this.dirty = 0, this.unpushed = const []});

  final int epoch;
  final int sessions;
  final int dirty;
  final List<PoolUnpushedBranch> unpushed;

  Map<String, Object?> toJson() => {
    'epoch': epoch,
    'sessions': sessions,
    'dirty': dirty,
    'unpushed': [for (final u in unpushed) u.toJson()],
  };

  String get signature => '$epoch|$sessions|$dirty|${unpushed.map((u) => '${u.branch}:${u.commits}').join(',')}';
}

/// 來源重建共享歷史後重新取得副本回 409 `archive_confirmation_required` 時帶出的檢查結果
/// （對齊 server/src/pool/replicas.rs `ArchivePreflight::confirmation_error`）。
class PoolArchivePrompt {
  const PoolArchivePrompt({
    required this.epoch,
    required this.archivePath,
    this.sessions = 0,
    this.dirty = 0,
    this.unpushed = const [],
    this.unreadable = false,
    this.message = '',
  });

  final int epoch;
  final String archivePath;
  final int sessions;
  final int dirty;
  final List<PoolUnpushedBranch> unpushed;
  final bool unreadable;
  final String message;

  bool get hasActiveSessions => sessions > 0;

  PoolArchiveConfirm toConfirm() =>
      PoolArchiveConfirm(epoch: epoch, sessions: sessions, dirty: dirty, unpushed: unpushed);

  static PoolArchivePrompt? fromApiError(Object error) {
    if (error is! ApiError || error.status != 409 || error.code != 'archive_confirmation_required') return null;
    final body = error.body;
    if (body is! Map) return null;
    final epoch = _int(body['epoch']);
    if (epoch == null || epoch <= 0) return null;
    return PoolArchivePrompt(
      epoch: epoch,
      archivePath: _as<String>(body['archivePath']) ?? '',
      sessions: _int(body['sessions']) ?? 0,
      dirty: _int(body['dirty']) ?? 0,
      unpushed: [
        if (body['unpushed'] is List)
          for (final item in body['unpushed'] as List)
            if (item is Map) PoolUnpushedBranch.fromJson(item.cast<String, dynamic>()),
      ],
      unreadable: body['unreadable'] == true,
      message: error.message,
    );
  }
}

/// 重新取得副本完成並封存舊目錄時回傳的封存報告（對齊 server/src/pool/replicas.rs `ArchiveReport`）。
class PoolArchiveReport {
  const PoolArchiveReport({required this.archivePath, this.archivedBranch, this.archivedTotal});

  static PoolArchiveReport? tryParse(Map<String, dynamic> json) {
    final path = _as<String>(json['archivePath'])?.trim() ?? '';
    if (path.isEmpty) return null;
    final branch = _as<String>(json['archivedBranch'])?.trim();
    return PoolArchiveReport(
      archivePath: path,
      archivedBranch: (branch != null && branch.isNotEmpty) ? branch : null,
      archivedTotal: _int(json['archivedTotal']),
    );
  }

  final String archivePath;
  final String? archivedBranch;
  final int? archivedTotal;

  String noticeText() {
    final extras = <String>[
      if (archivedBranch != null && archivedBranch!.isNotEmpty) '分支 $archivedBranch',
      if (archivedTotal != null && archivedTotal! > 0) '共 $archivedTotal 个未推送提交',
    ];
    if (extras.isEmpty) return '旧副本已保留在 $archivePath';
    return '旧副本已保留在 $archivePath（${extras.join('，')}）';
  }
}

/// `POST /pool/replicas/{id}/clone` 回傳內容：更新後的副本與選擇性的舊副本封存報告。
class PoolCloneResult {
  const PoolCloneResult({required this.replica, this.archived});

  factory PoolCloneResult.fromJson(Map<String, dynamic> json) =>
      PoolCloneResult(replica: PoolReplica.fromJson(json), archived: PoolArchiveReport.tryParse(json));

  final PoolReplica replica;
  final PoolArchiveReport? archived;
}

/// 取得副本的進度（後端 server/src/pool/jobs.rs 的 `Progress`）。
@immutable
class PoolTransferProgress {
  const PoolTransferProgress({this.phase = 'preparing', this.percent, this.bytes});

  factory PoolTransferProgress.fromJson(Map<String, dynamic> json) => PoolTransferProgress(
    phase: _as<String>(json['phase']) ?? 'preparing',
    percent: _int(json['percent']),
    bytes: _int(json['bytes']),
  );

  /// `preparing`（連線、來源整理檔案）、`receiving`、`resolving`、`writing`。
  final String phase;
  final int? percent;

  /// 已接收的位元組數。
  final int? bytes;

  /// 這個階段完成的比例；不知道時是 null。
  double? get share => percent == null ? null : percent! / 100;

  /// 「正在接收 45% · 12.3 MB」。
  String get label {
    final ratio = percent == null ? '' : ' $percent%';
    final size = bytes == null || bytes == 0 ? '' : ' · ${formatPoolBytes(bytes!)}';
    return switch (phase) {
      'receiving' => '正在接收$ratio$size',
      'resolving' => '正在整理$ratio$size',
      'writing' => '正在写入文件$ratio$size',
      _ => '正在准备…',
    };
  }

  @override
  bool operator ==(Object other) =>
      other is PoolTransferProgress && other.phase == phase && other.percent == percent && other.bytes == bytes;

  @override
  int get hashCode => Object.hash(phase, percent, bytes);
}

/// 一次取得副本（或首次同步的遠端執行）：值是目前的進度，還沒讀到時是 null；[cancel] 請後端停下，等的那個請求隨即以 `cancelled`
/// 結束。舊版後端沒有進度，也不能取消（[cancellable] 是 false）。
class PoolTransfer extends ValueNotifier<PoolTransferProgress?> {
  PoolTransfer() : super(null);

  Future<void> Function()? _stop;
  var _cancelling = false;
  var _disposed = false;

  bool get cancellable => _stop != null && !_cancelling;
  bool get cancelling => _cancelling;

  void _update(PoolTransferProgress? progress, Future<void> Function() stop) {
    if (_disposed) return;
    final first = _stop == null;
    _stop = stop;
    if (value != progress) {
      value = progress;
    } else if (first) {
      notifyListeners();
    }
  }

  Future<void> cancel() async {
    final stop = _stop;
    if (stop == null || _cancelling) return;
    _cancelling = true;
    notifyListeners();
    try {
      await stop();
    } catch (_) {
      // 已經做完、或剛好連不上：恢復按鈕，等的那個請求自己有結果。
      _cancelling = false;
      if (!_disposed) notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// 使用者自己取消的：不當成錯誤顯示。
bool isPoolCancelled(Object error) => error is ApiError && error.code == 'cancelled';

/// 遠端池化執行（`POST /pool/execute`）與副本啟動（`POST /sessions`）的冪等鍵管理：
/// 同一個選擇或封存確認重試時複用同一個鍵；換成另一個選擇、確認封存、或確認數字更新時換新鍵，避免觸發 409 `idempotency_conflict`。
class PoolExecuteKeyTracker {
  String? _key;
  String? _signature;

  String? get currentKey => _key;

  String resolve(PoolBranchChoice? choice, String Function() nextId, {PoolArchiveConfirm? archiveConfirm}) {
    final sig = '${choice?.signature ?? ''}|${archiveConfirm?.signature ?? ''}';
    if (_key == null || _signature != sig) {
      _key = nextId();
      _signature = sig;
    }
    return _key!;
  }

  void reset() {
    _key = null;
    _signature = null;
  }
}

/// `POST /pool/execute` 冪等遠端任務編排回傳內容。
class PoolRemoteExecuteResult {
  const PoolRemoteExecuteResult({
    required this.serverId,
    required this.shareId,
    required this.replicaId,
    required this.remoteProjectId,
    this.replica,
    required this.session,
    this.presync,
    this.switchResult,
    this.archived,
  });

  factory PoolRemoteExecuteResult.fromJson(Map<String, dynamic> json) => PoolRemoteExecuteResult(
    serverId: _as<String>(json['serverId']) ?? '',
    shareId: _as<String>(json['shareId']) ?? '',
    replicaId: _as<String>(json['replicaId']) ?? '',
    remoteProjectId: _as<String>(json['remoteProjectId']) ?? '',
    replica: json['replica'] is Map ? PoolReplica.fromJson((json['replica'] as Map).cast<String, dynamic>()) : null,
    session: Session.fromJson((json['session'] as Map? ?? const {}).cast<String, dynamic>()),
    presync: PoolPresync.tryParse(json['presync']),
    switchResult: json['switch'] is Map
        ? PoolSwitchResult.fromJson((json['switch'] as Map).cast<String, dynamic>())
        : null,
    archived: PoolArchiveReport.tryParse(json),
  );

  final String serverId;
  final String shareId;
  final String replicaId;
  final String remoteProjectId;
  final PoolReplica? replica;
  final Session session;

  /// 沿用已取得的副本時，開始前檢查來源的結果；剛取得副本或舊後端時是 null。
  final PoolPresync? presync;

  /// 依使用者選擇切換副本分支後的結果；未切換時是 null。
  final PoolSwitchResult? switchResult;

  /// 重新取得並封存舊副本時的保留位置與分支摘要；未封存時是 null。
  final PoolArchiveReport? archived;

  /// 切換分支時若原分支因無共同歷史而改名保留，回傳給使用者的提示文案。
  String? get archivedBranchNotice {
    final archivedName = switchResult?.archivedBranch?.trim() ?? '';
    return archivedName.isEmpty ? null : '原分支的本地提交已保留在 $archivedName';
  }
}

/// 開新會話前檢查副本的結果（後端 `pool::replicas::Presync`）。
enum PoolPresyncKind {
  /// 與來源一致，沒有動。
  upToDate,

  /// 副本乾淨、只是落後：已快進到來源的最新版本。
  updated,

  /// 副本有未提交或未推送的改動：照原樣保留，沒有更新。
  localChanges,

  /// 另有會話正在用這個副本：為了不打斷它，沒有更新。
  busy,

  /// 本地分支與來源分支不同：未更新，帶兩個分支名。
  sourceSwitched,

  /// 來源不在任何分支上（已暫停同步）：未更新。
  sourcePaused,

  /// 連不上來源：照現有副本開始。
  offline,

  /// 讀不到副本的狀態：照現有副本開始。
  unknown,
}

class PoolPresync {
  const PoolPresync(
    this.kind, {
    this.files = 0,
    this.dirty = 0,
    this.ahead = 0,
    this.behind = 0,
    this.branch,
    this.sourceBranch,
  });

  /// 認不得的狀態（較新的後端）回傳 null，不顯示提示。
  static PoolPresync? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final kind = switch (raw['state']) {
      'up_to_date' => PoolPresyncKind.upToDate,
      'updated' => PoolPresyncKind.updated,
      'local_changes' => PoolPresyncKind.localChanges,
      'busy' => PoolPresyncKind.busy,
      'source_switched' => PoolPresyncKind.sourceSwitched,
      'source_paused' => PoolPresyncKind.sourcePaused,
      'offline' => PoolPresyncKind.offline,
      'unknown' => PoolPresyncKind.unknown,
      _ => null,
    };
    if (kind == null) return null;
    return PoolPresync(
      kind,
      files: _int(raw['files']) ?? 0,
      dirty: _int(raw['dirty']) ?? 0,
      ahead: _int(raw['ahead']) ?? 0,
      behind: _int(raw['behind']) ?? 0,
      branch: _as<String>(raw['branch']),
      sourceBranch: _as<String>(raw['sourceBranch']),
    );
  }

  final PoolPresyncKind kind;
  final int files;
  final int dirty;
  final int ahead;
  final int behind;
  final String? branch;
  final String? sourceBranch;
}

/// 開新會話時，副本開始前的檢查要不要告訴使用者：有更新、或該更新卻沒更新時給一則提示；一致或只是有自己的改動時不打擾。
({String title, String note, bool success})? poolPresyncNotice(PoolPresync? presync) {
  if (presync == null) return null;
  return switch (presync.kind) {
    PoolPresyncKind.upToDate => null,
    PoolPresyncKind.updated => (
      title: '副本已更新到最新版本',
      note: presync.files > 0 ? '开始前取得了来源的新版本，${presync.files} 个文件有改动。' : '开始前取得了来源的新版本。',
      success: true,
    ),
    PoolPresyncKind.localChanges when presync.behind > 0 => (
      title: '副本未自动更新',
      note: '副本有尚未推送的改动，已保留；来源的新版本可在会话中合并后再推送。',
      success: false,
    ),
    PoolPresyncKind.localChanges => null,
    PoolPresyncKind.busy => (title: '副本未自动更新', note: '另有会话正在使用这个副本，为免打断它，没有更新到来源的新版本。', success: false),
    PoolPresyncKind.sourceSwitched => (
      title: '来源已切换到 ${presync.sourceBranch ?? '其他分支'}',
      note: '副本当前在 ${presync.branch ?? '原分支'}，未自动切换或更新，已用现有副本开始。',
      success: false,
    ),
    PoolPresyncKind.sourcePaused => (title: '来源已暂停同步', note: '已用现有的副本开始。', success: false),
    PoolPresyncKind.offline => (title: '暂时连不上来源', note: '已用现有的副本开始，内容可能不是最新版本。', success: false),
    PoolPresyncKind.unknown => (title: '无法确认副本是否最新', note: '已用现有的副本开始。', success: false),
  };
}

/// 來源同步狀態是否為暫停（任何以 `paused_` 開頭的狀態都視為暫停，包含未來新增的暫停原因）。
bool isPoolSyncPaused(String? syncState) => syncState != null && syncState.startsWith('paused_');

/// 來源同步狀態是否為找不到原 `.git` 倉庫。
bool isPoolSyncPausedNoGit(String? syncState) => syncState == 'paused_no_git';

/// 來源同步狀態是否為游離 HEAD 或變基中。
bool isPoolSyncPausedDetachedOrRebase(String? syncState) =>
    syncState == 'paused_detached' || syncState == 'paused_rebase';

/// 來源暫停同步時的統一提示文案：
/// - `paused_no_git` 寫「未找到原 Git 仓库，已暂停同步」；
/// - 已知為游離 HEAD／變基（或未帶 `sourceState` 的舊版後端）寫「当前不在任何分支上，已暂停同步」；
/// - 其他不認得的 `paused_*` 狀態寫「「A」已暂停同步」（或「本机已暂停同步」「来源已暂停同步」）。
String poolSourcePausedText(String serverName, {bool localOwner = false, String? syncState}) {
  final name = serverName.trim();
  if (isPoolSyncPausedNoGit(syncState)) {
    if (localOwner) return '本机未找到原 Git 仓库，已暂停同步';
    return name.isNotEmpty ? '「$name」未找到原 Git 仓库，已暂停同步' : '未找到原 Git 仓库，已暂停同步';
  }
  if (syncState != null && isPoolSyncPaused(syncState) && !isPoolSyncPausedDetachedOrRebase(syncState)) {
    if (localOwner) return '本机已暂停同步';
    return name.isNotEmpty ? '「$name」已暂停同步' : '来源已暂停同步';
  }
  if (localOwner) return '本机当前不在任何分支上，已暂停同步';
  return name.isNotEmpty ? '「$name」当前不在任何分支上，已暂停同步' : '来源当前不在任何分支上，已暂停同步';
}

/// 本地分支與來源同名分支沒有共同歷史時的引導文案（不提示「合并」，引導切換到來源分支）。
String poolUnrelatedText(String targetBranch) => '本地分支与来源没有共同历史，无法直接更新或推送。请切换到来源分支 $targetBranch（切换时原分支会改名保留）。';

/// 判斷是否為「來源已切換到另一個分支」（需提示使用者切換）：
/// - 來源暫停時不提示切換（改顯示來源已暫停）；
/// - 使用者在 B 自己建立的分支不提示：後端明確帶出 `branchFromSource == false` 時不提示；
///   尚未帶出該欄位時，後端 `local_status` 對不在來源的本地分支會回 `local: null`，因此要求 `local != null`。
bool poolSourceBranchSwitched(PoolReplica replica) {
  if (!replica.isCloned || replica.isSourcePaused) return false;
  final localBranch = replica.branch;
  final sourceBranch = replica.sourceBranch;
  if (localBranch == null || localBranch.isEmpty || sourceBranch == null || sourceBranch.isEmpty) {
    return false;
  }
  if (localBranch == sourceBranch) return false;
  if (replica.branchFromSource == false) return false;
  if (replica.branchFromSource == null && replica.quickSync && replica.local == null) {
    return false;
  }
  return true;
}

/// 副本頁「同步概览」的「本地状态」：每項一行（未提交的改動、領先、落後或來源有新版本），都沒有時寫「与来源一致」。
/// 舊後端沒有 `local` 與 `sourceChanged`、或尚未取得本地副本時回傳空清單，不顯示這一列。
List<String> poolLocalStatusLines(PoolReplica replica) {
  if (!replica.quickSync || !replica.isCloned) return const [];
  final local = replica.local;
  if (local == null) {
    return ['无法读取本地状态，可能未在追踪的分支上', if (!replica.isSourcePaused && replica.hasUpdate) '来源有新版本'];
  }
  if (local.unrelated) {
    return [if (local.dirty > 0) '本地有 ${local.dirty} 个未提交的改动', '本地分支与来源没有共同历史'];
  }
  final switched = poolSourceBranchSwitched(replica);
  final lines = [
    if (local.dirty > 0) '本地有 ${local.dirty} 个未提交的改动',
    if (local.ahead > 0) '领先来源 ${local.ahead} 个提交',
    if (switched)
      '来源已切换到 ${replica.sourceBranch}'
    else if (!replica.isSourcePaused)
      if (local.behind > 0) '落后来源 ${local.behind} 个提交' else if (replica.sourceChanged || replica.hasUpdate) '来源有新版本',
  ];
  return lines.isEmpty ? const ['与来源一致'] : lines;
}

/// 「推送本地改动」的摘要（幾個未提交的檔、幾個未推送的提交）；沒有可推送的改動時是 null。
String? poolPushSummary(PoolReplicaLocal? local) {
  if (local == null || !local.hasLocalChanges) return null;
  return [if (local.dirty > 0) '${local.dirty} 个未提交的文件', if (local.ahead > 0) '${local.ahead} 个未推送的提交'].join('、');
}

/// 本地與來源各有新的提交時的說明（副本頁、會話提示與更新、推送的結果共用）：一鍵更新只能快進、推送要先合併來源，
/// 兩個按鈕都完成不了，只能在會話裡合併。
const poolDivergedText = '本地与来源各有新的提交，无法直接更新或推送。请在会话中合并（例如执行 git pull --rebase）后再推送。';

/// 本地與來源已分叉：本地有未推送的提交，來源又有新版本（推送一定帶著本地提交，所以推送回 `behind` 時也是這種情形）。
/// 這時不給「更新到最新」與「推送本地改动」，只給到該副本的會話處理；只有本地沒有提交、單純落後時才給「更新到最新」。
/// 若 `local.unrelated` 為 true（沒有共同歷史），不視為可合併的分叉，改由畫面引導切換到來源分支。
bool poolDiverged(PoolReplica replica) {
  final local = replica.local;
  if (local == null || local.unrelated || replica.isSourcePaused) return false;
  return replica.quickSync && local.ahead > 0 && (replica.hasUpdate || local.behind > 0);
}

/// 會話裡要不要提示「「A 名称」上的共享文件夹有新版本」：[replica] 是照工作目錄比對到的副本，後端支援一鍵更新、
/// 可寫入（[writable] 是清單的 `writable`，或主導端經 `/pool/remote/{serverId}/replicas/{id}/update` 代理操作）、
/// 副本已取得並正常同步、來源有新版本且未暫停／未切換分支／無共同歷史異常時才提示。
bool poolUpdateHintShown(
  PoolReplica? replica, {
  required bool relay,
  required bool writable,
  bool canProxyRemote = false,
  String? effectiveState,
}) {
  if (replica == null || !replica.quickSync) return false;
  if (relay ? !canProxyRemote : !writable) return false;
  if (!replica.isCloned || replica.needsConfirmation || !replica.hasUpdate) return false;
  if (replica.isSourcePaused || replica.isUnrelated || poolSourceBranchSwitched(replica)) return false;
  return (effectiveState ?? replica.state) == 'ready';
}

/// 會話提示忽略的是哪一個版本：來源再有新的提交（或本地狀態變了）時重新提示。
String poolUpdateHintKey(PoolReplica replica) =>
    '${replica.id}|${replica.remoteHead ?? ''}|${replica.local?.behind ?? -1}|${replica.sourceChanged}|${replica.sourceBranch ?? ''}';

/// 結果的語氣（畫面照它選顏色）：成功、一般說明、要處理、失敗。
enum PoolOutcomeTone { success, neutral, warning, error }

/// 一次更新或推送的結果（副本頁與會話提示共用同一套文字）。
class PoolActionOutcome {
  const PoolActionOutcome({
    required this.tone,
    required this.text,
    this.title,
    this.needsGit = false,
    this.reconfirm = false,
    this.guide,
  });

  final PoolOutcomeTone tone;
  final String? title;
  final String text;

  /// 下一步要到該副本的會話或右側欄「Git」處理（副本頁給「打开会话」或「新建会话」，會話提示給「在「Git」中处理」）。
  /// 更新與推送的結果不互相指向對方的按鈕：本地與來源分叉時兩個都完成不了。
  final bool needsGit;

  /// 要推送的改動在確認後變了：下一步是重新確認目前的改動。
  final bool reconfirm;

  /// 副本頁另寫的一行處理說明；[text] 已寫明怎麼處理時是 null。
  final String? guide;

  bool get ok => tone == PoolOutcomeTone.success;
}

String _errorText(Object err) => err is ApiError ? err.message.trim() : '$err';

/// 更新成功：「已更新到最新，改动 N 个文件」或「已是最新」。
PoolActionOutcome poolUpdateOutcome(PoolUpdateResult result) =>
    PoolActionOutcome(tone: PoolOutcomeTone.success, text: result.upToDate ? '已是最新' : '已更新到最新，改动 ${result.files} 个文件');

/// 切換分支成功（200）：含原分支改名保留、切換後有未推送提交、已分叉或快進失敗的說明。
PoolActionOutcome poolSwitchOutcome(PoolSwitchResult result, {required String branch}) {
  final archived = result.archivedBranch?.trim() ?? '';
  if (archived.isNotEmpty) {
    final filesNote = result.files > 0 ? '（改动 ${result.files} 个文件）' : '';
    return PoolActionOutcome(tone: PoolOutcomeTone.success, text: '已切换到分支 $branch$filesNote，原分支的本地提交已保留在 $archived');
  }
  return switch (result.note) {
    'update_failed' => PoolActionOutcome(
      tone: PoolOutcomeTone.warning,
      title: '已切换到分支 $branch，但未能更新到最新',
      text: (result.reason != null && result.reason!.trim().isNotEmpty) ? result.reason!.trim() : '请稍后重试更新到最新。',
    ),
    'diverged' => PoolActionOutcome(
      tone: PoolOutcomeTone.warning,
      title: '已切换到分支 $branch',
      text: poolDivergedText,
      needsGit: true,
    ),
    'ahead' => PoolActionOutcome(tone: PoolOutcomeTone.success, text: '已切换到分支 $branch（该分支有尚未推送的本地提交）'),
    _ => PoolActionOutcome(
      tone: PoolOutcomeTone.success,
      text: result.upToDate
          ? '已在分支 $branch，已是最新'
          : (result.files > 0 ? '已切换到分支 $branch，改动 ${result.files} 个文件' : '已切换到分支 $branch'),
    ),
  };
}

/// 更新失敗（409）：下一步都是到該副本的會話處理。本地改動與更新衝突、不在追蹤的分支上時照後端的說明寫；與來源分叉時
/// 寫 [poolDivergedText]（不指向「推送本地改动」：推送同樣要先合併來源）；其他錯誤照原因寫。
PoolActionOutcome poolUpdateErrorOutcome(Object err) {
  final code = err is ApiError ? err.code : null;
  final text = _errorText(err);
  return switch (code) {
    'dirty' => PoolActionOutcome(
      tone: PoolOutcomeTone.warning,
      title: '无法更新到最新',
      text: text.isNotEmpty ? text : '本地有未提交的改动与这次更新冲突。',
      needsGit: true,
      guide: '请在该副本的会话或右侧栏「Git」中提交或暂存本地改动后再更新。',
    ),
    'diverged' => const PoolActionOutcome(
      tone: PoolOutcomeTone.warning,
      title: '无法更新到最新',
      text: poolDivergedText,
      needsGit: true,
    ),
    'unrelated' => PoolActionOutcome(
      tone: PoolOutcomeTone.warning,
      title: '无法更新到最新',
      text: text.isNotEmpty ? text : '本地分支与来源没有共同历史，请切换到来源分支（原分支会改名保留）。',
    ),
    'paused' || 'source_paused' || 'branch_mismatch' => PoolActionOutcome(
      tone: PoolOutcomeTone.warning,
      title: '无法更新到最新',
      text: text.isNotEmpty ? text : '当前状态暂不可更新。',
    ),
    'detached' => PoolActionOutcome(
      tone: PoolOutcomeTone.warning,
      title: '无法更新到最新',
      text: text.isNotEmpty ? text : '本地副本未在追踪的分支上。',
      needsGit: true,
      guide: '请在该副本的会话或右侧栏「Git」中切换回追踪的分支后再更新。',
    ),
    _ => PoolActionOutcome(tone: PoolOutcomeTone.error, title: '更新失败', text: text),
  };
}

/// 推送完成（200）：照 `push.state` 寫已寫回、正在寫回、寫回衝突、未收下或結果待確認。
PoolActionOutcome poolPushOutcome(PoolPushResult result, {required String serverName}) {
  final push = result.push;
  final source = serverName.trim().isNotEmpty ? '「${serverName.trim()}」' : '来源';
  final raw = push?.message?.trim() ?? '';
  if (result.queued != null) {
    return PoolActionOutcome(tone: PoolOutcomeTone.success, text: '已记录这次推送，$source恢复连接后自动送出');
  }
  switch (push?.state) {
    case 'synced':
      final items = push!.items != null ? '（${push.items} 项改动）' : '';
      return PoolActionOutcome(tone: PoolOutcomeTone.success, text: '已推送并写回$source$items');
    case 'applying':
      return PoolActionOutcome(tone: PoolOutcomeTone.neutral, text: '已推送，$source已收下，正在写回。');
    case 'conflict':
      return PoolActionOutcome(
        tone: PoolOutcomeTone.warning,
        title: '$source有待处理的写回冲突',
        text: '推送已送达，写回时遇到冲突，拉取与推送已暂停。请前往$source处理冲突；处理前仍可在本地副本继续工作。',
      );
    case 'not_received':
      final reason = raw.isEmpty ? '' : (raw.endsWith('。') ? raw : '$raw。');
      return PoolActionOutcome(
        tone: PoolOutcomeTone.error,
        title: '$source未收下这次推送',
        text: raw.contains('未改动') ? raw : '$reason来源目录与提交未改动。',
      );
    case 'resolved':
      return PoolActionOutcome(
        tone: PoolOutcomeTone.neutral,
        text: poolPushStateLabel('resolved', serverName: serverName, resolution: push!.resolution),
      );
    default:
      return const PoolActionOutcome(
        tone: PoolOutcomeTone.neutral,
        title: '结果待确认',
        text: '连接在服务结束前断开，结果待确认。为避免重复变更，系统不会自动重新推送，可点击「重新查询写回结果」核对。',
      );
  }
}

/// 推送失敗（409）：沒有可推送的改動時只寫說明。來源有新版本（`behind`）時推送已帶著本地提交、本地其實已分叉，
/// 寫 [poolDivergedText] 並給到該副本的會話處理（不指向「更新到最新」：快進同樣做不到）；不在追蹤的分支上時照後端的說明寫；
/// 其他錯誤照原因寫。
PoolActionOutcome poolPushErrorOutcome(Object err) {
  final code = err is ApiError ? err.code : null;
  final text = _errorText(err);
  return switch (code) {
    'nothing' => PoolActionOutcome(tone: PoolOutcomeTone.neutral, text: text.isNotEmpty ? text : '没有可推送的改动。'),
    'behind' => const PoolActionOutcome(
      tone: PoolOutcomeTone.warning,
      title: '无法推送',
      text: poolDivergedText,
      needsGit: true,
    ),
    'detached' => PoolActionOutcome(
      tone: PoolOutcomeTone.warning,
      title: '无法推送',
      text: text.isNotEmpty ? text : '本地副本未在追踪的分支上。',
      needsGit: true,
      guide: '请在该副本的会话或右侧栏「Git」中切换回追踪的分支后再推送。',
    ),
    'changed' => PoolActionOutcome(
      tone: PoolOutcomeTone.warning,
      title: '改动有变化，未推送',
      text: text.isNotEmpty ? text : '要提交的改动在确认后有变化，请重新确认后再推送。',
      reconfirm: true,
    ),
    'conflicted' => PoolActionOutcome(
      tone: PoolOutcomeTone.warning,
      title: '无法推送',
      text: text.isNotEmpty ? text : '有尚未解决冲突的文件。',
      needsGit: true,
      guide: '请在该副本的会话或右侧栏「Git」中解决冲突后再推送。',
    ),
    'paused' || 'source_paused' || 'branch_mismatch' || 'unrelated' => PoolActionOutcome(
      tone: PoolOutcomeTone.warning,
      title: '无法推送',
      text: text.isNotEmpty ? text : '当前状态暂不可推送。',
    ),
    _ => PoolActionOutcome(tone: PoolOutcomeTone.error, title: '推送失败', text: text),
  };
}

/// 一鍵推送會提交的一個檔（`push-preview` 的 `files`）。
class PoolChangedFile {
  const PoolChangedFile({required this.path, required this.change});

  factory PoolChangedFile.fromJson(Map<String, dynamic> json) =>
      PoolChangedFile(path: _as<String>(json['path']) ?? '', change: _as<String>(json['change']) ?? '');

  final String path;

  /// added、modified、deleted，或尚未解決衝突的 conflicted。
  final String change;

  String get changeLabel => switch (change) {
    'added' => '新增',
    'deleted' => '删除',
    'conflicted' => '冲突',
    _ => '修改',
  };
}

/// 推送前要提交與推送的內容（`POST /pool/replicas/{id}/push-preview`）。推送時帶回 [fingerprint]：
/// 改動在確認之後變了，後端回 409 `changed`，不提交也不推送。
class PoolPushPreview {
  const PoolPushPreview({
    this.files = const [],
    this.total = 0,
    this.added = 0,
    this.modified = 0,
    this.deleted = 0,
    this.conflicted = 0,
    this.ahead = 0,
    this.otherSessions = 0,
    this.fingerprint = '',
    this.diffs = false,
  });

  factory PoolPushPreview.fromJson(Map<String, dynamic> json) => PoolPushPreview(
    files: [
      for (final item in json['files'] as List? ?? const [])
        if (item is Map) PoolChangedFile.fromJson(item.cast<String, dynamic>()),
    ],
    total: _int(json['total']) ?? 0,
    added: _int(json['added']) ?? 0,
    modified: _int(json['modified']) ?? 0,
    deleted: _int(json['deleted']) ?? 0,
    conflicted: _int(json['conflicted']) ?? 0,
    ahead: _int(json['ahead']) ?? 0,
    otherSessions: _int(json['otherSessions']) ?? 0,
    fingerprint: _as<String>(json['fingerprint']) ?? '',
    diffs: json['diffs'] == true,
  );

  /// 最多 200 個；[total] 是全部的數量。
  final List<PoolChangedFile> files;
  final int total;
  final int added;
  final int modified;
  final int deleted;
  final int conflicted;

  /// 已經提交、還沒推送的提交數。
  final int ahead;

  /// 同一個副本裡另有幾個執行中的會話。
  final int otherSessions;
  final String fingerprint;

  /// 可以逐個檔案查看差異（舊版執行內核沒有）。
  final bool diffs;

  /// 有未提交的改動：推送前會全部提交。
  bool get commits => total > 0;

  /// 可以推送：有改動或已有的本地提交，且沒有尚未解決的衝突。
  bool get canPush => (total > 0 || ahead > 0) && conflicted == 0;

  /// 列出的檔裡疑似含憑據或金鑰的路徑。
  List<String> get sensitive => detectSensitivePaths([
    for (final file in files)
      if (file.change != 'deleted') file.path,
  ]);
}

/// 推送確認的主按鈕：有未提交的改動時寫明會全部提交。
String poolPushActionLabel(PoolPushPreview preview) => preview.commits ? '提交全部修改并推送' : '推送提交';

/// 推送確認最上面一行：要提交幾個檔、推送幾個已有的提交。
String poolPushConfirmSummary(PoolPushPreview preview, {required String target}) {
  if (preview.commits) {
    final with_ = preview.ahead > 0 ? '，连同已有的 ${preview.ahead} 个本地提交' : '';
    return '将提交以下 ${preview.total} 个文件的改动$with_，并推送到「$target」。';
  }
  if (preview.ahead > 0) return '没有未提交的改动，将把已有的 ${preview.ahead} 个本地提交推送到「$target」。';
  return '没有可推送的改动。';
}

/// 推送確認裡各類改動的數量（只寫有的）。
String poolPushCounts(PoolPushPreview preview) => [
  if (preview.added > 0) '新增 ${preview.added}',
  if (preview.modified > 0) '修改 ${preview.modified}',
  if (preview.deleted > 0) '删除 ${preview.deleted}',
  if (preview.conflicted > 0) '冲突 ${preview.conflicted}',
].join(' · ');

/// 辨識疑似敏感路徑：
/// 檔名是 `.env`、`.env.*`、`*.pem`、`*.key`、`*.p12`、`id_rsa`、`id_ecdsa`、`id_ed25519`，或含 `secret`、`credential`。
bool isSensitivePoolPath(String path) {
  final trimmed = path.trim();
  if (trimmed.isEmpty) return false;
  final base = trimmed.split('/').last.toLowerCase();
  if (base == '.env' || base.startsWith('.env.')) return true;
  if (base.endsWith('.pem') || base.endsWith('.key') || base.endsWith('.p12')) return true;
  if (base == 'id_rsa' || base == 'id_ecdsa' || base == 'id_ed25519') return true;
  if (base.contains('secret') || base.contains('credential')) return true;
  return false;
}

/// 從路徑清單中篩出疑似敏感路徑（去重，最多 50 項）。
List<String> detectSensitivePaths(Iterable<String> paths, {int limit = 50}) {
  final seen = <String>{};
  final result = <String>[];
  for (final path in paths) {
    if (isSensitivePoolPath(path) && seen.add(path)) {
      result.add(path);
      if (result.length >= limit) break;
    }
  }
  return result;
}

/// A 端共享狀態顯示文案。
String poolShareStateLabel(String state) => switch (state) {
  'active' => '共享中',
  'paused' => '已暂停共享',
  'blocked' => '有待处理的写回冲突',
  'missing' => '找不到共享的目录',
  _ => state,
};

/// 接收事務狀態顯示文案。
String poolTxStateLabel(String state) => switch (state) {
  'prepared' => '正在检查',
  'accepted' => '已收下，等待写回',
  'applying' => '正在写回',
  'synced' => '已写回',
  'aborted' => '未收下',
  'recovery_required' => '写回已停止，等待处理',
  'resolved' => '已处理',
  'abandoned' => '已放弃写回',
  _ => state,
};

/// 衝突處理方式顯示文案。
String poolResolutionLabel(String action, {String peerName = '对方'}) => switch (action) {
  'retry' => '重试写回',
  'apply_b' => '采用「$peerName」的版本',
  'keep_a' => '保留本机的版本',
  'restore' => '撤销这次推送',
  'abandoned' => '已放弃写回',
  _ => action,
};

/// 將 A 端衝突原因轉為面向 A 端使用者的說明（不直接露出自身名稱與給推送方的「请拉取后再推送」）。
/// [includePath] 為 true 時保留檔名或路徑（例如「本机文件已被修改：hello.txt」）；
/// 單檔卡片旁已顯示路徑時可設為 false，避免重複列出路徑。
String poolConflictReasonLabel(String raw, {bool includePath = true}) {
  final stripped = raw.trim().replaceAll(RegExp(r'[，,]?\s*请拉取后再推送[。.]?'), '').trim();
  if (stripped.isEmpty) return '';
  String formatWithPath(String label, String marker) {
    final idx = stripped.indexOf(marker);
    final rest = stripped.substring(idx + marker.length).trim();
    final path = rest.replaceFirst(RegExp(r'^[：:]\s*'), '').trim();
    if (includePath && path.isNotEmpty) return '$label：$path';
    return label;
  }

  if (stripped.contains('上的文件已变化')) return formatWithPath('本机文件已被修改', '上的文件已变化');
  if (stripped.contains('上的路径不是目录')) return formatWithPath('本机路径不是目录', '上的路径不是目录');
  final selfPrefix = RegExp(r'^「[^」]+」上的');
  if (selfPrefix.hasMatch(stripped)) {
    return stripped.replaceFirst(selfPrefix, '本机');
  }
  return stripped;
}

/// B 端副本狀態顯示文案。
String poolReplicaStateLabel(String state, {String? serverName}) {
  final source = serverName != null && serverName.trim().isNotEmpty ? '「${serverName.trim()}」' : '来源';
  return switch (state) {
    'not_cloned' => '尚未取得',
    'cloning' => '正在取得',
    'ready' => '已取得',
    'disconnected' => '连接已断开',
    'disabled' => '$source未开启共享文件夹',
    'paused' => '$source已暂停共享',
    'blocked' => '$source有待处理的冲突',
    'revoked' => '已撤销访问',
    'missing' => '$source找不到共享的目录',
    'rebuilt' => '共享历史已重建',
    _ => state,
  };
}

/// B 端推送收據狀態顯示文案。
String poolPushStateLabel(String state, {String? serverName, String? resolution}) {
  final source = serverName != null && serverName.trim().isNotEmpty ? '「${serverName.trim()}」' : '来源';
  return switch (state) {
    'synced' => '已写回',
    'applying' => '已收下，正在写回',
    'conflict' => '$source有待处理的写回冲突',
    'resolved' => switch (resolution) {
      'keep_a' => '$source已处理冲突，有文件保留了自己的版本',
      'restore' => '$source撤销了这次推送',
      'abandoned' => '已放弃写回',
      _ => '已处理',
    },
    'not_received' => '$source未收下这次推送',
    'unknown' => '结果待确认',
    _ => state,
  };
}

/// 結合 `/pool/replicas` 紀錄與即時 `/pool/servers/{id}/available` 查詢結果推算副本顯示狀態，
/// 讓來源衝突、斷線或撤銷訪問不必等待 60 秒背景輪詢就能即時反映。
String effectiveReplicaState(
  PoolReplica replica, {
  PoolSourceServer? server,
  List<PoolAvailableShare>? available,
  String? availableErrorCode,
}) {
  if (replica.isCloning) return 'cloning';
  if (available != null) {
    PoolAvailableShare? remote;
    for (final share in available) {
      if (share.id == replica.folderId) {
        remote = share;
        break;
      }
    }
    if (remote == null) return 'revoked';
    if (remote.state == 'blocked') return 'blocked';
    if (remote.state == 'paused') return 'paused';
    if (remote.state == 'missing') return 'missing';
    if (replica.isCloned && remote.epoch != replica.epoch && remote.state == 'active') return 'rebuilt';
    if (remote.state == 'active') return replica.isCloned ? 'ready' : 'not_cloned';
  }
  if (availableErrorCode != null) {
    return switch (availableErrorCode) {
      'disabled' => 'disabled',
      'server_unauthorized' || 'not_shared' || 'server_unknown' || 'device_required' => 'revoked',
      _ => (replica.isRevoked || replica.isBlocked) ? replica.state : 'disconnected',
    };
  }
  if (server != null && !server.connected && !replica.isRevoked && !replica.isBlocked) {
    return 'disconnected';
  }
  return replica.state;
}

/// 比對路徑前先正規化：連續的斜線併成一個、照 `.` 與 `..` 走、去掉結尾的斜線（根目錄留著 `/`）。
String normalizePoolPath(String path) {
  final raw = path.trim();
  if (raw.isEmpty) return '';
  final absolute = raw.startsWith('/');
  final parts = <String>[];
  for (final segment in raw.split('/')) {
    if (segment.isEmpty || segment == '.') continue;
    if (segment == '..') {
      if (parts.isNotEmpty && parts.last != '..') {
        parts.removeLast();
      } else if (!absolute) {
        parts.add(segment);
      }
      continue;
    }
    parts.add(segment);
  }
  final joined = parts.join('/');
  return absolute ? '/$joined' : joined;
}

/// 比對用的路徑：Windows 的路徑分隔符一律 `\`、不分大小寫（NTFS 預設如此），其他照 [normalizePoolPath]。
String _replicaKey(String path) =>
    isWindowsPath(path.trim()) ? normalizeWindowsPath(path).toLowerCase() : normalizePoolPath(path);

/// 依本機專案路徑尋找已建立的核心池共享項目（路徑正規化後精確相符）。
PoolShare? findPoolShareForPath(Iterable<PoolShare> shares, String? projectPath) {
  final key = _replicaKey(projectPath ?? '');
  if (key.isEmpty) return null;
  for (final share in shares) {
    if (_replicaKey(share.path) == key) return share;
  }
  return null;
}

/// 判斷某台已新增的遠端伺服器（[serverId] / [backendId]）是否已獲得指定 [share] 的訪問授權。
bool isServerAuthorizedOnShare(
  PoolShare? share, {
  String? serverId,
  String? backendId,
  Iterable<PoolPeer> peers = const [],
}) {
  if (share == null) return false;
  if (backendId != null && backendId.isNotEmpty && share.peers.contains(backendId)) {
    return true;
  }
  if (serverId != null && serverId.isNotEmpty) {
    if (share.peers.contains(serverId)) return true;
    for (final peer in peers) {
      if (peer.serverId == serverId && share.peers.contains(peer.backendId)) {
        return true;
      }
    }
  }
  return false;
}

/// 依會話工作目錄比對對應的共享副本（完全相符或位於該副本目錄底下，取最長路徑者；兩邊先正規化）；非副本會話回傳 null。
PoolReplica? matchReplicaForPath(List<PoolReplica> replicas, String? workPath) {
  final normalized = _replicaKey(workPath ?? '');
  if (normalized.isEmpty) return null;
  PoolReplica? best;
  var bestLen = -1;
  for (final replica in replicas) {
    final base = _replicaKey(replica.path);
    if (base.isEmpty || base == '/' || isDriveRoot(base)) continue;
    final exact = normalized == base;
    final nested = normalized.startsWith(base.endsWith(r'\') ? base : '$base${pathSeparator(base)}');
    if ((exact || nested) && base.length > bestLen) {
      best = replica;
      bestLen = base.length;
    }
  }
  return best;
}

/// 工作目錄在 [replica] 裡的關聯會話（供清單副行計數與詳情頁「关联会话」使用）：先在全部會話上以
/// [visibleSessions] 合併被恢復接續與同一對話的舊紀錄並排除隱藏項，再依 `session.poolReplicaId` 或
/// [workPathOf] 挑選（附屬終端不算），最後先排還在跑的、再依建立時間新到舊。
List<Session> poolReplicaSessions(
  PoolReplica replica,
  Iterable<Session> sessions,
  String? Function(Session) workPathOf,
) {
  final all = sessions is List<Session> ? sessions : sessions.toList();
  final matched = <Session>[];
  for (final session in visibleSessions(all, null)) {
    if (session.parent != null) continue;
    final byId = session.poolReplicaId != null && session.poolReplicaId == replica.id;
    if (!byId && matchReplicaForPath([replica], workPathOf(session)) == null) continue;
    matched.add(session);
  }
  matched.sort((a, b) {
    final aRun = a.status == 'running';
    final bRun = b.status == 'running';
    if (aRun != bRun) return aRun ? -1 : 1;
    return b.createdAt.compareTo(a.createdAt);
  });
  return matched;
}

/// 工作目錄在 [replica] 裡的代表會話（副本頁「打开会话」）：取 [poolReplicaSessions] 的第一筆（已合併接續紀錄）。
Session? poolReplicaSession(PoolReplica replica, Iterable<Session> sessions, String? Function(Session) workPathOf) {
  final list = poolReplicaSessions(replica, sessions, workPathOf);
  return list.isEmpty ? null : list.first;
}

/// 尋找本機（A）指定專案底下最合適的本機會話（先以 [visibleSessions] 合併接續與隱藏紀錄，再排除中轉與子會話）：
/// 還在跑的優先，其次最新建立。
Session? poolLocalProjectSession(String projectId, Iterable<Session> sessions) {
  final all = sessions is List<Session> ? sessions : sessions.toList();
  Session? best;
  for (final session in visibleSessions(all, null)) {
    if (session.server != null && session.server!.isNotEmpty) continue;
    if (session.projectId != projectId) continue;
    if (session.parent != null) continue;
    final running = session.status == 'running';
    final bestRunning = best?.status == 'running';
    if (best == null || (running && !bestRunning) || (running == bestRunning && session.createdAt > best.createdAt)) {
      best = session;
    }
  }
  return best;
}

/// 側欄共享狀態標記的色調。
enum PoolSidebarBadgeTone { warning, brand, neutral }

/// 側欄單列最多顯示一個的共享狀態標記（依優先序 1 最高 .. 5 最低）。
class PoolSidebarBadge {
  const PoolSidebarBadge({required this.label, required this.semantics, required this.tone, required this.priority});

  final String label;
  final String semantics;
  final PoolSidebarBadgeTone tone;
  final int priority;
}

/// 依優先序挑出最嚴重的一個側欄狀態標記；都沒有待處理項目時回傳 null。
PoolSidebarBadge? poolPickHighestBadge(Iterable<PoolSidebarBadge?> badges) {
  PoolSidebarBadge? best;
  for (final badge in badges) {
    if (badge == null) continue;
    if (best == null || badge.priority < best.priority) best = badge;
  }
  return best;
}

/// A 端共享目錄的側欄狀態標記（優先序：1 冲突 > 2 缺目录 > 3 已暂停）。
PoolSidebarBadge? poolShareSidebarBadge(PoolShare share) {
  if (share.isBlocked) {
    return const PoolSidebarBadge(label: '冲突', semantics: '存在写回冲突', tone: PoolSidebarBadgeTone.warning, priority: 1);
  }
  if (share.isMissing) {
    return const PoolSidebarBadge(label: '缺目录', semantics: '找不到共享的目录', tone: PoolSidebarBadgeTone.warning, priority: 2);
  }
  if (share.isSourcePaused) {
    final sem = isPoolSyncPausedNoGit(share.syncState) ? '未找到原 Git 仓库，已暂停同步' : '已暂停同步';
    return PoolSidebarBadge(label: '已暂停', semantics: sem, tone: PoolSidebarBadgeTone.warning, priority: 3);
  }
  if (share.isPaused) {
    return const PoolSidebarBadge(label: '已暂停', semantics: '已暂停共享', tone: PoolSidebarBadgeTone.warning, priority: 3);
  }
  return null;
}

/// 副本（B 端直接查看，或 A 端查看遠端會話）的側欄狀態標記：
/// 優先序 1 冲突 > 2 需重取／缺目录／已撤销 > 3 已暂停 > 4 无共同历史／分支不同 > 5 未写回／未推送／待确认。
/// 單純落後（hasUpdate）或一般連線狀態不加側欄記號，避免嘈雜。
PoolSidebarBadge? poolReplicaSidebarBadge(PoolReplica replica, {bool localOwner = false, PoolShare? localShare}) {
  if (localShare?.isBlocked == true || replica.isBlocked) {
    return const PoolSidebarBadge(label: '冲突', semantics: '存在写回冲突', tone: PoolSidebarBadgeTone.warning, priority: 1);
  }
  if (replica.isRebuilt) {
    return const PoolSidebarBadge(
      label: '需重取',
      semantics: '共享历史已重建，需要重新取得',
      tone: PoolSidebarBadgeTone.warning,
      priority: 2,
    );
  }
  if (localShare?.isMissing == true || replica.state == 'missing') {
    return const PoolSidebarBadge(label: '缺目录', semantics: '找不到共享的目录', tone: PoolSidebarBadgeTone.warning, priority: 2);
  }
  if (replica.isRevoked) {
    return const PoolSidebarBadge(label: '已撤销', semantics: '已撤销访问', tone: PoolSidebarBadgeTone.neutral, priority: 2);
  }
  if (localShare?.isSourcePaused == true || replica.isSourcePaused) {
    final pauseState = localShare?.isSourcePaused == true ? localShare!.syncState : replica.sourceState;
    final sem = isPoolSyncPausedNoGit(pauseState) ? '未找到原 Git 仓库，已暂停同步' : '已暂停同步';
    return PoolSidebarBadge(label: '已暂停', semantics: sem, tone: PoolSidebarBadgeTone.warning, priority: 3);
  }
  if (localShare?.isPaused == true || replica.state == 'paused') {
    return const PoolSidebarBadge(label: '已暂停', semantics: '已暂停共享', tone: PoolSidebarBadgeTone.warning, priority: 3);
  }
  if (replica.isCloned && replica.isUnrelated) {
    return const PoolSidebarBadge(
      label: '无共同历史',
      semantics: '本地分支与来源没有共同历史',
      tone: PoolSidebarBadgeTone.warning,
      priority: 4,
    );
  }
  final ownerSourceBranch = _effectiveOwnerSourceBranch(replica, localOwner: localOwner, localShare: localShare);
  final branchSwitched =
      replica.isCloned &&
      replica.branch != null &&
      replica.branch!.isNotEmpty &&
      ownerSourceBranch != null &&
      ownerSourceBranch.isNotEmpty &&
      ownerSourceBranch != replica.branch &&
      !(localOwner && localShare != null ? localShare.isUnversioned : replica.isSourceUnversioned);
  if (branchSwitched) {
    return PoolSidebarBadge(
      label: '分支不同',
      semantics: '来源已切换到 $ownerSourceBranch',
      tone: PoolSidebarBadgeTone.brand,
      priority: 4,
    );
  }
  if (replica.isCloned && replica.local?.hasLocalChanges == true) {
    return localOwner
        ? const PoolSidebarBadge(label: '未写回', semantics: '改动尚未写回本机', tone: PoolSidebarBadgeTone.brand, priority: 5)
        : const PoolSidebarBadge(label: '未推送', semantics: '改动尚未推送', tone: PoolSidebarBadgeTone.brand, priority: 5);
  }
  if (replica.hasUnknownPush) {
    return const PoolSidebarBadge(
      label: '待确认',
      semantics: '推送写回结果待确认',
      tone: PoolSidebarBadgeTone.neutral,
      priority: 5,
    );
  }
  return null;
}

/// A 端共享清單的 O(1) 對照表（依 ID 與正規化路徑建立，避免側欄每列掃整份清單）。
class PoolShareIndex {
  PoolShareIndex._(this.byId, this.byPath);

  factory PoolShareIndex.fromShares(Iterable<PoolShare> shares) {
    final byId = <String, PoolShare>{};
    final byPath = <String, PoolShare>{};
    for (final share in shares) {
      if (share.id.isNotEmpty) byId[share.id] = share;
      final key = _replicaKey(share.path);
      if (key.isNotEmpty) byPath[key] = share;
    }
    return PoolShareIndex._(byId, byPath);
  }

  static final empty = PoolShareIndex._(const {}, const {});

  final Map<String, PoolShare> byId;
  final Map<String, PoolShare> byPath;

  bool get isEmpty => byId.isEmpty && byPath.isEmpty;

  PoolShare? byShareId(String? id) => id == null || id.isEmpty ? null : byId[id];

  PoolShare? matchPath(String? path) {
    if (byPath.isEmpty || path == null || path.isEmpty) return null;
    return byPath[_replicaKey(path)];
  }
}

/// 單台伺服器的共享副本 O(1) 對照表（依副本 ID、來源共享 ID、正規化路徑建立；僅子目錄退回前綴比對）。
class PoolReplicaIndex {
  PoolReplicaIndex._(this.byId, this.byShareId, this.byPath, this._all);

  factory PoolReplicaIndex.fromReplicas(Iterable<PoolReplica> replicas) {
    final byId = <String, PoolReplica>{};
    final byShareId = <String, List<PoolReplica>>{};
    final byPath = <String, PoolReplica>{};
    final all = <PoolReplica>[];
    for (final replica in replicas) {
      all.add(replica);
      if (replica.id.isNotEmpty) byId[replica.id] = replica;
      if (replica.folderId.isNotEmpty) (byShareId[replica.folderId] ??= []).add(replica);
      final key = _replicaKey(replica.path);
      if (key.isNotEmpty) byPath[key] = replica;
    }
    return PoolReplicaIndex._(byId, byShareId, byPath, all);
  }

  static final empty = PoolReplicaIndex._(const {}, const {}, const {}, const []);

  final Map<String, PoolReplica> byId;
  final Map<String, List<PoolReplica>> byShareId;
  final Map<String, PoolReplica> byPath;
  final List<PoolReplica> _all;

  bool get isEmpty => _all.isEmpty;

  PoolReplica? matchPath(String? path) {
    if (_all.isEmpty || path == null || path.isEmpty) return null;
    final key = _replicaKey(path);
    if (key.isEmpty) return null;
    final exact = byPath[key];
    if (exact != null) return exact;
    return matchReplicaForPath(_all, path);
  }

  /// 依會話的 `poolReplicaId`（O(1)）優先對應副本，缺 ID 時再以工作目錄（O(1) 精確路徑，子目錄退回最長前綴）。
  PoolReplica? matchSession(Session session, String? workPath) {
    if (_all.isEmpty) return null;
    final id = session.poolReplicaId;
    if (id != null && id.isNotEmpty) {
      final hit = byId[id];
      if (hit != null) return hit;
    }
    return matchPath(workPath);
  }

  /// 用單一副本查詢（`GET /pool/replicas?id=…`）的結果更新索引：
  /// 若後端已依 [replicaId] 篩選，僅替換（或刪除）該筆並保留其餘副本；
  /// 若舊版後端忽略查詢參數而回傳多筆，直接替換為最新清單。
  PoolReplicaIndex mergeSingle(String replicaId, List<PoolReplica> fetched) {
    if (fetched.length > 1 || (fetched.length == 1 && fetched.first.id != replicaId)) {
      return PoolReplicaIndex.fromReplicas(fetched);
    }
    final next = <PoolReplica>[
      for (final existing in _all)
        if (existing.id != replicaId) existing,
      ...fetched,
    ];
    return PoolReplicaIndex.fromReplicas(next);
  }
}

/// 由 `GET /projects/{id}/git`（`GitFeed.project`）解析出的 A 端本機目錄唯讀 Git 摘要；
/// 讀不到或舊版後端缺欄位時為 null，畫面不顯示假數字。
class PoolLocalGitSummary {
  const PoolLocalGitSummary({
    required this.isRepo,
    this.branch,
    required this.dirtyCount,
    this.truncated = false,
    this.operation,
  });

  static PoolLocalGitSummary? tryParse(Map<String, dynamic>? json) {
    if (json == null) return null;
    if (json['repo'] == false) {
      return const PoolLocalGitSummary(isRepo: false, dirtyCount: 0);
    }
    if (json['files'] is! List && json['branch'] is! String && json['repo'] != true) return null;
    final parsed = GitStatus.fromJson(json);
    final rawBranch = parsed.branch?.trim();
    final op = parsed.operation;
    return PoolLocalGitSummary(
      isRepo: true,
      branch: rawBranch != null && rawBranch.isNotEmpty ? rawBranch : null,
      dirtyCount: parsed.files.length,
      truncated: parsed.truncated,
      operation: op != null && op.kind.trim().isNotEmpty ? op : null,
    );
  }

  final bool isRepo;
  final String? branch;
  final int dirtyCount;
  final bool truncated;
  final GitOperation? operation;
}

/// A 端本機目錄未提交改動數的顯示文案；非倉庫或讀不到時回傳 null（畫面省略該段）。
String? poolLocalGitDirtyText(PoolLocalGitSummary? summary) {
  if (summary == null || !summary.isRepo) return null;
  if (summary.dirtyCount == 0) return '无未提交的改动';
  if (summary.truncated) return '${summary.dirtyCount}+ 个未提交的改动';
  return '${summary.dirtyCount} 个未提交的改动';
}

/// 判斷 A 端遠端會話同步浮層是否顯示「切换本机分支」按鈕：
/// 僅在 `capabilities.kernelPoolSourceCheckout` 為 true、直連 A（非中轉）且資料夾使用 Git 時顯示。
bool poolCanShowSourceCheckout({
  required bool localOwner,
  required bool capabilityEnabled,
  required bool localDirectWritable,
  PoolShare? localShare,
  PoolLocalGitSummary? localGit,
  required PoolReplica replica,
}) {
  if (!localOwner || !capabilityEnabled || !localDirectWritable) return false;
  if (localGit != null) return localGit.isRepo;
  if (localShare != null) return !localShare.isUnversioned;
  return !replica.isSourceUnversioned;
}

/// 列出 A 端同一個本機專案目錄（不含獨立 worktree）中正在執行的本機會話標題，
/// 供「切换本机分支」在遠端亦有未推送改動時合併為單一確認卡（避免連續彈出兩次確認）。
List<String> poolRunningLocalProjectSessionTitles(String projectId, Iterable<Session> sessions) {
  if (projectId.isEmpty) return const [];
  final titles = <String>[];
  for (final s in sessions) {
    if (s.status != 'running' || s.hiddenAt != null) continue;
    if (s.server != null && s.server!.isNotEmpty) continue;
    if (s.projectId != projectId) continue;
    if (s.worktree != null && s.worktree!.removedAt == null && s.worktree!.path.isNotEmpty) continue;
    final name = (s.name ?? '').trim();
    final title = name.isNotEmpty ? name : s.title.trim();
    titles.add(title.isNotEmpty ? title : '未命名会话');
  }
  return titles;
}

/// `GET /pool/shares/{id}/git/branches` 單個本地分支項目（與會話 `git/branches` 欄位一致）。
class PoolSourceBranch {
  const PoolSourceBranch({
    required this.name,
    this.current = false,
    this.upstream,
    this.ahead = 0,
    this.behind = 0,
    this.at = 0,
    this.subject = '',
    this.worktree,
  });

  factory PoolSourceBranch.fromJson(Map<String, dynamic> json) => PoolSourceBranch(
    name: _as<String>(json['name']) ?? '',
    current: json['current'] == true,
    upstream: _as<String>(json['upstream']),
    ahead: _int(json['ahead']) ?? 0,
    behind: _int(json['behind']) ?? 0,
    at: _int(json['at']) ?? 0,
    subject: _as<String>(json['subject']) ?? '',
    worktree: _as<String>(json['worktree']),
  );

  final String name;
  final bool current;
  final String? upstream;
  final int ahead;
  final int behind;
  final int at;
  final String subject;

  /// 在另一個工作樹中簽出的路徑；非空時不可在此切換。
  final String? worktree;

  bool get inOtherWorktree => worktree != null && worktree!.isNotEmpty;
}

/// `GET /pool/shares/{id}/git/branches` 回應。
class PoolSourceBranches {
  const PoolSourceBranches({this.current, this.head, this.local = const []});

  factory PoolSourceBranches.fromJson(Map<String, dynamic> json) => PoolSourceBranches(
    current: _as<String>(json['current']),
    head: _as<String>(json['head']),
    local: [
      if (json['local'] is List)
        for (final item in json['local'] as List)
          if (item is Map) PoolSourceBranch.fromJson(item.cast<String, dynamic>()),
    ],
  );

  final String? current;
  final String? head;
  final List<PoolSourceBranch> local;
}

/// `POST /pool/shares/{id}/git/checkout` 成功回應。
class PoolSourceCheckoutResult {
  const PoolSourceCheckoutResult({required this.branch, required this.changed, required this.message});

  factory PoolSourceCheckoutResult.fromJson(Map<String, dynamic> json) => PoolSourceCheckoutResult(
    branch: _as<String>(json['branch']) ?? '',
    changed: json['changed'] == true,
    message: _as<String>(json['message']) ?? '',
  );

  final String branch;
  final bool changed;
  final String message;
}

/// `POST /pool/shares/{id}/git/checkout` 回傳 409 的結構化衝突資料。
class PoolSourceCheckoutConflict {
  const PoolSourceCheckoutConflict({
    required this.code,
    required this.message,
    this.count,
    this.sessions = const [],
    this.waiting,
    this.files = const [],
    this.operation,
    this.worktree,
    this.detail,
  });

  static PoolSourceCheckoutConflict? tryParse(Object error) {
    if (error is! ApiError || error.status != 409) return null;
    final code = error.code;
    if (code == null || code.isEmpty) return null;
    final body = error.body is Map ? (error.body as Map).cast<String, dynamic>() : const <String, dynamic>{};
    final sessions = <({String id, String title})>[];
    if (body['sessions'] is List) {
      for (final item in body['sessions'] as List) {
        if (item is Map) {
          final m = item.cast<String, dynamic>();
          sessions.add((id: _as<String>(m['id']) ?? '', title: _as<String>(m['title']) ?? ''));
        }
      }
    }
    final files = <String>[];
    if (body['files'] is List) {
      for (final item in body['files'] as List) {
        if (item is String && item.isNotEmpty) files.add(item);
      }
    }
    final waiting = _as<String>(body['waiting'])?.trim();
    return PoolSourceCheckoutConflict(
      code: code,
      message: error.message,
      count: _int(body['count']),
      sessions: sessions,
      waiting: waiting != null && waiting.isNotEmpty ? waiting : null,
      files: files,
      operation: _as<String>(body['operation']),
      worktree: _as<String>(body['worktree']),
      detail: _as<String>(body['detail']),
    );
  }

  final String code;
  final String message;
  final int? count;
  final List<({String id, String title})> sessions;
  final String? waiting;
  final List<String> files;
  final String? operation;
  final String? worktree;
  final String? detail;
}

/// `ignored_conflict` 最多顯示 5 個檔名，其餘彙整為剩餘與總數。
({List<String> shown, int remaining, int total}) poolSourceCheckoutIgnoredSummary(List<String> files, int? totalCount) {
  final shown = files.take(5).toList();
  final total = (totalCount != null && totalCount > files.length) ? totalCount : files.length;
  final remaining = total > shown.length ? total - shown.length : 0;
  return (shown: shown, remaining: remaining, total: total);
}

/// 新會話目錄選擇清單過濾：只列出可用（未取得／已取得）或已取得本地副本的項目。
List<({PoolReplica replica, String effectiveState})> usableReplicasForNewSession(
  List<PoolReplica> replicas, {
  Map<String, PoolSourceServer> serversById = const {},
  Map<String, List<PoolAvailableShare>> availableByServer = const {},
  Map<String, String?> availableErrorCodeByServer = const {},
}) {
  String stateOf(PoolReplica r) => effectiveReplicaState(
    r,
    server: serversById[r.serverId],
    available: availableByServer[r.serverId],
    availableErrorCode: availableErrorCodeByServer[r.serverId],
  );
  final filtered = [
    for (final r in replicas)
      if (r.isCloned || stateOf(r) == 'not_cloned' || stateOf(r) == 'ready') r,
  ];
  final sorted = sortPoolReplicas(filtered, stateOf: stateOf);
  return [for (final r in sorted) (replica: r, effectiveState: stateOf(r))];
}

/// 會話內共享同步狀態種類。
enum PoolSessionSyncKind {
  synced,
  unpushed,
  syncing,
  unknown,
  disconnected,
  conflict,
  revoked,
  rejected,
  ready,

  /// 來源有尚未取得的新版本（本地沒有未推送的改動）。
  behind,

  /// 來源暫停共享、找不到共享的目錄或未開啟共享文件夾：暫時無法拉取或推送。
  paused,

  /// 來源共享歷史已重建，要重新取得副本。
  rebuilt,

  /// 來源不在任何分支上（游離或變基中），同步已暫停。
  sourcePaused,

  /// 來源已切換到另一個分支，待使用者決定是否切換。
  sourceSwitched,

  /// 本地分支與來源同名分支沒有共同歷史，需切換到來源分支（原分支會改名保留）。
  unrelated,

  /// 讀不到副本本地的改動狀態（不在分支上或讀取失敗），無法確認有沒有未推送的改動。
  unchecked,
}

/// 會話內狀態列膠囊與浮層所需的整理結果。
class PoolSessionSync {
  const PoolSessionSync({
    required this.kind,
    required this.desktopLabel,
    required this.mobileLabel,
    required this.semanticsStatus,
    required this.headline,
    required this.detail,
    required this.serverName,
    this.latestPush,
    this.canRecheckPush = false,
    this.switchTargetBranch,
  });

  final PoolSessionSyncKind kind;
  final String desktopLabel;
  final String mobileLabel;
  final String semanticsStatus;
  final String headline;
  final String detail;
  final String serverName;
  final PoolPush? latestPush;
  final bool canRecheckPush;

  /// `sourceSwitched` 或 `unrelated` 時建議切換的目標分支名。
  final String? switchTargetBranch;

  bool get isConflict => kind == PoolSessionSyncKind.conflict;
  bool get isUnpushed => kind == PoolSessionSyncKind.unpushed;
  bool get isSourcePaused => kind == PoolSessionSyncKind.sourcePaused;
  String get semanticsLabel => '共享同步状态：$semanticsStatus，点击查看详情';
}

String? _effectiveOwnerSourceBranch(PoolReplica replica, {required bool localOwner, PoolShare? localShare}) {
  if (localOwner &&
      localShare != null &&
      !localShare.isUnversioned &&
      !localShare.isSourcePaused &&
      localShare.branch != null &&
      localShare.branch!.isNotEmpty) {
    return localShare.branch;
  }
  return replica.sourceBranch;
}

/// 依副本狀態與最新推送收據計算會話內狀態膠囊與浮層內容：
/// - 「已写回」「已同步」只描述現在兩邊一致：來源有新版本、暫停、重建或讀不到本地改動狀態時，先顯示那些狀態；
/// - 只有確認 A 端已完成寫回（`latestPush.state == 'synced'`）且目前無未推送改動才顯示「已写回」／「已写回本机」；
/// - 遠端工作區存在 `dirty > 0 || ahead > 0` 未推送改動時明確顯示 `unpushed`（「改动未写回本机」／「改动未推送」）；
/// - 傳送遺失或未收到最終退出幀一律顯示「结果待确认」，絕不自動重推；
/// - 被安全規則拒絕時原樣呈現後端原因並附「A 端目录与提交未改动」；
/// - [localOwner] 為 true 表示目前位於主導端 A 檢視遠端內核 B 上的池化會話（標籤以「本机」為中心）；
/// - [localShare] 為主導端 A 上對應的 `PoolShare`（用於即時偵測本機 `blocked` 衝突封鎖）。
PoolSessionSync resolvePoolSessionSync(
  PoolReplica replica, {
  String? effectiveState,
  List<PoolPush> pushes = const [],
  bool canUpdate = false,
  bool localOwner = false,
  PoolShare? localShare,
}) {
  final state = effectiveState ?? replica.state;
  final serverName = localOwner ? '本机' : (replica.serverName.isNotEmpty ? replica.serverName : '来源执行内核');
  final latestPush = pushes.isNotEmpty ? pushes.first : replica.latestPush;
  final hasPendingPush = pushes.any((p) => p.needsRecheck) || (replica.latestPush?.needsRecheck == true);
  final localChanges = replica.local?.hasLocalChanges == true;

  if (localShare?.isBlocked == true || state == 'blocked' || latestPush?.state == 'conflict') {
    final onOwner = localOwner || localShare != null;
    return PoolSessionSync(
      kind: PoolSessionSyncKind.conflict,
      desktopLabel: onOwner ? '存在写回冲突' : '共享 · 来源有冲突',
      mobileLabel: onOwner ? '写回冲突' : '来源有冲突',
      semanticsStatus: onOwner ? '存在写回冲突' : '「$serverName」有待处理的冲突',
      headline: onOwner ? '存在写回冲突' : '「$serverName」有待处理的冲突',
      detail: onOwner
          ? '写回本机目录时检测到外部修改，本机改动已受保护，同步已暂停。请在本机处理冲突后恢复同步。'
          : '「$serverName」上的共享目录有待处理的写回冲突，拉取与推送已暂停。请前往「$serverName」处理冲突。',
      serverName: serverName,
      latestPush: latestPush,
      canRecheckPush: hasPendingPush,
    );
  }
  if (state == 'revoked') {
    return PoolSessionSync(
      kind: PoolSessionSyncKind.revoked,
      desktopLabel: '共享 · 已撤销',
      mobileLabel: '已撤销',
      semanticsStatus: '已撤销',
      headline: '访问已撤销',
      detail: localOwner ? '已撤销该远程内核对此项目的授权。远程副本文件保留，但不再写回本机。' : '「$serverName」已撤销此文件夹的共享。本地副本文件已保留，可继续在本地对话，但不再与来源同步。',
      serverName: serverName,
      latestPush: latestPush,
    );
  }
  if (state == 'cloning' || latestPush?.state == 'applying') {
    return PoolSessionSync(
      kind: PoolSessionSyncKind.syncing,
      desktopLabel: '共享 · 同步中…',
      mobileLabel: '同步中',
      semanticsStatus: '同步中',
      headline: '正在同步',
      detail: localOwner ? '正在与远程内核同步并校验写回本机目录…' : '正在与「$serverName」同步…',
      serverName: serverName,
      latestPush: latestPush,
      canRecheckPush: hasPendingPush,
    );
  }
  if (latestPush?.state == 'unknown') {
    return PoolSessionSync(
      kind: PoolSessionSyncKind.unknown,
      desktopLabel: '共享 · 结果待确认',
      mobileLabel: '待确认',
      semanticsStatus: '结果待确认',
      headline: '结果待确认',
      detail: '连接在服务结束前断开，结果待确认。为避免重复变更，系统不会自动重新推送。',
      serverName: serverName,
      latestPush: latestPush,
      canRecheckPush: true,
    );
  }
  if (state == 'disconnected') {
    final queued = !localOwner && replica.queuedPush?.waiting == true;
    return PoolSessionSync(
      kind: PoolSessionSyncKind.disconnected,
      desktopLabel: queued ? '共享 · 等待推送' : '共享 · 连接已断开',
      mobileLabel: queued ? '等待推送' : '已断开',
      semanticsStatus: queued ? '连接已断开，等待推送' : '连接已断开',
      headline: '连接已断开',
      detail: queued
          ? '已记录这次推送，与「$serverName」恢复连接后自动送出。之后的改动不会一并推送。'
          : localOwner
          ? '与远程执行内核的反向同步通道已断开。远程副本可在离线期间独立工作，恢复连接后可继续拉取或推送。'
          : '与「$serverName」的连接已断开。仍可在此会话的本地副本中正常对话与编辑，恢复连接后再拉取或推送。',
      serverName: serverName,
      latestPush: latestPush,
      canRecheckPush: hasPendingPush,
    );
  }
  final sourceRef = localOwner ? '本机' : '「$serverName」';
  final keptNote = localChanges ? (localOwner ? '远程副本的改动已保留。' : '本地副本的改动已保留。') : '';
  if (state == 'paused' || state == 'missing' || state == 'disabled') {
    final (desktop, mobile, headline, detail) = switch (state) {
      'paused' => ('共享 · 已暂停', '已暂停', '$sourceRef已暂停共享', '$sourceRef已暂停此文件夹的共享，暂停期间无法拉取或推送。'),
      'missing' => ('共享 · 找不到目录', '找不到目录', '$sourceRef找不到共享的目录', '$sourceRef上的共享目录已不在原位置，暂时无法拉取或推送。'),
      _ => ('共享 · 未开启', '未开启', '$sourceRef未开启共享文件夹', '$sourceRef未开启共享文件夹，暂时无法拉取或推送。'),
    };
    return PoolSessionSync(
      kind: PoolSessionSyncKind.paused,
      desktopLabel: desktop,
      mobileLabel: mobile,
      semanticsStatus: headline,
      headline: headline,
      detail: '$detail$keptNote',
      serverName: serverName,
      latestPush: latestPush,
      canRecheckPush: hasPendingPush,
    );
  }
  if (state == 'rebuilt') {
    return PoolSessionSync(
      kind: PoolSessionSyncKind.rebuilt,
      desktopLabel: '共享 · 需重新取得',
      mobileLabel: '需重新取得',
      semanticsStatus: '共享历史已重建，需要重新取得',
      headline: '共享历史已重建',
      detail: localOwner ? '本机的共享历史已重建，远程副本需要重新取得后才能继续拉取或推送。$keptNote' : '来源共享历史已重建，需要前往同步详情重新取得本地副本。$keptNote',
      serverName: serverName,
      latestPush: latestPush,
      canRecheckPush: hasPendingPush,
    );
  }
  if (replica.isSourcePaused || localShare?.isSourcePaused == true) {
    final pauseState = localShare?.isSourcePaused == true ? localShare!.syncState : replica.sourceState;
    final pausedHeadline = poolSourcePausedText(serverName, localOwner: localOwner, syncState: pauseState);
    final noGitPause = isPoolSyncPausedNoGit(pauseState);
    final unknownPause = pauseState != null && !noGitPause && !isPoolSyncPausedDetachedOrRebase(pauseState);
    return PoolSessionSync(
      kind: PoolSessionSyncKind.sourcePaused,
      desktopLabel: '共享 · 已暂停',
      mobileLabel: '已暂停',
      semanticsStatus: pausedHeadline,
      headline: pausedHeadline,
      detail: noGitPause
          ? (localOwner
                ? '本机共享文件夹找不到 .git，已暂停拉取与推送。请放回 .git 或重建共享历史后再继续同步。$keptNote'
                : '「$serverName」上的共享文件夹找不到 .git，已暂停拉取与推送。请在「$serverName」放回 .git 或重建共享历史后再继续同步。$keptNote')
          : unknownPause
          ? (localOwner
                ? '本机已暂停此文件夹的同步，拉取与推送暂不可用。恢复后可继续同步。$keptNote'
                : '「$serverName」已暂停此文件夹的同步，拉取与推送暂不可用。恢复后可继续同步。$keptNote')
          : localOwner
          ? '本机文件夹当前处于游离状态或正在变基，已暂停拉取与推送。请先在本机切换回分支后再继续同步。$keptNote'
          : '「$serverName」上的共享文件夹当前处于游离状态或正在变基，已暂停拉取与推送。请先在「$serverName」切换回分支后再继续同步。$keptNote',
      serverName: serverName,
      latestPush: latestPush,
      canRecheckPush: hasPendingPush,
    );
  }
  if (latestPush?.state == 'not_received') {
    final raw = latestPush!.message?.trim() ?? '';
    final targetLabel = localOwner ? '本机' : '「$serverName」';
    final untouched = '${localOwner ? '本机' : '来源'}目录与提交未改动。';
    final detail = raw.isEmpty ? '$targetLabel未收下这次推送。$untouched' : (raw.contains('未改动') ? raw : '$raw。$untouched');
    return PoolSessionSync(
      kind: PoolSessionSyncKind.rejected,
      desktopLabel: '共享 · 未收下',
      mobileLabel: '未收下',
      semanticsStatus: '未收下',
      headline: '$targetLabel未收下这次推送',
      detail: detail,
      serverName: serverName,
      latestPush: latestPush,
      canRecheckPush: hasPendingPush,
    );
  }
  if (replica.isUnrelated) {
    final target = replica.effectiveSourceBranch;
    return PoolSessionSync(
      kind: PoolSessionSyncKind.unrelated,
      desktopLabel: '共享 · 无共同历史',
      mobileLabel: '无共同历史',
      semanticsStatus: '本地分支与来源没有共同历史',
      headline: '本地分支与来源没有共同历史',
      detail: '${poolUnrelatedText(target)}$keptNote',
      serverName: serverName,
      latestPush: latestPush,
      canRecheckPush: hasPendingPush,
      switchTargetBranch: target,
    );
  }
  final ownerSourceBranch = _effectiveOwnerSourceBranch(replica, localOwner: localOwner, localShare: localShare);
  final sourceBranchSwitched =
      (localOwner && localShare != null && !localShare.isUnversioned && !localShare.isSourcePaused)
      ? (replica.isCloned &&
            replica.branch != null &&
            replica.branch!.isNotEmpty &&
            ownerSourceBranch != null &&
            ownerSourceBranch.isNotEmpty &&
            ownerSourceBranch != replica.branch)
      : poolSourceBranchSwitched(replica);
  if (sourceBranchSwitched) {
    final target = ownerSourceBranch!;
    final current = replica.branch!;
    final dirty = replica.local?.dirty ?? 0;
    final ahead = replica.local?.ahead ?? 0;
    final subject = localOwner ? '远程副本' : '本地副本';
    final changesNote = dirty > 0
        ? '$subject当前在 $current，且存在 ${poolPushSummary(replica.local) ?? '未提交的改动'}。请先提交或清理未提交改动后再切换到 $target。'
        : ahead > 0
        ? '$subject当前在 $current，有 $ahead 个提交尚未推送。切换后这些提交会保留在 $current。'
        : '$subject当前在 $current，可切换到 $target 以继续同步。';
    return PoolSessionSync(
      kind: PoolSessionSyncKind.sourceSwitched,
      desktopLabel: '来源已切换到 $target',
      mobileLabel: '来源已切换',
      semanticsStatus: '来源已切换到 $target',
      headline: '来源已切换到 $target',
      detail: changesNote,
      serverName: serverName,
      latestPush: latestPush,
      canRecheckPush: hasPendingPush,
      switchTargetBranch: target,
    );
  }
  if (localChanges) {
    final summary = poolPushSummary(replica.local) ?? '未推送的改动';
    final divergedWithUpdate = (replica.hasUpdate || replica.sourceChanged) && poolDiverged(replica);
    return PoolSessionSync(
      kind: PoolSessionSyncKind.unpushed,
      desktopLabel: localOwner ? '改动未写回本机' : '改动未推送',
      mobileLabel: localOwner ? '未写回' : '未推送',
      semanticsStatus: localOwner ? '改动未写回本机' : '改动未推送',
      headline: localOwner ? '改动尚未写回本机' : '改动尚未推送',
      detail: divergedWithUpdate
          ? (localOwner ? '本机目录有新改动。$poolDivergedText' : '「$serverName」上的共享文件夹有新版本。$poolDivergedText')
          : localOwner
          ? '远程副本存在 $summary，推送后才会写回本机目录。'
          : replica.queuedPush?.error != null
          ? '自动推送未完成：${replica.queuedPush!.error}'
          : '本地副本存在 $summary，尚未推送至「$serverName」。',
      serverName: serverName,
      latestPush: latestPush,
      canRecheckPush: hasPendingPush,
    );
  }
  // 新後端每一筆都帶 `local`：已取得卻是 null 表示讀不到改動狀態，不能當成沒有改動。
  if (replica.quickSync && replica.isCloned && replica.local == null) {
    return PoolSessionSync(
      kind: PoolSessionSyncKind.unchecked,
      desktopLabel: '共享 · 状态未知',
      mobileLabel: '状态未知',
      semanticsStatus: '无法确认副本状态',
      headline: '无法确认副本状态',
      detail: localOwner ? '未能读取远程副本的改动状态，无法确认是否有尚未写回本机的改动。可重新检查状态。' : '未能读取本地副本的改动状态，无法确认是否有尚未推送的改动。可重新检查状态。',
      serverName: serverName,
      latestPush: latestPush,
      canRecheckPush: hasPendingPush,
    );
  }
  if (replica.hasUpdate || replica.sourceChanged) {
    return PoolSessionSync(
      kind: PoolSessionSyncKind.behind,
      desktopLabel: localOwner ? '本机有更新' : '共享 · 有新版本',
      mobileLabel: localOwner ? '本机有更新' : '有新版本',
      semanticsStatus: localOwner ? '本机目录有新改动' : '来源有新版本',
      headline: localOwner ? '本机目录有新改动' : '来源有新版本',
      detail: poolDiverged(replica)
          ? (localOwner ? '本机目录有新改动。$poolDivergedText' : '「$serverName」上的共享文件夹有新版本。$poolDivergedText')
          : canUpdate
          ? (localOwner ? '本机目录有新改动，可一键同步到远程副本。' : '「$serverName」上的共享文件夹有新版本，可更新到最新版本。')
          : (localOwner ? '本机目录有新改动，可在会话中拉取同步。' : '来源「$serverName」有新版本，可在会话或同步详情中检查拉取。'),
      serverName: serverName,
      latestPush: latestPush,
      canRecheckPush: hasPendingPush,
    );
  }
  if (latestPush?.isSynced == true) {
    final commit = shortCommit(latestPush!.commit);
    final itemsNote = latestPush.items != null ? '（${latestPush.items} 项改动）' : '';
    final commitNote = commit.isNotEmpty ? ' · 提交 $commit' : '';
    return PoolSessionSync(
      kind: PoolSessionSyncKind.synced,
      desktopLabel: localOwner ? '已写回本机' : '共享 · 已写回',
      mobileLabel: '已写回',
      semanticsStatus: localOwner ? '已写回本机' : '已写回',
      headline: localOwner ? '已写回本机' : '已写回',
      detail: localOwner ? '已写回本机目录$itemsNote$commitNote' : '已写回「$serverName」目录$itemsNote$commitNote',
      serverName: serverName,
      latestPush: latestPush,
      canRecheckPush: hasPendingPush,
    );
  }
  return PoolSessionSync(
    kind: PoolSessionSyncKind.ready,
    desktopLabel: localOwner ? '已同步本机' : '共享 · 已同步',
    mobileLabel: '已同步',
    semanticsStatus: localOwner ? '已同步本机' : '已同步',
    headline: localOwner ? '已同步本机' : '已同步',
    detail: localOwner ? '远程副本与本机目录保持一致，推送确认后将写回本机。' : '本地副本已与「$serverName」建立关联，推送确认后将在此显示写回结果。',
    serverName: serverName,
    latestPush: latestPush,
    canRecheckPush: hasPendingPush,
  );
}

/// 同步狀態明確可推送時才給一鍵推送：未推送改動，或上一次推送對方確認未收下（目錄與提交未改動，重推不會重複）。
/// 結果待確認、正在同步、連接已斷開、衝突、暫停、重建、撤銷與讀不到改動狀態一律不給，避免重複推送或推到不一致的副本。
/// 還有推送待查詢結果（[PoolSessionSync.canRecheckPush]）時也不給。
bool poolSyncAllowsPush(PoolSessionSync? sync) =>
    sync != null &&
    !sync.canRecheckPush &&
    (sync.kind == PoolSessionSyncKind.unpushed || sync.kind == PoolSessionSyncKind.rejected);

/// B 端副本清單排序：A 端衝突與需重新取得排在最前，其餘保留原本順序。
List<PoolReplica> sortPoolReplicas(List<PoolReplica> replicas, {String Function(PoolReplica)? stateOf}) {
  int priority(PoolReplica r) {
    final s = stateOf != null ? stateOf(r) : r.state;
    return switch (s) {
      'blocked' => 0,
      'rebuilt' => 1,
      'ready' => 2,
      'not_cloned' || 'cloning' => 3,
      'disconnected' || 'paused' || 'missing' || 'disabled' => 4,
      'revoked' => 5,
      _ => 6,
    };
  }

  final indexed = replicas.indexed.toList();
  indexed.sort((a, b) {
    final p = priority(a.$2).compareTo(priority(b.$2));
    return p != 0 ? p : a.$1.compareTo(b.$1);
  });
  return [for (final item in indexed) item.$2];
}

/// 格式化檔案體積。
String formatPoolBytes(int bytes) {
  if (bytes < 0) return '0 B';
  if (bytes < 1024) return '$bytes B';
  const units = ['KB', 'MB', 'GB', 'TB'];
  var value = bytes / 1024.0;
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  final digits = value >= 100 ? 0 : 1;
  return '${value.toStringAsFixed(digits)} ${units[unit]}';
}

/// 縮短 40 位提交雜湊為前 7 碼。
String shortCommit(String? oid) {
  if (oid == null || oid.isEmpty) return '';
  return oid.length <= 7 ? oid : oid.substring(0, 7);
}

/// 由絕對路徑取最後一段作為預設共享名稱（Windows 的 `D:\code\site` 取 `site`，磁碟根目錄沒有名稱）。
String defaultShareNameForPath(String path) {
  final raw = path.trim();
  if (isWindowsPath(raw)) {
    final parts = windowsParts(raw);
    return parts.length <= 1 ? '' : parts.last.trim();
  }
  final trimmed = raw.replaceAll(RegExp(r'/+$'), '');
  if (trimmed.isEmpty) return '';
  final last = trimmed.split('/').last.trim();
  return last;
}

/// 檢核共享顯示名稱（1–60 字、不含換行或控制字元）。
String? validatePoolShareName(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '请输入名称';
  if (trimmed.runes.any((r) => r < 0x20 || r == 0x7f)) return '名称不能包含换行或控制字符';
  if (trimmed.runes.length > poolShareNameMax) return '名称不能超过 $poolShareNameMax 个字符';
  return null;
}

/// 檢核單條排除規則（對齊 server/src/pool/snapshot.rs:43-84）。
String? validatePoolExcludeRule(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  if (trimmed.runes.length > poolExcludeRuleMaxLen) return '单条排除规则不能超过 $poolExcludeRuleMaxLen 个字符';
  if (trimmed.runes.any((r) => r < 0x20 || r == 0x7f)) return '排除规则不能包含换行或控制字符';
  final clean = trimmed.replaceFirst(RegExp(r'^/+'), '').replaceFirst(RegExp(r'/+$'), '');
  if (clean.isEmpty || clean.split('/').any((seg) => seg.isEmpty || seg == '.' || seg == '..')) {
    return '排除规则格式有误：$trimmed';
  }
  return null;
}

/// 解析多行自訂排除規則並合併預設勾選（去重保序），回傳錯誤訊息或規則清單。
({List<String> rules, String? error}) combinePoolExcludes({
  required Iterable<String> presets,
  required String customText,
}) {
  final out = <String>[];
  final seen = <String>{};
  void addRule(String rule) {
    final trimmed = rule.trim();
    if (trimmed.isEmpty || !seen.add(trimmed)) return;
    out.add(trimmed);
  }

  for (final preset in presets) {
    final err = validatePoolExcludeRule(preset);
    if (err != null) return (rules: const [], error: err);
    addRule(preset);
  }
  for (final line in customText.split('\n')) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) continue;
    final err = validatePoolExcludeRule(trimmed);
    if (err != null) return (rules: const [], error: err);
    addRule(trimmed);
  }
  if (out.length > poolExcludeRuleMaxCount) {
    return (rules: const [], error: '排除规则过多（上限 $poolExcludeRuleMaxCount 条）');
  }
  return (rules: out, error: null);
}

/// 共享清單排序：有衝突封鎖的排在最前，其餘保留原本順序。
List<PoolShare> sortPoolShares(List<PoolShare> shares) {
  final blocked = <PoolShare>[];
  final rest = <PoolShare>[];
  for (final share in shares) {
    if (share.isBlocked) {
      blocked.add(share);
    } else {
      rest.add(share);
    }
  }
  return [...blocked, ...rest];
}

/// 核心池 A 端 HTTP 接口封裝。
class PoolApi {
  const PoolApi(this.api);

  final Api api;

  Future<PoolSharesList> listShares() async {
    final json = await api.get<Map<String, dynamic>>('/pool/shares');
    return PoolSharesList.fromJson(json);
  }

  Future<List<PoolPeer>> listPeers() async {
    final json = await api.get<Map<String, dynamic>>('/pool/peers');
    return [
      if (json['peers'] is List)
        for (final item in json['peers'] as List)
          if (item is Map) PoolPeer.fromJson(item.cast<String, dynamic>()),
    ];
  }

  Future<PoolPreview> previewShare({
    required String path,
    required List<String> excludes,
    bool useGitignore = true,
  }) async {
    final json = await api.post<Map<String, dynamic>>('/pool/shares/preview', {
      'path': path,
      'excludes': excludes,
      'useGitignore': useGitignore,
    }, poolLongTimeout);
    return PoolPreview.fromJson(json);
  }

  Future<PoolShare> createShare({
    required String path,
    required String name,
    required List<String> excludes,
    required List<String> peers,
    bool useGitignore = true,
  }) async {
    final json = await api.post<Map<String, dynamic>>('/pool/shares', {
      'path': path,
      'name': name,
      'excludes': excludes,
      'useGitignore': useGitignore,
      'peers': peers,
    }, poolLongTimeout);
    return PoolShare.fromJson(json);
  }

  Future<PoolShareDetail> getShare(String id) async {
    final json = await api.get<Map<String, dynamic>>('/pool/shares/${Uri.encodeComponent(id)}');
    return PoolShareDetail.fromJson(json);
  }

  Future<PoolShare> patchShare(
    String id, {
    String? name,
    List<String>? excludes,
    bool? useGitignore,
    List<String>? peers,
    String? state,
    String? path,
    bool? confirm,
  }) async {
    final body = <String, Object?>{
      'name': ?name,
      'excludes': ?excludes,
      'useGitignore': ?useGitignore,
      'peers': ?peers,
      'state': ?state,
      'path': ?path,
      'confirm': ?confirm,
    };
    final json = await api.patchWithin<Map<String, dynamic>>(
      '/pool/shares/${Uri.encodeComponent(id)}',
      body,
      poolLongTimeout,
    );
    return PoolShare.fromJson(json);
  }

  Future<void> deleteShare(String id) async {
    await api.deleteWithin<Object?>('/pool/shares/${Uri.encodeComponent(id)}', poolLongTimeout);
  }

  Future<PoolShare> rebuildShare(String id) async {
    final json = await api.post<Map<String, dynamic>>(
      '/pool/shares/${Uri.encodeComponent(id)}/rebuild',
      const {},
      poolLongTimeout,
    );
    return PoolShare.fromJson(json);
  }

  /// 讀取 A 端共享資料夾的本地分支清單（`GET /pool/shares/{id}/git/branches`）。
  Future<PoolSourceBranches> listShareBranches(String id) async {
    final json = await api.get<Map<String, dynamic>>('/pool/shares/${Uri.encodeComponent(id)}/git/branches');
    return PoolSourceBranches.fromJson(json);
  }

  /// 切換 A 端共享資料夾的本地分支（`POST /pool/shares/{id}/git/checkout`）；
  /// 後端切換前後會各記一次快照，大型資料夾較耗時，逾時與「同步到远程」相同（[poolLongTimeout]）。
  Future<PoolSourceCheckoutResult> checkoutShareBranch(
    String id, {
    required String branch,
    bool confirm = false,
  }) async {
    final json = await api.post<Map<String, dynamic>>('/pool/shares/${Uri.encodeComponent(id)}/git/checkout', {
      'branch': branch,
      if (confirm) 'confirm': true,
    }, poolLongTimeout);
    return PoolSourceCheckoutResult.fromJson(json);
  }

  Future<PoolTxPage> listTransactions(String id, {String? before, int limit = 20}) async {
    final params = <String>[
      'limit=$limit',
      if (before != null && before.isNotEmpty) 'before=${Uri.encodeQueryComponent(before)}',
    ];
    final json = await api.get<Map<String, dynamic>>(
      '/pool/shares/${Uri.encodeComponent(id)}/transactions?${params.join('&')}',
    );
    return PoolTxPage.fromJson(json);
  }

  Future<PoolTransaction> getTransaction(String id, String tx) async {
    final json = await api.get<Map<String, dynamic>>(
      '/pool/shares/${Uri.encodeComponent(id)}/transactions/${Uri.encodeComponent(tx)}',
    );
    return PoolTransaction.fromJson(json);
  }

  Future<PoolFileDiff> conflictDiff(String id, String tx, String path) async {
    final json = await api.get<Map<String, dynamic>>(
      '/pool/shares/${Uri.encodeComponent(id)}/transactions/${Uri.encodeComponent(tx)}/diff?path=${Uri.encodeQueryComponent(path)}',
    );
    return PoolFileDiff.fromJson(json);
  }

  /// [theirs]：[action] 是 `keep_a` 時，逐檔改為採用對方版本的衝突檔案。
  Future<PoolResolveResult> resolveTransaction(
    String id,
    String tx, {
    required String action,
    String? seen,
    List<String> theirs = const [],
  }) async {
    final json = await api.post<Map<String, dynamic>>(
      '/pool/shares/${Uri.encodeComponent(id)}/transactions/${Uri.encodeComponent(tx)}/resolve',
      {'action': action, if (seen != null && seen.isNotEmpty) 'seen': seen, if (theirs.isNotEmpty) 'theirs': theirs},
      poolLongTimeout,
    );
    return PoolResolveResult.fromJson(json);
  }

  Future<PoolAbandonResult> abandonTransaction(String id, String tx, {required String seen}) async {
    final json = await api.post<Map<String, dynamic>>(
      '/pool/shares/${Uri.encodeComponent(id)}/transactions/${Uri.encodeComponent(tx)}/abandon',
      {'seen': seen},
      poolLongTimeout,
    );
    return PoolAbandonResult.fromJson(json);
  }

  Future<void> clearArtifacts(String id, String tx) async {
    await api.delete<Object?>(
      '/pool/shares/${Uri.encodeComponent(id)}/transactions/${Uri.encodeComponent(tx)}/artifacts',
    );
  }

  /// 按專案路徑對單台或多台遠端內核一鍵建立共享並增減授權（`POST /pool/shares/authorize`）。
  Future<PoolShare> authorizeShare({
    required String path,
    String? name,
    List<String>? excludes,
    bool useGitignore = true,
    List<String> grant = const [],
    List<String> revoke = const [],
  }) async {
    final json = await api.post<Map<String, dynamic>>('/pool/shares/authorize', {
      'path': path,
      if (name != null && name.trim().isNotEmpty) 'name': name.trim(),
      'excludes': ?excludes,
      'useGitignore': useGitignore,
      if (grant.isNotEmpty) 'grant': grant,
      if (revoke.isNotEmpty) 'revoke': revoke,
    }, poolLongTimeout);
    return PoolShare.fromJson(json);
  }

  /// 單獨撤銷某台遠端內核（`backendId` 或 `serverId`）對指定共享的訪問權（`DELETE /pool/shares/{id}/grants/{target}`）。
  Future<PoolShare> revokeShareGrant(String shareId, String target) async {
    final json = await api.deleteWithin<Map<String, dynamic>>(
      '/pool/shares/${Uri.encodeComponent(shareId)}/grants/${Uri.encodeComponent(target)}',
      poolLongTimeout,
    );
    return PoolShare.fromJson(json);
  }

  /// 在本機專案上以指定遠端執行內核冪等編排副本同步與會話啟動（`POST /pool/execute`）。
  Future<PoolRemoteExecuteResult> executeRemote({
    required String idempotencyKey,
    required String projectId,
    required String serverId,
    required String agent,
    List<String> args = const [],
    String? initialPrompt,
    String? title,
    String? profile,
    int? contextWindow,
    PoolBranchChoice? branchChoice,
    PoolArchiveConfirm? archiveConfirm,
    PoolTransfer? transfer,
  }) async {
    final prompt = initialPrompt != null && initialPrompt.isNotEmpty ? initialPrompt : null;
    final json = await api.post<Map<String, dynamic>>('/pool/execute', {
      'idempotencyKey': idempotencyKey,
      'projectId': projectId,
      'serverId': serverId,
      'agent': agent,
      'args': args,
      'initialPrompt': prompt,
      'title': title,
      if (profile != null && profile.isNotEmpty) 'profile': profile,
      'contextWindow': (contextWindow != null && contextWindow > 0) ? contextWindow : null,
      if (branchChoice != null) 'branchChoice': branchChoice.toJson(),
      if (archiveConfirm != null) 'archiveConfirm': archiveConfirm.toJson(),
      'background': true,
    }, poolCloneTimeout);
    return PoolRemoteExecuteResult.fromJson(
      await _settled(json, '/pool/execute/${Uri.encodeComponent(idempotencyKey)}', transfer),
    );
  }

  /// 透明執行副本 fetch：[serverId] 不為空時走主導端 Core-to-Core 代理（避免瀏覽器中轉 403），否則直連呼叫 B 端。
  Future<PoolReplica> remoteReplicaFetch(String replicaId, {String? serverId, bool confirm = false}) async {
    if (serverId == null || serverId.isEmpty) {
      return fetchReplica(replicaId, confirm: confirm);
    }
    final json = await api.post<Map<String, dynamic>>(
      '/pool/remote/${Uri.encodeComponent(serverId)}/replicas/${Uri.encodeComponent(replicaId)}/fetch',
      {'confirm': confirm},
      poolLongTimeout,
    );
    return PoolReplica.fromJson(json);
  }

  /// 透明執行副本快進更新（本機新改動同步至遠端）：[serverId] 不為空時走主導端 Core-to-Core 代理，否則直連呼叫 B 端。
  Future<PoolUpdateResult> remoteReplicaUpdate(String replicaId, {String? serverId}) async {
    if (serverId == null || serverId.isEmpty) {
      return updateReplica(replicaId);
    }
    final json = await api.post<Map<String, dynamic>>(
      '/pool/remote/${Uri.encodeComponent(serverId)}/replicas/${Uri.encodeComponent(replicaId)}/update',
      const {},
      poolLongTimeout,
    );
    return PoolUpdateResult.fromJson(json);
  }

  /// 透明執行副本推送寫回本機：[serverId] 不為空時走主導端 Core-to-Core 代理，否則直連呼叫 B 端。
  /// [expect] 是推送前列出改動時的指紋（[PoolPushPreview.fingerprint]）。
  Future<PoolPushResult> remoteReplicaPush(
    String replicaId, {
    String? serverId,
    String? message,
    String? expect,
    bool queue = false,
  }) async {
    if (serverId == null || serverId.isEmpty) {
      return pushReplica(replicaId, message: message, expect: expect, queue: queue);
    }
    final text = message?.trim() ?? '';
    final json = await api.post<Map<String, dynamic>>(
      '/pool/remote/${Uri.encodeComponent(serverId)}/replicas/${Uri.encodeComponent(replicaId)}/push',
      {'message': text.isNotEmpty ? text : null, if (expect != null && expect.isNotEmpty) 'expect': expect},
      poolPushTimeout,
    );
    return PoolPushResult.fromJson(json);
  }

  /// 透明執行副本切換分支：[serverId] 不為空時走主導端 Core-to-Core 代理，否則直連呼叫 B 端。
  Future<PoolSwitchResult> remoteReplicaSwitch(
    String replicaId, {
    String? serverId,
    required String branch,
    String? session,
  }) async {
    if (serverId == null || serverId.isEmpty) {
      return switchReplica(replicaId, branch: branch, session: session);
    }
    final json = await api.post<Map<String, dynamic>>(
      '/pool/remote/${Uri.encodeComponent(serverId)}/replicas/${Uri.encodeComponent(replicaId)}/switch',
      {'branch': branch, if (session != null && session.isNotEmpty) 'session': session},
      poolLongTimeout,
    );
    return PoolSwitchResult.fromJson(json);
  }

  /// 推送前列出要提交的檔：[serverId] 不為空時經主導端轉給執行內核。[session] 是發問的會話，不算進其他會話。
  /// 執行內核（或轉發的主導端）是舊版、沒有這個介面時（沒有代碼或 `unsupported` 的 404）回傳 null，照舊直接推送。
  Future<PoolPushPreview?> remoteReplicaPushPreview(String replicaId, {String? serverId, String? session}) async {
    try {
      final json = await api.post<Map<String, dynamic>>(_pushPreviewPath(replicaId, serverId), {
        if (session != null && session.isNotEmpty) 'session': session,
      });
      return PoolPushPreview.fromJson(json);
    } on ApiError catch (err) {
      if (err.status == 404 && (err.code == null || err.code == 'unsupported')) return null;
      rethrow;
    }
  }

  /// 推送前查看 [path] 這個檔案的差異（同一個接口帶 `path`）；只在 [PoolPushPreview.diffs] 為 true 時提供。
  Future<PoolFileDiff> remoteReplicaPushDiff(String replicaId, String path, {String? serverId}) async =>
      PoolFileDiff.fromJson(
        await api.post<Map<String, dynamic>>(_pushPreviewPath(replicaId, serverId), {'path': path}),
      );

  String _pushPreviewPath(String replicaId, String? serverId) => serverId == null || serverId.isEmpty
      ? '/pool/replicas/${Uri.encodeComponent(replicaId)}/push-preview'
      : '/pool/remote/${Uri.encodeComponent(serverId)}/replicas/${Uri.encodeComponent(replicaId)}/push-preview';

  // ---- B 端（使用方）接口 ----

  /// 給了 [id] 或 [path] 時只取 `id` 相同、或 [path] 位於其目錄裡的副本（會話頁只查自己的副本，後端不必逐一讀每個副本的
  /// 本地狀態）。後端只粗篩：呼叫端仍要用 [matchReplicaForPath] 比對；舊版後端不認得這兩個參數，照舊回傳全部。
  Future<PoolReplicasList> listReplicas({String? id, String? path}) async {
    final query = {if (id != null && id.isNotEmpty) 'id': id, 'path': ?path};
    final json = await api.get<Map<String, dynamic>>(
      query.isEmpty ? '/pool/replicas' : '/pool/replicas?${Uri(queryParameters: query).query}',
    );
    return PoolReplicasList.fromJson(json);
  }

  Future<List<PoolAvailableShare>> listAvailableFromServer(String serverId) async {
    final json = await api.get<Map<String, dynamic>>('/pool/servers/${Uri.encodeComponent(serverId)}/available');
    return [
      if (json['shares'] is List)
        for (final item in json['shares'] as List)
          if (item is Map) PoolAvailableShare.fromJson(item.cast<String, dynamic>()),
    ];
  }

  Future<PoolReplica> addReplica({required String serverId, required String folderId}) async {
    final json = await api.post<Map<String, dynamic>>('/pool/replicas', {'serverId': serverId, 'folderId': folderId});
    return PoolReplica.fromJson(json);
  }

  Future<void> removeReplica(String id) async {
    await api.delete<Object?>('/pool/replicas/${Uri.encodeComponent(id)}');
  }

  static const _pollEvery = Duration(seconds: 1);

  /// 查進度時短暫連不上（手機切到背景、換網路）再試這麼多次；後端的工作不受影響。
  static const _pollRetries = 30;

  /// 後端回 `pending` 時每秒查一次 [path] 直到做完，期間更新 [transfer]；做完的內容（或錯誤）照原本的請求回傳。
  Future<Map<String, dynamic>> _settled(Map<String, dynamic> first, String path, PoolTransfer? transfer) async {
    var json = first;
    var failed = 0;
    while (json['pending'] == true) {
      transfer?._update(
        json['progress'] is Map
            ? PoolTransferProgress.fromJson((json['progress'] as Map).cast<String, dynamic>())
            : null,
        () => api.delete<Object?>(path),
      );
      await Future<void>.delayed(_pollEvery);
      // 頁面已經離開：後端照做，不必再問。
      if (transfer?._disposed ?? false) throw const ApiError('已取消', 0, {'code': 'cancelled'});
      try {
        json = await api.get<Map<String, dynamic>>(path);
        failed = 0;
      } on ApiError catch (error) {
        if (!error.transient || ++failed > _pollRetries) rethrow;
      }
    }
    return json;
  }

  Future<PoolCloneResult> cloneReplica(String id, {PoolArchiveConfirm? archiveConfirm, PoolTransfer? transfer}) async {
    final path = '/pool/replicas/${Uri.encodeComponent(id)}/clone';
    final json = await api.post<Map<String, dynamic>>(path, {
      if (archiveConfirm != null) 'archiveConfirm': archiveConfirm.toJson(),
      'background': true,
    }, poolCloneTimeout);
    return PoolCloneResult.fromJson(await _settled(json, path, transfer));
  }

  /// 跟著已經在進行的取得（別的裝置、別的頁面開始的），做完或停下時結束；舊版後端沒有這個接口，回 ApiError。
  Future<void> followClone(String id, PoolTransfer transfer) =>
      _settled(const {'pending': true}, '/pool/replicas/${Uri.encodeComponent(id)}/clone', transfer);

  Future<PoolReplica> fetchReplica(String id, {bool confirm = false}) async {
    final json = await api.post<Map<String, dynamic>>(
      '/pool/replicas/${Uri.encodeComponent(id)}/fetch',
      confirm ? const {'confirm': true} : const {},
      poolLongTimeout,
    );
    return PoolReplica.fromJson(json);
  }

  /// 取得最新版本並快進（失敗是 409 的 `dirty`、`diverged`、`detached` 或核心池既有的錯誤碼）。
  Future<PoolUpdateResult> updateReplica(String id) async {
    final json = await api.post<Map<String, dynamic>>(
      '/pool/replicas/${Uri.encodeComponent(id)}/update',
      const {},
      poolLongTimeout,
    );
    return PoolUpdateResult.fromJson(json);
  }

  /// 推送本地改動：有未提交改動時先全部提交（[message] 留空時後端用預設說明），再推送回來源。
  /// 寫回衝突或被來源拒絕也是 200，結果在 `push.state`；409 是 `nothing`、`behind`、`detached`。
  /// [queue]：連不上來源時先記下，恢復連線後由後端送出（[PoolReplica.queuesPush] 的後端才認得）。
  Future<PoolPushResult> pushReplica(String id, {String? message, String? expect, bool queue = false}) async {
    final text = message?.trim() ?? '';
    final json = await api.post<Map<String, dynamic>>('/pool/replicas/${Uri.encodeComponent(id)}/push', {
      if (text.isNotEmpty) 'message': text,
      if (expect != null && expect.isNotEmpty) 'expect': expect,
      if (queue) 'queue': true,
    }, poolPushTimeout);
    return PoolPushResult.fromJson(json);
  }

  /// 取消等待恢復連線的推送，或關掉沒推成的原因；提交留在副本裡。
  Future<void> cancelQueuedPush(String id) => api.delete<Object?>('/pool/replicas/${Uri.encodeComponent(id)}/push');

  /// 切換副本到來源分支（`POST /pool/replicas/{id}/switch`）；帶入發問的 [session] 以豁免該閒置會話。
  Future<PoolSwitchResult> switchReplica(String id, {required String branch, String? session}) async {
    final json = await api.post<Map<String, dynamic>>('/pool/replicas/${Uri.encodeComponent(id)}/switch', {
      'branch': branch,
      if (session != null && session.isNotEmpty) 'session': session,
    }, poolLongTimeout);
    return PoolSwitchResult.fromJson(json);
  }

  Future<List<PoolPush>> listReplicaPushes(String id, {bool recheck = false}) async {
    final path = '/pool/replicas/${Uri.encodeComponent(id)}/pushes${recheck ? '?recheck=1' : ''}';
    final json = await api.get<Map<String, dynamic>>(path);
    return [
      if (json['pushes'] is List)
        for (final item in json['pushes'] as List)
          if (item is Map) PoolPush.fromJson(item.cast<String, dynamic>()),
    ];
  }
}
