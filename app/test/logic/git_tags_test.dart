// Git 標籤清單邏輯的單元測試：解析本地與遠端回應、同步狀態合併、搜尋篩選、確認文案與新建後推送失敗回應解析。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/git.dart';
import 'package:tap_code/logic/git_errors.dart';
import 'package:tap_code/logic/git_tags.dart';

void main() {
  test('LocalTagsResult 解析本地標籤、非提交物件與預設遠端', () {
    final parsed = LocalTagsResult.fromJson({
      'tags': [
        {
          'name': 'v2.0.0',
          'hash': '1111111111111111111111111111111111111111',
          'at': 1700000200,
          'annotated': true,
          'subject': '发布 2.0',
          'message': '发布 2.0\n\n补充说明',
        },
        {
          'name': 'blob-tag',
          'hash': '2222222222222222222222222222222222222222',
          'at': 1700000100,
          'annotated': false,
          'subject': '',
          'commit': false,
        },
      ],
      'remotes': ['origin', 'upstream'],
      'defaultRemote': 'upstream',
    });
    expect(parsed.tags, hasLength(2));
    expect(parsed.tags[0].annotated, isTrue);
    expect(parsed.tags[0].commit, isTrue);
    expect(parsed.tags[0].message, contains('补充说明'));
    expect(parsed.tags[1].commit, isFalse);
    expect(parsed.preferredRemote, 'upstream');
  });

  test('LocalTagsResult 預設遠端不在 remotes 時退回第一個遠端，無遠端時回 null', () {
    final fallback = LocalTagsResult.fromJson({
      'tags': const [],
      'remotes': ['origin'],
      'defaultRemote': 'missing',
    });
    expect(fallback.preferredRemote, 'origin');
    final none = LocalTagsResult.fromJson({'tags': const [], 'remotes': const []});
    expect(none.preferredRemote, isNull);
  });

  test('mergeTags：遠端未載入時全為 unknown 且無徽章', () {
    const local = [LocalTag(name: 'v1.0.0', hash: 'aaaaaaa111', at: 100, subject: '首版')];
    final entries = mergeTags(local, null);
    expect(entries, hasLength(1));
    expect(entries.single.state, TagSyncState.unknown);
    expect(tagSyncBadge(entries.single.state), isNull);
  });

  test('mergeTags 正確區分已同步、未推送、與遠端不一致與僅在遠端，並保留本地順序', () {
    const local = [
      LocalTag(name: 'v1.3.0', hash: 'ccccccc111', at: 300, subject: '本地新版'),
      LocalTag(name: 'v1.2.0', hash: 'bbbbbbb111', at: 200, subject: '分叉标签'),
      LocalTag(name: 'v1.1.0', hash: 'aaaaaaa111', at: 100, subject: '已同步'),
    ];
    const remote = [
      RemoteTag(name: 'v1.1.0', hash: 'aaaaaaa111'),
      RemoteTag(name: 'v1.2.0', hash: 'ddddddd999'),
      RemoteTag(name: 'v0.9.0', hash: 'eeeeeee111'),
      RemoteTag(name: 'v1.0.0', hash: 'fffffff111'),
    ];
    final entries = mergeTags(local, remote);
    expect(
      [for (final e in entries) (e.name, e.state)],
      [
        ('v1.3.0', TagSyncState.unpushed),
        ('v1.2.0', TagSyncState.diverged),
        ('v1.1.0', TagSyncState.synced),
        ('v1.0.0', TagSyncState.remoteOnly),
        ('v0.9.0', TagSyncState.remoteOnly),
      ],
    );
    expect(tagSyncBadge(TagSyncState.unpushed), '未推送');
    expect(tagSyncBadge(TagSyncState.diverged), '与远程不一致');
    expect(tagSyncBadge(TagSyncState.synced), isNull);
    expect(tagSyncBadge(TagSyncState.remoteOnly), '仅在远程');
    expect(entries[1].remoteHash, 'ddddddd999');
    expect(entries[3].local, isNull);
    expect(entries[3].hash, 'fffffff111');
  });

  test('filterTags 支援名稱、說明與 hash 篩選，空查詢直接回原清單', () {
    const local = [
      LocalTag(name: 'v2.0.0', hash: '1234567abcdef', subject: '正式发布'),
      LocalTag(name: 'beta-1', hash: '9999999abcdef', subject: '内测版本'),
    ];
    final entries = mergeTags(local, null);
    expect(identical(filterTags(entries, '   '), entries), isTrue);
    expect(filterTags(entries, 'V2').map((e) => e.name), ['v2.0.0']);
    expect(filterTags(entries, '内测').map((e) => e.name), ['beta-1']);
    expect(filterTags(entries, '1234567').map((e) => e.name), ['v2.0.0']);
  });

  test('確認文案包含標籤名稱、短 hash、遠端名稱與發佈流程提醒', () {
    expect(tagCheckoutConfirmText('v1.0.0', 'abcdef1234567'), contains('游离 HEAD'));
    expect(tagDeleteLocalConfirmText('v1.0.0', 'abcdef1234567'), contains('不影响远程仓库'));
    final remoteDelete = tagDeleteRemoteConfirmText('v1.0.0', 'origin', 'abcdef1234567');
    expect(remoteDelete, contains('origin'));
    expect(remoteDelete, contains('v1.0.0'));
    expect(remoteDelete, contains('发布流程'));
  });

  test('GitDone 透過 warning 解析本地建立成功但推送失敗的回應', () {
    final standard = GitDone.fromJson({
      'message': '已新建标签 v1.0.0',
      'warning': {'error': '连不上远程仓库', 'kind': 'network', 'detail': 'timeout'},
    });
    expect(standard.warningError?.kind, GitErrorKind.network);
    expect(standard.warningError?.message, '连不上远程仓库');
  });

  test('推送與刪除標籤的網路錯誤提供重试', () {
    expect(adviceFor(GitErrorKind.network, 'x', GitDoing.pushTag).steps, [NextStep.retry]);
    expect(adviceFor(GitErrorKind.network, 'x', GitDoing.deleteTag).steps, [NextStep.retry]);
  });
}
