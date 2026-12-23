// 各 CLI 小頁的卡片（cli/doc_parts.dart）：相鄰兩個欄位之間一條接縫（上下各 12、從字的左緣畫起），其他東西之間隔 16；
// 分段的小標題與卡片裡的字左緣對齊；電腦上欄位名稱與右邊第一個控制項的字置中對齊（右邊疊了好幾個控制項時名稱不懸在中間）。
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/cli/doc_parts.dart';
import 'package:tap_code/ui/agent_pages.dart' show AutoText, CardFrame, DocNote;
import 'package:tap_code/ui/tap_select.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'pages_fakes.dart' show named, pagesApp;

const _options = [('', '不设'), ('low', 'Low')];

Future<void> _pump(WidgetTester tester, Widget child, {bool touch = false}) async {
  tester.view.physicalSize = touch ? const Size(390, 844) : const Size(900, 700);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    pagesApp(
      UiScale(
        touch: touch,
        child: Align(
          alignment: Alignment.topLeft,
          child: Padding(padding: const EdgeInsets.all(20), child: child),
        ),
      ),
      Brightness.light,
    ),
  );
  await tester.pump();
}

Widget _field(String label, {String? hint, List<Widget>? children}) => DocField(
  key: ValueKey(label),
  label: label,
  hint: hint,
  children: children ?? [TapSelect<String>(label: '$label 的选项', value: '', options: _options, onChanged: (_) {})],
);

void main() {
  for (final touch in [false, true]) {
    // getRect 是畫面上的座標：電腦上整個畫面放大 14/13，CSS 像素量出來正好是原數。
    const k = 1.0;
    testWidgets('相鄰兩個欄位之間一條接縫（12 + 1 + 12），欄位與其他東西之間隔 16（${touch ? '手機' : '電腦'}）', (tester) async {
      await _pump(
        tester,
        SizedBox(
          width: touch ? 350 : 640,
          child: DocFieldCard(
            children: [
              _field('模型'),
              _field('思考强度'),
              const Text('其他内容', key: ValueKey('other')),
            ],
          ),
        ),
        touch: touch,
      );
      final first = tester.getRect(find.byKey(const ValueKey('模型')));
      final second = tester.getRect(find.byKey(const ValueKey('思考强度')));
      final other = tester.getRect(find.byKey(const ValueKey('other')));
      expect(second.top - first.bottom, moreOrLessEquals(25 * k, epsilon: 0.1));
      expect(other.top - second.bottom, moreOrLessEquals(16 * k, epsilon: 0.1));
      // 接縫從字的左緣畫到卡片右邊（不碰左框）。
      // 接縫是一條 1 CSS 像素高的線（電腦上的版面單位是 13/14）。
      final seam = find.byWidgetPredicate(
        (widget) =>
            widget is Container &&
            widget.color != null &&
            widget.constraints?.minHeight == widget.constraints?.maxHeight &&
            (widget.constraints?.maxHeight ?? 0) == (touch ? 1.0 : desktopPx),
      );
      expect(seam, findsOneWidget);
      final line = tester.getRect(seam);
      final card = tester.getRect(find.byType(CardFrame));
      expect(line.left, moreOrLessEquals(first.left, epsilon: 0.1));
      expect(line.right, moreOrLessEquals(card.right - k, epsilon: 0.1));
    });
  }

  testWidgets('電腦上欄位名稱與右邊第一個控制項置中對齊；右邊疊了說明時名稱仍在上面', (tester) async {
    await _pump(
      tester,
      SizedBox(
        width: 640,
        child: DocFieldCard(
          children: [
            _field('思考强度', hint: 'effortLevel'),
            _field(
              '工具权限',
              children: [
                TapSelect<String>(label: '工具权限 的选项', value: '', options: _options, onChanged: (_) {}),
                const DocNote('第一行说明\n第二行说明\n第三行说明'),
              ],
            ),
          ],
        ),
      ),
    );
    for (final label in ['思考强度', '工具权限']) {
      final name = tester.getRect(find.text(label));
      final select = tester.getRect(named('$label 的选项').first);
      expect(name.center.dy, moreOrLessEquals(select.center.dy, epsilon: 0.5), reason: label);
      expect(name.right, lessThan(select.left));
    }
  });

  for (final touch in [false, true]) {
    testWidgets('輸入框與下拉選單同高：電腦 34、觸控 40（字的行高不跟著縮放也不會撐高）（${touch ? '手機' : '電腦'}）', (tester) async {
      await _pump(
        tester,
        SizedBox(
          width: touch ? 350 : 640,
          child: DocFieldCard(
            children: [
              _field('思考强度'),
              _field(
                '模型',
                children: [AutoText(label: '模型的值', value: 'opus', onCommit: (_) {})],
              ),
              _field(
                '密钥',
                children: [AutoText(label: '密钥的值', value: 'sk-test', secret: true, onCommit: (_) {})],
              ),
            ],
          ),
        ),
        touch: touch,
      );
      final height = touch ? 40.0 : 34.0;
      expect(tester.getRect(named('思考强度 的选项').first).height, moreOrLessEquals(height, epsilon: 0.1));
      expect(tester.getRect(named('模型的值').first).height, moreOrLessEquals(height, epsilon: 0.1));
      expect(tester.getRect(named('密钥的值').first).height, moreOrLessEquals(height, epsilon: 0.1));
    });
  }

  testWidgets('手機上名稱在上、控制項在下，控制項撐滿', (tester) async {
    await _pump(tester, SizedBox(width: 350, child: DocFieldCard(children: [_field('模型')])), touch: true);
    final name = tester.getRect(find.text('模型'));
    final select = tester.getRect(named('模型 的选项').first);
    expect(select.top, greaterThan(name.bottom));
    expect(select.left, moreOrLessEquals(name.left, epsilon: 0.1));
    expect(select.height, moreOrLessEquals(40, epsilon: 0.1));
  });

  testWidgets('分段：一段一張卡，小標題是標題、與卡片裡的字左緣對齊，說明在卡片下面', (tester) async {
    final handle = tester.ensureSemantics();
    await _pump(
      tester,
      SizedBox(
        width: 640,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DocSection(children: [_field('模型')]),
            DocSection(title: '模型对应', subtitle: '连接中转站或其他供应商时使用', note: '留空时沿用原名', children: [_field('Opus')]),
          ],
        ),
      ),
    );
    expect(find.byType(CardFrame), findsNWidgets(2));
    final title = tester.getRect(find.text('模型对应'));
    final subtitle = tester.getRect(find.text('连接中转站或其他供应商时使用'));
    final name = tester.getRect(find.text('Opus'));
    final cards = find.byType(CardFrame);
    expect(title.left, moreOrLessEquals(name.left, epsilon: 0.1));
    expect(subtitle.top, greaterThanOrEqualTo(title.bottom));
    expect(tester.getRect(cards.at(1)).top, greaterThan(subtitle.bottom));
    expect(tester.getRect(find.text('留空时沿用原名')).top, greaterThan(tester.getRect(cards.at(1)).bottom));
    expect(tester.getSemantics(find.text('模型对应')), matchesSemantics(label: '模型对应', isHeader: true));
    handle.dispose();
  });
}
