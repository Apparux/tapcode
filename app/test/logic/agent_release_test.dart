// 搬自 web/src/agentLaunch.test.ts 的「對話解析」「releaseDate」：同一批案例、同樣的預期值。另外加上
// web/src/AgentVersion.tsx 寫的字（版本那一行後面的狀態、更新的結果、「更新说明」頁沒有內容時的那一句、查於幾點）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/agent_release.dart';

void main() {
  group('對話解析', () {
    test('版本那一格只寫短的一行：外掛的版本與核對到哪一版（比較新時不另外寫一句）', () {
      expect(parserLine(const AgentParser(version: 1, checked: '0.164.0', newer: false)), '对话解析 v1 · 已核对至 0.164.0');
      expect(parserLine(const AgentParser(version: 2, checked: '0.164.0', newer: true)), '对话解析 v2 · 已核对至 0.164.0');
    });
  });

  group('releaseDate', () {
    test('發布時間換成這台裝置所在時區的日期', () {
      // 本地 10 月 24 日凌晨 4 點，換成 UTC 可能還是 23 日：照本地寫 24 日。
      expect(releaseDate(DateTime(2026, 10, 24, 4, 0).toUtc().toIso8601String()), '2026-10-24');
      expect(releaseDate(DateTime(2026, 1, 2, 23, 59).toUtc().toIso8601String()), '2026-01-02');
    });

    test('更早的後端只給日期：照原樣；沒有、讀不懂的不寫', () {
      expect(releaseDate('2026-10-23'), '2026-10-23');
      expect(releaseDate(null), '');
      expect(releaseDate('上周'), '');
    });
  });

  group('讀後端給的資料', () {
    test('狀態：版本、對話解析、更新跑到哪裡', () {
      final status = AgentStatus.fromJson({
        'available': true,
        'updatable': true,
        'version': '2.1.321',
        'auth': {'ok': true, 'text': '已登录'},
        'parser': {'version': 5, 'checked': '2.1.310', 'newer': true},
        'update': {
          'running': false,
          'ok': true,
          'before': '2.1.321',
          'after': '2.1.323',
          'startedAt': 1,
          'finishedAt': 2,
        },
      });
      expect(status.updatable, isTrue);
      expect(status.version, '2.1.321');
      expect(status.parser!.newer, isTrue);
      expect(status.update!.ok, isTrue);
      expect(status.update!.finishedAt, 2);
      expect(AgentStatus.fromJson(const {}).update, isNull);
    });

    test('新版本：每一版的說明、沒列的、更早的還有幾版', () {
      final release = AgentRelease.fromJson({
        'supported': true,
        'current': '2.1.321',
        'latest': '2.1.323',
        'newer': true,
        'notes': [
          {
            'version': '2.1.323',
            'date': '2026-11-11T04:48:10Z',
            'items': ['一', '二', '三'],
            'hidden': 2,
          },
          {
            'version': '2.1.322',
            'items': ['四'],
          },
        ],
        'more': 3,
        'url': 'https://example.com/CHANGELOG.md',
        'checkedAt': 5,
      });
      expect(release.hasNewer, isTrue);
      expect(release.notes.length, 2);
      expect(release.itemCount, 4);
      expect(release.notes.first.hidden, 2);
      expect(release.notes.last.date, isNull);
      expect(release.more, 3);
      // 說是有新的、卻不知道是哪一版：不算有新版本。
      expect(AgentRelease.fromJson({'newer': true}).hasNewer, isFalse);
    });
  });

  group('版本那一格寫的字', () {
    const newer = AgentRelease(current: '1.0.0', latest: '1.1.0', newer: true);
    const same = AgentRelease(current: '1.1.0', latest: '1.1.0');

    test('版本後面：有新版本、正在查、已是最新、查不到', () {
      expect(versionState(release: newer, checking: true, error: null), VersionState.newer);
      expect(versionState(release: null, checking: true, error: null), VersionState.checking);
      expect(versionState(release: same, checking: true, error: null), VersionState.checking);
      expect(versionState(release: same, checking: false, error: null), VersionState.latest);
      expect(versionState(release: const AgentRelease(), checking: false, error: '连不上'), VersionState.failed);
      expect(versionState(release: null, checking: false, error: null), VersionState.none);
    });

    test('已是最新照頻道補上稳定版、预览版', () {
      expect(latestText('stable'), '已是最新的稳定版');
      expect(latestText('next'), '已是最新的预览版');
      expect(latestText('latest'), '已是最新');
      expect(latestText(null), '已是最新');
    });

    test('更新做完：版本變了寫前後，沒變寫已是最新', () {
      expect(
        updatedText(const UpdateJob(running: false, ok: true, before: '2.1.321', after: '2.1.323')),
        '已更新：2.1.321 → 2.1.323。运行中的会话需要重新连接才会使用新版本。',
      );
      expect(
        updatedText(const UpdateJob(running: false, ok: true, before: '2.1.323', after: '2.1.323')),
        '已是最新版本（2.1.323）。',
      );
      expect(updatedText(const UpdateJob(running: false, ok: true)), '已是最新版本。');
    });

    test('「更新说明」頁沒有內容時：查不到、讀不到說明、已是最新', () {
      expect(notesEmptyText(const AgentRelease(error: '连接超时')), '查不到最新版本：连接超时');
      expect(notesEmptyText(const AgentRelease(notesError: 'HTTP 403')), '读不到更新说明：HTTP 403');
      expect(notesEmptyText(same), '已是最新（1.1.0），没有要看的更新说明。');
      expect(notesEmptyText(null), '已是最新，没有要看的更新说明。');
    });

    test('查於幾點照這台裝置的時區，分鐘補零', () {
      expect(checkedTime(DateTime(2026, 11, 12, 9, 5).millisecondsSinceEpoch), '9:05');
      expect(checkedTime(DateTime(2026, 11, 12, 23, 40).millisecondsSinceEpoch), '23:40');
    });

    test('說明裡反引號包著的部分是程式碼', () {
      expect(withCode('修复 `--resume` 之后'), [
        (text: '修复 ', code: false),
        (text: '--resume', code: true),
        (text: ' 之后', code: false),
      ]);
      expect(withCode('没有代码'), [(text: '没有代码', code: false)]);
    });
  });
}
