// 主題包的驗證（lib/logic/theme_check.dart，搬自 scripts/theme-check/themeCheck.ts）：網頁端 themeCheck.test.ts 裡影響套用結果的
// 案例一起搬過來（T-01–T-03、T-10–T-12、T-15、終端配色另外一段、程式碼區塊跟著終端的底、跟著 CLI 換的配色）。對比度與
// 語意顏色（T-13、T-14）、樣式檔與字體的檢查只產生報告，App 沒有搬。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/theme_check.dart';

/// 範例主題「纸张」（docs/extensions/examples/themes/paper/theme.json）的浅色，留驗證用得到的幾個。
const _paperLight = {
  '--bg': '#f7f3ea',
  '--surface': '#efe9dc',
  '--fg': '#26221c',
  '--brand': '#8a5a2b',
  '--brand-fill': '#8a5a2b',
  '--brand-fg': '#fffaf0',
  '--radius-sm': '6px',
  '--code-bg': '#2b2620',
  '--shadow-float': '0 1px 2px rgb(38 34 28 / 0.08), 0 6px 20px rgb(38 34 28 / 0.06)',
};

Map<String, Object?> _paper([Map<String, Object?> patch = const {}]) => {
  'id': 'paper',
  'name': '纸张',
  'version': '1.0.0',
  'apiVersion': 1,
  'license': 'MIT',
  'variants': {
    'light': {'tokens': _paperLight},
    'dark': {
      'tokens': {'--bg': '#1d1a16', '--fg': '#eee6d6'},
    },
  },
  ...patch,
};

Map<String, Object?> _light(Map<String, String> extra) => {
  'variants': {
    'light': {
      'tokens': {..._paperLight, ...extra},
    },
  },
};

ThemeBuild _check([Map<String, Object?> patch = const {}]) => checkTheme('paper', _paper(patch));

List<String> _rules(ThemeBuild build) => [for (final problem in build.problems) problem.rule];

