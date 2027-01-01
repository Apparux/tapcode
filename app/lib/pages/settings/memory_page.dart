// 設定 → 执行内核 →「内存管理」頁：
// 1. 頂端入口「这些设置如何起作用」，點開推入完整白話說明頁（電腦於右側欄切換，手機自右側滑入整頁）。
// 2. 「内存保护」段（自「执行机器」搬移，接 `GET/PATCH /api/v1/system/memory-guard`，附各項白話說明與本機換算，不暴露 PSI 等術語）。
// 3. 「成员内存上限」段（接 `GET/PUT /api/v1/system/member-limits`，涵蓋成員合計上限、每人上限、成員置換上限、喚醒門檻、最多同時醒著的成員數）。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../api/api.dart' show Api;
import '../../logic/machine.dart';
import '../../state/member_limits.dart';
import '../../state/workspace.dart' show ServerSpace;
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/agent_pages.dart' show SaveState, StatusLine;
import '../../ui/controls.dart';
import '../../ui/cursor_blink.dart';
import '../../ui/form.dart' show cssPx, hitOf;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/metric_cards.dart' show MetricPill, MetricTone, metricTabular;
import 'parts.dart';
import 'settings.dart';

/// 設定的「内存管理」主頁。
class MemoryPage extends StatefulWidget {
  const MemoryPage({super.key});

  @override
  State<MemoryPage> createState() => _MemoryPageState();
}

class _MemoryPageState extends State<MemoryPage> {
  double? _guardTotalBytes;
  int? _limitsTotalBytes;
  String? _limitsCapability;
  bool _limitsWakeCheck = false;
  String? _limitsReason;

  double? _resolvedTotalBytes(ServerSpace? space) {
    if (_limitsTotalBytes != null && _limitsTotalBytes! > 0) {
      return _limitsTotalBytes!.toDouble();
    }
    if (_guardTotalBytes != null && _guardTotalBytes! > 0) {
      return _guardTotalBytes;
    }
    final machineJson = space?.machine.value;
    if (machineJson != null) {
      final summary = MachineSummary.fromJson(machineJson);
      final total = summary.memory?.total;
      if (total != null && total > 0) return total;
    }
    return null;
  }

  String? _resolvedLimitsCapability(Map<String, dynamic>? capabilities) {
    if (_limitsCapability != null) return _limitsCapability;
    final raw = capabilities?['memberLimits'];
    if (raw is String && raw.isNotEmpty) return raw;
    if (raw == true) return 'none';
    return null;
  }

  void _openHowItWorks(
    BuildContext context, {
    required double? totalBytes,
    required String? memberLimitsCapability,
    required bool wakeCheckEnabled,
    required String? memberLimitsReason,
  }) {
    unawaited(
      openLevel(
        context,
        title: '这些设置如何起作用',
        back: '内存管理',
        builder: (_) => MemoryHowItWorksPage(
          totalBytes: totalBytes,
          memberLimitsCapability: memberLimitsCapability,
          wakeCheckEnabled: wakeCheckEnabled,
          memberLimitsReason: memberLimitsReason,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.of(context);
    final info = controller.scopedInfo!;
    final space = controller.spaceFor(controller.viewed);
    final totalBytes = _resolvedTotalBytes(space);
    final hasGuard = info.hasMemoryGuard;
    final hasLimits = supportsMemberLimits(info.capabilities);
    final limitsCapability = hasLimits ? _resolvedLimitsCapability(info.capabilities) : null;
    final wakeCheckEnabled = hasLimits && _limitsWakeCheck;
    final limitsReason = hasLimits && limitsCapability == 'none' ? _limitsReason : null;

    return SettingsSections(
      children: [
        SettingAnchor(
          ids: const {'memory-how'},
          child: SettingsSection(
            children: [
              SettingsEntry(
                icon: TapIcon.info,
                title: '这些设置如何起作用',
                meta: const ['何时介入、会结束哪些程序、不会影响什么，以及本机数字示例'],
                onTap: () => _openHowItWorks(
                  context,
                  totalBytes: totalBytes,
                  memberLimitsCapability: limitsCapability,
                  wakeCheckEnabled: wakeCheckEnabled,
                  memberLimitsReason: limitsReason,
                ),
              ),
            ],
          ),
        ),
        SettingAnchor(
          ids: const {'memory-guard'},
          child: hasGuard
              ? MemoryGuardSection(
                  fallbackTotalBytes: totalBytes,
                  onTotalBytes: (bytes) {
                    if (bytes != null && bytes > 0 && _guardTotalBytes != bytes) {
                      WidgetsBinding.instance.addPostFrameCallback((_) {
                        if (mounted) setState(() => _guardTotalBytes = bytes);
                      });
                    }
                  },
                )
              : const SettingsSection(
                  title: '内存保护',
                  icon: TapIcon.shieldOff,
                  children: [SettingRow(title: '内存保护', note: '当前执行内核不支持内存保护设置，更新执行内核后可用。')],
                ),
        ),
        SettingAnchor(
          ids: const {'member-limits'},
          child: MemberLimitsSection(
            supportedByInfo: hasLimits,
            fallbackTotalBytes: totalBytes?.round(),
            onTotalBytes: (bytes) {
              if (bytes != null && bytes > 0 && _limitsTotalBytes != bytes) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted) setState(() => _limitsTotalBytes = bytes);
                });
              }
            },
            onCapability: (capability) {
              if (capability != null && _limitsCapability != capability) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted) setState(() => _limitsCapability = capability);
                });
              }
            },
            onView: (view) {
              if (view == null) return;
              if (_limitsCapability != view.capability ||
                  _limitsWakeCheck != view.wakeCheck ||
                  _limitsReason != view.reason) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted) {
                    setState(() {
                      _limitsCapability = view.capability;
                      _limitsWakeCheck = view.wakeCheck;
                      _limitsReason = view.reason;
                    });
                  }
                });
              }
            },
          ),
        ),
      ],
    );
  }
}

/// 「这些设置如何起作用」完整白話說明頁（手機自右側滑入整頁、電腦於設定右欄呈現）。
class MemoryHowItWorksPage extends StatelessWidget {
  const MemoryHowItWorksPage({
    super.key,
    this.totalBytes,
    this.memberLimitsCapability = 'none',
    this.wakeCheckEnabled = false,
    this.memberLimitsReason,
  });

  /// 本機總記憶體位元組數；尚無即時讀數時以 5.8 GB 主機作為換算示例。
  final double? totalBytes;

  /// 執行內核目前的成員記憶體上限能力：`cgroup`（核心級限制）、`poll`（定時檢查）、`none`（未限制運行期記憶體）或 `null`（舊版不支援）。
  final String? memberLimitsCapability;

  /// 執行內核是否在喚醒成員前檢查可用記憶體與同時醒著的人數（與 [memberLimitsCapability] 獨立；舊版無欄位時為 false）。
  final bool wakeCheckEnabled;

  /// [memberLimitsCapability] 為 `none` 時未啟用運行期限制的原因（簡體中文，無則為 null）。
  final String? memberLimitsReason;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final hasRealTotal = totalBytes != null && totalBytes! > 0;
    // 尚無本機即時讀數時採用 5.8 GiB（6227702579 bytes）作為示例主機。
    final exampleTotal = hasRealTotal ? totalBytes!.round() : (5.8 * 1024 * 1024 * 1024).round();
    final totalLabel = memoryText(exampleTotal.toDouble());
    final hostPrefix = hasRealTotal ? '本机总内存 $totalLabel' : '以总内存 $totalLabel 的主机为例';

    final cap = memberLimitsCapability;
    final limitsActive = cap == 'cgroup' || cap == 'poll';
    final limitsCgroup = cap == 'cgroup';
    final limitsPoll = cap == 'poll';
    final limitsUnsupported = cap == null;
    final wakeActive = !limitsUnsupported && wakeCheckEnabled;
    final trimmedReason = memberLimitsReason?.trim();
    final reasonClause = !limitsActive && !limitsUnsupported && trimmedReason != null && trimmedReason.isNotEmpty
        ? '（原因：$trimmedReason）'
        : '';

    // 依預設記憶體保護參數（8%、上限 1024 MB）與成員上限預設自動算法計算示例數字。
    final guardL = memoryGuardEffectiveThresholdBytes(exampleTotal.toDouble(), const MemoryGuardThresholds())!;
    final guardCritical = guardL / 2;
    final guardDouble = guardL * 2;
    final autoMembers = autoMembersMemoryBytes(exampleTotal);
    final autoMember = autoMemberMemoryBytes(exampleTotal);
    final autoWake = autoWakeAvailableBytes(autoMember);

    final bodyStyle = TapText.sans(12.2, height: 19.2, color: c.fg2);
    final strongStyle = TapText.sans(12.4, height: 19.2, weight: FontWeight.w600, color: c.fg);

