// 搬自 web/src/agentHooks.test.ts（同樣的預期值），另加總覽那一列要不要標出來（AgentDetail.tsx 的 hookWarn）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/agent_hooks.dart';

AgentHook hook(String id, {String? since, bool enabled = true, bool? supported = true, bool? trusted}) =>
    AgentHook(id: id, event: id, title: id, since: since, enabled: enabled, supported: supported, trusted: trusted);

Map<String, dynamic> _json(AgentHook hook) => {
  'id': hook.id,
  'event': hook.event,
  'title': hook.title,
  'purpose': '',
  'without': '',
  'since': hook.since,
  'enabled': hook.enabled,
  'supported': hook.supported,
  'trusted': hook.trusted,
};

Map<String, dynamic> data(List<AgentHook> items) => {'version': '2.1.310', 'hooks': items.map(_json).toList()};

Session session(String id, [Map<String, Object?> fields = const {}]) => Session.fromJson({
  'id': id,
  'projectId': 'p',
  'title': id,
  'agent': 'claude',
  'createdAt': 1,
  'status': 'running',
  ...fields,
});

List<String> ids(List<AgentHook> hooks) => [for (final hook in hooks) hook.id];

void main() {
  final hooks = [hook('approvals'), hook('display', since: '2.1.152'), hook('statusline', enabled: false)];

  test('新開的會話只加開著、這一版 CLI 也加得上的', () {
    expect(ids(expectedHooks(hooks)), ['approvals', 'display']);
    final old = [hook('approvals'), hook('display', since: '2.1.152', supported: false)];
    expect(ids(expectedHooks(old)), ['approvals']);
    // 不知道版本：照舊加上。
    expect(expectedHooks([hook('display', supported: null)]), hasLength(1));
  });

  test('列出執行中的會話少了哪幾個、多了哪幾個', () {
    // 更新前開的會話沒有提問前的說明，關掉的額度還掛著。
    final drift = hookDrift(['statusline', 'approvals'], hooks);
    expect(ids(drift.missing), ['display']);
    expect(ids(drift.extra), ['statusline']);
    final same = hookDrift(['approvals', 'display'], hooks);
    expect(same.missing, isEmpty);
    expect(same.extra, isEmpty);
    // 不知道它啟動時加了什麼：不列。
    final unknown = hookDrift(null, hooks);
    expect(unknown.missing, isEmpty);
    expect(unknown.extra, isEmpty);
  });

  test('總覽那一列寫開了幾個', () {
    expect(hooksSummary(data([hook('a'), hook('b')])), '2 个 · 全部开启');
    expect(hooksSummary(data(hooks)), '开启 2 个，共 3 个');
    expect(hooksSummary(data([hook('a', enabled: false)])), '1 个 · 全部关闭');
    expect(hooksSummary(data([])), '');
  });

  test('版本那一行寫要哪一版、本機加不加得上', () {
    final display = hook('display', since: '2.1.152');
    expect(versionText(display, '2.1.310', 'Claude Code'), '需要 Claude Code 2.1.152 或更新版本 · 本机 v2.1.310');
    expect(
      versionText(hook('display', since: '2.1.152', supported: false), '2.1.100', 'Claude Code'),
      '需要 Claude Code 2.1.152 或更新版本，本机 v2.1.100 尚不支持，更新后加上',
    );
    expect(versionText(display, null, 'Claude Code'), '需要 Claude Code 2.1.152 或更新版本');
    expect(versionText(hook('approvals'), '2.1.310', 'Claude Code'), '');
  });

  test('總覽那一列標出來：有執行中的會話還沒加上、或開著的還沒被信任', () {
    final all = data(hooks);
    // 都加上了、只多了已關掉的：不標。
    expect(
      hooksWarn(all, [
        session('a', {
          'hooks': ['approvals', 'display', 'statusline'],
        }),
      ], 'claude'),
      isFalse,
    );
    // 少了一個。
    expect(
      hooksWarn(all, [
        session('a', {
          'hooks': ['approvals'],
        }),
      ], 'claude'),
      isTrue,
    );
    // 已結束、附屬終端、隱藏的、別的 CLI 的、不知道啟動時加了什麼的都不算。
    expect(
      hooksWarn(all, [
        session('a', {'hooks': <String>[], 'status': 'exited'}),
        session('b', {'hooks': <String>[], 'parent': 'a'}),
        session('c', {'hooks': <String>[], 'hiddenAt': 5}),
        session('d', {'hooks': <String>[], 'agent': 'codex'}),
        session('e'),
      ], 'claude'),
      isFalse,
    );
    // Codex：開著的還沒信任。
    expect(hooksWarn(data([hook('stop', trusted: false)]), const [], 'codex'), isTrue);
    expect(hooksWarn(data([hook('stop', trusted: false, enabled: false)]), const [], 'codex'), isFalse);
    expect(hooksWarn(data([hook('stop', trusted: true)]), const [], 'codex'), isFalse);
  });
}
