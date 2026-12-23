// 執行機器上找不到程序時的安裝（web/src/AgentInstall.tsx 的 InstallSection）。自己帶上外距（上面 22）。選安裝方式
// （Claude Code 有官方的安裝程式與 npm），列出必備的元件；npm 缺 Node.js 或太舊時問要不要讓 Tap-Code 下載官方的 LTS
// （按了才下載）。安裝在背景跑，裝好了重新讀 CLI 清單，總覽換成平常的樣子（版本、設定）。樣式照 agents.css 的
// `.agent-install`；數字照 app/tool/spec/agent-sub3.mjs 的 install 情境量的。寫字的規則在 lib/logic/agent_install.dart。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../logic/agent_install.dart';
import '../../state/workspace.dart' show ServerSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import 'agent_bits.dart';
import 'agent_scope.dart';
import 'parts.dart';

class InstallSection extends StatefulWidget {
  const InstallSection({super.key, required this.scope});

  final AgentScope scope;

  @override
  State<InstallSection> createState() => _InstallSectionState();
}

class _InstallSectionState extends State<InstallSection> {
  AgentScope get scope => widget.scope;

  InstallPlan? _plan;
  var _loading = true;
  String? _planError;

  /// 選的安裝方式；沒選過照預設的（第一個能用的）。
  InstallMethod? _picked;

  var _starting = false;
  var _nodeStarting = false;
  String? _startError;
  String? _nodeError;

  /// 安裝、下載 Node.js 在跑的時候每 1.5 秒問一次（舊後端降級；支援 wsAgentJobs 時改由事件連線推送）。
  Timer? _poll;
  ServerSpace? _watchedSpace;

