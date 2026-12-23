// 等你卡片按下決定之後走哪一條路（logic/approval_flow.dart）：會話頁與團隊頁共用同一份判斷。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart' show ApiError;
import 'package:tap_code/api/models.dart' show ApprovalOption;
import 'package:tap_code/cli/index.dart' show cliOf;
import 'package:tap_code/logic/approval_flow.dart';

void main() {
  final claude = cliOf('claude');
  final codex = cliOf('codex');

  test('权限请求：交给 hook；在终端里选时只有等 hook 回了才在终端问的 CLI 先交回', () {
    expect(approvalPlan(drive: false, cli: claude, decision: Decision.allow), (
      route: ApprovalRoute.handOver,
      release: false,
      stopAfter: false,
    ));
    expect(approvalPlan(drive: false, cli: claude, decision: Decision.terminal).release, isFalse);
    expect(approvalPlan(drive: false, cli: codex, decision: Decision.terminal), (
      route: ApprovalRoute.terminal,
      release: true,
      stopAfter: false,
    ));
  });

  test('没写理由的拒绝：hook 停不下来的 CLI（Codex）交回之后按中断键；写了说明的不停', () {
    expect(approvalPlan(drive: false, cli: codex, decision: Decision.deny).stopAfter, isTrue);
    expect(approvalPlan(drive: false, cli: codex, decision: Decision.deny, message: '   ').stopAfter, isTrue);
    expect(approvalPlan(drive: false, cli: codex, decision: Decision.deny, message: '改用 npm ci').stopAfter, isFalse);
    expect(approvalPlan(drive: false, cli: claude, decision: Decision.deny).stopAfter, isFalse);
    expect(approvalPlan(drive: false, cli: codex, decision: Decision.allow).stopAfter, isFalse);
  });

  test('Claude Code 的提问：答案交给 hook，不回答是拒绝', () {
    expect(approvalPlan(drive: false, cli: claude, decision: Decision.answer, answered: true), (
      route: ApprovalRoute.handOver,
      release: false,
      stopAfter: false,
    ));
    expect(approvalPlan(drive: false, cli: claude, decision: Decision.deny).route, ApprovalRoute.handOver);
  });

  test('在终端里替你选的提问（Codex）：照答案选、不回答停下这一轮、在终端里答先交回', () {
    expect(
      approvalPlan(drive: true, cli: codex, decision: Decision.answer, answered: true).route,
      ApprovalRoute.driveAnswers,
    );
    expect(approvalPlan(drive: true, cli: codex, decision: Decision.answer).route, ApprovalRoute.skipQuestion);
    expect(approvalPlan(drive: true, cli: codex, decision: Decision.deny).route, ApprovalRoute.skipQuestion);
    expect(approvalPlan(drive: true, cli: codex, decision: Decision.terminal), (
      route: ApprovalRoute.terminal,
      release: true,
      stopAfter: false,
    ));
    // 適配器沒有 `questions` 的 CLI：照一般的請求交給 hook。
    expect(
      approvalPlan(drive: true, cli: claude, decision: Decision.answer, answered: true).route,
      ApprovalRoute.handOver,
    );
    expect(approvalPlan(drive: true, cli: null, decision: Decision.terminal).release, isFalse);
  });

  // ---- agy 的終端畫面審批 ----
  final agy = cliOf('agy');

  test('终端画面审批：在终端里选一律先交回 terminal，其他决定照常交给后端', () {
    expect(approvalPlan(drive: false, cli: agy, decision: Decision.terminal, screen: true), (
      route: ApprovalRoute.terminal,
      release: true,
      stopAfter: false,
    ));
    // 經 hook 交來的請求不受影響。
    expect(approvalPlan(drive: false, cli: claude, decision: Decision.terminal).release, isFalse);
    expect(approvalPlan(drive: false, cli: agy, decision: Decision.allow, screen: true).route, ApprovalRoute.handOver);
    expect(
      approvalPlan(drive: false, cli: agy, decision: Decision.answer, answered: true, screen: true).route,
      ApprovalRoute.handOver,
    );
  });

  test('原生选项照后端辨识的语意交回决定；写入设置文件也是允许，认不出的不提供', () {
    ApprovalOption option(String? role) => ApprovalOption(index: 0, label: 'x', role: role);
    expect(optionDecision(option('allow')), Decision.allow);
    expect(optionDecision(option('allowSession')), Decision.allowSession);
    expect(optionDecision(option('persist')), Decision.allow);
    expect(optionDecision(option('deny')), Decision.deny);
    expect(optionDecision(option(null)), isNull);
    expect(optionDecision(option('plan')), isNull);
  });

  test('作答内容：终端画面审批带页面的输入权、选项序号与写入设置的确认；hook 审批不带输入权', () {
    expect(
      approvalBody(
        decision: Decision.allow,
        option: 2,
        persist: true,
        screen: true,
        control: (page: 'pg-1', ownerKey: 'ok-1'),
      ),
      {'decision': 'allow', 'optionIndex': 2, 'allowPersist': true, 'page': 'pg-1', 'ownerKey': 'ok-1'},
    );
    expect(
      approvalBody(
        decision: Decision.deny,
        message: '改用 npm ci',
        screen: true,
        control: (page: 'pg-1', ownerKey: null),
      ),
      {'decision': 'deny', 'message': '改用 npm ci', 'page': 'pg-1'},
    );
    expect(
      approvalBody(decision: Decision.answer, answers: {'用哪个？': 'SQLite'}, control: (page: 'pg-1', ownerKey: 'ok-1')),
      {
        'decision': 'answer',
        'answers': {'用哪个？': 'SQLite'},
      },
    );
    // 沒確認寫入設定時不帶 allowPersist。
    expect(approvalBody(decision: Decision.allow, option: 0, screen: true), {'decision': 'allow', 'optionIndex': 0});
  });

  test('作答失败照代码分成七种，旧的后端没有代码的 409 当成已处理', () {
    ApprovalFailure failure(int status, String? code, [String message = '后端的说明']) =>
        approvalFailure(ApiError(message, status, code == null ? null : {'code': code, 'error': message}));
    expect(failure(400, 'invalid_request').kind, ApprovalFailureKind.invalid);
    expect(failure(409, 'approval_already_handled').kind, ApprovalFailureKind.handled);
    expect(failure(409, 'approval_in_progress').kind, ApprovalFailureKind.inProgress);
    expect(failure(409, 'approval_prompt_changed').kind, ApprovalFailureKind.changed);
    expect(failure(409, 'approval_terminal_required').kind, ApprovalFailureKind.terminal);
    expect(failure(409, 'input_control_required').kind, ApprovalFailureKind.inputControl);
    expect(failure(409, 'terminal_input_busy').kind, ApprovalFailureKind.busy);
    expect(failure(409, null).kind, ApprovalFailureKind.handled);
    expect(failure(404, null).kind, ApprovalFailureKind.other);
    expect(failure(500, null).kind, ApprovalFailureKind.other);
    expect(approvalFailure(StateError('x')).kind, ApprovalFailureKind.other);
    // 顯示後端的說明；沒有時給書面的預設說明。
    expect(failure(409, 'approval_terminal_required', '终端停在第 2 题').message, '终端停在第 2 题');
    expect(failure(409, 'terminal_input_busy', '').message, '终端正在操作，请稍后重试');
  });

  test('等你的宽限：后端带着 waitGraceSince 时最多挡 3 秒（照本机时间），换了一次宽限重新算，不带时不挡', () {
    final grace = WaitGrace();
    final t0 = DateTime(2026, 12, 8, 10);
    expect(grace.hold(null, t0), isNull);
    expect(grace.hold(1000, t0), const Duration(seconds: 3));
    expect(grace.hold(1000, t0.add(const Duration(milliseconds: 1200))), const Duration(milliseconds: 1800));
    // 後端的時間跟本機差很多也一樣：照本機第一次看到的時間算。
    expect(grace.hold(1000, t0.add(const Duration(seconds: 3))), isNull);
    expect(grace.hold(1000, t0.add(const Duration(seconds: 10))), isNull);
    // 後端不帶了：不擋；下一次寬限重新算。
    expect(grace.hold(null, t0.add(const Duration(seconds: 11))), isNull);
    expect(grace.hold(9000, t0.add(const Duration(seconds: 12))), const Duration(seconds: 3));
    expect(grace.hold(9500, t0.add(const Duration(seconds: 13))), const Duration(seconds: 3));
  });

  test('终端画面审批由执行内核负责：以那台 /info 的旗标为主（只对走终端画面审批的 CLI），会话快照的栏位为补充', () {
    const on = {'screenApprovals': true};
    expect(screenApprovalsOwned(capabilities: on, cli: agy, session: false), isTrue);
    // Claude Code、Codex 不走终端画面审批：服务器有旗标也不算。
    expect(screenApprovalsOwned(capabilities: on, cli: claude, session: false), isFalse);
    expect(screenApprovalsOwned(capabilities: const {}, cli: agy, session: false), isFalse);
    expect(screenApprovalsOwned(capabilities: const {'screenApprovals': 'yes'}, cli: agy, session: false), isFalse);
    expect(screenApprovalsOwned(capabilities: const {}, cli: agy, session: true), isTrue);
    expect(screenApprovalsOwned(capabilities: const {}, cli: null, session: false), isFalse);
  });
}