void main() {
  test('範例主題「纸张」沒有錯誤：兩套深淺、設計變數照原文（去掉前後空白）', () {
    final build = _check();
    expect(build.problems, isEmpty);
    expect(build.usable, isTrue);
    expect(build.schemes, ['light', 'dark']);
    expect(build.variants['light']!.general['--bg'], '#f7f3ea');
    expect(build.variants['dark']!.general, {'--bg': '#1d1a16', '--fg': '#eee6d6'});
  });

  test('設計變數只收可主題化的名稱與合乎型別的值（T-10、T-11、T-12、T-15）', () {
    expect(_rules(_check(_light({'--scale': '2'}))), contains('T-10'));
    expect(_rules(_check(_light({'--nope': 'red'}))), contains('T-10'));
    expect(_rules(_check(_light({'--bg': 'red; } body { display: none'}))), contains('T-11'));
    expect(_rules(_check(_light({'--app-bg': 'url(https://example.com/x.png)'}))), contains('T-11'));
    expect(_rules(_check(_light({'--radius-sm': 'calc(100vh)'}))), contains('T-11'));
    expect(_rules(_check(_light({'--surface': 'var(--nope)'}))), contains('T-12'));
    expect(_rules(_check(_light({'--muted': 'var(--muted-fg)', '--muted-fg': 'var(--muted)'}))), contains('T-12'));
    expect(_rules(_check(_light({'--dur': '1s'}))), contains('T-15'));
    final ok = _check(_light({'--dur': '300ms', '--panel-backdrop': 'blur(20px) saturate(1.4)'}));
    expect(ok.problems, isEmpty);
    // 不合的不收，其他照收。
    final bad = _check(_light({'--bg': '12px', '--fg': '#123456'}));
    expect(bad.variants['light']!.general.containsKey('--bg'), isFalse);
    expect(bad.variants['light']!.general['--fg'], '#123456');
  });

  test('型別：顏色、paint、陰影、長度與範圍、字體、字重、大小寫、時間、緩動、毛玻璃', () {
    String? value(String type, String text, [String name = '']) => checkTokenValue(type, text, const {}, name);
    expect(value('color', 'oklch(0.5 0.1 20)'), isNull);
    expect(value('color', 'color-mix(in oklch, var(--brand) 9%, transparent)'), isNull);
    expect(value('color', 'rgb(1 2 3) rgb(4 5 6)'), isNotNull);
    expect(value('color', 'rgb(1 2 3 " x")'), isNotNull);
    expect(value('paint', 'linear-gradient(90deg, #fff, #000), #fff'), isNull);
    expect(value('paint', '#fff, linear-gradient(90deg, #fff, #000)'), isNotNull);
    expect(value('paint', 'url(./assets/a.png)'), isNotNull);
    expect(checkTokenValue('paint', 'url(./assets/a.png)', const {'assets/a.png'}), isNull);
    expect(value('shadow', '0 1px 2px rgb(0 0 0 / 0.1), inset 0 0 0 1px #fff'), isNull);
    // 小寫的字一律算顏色的名稱（跟網頁端一樣），百分比不是長度也不是顏色。
    expect(value('shadow', '0 1px blur'), isNull);
    expect(value('shadow', '0 1px 2px 3%'), isNotNull);
    expect(value('length', '6px'), isNull);
    expect(value('length', '5px', '--focus-ring-width'), isNotNull);
    expect(value('length', '1.5rem', '--greeting-size'), isNull);
    expect(value('font-family', '"Paper Serif", serif'), isNull);
    expect(value('font-family', '"Paper Serif"'), isNotNull);
    expect(value('font-weight', '650'), isNotNull);
    expect(value('font-weight', '600'), isNull);
    expect(value('text-transform', 'uppercase'), isNull);
    expect(value('duration', '250ms', '--dur-fast'), contains('T-15'));
    expect(value('easing', 'cubic-bezier(0.2, 0, 0, 1)'), isNull);
    expect(value('backdrop', 'blur(41px)'), isNotNull);
  });

  test('終端的配色另外放一段；程式碼區塊照舊用主題寫的終端底色；只寫底色與邊框的不算帶了終端配色', () {
    ThemeBuild tokens(Map<String, String> extra) => _check({
      'variants': {
        'light': {
          'tokens': {'--bg': '#ffffff', ...extra},
        },
      },
    });
    final build = tokens({
      '--term-bg': '#20201d',
      '--term-border': '#30302e',
      '--term-fg': '#eeeeee',
      '--term-red': '#ef4444',
    });
    expect(build.problems, isEmpty);
    expect(build.terminal, ['light']);
    expect(build.variants['light']!.general, {'--bg': '#ffffff', '--code-bg': '#20201d', '--code-border': '#30302e'});
    expect(build.variants['light']!.terminal, {
      '--term-bg': '#20201d',
      '--term-border': '#30302e',
      '--term-fg': '#eeeeee',
      '--term-red': '#ef4444',
    });
    // 自己寫了程式碼區塊的底色就照它。
    expect(tokens({'--term-bg': '#20201d', '--code-bg': '#111111'}).variants['light']!.general['--code-bg'], '#111111');
    expect(tokens({'--term-bg': '#20201d'}).terminal, isEmpty);
    // 顏色裡不能有字串。
    final quoted = tokens({'--term-red': 'rgb(1 2 3 " onmouseover=alert(1) x=")'});
    expect(_rules(quoted), contains('T-11'));
    expect(quoted.variants['light']!.terminal.containsKey('--term-red'), isFalse);
  });

  test('跟著 CLI 換的配色（harness）：各一組，照一樣的規則檢查；終端的配色、不認得的 CLI、空的一組不收', () {
    ThemeBuild harness(Map<String, Object?> blocks) => _check({
      'variants': {
        'light': {
          'tokens': {'--bg': '#ffffff', '--brand-fill': '#111111', '--brand-fg': '#ffffff'},
          'harness': blocks,
        },
      },
    });
    final ok = harness({
      'claude': {
        'tokens': {'--brand-fill': '#ba5b3c'},
      },
      'codex': {
        'tokens': {'--brand-fill': '#3941ff'},
      },
    });
    expect(ok.problems, isEmpty);
    expect(ok.variants['light']!.harness, {
      'claude': {'--brand-fill': '#ba5b3c'},
      'codex': {'--brand-fill': '#3941ff'},
    });
    expect(
      _rules(
        harness({
          'codex': {
            'tokens': {'--term-bg': '#000000'},
          },
        }),
      ),
      contains('T-10'),
    );
    expect(
      _rules(
        harness({
          'gemini': {
            'tokens': {'--brand-fill': '#3941ff'},
          },
        }),
      ),
      contains('T-03'),
    );
    expect(
      _rules(
        harness({
          'codex': {'tokens': <String, String>{}},
        }),
      ),
      contains('T-03'),
    );
    expect(
      _rules(
        harness({
          'codex': {
            'tokens': {'--brand-fill': 'red; } body {'},
          },
        }),
      ),
      contains('T-11'),
    );
  });

  test('循環引用只拿掉先找到的那一個（照網頁端）；連官方的寫法一起找：跟官方的 var() 成圈的也拿掉', () {
    final build = _check(_light({'--muted': 'var(--muted-fg)', '--muted-fg': 'var(--muted)'}));
    final general = build.variants['light']!.general;
    expect(general.containsKey('--muted'), isFalse);
    expect(general['--muted-fg'], 'var(--muted)');

    // 只寫這幾個（纸张寫了 --link、--brand-fill，不會成圈）。
    ThemeBuild only(Map<String, String> tokens, [String scheme = 'light', Map<String, Object?>? harness]) => _check({
      'variants': {
        scheme: {'tokens': tokens, 'harness': ?harness},
      },
    });
    List<String> cycles(ThemeBuild build) => [
      for (final problem in build.problems)
        if (problem.rule == 'T-12') problem.token,
    ];
    // --link 的官方寫法是 var(--brand)：主題寫 --brand: var(--link) 時瀏覽器裡兩個都失效，驗證時拿掉。
    final loop = only({'--bg': '#ffffff', '--brand': 'var(--link)'});
    expect(cycles(loop), ['--brand']);
    expect(loop.variants['light']!.general.containsKey('--brand'), isFalse);
    expect(loop.variants['light']!.general['--bg'], '#ffffff');
    // 主題自己也寫了 --link：照主題的，不成圈。
    expect(cycles(only({'--brand': 'var(--link)', '--link': '#2563eb'})), isEmpty);
    // 官方的 --app-bg 是 var(--bg)；浅色的 --brand-fill 是 var(--brand)，深色的是寫死的顏色。
    expect(cycles(only({'--bg': 'var(--app-bg)'})), ['--bg']);
    expect(cycles(only({'--brand': 'var(--brand-fill)'})), ['--brand']);
    expect(cycles(only({'--brand': 'var(--brand-fill)'}, 'dark')), isEmpty);
    // 引用了一個圈、自己不在圈裡的照樣套用；圈裡兩個都是主題寫的，只拿掉先寫的那一個。
    final chain = only({'--surface': 'var(--muted)', '--muted': 'var(--muted-fg)', '--muted-fg': 'var(--muted)'});
    expect(cycles(chain), ['--muted']);
    expect(chain.variants['light']!.general, {'--surface': 'var(--muted)', '--muted-fg': 'var(--muted)'});
    // harness 那一組照官方加上這一套深淺寫的一起找。
    final harness = only(
      {'--bg': '#ffffff'},
      'light',
      {
        'codex': {
          'tokens': {'--brand': 'var(--link)'},
        },
      },
    );
    expect(cycles(harness), ['--brand']);
    expect(harness.variants['light']!.harness, isEmpty);
    final own = only(
      {'--bg': '#ffffff', '--link': '#2563eb'},
      'light',
      {
        'codex': {
          'tokens': {'--brand': 'var(--link)'},
        },
      },
    );
    expect(cycles(own), isEmpty);
    expect(own.variants['light']!.harness['codex'], {'--brand': 'var(--link)'});
  });

  test('清單的欄位（T-01、T-02、T-03）：不能用的主題照官方的畫', () {
    expect(_check({'id': 'other'}).usable, isFalse);
    expect(_check({'id': 'dark'}).usable, isFalse);
    expect(_check({'version': '1.0'}).usable, isFalse);
    expect(_check({'variants': <String, Object?>{}}).usable, isFalse);
    expect(_check({'apiVersion': 2}).usable, isFalse);
    expect(_check({'name': ''}).usable, isFalse);
    expect(checkTheme('paper', null).usable, isFalse);
    expect(checkTheme('paper', 'not json').usable, isFalse);
    // 寫了樣式檔、字體的記下來（主題頁照實說明還沒套用）。
    final styled = _check({
      'css': 'theme.css',
      'fonts': [
        {'family': 'X', 'src': 'fonts/x.woff2', 'license': 'OFL-1.1'},
      ],
    });
    expect(styled.css, isTrue);
    expect(styled.fonts, isTrue);
  });
}