    Widget block(String heading, List<String> paragraphs) => Padding(
      padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 11 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 6 * k,
        children: [
          Text(heading, style: strongStyle),
          for (final text in paragraphs) Text(text, style: bodyStyle),
        ],
      ),
    );

    final String statusOverview;
    if (limitsUnsupported) {
      statusOverview = '当前状态：当前执行内核不支持成员内存上限与唤醒前检查设置，现阶段整机内存保护仅依靠下方的「内存保护」。更新至支持该机制的版本后，按以下两部分工作：';
    } else if (limitsActive && wakeActive) {
      statusOverview = '当前状态：唤醒前检查与运行期成员内存上限均已生效。';
    } else if (!limitsActive && wakeActive) {
      statusOverview = '当前状态：唤醒前检查已生效；运行期成员内存上限未生效$reasonClause（当前仅保存上限设置，不会限制运行中成员的内存，运行期兜底请配合下方的「内存保护」）。';
    } else if (limitsActive && !wakeActive) {
      statusOverview = '当前状态：运行期成员内存上限已生效；唤醒前检查未生效（启动或唤醒成员前不检查可用内存或运行人数）。';
    } else {
      statusOverview = '当前状态：当前执行内核仅保存设置$reasonClause，尚未按上限限制成员内存，也不在唤醒前检查可用内存或运行人数；现阶段整机内存保护请依靠下方的「内存保护」。';
    }

    final wakeLine = wakeActive
        ? '1. 唤醒前检查（已生效）：向休眠中的团队成员派发任务或发送消息前，先检查本机可用内存是否达到「唤醒门槛」，以及正在运行的成员数是否未达到「最多同时醒着的成员数」；不满足时任务保持排队等待资源，暂不启动该成员。'
        : '1. 唤醒前检查（未生效，启用后生效）：向休眠中的团队成员派发任务或发送消息前，先检查本机可用内存是否达到「唤醒门槛」，以及正在运行的成员数是否未达到「最多同时醒着的成员数」；不满足时任务保持排队等待资源，暂不启动该成员。';

    final runtimeLine = limitsActive
        ? (limitsPoll
              ? '2. 运行期上限（已生效 · 定时检查模式）：每 2 秒汇总各团队成员会话树的物理内存，连续 6 秒超过「每人上限」时结束该成员最大的非根工作子程序（反应慢数秒、不含置换与内存盘，无法拦截瞬间尖峰）。'
              : '2. 运行期上限（已生效 · 系统内核限制）：每位团队成员会话（含其会话保管程序、CLI 与启动的子程序）受「每人上限」与「成员置换上限」约束，所有团队成员合计受「成员合计上限」约束；单个成员超限时直接在该成员范围内处理。')
        : '2. 运行期上限（未生效$reasonClause，启用后生效）：每位团队成员会话（含其会话保管程序、CLI 与启动的子程序）受「每人上限」与「成员置换上限」约束，所有团队成员合计受「成员合计上限」约束。';

    final memberWhenLines = [statusOverview, wakeLine, runtimeLine];

    final String relationLead;
    if (limitsActive && wakeActive) {
      relationLead =
          '唤醒前检查在内存紧张时暂缓唤醒新成员，运行期成员内存上限在个别团队成员超量时先行拦截，通常不会让整机走到内存枯竭；内存保护负责在整机剩余内存不足（包括普通个人会话、统筹会话或多方占用叠加）时兜底。';
    } else if (!limitsActive && wakeActive) {
      relationLead =
          '当前唤醒前检查已生效，会在可用内存不足或运行成员达上限时暂缓唤醒新成员；但运行期成员内存上限未生效$reasonClause，已醒着的成员若超量占用内存不会被成员上限拦截，建议开启「内存保护」为整机运行期兜底。';
    } else if (limitsActive && !wakeActive) {
      relationLead = '当前运行期成员内存上限已生效，会在个别团队成员超量时先行拦截，但唤醒前检查未生效；内存保护负责在整机剩余内存不足（包括普通个人会话、统筹会话或多方占用叠加）时兜底。';
    } else {
      relationLead =
          '当前执行内核尚未启用运行期成员内存上限与唤醒前检查（${limitsUnsupported ? '当前版本不支持' : '仅保存设置$reasonClause'}），团队成员超量不会被成员上限拦截；如需防止整机内存耗尽，请开启「内存保护」。待启用后，由其在个别成员超量时先行拦截，再由内存保护为整机兜底。';
    }

    final relationLines = [
      relationLead,
      '内存保护每次结束程序后冷却 60 秒；10 分钟内最多自动结束 2 次，超出后转为仅发送提醒（5 分钟内最多提醒一次），待可用内存高于触发基准线的 2 倍且内存压力回落至门槛以下（系统无内存压力数据时仅看可用内存），连续满 30 秒后恢复自动结束预算。${limitsActive ? '任一机制释放内存后，另一方的触发条件随之解除，不会重复处理。' : '运行期成员内存上限启用后，任一机制释放内存都会使另一方的触发条件随之解除，不会重复处理。'}',
    ];

    final sections = SettingsSections(
      children: [
        SettingsSection(
          title: '两项机制何时介入',
          icon: TapIcon.clock,
          children: [
            block('成员内存上限（针对团队成员，局部先行拦截）', memberWhenLines),
            block('内存保护（针对整台机器，全局兜底）', const [
              '监控整台机器的可用内存与内存压力，覆盖所有普通会话与团队会话。默认关闭；开启后可选两种模式：',
              '• 仅提醒：按下方三个条件同样检测，达标时只记录事件并发送通知，不扫描也不结束任何程序，5 分钟内最多提醒一次。',
              '• 自动结束：满足以下任一条件时自动结束占用最多的会话工作子程序：',
              '1. 可用内存偏低：本机可用内存连续满「持续时间」（默认 15 秒）不高于触发基准线（按可用内存阈值比例算出的值与阈值上限两者取较小值）。',
              '2. 内存压力持续偏高：最近 10 秒内存压力达到「部分受阻」或「全部受阻」比例，且可用内存不高于触发基准线的 2 倍，连续满 10 秒。',
              '3. 可用内存危急：本机可用内存跌至触发基准线的一半以下，连续满 3 秒即紧急介入。',
            ]),
            block('两者的配合关系', relationLines),
          ],
        ),
        SettingsSection(
          title: '会结束什么，不会动什么',
          icon: TapIcon.shieldCheck,
          children: [
            block('会结束的程序', const [
              '• 内存保护（自动结束模式）：仅从能够确认归属于某个 Tap-Code 会话、由 CLI 工具实际启动的工作子程序（例如本地编译、测试、数据处理脚本、浏览器进程）中，选出当前占用物理内存最多且不少于 128 MB 的单个程序。先发送常规退出信号，3 秒后仍未退出且内存仍未恢复时再强制结束。无法确认归属的程序一律只提醒、不结束。',
              '• 成员内存上限 — 每人上限（启用后）：在系统内核限制模式下，超出每人上限时，系统内核直接结束该成员范围内当前占用内存最多的单个程序（通常是编译或浏览器等大子程序；若 CLI 本身是该成员占用最多的程序，无论是否还有其他子程序，CLI 都会被结束，任务暂停并通知统筹）。在定时检查模式下，连续 6 秒超限时仅结束该成员会话启动的最大工作子程序。',
              '• 成员内存上限 — 成员合计上限（启用系统内核限制后）：作为最后防线，所有团队成员合计超出此上限时，系统内核在所有成员中结束当前占用内存最多的程序——被结束的不一定是造成超额的那位成员（可能是另一位已用满内存的成员，多位同时冲高时可能都被结束）；日常保护主要依靠每人上限与唤醒前检查。',
            ]),
            block('绝不会动的程序与会话', const [
              '• 内存保护绝不结束：Tap-Code 执行内核（后端服务）、所有会话的会话保管程序、内存保护守护程序、各会话的 CLI 主程序、终端主 shell、CLI 的附加后台服务（如 MCP 服务器、语言服务器）、容器管理工具以及其他系统服务。',
              '• 成员内存上限绝不限制：Tap-Code 执行内核、团队统筹会话与非团队的普通会话及终端（含它们的会话保管程序）。团队成员自身的会话保管程序与该成员的 CLI、子程序同属该成员的上限范围，内存一并计入每人上限。',
            ]),
          ],
        ),
        SettingsSection(
          title: '数值调高或调低的后果',
          icon: TapIcon.slidersHorizontal,
          children: [
            block('内存保护各项数值', const [
              '• 可用内存阈值与阈值上限：调高会更早释放高占用工作程序，整机更安全，但正常的短期内存高峰更容易被打断；调低允许单个工作使用更多内存，但系统剩余缓冲变少，突发占满时可能来不及介入。',
              '• 内存压力（部分受阻／全部受阻）比例：调低比例会对内存等待与整机卡顿更敏感、更早介入（固定要求连续满 10 秒且可用内存不高于触发基准线的 2 倍），但也更容易在短暂读写波动时触发；调高比例只在明显卡顿时介入，但介入时间更晚。',
              '• 持续时间（仅用于「可用内存偏低」这一条件）：缩短秒数会让可用内存低于触发基准线时更快介入，但短暂的编译或加载尖峰更容易被结束；拉长秒数能容忍短期高峰，但持续占满时介入更晚。此项不影响「内存压力」条件（固定连续 10 秒）与「可用内存危急」条件（固定连续 3 秒）。',
            ]),
            block('成员内存上限各项数值', [
              '• 成员合计上限与每人上限：${limitsActive ? '当前运行期限制已生效，' : '当前运行期限制未生效（启用后生效${wakeActive ? '，但「唤醒门槛」设为自动时仍按每人上限的 75% 换算' : ''}），'}调低能阻止成员在本机执行重型编译或启动浏览器，迫使其改用远端编译机，但设得过低会导致正常 CLI 对话因占用达上限而中断；调高允许成员在本机执行更重的操作，但多位成员并行时更容易挤占后端与统筹的内存，且合计上限设得过紧可能波及其他已用满内存的成员。',
              '• 成员置换上限：${limitsCgroup ? '当前已生效，设为禁用（0 MB，推荐）时' : '当前未生效（启用系统内核限制并设为禁用 0 MB 时）'}，成员超限会立即结束超量程序，避免系统反复读写磁盘置换空间导致整机长时间失去响应；调高虽能承受更高峰值，但在内存较小的机器上容易引发整机卡顿。',
              '• 唤醒门槛与最多同时醒着的成员数：${wakeActive ? '当前唤醒前检查已生效，' : '当前唤醒前检查未生效（启用后生效），'}调高唤醒门槛或调低同时运行人数，能让新任务在内存紧张时排队等待，本机更平稳，但团队并发度降低；调低门槛或放宽人数可提升并发，但同时唤醒过多成员容易突破整机内存。',
            ]),
          ],
        ),
        SettingsSection(
          title: '本机数字换算示例',
          icon: TapIcon.gauge,
          children: [
            block('$hostPrefix，按默认推荐值换算', [
              '• 内存保护（默认阈值 8%、上限 1024 MB、持续 15 秒）：触发基准线约为 ${memoryText(guardL)}。可用内存低于 ${memoryText(guardL)} 连续 15 秒、低于 ${memoryText(guardDouble)} 且内存压力超标连续 10 秒，或跌破危急线 ${memoryText(guardCritical)} 连续 3 秒时触发保护。',
              '• 成员合计上限（自动按总内存 45%）：约为 ${memoryText(autoMembers.toDouble())}，其余约 ${memoryText((exampleTotal - autoMembers).toDouble())} 留给执行内核、统筹会话与操作系统${limitsCgroup ? '' : '（当前运行期内核限制未生效，启用后生效）'}。',
              '• 每人上限（自动按总内存 25%，限制在 1 GB 至 4 GB 之间）：约为 ${memoryText(autoMember.toDouble())}；成员置换上限默认为 0 MB（不使用磁盘换页）${limitsActive ? '' : '（当前运行期限制未生效，启用后生效）'}。',
              '• 唤醒门槛（自动按每人上限的 75%，至少 1 GB）：约为 ${memoryText(autoWake.toDouble())}。${wakeActive ? '当前已生效：本机可用内存低于 ${memoryText(autoWake.toDouble())} 时暂不唤醒新成员。' : '当前未生效：启用唤醒前检查后，本机可用内存低于 ${memoryText(autoWake.toDouble())} 时暂不唤醒新成员。'}',
            ]),
          ],
        ),
      ],
    );
    // 手機上由 pushLevel 推入整頁時外層無捲動容器，需包上 SettingsScroll；電腦右欄外層已有捲動容器。
    return SplitLevels.of(context) == null ? SettingsScroll(child: sections) : sections;
  }
}

/// 設定 → 内存管理 的「内存保护」區塊（`GET/PATCH /api/v1/system/memory-guard`）。
/// 同一時間只送一個 PATCH（序列排隊，回應一律更新 revision 並保護尚未送出的本地輸入），
/// 步進鈕短暫延遲合併保存，文字框於失焦或按 Enter 時保存；尚未生效時由事件與有限次重讀自動刷新。
class MemoryGuardSection extends StatefulWidget {
  const MemoryGuardSection({
    super.key,
    this.api,
    this.space,
    this.viewingRelay,
    this.now,
    this.fallbackTotalBytes,
    this.onTotalBytes,
    this.stepDebounce = const Duration(milliseconds: 350),
    this.pendingPollInterval = const Duration(seconds: 3),
    this.pendingPollLimit = 10,
  });

  final Api? api;
  final ServerSpace? space;
  final bool? viewingRelay;
  final DateTime? now;
  final double? fallbackTotalBytes;
  final ValueChanged<double?>? onTotalBytes;

  /// 步進鈕連點合併延遲（預設 350ms）。
  final Duration stepDebounce;

  /// 處於「保护尚未生效」時的背景重讀間隔（預設 3 秒）。
  final Duration pendingPollInterval;

  /// 處於「保护尚未生效」時的最大自動重讀次數（上限防無限輪詢）。
  final int pendingPollLimit;

  @override
  State<MemoryGuardSection> createState() => _MemoryGuardSectionState();
}

class _MemoryGuardSectionState extends State<MemoryGuardSection> {
  Api? _api;
  ServerSpace? _space;
  bool _viewingRelay = false;
  VoidCallback? _stopResources;

  MemoryGuardState? _state;
  MemoryGuardMode _mode = MemoryGuardMode.off;
  MemoryGuardThresholds _thresholds = const MemoryGuardThresholds();
  Map<String, String> _fieldErrors = const {};

  bool _loading = true;
  String? _readError;
  SaveState _saveState = SaveState.idle;
  String _saveText = '更改自动保存至本机设置';
  bool _conflict = false;
  bool _canRetry = false;

  int _sourceEpoch = 0;
  int _loadSeq = 0;
  bool _inFlight = false;
  bool _pendingSave = false;
  MemoryGuardMode? _inFlightMode;
  MemoryGuardThresholds? _inFlightThresholds;
  ({Api api, MemoryGuardMode mode, MemoryGuardThresholds thresholds})? _disposeFollowUp;

  Timer? _stepTimer;
  Timer? _pendingPollTimer;
  int _pendingPollCount = 0;

  late final _availablePercentCtl = TextEditingController();
  late final _capMibCtl = TextEditingController();
  late final _psiSomeCtl = TextEditingController();
  late final _psiFullCtl = TextEditingController();
  late final _durationCtl = TextEditingController();

  /// 退格暫時輸空的欄位鍵集合：編輯過程中不誤報「保存失败」，失焦時自動還原當前數值。
  final _emptyFields = <String>{};

