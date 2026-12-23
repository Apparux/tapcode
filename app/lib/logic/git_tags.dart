// Git 標籤清單的純邏輯：本地／遠端標籤資料模型、狀態合併（未推送／仅在远程／与远程不一致／已同步）、搜尋篩選與確認文案。
import '../api/models.dart' show Json;
import 'git.dart' show shortHash;

int _int(Object? value) => value is num ? value.toInt() : 0;

String? _string(Object? value) => value is String ? value : null;

/// 本地標籤（`GET /sessions/{id}/git/tags` 的一項）。
/// [hash] 一律為標籤最終指向的提交（或物件）；[commit] 為 false 表示指向非提交物件（例如 blob 或 tree）。
class LocalTag {
  const LocalTag({
    required this.name,
    required this.hash,
    this.at = 0,
    this.annotated = false,
    this.subject = '',
    this.message,
    this.commit = true,
  });

  factory LocalTag.fromJson(Json json) => LocalTag(
    name: _string(json['name']) ?? '',
    hash: _string(json['hash']) ?? '',
    at: _int(json['at']),
    annotated: json['annotated'] == true,
    subject: _string(json['subject']) ?? '',
    message: _string(json['message']),
    commit: json['commit'] != false,
  );

  final String name;
  final String hash;
  final int at;
  final bool annotated;
  final String subject;
  final String? message;
  final bool commit;
}

/// 遠端標籤（`GET /sessions/{id}/git/tags/remote` 的一項；[hash] 已剝開為最終指向的提交）。
class RemoteTag {
  const RemoteTag({required this.name, required this.hash});

  factory RemoteTag.fromJson(Json json) =>
      RemoteTag(name: _string(json['name']) ?? '', hash: _string(json['hash']) ?? '');

  final String name;
  final String hash;
}

/// `GET /sessions/{id}/git/tags` 的回應：依建立時間由新到舊的本地標籤、遠端名稱清單與預設遠端。
class LocalTagsResult {
  const LocalTagsResult({required this.tags, this.remotes = const [], this.defaultRemote});

  factory LocalTagsResult.fromJson(Json json) {
    final remotes = [
      for (final item in json['remotes'] as List? ?? const [])
        if (item is String && item.isNotEmpty) item,
    ];
    final defaultRemote = _string(json['defaultRemote']);
    return LocalTagsResult(
      tags: [
        for (final item in json['tags'] as List? ?? const [])
          if (item is Map) LocalTag.fromJson(item.cast<String, dynamic>()),
      ],
      remotes: remotes,
      defaultRemote: defaultRemote != null && remotes.contains(defaultRemote) ? defaultRemote : null,
    );
  }

  final List<LocalTag> tags;
  final List<String> remotes;
  final String? defaultRemote;

  /// 預設用來比對與推送的遠端；無遠端時回 null。
  String? get preferredRemote => defaultRemote ?? (remotes.isEmpty ? null : remotes.first);
}

/// `GET /sessions/{id}/git/tags/remote` 的回應。
class RemoteTagsResult {
  const RemoteTagsResult({required this.remote, required this.tags});

  factory RemoteTagsResult.fromJson(Json json) => RemoteTagsResult(
    remote: _string(json['remote']) ?? '',
    tags: [
      for (final item in json['tags'] as List? ?? const [])
        if (item is Map) RemoteTag.fromJson(item.cast<String, dynamic>()),
    ],
  );

  final String remote;
  final List<RemoteTag> tags;
}

/// 單一標籤相對於目前遠端的同步狀態。
/// - [unknown]：遠端尚未載入或讀取失敗（無遠端時同樣不加遠端標示）。
/// - [synced]：本地與遠端指向相同提交，介面不加標示。
/// - [unpushed]：僅存在本地。
/// - [remoteOnly]：僅存在遠端。
/// - [diverged]：本地與遠端均有同名標籤，但指向不同提交。
enum TagSyncState { unknown, synced, unpushed, remoteOnly, diverged }

/// 合併本地與遠端後供清單呈現的單筆標籤項目。
class TagEntry {
  const TagEntry({required this.name, required this.state, this.local, this.remoteHash});

