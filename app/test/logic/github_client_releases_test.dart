// 原生客户端直连 GitHub Releases 解析器、30 分钟缓存、跨频道降版切换、302 预签名换址与本机钥匙串开发环境存储测试。
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:tap_code/api/api.dart' show ApiError;
import 'package:tap_code/logic/compat.dart'
    show
        ClientBlockKind,
        ClientOfferKind,
        CoreCompat,
        ServerCompatSummary,
        canonicalPublicReleaseRepo,
        debugOwnClientRepo,
        legacyPublicReleaseRepo,
        publicReleaseRepo;
import 'package:tap_code/logic/github_client_releases.dart';
import 'package:tap_code/logic/update.dart' show ClientRelease;
import 'package:tap_code/platform/socket.dart' show LocalFile;
import 'package:tap_code/state/direct_client_updater.dart';
import 'package:tap_code/state/notice_feeds.dart' show debugClientBuild, debugClientVersion;
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';

class _MemLocalFile implements LocalFile {
  _MemLocalFile([this._text]);

  String? _text;

  @override
  String? read() => _text;

  @override
  void write(String text) {
    _text = text;
  }
}

class _FakeSecureStorage extends FlutterSecureStorage {
  _FakeSecureStorage({this.failEntitlement = false}) : super();

  bool failEntitlement;
  final Map<String, String> values = {};

  Never _throwMissingEntitlement() => throw PlatformException(
    code: 'Unexpected security result code',
    message: 'Code: -34018, Message: A required entitlement isn\'t present.',
    details: -34018,
  );

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (failEntitlement) _throwMissingEntitlement();
    return values[key];
  }

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (failEntitlement) _throwMissingEntitlement();
    if (value == null) {
      values.remove(key);
    } else {
      values[key] = value;
    }
  }

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (failEntitlement) _throwMissingEntitlement();
    values.remove(key);
  }
}

class _MockHttpClient extends http.BaseClient {
  _MockHttpClient(this._handler);

  final Future<http.StreamedResponse> Function(http.BaseRequest request) _handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) => _handler(request);
}

Map<String, Object?> _asset({
  required int id,
  required String name,
  String? label,
  int size = 10485760,
  String repo = 'tapaixx/Tap-Code',
  String tag = 'app-0.2',
}) => {
  'id': id,
  'name': name,
  'size': size,
  'label': label,
  'url': 'https://api.github.com/repos/$repo/releases/assets/$id',
  'browser_download_url': 'https://github.com/$repo/releases/download/$tag/$name',
};

Map<String, Object?> _appRelease({
  required String ver,
  required int build,
  String repo = 'tapaixx/Tap-Code',
  bool draft = false,
  bool withSha = true,
  bool withSig = true,
  bool withMeta = true,
  bool withWindowsSetup = true,
  String body = '',
  String publishedAt = '2026-12-20T10:00:00Z',
}) {
  final tag = 'app-$ver';
  final baseId = build * 10;
  return {
    'tag_name': tag,
    'draft': draft,
    'prerelease': ver.startsWith('pre-') || ver.startsWith('dev-'),
    'published_at': publishedAt,
    'html_url': 'https://github.com/$repo/releases/tag/$tag',
    'body': body,
    'assets': [
      _asset(
        id: baseId + 1,
        name: 'Tap-Code-$ver-macos-unsigned.dmg',
        label: 'Tap-Code-$ver-macos-unsigned.dmg (build $build)',
        repo: repo,
        tag: tag,
      ),
      if (withSha) _asset(id: baseId + 2, name: 'Tap-Code-$ver-macos-unsigned.dmg.sha256', repo: repo, tag: tag),
      if (withSig) _asset(id: baseId + 3, name: 'Tap-Code-$ver-macos-unsigned.dmg.sig', repo: repo, tag: tag),
      _asset(
        id: baseId + 4,
        name: 'Tap-Code-$ver-ios-unsigned.ipa',
        label: 'Tap-Code-$ver-ios-unsigned.ipa (build $build)',
        repo: repo,
        tag: tag,
      ),
      if (withSha) _asset(id: baseId + 5, name: 'Tap-Code-$ver-ios-unsigned.ipa.sha256', repo: repo, tag: tag),
      _asset(
        id: baseId + 6,
        name: 'Tap-Code-$ver-android-arm64.apk',
        label: 'Tap-Code-$ver-android-arm64.apk (build $build)',
        repo: repo,
        tag: tag,
      ),
      if (withSha) _asset(id: baseId + 7, name: 'Tap-Code-$ver-android-arm64.apk.sha256', repo: repo, tag: tag),
      _asset(
        id: baseId + 8,
        name: 'Tap-Code-$ver-windows-x64-unsigned.zip',
        label: 'Tap-Code-$ver-windows-x64-unsigned.zip (build $build)',
        repo: repo,
        tag: tag,
      ),
      if (withSha) _asset(id: baseId + 9, name: 'Tap-Code-$ver-windows-x64-unsigned.zip.sha256', repo: repo, tag: tag),
      if (withWindowsSetup) ...[
        _asset(
          id: baseId + 10,
          name: 'Tap-Code-$ver-windows-x64-setup.exe',
          label: 'Tap-Code-$ver-windows-x64-setup.exe (build $build)',
          repo: repo,
          tag: tag,
        ),
        if (withSha) _asset(id: baseId + 11, name: 'Tap-Code-$ver-windows-x64-setup.exe.sha256', repo: repo, tag: tag),
        if (withSig) _asset(id: baseId + 12, name: 'Tap-Code-$ver-windows-x64-setup.exe.sig', repo: repo, tag: tag),
      ],
      if (withMeta) _asset(id: baseId + 13, name: 'Tap-Code-$ver-release.json', size: 512, repo: repo, tag: tag),
    ],
  };
}

/// 不含安裝包的 Release（`core-*` 與其他頻道的預覽版），用來把正式版擠到後面的頁。
Map<String, Object?> _filler(int i) => {
  'id': 900000 + i,
  'tag_name': i.isEven ? 'core-pre-0.9.${i + 1}' : 'app-pre-0.9.${i + 1}',
  'draft': false,
  'prerelease': true,
  'assets': const [],
};