  /// 關閉保護時預設折疊 5 組閾值，點擊後可展開調整。
  var _thresholdsExpandedWhenOff = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncSource();
  }

  @override
  void didUpdateWidget(covariant MemoryGuardSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.api != widget.api ||
        oldWidget.space != widget.space ||
        oldWidget.viewingRelay != widget.viewingRelay) {
      _syncSource();
    }
  }

  void _syncSource() {
    final scope = widget.api == null ? SettingsScope.of(context) : null;
    final nextApi = widget.api ?? scope!.scopedApi;
    final nextSpace = widget.space ?? scope?.spaceFor(scope.viewed);
    final relayAdmin = scope?.scopedInfo?.can('relayAdmin') ?? false;
    final nextRelay = (widget.viewingRelay ?? (scope?.viewingRelay ?? false)) && !relayAdmin;

    final apiChanged = _api != nextApi;
    final spaceChanged = _space != nextSpace;
    _api = nextApi;
    _viewingRelay = nextRelay;

    if (spaceChanged) {
      _stopResources?.call();
      _stopResources = null;
      _space?.machine.removeListener(_onSpaceChanged);
      _space?.memoryGuardIncidents.removeListener(_onSpaceChanged);
      _space?.memoryGuardState.removeListener(_onStateEvent);
      _space = nextSpace;
      _space?.machine.addListener(_onSpaceChanged);
      _space?.memoryGuardIncidents.addListener(_onSpaceChanged);
      _space?.memoryGuardState.addListener(_onStateEvent);
      _stopResources = _space?.watchMachine();
    }

    if (apiChanged) {
      // 切換伺服器時立即清空舊狀態與在途請求，避免誤用上一台伺服器的 revision。
      _sourceEpoch++;
      _stepTimer?.cancel();
      _stepTimer = null;
      _stopPendingPoll();
      _inFlight = false;
      _pendingSave = false;
      _inFlightMode = null;
      _inFlightThresholds = null;
      _disposeFollowUp = null;
      _state = null;
      _fieldErrors = const {};
      _conflict = false;
      _canRetry = false;
      _saveState = SaveState.idle;
      _saveText = '更改自动保存至本机设置';
      unawaited(_load());
    }
  }

  @override
  void dispose() {
    _flushOnDispose();
    _stepTimer?.cancel();
    _stopPendingPoll();
    _stopResources?.call();
    _space?.machine.removeListener(_onSpaceChanged);
    _space?.memoryGuardIncidents.removeListener(_onSpaceChanged);
    _space?.memoryGuardState.removeListener(_onStateEvent);
    _availablePercentCtl.dispose();
    _capMibCtl.dispose();
    _psiSomeCtl.dispose();
    _psiFullCtl.dispose();
    _durationCtl.dispose();
    super.dispose();
  }

  /// 離開頁面時若有已通過驗證但尚未保存的數字輸入或計時中的步進更改，送出最後一次 PATCH（不呼叫 setState）。
  void _flushOnDispose() {
    final api = _api;
    final state = _state;
    final hadPendingStep = _stepTimer?.isActive ?? false;
    _stepTimer?.cancel();
    _stepTimer = null;
    if (api == null || state == null || !_editable) return;
    if (_fieldErrors.isNotEmpty || validateMemoryGuardThresholds(_thresholds) != null) return;

    final mode = _mode;
    final thresholds = _thresholds;
    if (_inFlight) {
      if (hadPendingStep || _pendingSave || mode != _inFlightMode || thresholds != _inFlightThresholds) {
        _disposeFollowUp = (api: api, mode: mode, thresholds: thresholds);
      }
      return;
    }

    final dirty = hadPendingStep || _pendingSave || mode != state.requestedMode || thresholds != state.thresholds;
    if (!dirty) return;
    unawaited(
      api
          .patch<Map<String, dynamic>>('/system/memory-guard', {
            'revision': state.revision,
            'requestedMode': mode.wire,
            'thresholds': thresholds.toJson(),
          })
          .catchError((Object _) => const <String, dynamic>{}),
    );
  }

  void _onSpaceChanged() {
    if (mounted) setState(() {});
  }

  /// 收到 `/api/v1/events` 的 `memory-guard-state` 推送：套用最新生效狀態，不覆蓋未送出的本地輸入。
  void _onStateEvent() {
    final pushed = _space?.memoryGuardState.value;
    if (!mounted || pushed == null) return;
    final current = _state;
    if (current != null) {
      if (pushed.revision < current.revision) return;
      if (pushed.revision == current.revision &&
          current.effectiveRevision != null &&
          (pushed.effectiveRevision == null || pushed.effectiveRevision! < current.effectiveRevision!)) {
        return;
      }
    }
    final hasLocalEdits = _hasUnsavedLocalEdits(against: current);
    setState(() {
      _state = pushed;
      if (!hasLocalEdits && !_inFlight) {
        _mode = pushed.requestedMode;
        _thresholds = pushed.thresholds;
        _fieldErrors = const {};
        if (_saveState == SaveState.ok && !pushed.isPendingApply) {
          _saveText = '已保存';
        }
      }
    });
    widget.onTotalBytes?.call(pushed.sample?.totalBytes);
    if (!hasLocalEdits && !_inFlight) {
      _syncControllers(pushed.thresholds);
    }
    _syncPendingPoll(resetCount: false);
  }

  bool _hasUnsavedLocalEdits({MemoryGuardState? against}) {
    if (_pendingSave || (_stepTimer?.isActive ?? false) || _fieldErrors.isNotEmpty) return true;
    final base = against ?? _state;
    if (base == null) return false;
    return _mode != base.requestedMode || _thresholds != base.thresholds;
  }

  void _syncControllers(MemoryGuardThresholds t) {
    _setText(_availablePercentCtl, '${t.availablePercent}');
    _setText(_capMibCtl, '${t.capMib}');
    _setText(_psiSomeCtl, '${t.psiSomePercent}');
    _setText(_psiFullCtl, '${t.psiFullPercent}');
    _setText(_durationCtl, '${t.durationSec}');
  }

  void _setText(TextEditingController controller, String text) {
    if (controller.text == text) return;
    controller.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
  }

  void _stopPendingPoll() {
    _pendingPollTimer?.cancel();
    _pendingPollTimer = null;
  }

  /// 當設定已保存但守護程序尚未 ACK 時，啟動有限次自動重讀；一旦生效或達上限即停止。
  void _syncPendingPoll({required bool resetCount}) {
    if (resetCount) _pendingPollCount = 0;
    final state = _state;
    if (!mounted ||
        state == null ||
        !state.isPendingApply ||
        _inFlight ||
        _conflict ||
        widget.pendingPollLimit <= 0 ||
        _pendingPollCount >= widget.pendingPollLimit) {
      _stopPendingPoll();
      return;
    }
    if (_pendingPollTimer?.isActive ?? false) return;
    final epoch = _sourceEpoch;
    _pendingPollTimer = Timer(widget.pendingPollInterval, () {
      _pendingPollTimer = null;
      if (!mounted || epoch != _sourceEpoch) return;
      _pendingPollCount++;
      unawaited(_refreshStatusOnly(epoch));
    });
  }

  /// 僅重讀伺服器狀態以檢查是否已生效：絕不覆蓋使用者尚未送出的本地編輯。
  Future<void> _refreshStatusOnly(int epoch) async {
    final api = _api;
    if (api == null || _inFlight || epoch != _sourceEpoch) return;
    try {
      final json = await api.get<Map<String, dynamic>>('/system/memory-guard');
      if (!mounted || epoch != _sourceEpoch) return;
      final refreshed = MemoryGuardState.fromJson(json);
      final hasLocalEdits = _hasUnsavedLocalEdits();
      setState(() {
        _state = refreshed;
        if (!hasLocalEdits && !_inFlight) {
          _mode = refreshed.requestedMode;
          _thresholds = refreshed.thresholds;
          if (_saveState == SaveState.ok && !refreshed.isPendingApply) {
            _saveText = '已保存';
          }
        }
      });
      widget.onTotalBytes?.call(refreshed.sample?.totalBytes);
      if (!hasLocalEdits && !_inFlight) {
        _syncControllers(refreshed.thresholds);
      }
      _syncPendingPoll(resetCount: false);
    } catch (_) {
      // 背景重讀暫時失敗：若尚未達上限則安排下一次，否則停止不干擾操作。
      _syncPendingPoll(resetCount: false);
    }
  }

  Future<void> _load({bool userTriggered = false}) async {
    final api = _api;
    if (api == null) return;
    final epoch = _sourceEpoch;
    final seq = ++_loadSeq;
    _stepTimer?.cancel();
    _stepTimer = null;
    _stopPendingPoll();
    _pendingSave = false;
    if (mounted) {
      setState(() {
        _loading = true;
        _readError = null;
        _conflict = false;
        _canRetry = false;
      });
    }
    try {
      final json = await api.get<Map<String, dynamic>>('/system/memory-guard');
      if (!mounted || epoch != _sourceEpoch || seq != _loadSeq) return;
      final loaded = MemoryGuardState.fromJson(json);
      setState(() {
        _state = loaded;
        _mode = loaded.requestedMode;
        _thresholds = loaded.thresholds;
        _fieldErrors = const {};
        _loading = false;
        _readError = null;
        _conflict = false;
        _canRetry = false;
        _saveState = SaveState.idle;
        _saveText = '更改自动保存至本机设置';
      });
      widget.onTotalBytes?.call(loaded.sample?.totalBytes);
      _syncControllers(loaded.thresholds);
      _syncPendingPoll(resetCount: true);
    } catch (error) {
      if (!mounted || epoch != _sourceEpoch || seq != _loadSeq) return;
      setState(() {
        _loading = false;
        if (_state == null || userTriggered) {
          _readError = memoryGuardErrorMessage(error);
        }
      });
    }
  }

  bool get _editable {
    final state = _state;
    if (state == null || !state.supported) return false;
    if (_viewingRelay || !state.capabilities.writable) return false;
    return true;
  }

  Map<String, String> _plainFieldErrors(MemoryGuardThresholds next) {
    final raw = validateMemoryGuardThresholdFields(next);
    if (raw.isEmpty) return raw;
    return {
      for (final MapEntry(:key, :value) in raw.entries)
        key: switch (key) {
          'capMib' => '阈值上限需在 ${MemoryGuardThresholds.minCapMib}–${MemoryGuardThresholds.maxCapMib} MB 之间',
          'psiSomePercent' =>
            '内存压力（部分受阻）需在 ${MemoryGuardThresholds.minPsiPercent}–${MemoryGuardThresholds.maxPsiPercent}% 之间',
          'psiFullPercent' =>
            next.psiFullPercent > next.psiSomePercent
                ? '「全部受阻」比例不能高于「部分受阻」'
                : '内存压力（全部受阻）需在 ${MemoryGuardThresholds.minPsiPercent}–${MemoryGuardThresholds.maxPsiPercent}% 之间',
          _ => value,
        },
    };
  }

  void _pickMode(MemoryGuardMode next) {
    final state = _state;
    if (!_editable || state == null) return;
    if (next == MemoryGuardMode.auto && !state.canSelectAuto) return;
    // 保存失敗或本地模式與伺服器尚未對齊時，允許再點同一個選項直接重試。
    final sameMode = _mode == next;
    final canResendSame = _saveState == SaveState.error || _mode != state.requestedMode;
    if (sameMode && !canResendSame) return;

    _stepTimer?.cancel();
    _stepTimer = null;
    setState(() {
      _mode = next;
      _conflict = false;
      _canRetry = false;
    });
    _enqueueSave();
  }

  /// 步進鈕（+/-）：一律先更新本地值，延遲合併連點後再送單一 PATCH。
  void _stepThreshold(MemoryGuardThresholds next) {
    if (!_editable) return;
    _emptyFields.clear();
    final errors = _plainFieldErrors(next);
    setState(() {
      _thresholds = next;
      _fieldErrors = errors;
      _conflict = false;
      _canRetry = false;
      if (errors.isNotEmpty) {
        _saveState = SaveState.error;
        _saveText = '保存失败：内存保护阈值有误';
      }
    });
    _syncControllers(next);
    _stepTimer?.cancel();
    if (errors.isNotEmpty) return;
    _stepTimer = Timer(widget.stepDebounce, () {
      _stepTimer = null;
      if (mounted) _enqueueSave();
    });
  }

  /// 恢復推薦閾值（8%、1024 MB、25%、10%、15 秒）並立即自動保存。
  void _resetDefaults() {
    if (!_editable) return;
    final defaults = MemoryGuardThresholds(pressureDurationSec: _thresholds.pressureDurationSec);
    _stepTimer?.cancel();
    _stepTimer = null;
    _emptyFields.clear();
    setState(() {
      _thresholds = defaults;
      _fieldErrors = const {};
      _conflict = false;
      _canRetry = false;
    });
    _syncControllers(defaults);
    _enqueueSave();
  }

  /// 文字框打字中：只更新本地狀態與驗證提示，絕不在打字中途送 PATCH；退格暫時輸空時不誤報「保存失败」。
  void _onFieldTextChanged(String key, String raw) {
    if (!_editable) return;
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      setState(() {
        _emptyFields.add(key);
        final nextErrors = Map<String, String>.from(_fieldErrors)..remove(key);
        _fieldErrors = nextErrors;
        if (nextErrors.isEmpty && _saveState == SaveState.error) {
          _saveState = SaveState.idle;
          _saveText = '更改自动保存至本机设置';
        }
        _canRetry = false;
      });
      return;
    }
    _emptyFields.remove(key);
    final parsed = int.tryParse(trimmed);
    if (parsed == null) {
      setState(() {
        _fieldErrors = {..._fieldErrors, key: '请输入整数'};
        _saveState = SaveState.error;
        _saveText = '保存失败：内存保护阈值有误';
        _canRetry = false;
      });
      return;
    }
    final next = switch (key) {
      'availablePercent' => _thresholds.copyWith(availablePercent: parsed),
      'capMib' => _thresholds.copyWith(capMib: parsed),
      'psiSomePercent' => _thresholds.copyWith(psiSomePercent: parsed),
      'psiFullPercent' => _thresholds.copyWith(psiFullPercent: parsed),
      'durationSec' => _thresholds.copyWith(durationSec: parsed),
      _ => _thresholds,
    };
    final errors = _plainFieldErrors(next);
    setState(() {
      _thresholds = next;
      _fieldErrors = errors;
      _conflict = false;
      _canRetry = false;
      if (errors.isNotEmpty) {
        _saveState = SaveState.error;
        _saveText = '保存失败：内存保护阈值有误';
      } else if (_saveState == SaveState.error) {
        _saveState = SaveState.idle;
        _saveText = '更改自动保存至本机设置';
      }
    });
  }

  /// 文字框失焦或按 Enter：若暫時留空則還原為目前有效數值；數值合法且與目前伺服器或在途值不同時排入保存。
  void _commitFieldNow() {
    if (!_editable) return;
    if (_emptyFields.isNotEmpty) {
      _emptyFields.clear();
      _syncControllers(_thresholds);
      if (_fieldErrors.isNotEmpty) return;
    }
    if (_fieldErrors.isNotEmpty) return;
    final state = _state;
    if (state == null) return;
    if (_inFlight) {
      if (_mode != _inFlightMode || _thresholds != _inFlightThresholds) {
        _pendingSave = true;
      }
      return;
    }
    if (_mode == state.requestedMode && _thresholds == state.thresholds && _saveState != SaveState.error) {
      return;
    }
    _enqueueSave();
  }

  /// 手動「重试」或觸發單飛保存：若已有請求進行中則只記為待送，回應後用新 revision 接續送出。
  void _enqueueSave() {
    if (!_editable || _state == null) return;
    if (_emptyFields.isNotEmpty || _fieldErrors.isNotEmpty) return;
    final validation = validateMemoryGuardThresholds(_thresholds);
    if (validation != null) {
      setState(() {
        _fieldErrors = _plainFieldErrors(_thresholds);
        _saveState = SaveState.error;
        _saveText = '保存失败：内存保护阈值有误';
        _canRetry = false;
      });
      return;
    }
    if (_inFlight) {
      _pendingSave = true;
      return;
    }
    unawaited(_runSingleFlightSave());
  }

  Future<void> _runSingleFlightSave() async {
    final api = _api;
    final current = _state;
    if (api == null || current == null || !_editable) return;

    final epoch = _sourceEpoch;
    final sentMode = _mode;
    final sentThresholds = _thresholds;

    _stopPendingPoll();
    _inFlight = true;
    _pendingSave = false;
    _inFlightMode = sentMode;
    _inFlightThresholds = sentThresholds;

    setState(() {
      _saveState = SaveState.saving;
      _saveText = '正在保存…';
      _conflict = false;
      _canRetry = false;
    });

    try {
      final json = await api.patch<Map<String, dynamic>>('/system/memory-guard', {
        'revision': current.revision,
        'requestedMode': sentMode.wire,
        'thresholds': sentThresholds.toJson(),
      });
      final updated = MemoryGuardState.fromJson(json);
      if (!mounted || epoch != _sourceEpoch) {
        final tail = _disposeFollowUp;
        _disposeFollowUp = null;
        if (tail != null && (tail.mode != updated.requestedMode || tail.thresholds != updated.thresholds)) {
          unawaited(
            tail.api
                .patch<Map<String, dynamic>>('/system/memory-guard', {
                  'revision': updated.revision,
                  'requestedMode': tail.mode.wire,
                  'thresholds': tail.thresholds.toJson(),
                })
                .catchError((Object _) => const <String, dynamic>{}),
          );
        }
        return;
      }

      // 一律更新伺服器狀態與 revision；有更新的本地編輯時絕不覆蓋畫面上的值與文字框。
      // 僅在明確提交過（_pendingSave：失焦、Enter、步進到期或切換模式）時才接續送出，打字中途未提交的值不自動送出。
      final hasNewerLocalEdit =
          _pendingSave ||
          (_stepTimer?.isActive ?? false) ||
          _fieldErrors.isNotEmpty ||
          _mode != sentMode ||
          _thresholds != sentThresholds;

      _inFlight = false;
      _inFlightMode = null;
      _inFlightThresholds = null;

      if (hasNewerLocalEdit) {
        final shouldFollowUp = _pendingSave && !(_stepTimer?.isActive ?? false) && _fieldErrors.isEmpty;
        _pendingSave = false;
        setState(() {
          _state = updated;
          _conflict = false;
          _canRetry = false;
          if (!shouldFollowUp && _fieldErrors.isEmpty) {
            _saveState = SaveState.ok;
            _saveText = updated.isPendingApply ? '已保存（等待守护程序生效）' : '已保存';
          }
        });
        if (shouldFollowUp) {
          unawaited(_runSingleFlightSave());
        } else {
          _syncPendingPoll(resetCount: true);
        }
        return;
      }

      setState(() {
        _state = updated;
        _mode = updated.requestedMode;
        _thresholds = updated.thresholds;
        _fieldErrors = const {};
        _conflict = false;
        _canRetry = false;
        _saveState = SaveState.ok;
        _saveText = updated.isPendingApply ? '已保存（等待守护程序生效）' : '已保存';
      });
      _syncControllers(updated.thresholds);
      _syncPendingPoll(resetCount: true);
    } catch (error) {
      _disposeFollowUp = null;
      if (!mounted || epoch != _sourceEpoch) return;
      _inFlight = false;
      _inFlightMode = null;
      _inFlightThresholds = null;
      _pendingSave = false;
      final conflict = isMemoryGuardConflict(error);
      final message = memoryGuardErrorMessage(error);
      setState(() {
        _conflict = conflict;
        _canRetry = !conflict;
        _saveState = SaveState.error;
        _saveText = '保存失败：$message';
      });
    }
  }

  MetricTone _statusTone(MemoryGuardStatusKind kind) => switch (kind) {
    MemoryGuardStatusKind.activeAuto => MetricTone.success,
    MemoryGuardStatusKind.activeNotify => MetricTone.brand,
    MemoryGuardStatusKind.partialNotifyOnly => MetricTone.warning,
    MemoryGuardStatusKind.guardNotReady => MetricTone.warning,
    MemoryGuardStatusKind.unsupported || MemoryGuardStatusKind.off => MetricTone.neutral,
  };

  /// 結合設定回應的 `lastIncident` 與事件串流最新一筆事故，讓「最近记录」可即時更新。
  MemoryGuardIncident? _latestIncident(MemoryGuardState current) {
    var latest = current.lastIncident;
    final list = _space?.memoryGuardIncidents.value;
    if (list != null && list.isNotEmpty) {
      final newestEvent = list.last;
      if (latest == null || newestEvent.effectiveTimestamp >= latest.effectiveTimestamp) {
        latest = newestEvent;
      }
    }
    return latest;
  }

  String _availablePercentNote(double? totalBytes, double? thresholdL) {
    const base = '本机可用内存低于总内存的这个比例时触发内存保护（自动结束模式下结束会话中占用最多的工作程序）。';
    if (totalBytes != null && totalBytes > 0 && thresholdL != null) {
      final rawBytes = totalBytes * (_thresholds.availablePercent / 100.0);
      final capped = rawBytes > thresholdL + 1024;
      final detail = capped
          ? '本机 ${memoryText(totalBytes)}，按 ${_thresholds.availablePercent}% 算约 ${memoryText(rawBytes)}，受阈值上限封顶后实际按 ${memoryText(thresholdL)} 触发。'
          : '本机 ${memoryText(totalBytes)}，约 ${memoryText(thresholdL)}。';
      return '$base$detail范围 ${MemoryGuardThresholds.minAvailablePercent}–${MemoryGuardThresholds.maxAvailablePercent}%，默认 8%。';
    }
    return '$base范围 ${MemoryGuardThresholds.minAvailablePercent}–${MemoryGuardThresholds.maxAvailablePercent}%，默认 8%。';
  }

  String _capMibNote(double? totalBytes, double? thresholdL) {
    final capBytes = _thresholds.capMib * 1024.0 * 1024.0;
    const base = '可用内存阈值的最高封顶值，避免在大内存机器上剩余数 GB 可用内存时过早结束程序；实际触发基准线取按比例算出的值与本上限中较小的一个。';
    if (totalBytes != null && totalBytes > 0 && thresholdL != null) {
      return '$base当前上限为 ${memoryText(capBytes)}，本机 ${memoryText(totalBytes)} 下实际触发基准线为 ${memoryText(thresholdL)}。范围 ${MemoryGuardThresholds.minCapMib}–${MemoryGuardThresholds.maxCapMib} MB，默认 1024 MB。';
    }
    return '$base范围 ${MemoryGuardThresholds.minCapMib}–${MemoryGuardThresholds.maxCapMib} MB，默认 1024 MB。';
  }

  String _pressureSomeNote(double? totalBytes, double? thresholdL, bool psiAvailable) {
    final suffix = psiAvailable ? '' : '（当前系统内核未提供内存压力数据，此项暂不生效）';
    if (totalBytes != null && totalBytes > 0 && thresholdL != null) {
      return '最近 10 秒内至少有程序因等待内存而停顿的时间比例。本机 ${memoryText(totalBytes)} 下，可用内存低于触发基准线的 2 倍（约 ${memoryText(thresholdL * 2)}）且连续 10 秒达到此比例时提前介入$suffix。范围 1–100%，默认 25%。';
    }
    return '最近 10 秒内至少有程序因等待内存而停顿的时间比例；可用内存低于触发基准线的 2 倍且连续 10 秒达到此比例时提前介入$suffix。范围 1–100%，默认 25%。';
  }

  String _pressureFullNote(double? totalBytes, double? thresholdL) {
    if (totalBytes != null && totalBytes > 0 && thresholdL != null) {
      return '最近 10 秒内所有活动程序同时因等待内存而停顿的时间比例，代表整机已明显卡顿；本机可用内存低于 ${memoryText(thresholdL * 2)} 且连续 10 秒达到此比例时介入。不能高于「部分受阻」，范围 1–100%，默认 10%。';
    }
    return '最近 10 秒内所有活动程序同时因等待内存而停顿的时间比例，代表整机已明显卡顿；不能高于「部分受阻」，范围 1–100%，默认 10%。';
  }

  String _durationNote(double? totalBytes, double? thresholdL) {
    if (totalBytes != null && totalBytes > 0 && thresholdL != null) {
      return '仅用于「可用内存偏低」条件：本机可用内存连续低于 ${memoryText(thresholdL)} 满这段时间后才执行保护动作，避免短暂的内存高峰被误杀。此项不影响内存压力条件（固定连续 10 秒）与危急条件（可用内存跌破基准线一半约 ${memoryText(thresholdL / 2)} 时固定连续 3 秒）。范围 ${MemoryGuardThresholds.minDurationSec}–${MemoryGuardThresholds.maxDurationSec} 秒，默认 15 秒。';
    }
    return '仅用于「可用内存偏低」条件：本机可用内存连续低于触发基准线满这段时间后才执行保护动作，避免短暂的内存高峰被误杀。此项不影响内存压力条件（固定连续 10 秒）与危急条件（跌破基准线一半固定连续 3 秒）。范围 ${MemoryGuardThresholds.minDurationSec}–${MemoryGuardThresholds.maxDurationSec} 秒，默认 15 秒。';
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final state = _state;
    final machineJson = _space?.machine.value;
    final machineSummary = machineJson == null ? null : MachineSummary.fromJson(machineJson);

    if (_loading && state == null) {
      return const SettingsSection(
        title: '内存保护',
        icon: TapIcon.shieldCheck,
        children: [SettingRow(title: '内存保护', note: '正在读取…')],
      );
    }

    if (_readError != null && state == null) {
      return SettingsSection(
        title: '内存保护',
        icon: TapIcon.shieldCheck,
        children: [
          SettingRow(
            title: '读取内存保护设置失败',
            note: _readError,
            noteColor: c.destructive,
            trailing: TapButton(label: '重试', small: true, onPressed: () => _load(userTriggered: true)),
          ),
        ],
      );
    }

    final current = state!;
    final status = memoryGuardStatusView(current);
    final mergedSample = (current.sample ?? const MemoryGuardSample()).mergeMachine(machineSummary);
    final effectiveTotal = mergedSample.totalBytes ?? widget.fallbackTotalBytes;
    final sample = effectiveTotal != null && mergedSample.totalBytes == null
        ? MemoryGuardSample(
            totalBytes: effectiveTotal,
            availableBytes: mergedSample.availableBytes,
            psiSomeAvg10: mergedSample.psiSomeAvg10,
            psiFullAvg10: mergedSample.psiFullAvg10,
            at: mergedSample.at,
          )
        : mergedSample;
    final thresholdL = memoryGuardEffectiveThresholdBytes(sample.totalBytes, _thresholds);
    final latestIncident = _latestIncident(current);
    final now = widget.now ?? clock.now();

    return SettingsSection(
      title: '内存保护',
      icon: current.supported ? TapIcon.shieldCheck : TapIcon.shieldOff,
      note: '监控整台机器的剩余内存与内存压力。只有能确认归属的会话工作子程序才允许自动结束，CLI 主程序、会话保管程序与执行内核不受影响。默认关闭。',
      children: [
        if (current.supported)
          Padding(
            padding: EdgeInsets.fromLTRB(setX * k, 10 * k, setX * k, 6 * k),
            child: Row(
              spacing: 10 * k,
              children: [
                Expanded(
                  child: StatusLine(state: _saveState, text: _saveText, inset: false),
                ),
                if (_conflict) TapButton(label: '刷新', small: true, onPressed: () => _load(userTriggered: true)),
                if (_canRetry) TapButton(label: '重试', small: true, onPressed: _enqueueSave),
              ],
            ),
          ),
        // 實際生效狀態列（絕不把設定已保存冒稱已生效）。
        SettingRow(
          title: '保护状态',
          note: status.detail,
          trailing: MetricPill(
            text: status.label,
            tone: _statusTone(status.kind),
            dot: status.kind != MemoryGuardStatusKind.unsupported && status.kind != MemoryGuardStatusKind.off,
            compact: true,
          ),
        ),
        if (status.pendingApply && status.pendingNote != null)
          _PendingApplyBanner(
            headline: status.pendingNote!,
            detail: '当前请求模式：${current.requestedMode.label} · 实际生效模式：${current.effectiveMode.label}',
            onRefresh: () => _load(userTriggered: true),
          ),
        if (_viewingRelay || !current.capabilities.writable)
          const _InfoBanner(icon: TapIcon.circleAlert, text: '仅直接连接本机并完成授权后可更改内存保护设置。', tone: MetricTone.warning),
        // 模式選擇：关闭 / 仅提醒 / 自动结束（不支援或無自動能力時單獨停用自动结束）。
        _ModeRow(
          value: _mode,
          supported: current.supported,
          canSelectAuto: current.canSelectAuto,
          editable: _editable,
          onChanged: _pickMode,
        ),
        if (current.supported) ...[
          // 即時觸發基準線、目前可用記憶體與記憶體壓力值。
          _LiveMetricsBlock(
            thresholds: _thresholds,
            thresholdL: thresholdL,
            sample: sample,
            psiAvailable: current.capabilities.psi,
          ),
          if (_mode == MemoryGuardMode.off)
            SettingRow(
              title: '保护阈值参数',
              note: _thresholdsExpandedWhenOff
                  ? '当前已关闭保护，调整后的阈值会在开启后生效。'
                  : '当前已关闭保护（可用 ${_thresholds.availablePercent}% / 上限 ${_thresholds.capMib} MB / 持续 ${_thresholds.durationSec} 秒），点击展开调整。',
              trailing: TapIconView(
                _thresholdsExpandedWhenOff ? TapIcon.chevronUp : TapIcon.chevronDown,
                size: 15 * k,
                color: c.mutedFg,
              ),
              onTap: () {
                if (_thresholdsExpandedWhenOff) _commitFieldNow();
                setState(() => _thresholdsExpandedWhenOff = !_thresholdsExpandedWhenOff);
              },
            ),
          if (_mode != MemoryGuardMode.off || _thresholdsExpandedWhenOff) ...[
            _ThresholdFieldRow(
              fieldKey: const ValueKey('mg-available-percent'),
              title: '可用内存阈值',
              rangeNote: _availablePercentNote(sample.totalBytes, thresholdL),
              unit: '%',
              controller: _availablePercentCtl,
              value: _thresholds.availablePercent,
              min: MemoryGuardThresholds.minAvailablePercent,
              max: MemoryGuardThresholds.maxAvailablePercent,
              step: 1,
              enabled: _editable,
              error: _fieldErrors['availablePercent'],
              onChanged: (raw) => _onFieldTextChanged('availablePercent', raw),
              onStep: (v) => _stepThreshold(_thresholds.copyWith(availablePercent: v)),
              onCommit: _commitFieldNow,
            ),
            _ThresholdFieldRow(
              fieldKey: const ValueKey('mg-cap-mib'),
              title: '阈值上限',
              rangeNote: _capMibNote(sample.totalBytes, thresholdL),
              unit: 'MB',
              controller: _capMibCtl,
              value: _thresholds.capMib,
              min: MemoryGuardThresholds.minCapMib,
              max: MemoryGuardThresholds.maxCapMib,
              step: 64,
              enabled: _editable,
              error: _fieldErrors['capMib'],
              onChanged: (raw) => _onFieldTextChanged('capMib', raw),
              onStep: (v) => _stepThreshold(_thresholds.copyWith(capMib: v)),
              onCommit: _commitFieldNow,
            ),
            _ThresholdFieldRow(
              fieldKey: const ValueKey('mg-psi-some'),
              title: '内存压力（部分受阻）',
              rangeNote: _pressureSomeNote(sample.totalBytes, thresholdL, current.capabilities.psi),
              unit: '%',
              controller: _psiSomeCtl,
              value: _thresholds.psiSomePercent,
              min: MemoryGuardThresholds.minPsiPercent,
              max: MemoryGuardThresholds.maxPsiPercent,
              step: 5,
              enabled: _editable,
              error: _fieldErrors['psiSomePercent'],
              onChanged: (raw) => _onFieldTextChanged('psiSomePercent', raw),
              onStep: (v) => _stepThreshold(_thresholds.copyWith(psiSomePercent: v)),
              onCommit: _commitFieldNow,
            ),
            _ThresholdFieldRow(
              fieldKey: const ValueKey('mg-psi-full'),
              title: '内存压力（全部受阻）',
              rangeNote: _pressureFullNote(sample.totalBytes, thresholdL),
              unit: '%',
              controller: _psiFullCtl,
              value: _thresholds.psiFullPercent,
              min: MemoryGuardThresholds.minPsiPercent,
              max: MemoryGuardThresholds.maxPsiPercent,
              step: 5,
              enabled: _editable,
              error: _fieldErrors['psiFullPercent'],
              onChanged: (raw) => _onFieldTextChanged('psiFullPercent', raw),
              onStep: (v) => _stepThreshold(_thresholds.copyWith(psiFullPercent: v)),
              onCommit: _commitFieldNow,
            ),
            _ThresholdFieldRow(
              fieldKey: const ValueKey('mg-duration-sec'),
              title: '持续时间',
              rangeNote: _durationNote(sample.totalBytes, thresholdL),
              unit: '秒',
              controller: _durationCtl,
              value: _thresholds.durationSec,
              min: MemoryGuardThresholds.minDurationSec,
              max: MemoryGuardThresholds.maxDurationSec,
              step: 5,
              enabled: _editable,
              error: _fieldErrors['durationSec'],
              onChanged: (raw) => _onFieldTextChanged('durationSec', raw),
              onStep: (v) => _stepThreshold(_thresholds.copyWith(durationSec: v)),
              onCommit: _commitFieldNow,
            ),
            if (_editable)
              SettingRow(
                title: '阈值默认配置',
                note: '推荐值：可用 8%、上限 1024 MB、压力 25% / 10%、持续 15 秒',
                trailing: TapButton(
                  label: '恢复推荐值',
                  icon: TapIcon.rotateCcw,
                  small: true,
                  onPressed: _thresholds == MemoryGuardThresholds(pressureDurationSec: _thresholds.pressureDurationSec)
                      ? null
                      : _resetDefaults,
                ),
              ),
          ],
        ],
        if (latestIncident != null) _LastIncidentRow(incident: latestIncident, now: now),
      ],
    );
  }
}