  final String name;
  final TagSyncState state;
  final LocalTag? local;
  final String? remoteHash;

  /// 供顯示與跳轉的目標提交 hash（本地優先，否則為遠端 hash）。
  String get hash => local?.hash ?? remoteHash ?? '';

  /// 是否指向提交物件（僅在遠端的標籤預設視為提交）。
  bool get commit => local?.commit ?? true;

  /// 建立時間（Unix 秒；僅在遠端時為 0）。
  int get at => local?.at ?? 0;

  /// 顯示用的摘要說明（附註標籤為第一行說明，輕量標籤為提交標題）。
  String get subject => local?.subject ?? '';

  /// 完整附註說明（若有）。
  String? get message => local?.message;

  bool get annotated => local?.annotated ?? false;
}

/// 合併本地標籤與遠端標籤：保留本地依時間由新到舊的順序，僅在遠端的標籤排在最後（依名稱由新到舊字典序）。
/// [remote] 為 null 代表遠端尚未載入、讀取失敗或無遠端，此時本地標籤的狀態一律為 [TagSyncState.unknown]。
List<TagEntry> mergeTags(List<LocalTag> local, List<RemoteTag>? remote) {
  if (remote == null) {
    return [for (final tag in local) TagEntry(name: tag.name, state: TagSyncState.unknown, local: tag)];
  }
  final remoteByName = <String, String>{for (final tag in remote) tag.name: tag.hash};
  final localNames = <String>{};
  final result = <TagEntry>[];
  for (final tag in local) {
    localNames.add(tag.name);
    final remoteHash = remoteByName[tag.name];
    final state = switch (remoteHash) {
      null => TagSyncState.unpushed,
      final h when h == tag.hash => TagSyncState.synced,
      _ => TagSyncState.diverged,
    };
    result.add(TagEntry(name: tag.name, state: state, local: tag, remoteHash: remoteHash));
  }
  final remoteOnly = [
    for (final tag in remote)
      if (!localNames.contains(tag.name)) tag,
  ]..sort((a, b) => b.name.compareTo(a.name));
  for (final tag in remoteOnly) {
    result.add(TagEntry(name: tag.name, state: TagSyncState.remoteOnly, remoteHash: tag.hash));
  }
  return result;
}

/// 依搜尋字詞篩選標籤（比對名稱、說明與提交 hash，不分大小寫）。
List<TagEntry> filterTags(List<TagEntry> entries, String query) {
  final words = query.trim().toLowerCase();
  if (words.isEmpty) return entries;
  return [
    for (final entry in entries)
      if (entry.name.toLowerCase().contains(words) ||
          entry.subject.toLowerCase().contains(words) ||
          entry.hash.toLowerCase().contains(words) ||
          (entry.remoteHash?.toLowerCase().contains(words) ?? false))
        entry,
  ];
}

/// 狀態徽章文字；已同步與未知狀態回 null（不顯示標示）。
String? tagSyncBadge(TagSyncState state) => switch (state) {
  TagSyncState.unpushed => '未推送',
  TagSyncState.remoteOnly => '仅在远程',
  TagSyncState.diverged => '与远程不一致',
  TagSyncState.synced || TagSyncState.unknown => null,
};

/// 簽出標籤的確認文案（沿用提交簽出的游離 HEAD 提示）。
String tagCheckoutConfirmText(String name, String hash) =>
    '签出标签 $name（${shortHash(hash)}）？将进入游离 HEAD：在此处的新提交不属于任何分支，切换前请先新建分支。';

/// 刪除本地標籤的確認文案。
String tagDeleteLocalConfirmText(String name, String hash) => '确定删除本地标签 $name（${shortHash(hash)}）？此操作仅删除本地标签，不影响远程仓库。';

/// 刪除遠端標籤的確認文案：明示遠端名稱並提醒可能影響依此標籤觸發的發佈流程。
String tagDeleteRemoteConfirmText(String name, String remote, String hash) =>
    '确定从远程 $remote 删除标签 $name（${shortHash(hash)}）？删除远程标签可能影响依赖此标签触发的发布流程或构建记录，且不可撤销。';
