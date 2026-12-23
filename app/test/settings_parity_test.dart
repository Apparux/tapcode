// 設定數頁之版面尺寸與細節對照測試：首頁 Agent
// 的「可更新」與执行机器的省略、日志上面那一排的排法、字體選擇頁的位置與卡高、对话解析 CLI 頁的段距、性能頁的「这台」、
// Agent 清單的列高與說明、添加服务器（電腦）的欄位高。網頁端的數字是 app/tool/spec/measure.mjs 的 settings 情境量的（手機
// 402×874、電腦 1280×860；對話解析加 `PARSER=1`，資料跟 parser_page_test.dart 的 parserInfo 同一份）。測試的字是打包的
// Inter 加思源黑體，網頁端是系統字：照字寬排的（省略、換行）只比位置與高，不比寬。
import 'package:clock/clock.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/pages/settings/parts.dart' show MetaLine, ellipsize, metaParts;
import 'package:tap_code/state/render_timing.dart';
import 'package:tap_code/ui/controls.dart' show TapCheckBox;

import 'golden_tones.dart';
import 'parser_page_test.dart' show parserInfo;
import 'settings_test.dart' show open, tapText;

Rect _rect(WidgetTester tester, Finder finder) => tester.getRect(finder);

/// 在最上面那一頁（手機推入的、電腦右邊那一欄）裡找字：底下那一頁也有同樣的字。
Finder _last(String text) => find.text(text).last;