/// 設定 → 内存管理 的「成员内存上限」區塊（`GET/PUT /api/v1/system/member-limits`）。
class MemberLimitsSection extends StatefulWidget {
  const MemberLimitsSection({
    super.key,
    this.api,
    this.viewingRelay,
    this.supportedByInfo = true,
    this.fallbackTotalBytes,
    this.onTotalBytes,
    this.onCapability,
    this.onView,
    this.stepDebounce = const Duration(milliseconds: 350),
  });

  final Api? api;
  final bool? viewingRelay;
  final bool supportedByInfo;
  final int? fallbackTotalBytes;
  final ValueChanged<int?>? onTotalBytes;
  final ValueChanged<String?>? onCapability;
  final ValueChanged<MemberLimitsView?>? onView;
  final Duration stepDebounce;

  @override
  State<MemberLimitsSection> createState() => _MemberLimitsSectionState();
}

class _MemberLimitsSectionState extends State<MemberLimitsSection> {
  MemberLimitsController? _ctl;

  late final _membersMaxCtl = TextEditingController();
  late final _memberMaxCtl = TextEditingController();
  late final _swapMaxCtl = TextEditingController();
  late final _wakeMinCtl = TextEditingController();
  late final _maxAwakeCtl = TextEditingController();

  final _membersMaxFocus = FocusNode();
  final _memberMaxFocus = FocusNode();
  final _swapMaxFocus = FocusNode();
  final _wakeMinFocus = FocusNode();
  final _maxAwakeFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    for (final focus in [_membersMaxFocus, _memberMaxFocus, _swapMaxFocus, _wakeMinFocus, _maxAwakeFocus]) {
      focus.addListener(() {
        if (!focus.hasFocus) _ctl?.commitField();
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncSource();
  }

  @override
  void didUpdateWidget(covariant MemberLimitsSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.api != widget.api ||
        oldWidget.viewingRelay != widget.viewingRelay ||
        oldWidget.supportedByInfo != widget.supportedByInfo) {
      _syncSource();
    }
  }

  void _syncSource() {
    final scope = widget.api == null ? SettingsScope.of(context) : null;
    final api = widget.api ?? scope!.scopedApi;
    final relayAdmin = scope?.scopedInfo?.can('relayAdmin') ?? false;
    final relay = (widget.viewingRelay ?? (scope?.viewingRelay ?? false)) && !relayAdmin;
    final supported = widget.supportedByInfo;

    if (_ctl == null) {
      _ctl = MemberLimitsController(
        api: api,
        viewingRelay: relay,
        supportedByInfo: supported,
        stepDebounce: widget.stepDebounce,
      )..addListener(_onControllerChanged);
      if (supported) {
        unawaited(_ctl!.load());
      } else {
        _ctl!.updateSource(api: api, viewingRelay: relay, supportedByInfo: false);
      }
    } else {
      _ctl!.updateSource(api: api, viewingRelay: relay, supportedByInfo: supported);
    }
  }

  void _onControllerChanged() {
    if (!mounted) return;
    final ctl = _ctl;
    if (ctl == null) return;
    widget.onTotalBytes?.call(ctl.view?.memTotal);
    widget.onCapability?.call(ctl.view?.capability);
    widget.onView?.call(ctl.view);
    _syncTextFields(ctl);
    setState(() {});
  }

  void _syncTextFields(MemberLimitsController ctl) {
    final draft = ctl.draft;
    if (!_membersMaxFocus.hasFocus && draft.membersMemoryMax.isCustom && draft.membersMemoryMax.bytes != null) {
      _setText(_membersMaxCtl, '${bytesToMib(draft.membersMemoryMax.bytes!)}');
    }
    if (!_memberMaxFocus.hasFocus && draft.memberMemoryMax.isCustom && draft.memberMemoryMax.bytes != null) {
      _setText(_memberMaxCtl, '${bytesToMib(draft.memberMemoryMax.bytes!)}');
    }
    if (!_swapMaxFocus.hasFocus && draft.swapKind == MemberSwapKind.custom && draft.memberSwapMax != null) {
      _setText(_swapMaxCtl, '${bytesToMib(draft.memberSwapMax!)}');
    }
    if (!_wakeMinFocus.hasFocus && draft.wakeMinAvailable.isCustom && draft.wakeMinAvailable.bytes != null) {
      _setText(_wakeMinCtl, '${bytesToMib(draft.wakeMinAvailable.bytes!)}');
    }
    if (!_maxAwakeFocus.hasFocus && draft.maxAwakeMembers != null) {
      _setText(_maxAwakeCtl, '${draft.maxAwakeMembers}');
    }
  }

  void _setText(TextEditingController controller, String text) {
    if (controller.text == text) return;
    controller.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
  }

  @override
  void dispose() {
    _ctl?.removeListener(_onControllerChanged);
    _ctl?.dispose();
    _membersMaxCtl.dispose();
    _memberMaxCtl.dispose();
    _swapMaxCtl.dispose();
    _wakeMinCtl.dispose();
    _maxAwakeCtl.dispose();
    _membersMaxFocus.dispose();
    _memberMaxFocus.dispose();
    _swapMaxFocus.dispose();
    _wakeMinFocus.dispose();
    _maxAwakeFocus.dispose();
    super.dispose();
  }

  (String, MetricTone) _capabilityBadge(String capability, {required bool wakeCheck}) => switch (capability) {
    'cgroup' => ('系统内核限制', MetricTone.success),
    'poll' => ('定时检查限制', MetricTone.brand),
    _ => wakeCheck ? ('仅唤醒前检查', MetricTone.brand) : ('仅保存配置', MetricTone.neutral),
  };

  String _capabilityNote(String capability, {required bool wakeCheck, String? reason}) {
    final trimmedReason = reason?.trim();
    final reasonClause =
        capability != 'cgroup' && capability != 'poll' && trimmedReason != null && trimmedReason.isNotEmpty
        ? '（原因：$trimmedReason）'
        : '';
    return switch (capability) {
      'cgroup' =>
        wakeCheck
            ? '运行期成员内存上限已生效：由系统内核按上限隔离团队成员会话，超出每人上限时结束该成员范围内占用最多的程序。唤醒前检查已生效：启动或唤醒成员前会检查可用内存与同时醒着的成员数。'
            : '运行期成员内存上限已生效：由系统内核按上限隔离团队成员会话，超出每人上限时结束该成员范围内占用最多的程序。当前未启用唤醒前检查，唤醒成员前不检查可用内存或运行人数。',
      'poll' =>
        wakeCheck
            ? '运行期成员内存上限已生效（定时检查模式）：当前系统不支持内核级内存上限，改为每 2 秒定时检查成员会话物理内存（反应慢数秒、不含置换与内存盘，无法拦截瞬间尖峰）。唤醒前检查已生效：启动或唤醒成员前会检查可用内存与同时醒着的成员数。'
            : '运行期成员内存上限已生效（定时检查模式）：当前系统不支持内核级内存上限，改为每 2 秒定时检查成员会话物理内存（反应慢数秒、不含置换与内存盘，无法拦截瞬间尖峰）。当前未启用唤醒前检查，唤醒成员前不检查可用内存或运行人数。',
      _ =>
        wakeCheck
            ? '运行期成员内存上限未生效$reasonClause：当前仅保存上限设置，不会按上限限制运行中成员的内存。唤醒前检查已生效：启动或唤醒成员前仍按下方「唤醒门槛」与「最多同时醒着的成员数」检查，不满足时任务排队等待资源。'
            : '当前执行内核仅保存这些设置（所有团队共用）$reasonClause，尚未按上限限制成员内存，也不在唤醒前检查可用内存或运行人数。',
    };
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final ctl = _ctl!;

    if (ctl.unsupported) {
      return const SettingsSection(
        title: '成员内存上限',
        icon: TapIcon.layers,
        children: [SettingRow(title: '成员内存上限', note: '当前执行内核不支持成员内存上限设置，更新执行内核后可用。')],
      );
    }

    if (ctl.loading && ctl.view == null) {
      return const SettingsSection(
        title: '成员内存上限',
        icon: TapIcon.layers,
        children: [SettingRow(title: '成员内存上限', note: '正在读取…')],
      );
    }

    if (ctl.readError != null && ctl.view == null) {
      return SettingsSection(
        title: '成员内存上限',
        icon: TapIcon.layers,
        children: [
          SettingRow(
            title: '读取成员内存上限失败',
            note: ctl.readError,
            noteColor: c.destructive,
            trailing: TapButton(label: '重试', small: true, onPressed: () => ctl.load(userTriggered: true)),
          ),
        ],
      );
    }

    final view = ctl.view!;
    final draft = ctl.draft;
    final editable = ctl.editable;
    final totalBytes = view.memTotal ?? widget.fallbackTotalBytes;
    final effective = draft.effectiveFor(totalBytes);

    final autoMembers = totalBytes != null && totalBytes > 0 ? autoMembersMemoryBytes(totalBytes) : null;
    final autoMember = totalBytes != null && totalBytes > 0 ? autoMemberMemoryBytes(totalBytes) : null;
    final wakeBase = effective.memberMemoryMax ?? autoMember;
    final autoWake = wakeBase != null && wakeBase > 0 ? autoWakeAvailableBytes(wakeBase) : null;

    final limitsCgroup = view.capability == 'cgroup';
    final limitsActive = limitsCgroup || view.capability == 'poll';
    final wakeActive = view.wakeCheck;
    final (capLabel, capTone) = _capabilityBadge(view.capability, wakeCheck: wakeActive);

    String membersMaxNote() {
      final base = limitsCgroup
          ? '本机所有团队成员会话及其子程序合计可占用的物理内存上限，留出其余内存给执行内核、统筹会话与系统。当前已生效，作为最后防线：超出时系统内核在所有成员中结束占用最多的程序（不一定是造成超额的那位成员），日常保护主要依靠每人上限${wakeActive ? '与唤醒前检查' : ''}。'
          : '本机所有团队成员会话及其子程序合计可占用的物理内存上限，留出其余内存给执行内核、统筹会话与系统。当前未生效（仅保存设置，启用系统内核限制后生效）：启用后超出时系统内核在所有成员中结束占用最多的程序（不一定是造成超额的那位成员）。';
      final valuePrefix = limitsCgroup ? '当前生效' : '当前设定值';
      if (totalBytes != null && totalBytes > 0 && autoMembers != null) {
        return '$base本机 ${memoryText(totalBytes.toDouble())}，自动按 45% 计算约 ${memoryText(autoMembers.toDouble())}（$valuePrefix：${formatEffectiveLimitBytes(effective.membersMemoryMax)}）。';
      }
      return '$base自动按本机总内存的 45% 计算。';
    }

    String memberMaxNote() {
      final base = limitsActive
          ? (view.capability == 'poll'
                ? '单个团队成员会话及其子程序可占用的物理内存上限。当前以定时检查模式生效：连续 6 秒超限时结束该成员会话启动的最大工作子程序，防止在本机执行大型编译或启动浏览器。'
                : '单个团队成员会话及其子程序可占用的物理内存上限。当前已生效：超出时系统内核结束该成员范围内占用最多的程序（若 CLI 本身占用最多，CLI 会被结束，任务暂停并通知统筹），防止在本机执行大型编译或启动浏览器。')
          : '单个团队成员会话及其子程序可占用的物理内存上限。当前运行期限制未生效（仅保存设置${wakeActive ? '，但「唤醒门槛」设为自动时仍按此值的 75% 计算' : ''}）；启用限制后，超出时结束该成员范围内占用最多的程序（若 CLI 本身占用最多，CLI 会被结束，任务暂停并通知统筹；定时检查模式下仅结束最大工作子程序）。';
      final valuePrefix = limitsActive ? '当前生效' : '当前设定值';
      if (totalBytes != null && totalBytes > 0 && autoMember != null) {
        return '$base本机 ${memoryText(totalBytes.toDouble())}，自动按 25%（介于 1 GB 至 4 GB）计算约 ${memoryText(autoMember.toDouble())}（$valuePrefix：${formatEffectiveLimitBytes(effective.memberMemoryMax)}）。';
      }
      return '$base自动按本机总内存的 25%（介于 1 GB 至 4 GB）计算。';
    }

    String swapMaxNote() {
      final base = limitsCgroup
          ? '允许单个团队成员使用的磁盘置换空间上限。当前已生效：设为禁用（0 MB）时，成员内存超限会立即结束超量程序，避免反复读写磁盘换页导致整机失去响应。'
          : '允许单个团队成员使用的磁盘置换空间上限。当前未生效（仅保存设置，启用系统内核限制后生效）：启用并设为禁用（0 MB）时，成员内存超限会立即结束超量程序，避免反复读写磁盘换页导致整机失去响应。';
      final valuePrefix = limitsCgroup ? '当前生效' : '当前设定值';
      if (totalBytes != null && totalBytes > 0) {
        return '$base本机 ${memoryText(totalBytes.toDouble())}，$valuePrefix：${formatEffectiveSwapBytes(effective.memberSwapMax)}。';
      }
      return '$base推荐设为禁用（0 MB）。';
    }

    String wakeMinNote() {
      final base = wakeActive
          ? '唤醒休眠中的团队成员前，本机至少应剩余的可用内存。当前已生效：可用内存低于此值时任务保持排队等待资源，暂不启动新成员。'
          : '唤醒休眠中的团队成员前，本机至少应剩余的可用内存。当前未生效（仅保存设置）；启用唤醒前检查后，可用内存低于此值时任务保持排队等待资源，暂不启动新成员。';
      final valuePrefix = wakeActive ? '当前生效' : '当前设定值';
      if (totalBytes != null && totalBytes > 0 && autoWake != null) {
        return '$base本机 ${memoryText(totalBytes.toDouble())}，自动按每人上限的 75%（至少 1 GB）计算约 ${memoryText(autoWake.toDouble())}（$valuePrefix：${formatEffectiveLimitBytes(effective.wakeMinAvailable)}）。';
      }
      return '$base自动按每人上限的 75%（至少 1 GB）计算。';
    }

    String maxAwakeNote() {
      final base = wakeActive
          ? '同一时间允许处于运行状态的团队成员会话数量上限（统筹会话不计入）。当前已生效：达到上限时新派工成员保持排队，等待其他成员休眠。'
          : '同一时间允许处于运行状态的团队成员会话数量上限（统筹会话不计入）。当前未生效（仅保存设置）；启用唤醒前检查后，达到上限时新派工成员保持排队，等待其他成员休眠。';
      final valuePrefix = wakeActive ? '当前生效' : '当前设定值';
      if (totalBytes != null && totalBytes > 0 && (effective.memberMemoryMax ?? autoMember) != null) {
        final perMember = (effective.memberMemoryMax ?? autoMember)!;
        final suggested = recommendedAwakeMembers(
          totalBytes: totalBytes,
          membersMaxBytes: effective.membersMemoryMax,
          memberMaxBytes: perMember,
        );
        final currentLabel = effective.maxAwakeMembers == null ? '不限' : '${effective.maxAwakeMembers} 人';
        return '$base本机 ${memoryText(totalBytes.toDouble())}，按每人上限 ${memoryText(perMember.toDouble())} 估算，合计上限约可容纳 $suggested 位成员同时满载（$valuePrefix：$currentLabel）。';
      }
      return '$base范围 1–$memberLimitMaxAwake 人，设为不限时仅由唤醒门槛与内存上限控制。';
    }

    int defaultCustomMib(int? autoVal, int fallbackMib) =>
        autoVal != null && autoVal > 0 ? bytesToMib(autoVal).clamp(memberLimitMinMib, memberLimitMaxMib) : fallbackMib;

    return SettingsSection(
      title: '成员内存上限',
      icon: TapIcon.layers,
      note: '适用于此执行内核上所有团队的成员会话；统筹会话与非团队的普通会话不受影响。',
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(setX * k, 10 * k, setX * k, 6 * k),
          child: Row(
            spacing: 10 * k,
            children: [
              Expanded(
                child: StatusLine(state: ctl.saveState, text: ctl.saveText, inset: false),
              ),
              if (ctl.canRetry) TapButton(label: '重试', small: true, onPressed: ctl.enqueueSave),
            ],
          ),
        ),
        SettingRow(
          title: '限制方式',
          note: _capabilityNote(view.capability, wakeCheck: wakeActive, reason: view.reason),
          trailing: MetricPill(text: capLabel, tone: capTone, dot: limitsActive || wakeActive, compact: true),
        ),
        if (ctl.viewingRelay || !view.writable)
          const _InfoBanner(icon: TapIcon.circleAlert, text: '仅直接连接本机并完成授权后可更改成员内存上限。', tone: MetricTone.warning),
        // 1. 成员合计上限
        _ChoiceLimitRow<MemberLimitKind>(
          title: '成员合计上限',
          options: [
            (value: MemberLimitKind.auto, label: formatAutoLimitLabel(autoMembers)),
            (value: MemberLimitKind.custom, label: '自定义'),
            (value: MemberLimitKind.unlimited, label: '不限'),
          ],
          selected: draft.membersMemoryMax.kind,
          editable: editable,
          onSelect: (kind) {
            final nextVal = switch (kind) {
              MemberLimitKind.auto => const MemberLimitValue.auto(),
              MemberLimitKind.unlimited => const MemberLimitValue.unlimited(),
              MemberLimitKind.custom => MemberLimitValue.bytes(
                draft.membersMemoryMax.bytes ?? (defaultCustomMib(autoMembers, 2048) * memberLimitMib),
              ),
            };
            if (nextVal.isCustom) {
              _setText(_membersMaxCtl, '${bytesToMib(nextVal.bytes!)}');
            }
            ctl.selectImmediate(draft.copyWith(membersMemoryMax: nextVal));
          },
          numberEditor: draft.membersMemoryMax.isCustom
              ? _InlineNumberStepper(
                  fieldKey: const ValueKey('ml-members-max'),
                  focusNode: _membersMaxFocus,
                  title: '成员合计上限',
                  unit: 'MB',
                  controller: _membersMaxCtl,
                  value: bytesToMib(draft.membersMemoryMax.bytes ?? (2048 * memberLimitMib)),
                  min: memberLimitMinMib,
                  max: memberLimitMaxMib,
                  step: 256,
                  enabled: editable,
                  hasError: ctl.fieldErrors.containsKey('membersMemoryMax'),
                  onStep: (mib) {
                    _setText(_membersMaxCtl, '$mib');
                    ctl.stepTo(draft.copyWith(membersMemoryMax: MemberLimitValue.bytes(mib * memberLimitMib)));
                  },
                  onChanged: (raw) => ctl.editFieldText(
                    'membersMemoryMax',
                    raw,
                    (mib) => draft.copyWith(membersMemoryMax: MemberLimitValue.bytes(mib * memberLimitMib)),
                  ),
                  onCommit: ctl.commitField,
                )
              : null,
          note: membersMaxNote(),
          error: ctl.fieldErrors['membersMemoryMax'],
        ),
        // 2. 每人上限
        _ChoiceLimitRow<MemberLimitKind>(
          title: '每人上限',
          options: [
            (value: MemberLimitKind.auto, label: formatAutoLimitLabel(autoMember)),
            (value: MemberLimitKind.custom, label: '自定义'),
            (value: MemberLimitKind.unlimited, label: '不限'),
          ],
          selected: draft.memberMemoryMax.kind,
          editable: editable,
          onSelect: (kind) {
            var defaultMib = defaultCustomMib(autoMember, 1536);
            if (draft.membersMemoryMax.isCustom && draft.membersMemoryMax.bytes != null) {
              final capMib = bytesToMib(draft.membersMemoryMax.bytes!);
              if (defaultMib > capMib) defaultMib = capMib;
            }
            final nextVal = switch (kind) {
              MemberLimitKind.auto => const MemberLimitValue.auto(),
              MemberLimitKind.unlimited => const MemberLimitValue.unlimited(),
              MemberLimitKind.custom => MemberLimitValue.bytes(
                draft.memberMemoryMax.bytes ?? (defaultMib * memberLimitMib),
              ),
            };
            if (nextVal.isCustom) {
              _setText(_memberMaxCtl, '${bytesToMib(nextVal.bytes!)}');
            }
            ctl.selectImmediate(draft.copyWith(memberMemoryMax: nextVal));
          },
          numberEditor: draft.memberMemoryMax.isCustom
              ? _InlineNumberStepper(
                  fieldKey: const ValueKey('ml-member-max'),
                  focusNode: _memberMaxFocus,
                  title: '每人上限',
                  unit: 'MB',
                  controller: _memberMaxCtl,
                  value: bytesToMib(draft.memberMemoryMax.bytes ?? (1536 * memberLimitMib)),
                  min: memberLimitMinMib,
                  max: memberLimitMaxMib,
                  step: 128,
                  enabled: editable,
                  hasError: ctl.fieldErrors.containsKey('memberMemoryMax'),
                  onStep: (mib) {
                    _setText(_memberMaxCtl, '$mib');
                    ctl.stepTo(draft.copyWith(memberMemoryMax: MemberLimitValue.bytes(mib * memberLimitMib)));
                  },
                  onChanged: (raw) => ctl.editFieldText(
                    'memberMemoryMax',
                    raw,
                    (mib) => draft.copyWith(memberMemoryMax: MemberLimitValue.bytes(mib * memberLimitMib)),
                  ),
                  onCommit: ctl.commitField,
                )
              : null,
          note: memberMaxNote(),
          error: ctl.fieldErrors['memberMemoryMax'],
        ),
        // 3. 成员置换上限
        _ChoiceLimitRow<MemberSwapKind>(
          title: '成员置换上限',
          options: const [
            (value: MemberSwapKind.disabled, label: '禁用（0 MB）'),
            (value: MemberSwapKind.custom, label: '自定义'),
            (value: MemberSwapKind.unlimited, label: '不限'),
          ],
          selected: draft.swapKind,
          editable: editable,
          onSelect: (kind) {
            final int? nextSwap = switch (kind) {
              MemberSwapKind.disabled => 0,
              MemberSwapKind.unlimited => null,
              MemberSwapKind.custom =>
                (draft.memberSwapMax != null && draft.memberSwapMax! > 0) ? draft.memberSwapMax : 512 * memberLimitMib,
            };
            if (kind == MemberSwapKind.custom && nextSwap != null) {
              _setText(_swapMaxCtl, '${bytesToMib(nextSwap)}');
            }
            ctl.selectImmediate(draft.copyWith(memberSwapMax: nextSwap));
          },
          numberEditor: draft.swapKind == MemberSwapKind.custom
              ? _InlineNumberStepper(
                  fieldKey: const ValueKey('ml-swap-max'),
                  focusNode: _swapMaxFocus,
                  title: '成员置换上限',
                  unit: 'MB',
                  controller: _swapMaxCtl,
                  value: bytesToMib(draft.memberSwapMax ?? (512 * memberLimitMib)),
                  min: 1,
                  max: memberLimitMaxMib,
                  step: 128,
                  enabled: editable,
                  hasError: ctl.fieldErrors.containsKey('memberSwapMax'),
                  onStep: (mib) {
                    _setText(_swapMaxCtl, '$mib');
                    ctl.stepTo(draft.copyWith(memberSwapMax: mib * memberLimitMib));
                  },
                  onChanged: (raw) => ctl.editFieldText(
                    'memberSwapMax',
                    raw,
                    (mib) => draft.copyWith(memberSwapMax: mib * memberLimitMib),
                  ),
                  onCommit: ctl.commitField,
                )
              : null,
          note: swapMaxNote(),
          error: ctl.fieldErrors['memberSwapMax'],
        ),
        // 4. 唤醒门槛
        _ChoiceLimitRow<MemberLimitKind>(
          title: '唤醒门槛',
          options: [
            (value: MemberLimitKind.auto, label: formatAutoLimitLabel(autoWake)),
            (value: MemberLimitKind.custom, label: '自定义'),
            (value: MemberLimitKind.unlimited, label: '不限'),
          ],
          selected: draft.wakeMinAvailable.kind,
          editable: editable,
          onSelect: (kind) {
            final nextVal = switch (kind) {
              MemberLimitKind.auto => const MemberLimitValue.auto(),
              MemberLimitKind.unlimited => const MemberLimitValue.unlimited(),
              MemberLimitKind.custom => MemberLimitValue.bytes(
                draft.wakeMinAvailable.bytes ?? (defaultCustomMib(autoWake, 1024) * memberLimitMib),
              ),
            };
            if (nextVal.isCustom) {
              _setText(_wakeMinCtl, '${bytesToMib(nextVal.bytes!)}');
            }
            ctl.selectImmediate(draft.copyWith(wakeMinAvailable: nextVal));
          },
          numberEditor: draft.wakeMinAvailable.isCustom
              ? _InlineNumberStepper(
                  fieldKey: const ValueKey('ml-wake-min'),
                  focusNode: _wakeMinFocus,
                  title: '唤醒门槛',
                  unit: 'MB',
                  controller: _wakeMinCtl,
                  value: bytesToMib(draft.wakeMinAvailable.bytes ?? (1024 * memberLimitMib)),
                  min: memberLimitMinMib,
                  max: memberLimitMaxMib,
                  step: 128,
                  enabled: editable,
                  hasError: ctl.fieldErrors.containsKey('wakeMinAvailable'),
                  onStep: (mib) {
                    _setText(_wakeMinCtl, '$mib');
                    ctl.stepTo(draft.copyWith(wakeMinAvailable: MemberLimitValue.bytes(mib * memberLimitMib)));
                  },
                  onChanged: (raw) => ctl.editFieldText(
                    'wakeMinAvailable',
                    raw,
                    (mib) => draft.copyWith(wakeMinAvailable: MemberLimitValue.bytes(mib * memberLimitMib)),
                  ),
                  onCommit: ctl.commitField,
                )
              : null,
          note: wakeMinNote(),
          error: ctl.fieldErrors['wakeMinAvailable'],
        ),
        // 5. 最多同时醒着的成员数
        _ChoiceLimitRow<bool>(
          title: '最多同时醒着的成员数',
          options: const [(value: false, label: '不限'), (value: true, label: '限制人数')],
          selected: draft.maxAwakeMembers != null,
          editable: editable,
          onSelect: (limited) {
            final nextCount = limited ? (draft.maxAwakeMembers ?? 4) : null;
            if (nextCount != null) {
              _setText(_maxAwakeCtl, '$nextCount');
            }
            ctl.selectImmediate(draft.copyWith(maxAwakeMembers: nextCount));
          },
          numberEditor: draft.maxAwakeMembers != null
              ? _InlineNumberStepper(
                  fieldKey: const ValueKey('ml-max-awake'),
                  focusNode: _maxAwakeFocus,
                  title: '最多同时醒着的成员数',
                  unit: '人',
                  controller: _maxAwakeCtl,
                  value: draft.maxAwakeMembers!,
                  min: 1,
                  max: memberLimitMaxAwake,
                  step: 1,
                  enabled: editable,
                  hasError: ctl.fieldErrors.containsKey('maxAwakeMembers'),
                  onStep: (count) {
                    _setText(_maxAwakeCtl, '$count');
                    ctl.stepTo(draft.copyWith(maxAwakeMembers: count));
                  },
                  onChanged: (raw) =>
                      ctl.editFieldText('maxAwakeMembers', raw, (count) => draft.copyWith(maxAwakeMembers: count)),
                  onCommit: ctl.commitField,
                )
              : null,
          note: maxAwakeNote(),
          error: ctl.fieldErrors['maxAwakeMembers'],
        ),
      ],
    );
  }
}