http.StreamedResponse _json(http.BaseRequest request, Object? body, {int status = 200, Map<String, String>? headers}) =>
    http.StreamedResponse(
      Stream.value(utf8.encode(jsonEncode(body))),
      status,
      request: request,
      headers: {'content-type': 'application/json', ...?headers},
    );

/// 模擬 GitHub：`api.github.com` 照 `page` 回 [pages] 裡的那一頁，`github.com` 的 `-release.json` 回相容等級。
_MockHttpClient _githubPages(
  List<List<Object?>> pages, {
  required List<Uri> requests,
  Map<String, Map<String, Object?>> meta = const {},
}) => _MockHttpClient((request) async {
  requests.add(request.url);
  if (request.url.host == 'api.github.com') {
    final page = int.parse(request.url.queryParameters['page'] ?? '1');
    return _json(request, page <= pages.length ? pages[page - 1] : const []);
  }
  final name = request.url.pathSegments.last;
  final version = name.replaceFirst('Tap-Code-', '').replaceFirst('-release.json', '');
  return _json(request, meta[version] ?? {'version': version});
});

void main() {
  tearDown(() {
    DirectClientUpdater.debugReset();
    debugDefaultTargetPlatformOverride = null;
    debugClientBuild = null;
    debugClientVersion = null;
  });

  group('normalizeGitHubRepo & validateGitHubToken', () {
    test('normalizes owner/repo and GitHub URLs while rejecting malformed inputs', () {
      expect(normalizeGitHubRepo('example/tap-code'), 'example/tap-code');
      expect(normalizeGitHubRepo('  https://github.com/example/tap-code/  '), 'example/tap-code');
      expect(normalizeGitHubRepo('https://github.com/example/tap-code.git'), 'example/tap-code');
      expect(normalizeGitHubRepo('github.com/org_1/repo.name-2'), 'org_1/repo.name-2');

      for (final invalid in ['', 'only-owner', 'a/b/c', '../secret', 'owner/..', 'owner/repo with space']) {
        expect(() => normalizeGitHubRepo(invalid), throwsFormatException, reason: invalid);
      }
    });

    test('validates GitHub access token without whitespace or control characters', () {
      expect(validateGitHubToken('  ghp_AbCdEf123456  '), 'ghp_AbCdEf123456');
      expect(validateGitHubToken('github_pat_11AABB_ccdd'), 'github_pat_11AABB_ccdd');

      for (final bad in ['ghp_abc\ndef', 'ghp_abc\rdef', 'ghp_abc def', 'ghp_abc\tdef']) {
        expect(() => validateGitHubToken(bad), throwsFormatException);
      }
    });
  });

  group('NumberedClientVersion & parseGitHubClientReleases', () {
    test('orders stable, preview, and dev versions consistently and rejects invalid tags', () {
      final versions = [
        '0.2',
        'pre-0.0.1',
        '0.1',
        'dev-0.1.2',
        'pre-0.1.1',
        'pre-0.0.9',
      ].map((v) => NumberedClientVersion.tryParse(v)!).toList()..sort();

      expect(versions.map((v) => '$v').toList(), ['pre-0.0.1', 'pre-0.0.9', '0.1', 'pre-0.1.1', 'dev-0.1.2', '0.2']);
      expect(NumberedClientVersion.tryParse('pre-0.1.3-local.2')?.isLocal, isTrue);
      expect(NumberedClientVersion.tryParse('0.0'), isNull);
      expect(NumberedClientVersion.tryParse('01.2'), isNull);
      expect(NumberedClientVersion.tryParse('pre-0.1.0'), isNull);
      expect(parseAssetBuildNumber('Tap-Code-0.2-macos-unsigned.dmg (build 512)'), 512);
      expect(parseAssetBuildNumber('Tap-Code-0.2-macos-unsigned.dmg'), isNull);
    });

    test('filters channels, requires .sha256 + build label, collects older fallbacks, and splits bilingual notes', () {
      final releases = [
        // 草稿与本机构建一律跳过
        _appRelease(ver: 'pre-0.3.1', build: 900, draft: true),
        {..._appRelease(ver: 'pre-0.2.9', build: 890), 'tag_name': 'app-pre-0.2.9-local.1'},
        // 缺少 .sha256 的版本不得入选安装包，避免无校验下载
        _appRelease(ver: 'pre-0.2.5', build: 550, withSha: false),
        // 预览版与开发版
        _appRelease(
          ver: 'dev-0.2.2',
          build: 520,
          body: '''
### 更新日志
- 客户端支持直连 GitHub 更新

### Changelog
- Direct GitHub client updates
''',
        ),
        _appRelease(
          ver: 'pre-0.2.1',
          build: 510,
          body: '''
### 更新记录
- 修复桌面端窗口焦点
  Fix desktop window focus
''',
        ),
        // 正式版（共 7 个旧版用于验证最多保留 5 个较旧候选）
        for (final (idx, ver) in [
          (500, '0.2'),
          (480, '0.1'),
          (470, 'pre-0.0.6'),
          (460, 'pre-0.0.5'),
          (450, 'pre-0.0.4'),
          (440, 'pre-0.0.3'),
          (430, 'pre-0.0.2'),
          (420, 'pre-0.0.1'),
        ])
          _appRelease(ver: ver, build: idx, body: '### 更新日志\n- 版本 $ver 更新说明\n\n### Changelog\n- Release $ver notes'),
      ];

      // 1. stable 频道只选正式版 `app-aa.bb`（跳过 pre-* / dev-*）
      final stable = parseGitHubClientReleases(releases, channel: 'stable', installedVersion: '0.1');
      expect(stable.topVersion, '0.2');
      expect(stable.latestByPlatform['macos']?.release.version, '0.2');
      expect(stable.latestByPlatform['macos']?.release.build, 500);
      expect(stable.latestByPlatform['macos']?.release.channel, 'stable');
      expect(stable.latestByPlatform['windowsSetup']?.release.name, 'Tap-Code-0.2-windows-x64-setup.exe');
      expect(stable.olderByPlatform['macos']?.map((c) => c.release.version).toList(), ['0.1']);
      expect(stable.releaseNotesZh, contains('## 0.2'));
      expect(stable.releaseNotesZh, isNot(contains('dev-0.2.2')));
      expect(stable.releaseNotesEn, contains('Release 0.2 notes'));

      // 2. preview 频道纳入所有非草稿编号版（跳过缺 .sha256 的 pre-0.2.5），保留最多 5 个较旧候选
      final preview = parseGitHubClientReleases(releases, channel: 'preview', installedVersion: '0.2');
      expect(preview.topVersion, 'dev-0.2.2');
      expect(preview.latestByPlatform['macos']?.release.build, 520);
      expect(preview.latestByPlatform['macos']?.metaAsset?.name, 'Tap-Code-dev-0.2.2-release.json');
      expect(preview.olderByPlatform['macos'], hasLength(maxOlderClientCandidates));
      expect(preview.olderByPlatform['macos']!.map((c) => c.release.version).toList(), [
        'pre-0.2.1',
        '0.2',
        '0.1',
        'pre-0.0.6',
        'pre-0.0.5',
      ]);
      expect(preview.notesZh, contains('客户端支持直连 GitHub 更新'));
      expect(preview.notesZh, contains('修复桌面端窗口焦点'));
      expect(preview.notesEn, contains('Direct GitHub client updates'));
      expect(preview.notesEn, contains('Fix desktop window focus'));
    });
  });

  group('Client-local encrypted dev token storage (Prefs + KeychainStore)', () {
    test('KeychainStore persists token in Keychain, supports macOS -34018 fallback/migration, and wipes on iOS fresh install', () async {
      final files = <String, _MemLocalFile>{};
      Future<LocalFile> openFile(String name) async => files.putIfAbsent(name, _MemLocalFile.new);

      // 模拟已安装状态
      (await openFile('tap-code.installed')).write('');
      final secure = _FakeSecureStorage();
      final store = KeychainStore(storage: secure, open: openFile);

      await store.saveClientDevToken('  ghp_secret_client_token  ');
      expect(secure.values['tap-code.client-dev-token'], 'ghp_secret_client_token');
      expect(files['client-dev-token']?.read(), isNull);
      expect(await store.loadClientDevToken(), 'ghp_secret_client_token');

      // 模拟 macOS 临时签名缺少钥匙串权限（-34018）：自动回退至应用私有目录文件，恢复权限后自动迁回钥匙串并清空文件
      final fallbackSecure = _FakeSecureStorage(failEntitlement: true);
      final fallbackStore = KeychainStore(storage: fallbackSecure, open: openFile);
      await fallbackStore.saveClientDevToken('ghp_fallback_token');
      expect(fallbackStore.inFile, isTrue);
      expect(files['client-dev-token']?.read(), 'ghp_fallback_token');

      fallbackSecure.failEntitlement = false;
      final migratedStore = KeychainStore(storage: fallbackSecure, open: openFile);
      expect(await migratedStore.loadClientDevToken(), 'ghp_fallback_token');
      expect(fallbackSecure.values['tap-code.client-dev-token'], 'ghp_fallback_token');
      expect(files['client-dev-token']?.read(), '');

      // 模拟 iOS 卸载重装（tap-code.installed 标记不存在）：首次读取自动清除钥匙串残留的客户端开发令牌
      files.remove('tap-code.installed');
      final freshInstallStore = KeychainStore(storage: fallbackSecure, open: openFile);
      expect(await freshInstallStore.loadClientDevToken(), isNull);
      expect(fallbackSecure.values.containsKey('tap-code.client-dev-token'), isFalse);
    });

    test(
      'DirectClientUpdater saves repo in Prefs and token only in ServerStore, never leaking token into Prefs JSON',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        debugClientBuild = '400';
        debugClientVersion = '0.1';

        final prefsFile = _MemLocalFile('{}');
        // 验证 Prefs 持久化内容绝不含明文 token
        final prefs = Prefs.memory();
        final store = MemoryStore();
        DirectClientUpdater.debugSetFetcher(({required channel, required repo, token}) async {
          return (releases: const <dynamic>[], metaByVersion: const <String, Map<String, dynamic>>{});
        });

        DirectClientUpdater.instance.attach(prefs: prefs, store: store);
        await DirectClientUpdater.instance.saveDevConfig(
          enabled: true,
          repo: 'https://github.com/example/tap-code.git',
          newToken: 'ghp_super_secret_999',
        );
        prefsFile.write(
          jsonEncode({
            'clientUpdateChannel': prefs.clientUpdateChannel,
            'clientDevEnabled': prefs.clientDevEnabled,
            'clientDevRepo': prefs.clientDevRepo,
          }),
        );

        expect(prefs.clientDevEnabled, isTrue);
        expect(prefs.clientDevRepo, 'example/tap-code');
        expect(prefs.clientUpdateChannel, 'dev');
        expect(await store.loadClientDevToken(), 'ghp_super_secret_999');
        expect(prefsFile.read(), isNot(contains('ghp_super_secret_999')));
        expect(DirectClientUpdater.instance.hasDevToken, isTrue);

        await DirectClientUpdater.instance.saveDevConfig(
          enabled: true,
          repo: 'example/tap-code',
          clearToken: true,
          switchToDevOnSave: false,
        );
        expect(await store.loadClientDevToken(), isNull);
        expect(DirectClientUpdater.instance.hasDevToken, isFalse);
      },
    );
  });

  group('DirectClientUpdater TTL cache, cross-channel switch, and 302 pre-signed asset resolution', () {
    test(
      'caches background checks for 30 minutes per channel and bypasses TTL on manual check or channel switch',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        debugClientBuild = '520';
        debugClientVersion = 'dev-0.2.2';

        final prefs = Prefs.memory({
          'clientDevEnabled': true,
          'clientDevRepo': 'example/tap-code',
          'clientUpdateChannel': 'dev',
        });
        final store = MemoryStore(null, null, 'ghp_dev_token');
        final calls = <({String channel, String repo, String? token})>[];

        DirectClientUpdater.debugSetFetcher(({required channel, required repo, token}) async {
          calls.add((channel: channel, repo: repo, token: token));
          if (channel == 'dev') {
            return (
              releases: [_appRelease(ver: 'dev-0.2.2', build: 520, repo: 'example/tap-code')],
              metaByVersion: {
                'dev-0.2.2': {'version': 'dev-0.2.2', 'clientApiLevel': 2, 'minCoreLevel': 2, 'minCoreVersion': '0.2'},
              },
            );
          }
          return (
            releases: [
              _appRelease(ver: '0.2', build: 440),
              _appRelease(ver: '0.1', build: 410),
            ],
            metaByVersion: {
              '0.2': {'version': '0.2', 'clientApiLevel': 2, 'minCoreLevel': 2, 'minCoreVersion': '0.2'},
              '0.1': {'version': '0.1', 'clientApiLevel': 1, 'minCoreLevel': 1, 'minCoreVersion': '0.1'},
            },
          );
        });

        var nowMs = DateTime.utc(2026, 12, 21, 12).millisecondsSinceEpoch;
        await withClock(Clock(() => DateTime.fromMillisecondsSinceEpoch(nowMs, isUtc: true)), () async {
          DirectClientUpdater.instance.attach(prefs: prefs, store: store);

          // 1. 首次自动背景检查：查询私有仓并携带 dev token
          await DirectClientUpdater.instance.checkIfStale();
          expect(calls, [(channel: 'dev', repo: 'example/tap-code', token: 'ghp_dev_token')]);

          // 2. 10 分钟后再次自动背景检查：命中 30 分钟缓存，不重复请求 GitHub
          nowMs += const Duration(minutes: 10).inMilliseconds;
          await DirectClientUpdater.instance.checkIfStale();
          expect(calls, hasLength(1));

          // 3. 手动点击「检查客户端更新」（force: true）：立即越过 TTL 重新请求
          await DirectClientUpdater.instance.checkChannel('dev', force: true);
          expect(calls, hasLength(2));

          // 4. 31 分钟后自动检查：TTL 过期重新查询
          nowMs += const Duration(minutes: 31).inMilliseconds;
          await DirectClientUpdater.instance.checkIfStale();
          expect(calls, hasLength(3));

          // 5. 从开发版（build 520）切换至正式版（build 440）：匿名查询公开仓（绝不携带私有仓 token），并允许降版跨频道切换！
          await DirectClientUpdater.instance.selectChannel('stable');
          expect(calls.last, (channel: 'stable', repo: 'tapaixx/Tap-Code', token: null));

          final switchOffer = DirectClientUpdater.instance.offerFor(targetChannel: 'stable');
          expect(switchOffer, isNotNull);
          expect(switchOffer!.kind, ClientOfferKind.channelSwitch);
          expect(switchOffer.release.version, '0.2');
          expect(switchOffer.release.build, 440);

          // 6. 当所连执行内核等级偏旧（coreApiLevel: 1）时，自动提示兼容回退候选 0.1（minCoreLevel: 1），且不锁死频道切换
          final compatOffer = DirectClientUpdater.instance.offerFor(
            targetChannel: 'stable',
            knownServers: const [
              ServerCompatSummary(
                id: 's1',
                name: '旧内核机',
                version: '0.1',
                compat: CoreCompat(coreApiLevel: 1, minClientLevel: 1),
                isCurrent: true,
              ),
            ],
          );
          expect(compatOffer!.blockedByCurrentCore, isTrue);
          expect(compatOffer.fallback?.version, '0.1');
          expect(compatOffer.fallback?.build, 410);
        });
      },
    );

    test(
      'resolveDownload exchanges private GitHub asset apiUrl for 302 HTTPS pre-signed URLs without leaking token',
      () async {
        final prefs = Prefs.memory({
          'clientDevEnabled': true,
          'clientDevRepo': 'example/tap-code',
          'clientUpdateChannel': 'dev',
        });
        final store = MemoryStore(null, null, 'ghp_only_for_github_api');
        DirectClientUpdater.instance.attach(prefs: prefs, store: store);

        final recordedRequests = <http.BaseRequest>[];
        var insecureRedirect = false;
        DirectClientUpdater.debugSetHttpClientFactory(
          () => _MockHttpClient((request) async {
            recordedRequests.add(request);
            // 断言所有携带 Authorization 的请求只发往 api.github.com 且关闭自动跟随重定向
            expect(request.url.host, 'api.github.com');
            expect(request.followRedirects, isFalse);
            expect(request.headers['Accept'], 'application/octet-stream');
            expect(request.headers['Authorization'], 'Bearer ghp_only_for_github_api');

            final scheme = insecureRedirect ? 'http' : 'https';
            final id = request.url.pathSegments.last;
            return http.StreamedResponse(
              const Stream.empty(),
              302,
              request: request,
              headers: {
                'location':
                    '$scheme://objects.githubusercontent.com/github-production-release-asset/$id?X-Amz-Signature=ok',
              },
            );
          }),
        );

        const devRelease = ClientRelease(
          platform: 'windowsSetup',
          build: 610,
          version: 'dev-0.3.1',
          channel: 'dev',
          name: 'Tap-Code-dev-0.3.1-windows-x64-setup.exe',
          size: 31457280,
          url: 'https://github.com/example/tap-code/releases/download/app-dev-0.3.1/Tap-Code-dev-0.3.1-windows-x64-setup.exe',
          apiUrl: 'https://api.github.com/repos/example/tap-code/releases/assets/9001',
          sha256Url: 'https://github.com/example/tap-code/releases/download/app-dev-0.3.1/Tap-Code-dev-0.3.1-windows-x64-setup.exe.sha256',
          sha256ApiUrl: 'https://api.github.com/repos/example/tap-code/releases/assets/9002',
          sigUrl: 'https://github.com/example/tap-code/releases/download/app-dev-0.3.1/Tap-Code-dev-0.3.1-windows-x64-setup.exe.sig',
          sigApiUrl: 'https://api.github.com/repos/example/tap-code/releases/assets/9003',
        );

        // 1. 公开频道直接返回原始下载网址，不发起 302 API 请求
        final publicUrls = await DirectClientUpdater.instance.resolveDownload(devRelease, channel: 'stable');
        expect(publicUrls.url, devRelease.url);
        expect(recordedRequests, isEmpty);

        // 2. dev 私有频道换取 3 个 302 预签名网址（安装包 + .sha256 + .sig），且绝不访问 objects.githubusercontent.com
        final signed = await DirectClientUpdater.instance.resolveDownload(devRelease, channel: 'dev');
        expect(recordedRequests, hasLength(3));
        expect(
          signed.url,
          'https://objects.githubusercontent.com/github-production-release-asset/9001?X-Amz-Signature=ok',
        );
        expect(
          signed.sha256Url,
          'https://objects.githubusercontent.com/github-production-release-asset/9002?X-Amz-Signature=ok',
        );
        expect(
          signed.sigUrl,
          'https://objects.githubusercontent.com/github-production-release-asset/9003?X-Amz-Signature=ok',
        );

        // 3. 若重定向地址被降级为非 HTTPS，立即拒绝
        insecureRedirect = true;
        await expectLater(
          DirectClientUpdater.instance.resolveDownload(devRelease, channel: 'dev'),
          throwsA(isA<ApiError>()),
        );
      },
    );
  });

  group('DirectClientUpdater 分页读取 Release 清单', () {
    setUp(() {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      debugClientBuild = '400';
      debugClientVersion = '0.1';
    });

    test('正式版被预览版挤到第二页时继续读下一页，最后一页未满即停止', () async {
      final requests = <Uri>[];
      DirectClientUpdater.debugSetHttpClientFactory(
        () => _githubPages([
          [for (var i = 0; i < DirectClientUpdater.releasesPerPage; i++) _filler(i)],
          [_appRelease(ver: '0.2', build: 450), _appRelease(ver: '0.1', build: 400)],
        ], requests: requests),
      );
      DirectClientUpdater.instance.attach(prefs: Prefs.memory(), store: MemoryStore());

      final snap = await DirectClientUpdater.instance.checkChannel('stable');
      final pages = requests.where((u) => u.host == 'api.github.com').toList();
      expect(pages.map((u) => u.query), ['per_page=100&page=1', 'per_page=100&page=2']);
      expect(snap.error, isNull);
      expect(snap.clients['macos']?.version, '0.2');
      expect(DirectClientUpdater.instance.candidateFor(targetChannel: 'stable')?.build, 450);
    });

    test('第一页已找到本平台最新版与足够的较旧候选时不再读下一页', () async {
      final requests = <Uri>[];
      DirectClientUpdater.debugSetHttpClientFactory(
        () => _githubPages([
          [
            for (final (i, ver) in ['0.7', '0.6', '0.5', '0.4', '0.3', '0.2'].indexed)
              _appRelease(ver: ver, build: 700 - i * 10),
            for (var i = 0; i < DirectClientUpdater.releasesPerPage - 6; i++) _filler(i),
          ],
          [_appRelease(ver: '0.1', build: 400)],
        ], requests: requests),
      );
      DirectClientUpdater.instance.attach(prefs: Prefs.memory(), store: MemoryStore());

      final snap = await DirectClientUpdater.instance.checkChannel('stable');
      expect(requests.where((u) => u.host == 'api.github.com').map((u) => u.query), ['per_page=100&page=1']);
      expect(snap.clients['macos']?.version, '0.7');
      expect(snap.olderClients['macos'], hasLength(maxOlderClientCandidates));
    });

    test('最多读取三页，三页都没有正式版时显示尚无安装包且不报错', () async {
      final requests = <Uri>[];
      final full = [for (var i = 0; i < DirectClientUpdater.releasesPerPage; i++) _filler(i)];
      DirectClientUpdater.debugSetHttpClientFactory(() => _githubPages([full, full, full, full], requests: requests));
      DirectClientUpdater.instance.attach(prefs: Prefs.memory(), store: MemoryStore());

      final snap = await DirectClientUpdater.instance.checkChannel('stable');
      expect(requests.where((u) => u.host == 'api.github.com'), hasLength(DirectClientUpdater.maxReleasePages));
      expect(snap.error, isNull);
      expect(snap.clients, isEmpty);
    });
  });

  group('DirectClientUpdater 检查失败后的退避与说明', () {
    setUp(() {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      debugClientBuild = '400';
      debugClientVersion = '0.1';
    });

    test('请求次数用完时照 x-ratelimit-reset 退避，期间背景检查不再请求，手动检查不受限', () async {
      var nowMs = DateTime.utc(2026, 12, 21, 12).millisecondsSinceEpoch;
      final resetSec = nowMs ~/ 1000 + 20 * 60;
      final requests = <Uri>[];
      var limited = true;
      DirectClientUpdater.debugSetHttpClientFactory(
        () => _MockHttpClient((request) async {
          requests.add(request.url);
          if (limited) {
            return _json(
              request,
              {'message': 'API rate limit exceeded'},
              status: 403,
              headers: {'x-ratelimit-remaining': '0', 'x-ratelimit-reset': '$resetSec'},
            );
          }
          return _json(request, [_appRelease(ver: '0.2', build: 450, withMeta: false)]);
        }),
      );
      await withClock(Clock(() => DateTime.fromMillisecondsSinceEpoch(nowMs, isUtc: true)), () async {
        DirectClientUpdater.instance.attach(prefs: Prefs.memory(), store: MemoryStore());
        final first = await DirectClientUpdater.instance.checkIfStale();
        expect(requests, hasLength(1));
        expect(first?.error, contains('GitHub 接口请求次数已达上限'));
        expect(first?.retryAt, resetSec * 1000);

        // 回到前景、打开设置页：重置时间之前不再打 GitHub。
        nowMs += const Duration(minutes: 10).inMilliseconds;
        await DirectClientUpdater.instance.checkIfStale();
        await DirectClientUpdater.instance.checkChannel('stable', force: false);
        expect(requests, hasLength(1));

        // 手动点击「检查客户端更新」不受退避限制。
        await DirectClientUpdater.instance.checkChannel('stable');
        expect(requests, hasLength(2));

        // 过了重置时间，背景检查恢复。
        limited = false;
        nowMs = resetSec * 1000 + 1000;
        final recovered = await DirectClientUpdater.instance.checkIfStale();
        expect(requests, hasLength(3));
        expect(recovered?.error, isNull);
        expect(recovered?.retryAt, isNull);
        expect(recovered?.clients['macos']?.build, 450);
      });
    });

    test('连不上 GitHub 时退避 5 分钟，不会每次回到前景都请求', () async {
      var nowMs = DateTime.utc(2026, 12, 21, 12).millisecondsSinceEpoch;
      final requests = <Uri>[];
      DirectClientUpdater.debugSetHttpClientFactory(
        () => _MockHttpClient((request) async {
          requests.add(request.url);
          throw http.ClientException('Connection refused', request.url);
        }),
      );
      await withClock(Clock(() => DateTime.fromMillisecondsSinceEpoch(nowMs, isUtc: true)), () async {
        DirectClientUpdater.instance.attach(prefs: Prefs.memory(), store: MemoryStore());
        final failed = await DirectClientUpdater.instance.checkIfStale();
        expect(failed?.error, contains('无法连接 GitHub'));
        expect(failed?.retryAt, nowMs + DirectClientUpdater.failureBackoff.inMilliseconds);

        for (var i = 0; i < 4; i++) {
          nowMs += const Duration(minutes: 1).inMilliseconds;
          await DirectClientUpdater.instance.checkIfStale();
        }
        expect(requests, hasLength(1));

        nowMs += const Duration(minutes: 1, seconds: 1).inMilliseconds;
        await DirectClientUpdater.instance.checkIfStale();
        expect(requests, hasLength(2));
      });
    });

    test('公开仓返回 403 且仍有剩余次数时说明是访问频率限制，不要求检查令牌', () async {
      final nowMs = DateTime.utc(2026, 12, 21, 12).millisecondsSinceEpoch;
      var headers = <String, String>{'x-ratelimit-remaining': '42'};
      DirectClientUpdater.debugSetHttpClientFactory(
        () => _MockHttpClient(
          (request) async =>
              _json(request, {'message': 'You have exceeded a secondary rate limit.'}, status: 403, headers: headers),
        ),
      );
      await withClock(Clock(() => DateTime.fromMillisecondsSinceEpoch(nowMs, isUtc: true)), () async {
        DirectClientUpdater.instance.attach(prefs: Prefs.memory(), store: MemoryStore());
        final plain = await DirectClientUpdater.instance.checkChannel('preview');
        expect(plain.error, contains('GitHub 暂时限制了访问频率'));
        expect(plain.error, isNot(contains('令牌')));
        expect(plain.retryAt, nowMs + DirectClientUpdater.failureBackoff.inMilliseconds);

        // 带 retry-after 的次级限流：照它给的秒数退避。
        headers = {'x-ratelimit-remaining': '42', 'retry-after': '120'};
        final withRetry = await DirectClientUpdater.instance.checkChannel('stable');
        expect(withRetry.error, contains('GitHub 暂时限制了访问频率'));
        expect(withRetry.error, isNot(contains('令牌')));
        expect(withRetry.retryAt, nowMs + 120 * 1000);
      });
    });

    test('开发版带令牌被拒时提示检查令牌权限，令牌失效时提示重新填写', () async {
      var status = 403;
      DirectClientUpdater.debugSetHttpClientFactory(
        () => _MockHttpClient(
          (request) async => _json(
            request,
            {'message': 'Resource not accessible'},
            status: status,
            headers: {'x-ratelimit-remaining': '4999'},
          ),
        ),
      );
      DirectClientUpdater.instance.attach(
        prefs: Prefs.memory({
          'clientDevEnabled': true,
          'clientDevRepo': 'example/tap-code',
          'clientUpdateChannel': 'dev',
        }),
        store: MemoryStore(null, null, 'ghp_scoped_token'),
      );
      final denied = await DirectClientUpdater.instance.checkChannel('dev');
      expect(denied.error, 'GitHub 拒绝访问仓库 example/tap-code，请检查客户端开发环境的访问令牌权限');

      status = 401;
      final expired = await DirectClientUpdater.instance.checkChannel('dev');
      expect(expired.error, contains('访问令牌无效或已过期'));
    });
  });

  test('开发版频道下关闭「启用开发环境」后切换频道并立即检查新频道', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    debugClientBuild = '400';
    debugClientVersion = '0.1';
    final calls = <String>[];
    DirectClientUpdater.debugSetFetcher(({required channel, required repo, token}) async {
      calls.add(channel);
      return (releases: [_appRelease(ver: '0.2', build: 450)], metaByVersion: const <String, Map<String, dynamic>>{});
    });
    final prefs = Prefs.memory({
      'clientDevEnabled': true,
      'clientDevRepo': 'example/tap-code',
      'clientUpdateChannel': 'dev',
    });
    DirectClientUpdater.instance.attach(prefs: prefs, store: MemoryStore(null, null, 'ghp_dev'));

    await DirectClientUpdater.instance.saveDevConfig(
      enabled: false,
      repo: 'example/tap-code',
      switchToDevOnSave: false,
    );
    expect(prefs.clientDevEnabled, isFalse);
    expect(prefs.clientUpdateChannel, 'stable');
    expect(calls, ['stable']);
    final snap = DirectClientUpdater.instance.snapshotFor('stable');
    expect(snap?.checkedAt, isNotNull);
    expect(DirectClientUpdater.instance.candidateFor(targetChannel: 'stable')?.build, 450);

    // 不在开发版频道时关闭开发环境：频道不变，不额外请求。
    prefs.clientDevEnabled = true;
    await DirectClientUpdater.instance.saveDevConfig(
      enabled: false,
      repo: 'example/tap-code',
      switchToDevOnSave: false,
    );
    expect(calls, ['stable']);
  });

  group('DirectClientUpdater 开发版默认仓库与缺少设置的提示', () {
    /// 開發版建置（內建私有倉 example/tap-code），尚未另外設定開發環境。
    void devBuild() {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      debugClientBuild = '500';
      debugClientVersion = 'dev-0.2.1';
      debugOwnClientRepo = 'example/tap-code';
      addTearDown(() => debugOwnClientRepo = null);
    }

    /// 私有倉：沒帶權杖回 404，帶權杖回一個較新的開發版。
    _MockHttpClient privateRepo(List<http.BaseRequest> requests) => _MockHttpClient((request) async {
      requests.add(request);
      if (request.headers['Authorization'] == null) return _json(request, {'message': 'Not Found'}, status: 404);
      return _json(request, [_appRelease(ver: 'dev-0.2.2', build: 520, repo: 'example/tap-code', withMeta: false)]);
    });

    test('开发版构建默认查内置仓库；没有令牌时记为缺少令牌并提示，保存令牌后恢复', () async {
      devBuild();
      final requests = <http.BaseRequest>[];
      DirectClientUpdater.debugSetHttpClientFactory(() => privateRepo(requests));
      final prefs = Prefs.memory();
      final store = MemoryStore();
      DirectClientUpdater.instance.attach(prefs: prefs, store: store);
      final updater = DirectClientUpdater.instance;

      expect(updater.effectiveChannel, 'dev');
      expect(updater.devRepo, 'example/tap-code');
      expect(updater.usesBuiltInDevRepo, isTrue);

      final missing = await updater.checkIfStale();
      expect(requests.single.url.path, '/repos/example/tap-code/releases');
      expect(missing?.devSetup, DevSetupNeed.token);
      expect(missing?.error, contains('需要 GitHub 访问令牌'));
      expect(updater.devSetupNeed, DevSetupNeed.token);
      expect(updater.setupNotice, '开发版更新需要访问令牌');

      // 缺令牌按一般检查间隔退避：回到前景不再请求。
      await updater.checkIfStale();
      expect(requests, hasLength(1));

      await updater.saveDevConfig(enabled: true, repo: updater.devRepo, newToken: 'ghp_dev_build');
      expect(requests.last.headers['Authorization'], 'Bearer ghp_dev_build');
      expect(updater.devSetupNeed, isNull);
      expect(updater.setupNotice, isNull);
      expect(updater.candidateFor(targetChannel: 'dev')?.version, 'dev-0.2.2');
    });

    test('开发版构建已保存令牌时直接用内置仓库检查，不需要先开启开发环境', () async {
      devBuild();
      final requests = <http.BaseRequest>[];
      DirectClientUpdater.debugSetHttpClientFactory(() => privateRepo(requests));
      DirectClientUpdater.instance.attach(prefs: Prefs.memory(), store: MemoryStore(null, null, 'ghp_saved'));

      final snap = await DirectClientUpdater.instance.checkIfStale();
      expect(requests.single.headers['Authorization'], 'Bearer ghp_saved');
      expect(snap?.error, isNull);
      expect(snap?.clients['macos']?.build, 520);
      expect(DirectClientUpdater.instance.setupNotice, isNull);
    });

    test('最后的预览版之后改发开发版：装着预览版的客户端看得到并更新到开发版，之后不再提示', () async {
      devBuild();
      debugClientVersion = 'pre-0.0.20';
      debugClientBuild = '920';
      Future<http.StreamedResponse> releases(http.BaseRequest request) async => _json(request, [
        // 保留着的预览版排在前面也一样。
        _appRelease(ver: 'pre-0.0.20', build: 920, repo: 'example/tap-code', withMeta: false),
        _appRelease(ver: 'dev-0.0.21', build: 921, repo: 'example/tap-code', withMeta: false),
      ]);
      DirectClientUpdater.debugSetHttpClientFactory(() => _MockHttpClient(releases));
      DirectClientUpdater.instance.attach(prefs: Prefs.memory(), store: MemoryStore(null, null, 'ghp_saved'));
      final updater = DirectClientUpdater.instance;

      expect(updater.effectiveChannel, 'dev');
      await updater.checkIfStale();
      final offer = updater.offerFor(targetChannel: 'dev');
      expect(offer?.kind, ClientOfferKind.upgrade);
      expect(offer?.release.version, 'dev-0.0.21');

      debugClientVersion = 'dev-0.0.21';
      debugClientBuild = '921';
      expect(updater.offerFor(targetChannel: 'dev'), isNull);
    });

    test('正式版构建沿用旧的开发版频道但没有仓库：不请求 GitHub，记为缺少仓库并提示', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      debugClientBuild = '400';
      debugClientVersion = '0.1';
      final requests = <http.BaseRequest>[];
      DirectClientUpdater.debugSetHttpClientFactory(() => privateRepo(requests));
      DirectClientUpdater.instance.attach(prefs: Prefs.memory({'clientUpdateChannel': 'dev'}), store: MemoryStore());
      final updater = DirectClientUpdater.instance;

      final snap = await updater.checkIfStale();
      expect(requests, isEmpty);
      expect(snap?.devSetup, DevSetupNeed.repo);
      expect(snap?.error, contains('尚未配置客户端开发版的私有仓库'));
      expect(updater.setupNotice, '开发版更新需要指定仓库');

      // 换回正式版频道后不再提示。
      await updater.selectChannel('stable');
      expect(updater.setupNotice, isNull);
    });
  });

  group('DirectClientUpdater 相容回退只在执行内核太旧时推荐', () {
    ClientRelease mac(String ver, int build, {int? clientApiLevel, int? minCoreLevel, String? minCoreVersion}) =>
        ClientRelease(
          platform: 'macos',
          build: build,
          version: ver,
          channel: 'stable',
          name: 'Tap-Code-$ver-macos-unsigned.dmg',
          url: 'https://github.com/tapaixx/Tap-Code/releases/download/app-$ver/Tap-Code-$ver-macos-unsigned.dmg',
          clientApiLevel: clientApiLevel,
          minCoreLevel: minCoreLevel,
          minCoreVersion: minCoreVersion,
        );

    ServerCompatSummary server({required int core, required int minClient}) => ServerCompatSummary(
      id: 's1',
      name: '主力机',
      version: '0.9',
      compat: CoreCompat(coreApiLevel: core, minClientLevel: minClient, minClientVersion: '0.5'),
      isCurrent: true,
    );

    void seed(ClientRelease top, List<ClientRelease> older) {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      debugClientBuild = '400';
      debugClientVersion = '0.1';
      DirectClientUpdater.instance.attach(prefs: Prefs.memory({'clientUpdateChannel': 'stable'}), store: MemoryStore());
      DirectClientUpdater.debugSeedChannel(
        'stable',
        DirectClientChannelSnapshot(
          channel: 'stable',
          checkedAt: 1,
          clients: {'macos': top},
          olderClients: {'macos': older},
        ),
      );
    }

    test('客户端太旧（执行内核要求更高的客户端等级）时不推荐未读过相容信息的旧版', () {
      seed(mac('0.3', 450, clientApiLevel: 2, minCoreLevel: 1), [mac('0.2', 420), mac('0.1', 410)]);
      final servers = [server(core: 5, minClient: 3)];

      final candidate = DirectClientUpdater.instance.candidateFor(targetChannel: 'stable', knownServers: servers);
      expect(candidate?.compatibleWithCurrentCore, isFalse);
      expect(candidate?.compatibleFallback, isNull);

      final offer = DirectClientUpdater.instance.offerFor(targetChannel: 'stable', knownServers: servers);
      expect(offer?.blockedByCurrentCore, isTrue);
      expect(offer?.blockKind, ClientBlockKind.clientTooOld);
      expect(offer?.blockingServer?.name, '主力机');
      expect(offer?.fallback, isNull);
      expect(offer?.highlightAsNotice, isFalse);
      expect(DirectClientUpdater.instance.noticeRelease(knownServers: servers), isNull);
    });

    test('执行内核太旧时跳过客户端等级不够的旧版，推荐第一个两个方向都相容的版本', () {
      seed(mac('0.4', 460, clientApiLevel: 3, minCoreLevel: 4, minCoreVersion: '0.8'), [
        mac('0.3', 450, clientApiLevel: 1, minCoreLevel: 1),
        mac('0.2', 440),
        mac('pre-0.1.9', 430, clientApiLevel: 2, minCoreLevel: 2),
      ]);

      // 执行内核要求客户端等级 2：0.3（等级 1）与没有相容信息的 0.2（按等级 1）都不行，选 pre-0.1.9。
      final strict = DirectClientUpdater.instance.offerFor(
        targetChannel: 'stable',
        knownServers: [server(core: 2, minClient: 2)],
      );
      expect(strict?.blockKind, ClientBlockKind.coreTooOld);
      expect(strict?.fallback?.version, 'pre-0.1.9');
      expect(strict?.highlightAsNotice, isTrue);

      // 执行内核只要求等级 1：最近的 0.3 即可。
      final loose = DirectClientUpdater.instance.offerFor(
        targetChannel: 'stable',
        knownServers: [server(core: 2, minClient: 1)],
      );
      expect(loose?.fallback?.version, '0.3');
    });

    test('公開倉新舊名稱在讀入偏好、快照與網址時正規化為 tapaixx/Tap-Code，且不混淆私有倉', () async {
      expect(canonicalPublicReleaseRepo('tapaixx/tap-code-releases'), publicReleaseRepo);
      expect(canonicalPublicReleaseRepo('TAPAIXX/Tap-Code-Releases'), publicReleaseRepo);
      expect(canonicalPublicReleaseRepo('TAPAIXX/TAPCODE'), publicReleaseRepo);
      expect(canonicalPublicReleaseRepo('tapaixx/Tap-Code'), publicReleaseRepo);
      expect(canonicalPublicReleaseRepo('TAPAIXX/tap-code'), publicReleaseRepo);
      expect(normalizeGitHubRepo('https://github.com/tapaixx/tap-code-releases.git'), publicReleaseRepo);
      expect(normalizeGitHubRepo('https://github.com/tapaixx/tapcode.git'), publicReleaseRepo);
      expect(normalizeGitHubRepo('tapaixx/tapcode'), publicReleaseRepo);
      // 私有倉不得被轉成公開倉。
      final privateDevRepo = ['tapaixx/Tap-Code', 'dev'].join('-');
      expect(canonicalPublicReleaseRepo('example/tap-code'), 'example/tap-code');
      expect(canonicalPublicReleaseRepo(privateDevRepo), privateDevRepo);
      expect(normalizeGitHubRepo('example/tap-code'), 'example/tap-code');
      expect(normalizeGitHubRepo('https://github.com/$privateDevRepo.git'), privateDevRepo);

      final rawMap = <String, Object?>{'clientDevEnabled': true, 'clientDevRepo': 'TAPAIXX/tap-code-releases'};
      final legacyPrefs = Prefs.memory(rawMap);
      expect(legacyPrefs.clientDevRepo, publicReleaseRepo);
      // 不改寫原本存著的欄位內容。
      expect(rawMap['clientDevRepo'], 'TAPAIXX/tap-code-releases');
      expect(
        Prefs.memory({'clientDevEnabled': true, 'clientDevRepo': 'tapaixx/tapcode'}).clientDevRepo,
        publicReleaseRepo,
      );

      final privatePrefs = Prefs.memory({'clientDevEnabled': true, 'clientDevRepo': privateDevRepo});
      expect(privatePrefs.clientDevRepo, privateDevRepo);

      // 快照記著舊公開倉名稱時，DirectClientUpdater 視為與目前公開倉一致、不重查 GitHub。
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      debugClientBuild = '400';
      debugClientVersion = '0.1';
      var fetchCount = 0;
      DirectClientUpdater.debugSetFetcher(({required channel, required repo, token}) async {
        fetchCount++;
        return (releases: const <dynamic>[], metaByVersion: const <String, Map<String, dynamic>>{});
      });
      final nowMs = DateTime.utc(2026, 12, 23, 6).millisecondsSinceEpoch;
      await withClock(Clock(() => DateTime.fromMillisecondsSinceEpoch(nowMs)), () async {
        DirectClientUpdater.instance.attach(
          prefs: Prefs.memory({'clientUpdateChannel': 'stable'}),
          store: MemoryStore(),
        );
        DirectClientUpdater.debugSeedChannel(
          'stable',
          DirectClientChannelSnapshot(
            channel: 'stable',
            repo: legacyPublicReleaseRepo,
            checkedAt: nowMs - 60000,
            clients: {'macos': mac('0.2', 420)},
          ),
        );
        final cached1 = await DirectClientUpdater.instance.checkIfStale();
        expect(cached1?.repo, publicReleaseRepo);
        final cached2 = await DirectClientUpdater.instance.checkChannel('stable', force: false);
        expect(cached2.repo, publicReleaseRepo);
        expect(fetchCount, 0);
      });
    });
  });
}
