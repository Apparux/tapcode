// 帳號的用量重置（額度小框的第二層「重置次数」，後端問 CLI 自己，見 server/src/resets.rs）：查到的與用掉一次之後
// 怎麼寫出來。對應 web/src/limitResets.ts，逐行搬過來；測試在 test/logic/limit_resets_test.dart（搬自
// web/src/limitResets.test.ts）。
import 'limits.dart' show resetClock;

int? _seconds(Object? value) => value is num && value != 0 ? value.toInt() : null;

String? _text(Object? value) => value is String ? value : null;

/// 可用的一次重置。
class ResetCredit {
  const ResetCredit({required this.id, this.title, this.description, this.grantedAt, this.expiresAt});

  factory ResetCredit.fromJson(Map<String, dynamic> json) => ResetCredit(
    id: json['id'] as String? ?? '',
    title: _text(json['title']),
    description: _text(json['description']),
    grantedAt: _seconds(json['grantedAt']),
    expiresAt: _seconds(json['expiresAt']),
  );

  final String id;
  final String? title;
  final String? description;

  /// 何時給的、何時到期（Unix 秒；不會到期的沒有）。
  final int? grantedAt;
  final int? expiresAt;
}

class Resets {
  const Resets({required this.available, required this.credits});

  factory Resets.fromJson(Map<String, dynamic> json) => Resets(
    available: json['available'] is num ? (json['available'] as num).toInt() : null,
    credits: [
      for (final credit in json['credits'] is List ? json['credits'] as List : const [])
        if (credit is Map) ResetCredit.fromJson(credit.cast<String, dynamic>()),
    ],
  );

  /// 還能用幾次；CLI 沒有給這項資訊時是 null。
  final int? available;

  /// 可用的每一次（CLI 可能只列前幾次）。
  final List<ResetCredit> credits;
}

/// 用掉一次的結果：已重置、現在不需要重置（沒用掉）、沒有次數、同一次已經用過。
enum ResetOutcome {
  reset,
  nothingToReset,
  noCredit,
  alreadyRedeemed;

  /// 後端回的名稱（`reset`、`nothingToReset`…）；認不得的是 null。
  static ResetOutcome? named(Object? name) => values.where((outcome) => outcome.name == name).firstOrNull;
}

/// 第二層最上面一行：還有幾次。
String resetsSummary(Resets resets) {
  final available = resets.available;
  if (available == null) return '账号未提供重置次数的信息';
  return available != 0 ? '可用 $available 次' : '无可用的重置次数';
}

/// 一次重置的名稱與日期：沒有名稱時寫「第 N 次」；「11/12 获得 · 11/20 18:30 到期」，不會到期的寫「不会过期」。
({String title, String when}) creditText(ResetCredit credit, int index, [DateTime? now]) {
  final grantedAt = credit.grantedAt;
  final granted = grantedAt != null ? DateTime.fromMillisecondsSinceEpoch(grantedAt * 1000) : null;
  final expiresAt = credit.expiresAt;
  final parts = [
    if (granted != null) '${granted.month}/${granted.day} 获得',
    expiresAt != null ? '${resetClock(expiresAt, now)} 到期' : '不会过期',
  ];
  final title = credit.title?.trim() ?? '';
  return (title: title.isNotEmpty ? title : '第 ${index + 1} 次', when: parts.join(' · '));
}

/// 用掉一次之後的說明（`left` 是之後還有幾次，問不到時省略；`name` 是 CLI 的名稱）。
String outcomeText(ResetOutcome outcome, int? left, String name) => switch (outcome) {
  ResetOutcome.reset => '已重置额度${left != null ? '，剩余 $left 次' : ''}。额度数字将在 $name 下次回报后更新。',
  ResetOutcome.nothingToReset => '当前额度无需重置，未消耗次数。',
  ResetOutcome.noCredit => '这次重置已不可用，请重新查询。',
  ResetOutcome.alreadyRedeemed => '这次重置已完成。',
};
