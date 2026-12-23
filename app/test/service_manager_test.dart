import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/address.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/state/service_manager.dart';

class _Core extends Api {
  _Core([String base = '/api/v1']) : super('http://fixture', '', base);

  final reads = <String>[];
  final writes = <(String, Object?)>[];
  Completer<void>? verification;
  Object? infoError;
  String backendId = 'A';
  Map<String, dynamic> capabilities = const {};
  Object? impactResponse;
  Object? lifecycleResponse;
  Object? lifecycleError;
  bool lifecycleResponseRaw = false;
  void Function()? onPost;

  final status = <String, dynamic>{
    'canRestart': true,
    'available': true,
    'installed': {'version': '1'},
    'latest': {'newer': true, 'version': '2'},
    'download': {'state': 'idle'},
  };

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    reads.add(path);
    if (path == '/info') {
      await verification?.future;
      if (infoError != null) throw infoError!;
      return {'backendId': backendId, 'capabilities': capabilities} as T;
    }
    if (path.startsWith('/system/service/impact')) {
      return (impactResponse ??
              {
                'backendId': backendId,
                'instance': 'tap-code',
                'action': path.endsWith('uninstall') ? 'uninstall' : 'stop',
                'runningSessions': 3,
                'heldSessions': 2,
                'unheldSessions': 1,
                'retainData': true,
                'confirmationId': 'conf-1',
                'expiresAt': 1796715000000,
              })
          as T;
    }
    return status as T;
  }

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    writes.add((path, body));
    onPost?.call();
    if (path == '/system/service/stop' || path == '/system/service/uninstall') {
      if (lifecycleError != null) throw lifecycleError!;
      if (lifecycleResponseRaw) return lifecycleResponse as T;
      return (lifecycleResponse ??
              {
                'operationId': 'op-1',
                'state': 'accepted',
                'action': path.endsWith('uninstall') ? 'uninstall' : 'stop',
                'recovery': 'ssh',
              })
          as T;
    }
    return status as T;
  }
}