void main() {
  setUp(RenderTiming.instance.reset);

  group('首頁的摘要', () {
    test('一行放不下時最後一段至少留第一個字加「…」，前面那段跟著截短', () {
      // 每個字 10 寬（「…」也是），兩段之間的圓點加間隔 15。
      double width(String text) => text.characters.length * 10.0;
      expect(metaParts(['aaaa', 'bbbb'], 200, 15, width), ['aaaa', 'bbbb']);
      // 只有最後一段放不下：照 CSS 只截它。
      expect(metaParts(['aaaa', 'bbbbbbbb'], 100, 15, width), ['aaaa', 'bbb…']);
      // 前面那段太長，最後一段只剩「b…」還放不下：前面那段也截短。
      expect(metaParts(['aaaaaaaaaa', 'bbbb'], 100, 15, width), ['aaaaa…', 'b…']);
      // 三段：從倒數第二段往前截。
      expect(metaParts(['aaaaaaaa', 'cccccccc', 'bb'], 100, 15, width), ['aa…', 'c…', 'bb']);
      expect(ellipsize('执行身份 root', 25, width), '执…');
      expect(ellipsize('执行身份 root', 5, width), '执…');
    });

    for (final brightness in lightOnly) {
      testWidgets('Agent 寫「可更新：Claude Code 2.1.325」，执行机器的兩段各自省略（${brightness.name}）', (tester) async {
        await open(
          tester,
          brightness: brightness,
          extra: (method, path, body) => switch ((method, path)) {
            ('GET', '/agents/claude/release') => {'current': '2.1.321', 'latest': '2.1.325', 'newer': true},
            _ => null,
          },
        );
        expect(find.bySemanticsLabel('Agent，Claude Code、Codex，可更新：Claude Code 2.1.325'), findsOneWidget);
        // 主機名稱很長（打包的 Inter 比網頁端的系統字寬）：後面的「执行身份 root」至少留「执…」，不整段不見。
        final line = find.descendant(of: find.bySemanticsLabel(RegExp(r'^执行机器，')), matching: find.byType(MetaLine));
        final machine = find.descendant(of: line, matching: find.byType(Text));
        final texts = [for (final text in tester.widgetList<Text>(machine)) text.data];
        expect(texts.last, endsWith('…'));
        expect(texts.last, startsWith('执'));
        final row = _rect(tester, line);
        expect(_rect(tester, machine.last).right, lessThanOrEqualTo(row.right + 0.5));
        await expectLater(
          find.byType(Navigator),
          matchesGoldenFile('goldens/settings_home_update_${brightness.name}.png'),
        );
      });
    }

    testWidgets('有 CLI 查不到新版本、或沒有新版本時不寫「可更新」', (tester) async {
      await open(tester);
      expect(find.bySemanticsLabel('Agent，Claude Code、Codex'), findsOneWidget);
    });
  });

  group('日志上面那一排', () {
    // 固定的時刻與日誌（截圖裡寫著幾點幾分）。
    final at = DateTime(2026, 11, 14, 11, 10);
    Map<String, Object?> entry(int seq, DateTime time, String level, String source, String message, [String? device]) =>
        {
          'seq': seq,
          'at': time.millisecondsSinceEpoch,
          'level': level,
          'source': source,
          'device': ?device,
          'message': message,
        };
    Object? logs(String method, String path, Object? body) => path.startsWith('/logs')
        ? {
            'entries': [
              entry(1, DateTime(2026, 11, 14, 11, 8, 30), 'info', 'server', '会话已开始：修好登录（claude）'),
              entry(2, DateTime(2026, 11, 14, 11, 9), 'warn', 'page', '工作区连线中断', 'iPhone · Safari'),
              entry(3, DateTime(2026, 11, 14, 11, 9, 29), 'error', 'server', '推送到 web.push.apple.com 失败'),
            ],
          }
        : null;

    for (final desktop in [false, true]) {
      for (final brightness in Brightness.values) {
        final size = desktop ? 'desktop' : 'phone';
        testWidgets('$size：搜尋欄撐滿剩下的寬，「复制」靠右（${brightness.name}）', (tester) async {
          await withClock(Clock.fixed(at), () async {
            await open(tester, desktop: desktop, brightness: brightness, extra: logs);
            await tapText(tester, '日志');
            // 照無障礙名稱找到的第一個是外層的 Semantics（裡面畫出來的字也算同一個名稱）。
            final search = _rect(tester, find.bySemanticsLabel('搜索日志').first);
            final source = _rect(tester, find.bySemanticsLabel('全部').first);
            final problems = _rect(tester, find.bySemanticsLabel('只看警告与错误').first);
            final copy = _rect(tester, find.bySemanticsLabel('复制').first);
            if (desktop) {
              // 電腦版加寬對話框後，搜尋、來源、勾選與「复制」全數排在同一行並撐滿內容欄寬。
              expect(search.left, moreOrLessEquals(463, epsilon: 1.5));
              expect(search.height, moreOrLessEquals(32, epsilon: 0.6));
              expect(problems.center.dy, moreOrLessEquals(search.center.dy, epsilon: 1));
              expect(source.top, moreOrLessEquals(search.top + 2, epsilon: 1));
              expect(copy.center.dy, moreOrLessEquals(search.center.dy, epsilon: 1));
              expect(copy.left, greaterThan(problems.right));
              expect(copy.height, moreOrLessEquals(28, epsilon: 0.6));
              expect(copy.right - search.left, greaterThan(550));
            } else {
              // 網頁端：搜尋 [20,90.8 210.8×29.7] 與來源 [240.8,90.7 141.2×30] 一行；「只看警告与错误」[20,136.2] 與「复制」
              // [315,128.7 67×34]（靠右）一行。
              expect(search.left, moreOrLessEquals(20, epsilon: 0.5));
              expect(search.height, moreOrLessEquals(29.7, epsilon: 0.5));
              expect(source.top, moreOrLessEquals(search.top + 2, epsilon: 1));
              expect(search.right + 10, moreOrLessEquals(source.left - 2, epsilon: 1));
              expect(copy.top, moreOrLessEquals(search.top + 38, epsilon: 1));
              expect(copy.right, moreOrLessEquals(382, epsilon: 0.5));
              expect(copy.height, moreOrLessEquals(34, epsilon: 0.5));
              expect(problems.left, moreOrLessEquals(20, epsilon: 0.5));
              expect(problems.center.dy, moreOrLessEquals(copy.center.dy, epsilon: 1));
            }
            await expectLater(
              find.byType(Navigator),
              matchesGoldenFile('goldens/settings_logs_${size}_${brightness.name}.png'),
            );
            await tester.pump(const Duration(seconds: 4));
          });
        });
      }

      testWidgets('${desktop ? 'desktop' : 'phone'}：「只看警告与错误」是瀏覽器原生的核取框，13 見方、外距 3 3 3 4', (tester) async {
        await withClock(Clock.fixed(at), () async {
          await open(tester, desktop: desktop, extra: logs);
          await tapText(tester, '日志');
          // 網頁端（電腦）：label.logs-problems [884,205.5 117×19]、input [888,208.5 13×13]（外距 3 3 3 4）、字從 910
          // （再隔 gap 6）；手機 [20,136.2 110×19]、input [24,139.2 13×13]。
          final problems = _rect(tester, find.bySemanticsLabel('只看警告与错误').first);
          final box = _rect(
            tester,
            find.descendant(of: find.bySemanticsLabel('只看警告与错误').first, matching: find.byType(TapCheckBox)),
          );
          expect(box.width, moreOrLessEquals(13, epsilon: 0.01));
          expect(box.height, moreOrLessEquals(13, epsilon: 0.01));
          expect(box.left - problems.left, moreOrLessEquals(4, epsilon: 0.05));
          expect(box.top - problems.top, moreOrLessEquals(3, epsilon: 0.05));
          expect(problems.height, moreOrLessEquals(19, epsilon: 0.05));
          expect(_rect(tester, _last('只看警告与错误')).left - box.right, moreOrLessEquals(9, epsilon: 0.05));
          await tester.pump(const Duration(seconds: 4));
        });
      });
    }
  });

  group('字體選擇頁', () {
    for (final desktop in [false, true]) {
      testWidgets('${desktop ? '電腦' : '手機'}：說明緊接在標題列下面，一張卡跟網頁端一樣高', (tester) async {
        await open(tester, desktop: desktop);
        await tapText(tester, '外观');
        await tester.tap(find.text('字体').first);
        await tester.pumpAndSettle();
        final hint = _rect(tester, _last('侧栏、标题、输入卡与菜单。中文跟着系统的中文字体。'));
        final first = _rect(tester, find.bySemanticsLabel('系统').last);
        final second = _rect(tester, find.bySemanticsLabel('Inter').last);
        if (desktop) {
          // 網頁端：對話框的標題列在 25～79，說明 [421,85]，第一張卡 [421,117 438×86.5]，第二張 209.5。
          expect(hint.top, moreOrLessEquals(85, epsilon: 1));
          expect(first.top, moreOrLessEquals(117, epsilon: 1));
          expect(first.height, moreOrLessEquals(86.5, epsilon: 0.5));
          expect(second.top, moreOrLessEquals(209.5, epsilon: 1));
        } else {
          // 網頁端：說明 y=58（標題列 52 下面 6），第一張卡 88.6、82.4 高，第二張 177。
          expect(hint.top, moreOrLessEquals(58, epsilon: 0.5));
          expect(first.top, moreOrLessEquals(88.6, epsilon: 0.5));
          expect(first.height, moreOrLessEquals(82.4, epsilon: 0.5));
          expect(second.top, moreOrLessEquals(177, epsilon: 0.5));
        }
      });
    }

    for (final brightness in lightOnly) {
      testWidgets('截圖：電腦的界面字体（${brightness.name}）', (tester) async {
        await open(tester, desktop: true, brightness: brightness);
        await tapText(tester, '外观');
        await tester.tap(find.text('字体').first);
        await tester.pumpAndSettle();
        await expectLater(
          find.byType(Navigator),
          matchesGoldenFile('goldens/settings_font_ui_desktop_${brightness.name}.png'),
        );
      });
    }
  });

  group('对话解析 CLI 頁的段距', () {
    Object? extra(String method, String path, Object? body) => switch ((method, path)) {
      ('GET', '/agents/claude/parser') => parserInfo(),
      ('GET', '/agents/claude/status') => {
        'available': true,
        'updatable': true,
        'version': '2.1.321',
        'parser': {'checked': '2.1.310', 'newer': true, 'version': 5},
      },
      _ => null,
    };

    for (final desktop in [false, true]) {
      for (final brightness in lightOnly) {
        final size = desktop ? 'desktop' : 'phone';
        testWidgets('$size：段與段隔 34（gap 12 加 22）（${brightness.name}）', (tester) async {
          // 時刻固定在 2026/11/10 03:05（「最近更新」「体检」寫著多久以前）。
          await withClock(Clock.fixed(DateTime(2026, 11, 10, 3, 5)), () async {
            await open(tester, desktop: desktop, brightness: brightness, extra: extra);
            await tapText(tester, '对话解析');
            await tester.tap(find.bySemanticsLabel(RegExp(r'^Claude Code')).last);
            await tester.pumpAndSettle();
            double top(String title) => _rect(tester, _last(title)).top;
            if (desktop) {
              // 電腦版：上方是返回麵包屑列，其下是子頁內容，「版本」與「支持的内容」段距維持 252。
              final back = _rect(tester, find.bySemanticsLabel('返回对话解析'));
              expect(back.top, moreOrLessEquals(161, epsilon: 2));
              expect(top('版本'), greaterThan(back.bottom));
              expect(top('支持的内容') - top('版本'), moreOrLessEquals(499 - 247, epsilon: 1.5));
            } else {
              // 網頁端：「版本」68、「支持的内容」305、「记录」507.3、「体检」833.4。
              expect(top('版本'), moreOrLessEquals(68, epsilon: 1));
              expect(top('支持的内容'), moreOrLessEquals(305, epsilon: 1.5));
              expect(top('记录'), moreOrLessEquals(507.3, epsilon: 1.5));
              expect(top('体检'), moreOrLessEquals(833.4, epsilon: 2));
            }
            if (desktop || brightness == Brightness.light) {
              await expectLater(
                find.byType(Navigator),
                matchesGoldenFile('goldens/settings_parser_${size}_${brightness.name}.png'),
              );
            }
          });
        });
      }
    }
  });

  group('实测指标的「这台」與本设备「性能」', () {
    for (final desktop in [false, true]) {
      for (final brightness in lightOnly) {
        final size = desktop ? 'desktop' : 'phone';
        testWidgets('$size：实测指标寫「这台」「全部」兩行，本设备性能切换帧率监看（${brightness.name}）', (tester) async {
          for (final value in [12.0, 30.0, 18.0]) {
            RenderTiming.instance.commits.add(value);
            RenderTiming.instance.paints.add(value + 6);
          }
          final settings = await open(tester, desktop: desktop, brightness: brightness);
          await tapText(tester, '实测指标');
          expect(_last('这台 中位 18 · 95% 30 ms'), findsOneWidget);
          expect(_last('这台 中位 24 · 95% 36 ms'), findsOneWidget);
          expect(find.text('全部 还没有数据'), findsNWidgets(2));
          // 網頁端（手機）：兩行各 18.8、隔 2（`.metric-pair`），那一列 55.6 高、靠右。
          final first = _rect(tester, _last('这台 中位 18 · 95% 30 ms'));
          final second = _rect(tester, find.text('全部 还没有数据').first);
          final k = desktop ? 14 / 13 : 1.0;
          expect(second.top - first.top, moreOrLessEquals((18.8036 + 2 / k) * k, epsilon: 0.3));
          expect(second.right, moreOrLessEquals(first.right, epsilon: 0.5));
          final row = _rect(tester, find.bySemanticsLabel(RegExp(r'^收到 → 处理完')).last);
          // 上下留白 8 與兩行之間的 2 是固定的 CSS 像素，字跟著放大（電腦 16 + 2 + 20.25 × 2 = 58.5）。
          expect(row.height, moreOrLessEquals(18 + 2 * 18.8036 * k, epsilon: 0.3));
          await expectLater(
            find.byType(Navigator),
            matchesGoldenFile('goldens/settings_perf_${size}_${brightness.name}.png'),
          );

          if (!desktop) {
            await tester.tap(find.bySemanticsLabel('返回设置'));
            await tester.pumpAndSettle();
          }
          await tapText(tester, '性能');
          expect(settings.prefs.performanceMonitor, isFalse);
          await tapText(tester, '显示性能监看');
          expect(settings.prefs.performanceMonitor, isTrue);
          await tapText(tester, '仅显示 FPS');
          expect(settings.prefs.compactPerformanceMonitor, isTrue);
          await tapText(tester, '显示性能监看');
          expect(settings.prefs.performanceMonitor, isFalse);
          expect(find.text('仅显示 FPS'), findsNothing);
          await tapText(tester, '显示性能监看');
          expect(settings.prefs.compactPerformanceMonitor, isTrue);
        });
      }
    }
  });

  group('Agent 清單', () {
    Object? newer(String method, String path, Object? body) => switch ((method, path)) {
      ('GET', '/agents/claude/release') => {'current': '2.1.321', 'latest': '2.1.325', 'newer': true},
      _ => null,
    };

    for (final desktop in [false, true]) {
      for (final brightness in lightOnly) {
        final size = desktop ? 'desktop' : 'phone';
        testWidgets('$size：列高照網頁端、「添加 CLI」的說明換行（${brightness.name}）', (tester) async {
          await open(tester, desktop: desktop, brightness: brightness, extra: newer);
          await tapText(tester, 'Agent');
          final claude = _rect(tester, find.bySemanticsLabel('Claude Code 的设置'));
          final codex = _rect(tester, find.bySemanticsLabel('Codex 的设置'));
          final add = _rect(tester, find.bySemanticsLabel('添加 CLI'));
          final detect = _rect(tester, find.bySemanticsLabel('检测本机的 Agent'));
          if (!desktop) {
            // 網頁端（手機）：Claude Code 有「可更新到」的那一列 57.3、Codex 那一列（沒有小標）56.8、「添加 CLI」說明兩行 74、
            // 「检测本机的 Agent」56.8；圖示與名稱隔 16（名稱從 85 起）。
            expect(claude.height, moreOrLessEquals(57.3, epsilon: 0.6));
            expect(codex.height, moreOrLessEquals(56.8, epsilon: 0.6));
            expect(add.height, moreOrLessEquals(74, epsilon: 1));
            expect(detect.height, moreOrLessEquals(56.8, epsilon: 0.6));
            expect(_rect(tester, _last('Claude Code')).left, moreOrLessEquals(85, epsilon: 0.5));
          } else {
            // 網頁端（電腦）：每一列 59.6（留白、間隔是固定的 CSS 像素，字跟著放大：16 + 21 + 4 + 18.6；名稱的字比小標高，
            // 有沒有「可更新到」都一樣高）。
            // 「添加 CLI」的說明在電腦上放得下一行。
            for (final rect in [claude, codex, add, detect]) {
              expect(rect.height, moreOrLessEquals(59.6, epsilon: 0.5));
            }
          }
          // 「添加 CLI」的說明不截成「…」，放不下時換行。
          final note = find.text('Gemini CLI、OpenCode、Qwen Code…或任意命令').last;
          expect(tester.widget<Text>(note).maxLines, isNull);
          await expectLater(
            find.byType(Navigator),
            matchesGoldenFile('goldens/settings_agents_${size}_${brightness.name}.png'),
          );
        });
      }
    }
  });

  group('添加服务器（電腦）', () {
    for (final brightness in lightOnly) {
      testWidgets('欄位 63.8 高、預設訪問令牌並可切換配對碼（${brightness.name}）', (tester) async {
        await open(tester, desktop: true, brightness: brightness);
        await tapText(tester, '服务器与连接');
        await tester.tap(find.bySemanticsLabel(RegExp(r'^添加服务器')).first);
        await tester.pumpAndSettle();
        final url = _rect(tester, find.bySemanticsLabel('网址'));
        final token = _rect(tester, find.bySemanticsLabel('访问令牌').last);
        final connect = _rect(tester, find.bySemanticsLabel('连接').last);
        expect(url.height, moreOrLessEquals(63.8, epsilon: 0.6));
        expect(token.top - url.top, moreOrLessEquals(75.3, epsilon: 0.8));
        expect(connect.top - token.bottom, moreOrLessEquals(12, epsilon: 2.5));
        await expectLater(
          find.byType(Navigator),
          matchesGoldenFile('goldens/settings_server_add_desktop_${brightness.name}.png'),
        );
        // 切換至配對碼仍維持相同的欄位間距。
        await tapText(tester, '8 位配对码');
        final code = _rect(tester, find.bySemanticsLabel('配对码'));
        expect(code.top - _rect(tester, find.bySemanticsLabel('网址')).top, moreOrLessEquals(75.3, epsilon: 0.8));
      });
    }
  });
}
