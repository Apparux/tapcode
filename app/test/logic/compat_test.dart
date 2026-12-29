import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/compat.dart';
import 'package:tap_code/logic/update.dart';

void main() {
  tearDown(() {
    debugClientApiLevel = null;
    debugMinCoreLevel = null;
    debugRecommendedCoreLevel = null;
    debugMinCoreVersion = null;
    debugRecommendedCoreVersion = null;
    debugOwnClientChannel = null;
    debugOwnClientRepo = null;
  });

  group('ownClientChannel & clientChannelVersion', () {
    test('detects dev, preview, stable, and local builds consistently', () {
      expect(ownClientChannel(version: '0.2', repoOverride: publicReleaseRepo), 'stable');
      expect(ownClientChannel(version: 'pre-0.1.3', repoOverride: publicReleaseRepo), 'preview');
      expect(ownClientChannel(version: '0.2', repoOverride: 'tapaixx/tapcode'), 'stable');
      expect(ownClientChannel(version: 'pre-0.1.3', repoOverride: 'TAPAIXX/tap-code'), 'preview');
      expect(ownClientChannel(version: 'pre-0.0.48', repoOverride: 'example/tap-code'), 'dev');
      expect(ownClientChannel(version: '0.1.0', repoOverride: publicReleaseRepo), isNull);
      expect(ownClientChannel(version: '', repoOverride: ''), isNull);

      // 建置時帶入公開倉的現名或舊名都屬公開版；帶 -dev 後綴的私有倉名稱則屬於開發版。
      for (final alias in ['tapaixx/tapcode', 'tapaixx/tap-code-releases', 'tapaixx/Tap-Code', 'TAPAIXX/tap-code']) {
        debugOwnClientRepo = alias;
        expect(ownClientDevRepo, '', reason: alias);
        expect(ownClientChannel(version: '0.2'), 'stable', reason: alias);
        expect(ownClientChannel(version: 'pre-0.1.3'), 'preview', reason: alias);
      }
      final privateDevRepo = ['tapaixx/Tap-Code', 'dev'].join('-');
      debugOwnClientRepo = privateDevRepo;
      expect(ownClientDevRepo, privateDevRepo);
      expect(ownClientChannel(version: '0.2'), 'dev');
      expect(ownClientChannel(version: 'pre-0.1.3'), 'dev');
      expect(canonicalPublicReleaseRepo(privateDevRepo), privateDevRepo);
      expect(canonicalPublicReleaseRepo('tapaixx/Tap-Codex'), 'tapaixx/Tap-Codex');
      expect(canonicalPublicReleaseRepo('other/Tap-Code'), 'other/Tap-Code');
      debugOwnClientRepo = null;

      expect(clientChannelVersion('0.2', channel: 'stable'), '正式版 0.2');
      expect(clientChannelVersion('pre-0.1.3', channel: 'preview'), '预览版 pre-0.1.3');
      expect(clientChannelVersion('pre-0.0.48', channel: 'dev'), '开发版 0.0.48');
      expect(clientChannelVersion('dev-0.0.7'), '开发版 0.0.7');
      expect(clientChannelVersion('0.1.0'), '0.1.0');
      expect(clientChannelVersion(''), '开发构建');
    });
  });

  group('assessServerCompat', () {
    test('handles legacy servers without compat object as compatible', () {
      final result = assessServerCompat(compat: CoreCompat.fromJson(null), protocolVersion: 1, coreVersion: '0.1');
      expect(result.status, CompatStatus.compatible);
      expect(result.isBlocked, isFalse);
      expect(result.pillLabel, isEmpty);
    });

    test('distinguishes core too old, client too old, and partial core outdated', () {
      debugClientApiLevel = 2;
      debugMinCoreLevel = 2;
      debugRecommendedCoreLevel = 3;
      debugMinCoreVersion = '0.2';
      debugRecommendedCoreVersion = '0.3';

      // 1. 内核过旧（阻断）
      final coreOld = assessServerCompat(
        compat: const CoreCompat(coreApiLevel: 1, minClientLevel: 1, minClientVersion: '0.1', channel: 'stable'),
        protocolVersion: 1,
        coreVersion: '0.1',
      );
      expect(coreOld.status, CompatStatus.incompatibleCoreOutdated);
      expect(coreOld.isBlocked, isTrue);
      expect(coreOld.pillLabel, '版本不兼容');
      expect(coreOld.describe(clientVersion: '0.3', clientChannel: 'stable'), contains('需要执行内核 0.2 或更新版本'));

      // 2. 部分兼容（低于推荐等级，不阻断）
      final partial = assessServerCompat(
        compat: const CoreCompat(coreApiLevel: 2, minClientLevel: 1, minClientVersion: '0.1', channel: 'stable'),
        protocolVersion: 1,
        coreVersion: '0.2',
      );
      expect(partial.status, CompatStatus.partialCoreOutdated);
      expect(partial.isPartial, isTrue);
      expect(partial.isBlocked, isFalse);
      expect(partial.pillLabel, '内核偏旧');

      // 3. 客户端过旧（开发版内核抬高下限）
      final clientOld = assessServerCompat(
        compat: const CoreCompat(coreApiLevel: 3, minClientLevel: 3, minClientVersion: '0.3', channel: 'dev'),
        protocolVersion: 1,
        coreVersion: 'pre-0.0.50',
      );
      expect(clientOld.status, CompatStatus.incompatibleClientOutdated);
      expect(clientOld.isBlocked, isTrue);
      expect(clientOld.describe(clientVersion: '0.2', clientChannel: 'stable'), contains('开发版'));

      // 4. 网页端不按 apiLevel 阻断自己提供的页面
      final web = assessServerCompat(
        compat: const CoreCompat(coreApiLevel: 1, minClientLevel: 5, minClientVersion: '0.5'),
        protocolVersion: 1,
        isWeb: true,
      );
      expect(web.status, CompatStatus.compatible);
    });
  });

  group('assessCoreUpdateLockout', () {
    test('detects both upgrade lockout (client too old) and downgrade switch lockout (client too new)', () {
      debugClientApiLevel = 2;
      debugMinCoreLevel = 2;

      // 升通道／升级内核抬高 minClientLevel -> 当前客户端过旧
      final tooOld = assessCoreUpdateLockout(
        target: const UpdateLatest(
          version: 'pre-0.0.60',
          channel: 'preview',
          sourceChannel: 'dev',
          coreApiLevel: 3,
          minClientLevel: 3,
          minClientVersion: '0.3',
        ),
        isWeb: false,
      );
      expect(tooOld?.kind, CoreUpdateLockoutKind.clientTooOld);
      expect(tooOld!.describe(clientVersion: '0.2', clientChannel: 'stable'), contains('无法连接此服务器'));

      // 从开发版切回正式版降低 coreApiLevel -> 当前客户端过高
      final tooNew = assessCoreUpdateLockout(
        target: const UpdateLatest(
          version: '0.1',
          channel: 'stable',
          sourceChannel: 'stable',
          channelSwitch: true,
          coreApiLevel: 1,
          minClientLevel: 1,
          minClientVersion: '0.1',
        ),
        isWeb: false,
      );
      expect(tooNew?.kind, CoreUpdateLockoutKind.clientTooNew);
      expect(tooNew!.describe(clientVersion: 'pre-0.0.50', clientChannel: 'dev'), contains('版本过高'));

      // 网页端随内核一同更新，永不报自锁
      expect(
        assessCoreUpdateLockout(
          target: const UpdateLatest(version: '0.3', coreApiLevel: 3, minClientLevel: 3),
          isWeb: true,
        ),
        isNull,
      );
    });
  });

  group('assessClientUpdateImpact', () {
    test('lists saved servers incompatible with target client release', () {
      const target = ClientRelease(
        build: 900,
        url: 'https://example.invalid/app.dmg',
        version: '0.3',
        channel: 'stable',
        clientApiLevel: 2,
        minCoreLevel: 2,
        minCoreVersion: '0.2',
      );
      final impact = assessClientUpdateImpact(
        target: target,
        servers: const [
          ServerCompatSummary(
            id: 's1',
            name: '旧生产机',
            version: '0.1',
            compat: CoreCompat(coreApiLevel: 1, minClientLevel: 1),
          ),
          ServerCompatSummary(
            id: 's2',
            name: '新机器',
            version: '0.2',
            compat: CoreCompat(coreApiLevel: 2, minClientLevel: 1),
          ),
          ServerCompatSummary(
            id: 's3',
            name: '前沿开发机',
            version: 'pre-0.0.80',
            compat: CoreCompat(coreApiLevel: 3, minClientLevel: 3, channel: 'dev'),
          ),
        ],
      );
      expect(impact.hasWarning, isTrue);
      expect(impact.incompatibleServers.map((s) => s.id), ['s1', 's3']);
    });
  });

  group('offerClientRelease', () {
    test('supports same-channel upgrade, blocked fallback, and cross-channel switch including lower build', () {
      const fallback = ClientRelease(
        build: 850,
        url: 'https://example.invalid/0.2.dmg',
        version: '0.2',
        channel: 'stable',
        clientApiLevel: 1,
        minCoreLevel: 1,
        minCoreVersion: '0.1',
        compatibleWithCurrentCore: true,
      );
      const latestBlocked = ClientRelease(
        build: 900,
        url: 'https://example.invalid/0.3.dmg',
        version: '0.3',
        channel: 'stable',
        clientApiLevel: 2,
        minCoreLevel: 2,
        minCoreVersion: '0.2',
        compatibleWithCurrentCore: false,
        compatibleFallback: fallback,
      );

      // 1. 同频道升级但最新版被当前内核挡住 -> 返回 blockedByCurrentCore=true 与兼容回退版
      final blockedOffer = offerClientRelease(
        latest: const UpdateLatest(version: '0.1', sourceChannel: 'stable', clients: {'macos': latestBlocked}),
        platform: 'macos',
        ownBuild: '800',
        ownChannel: 'stable',
        ownVersion: '0.1',
      );
      expect(blockedOffer, isNotNull);
      expect(blockedOffer!.kind, ClientOfferKind.upgrade);
      expect(blockedOffer.blockedByCurrentCore, isTrue);
      expect(blockedOffer.fallback?.build, 850);
      expect(blockedOffer.highlightAsNotice, isTrue);

      // 2. 跨频道切换（开发版 build 950 切回正式版 build 850）：允许低 build 切换，且相容时不点亮红点
      final switchCompatible = offerClientRelease(
        latest: const UpdateLatest(version: '0.2', sourceChannel: 'stable', clients: {'macos': fallback}),
        platform: 'macos',
        ownBuild: '950',
        ownChannel: 'dev',
        ownVersion: 'pre-0.0.50',
        isServerIncompatible: false,
      );
      expect(switchCompatible, isNotNull);
      expect(switchCompatible!.isChannelSwitch, isTrue);
      expect(switchCompatible.release.build, 850);
      expect(switchCompatible.highlightAsNotice, isFalse);

      // 3. 跨频道切换且当前服务器已不兼容 -> 点亮提示引导自救
      final switchRescue = offerClientRelease(
        latest: const UpdateLatest(version: '0.2', sourceChannel: 'stable', clients: {'macos': fallback}),
        platform: 'macos',
        ownBuild: '950',
        ownChannel: 'dev',
        ownVersion: 'pre-0.0.50',
        isServerIncompatible: true,
      );
      expect(switchRescue!.highlightAsNotice, isTrue);

      // 4. 同频道绝不降级
      final sameChannelDowngrade = offerClientRelease(
        latest: const UpdateLatest(version: '0.2', sourceChannel: 'stable', clients: {'macos': fallback}),
        platform: 'macos',
        ownBuild: '950',
        ownChannel: 'stable',
        ownVersion: '0.3',
      );
      expect(sameChannelDowngrade, isNull);
    });
  });
}