class _ChoiceLimitRow<T> extends StatelessWidget {
  const _ChoiceLimitRow({
    required this.title,
    required this.options,
    required this.selected,
    required this.editable,
    required this.onSelect,
    this.numberEditor,
    required this.note,
    this.error,
  });

  final String title;
  final List<({T value, String label})> options;
  final T selected;
  final bool editable;
  final ValueChanged<T> onSelect;
  final Widget? numberEditor;
  final String note;
  final String? error;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    return Padding(
      padding: EdgeInsets.symmetric(vertical: 10 * k, horizontal: setX * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8 * k,
        children: [
          Text(
            title,
            style: TapText.sans(13, height: 19.5, weight: FontWeight.w500, color: c.fg),
          ),
          Container(
            padding: EdgeInsets.all(2 * k),
            decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusMd * k)),
            child: Row(
              spacing: 2 * k,
              children: [
                for (final option in options)
                  _ChoiceSegment(
                    label: option.label,
                    semanticsLabel: '$title：${option.label}',
                    selected: option.value == selected,
                    enabled: editable,
                    dark: theme.dark,
                    onTap: () {
                      if (option.value != selected) onSelect(option.value);
                    },
                  ),
              ],
            ),
          ),
          ?numberEditor,
          Text(
            error ?? note,
            style: TapText.sans(11.1429, height: 17.2714, color: error != null ? c.destructive : c.mutedFg),
          ),
        ],
      ),
    );
  }
}

