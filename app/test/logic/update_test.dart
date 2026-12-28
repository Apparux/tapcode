// 搬自 web/src/updateNotice.test.ts：同一批案例、同樣的預期值（「這個分頁按的換版本」在 App 是「這台按的」：做完不重新
// 載入，照新的摘要寫）。網頁端的 parseUpdated、updatedText 是頁面重新載入用的，App 沒有，不搬。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/compat.dart' show CoreCompat;
import 'package:tap_code/logic/update.dart';
import 'package:tap_code/logic/update_all.dart';

const now = 1800000000000;
const latest = UpdateLatest(version: '0.2.1', channel: 'stable', size: 9437184, newer: true, restart: false);

UpdateSummary summary({
  bool available = true,
  String channel = 'stable',
  UpdateDevConfig? dev,
  bool? hasDevField,
  Map<String, ChannelSnapshot> channels = const {},
  UpdateLatest? latest = latest,
  UpdateDownload download = const UpdateDownload(),
  UpdateJob? job,
  bool migrate = false,
  UpdateAllSummary? all,
}) => (
  available: available,
  channel: channel,
  dev: dev,
  hasDevField: hasDevField ?? (dev != null),
  channels: channels,
  latest: latest,
  download: download,
  job: job,
  migrate: migrate,
  all: all,
);

/// 對照表攤平成 [組名, 名稱, 當前版本, 最新版本]，一樣的寫「-」。
List<List<String>> table(
  InstalledParts installed,
  UpdateLatest latest, [
  String Function(String)? nameOf,
  bool migrate = false,
]) => [
  for (final group in compareTable(installed, latest, nameOf, migrate))
    for (final row in group.rows) [group.name, row.name, row.current, row.latest ?? '-'],
];

UpdateLatest offer({
  String? web,
  String? server,
  bool? webChanged,
  bool? serverChanged,
  bool restart = false,
  List<ParserVersion>? parsers,
  String? app,
  bool? appChanged,
}) => UpdateLatest(
  version: '0.2.1',
  size: 9437184,
  newer: true,
  restart: restart,
  web: web,
  server: server,
  webChanged: webChanged,
  serverChanged: serverChanged,
  parsers: parsers,
  app: app,
  appChanged: appChanged,
);