void main() {
  group('同源 API 路徑與中轉排除', () {
    test('正確解析根路徑與部署子路徑，並排除 /servers/{id}/api 與檔名', () {
      expect(webCoreOriginApi(Uri.parse('https://host:3001/')), (origin: 'https://host:3001', base: '/api/v1'));
      expect(webCoreOriginApi(Uri.parse('https://host:3001/index.html#/settings')), (
        origin: 'https://host:3001',
        base: '/api/v1',
      ));
      expect(webCoreOriginApi(Uri.parse('https://Host.Example/tap/')), (
        origin: 'https://host.example',
        base: '/tap/api/v1',
      ));
      expect(webCoreOriginApi(Uri.parse('https://host.example/tap/sub/index.html#/s/1')), (
        origin: 'https://host.example',
        base: '/tap/sub/api/v1',
      ));
      expect(webCoreOriginApi(Uri.parse('https://host.example/tap/servers/b2/api/v1')), (
        origin: 'https://host.example',
        base: '/tap/api/v1',
      ));
      expect(webCoreOriginApi(Uri.parse('https://host.example/manage/')), (
        origin: 'https://host.example',
        base: '/api/v1',
      ));
      expect(webCoreOriginApi(Uri.parse('file:///index.html')), isNull);
      expect(webCoreOriginApi(null), isNull);
    });

    test('isDirectCoreApiBase 接受同源與子路徑，拒絕中轉與異常編碼路徑', () {
      expect(isDirectCoreApiBase('/api/v1'), isTrue);
      expect(isDirectCoreApiBase('/tap/api/v1'), isTrue);
      expect(isDirectCoreApiBase('/api/v1/servers/B/api'), isFalse);
      expect(isDirectCoreApiBase('/tap/api/v1/servers/B/api'), isFalse);
      expect(isDirectCoreApiBase('/api/v1/%73ervers/B/api/v1'), isFalse);
      expect(isDirectCoreApiBase('/api/v1/%2573ervers/B/api/v1'), isFalse);
      expect(isDirectCoreApiBase('/tap/../api/v1'), isFalse);
      expect(isDirectCoreApiBase('/api/v2'), isFalse);
    });

    test('isSameWebOrigin 正確比對同源與異源位址', () {
      expect(isSameWebOrigin('', 'https://host.example'), isTrue);
      expect(isSameWebOrigin('https://HOST.example/tap', 'https://host.example'), isTrue);
      expect(isSameWebOrigin('http://host.example:3001', 'http://host.example:3001'), isTrue);
      expect(isSameWebOrigin('http://host.example:3002', 'http://host.example:3001'), isFalse);
      expect(isSameWebOrigin('https://other.example', 'https://host.example'), isFalse);
    });
  });

  group('能力矩陣與安全邊界', () {
    test('中轉、代理路徑與附近 LAN 限制入口均不能寫入，即使後端允許重啟、更新與停止卸載', () async {
      final cores = [
        _Core()..capabilities = {'coreServiceStop': true, 'coreServiceUninstall': true},
        _Core('/api/v1/servers/B/api')..capabilities = {'coreServiceStop': true, 'coreServiceUninstall': true},
        _Core()..capabilities = {'coreServiceStop': true, 'coreServiceUninstall': true},
      ];
      final managers = [
        RemoteServiceManager(cores[0], direct: false, allowLifecycle: true),
        RemoteServiceManager(cores[1], direct: true, allowLifecycle: true),
        RemoteServiceManager(cores[2], direct: true, backendId: 'A', allowLifecycle: true, restrictedLan: true),
      ];
      for (var i = 0; i < managers.length; i++) {
        final manager = managers[i];
        final core = cores[i];
        final status = await manager.read();
        expect(status.version, '1');
        expect(status.actions, isEmpty);
        await expectLater(manager.perform(ServiceAction.restart), throwsA(isA<ApiError>()));
        await expectLater(manager.fetchImpact(ServiceAction.stop), throwsA(isA<ApiError>()));
        await expectLater(
          manager.submitLifecycle(ServiceAction.stop, confirmationId: 'c1', requestId: 'r1'),
          throwsA(isA<ApiError>()),
        );
        expect(core.writes, isEmpty);
        expect(core.reads.where((p) => p.startsWith('/system/service/impact')), isEmpty);
      }
    });

    test('iPhone／Mac 遠端直連（allowLifecycle: false）不開放停止與卸載，即使後端宣告支援', () async {
      final core = _Core()..capabilities = {'coreServiceStop': true, 'coreServiceUninstall': true};
      final manager = RemoteServiceManager(core, direct: true, backendId: 'A', allowLifecycle: false);
      final status = await manager.read();
      expect(status.allows(ServiceAction.check), isTrue);
      expect(status.allows(ServiceAction.restart), isTrue);
      expect(status.allows(ServiceAction.stop), isFalse);
      expect(status.allows(ServiceAction.uninstall), isFalse);
      expect(status.allows(ServiceAction.install), isFalse);
      expect(status.allows(ServiceAction.start), isFalse);
      await expectLater(manager.fetchImpact(ServiceAction.stop), throwsA(isA<ApiError>()));
      expect(core.reads.where((p) => p.startsWith('/system/service/impact')), isEmpty);
    });

    test('網頁同源舊後端（缺旗標）與 Mac 網頁（旗標為 false）隱藏停止卸載且不試探接口', () async {
      for (final caps in [
        <String, dynamic>{},
        {'coreServiceStop': false, 'coreServiceUninstall': false},
      ]) {
        final core = _Core('/tap/api/v1')..capabilities = caps;
        final manager = RemoteServiceManager(
          core,
          direct: true,
          backendId: 'A',
          allowLifecycle: true,
          requireVerifiedBackendId: true,
        );
        final status = await manager.read();
        expect(status.allows(ServiceAction.restart), isTrue);
        expect(status.allows(ServiceAction.stop), isFalse);
        expect(status.allows(ServiceAction.uninstall), isFalse);
        await expectLater(manager.fetchImpact(ServiceAction.stop), throwsA(isA<ApiError>()));
        await expectLater(manager.fetchImpact(ServiceAction.uninstall), throwsA(isA<ApiError>()));
        expect(core.reads.where((p) => p.startsWith('/system/service/impact')), isEmpty);
      }
    });

    test('網頁同源缺少或核對失敗的 backendId 拒絕讀取與寫入', () async {
      final core = _Core()..capabilities = {'coreServiceStop': true, 'coreServiceUninstall': true};
      final missing = RemoteServiceManager(
        core,
        direct: true,
        backendId: '',
        allowLifecycle: true,
        requireVerifiedBackendId: true,
      );
      await expectLater(missing.read(), throwsA(isA<ApiError>()));
      expect(core.reads, isEmpty);

      core.backendId = 'B';
      final mismatched = RemoteServiceManager(
        core,
        direct: true,
        backendId: 'A',
        allowLifecycle: true,
        requireVerifiedBackendId: true,
      );
      await expectLater(mismatched.read(), throwsA(isA<ApiError>()));
      expect(core.writes, isEmpty);
    });
  });

  group('直連更新與停止卸載契約', () {
    test('直連只開放當前步驟；重新驗證目標期間切換或身分變更不發送操作', () async {
      final core = _Core();
      var selected = true;
      final manager = RemoteServiceManager(core, direct: true, backendId: 'A', isCurrent: () => selected);
      final status = await manager.read();
      expect(status.allows(ServiceAction.download), isTrue);
      for (final action in [ServiceAction.install, ServiceAction.stop, ServiceAction.apply, ServiceAction.migrate]) {
        await expectLater(manager.perform(action), throwsA(isA<ApiError>()));
      }
      final delayed = core.verification = Completer<void>();
      final restarted = manager.perform(ServiceAction.restart);
      selected = false;
      delayed.complete();
      await expectLater(restarted, throwsA(isA<ApiError>()));
      selected = true;
      core.backendId = 'B';
      await expectLater(manager.perform(ServiceAction.download), throwsA(isA<ApiError>()));
      expect(core.writes, isEmpty);
      core.backendId = 'A';
      await manager.perform(ServiceAction.download);
      expect(core.writes.map((w) => w.$1), ['/system/update/download']);
    });

    test('網頁同源 Linux Core：impact 核對 backendId、202 收據解析與同步摘要不遺失能力旗標', () async {
      final core = _Core('/tap/api/v1')..capabilities = {'coreServiceStop': true, 'coreServiceUninstall': true};
      final manager = RemoteServiceManager(
        core,
        direct: true,
        backendId: 'A',
        allowLifecycle: true,
        requireVerifiedBackendId: true,
      );
      final status = await manager.read();
      expect(status.allows(ServiceAction.stop), isTrue);
      expect(status.allows(ServiceAction.uninstall), isTrue);

      // 推送摘要更新不應洗掉 /info 讀到的能力旗標。
      manager.syncSummary({
        'available': true,
        'canRestart': true,
        'download': {'state': 'idle'},
      });
      final impact = await manager.fetchImpact(ServiceAction.stop);
      expect(impact.instance, 'tap-code');
      expect(impact.runningSessions, 3);
      expect(impact.heldSessions, 2);
      expect(impact.unheldSessions, 1);
      expect(impact.confirmationId, 'conf-1');

      // 同名不同 backendId 的 impact 回應須被拒絕。
      core.impactResponse = {
        'backendId': 'OTHER',
        'instance': 'tap-code',
        'action': 'stop',
        'runningSessions': 0,
        'heldSessions': 0,
        'unheldSessions': 0,
        'retainData': true,
        'confirmationId': 'conf-bad',
        'expiresAt': 1796715000000,
      };
      await expectLater(manager.fetchImpact(ServiceAction.stop), throwsA(isA<ApiError>()));
      core.impactResponse = null;

      final receipt = await manager.submitLifecycle(
        ServiceAction.stop,
        confirmationId: 'conf-1',
        requestId: 'req-fixed-1',
      );
      expect(receipt.operationId, 'op-1');
      expect(receipt.state, 'accepted');
      expect(receipt.recovery, 'ssh');
      expect(core.writes, hasLength(1));
      expect(core.writes.single.$1, '/system/service/stop');
      expect(core.writes.single.$2, {'confirmationId': 'conf-1', 'requestId': 'req-fixed-1'});

      // 提交前若目標被同名不同 backendId 的伺服器替換，應阻擋且不再送出 POST，且帶結構化 code。
      core.backendId = 'B';
      await expectLater(
        manager.submitLifecycle(ServiceAction.uninstall, confirmationId: 'conf-2', requestId: 'req-fixed-2'),
        throwsA(predicate<ApiError>((e) => e.status == 409 && isServiceIdentityMismatch(e))),
      );
      expect(core.writes, hasLength(1));
    });

    test('確定失敗分流、結構化身分碼、impact 缺欄拒絕、POST 後目標切換不覆寫收據', () async {
      // 最終錯誤碼對齊：確定未執行 vs 結果不明
      expect(
        isLifecycleSubmitDefiniteFailure(const ApiError('参数有误', 400, {'code': ServiceErrorCode.invalidRequest})),
        isTrue,
      );
      expect(
        isLifecycleSubmitDefiniteFailure(const ApiError('已变更', 409, {'code': ServiceErrorCode.confirmationChanged})),
        isTrue,
      );
      expect(
        isLifecycleSubmitDefiniteFailure(const ApiError('维护忙', 409, {'code': ServiceErrorCode.serviceBusy})),
        isTrue,
      );
      expect(
        isLifecycleSubmitDefiniteFailure(
          const ApiError('不可用', 409, {'code': ServiceErrorCode.serviceActionUnavailable}),
        ),
        isTrue,
      );
      expect(
        isLifecycleSubmitDefiniteFailure(
          const ApiError('需直连', 403, {'code': ServiceErrorCode.directConnectionRequired}),
        ),
        isTrue,
      );
      expect(isLifecycleSubmitDefiniteFailure(const ApiError('未发送', 503, {'code': ServiceErrorCode.notSent})), isTrue);
      expect(
        isLifecycleSubmitDefiniteFailure(
          const ApiError('无法安排工作', 503, {'code': ServiceErrorCode.serviceJobUnavailable}),
        ),
        isTrue,
      );
      expect(isLifecycleSubmitDefiniteFailure(const ApiError.unreachable()), isFalse);
      expect(isLifecycleSubmitDefiniteFailure(const ApiError('请求超时', 408)), isFalse);
      expect(isLifecycleSubmitDefiniteFailure(const ApiError('反代网关错误', 502)), isFalse);
      expect(isLifecycleSubmitDefiniteFailure(const ApiError('反代网关超时', 504)), isFalse);
      expect(isLifecycleSubmitDefiniteFailure(const ApiError('执行内核请求失败（503）', 503)), isFalse);
      expect(isLifecycleSubmitDefiniteFailure(const FormatException('bad json')), isFalse);

      // 純文字含「服务器标识」的非結構化 409 不視為身分不符
      expect(isServiceIdentityMismatch(const ApiError('服务器标识字段忙', 409)), isFalse);
      expect(isServiceIdentityMismatch(const ApiError('不一致', 409, {'code': ServiceErrorCode.backendMismatch})), isTrue);

      // impact 缺欄位一律拒絕，會話數缺失不當 0
      final core = _Core('/api/v1')..capabilities = {'coreServiceStop': true, 'coreServiceUninstall': true};
      var current = true;
      final manager = RemoteServiceManager(
        core,
        direct: true,
        backendId: 'A',
        allowLifecycle: true,
        requireVerifiedBackendId: true,
        isCurrent: () => current,
      );
      await manager.read();

      for (final bad in [
        // 缺 instance
        {'backendId': 'A', 'action': 'stop', 'confirmationId': 'c1'},
        // 缺 backendId
        {'instance': 'tap-prod', 'action': 'stop', 'confirmationId': 'c1'},
        // 缺 action
        {'backendId': 'A', 'instance': 'tap-prod', 'confirmationId': 'c1'},
        // 缺 confirmationId
        {'backendId': 'A', 'instance': 'tap-prod', 'action': 'stop'},
      ]) {
        core.impactResponse = bad;
        await expectLater(manager.fetchImpact(ServiceAction.stop), throwsA(isA<ApiError>()));
      }
      // 卸載缺 retainData 或為 false 須拒絕
      for (final badUninstall in [
        {'backendId': 'A', 'instance': 'tap-prod', 'action': 'uninstall', 'confirmationId': 'c1'},
        {'backendId': 'A', 'instance': 'tap-prod', 'action': 'uninstall', 'retainData': false, 'confirmationId': 'c1'},
      ]) {
        core.impactResponse = badUninstall;
        await expectLater(manager.fetchImpact(ServiceAction.uninstall), throwsA(isA<ApiError>()));
      }
      // 會話數缺欄時保留 null（不可當成 0）
      core.impactResponse = {
        'backendId': 'A',
        'instance': 'tap-prod',
        'action': 'stop',
        'confirmationId': 'c-unknown-count',
      };
      final unknownCount = await manager.fetchImpact(ServiceAction.stop);
      expect(unknownCount.runningSessions, isNull);
      expect(unknownCount.hasSessionCounts, isFalse);

      // POST 成功後目標切換不把已受理收據轉成錯誤
      core.lifecycleResponse = {
        'operationId': 'op-after-switch',
        'state': 'accepted',
        'action': 'stop',
        'recovery': 'ssh',
      };
      core.onPost = () => current = false;
      final receipt = await manager.submitLifecycle(ServiceAction.stop, confirmationId: 'c1', requestId: 'req-o1');
      expect(receipt.operationId, 'op-after-switch');
      core.onPost = null;
      current = true;

      // 送出 POST 前讀 /info 失敗，標為 not_sent（確定未送出）且不發 POST。
      final writesBefore = core.writes.length;
      core.infoError = const ApiError.unreachable();
      await expectLater(
        manager.submitLifecycle(ServiceAction.stop, confirmationId: 'c1', requestId: 'req-precheck'),
        throwsA(predicate<ApiError>((e) => e.code == ServiceErrorCode.notSent && isLifecycleSubmitDefiniteFailure(e))),
      );
      expect(core.writes.length, writesBefore);
      core.infoError = null;

      // 2xx 本文損壞（非 Map、缺 state，或非 accepted/running/completed 的未知狀態）拋 FormatException，交由呼叫端判為結果不明。
      core.lifecycleResponseRaw = true;
      core.lifecycleResponse = '<html>502</html>';
      await expectLater(
        manager.submitLifecycle(ServiceAction.stop, confirmationId: 'c1', requestId: 'req-bad-1'),
        throwsA(isA<FormatException>()),
      );
      core.lifecycleResponse = {'operationId': 'op-x'};
      await expectLater(
        manager.submitLifecycle(ServiceAction.stop, confirmationId: 'c1', requestId: 'req-bad-2'),
        throwsA(isA<FormatException>()),
      );
      for (final unexpectedState in ['stopped', 'uninstalled', 'unknown']) {
        core.lifecycleResponse = {'operationId': 'op-x', 'state': unexpectedState, 'action': 'stop', 'recovery': 'ssh'};
        await expectLater(
          manager.submitLifecycle(ServiceAction.stop, confirmationId: 'c1', requestId: 'req-bad-$unexpectedState'),
          throwsA(isA<FormatException>()),
        );
      }

      // 後端重送實況 202 允許 accepted／running／completed，並原樣保留 unit 與三個查詢命令。
      for (final validState in ['accepted', 'running', 'completed']) {
        core.lifecycleResponse = {
          'operationId': 'op-$validState',
          'state': validState,
          'action': 'stop',
          'recovery': 'ssh',
          'unit': 'tap-prod-maint-abcd1234.service',
          'statusCommand': 'systemctl status tap-prod-maint-abcd1234.service',
          'journalCommand': 'journalctl -u tap-prod-maint-abcd1234.service',
          'receiptCommand': "cat -- '/var/lib/tap-code/service-operations/abcd/state'",
        };
        final r = await manager.submitLifecycle(
          ServiceAction.stop,
          confirmationId: 'c1',
          requestId: 'req-valid-$validState',
        );
        expect(r.state, validState);
        expect(r.unit, 'tap-prod-maint-abcd1234.service');
        expect(r.statusCommand, 'systemctl status tap-prod-maint-abcd1234.service');
        expect(r.journalCommand, 'journalctl -u tap-prod-maint-abcd1234.service');
        expect(r.receiptCommand, "cat -- '/var/lib/tap-code/service-operations/abcd/state'");
      }
      core.lifecycleResponseRaw = false;

      // 429 confirmation_limit 屬於確定未執行。
      expect(
        isLifecycleSubmitDefiniteFailure(
          const ApiError('待确认请求过多，请稍后重试。', 429, {'code': ServiceErrorCode.confirmationLimit}),
        ),
        isTrue,
      );

      // startCommand 原樣解析、系統級舊後端註明 root、停止未收到回應時改用 systemctl status（卸載不提供）。
      final impactWithStart = ServiceImpact.fromJson({
        'backendId': 'A',
        'instance': 'tap-prod',
        'action': 'stop',
        'runningSessions': 1,
        'heldSessions': 1,
        'unheldSessions': 0,
        'retainData': true,
        'confirmationId': 'c1',
        'expiresAt': 1796715090000,
        'startCommand': 'sudo systemctl start tap-prod.service',
      });
      expect(impactWithStart.startCommand, 'sudo systemctl start tap-prod.service');

      const sysFallback = ServiceLifecycleRecord(
        action: ServiceAction.stop,
        targetLabel: '生产机',
        backendId: 'A',
        instance: 'tap-prod',
        requestId: 'req-sys-1',
        outcome: LifecycleSubmitOutcome.responseLost,
        systemScope: true,
      );
      expect(sysFallback.effectiveStartCommand, 'sudo systemctl start tap-prod.service');
      expect(sysFallback.recoveryInstruction, '停止后请在服务器上执行以下命令重新启动：');
      expect(sysFallback.fallbackStopStatusCommand, 'sudo systemctl status tap-prod.service');

      const userFallback = ServiceLifecycleRecord(
        action: ServiceAction.stop,
        targetLabel: '个人机',
        backendId: 'A',
        instance: 'tap-prod',
        requestId: 'req-user-fallback',
        outcome: LifecycleSubmitOutcome.responseLost,
        systemScope: false,
      );
      expect(userFallback.effectiveStartCommand, 'systemctl --user start tap-prod.service');
      expect(userFallback.recoveryInstruction, '停止后请在服务器上执行以下命令重新启动：');
      expect(userFallback.fallbackStopStatusCommand, 'systemctl --user status tap-prod.service');

      const sysExplicit = ServiceLifecycleRecord(
        action: ServiceAction.stop,
        targetLabel: '生产机',
        backendId: 'A',
        instance: 'tap-prod',
        requestId: 'req-sys-2',
        outcome: LifecycleSubmitOutcome.responseLost,
        startCommand: 'sudo systemctl start tap-prod.service',
      );
      expect(sysExplicit.effectiveStartCommand, 'sudo systemctl start tap-prod.service');
      expect(sysExplicit.fallbackStopStatusCommand, 'sudo systemctl status tap-prod.service');

      const userExplicit = ServiceLifecycleRecord(
        action: ServiceAction.stop,
        targetLabel: '个人机',
        backendId: 'A',
        instance: 'tap-prod',
        requestId: 'req-user-1',
        outcome: LifecycleSubmitOutcome.responseLost,
        startCommand: 'systemctl --user start tap-prod.service',
      );
      expect(userExplicit.effectiveStartCommand, 'systemctl --user start tap-prod.service');
      expect(userExplicit.fallbackStopStatusCommand, 'systemctl --user status tap-prod.service');

      const uninstallLost = ServiceLifecycleRecord(
        action: ServiceAction.uninstall,
        targetLabel: '生产机',
        backendId: 'A',
        instance: 'tap-prod',
        requestId: 'req-un-lost',
        outcome: LifecycleSubmitOutcome.responseLost,
      );
      expect(uninstallLost.fallbackStopStatusCommand, isNull);

      // 共用儲存鍵在網頁根路徑與部署子路徑下保持一致。
      expect(
        serviceLifecycleStorageKeyForApi(
          Api('https://core.example', 't', '/api/v1'),
          backendId: 'b1',
          webAppOverride: true,
          pageUriOverride: Uri.parse('https://core.example/tap/index.html'),
        ),
        'https://core.example/tap/api/v1|b1',
      );

      // ServiceLifecycleRecord 持久化不存 confirmationId；未收到 202 的紀錄還原為 restoredUnknown。
      final saved = const ServiceLifecycleRecord(
        action: ServiceAction.stop,
        targetLabel: '生产机',
        backendId: 'A',
        instance: 'tap-prod',
        requestId: 'req-save-1',
        outcome: LifecycleSubmitOutcome.submitting,
        bootedAtBefore: 1000,
        confirmationId: 'secret-conf',
      ).toJson();
      expect(saved.containsKey('confirmationId'), isFalse);
      final restored = ServiceLifecycleRecord.fromJson(saved)!;
      expect(restored.outcome, LifecycleSubmitOutcome.responseLost);
      expect(restored.restoredUnknown, isTrue);
      expect(restored.statusTitle, '停止结果未知，请通过 SSH 确认结果');
      expect(restored.confirmationId, isNull);
      expect(restored.bootedAtBefore, 1000);
      expect(restored.recoveredAt(1000), isFalse);
      expect(restored.recoveredAt(2000), isTrue);

      final savedAccepted = const ServiceLifecycleRecord(
        action: ServiceAction.stop,
        targetLabel: '生产机',
        backendId: 'A',
        instance: 'tap-prod',
        requestId: 'req-save-2',
        outcome: LifecycleSubmitOutcome.accepted,
        operationId: 'op-2',
        receiptState: 'running',
        unit: 'tap-prod-maint-1234.service',
        startCommand: 'sudo systemctl start tap-prod.service',
        statusCommand: 'sudo systemctl status tap-prod-maint-1234.service',
        journalCommand: 'sudo journalctl -u tap-prod-maint-1234.service',
        receiptCommand: "sudo cat -- '/var/lib/tap-code/service-operations/1234/state'",
      ).toJson();
      final restoredAccepted = ServiceLifecycleRecord.fromJson(savedAccepted)!;
      expect(restoredAccepted.outcome, LifecycleSubmitOutcome.accepted);
      expect(restoredAccepted.restoredUnknown, isFalse);
      expect(restoredAccepted.receiptState, 'running');
      expect(restoredAccepted.unit, 'tap-prod-maint-1234.service');
      expect(restoredAccepted.startCommand, 'sudo systemctl start tap-prod.service');
      expect(restoredAccepted.statusCommand, 'sudo systemctl status tap-prod-maint-1234.service');
      expect(restoredAccepted.journalCommand, 'sudo journalctl -u tap-prod-maint-1234.service');
      expect(restoredAccepted.receiptCommand, "sudo cat -- '/var/lib/tap-code/service-operations/1234/state'");
      expect(restoredAccepted.statusTitle, '执行内核已开始处理停止请求，请通过 SSH 确认结果');

      final completedRecord = restoredAccepted.withOutcome(
        LifecycleSubmitOutcome.accepted,
        receipt: const ServiceOperationReceipt(
          operationId: 'op-2',
          state: 'completed',
          action: 'stop',
          recovery: 'ssh',
        ),
      );
      expect(completedRecord.statusTitle, '执行内核已开始处理停止请求，请通过 SSH 确认结果');
    });
  });
}