class _ChoiceSegment extends StatelessWidget {
  const _ChoiceSegment({
    required this.label,
    required this.semanticsLabel,
    required this.selected,
    required this.enabled,
    required this.dark,
    required this.onTap,
  });

  final String label;
  final String semanticsLabel;
  final bool selected;
  final bool enabled;
  final bool dark;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Expanded(
      child: FocusTap(
        onTap: enabled ? onTap : null,
        radius: TapSizes.radiusSm * k,
        unit: k,
        child: Semantics(
          container: true,
          button: true,
          enabled: enabled,
          selected: selected,
          label: semanticsLabel,
          onTap: enabled ? onTap : null,
          excludeSemantics: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: enabled ? onTap : null,
            child: Opacity(
              opacity: enabled ? 1.0 : 0.45,
              child: Container(
                height: 30 * k,
                padding: EdgeInsets.symmetric(horizontal: 6 * k),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: selected ? (dark ? c.borderStrong : c.panelBg) : null,
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                  boxShadow: selected
                      ? [
                          BoxShadow(
                            color: dark ? const Color(0x33000000) : const Color(0x1a141413),
                            blurRadius: 2 * k,
                            offset: Offset(0, k),
                          ),
                        ]
                      : null,
                ),
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(
                    11.6,
                    height: 17,
                    weight: selected ? FontWeight.w500 : FontWeight.w400,
                    color: selected ? c.fg : c.fg2,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _InlineNumberStepper extends StatelessWidget {
  const _InlineNumberStepper({
    required this.fieldKey,
    required this.focusNode,
    required this.title,
    required this.unit,
    required this.controller,
    required this.value,
    required this.min,
    required this.max,
    required this.step,
    required this.enabled,
    required this.hasError,
    required this.onStep,
    required this.onChanged,
    required this.onCommit,
  });

  final Key fieldKey;
  final FocusNode focusNode;
  final String title;
  final String unit;
  final TextEditingController controller;
  final int value;
  final int min;
  final int max;
  final int step;
  final bool enabled;
  final bool hasError;
  final ValueChanged<int> onStep;
  final ValueChanged<String> onChanged;
  final VoidCallback onCommit;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final hit = hitOf(context);
    final canLess = enabled && value > min;
    final canMore = enabled && value < max;
    return Row(
      spacing: 6 * k,
      children: [
        IconSquare(
          icon: TapIcon.minus,
          label: '减小$title',
          size: hit,
          glyph: 15,
          onTap: canLess ? () => onStep((value - step).clamp(min, max)) : null,
        ),
        SizedBox(
          width: 84 * k,
          child: CupertinoTextField(
            cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
            key: fieldKey,
            focusNode: focusNode,
            controller: controller,
            enabled: enabled,
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            textAlign: TextAlign.center,
            padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 6 * k),
            cursorColor: c.brand,
            style: TapText.mono(
              12.2,
              height: 16,
              color: enabled ? c.fg : c.mutedFg,
            ).copyWith(fontFeatures: metricTabular),
            decoration: BoxDecoration(
              color: c.bg,
              border: Border.all(color: hasError ? c.destructive : c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            ),
            onChanged: onChanged,
            onSubmitted: (_) => onCommit(),
            onTapOutside: (_) => FocusManager.instance.primaryFocus?.unfocus(),
          ),
        ),
        Text(unit, style: TapText.sans(11.5, height: 16, color: c.mutedFg)),
        IconSquare(
          icon: TapIcon.plus,
          label: '增大$title',
          size: hit,
          glyph: 15,
          onTap: canMore ? () => onStep((value + step).clamp(min, max)) : null,
        ),
      ],
    );
  }
}

class _PendingApplyBanner extends StatelessWidget {
  const _PendingApplyBanner({required this.headline, required this.detail, required this.onRefresh});

  final String headline;
  final String detail;
  final VoidCallback onRefresh;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final bg = mix(c.warning, theme.dark ? 0.16 : 0.10, c.surface, space: MixSpace.oklab);
    final border = mix(c.warning, theme.dark ? 0.42 : 0.35, c.border, space: MixSpace.oklab);
    final fg = mix(c.warning, theme.dark ? 0.88 : 0.72, c.fg, space: MixSpace.oklab);
    return Padding(
      padding: EdgeInsets.fromLTRB(setX * k, 0, setX * k, 10 * k),
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: 11 * k, vertical: 9 * k),
        decoration: BoxDecoration(
          color: bg,
          border: Border.all(color: border, width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 10 * k,
          children: [
            Padding(
              padding: EdgeInsets.only(top: 1.5 * k),
              child: TapIconView(TapIcon.triangleAlert, size: 15 * k, color: fg),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 2 * k,
                children: [
                  Text(
                    headline,
                    style: TapText.sans(12.2, height: 17.5, weight: FontWeight.w500, color: fg),
                  ),
                  Text(detail, style: TapText.sans(11.1429, height: 16.5, color: c.mutedFg)),
                ],
              ),
            ),
            TapButton(label: '刷新状态', small: true, onPressed: onRefresh),
          ],
        ),
      ),
    );
  }
}

class _InfoBanner extends StatelessWidget {
  const _InfoBanner({required this.icon, required this.text, required this.tone});

  final TapIcon icon;
  final String text;
  final MetricTone tone;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final accent = switch (tone) {
      MetricTone.warning => c.warning,
      MetricTone.destructive => c.destructive,
      MetricTone.success => c.success,
      MetricTone.brand => c.brand,
      MetricTone.neutral => c.mutedFg,
    };
    final bg = mix(accent, theme.dark ? 0.14 : 0.08, c.surface, space: MixSpace.oklab);
    final fg = mix(accent, theme.dark ? 0.85 : 0.72, c.fg, space: MixSpace.oklab);
    return Padding(
      padding: EdgeInsets.fromLTRB(setX * k, 0, setX * k, 10 * k),
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
        decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(TapSizes.radiusMd * k)),
        child: Row(
          spacing: 8 * k,
          children: [
            TapIconView(icon, size: 14 * k, color: fg),
            Expanded(
              child: Text(text, style: TapText.sans(11.4, height: 16.5, color: fg)),
            ),
          ],
        ),
      ),
    );
  }
}