void main() {
  group('noticeOf', () {
    test('頻道有比較新的版本：寫版本號與大小，按了下載', () {
      final state = noticeOf(summary(), now);
      expect(state, isA<NoticeAvailable>());
      expect((state as NoticeAvailable).version, '0.2.1');
      expect(state.size, 9437184);
    });

    test('不是部署腳本裝的、已經是最新、還沒檢查過：不寫', () {
      expect(noticeOf(null, now), isA<NoticeNone>());
      expect(noticeOf(summary(available: false), now), isA<NoticeNone>());
      expect(
        noticeOf(summary(latest: const UpdateLatest(version: '0.2.1', size: 1, newer: false, restart: false)), now),
        isA<NoticeNone>(),
      );
      expect(noticeOf(summary(latest: null), now), isA<NoticeNone>());
    });

    test('下載中寫幾成；下載好了寫可以重新啟動（後端有改）或刷新', () {
      final running = noticeOf(
        summary(
          download: const UpdateDownload(state: 'running', version: '0.2.1', received: 450, total: 1000),
        ),
        now,
      );
      expect((running as NoticeDownloading).percent, 45);
      expect(running.version, '0.2.1');
      final ready = noticeOf(
        summary(
          download: const UpdateDownload(state: 'ready', version: '0.2.1'),
        ),
        now,
      );
      expect((ready as NoticeReady).restart, isTrue);
    });

    test('正在換版本（或回到上一版）：寫進度，不管下載', () {
      const job = UpdateJob(kind: 'apply', running: true, startedAt: now - 5000);
      final state = noticeOf(
        summary(
          job: job,
          download: const UpdateDownload(state: 'ready', version: '0.2.1'),
        ),
        now,
      );
      expect((state as NoticeRunning).startedAt, now - 5000);
      expect(state.rollback, isFalse);
      final back = noticeOf(
        summary(
          job: const UpdateJob(kind: 'rollback', running: true, startedAt: now - 5000),
        ),
        now,
      );
      expect((back as NoticeRunning).rollback, isTrue);
    });

    test('上一次換版本沒成功（一天內）、這一版下載沒成功：寫沒成功；過了一天照常提示', () {
      const failed = UpdateJob(kind: 'apply', exit: 1, startedAt: now - 60000, finishedAt: now - 30000);
      const ready = UpdateDownload(state: 'ready', version: '0.2.1');
      expect((noticeOf(summary(job: failed, download: ready), now) as NoticeFailed).download, isFalse);
      const old = UpdateJob(kind: 'apply', exit: 1, startedAt: now - 60000, finishedAt: now - 25 * 60 * 60 * 1000);
      expect(noticeOf(summary(job: old, download: ready), now), isA<NoticeReady>());
      // 回到上一版沒成功不算（設定頁寫著）。
      const back = UpdateJob(kind: 'rollback', exit: 1, startedAt: now - 60000, finishedAt: now - 30000);
      expect(noticeOf(summary(job: back), now), isA<NoticeAvailable>());
      const download = UpdateDownload(state: 'failed', version: '0.2.1', error: '下载中断', at: now);
      expect((noticeOf(summary(download: download), now) as NoticeFailed).download, isTrue);
      // 失敗的是更早的一版：照常提示新的這一版。
      const earlier = UpdateDownload(state: 'failed', version: '0.2.0', error: '下载中断', at: now);
      expect(noticeOf(summary(download: earlier), now), isA<NoticeAvailable>());
    });
  });

  group('這台按的換版本', () {
    const Applying applying = (at: now - 3000, kind: 'apply', before: now - 86400000);
    const done = UpdateJob(kind: 'apply', exit: 0, startedAt: now - 2000, finishedAt: now - 1000);

    test('按了就一直寫「正在更新」：工作做完、下載好的還在、後端讀不到都一樣', () {
      const ready = UpdateDownload(state: 'ready', version: '0.2.1');
      final state = noticeOf(summary(download: ready), now, applying);
      expect((state as NoticeRunning).startedAt, now - 3000);
      expect(state.rollback, isFalse);
      expect(noticeOf(summary(job: done), now, applying), isA<NoticeRunning>());
      final back = noticeOf(null, now, (at: applying.at, kind: 'rollback', before: applying.before));
      expect((back as NoticeRunning).startedAt, now - 3000);
      expect(back.rollback, isTrue);
    });

    test('認得哪一次工作是這裡按的：開始時間跟按之前那一次不同的才是', () {
      expect(ownJob(applying, done), isTrue);
      expect(
        ownJob(applying, UpdateJob(kind: 'apply', exit: 0, startedAt: applying.before!, finishedAt: now - 1000)),
        isFalse,
      );
      expect(ownJob((at: applying.at, kind: 'apply', before: null), done), isTrue);
      expect(ownJob(applying, null), isFalse);
      expect(ownJob(null, done), isFalse);
    });

    test('摘要的讀法：讀不懂的欄位當成沒有', () {
      final read = updateSummaryOf({
        'available': true,
        'version': '0.2.0',
        'latest': {'version': '0.2.1', 'size': 9437184, 'newer': true, 'restart': false},
        'download': {'state': 'running', 'version': '0.2.1', 'received': 450, 'total': 1000},
        'job': null,
      });
      expect(read.available, isTrue);
      expect(read.latest?.version, '0.2.1');
      expect(read.latest?.restart, isFalse);
      expect(read.download.state, 'running');
      expect(read.job, isNull);
      expect(updateSummaryOf({'available': false}).available, isFalse);
      expect(updateSummaryOf({'available': false}).download.state, 'idle');
    });
  });

  group('寫法', () {
    test('百分比與大小', () {
      expect(percentOf(450, 1000), 45);
      expect(percentOf(1000, 1000), 100);
      expect(percentOf(5, 0), isNull);
      expect(formatSize(9437184), '9.0 MB');
      expect(formatSize(839680), '820 KB');
      expect(formatSize(12), '12 B');
    });

    test('更新說明一行一項，清單記號與標題記號去掉', () {
      expect(noteLines('## 改了什么\n\n- 提问的「其他」可以转繁体\n* 修复键盘\n说明一句'), [
        (item: false, text: '改了什么'),
        (item: true, text: '提问的「其他」可以转繁体'),
        (item: true, text: '修复键盘'),
        (item: false, text: '说明一句'),
      ]);
      expect(noteLines(null), isEmpty);
    });

    test('更新說明的縮排續行（英文）接進前一項；不是清單項目的後面、清單與標題記號開頭的不併', () {
      expect(
        noteLines(
          '## 改了什么\n  标题后的缩排\n- 共享文件夹可一键更新\n  Shared folders can update in one click\n'
          '\t- 缩排的清单仍是新的一项\n- 只有中文\n  ## 缩排的标题\n说明一句\n  说明后的缩排',
        ),
        [
          (item: false, text: '改了什么'),
          (item: false, text: '标题后的缩排'),
          (item: true, text: '共享文件夹可一键更新\nShared folders can update in one click'),
          (item: true, text: '缩排的清单仍是新的一项'),
          (item: true, text: '只有中文'),
          (item: false, text: '缩排的标题'),
          (item: false, text: '说明一句'),
          (item: false, text: '说明后的缩排'),
        ],
      );
    });

    test('含「### 下载哪个」与「### 更新记录 / Changelog」的完整 Release body 只解析更新记录段', () {
      const fullBody = '''
### 下载哪个

| 执行机器 | 下载文件 |
|---|---|
| Linux x64 | `tap-code-core-pre-0.0.5-linux-x64.tar.gz` |

### 更新记录 / Changelog

## pre-0.0.5 · 12月19日
- 共享文件夹可一键更新
  Shared folders can update in one click
- 修复终端重复显示
''';
      final sections = parseReleaseSections(fullBody);
      expect(sections.length, 1);
      expect(sections.single.version, 'pre-0.0.5');
      expect(sections.single.date, '12月19日');
      expect(sections.single.items, ['共享文件夹可一键更新\nShared folders can update in one click', '修复终端重复显示']);
      expect(noteLines(fullBody).any((e) => e.text.contains('下载哪个')), isFalse);
    });

    test('版本依執行核心、網頁客戶端與 CLI 解析分組；一樣的最新版本寫「-」', () {
      const parsers = [(id: 'a', version: 4), (id: 'b', version: 4)];
      const installed = InstalledParts(web: '421', server: '198', parsers: parsers);
      // 只換前端：後端、對話解析一樣。
      expect(
        table(installed, offer(web: '423', server: '198', webChanged: true, serverChanged: false, parsers: parsers)),
        [
          ['执行内核', '', 'v198', '-'],
          ['网页客户端', '', 'v421', 'v423'],
          ['Agent 对话解析', 'a', 'v4', '-'],
          ['Agent 对话解析', 'b', 'v4', '-'],
        ],
      );
      // 後端與一個 CLI 的對話解析換了；新加的 CLI 接在後面（正在用的沒有它：「无」），拿掉的寫「已移除」。
      expect(
        table(
          installed,
          offer(
            web: '421',
            server: '199',
            webChanged: false,
            serverChanged: true,
            restart: true,
            parsers: [(id: 'c', version: 1), (id: 'b', version: 5)],
          ),
        ),
        [
          ['执行内核', '', 'v198', 'v199'],
          ['网页客户端', '', 'v421', '-'],
          ['Agent 对话解析', 'a', 'v4', '已移除'],
          ['Agent 对话解析', 'b', 'v4', 'v5'],
          ['Agent 对话解析', 'c', '无', 'v1'],
        ],
      );
    });

    test('對照表：看不出版本、更早的後端與發佈、Mac APP', () {
      expect(partVersion('421'), 'v421');
      expect(partVersion('0.1.0-preview.486'), isNull);
      expect(partVersion(null), isNull);
      // 正在用的借用整份的版本號：寫未标版本号；新版本也看不出來時寫有改动。兩邊都沒記對話解析時不列那一組。
      expect(
        table(
          const InstalledParts(web: '0.1.0-preview.490', server: '0.1.0-preview.488'),
          offer(web: '0.2.1', server: '198', webChanged: true, serverChanged: false),
        ),
        [
          ['执行内核', '', '未标版本号', '-'],
          ['网页客户端', '', '未标版本号', '有改动'],
        ],
      );
      // 更早的後端沒寫有沒有改：前端照版本號，後端照要不要重啟；正在用的沒記對話解析時寫未标版本号。
      expect(
        table(
          const InstalledParts(web: '421', server: '198'),
          offer(web: '421', server: '199', restart: true, parsers: [(id: 'a', version: 5)]),
        ),
        [
          ['执行内核', '', 'v198', 'v199'],
          ['网页客户端', '', 'v421', '-'],
          ['Agent 对话解析', 'a', '未标版本号', 'v5'],
        ],
      );
      // 新版本沒記對話解析：後端有改寫未记录，後端沒改就是沒改（編譯在後端裡）。
      const parsers = [(id: 'a', version: 4)];
      expect(
        table(const InstalledParts(web: '421', server: '198', parsers: parsers), offer(server: '199', restart: true)),
        anyElement(equals(['Agent 对话解析', 'a', 'v4', '未记录'])),
      );
      expect(
        table(const InstalledParts(web: '421', server: '198', parsers: parsers), offer(server: '198', restart: false)),
        anyElement(equals(['Agent 对话解析', 'a', 'v4', '-'])),
      );
      // 服務由 Mac 应用代管：Application 多一列；CLI 的名稱照給的函式寫。
      expect(
        table(
          const InstalledParts(web: '421', server: '198', parsers: parsers, app: (version: '9')),
          offer(
            web: '421',
            server: '198',
            webChanged: false,
            serverChanged: false,
            parsers: parsers,
            app: '10',
            appChanged: true,
          ),
          (id) => id.toUpperCase(),
        ),
        [
          ['执行内核', '', 'v198', '-'],
          ['网页客户端', '', 'v421', '-'],
          ['旧版托管应用', '', 'v9', 'v10'],
          ['Agent 对话解析', 'A', 'v4', '-'],
        ],
      );
      // 還由旧版托管应用代管、更新前先遷移：App 移至废纸篓，最新版本寫「已移除」（後端給的 appChanged 是 false）。
      expect(
        table(
          const InstalledParts(web: '421', server: '198', app: (version: '9')),
          offer(web: '423', server: '198', webChanged: true, serverChanged: false),
          null,
          true,
        ),
        anyElement(equals(['旧版托管应用', '', 'v9', '已移除'])),
      );
    });

    test('要不要重啟的那一句寫出是哪幾部分有改', () {
      expect(applyText(restart: false), '仅更新网页客户端，不重启执行内核');
      expect(applyText(restart: true), '执行内核有改动，应用时将重启内核');
      expect(applyText(restart: true, serverChanged: false, appChanged: true), '旧版托管应用有改动，应用时将重启内核');
      expect(applyText(restart: true, serverChanged: true, appChanged: true), '执行内核与旧版托管应用有改动，应用时将重启内核');
      // 要先遷移：只換前端也寫遷移與重啟，不寫「不重启」。
      expect(applyText(restart: false, serverChanged: false, migrate: true), '需先迁移到系统服务，应用时将重启内核');
      expect(migrateNote, contains('旧版托管应用移至废纸篓，其访问凭据与应用数据一并清除'));
      expect(migrateNote, contains('执行内核会重启一次，受保管程序托管的会话不会中断'));
      expect(migrateImpact, '将先迁移到系统服务，旧版托管应用移至废纸篓，其访问凭据与应用数据一并清除。');
      expect(rollbackText(restart: false), '仅切换网页客户端版本，不重启执行内核');
      expect(rollbackText(), '执行内核不同，执行内核将重启，正在执行的 CLI 照常运行');
      expect(rollbackText(restart: true, serverChanged: false, appChanged: true), '旧版托管应用不同，执行内核将重启，正在执行的 CLI 照常运行');
    });

    test('版本的時間寫到分鐘，不是今年的加上年份', () {
      final at = DateTime(2026, 11, 7, 9, 5).millisecondsSinceEpoch;
      expect(versionTime(at, at), '11月7日 09:05');
      expect(versionTime(DateTime.fromMillisecondsSinceEpoch(at).toUtc().toIso8601String(), at), '11月7日 09:05');
      expect(versionTime(DateTime(2025, 12, 31, 23, 59).millisecondsSinceEpoch, at), '2025年12月31日 23:59');
      expect(versionTime(null, at), '');
      expect(versionTime('not a date', at), '');
    });

    test('收起那一排的更新鍵的名稱（網頁端 noticeLabel；只換网页客户端時 App 寫「可以应用」）', () {
      expect(noticeLabel(const NoticeAvailable('0.4.2', 9437184)), '内核部署包有新版本 0.4.2');
      expect(noticeLabel(const NoticeDownloading('0.4.2', 50)), '正在下载内核部署包 0.4.2 · 50%');
      expect(noticeLabel(const NoticeDownloading('0.4.2', null)), '正在下载内核部署包 0.4.2');
      expect(noticeLabel(const NoticeReady('0.4.2', true)), '内核部署包 0.4.2 已下载，重新启动以应用');
      expect(noticeLabel(const NoticeReady('0.4.2', false)), '内核部署包 0.4.2 已下载，可以应用');
      expect(noticeLabel(const NoticeRunning(1, false)), '正在更新内核部署包');
      expect(noticeLabel(const NoticeRunning(1, true)), '正在回到上一版');
      expect(noticeLabel(const NoticeFailed(true)), '新版本没有下载完成');
      expect(noticeLabel(const NoticeFailed(false)), '上一次更新没有成功');
      expect(noticeLabel(const NoticeNone()), '');
    });

    test('頻道的名稱與重新啟動前的那一句', () {
      expect(channelName('stable'), '正式版');
      expect(channelName('preview'), '预览版');
      expect(channelName('local'), '本机构建');
      expect(confirmText(0), '执行内核将重启，CLI 照常运行');
      expect(confirmText(2), '执行内核将重启，2 个会话会结束');
      expect(confirmText(0, migrate: true), '将先迁移到系统服务并移除旧版托管应用');
      expect(confirmText(2, migrate: true), '将先迁移到系统服务，2 个会话会结束');
    });

    test('摘要與整份狀態讀得出 migrate；更早的後端沒有這一項時是 false', () {
      expect(updateSummaryOf({'available': true, 'migrate': true}).migrate, isTrue);
      expect(updateSummaryOf({'available': true}).migrate, isFalse);
      expect(UpdateStatus.fromJson({'available': true, 'migrate': true}).migrate, isTrue);
      expect(UpdateStatus.fromJson({'available': true}).migrate, isFalse);
      // 更早的後端：服務由舊 App 代管時 installed 有 app，照它算要先遷移；新的後端寫了 false 就照它。
      final app = {'version': '30'};
      expect(
        UpdateStatus.fromJson({
          'available': true,
          'installed': {'app': app},
        }).migrate,
        isTrue,
      );
      expect(
        UpdateStatus.fromJson({
          'available': true,
          'migrate': false,
          'installed': {'app': app},
        }).migrate,
        isFalse,
      );
    });

    test('parseReleaseSections 按版本分段解析更新日志，兼容平铺格式', () {
      const raw = '''
## 0.1.0-preview.467 · 12月1日
- 重构设置页为五大类
- 修复终端重复行
## 0.1.0-preview.466 · 12月1日
- 优化测试入口
''';
      final sections = parseReleaseSections(raw);
      expect(sections, hasLength(2));
      expect(sections[0].version, '0.1.0-preview.467');
      expect(sections[0].date, '12月1日');
      expect(sections[0].items, ['重构设置页为五大类', '修复终端重复行']);
      expect(sections[1].version, '0.1.0-preview.466');
      expect(sections[1].items, ['优化测试入口']);

      final flat = parseReleaseSections('- 单项修复\n- 另一项修复', fallbackVersion: '0.2.0');
      expect(flat, hasLength(1));
      expect(flat[0].version, '0.2.0');
      expect(flat[0].items, ['单项修复', '另一项修复']);

      final parsed = UpdateLatest.fromJson({'version': '0.1.0-preview.467', 'notes': '', 'releaseNotes': raw});
      expect(parsed.releaseNotes, raw);
    });

    test('parseReleaseSections 把英文续行并进同一条，Windows 换行与段首的缩排行照常处理', () {
      const raw =
          '### 更新记录 / Changelog\r\n'
          '\r\n'
          '## app-pre-0.0.5 · 12月19日\r\n'
          '- 更新记录改为简体中文与英文对照\r\n'
          '  Release notes are now shown in Simplified Chinese and English\r\n'
          '- 只有中文的一条\r\n'
          '- Only English\r\n'
          '## app-pre-0.0.4 · 12月18日\r\n'
          '  段首的缩排行\r\n'
          '- 常规改进与修复。\r\n'
          '\tGeneral improvements and fixes.\r\n';
      final sections = parseReleaseSections(raw);
      expect(sections.map((section) => section.version), ['app-pre-0.0.5', 'app-pre-0.0.4']);
      expect(sections[0].date, '12月19日');
      expect(sections[0].items, [
        '更新记录改为简体中文与英文对照\nRelease notes are now shown in Simplified Chinese and English',
        '只有中文的一条',
        'Only English',
      ]);
      expect(sections[1].items, ['段首的缩排行', '常规改进与修复。\nGeneral improvements and fixes.']);
    });
  });

  test('上次检查写「几分钟前」，一周以上写日期', () {
    const minute = 60000;
    expect(checkedText(now - 20000, now), '刚刚检查');
    expect(checkedText(now - 2 * minute, now), '2分钟前检查');
    expect(checkedText(now - 3 * 60 * minute, now), '3小时前检查');
    expect(checkedText(now - 2 * 1440 * minute, now), '2天前检查');
    expect(checkedText(now - 10 * 1440 * minute, now), matches(RegExp(r'^\d+月\d+日检查$')));
  });

  // 原生用戶端的新版本（App 才有）：後端 latest.clients 的那一份比這個 App 的建置號新才提示。
  group('原生客户端的新版本', () {
    UpdateLatest offered(Object? clients) =>
        UpdateLatest.fromJson({'version': '0.2.1', 'newer': false, 'clients': clients});
    const url = 'https://github.com/example/tap-code/releases/download/preview/Tap-Code-ios-unsigned.ipa';
    const apk = 'https://github.com/example/tap-code/releases/download/preview/Tap-Code-android-arm64.apk';
    const winZip = 'https://github.com/example/tap-code/releases/download/preview/Tap-Code-windows-x64-unsigned.zip';
    final both = offered({
      'ios': {'build': 431, 'name': 'Tap-Code-ios-unsigned.ipa', 'size': 6000000, 'url': url, 'page': 'https://p'},
      'macos': {'build': 429, 'url': 'https://m'},
      'android': {
        'build': 433,
        'name': 'Tap-Code-android-arm64.apk',
        'size': 71000000,
        'url': apk,
        'page': 'https://p',
      },
      'windows': {
        'build': 434,
        'name': 'Tap-Code-windows-x64-unsigned.zip',
        'size': 28311552,
        'url': winZip,
        'page': 'https://p',
      },
    });

    test('读出各平台的构建号与下载网址；读不懂的那一项当成没有', () {
      final ios = both.clients['ios']!;
      expect(
        (ios.build, ios.url, ios.name, ios.size, ios.page),
        (431, url, 'Tap-Code-ios-unsigned.ipa', 6000000, 'https://p'),
      );
      expect(both.clients['macos']!.build, 429);
      final android = both.clients['android']!;
      expect(
        (android.build, android.url, android.name, android.size, android.page),
        (433, apk, 'Tap-Code-android-arm64.apk', 71000000, 'https://p'),
      );
      final windows = both.clients['windows']!;
      expect(
        (windows.build, windows.url, windows.name, windows.size, windows.page),
        (434, winZip, 'Tap-Code-windows-x64-unsigned.zip', 28311552, 'https://p'),
      );
      // 更早的後端沒有這一項；沒有建置號、沒有網址、建置號是 0 的不算。
      expect(UpdateLatest.fromJson({'version': '0.2.1'}).clients, isEmpty);
      expect(
        offered({
          'ios': {'url': url},
          'macos': {'build': 431},
          'android': {'build': 0, 'url': url},
          'other': 'x',
        }).clients,
        isEmpty,
      );
    });

    test('比这个 App 新才提示：网页版、自己构建的、一样新或更旧、附件未到都不提示', () {
      expect(newerClient(both, platform: 'ios', own: '430')?.build, 431);
      expect(newerClient(both, platform: 'macos', own: '428')?.build, 429);
      expect(newerClient(both, platform: 'android', own: '432')?.url, apk);
      expect(newerClient(both, platform: 'windows', own: '433')?.url, winZip);
      // Mac 睡著時 Release 上仍是上一次建的：不比這個 App 新。
      expect(newerClient(both, platform: 'ios', own: '431'), isNull);
      expect(newerClient(both, platform: 'macos', own: '431'), isNull);
      expect(newerClient(both, platform: 'android', own: '433'), isNull);
      expect(newerClient(both, platform: 'android', own: '500'), isNull);
      expect(newerClient(both, platform: 'windows', own: '434'), isNull);
      expect(newerClient(both, platform: 'windows', own: '500'), isNull);
      // 網頁版（部署後自己換新版）、看不出自己的建置號（自己建的是空的）。
      expect(newerClient(both, platform: null, own: '1'), isNull);
      expect(newerClient(both, platform: 'ios', own: ''), isNull);
      expect(newerClient(both, platform: 'ios', own: '0'), isNull);
      expect(newerClient(both, platform: 'android', own: ''), isNull);
      expect(newerClient(both, platform: 'windows', own: ''), isNull);
      // 後端還沒檢查過、沒有這一項、那個平台的附件還沒到。
      expect(newerClient(null, platform: 'ios', own: '1'), isNull);
      expect(newerClient(latest, platform: 'ios', own: '1'), isNull);
      expect(
        newerClient(
          offered({
            'macos': {'build': 500, 'url': 'https://m'},
          }),
          platform: 'ios',
          own: '1',
        ),
        isNull,
      );
      // 只有 iOS、macOS 版的 Release（Android 版的附件還沒到）：Android 不提示。
      expect(
        newerClient(
          offered({
            'ios': {'build': 500, 'url': url},
            'macos': {'build': 500, 'url': 'https://m'},
          }),
          platform: 'android',
          own: '1',
        ),
        isNull,
      );
    });

    test('写法：设置那一列与分类底下的摘要', () {
      final ios = both.clients['ios']!;
      expect(clientNewerText(ios), '客户端有新版本 v431');
      expect(clientNewerBrief(ios), '有新版本 v431');
      expect(clientNewerText(both.clients['android']!), '客户端有新版本 v433');
      expect(clientNewerText(both.clients['windows']!), '客户端有新版本 v434');

      // 新後端帶對外版本 version 時優先顯示帶種類的對外版本；正式版與預覽版各自帶種類。
      final pre = offered({
        'ios': {
          'build': 440,
          'version': 'pre-0.1.3',
          'name': 'Tap-Code-pre-0.1.3-ios-unsigned.ipa',
          'size': 6000000,
          'url': url,
        },
        'macos': {
          'build': 441,
          'version': '0.1',
          'name': 'Tap-Code-0.1-macos-unsigned.dmg',
          'size': 39000000,
          'url': 'https://m',
        },
      });
      expect(pre.clients['ios']!.version, 'pre-0.1.3');
      expect(clientNewerText(pre.clients['ios']!), '客户端有新版本 预览版 pre-0.1.3');
      expect(clientNewerBrief(pre.clients['ios']!), '有新版本 预览版 pre-0.1.3');
      expect(clientNewerText(pre.clients['macos']!), '客户端有新版本 正式版 0.1');
      expect(clientNewerBrief(pre.clients['macos']!), '有新版本 正式版 0.1');

      // 解析 sha256Url 與 sigUrl；未提供或空白字串時為 null。
      final signed = offered({
        'macos': {
          'build': 442,
          'version': 'pre-0.1.4',
          'name': 'Tap-Code-pre-0.1.4-macos-unsigned.dmg',
          'size': 39000000,
          'url': 'https://github.example/Tap-Code-pre-0.1.4-macos-unsigned.dmg',
          'sha256Url': 'https://github.example/Tap-Code-pre-0.1.4-macos-unsigned.dmg.sha256',
          'sigUrl': 'https://github.example/Tap-Code-pre-0.1.4-macos-unsigned.dmg.sig',
        },
        'ios': {
          'build': 442,
          'version': 'pre-0.1.4',
          'name': 'Tap-Code-pre-0.1.4-ios-unsigned.ipa',
          'size': 6000000,
          'url': url,
          'sha256Url': '  ',
        },
      });
      expect(signed.clients['macos']!.sha256Url, 'https://github.example/Tap-Code-pre-0.1.4-macos-unsigned.dmg.sha256');
      expect(signed.clients['macos']!.sigUrl, 'https://github.example/Tap-Code-pre-0.1.4-macos-unsigned.dmg.sig');
      expect(signed.clients['ios']!.sha256Url, isNull);
      expect(signed.clients['ios']!.sigUrl, isNull);
      expect(ios.sha256Url, isNull);
      expect(ios.sigUrl, isNull);
    });
  });

  group('新格式对外版本与双线更新摘要', () {
    // 網頁版要的執行內核比原生用戶端新時，發佈資訊把 minCoreVersion 寫成標籤的名稱、不寫 minCoreLevel
    // （scripts/release-number.sh 的 coreRequirement）：已經發出去的用戶端讀不出版本就不比，原生用戶端照樣能更新。
    test('minCoreVersion 写成标签名称时不与执行内核的版本比较', () {
      final release = ClientRelease.fromJson({
        'build': 1000,
        'url': 'https://example.com/dmg',
        'version': 'dev-0.0.27',
        'minCoreVersion': 'core-dev-0.0.22',
      }, platform: 'macos')!;
      const core = CoreCompat(known: true);
      expect(isClientCompatibleWithCore(release, coreCompat: core, coreVersion: 'dev-0.0.21'), isTrue);
      final numbered = ClientRelease.fromJson({
        'build': 1000,
        'url': 'https://example.com/dmg',
        'minCoreVersion': 'dev-0.0.22',
      }, platform: 'macos')!;
      expect(isClientCompatibleWithCore(numbered, coreCompat: core, coreVersion: 'dev-0.0.21'), isFalse);
    });

    test('新格式版本号前面加种类，旧格式与本机 0.1.0 原样保留', () {
      expect(isNewVersionFormat('pre-0.1.3'), isTrue);
      expect(isNewVersionFormat('pre-0.0.37-local.2'), isTrue);
      expect(isNewVersionFormat('0.1'), isTrue);
      expect(isNewVersionFormat('1.2-local.1'), isTrue);
      expect(isNewVersionFormat('0.0'), isFalse);
      expect(isNewVersionFormat('0.1.0'), isFalse);
      expect(isNewVersionFormat('0.1.0-preview.517'), isFalse);
      expect(isNewVersionFormat('421'), isFalse);
      expect(isNewVersionFormat(''), isFalse);

      expect(versionWithKind('pre-0.1.3'), '预览版 pre-0.1.3');
      expect(versionWithKind('0.1'), '正式版 0.1');
      expect(versionWithKind('0.1.0'), '0.1.0');
      expect(versionWithKind('0.1.0-preview.517'), '0.1.0-preview.517');
      expect(clientDisplayVersion('pre-0.1.3'), '预览版 pre-0.1.3');
      expect(clientDisplayVersion('0.1'), '正式版 0.1');
      expect(clientDisplayVersion('0.1.0'), '0.1.0');
      expect(clientDisplayVersion(''), '开发构建');
    });

    test('解析 latest.webClient、installed.webVersion 与 download.web', () {
      final status = UpdateStatus.fromJson({
        'available': true,
        'channel': 'preview',
        'installed': {'version': 'pre-0.0.37', 'web': 'pre-0.1.3', 'webVersion': 'pre-0.1.3'},
        'latest': {
          'version': 'pre-0.0.38',
          'channel': 'preview',
          'newer': true,
          'restart': true,
          'size': 1024,
          'webClient': {
            'version': 'pre-0.1.4',
            'minCore': 'pre-0.0.38',
            'page': 'https://example.com/app-pre-0.1.4',
            'newer': true,
            'blocked': false,
          },
        },
        'download': {'state': 'ready', 'version': 'pre-0.0.38', 'restart': true, 'web': 'pre-0.1.4'},
      });
      expect(status.installed.hasWebVersionField, isTrue);
      expect(status.installed.webVersion, 'pre-0.1.3');
      expect(status.latest!.coreNewer, isTrue);
      expect(status.latest!.webNewer, isTrue);
      expect(status.latest!.webBlocked, isFalse);
      expect(status.latest!.hasDownloadableUpdate, isTrue);
      expect(status.latest!.webClient!.minCore, 'pre-0.0.38');
      expect(status.download.web, 'pre-0.1.4');

      // 舊後端沒有 webVersion 鍵與 webClient。
      final legacy = UpdateStatus.fromJson({
        'available': true,
        'installed': {'version': '0.3.0-preview.12', 'web': '421', 'server': '198'},
      });
      expect(legacy.installed.hasWebVersionField, isFalse);
      expect(legacy.installed.webVersion, isNull);
    });

    test('noticeOf 与 noticeLabel：只有网页版可更新与被 minCore 挡住', () {
      final webOnly = UpdateLatest.fromJson({
        'version': 'pre-0.0.37',
        'newer': false,
        'restart': false,
        'webClient': {'version': 'pre-0.1.4', 'minCore': 'pre-0.0.37', 'newer': true, 'blocked': false},
      });
      final avail = noticeOf(summary(latest: webOnly), now);
      expect(avail, isA<NoticeAvailable>());
      expect((avail as NoticeAvailable).version, 'pre-0.1.4');
      expect(avail.webOnly, isTrue);
      expect(noticeLabel(avail), '网页客户端有新版本 预览版 pre-0.1.4');

      // 被 minCore 擋住時不顯示可下載提示。
      final blocked = UpdateLatest.fromJson({
        'version': 'pre-0.0.37',
        'newer': false,
        'restart': false,
        'webClient': {'version': 'pre-0.1.5', 'minCore': 'pre-0.0.40', 'newer': true, 'blocked': true},
      });
      expect(blocked.webBlocked, isTrue);
      expect(blocked.hasDownloadableUpdate, isFalse);
      expect(blocked.hasAnyUpdateNotice, isTrue);
      expect(noticeOf(summary(latest: blocked), now), isA<NoticeNone>());
    });

    test('开发版频道解析、dev-* 版本命名与独立中英文更新日志切分', () {
      expect(channelName('stable'), '正式版');
      expect(channelName('preview'), '预览版');
      expect(channelName('dev'), '开发版');
      expect(channelName('local'), '本机构建');

      expect(isNewVersionFormat('dev-0.0.7'), isTrue);
      expect(versionKindOf('dev-0.0.7'), '开发版');
      expect(versionWithKind('dev-0.0.7'), '开发版 0.0.7');
      expect(versionWithKind('pre-0.0.6', channel: 'dev'), '开发版 0.0.6');

      final status = UpdateStatus.fromJson({
        'available': true,
        'channel': 'dev',
        'dev': {'enabled': true, 'repo': 'example/tap-code', 'hasToken': true},
        'latest': {'version': 'dev-0.0.7', 'channel': 'dev', 'newer': true, 'channelSwitch': true, 'restart': true},
      });
      expect(status.channel, 'dev');
      expect(status.dev?.enabled, isTrue);
      expect(status.dev?.isUnlocked, isTrue);
      expect(status.dev?.repo, 'example/tap-code');
      expect(status.dev?.hasToken, isTrue);
      expect(status.latest?.channelSwitch, isTrue);

      const separatedBody = '''
### 下载哪个

| 平台 | 文件 |
| --- | --- |

### Changelog

## dev-0.0.7 · Dec 19

- Decouple development environment from update channels.

### 更新日志

## dev-0.0.7 · 12月19日

- 将开发环境开关与更新频道分离。
''';
      final zh = parseReleaseSections(separatedBody, lang: 'zh');
      final en = parseReleaseSections(separatedBody, lang: 'en');
      expect(zh.single.date, '12月19日');
      expect(zh.single.items, ['将开发环境开关与更新频道分离。']);
      expect(en.single.date, 'Dec 19');
      expect(en.single.items, ['Decouple development environment from update channels.']);

      final legacy = UpdateStatus.fromJson({'available': true, 'channel': 'preview'});
      expect(legacy.dev, isNull);
    });
  });
}
