// 搬自 web/src/limitResets.test.ts：同一批案例、同樣的預期值；另加後端回應的讀法。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/limit_resets.dart';

void main() {
  group('用量重置', () {
    final now = DateTime(2026, 11, 6, 21, 0);
    int at(int day, int hour) => DateTime(2026, 11, day, hour, 30).millisecondsSinceEpoch ~/ 1000;

    test('最上面寫還有幾次；沒有、沒給資訊時照實寫', () {
      expect(resetsSummary(const Resets(available: 2, credits: [])), '可用 2 次');
      expect(resetsSummary(const Resets(available: 0, credits: [])), '无可用的重置次数');
      expect(resetsSummary(const Resets(available: null, credits: [])), '账号未提供重置次数的信息');
    });

    test('每一次寫名稱（沒有時「第 N 次」）、何時獲得、何時到期，不會到期的照實寫', () {
      expect(
        creditText(ResetCredit(id: 'a', title: ' Full reset ', grantedAt: at(3, 9), expiresAt: at(12, 18)), 0, now),
        (title: 'Full reset', when: '11/3 获得 · 11/12 18:30 到期'),
      );
      expect(creditText(ResetCredit(id: 'b', grantedAt: at(5, 9)), 1, now), (title: '第 2 次', when: '11/5 获得 · 不会过期'));
      expect(creditText(ResetCredit(id: 'c', expiresAt: at(6, 22)), 2, now).when, '今天 22:30 到期');
    });

    test('用掉一次之後：重置了寫剩幾次與額度什麼時候更新，沒用掉的寫原因', () {
      expect(outcomeText(ResetOutcome.reset, 1, 'X'), '已重置额度，剩余 1 次。额度数字将在 X 下次回报后更新。');
      expect(outcomeText(ResetOutcome.reset, null, 'X'), '已重置额度。额度数字将在 X 下次回报后更新。');
      expect(outcomeText(ResetOutcome.nothingToReset, 2, 'X'), '当前额度无需重置，未消耗次数。');
      expect(outcomeText(ResetOutcome.noCredit, 0, 'X'), '这次重置已不可用，请重新查询。');
      expect(outcomeText(ResetOutcome.alreadyRedeemed, 0, 'X'), '这次重置已完成。');
    });
  });

  test('後端的回應（server/src/resets.rs）：沒有的欄位省略、名稱是空白時寫「第 N 次」、認不得的結果是 null', () {
    final resets = Resets.fromJson({
      'available': 3,
      'credits': [
        {'id': 'rc_1', 'title': 'Full reset', 'grantedAt': 1793900000, 'expiresAt': 1794500000},
        {'id': 'rc_2', 'title': '  ', 'grantedAt': 1793950000},
        'not a credit',
      ],
    });
    expect(resets.available, 3);
    expect([for (final credit in resets.credits) credit.id], ['rc_1', 'rc_2']);
    expect(resets.credits.first.expiresAt, 1794500000);
    expect(resets.credits.last.expiresAt, isNull);
    expect(creditText(resets.credits.last, 1).title, '第 2 次');
    expect(Resets.fromJson({'available': null, 'credits': []}).available, isNull);
    expect(Resets.fromJson(const {}).credits, isEmpty);
    expect(ResetOutcome.named('nothingToReset'), ResetOutcome.nothingToReset);
    expect(ResetOutcome.named('somethingNew'), isNull);
  });
}