class _ModeRow extends StatelessWidget {
  const _ModeRow({
    required this.value,
    required this.supported,
    required this.canSelectAuto,
    required this.editable,
    required this.onChanged,
  });

  final MemoryGuardMode value;
  final bool supported;
  final bool canSelectAuto;
  final bool editable;
  final ValueChanged<MemoryGuardMode> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final note = !supported
        ? '此系统暂不支持内存保护，不可启用自动结束。'
        : !canSelectAuto
        ? '当前执行环境不具备自动结束条件，仅支持提醒模式。'
        : '关闭时不介入；仅提醒在满足下方条件时留记录并发送通知（5 分钟内最多提醒一次），不结束任何程序；自动结束在满足条件时结束会话中占用最多的工作子程序。';
    return Padding(
      padding: EdgeInsets.symmetric(vertical: 10 * k, horizontal: setX * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8 * k,
        children: [
          Text('保护模式', style: TapText.sans(13, height: 19.5, color: c.fg)),
          Container(
            padding: EdgeInsets.all(2 * k),
            decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusMd * k)),
            child: Row(
              spacing: 2 * k,
              children: [
                for (final mode in MemoryGuardMode.values)
                  _ModeSegment(
                    mode: mode,
                    selected: value == mode,
                    enabled: editable && (mode != MemoryGuardMode.auto || canSelectAuto),
                    dark: theme.dark,
                    onTap: () => onChanged(mode),
                  ),
              ],
            ),
          ),
          Text(note, style: TapText.sans(11.1429, height: 17.2714, color: c.mutedFg)),
        ],
      ),
    );
  }
}