  /// 已經照它重讀過狀態與 CLI 清單的那一次安裝（做完的時刻）。
  int? _installed;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _unsubscribeJobs();
    _poll?.cancel();
    super.dispose();
  }

  void _subscribeJobs(ServerSpace space) {
    if (_watchedSpace == space) return;
    _unsubscribeJobs();
    _watchedSpace = space;
    space.listen(_onJobEvent);
    space.onReady(_resubscribeJobs);
    space.send(const {'type': 'agent-jobs', 'on': true});
  }

  void _resubscribeJobs() {
    _watchedSpace?.send(const {'type': 'agent-jobs', 'on': true});
  }

  void _unsubscribeJobs() {
    final space = _watchedSpace;
    if (space == null) return;
    _watchedSpace = null;
    space.unlisten(_onJobEvent);
    space.offReady(_resubscribeJobs);
    space.send(const {'type': 'agent-jobs', 'on': false});
  }

  void _onJobEvent(Map<String, dynamic> message) {
    if (!mounted || message['type'] != 'agent-jobs' || message['jobs'] is! Map) return;
    final current = _plan;
    if (current == null) return;
    final jobs = message['jobs'] as Map;
    final rawJob = jobs[scope.id];
    final rawNode = jobs['@node'];
    final nextJob = rawJob is Map ? InstallJob.fromJson(rawJob.cast<String, dynamic>()) : current.job;
    final nextNode = rawNode is Map ? InstallJob.fromJson(rawNode.cast<String, dynamic>()) : current.nodeJob;
    final updated = InstallPlan(
      available: current.available,
      methods: current.methods,
      nodeOffer: current.nodeOffer,
      job: nextJob,
      nodeJob: nextNode,
    );
    final stillBusy = (updated.job?.running ?? false) || (updated.nodeJob?.running ?? false);
    setState(() => _put(updated));
    if (!stillBusy) {
      unawaited(_load());
    }
  }

  Future<void> _load() async {
    try {
      _put(InstallPlan.fromJson(await scope.api.get<Map<String, dynamic>>('${scope.path}/install')));
      _planError = null;
    } on Object catch (error) {
      _planError = '$error';
    }
    if (mounted) setState(() => _loading = false);
  }

  void _put(InstallPlan plan) {
    if (!mounted) return;
    _plan = plan;
    final busy = (plan.job?.running ?? false) || (plan.nodeJob?.running ?? false);
    final space = scope.space;
    if (busy) {
      if (space != null && space.wsAgentJobs) {
        _poll?.cancel();
        _poll = null;
        _subscribeJobs(space);
      } else {
        _poll ??= Timer.periodic(const Duration(milliseconds: 1500), (_) => unawaited(_load()));
      }
    } else {
      _unsubscribeJobs();
      _poll?.cancel();
      _poll = null;
    }
    // 裝好了：版本那一格先照安裝的結果寫版本（後端重新問版本、登入狀態要一會兒，不先寫「读不出装着的版本」），再重新讀
    // 狀態與 CLI 清單（找得到程序之後總覽換成平常的樣子）。
    final job = plan.job;
    final installed = job?.ok == true ? job!.finishedAt : null;
    if (installed != null && installed != _installed) {
      _installed = installed;
      final old = scope.status ?? const <String, dynamic>{};
      scope.setStatus({'updatable': false, ...old, 'available': true, 'version': job!.after ?? old['version']});
      unawaited(scope.loadStatus());
      unawaited(scope.controller.loadInfo(scope.server));
    }
  }

  Future<void> _start(InstallMethod method) async {
    setState(() {
      _starting = true;
      _startError = null;
    });
    try {
      _put(
        InstallPlan.fromJson(await scope.api.post<Map<String, dynamic>>('${scope.path}/install', {'method': method})),
      );
    } on Object catch (error) {
      _startError = '$error';
    }
    if (mounted) setState(() => _starting = false);
  }

  Future<void> _node() async {
    setState(() {
      _nodeStarting = true;
      _nodeError = null;
    });
    try {
      await scope.api.post<Map<String, dynamic>>('/system/node');
      await _load();
    } on Object catch (error) {
      _nodeError = '$error';
    }
    if (mounted) setState(() => _nodeStarting = false);
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final name = scope.name;
    Widget section(Widget child) => Padding(
      padding: EdgeInsets.only(top: 22 * k),
      child: SettingsSection(title: '安装', card: false, children: [child]),
    );
    if (_loading) {
      return section(
        Padding(
          padding: EdgeInsets.symmetric(horizontal: (setX + 1) * k),
          child: const LoadingLine('正在检查执行机器…'),
        ),
      );
    }
    final plan = _plan;
    if (plan == null || plan.methods.isEmpty) return const SizedBox.shrink();
    final method = _picked ?? defaultMethod(plan);
    final way = plan.methods.where((item) => item.method == method).firstOrNull ?? plan.methods.first;
    final job = plan.job;
    final nodeJob = plan.nodeJob;
    final running = (job?.running ?? false) || _starting;
    final downloading = (nodeJob?.running ?? false) || _nodeStarting;
    final missingNode = nodeShort(way);
    final error = _startError ?? _nodeError ?? _planError;
    final scriptReady = plan.methods.any((item) => item.method == 'script' && item.ready);
    return section(
      AgentBox(
        gap: 10,
        children: [
          Text(
            '执行机器上未找到 $name，可以在此安装。',
            style: uSans(13.5, weight: FontWeight.w600, color: c.fg),
          ),
          if (plan.methods.length > 1)
            SettingsSeg<InstallMethod>(
              label: '安装方式',
              value: way.method,
              stretch: true,
              options: [for (final item in plan.methods) (item.method, methodLabel(item.method))],
              onChanged: (next) => setState(() => _picked = next),
            ),
          Text(methodNote(way, name), style: uSans(12.5, color: c.fg2)),
          Semantics(
            container: true,
            label: '必备组件',
            explicitChildNodes: true,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 4 * k,
              children: [for (final item in way.requirements) _Requirement(item)],
            ),
          ),
          if (missingNode != null)
            Container(
              padding: EdgeInsets.symmetric(vertical: 10 * k, horizontal: 12 * k),
              decoration: BoxDecoration(
                color: c.warningSoft,
                border: Border.all(color: mix(c.warning, 0.35, const Color(0x00000000)), width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 6 * k,
                children: [
                  Text(nodeQuestion(missingNode, plan.nodeOffer), style: uSans(13, color: c.fg)),
                  Text(
                    '从 Node.js 官网下载并核对校验码，保存在 Tap-Code 的数据目录，不影响系统原有的 Node.js；之后以 npm 安装的 CLI 也安装在其中。'
                    '${scriptReady ? '也可以改用官方安装程序，不需要 Node.js。' : ''}',
                    style: uSans(12, color: c.mutedFg),
                  ),
                  if (downloading)
                    LoadingLine(nodeJob?.output ?? '正在下载 Node.js…', live: true)
                  else
                    TapButton(
                      label: '下载 Node.js${plan.nodeOffer != null ? ' ${plan.nodeOffer}' : ''}',
                      icon: TapIcon.download,
                      iconSize: 15,
                      gap: 6,
                      onPressed: _node,
                    ),
                  if (!downloading && nodeJob?.ok == false)
                    FailedOutput(summary: 'Node.js 下载未成功，展开查看原因', output: nodeJob!.output ?? '没有输出'),
                ],
              ),
            ),
          if (missingNode == null && !downloading && nodeJob?.ok == true && way.method == 'npm')
            OkNote('已安装 Node.js ${nodeJob!.after ?? ''}，以 npm 安装时使用它。'),
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8 * k,
            runSpacing: 4 * k,
            children: [
              Text('将执行', style: uSans(12, color: c.mutedFg)),
              Container(
                padding: EdgeInsets.symmetric(vertical: 2 * k, horizontal: 6 * k),
                decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
                child: Text(way.command, style: uMono(12, color: c.fg2)),
              ),
            ],
          ),
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 12 * k,
            runSpacing: 8 * k,
            children: [
              TapButton(
                label: running ? '正在安装…' : '安装 $name',
                icon: TapIcon.download,
                iconSize: 15,
                gap: 6,
                primary: true,
                spin: running,
                onPressed: !way.ready || running || downloading ? null : () => _start(way.method),
              ),
              if (running) Text('可能需要几分钟，可以先离开此页面。', style: uSans(12, color: c.mutedFg)),
            ],
          ),
          if (!running && job?.ok == true) OkNote('已安装 $name${job!.after != null ? ' ${job.after}' : ''}。'),
          if (!running && job?.ok == false) FailedOutput(summary: '安装未成功，展开查看输出', output: job!.output ?? '没有输出'),
          if (error != null) FailedLine(error),
        ],
      ),
    );
  }
}

/// 必備元件的一行：打勾的綠色、缺的整行紅色，後面是找到的位置。
class _Requirement extends StatelessWidget {
  const _Requirement(this.item);

  final InstallRequirement item;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final text = requirementText(item);
    return Semantics(
      label: [text, ?item.path].join(' '),
      excludeSemantics: true,
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 6 * k,
        runSpacing: 2 * k,
        children: [
          TapIconView(
            item.ok ? TapIcon.circleCheck : TapIcon.circleX,
            size: 14 * k,
            color: item.ok ? c.success : c.destructive,
          ),
          Text(text, style: uSans(12.5, color: item.ok ? c.fg : c.destructive)),
          if (item.path != null) Text(item.path!, style: uMono(11.5, color: c.mutedFg)),
        ],
      ),
    );
  }
}