class _ModeSegment extends StatelessWidget {
  const _ModeSegment({
    required this.mode,
    required this.selected,
    required this.enabled,
    required this.dark,
    required this.onTap,
  });

  final MemoryGuardMode mode;
  final bool selected;
  final bool enabled;
  final bool dark;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Expanded(
      child: FocusTap(
        onTap: enabled ? onTap : null,
        radius: TapSizes.radiusSm * k,
        unit: k,
        child: Semantics(
          container: true,
          button: true,
          enabled: enabled,
          selected: selected,
          label: mode.label,
          onTap: enabled ? onTap : null,
          excludeSemantics: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: enabled ? onTap : null,
            child: Opacity(
              opacity: enabled ? 1.0 : 0.42,
              child: Container(
                height: 30 * k,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: selected ? (dark ? c.borderStrong : c.panelBg) : null,
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                  boxShadow: selected
                      ? [
                          BoxShadow(
                            color: dark ? const Color(0x33000000) : const Color(0x1a141413),
                            blurRadius: 2 * k,
                            offset: Offset(0, k),
                          ),
                        ]
                      : null,
                ),
                child: Text(
                  mode.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(
                    11.8,
                    height: 17,
                    weight: selected ? FontWeight.w500 : FontWeight.w400,
                    color: selected ? c.fg : c.fg2,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _LiveMetricsBlock extends StatelessWidget {
  const _LiveMetricsBlock({
    required this.thresholds,
    required this.thresholdL,
    required this.sample,
    required this.psiAvailable,
  });

  final MemoryGuardThresholds thresholds;
  final double? thresholdL;
  final MemoryGuardSample sample;
  final bool psiAvailable;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final lText = thresholdL != null
        ? '${memoryText(thresholdL!)}（${thresholds.availablePercent}% / 上限 ${thresholds.capMib} MB）'
        : '上限 ${thresholds.capMib} MB（等待总内存数据）';
    final availText = sample.availableBytes != null
        ? sample.totalBytes != null
              ? '${memoryText(sample.availableBytes!)} / ${memoryText(sample.totalBytes!)}'
              : memoryText(sample.availableBytes!)
        : '暂未读取';
    final psiText = psiAvailable
        ? '部分受阻 ${formatPsiPercent(sample.psiSomeAvg10)} · 全部受阻 ${formatPsiPercent(sample.psiFullAvg10)}'
        : '不可用';

    return Padding(
      padding: EdgeInsets.symmetric(vertical: 10 * k, horizontal: setX * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          _MetricLine(label: '当前触发基准线', value: lText, mono: true),
          _MetricLine(label: '当前可用内存', value: availText, mono: true),
          _MetricLine(label: '当前内存压力', value: psiText, mono: psiAvailable),
          if (!psiAvailable)
            Text('当前系统内核未提供内存压力数据，仅按可用内存阈值触发。', style: TapText.sans(11.1429, height: 16.5, color: c.mutedFg)),
        ],
      ),
    );
  }
}

class _MetricLine extends StatelessWidget {
  const _MetricLine({required this.label, required this.value, this.mono = false});

  final String label;
  final String value;
  final bool mono;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Row(
      spacing: 12 * k,
      children: [
        Text(label, style: TapText.sans(12.2, height: 18, color: c.mutedFg)),
        Expanded(
          child: Text(
            value,
            textAlign: TextAlign.right,
            style: (mono ? TapText.mono(11.8, height: 17, color: c.fg) : TapText.sans(12.2, height: 18, color: c.fg))
                .copyWith(fontFeatures: metricTabular),
          ),
        ),
      ],
    );
  }
}

class _ThresholdFieldRow extends StatelessWidget {
  const _ThresholdFieldRow({
    required this.fieldKey,
    required this.title,
    required this.rangeNote,
    required this.unit,
    required this.controller,
    required this.value,
    required this.min,
    required this.max,
    required this.step,
    required this.enabled,
    required this.error,
    required this.onChanged,
    required this.onStep,
    required this.onCommit,
  });

  final Key fieldKey;
  final String title;
  final String rangeNote;
  final String unit;
  final TextEditingController controller;
  final int value;
  final int min;
  final int max;
  final int step;
  final bool enabled;
  final String? error;
  final ValueChanged<String> onChanged;
  final ValueChanged<int> onStep;
  final VoidCallback onCommit;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final hit = hitOf(context);
    final canLess = enabled && value > min;
    final canMore = enabled && value < max;
    return Padding(
      padding: EdgeInsets.symmetric(vertical: 10 * k, horizontal: setX * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8 * k,
        children: [
          Row(
            spacing: 10 * k,
            children: [
              Expanded(
                child: Text(
                  title,
                  style: TapText.sans(13, height: 19.5, weight: FontWeight.w500, color: c.fg),
                ),
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 4 * k,
                children: [
                  IconSquare(
                    icon: TapIcon.minus,
                    label: '减小$title',
                    size: hit,
                    glyph: 15,
                    onTap: canLess ? () => onStep((value - step).clamp(min, max)) : null,
                  ),
                  SizedBox(
                    width: 58 * k,
                    child: Focus(
                      onFocusChange: (focused) {
                        if (!focused) onCommit();
                      },
                      child: CupertinoTextField(
                        cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                        key: fieldKey,
                        controller: controller,
                        enabled: enabled,
                        keyboardType: TextInputType.number,
                        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                        textAlign: TextAlign.center,
                        padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 5 * k),
                        cursorColor: c.brand,
                        style: TapText.mono(
                          12.2,
                          height: 16,
                          color: enabled ? c.fg : c.mutedFg,
                        ).copyWith(fontFeatures: metricTabular),
                        decoration: BoxDecoration(
                          color: c.bg,
                          border: Border.all(color: error != null ? c.destructive : c.border, width: k),
                          borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                        ),
                        onChanged: onChanged,
                        onSubmitted: (_) => onCommit(),
                        onTapOutside: (_) => FocusManager.instance.primaryFocus?.unfocus(),
                      ),
                    ),
                  ),
                  SizedBox(
                    width: 28 * k,
                    child: Text(unit, style: TapText.sans(11.5, height: 16, color: c.mutedFg)),
                  ),
                  IconSquare(
                    icon: TapIcon.plus,
                    label: '增大$title',
                    size: hit,
                    glyph: 15,
                    onTap: canMore ? () => onStep((value + step).clamp(min, max)) : null,
                  ),
                ],
              ),
            ],
          ),
          Text(
            error ?? rangeNote,
            style: TapText.sans(11.1429, height: 17.2714, color: error != null ? c.destructive : c.mutedFg),
          ),
        ],
      ),
    );
  }
}

class _LastIncidentRow extends StatelessWidget {
  const _LastIncidentRow({required this.incident, required this.now});

  final MemoryGuardIncident incident;
  final DateTime now;

  String _plainTriggerText() {
    return memoryGuardIncidentTriggerText(incident)
        .replaceFirst('PSI some ', '内存压力 部分受阻 ')
        .replaceFirst(' / full ', ' / 全部受阻 ');
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final time = formatMemoryGuardTime(incident.updatedAt ?? incident.at, now: now);
    final headline = memoryGuardIncidentHeadline(incident);
    final trigger = _plainTriggerText();
    return Padding(
      padding: EdgeInsets.symmetric(vertical: 10 * k, horizontal: setX * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 4 * k,
        children: [
          Row(
            spacing: 8 * k,
            children: [
              Text(
                '最近记录',
                style: TapText.sans(12.2, height: 18, weight: FontWeight.w500, color: c.fg),
              ),
              const Spacer(),
              Text(time, style: TapText.mono(11.1429, height: 16, color: c.mutedFg)),
            ],
          ),
          Text(headline, style: TapText.sans(12.2, height: 18, color: c.fg)),
          Text(trigger, style: TapText.sans(11.1429, height: 16.5, color: c.mutedFg)),
        ],
      ),
    );
  }
}
