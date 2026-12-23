import { describe, expect, it } from 'vitest';
import tokensFile from '../../docs/extensions/tokens.json';
import paper from '../../docs/extensions/examples/themes/paper/theme.json';
import paperCss from '../../docs/extensions/examples/themes/paper/theme.css?raw';
import { checkTheme, contrast, parseColor, type TokenSpec } from './themeCheck';

const tokens = tokensFile.tokens as TokenSpec[];
const harnesses = tokensFile.harnesses;

/** 用纸张當底，換掉一部分再檢查。 */
function check(patch: Record<string, unknown> = {}, css: string | null = null) {
  return checkTheme({
    id: 'paper',
    manifest: { ...paper, ...patch, css: css === null ? undefined : 'theme.css' },
    css,
    tokens,
    harnesses,
    fileUrl: (relative) => `/api/v1/themes/paper/files/${relative}?v=1`,
  });
}
const rules = (output: ReturnType<typeof check>) =>
  output.problems.filter((problem) => problem.level === 'error').map((problem) => problem.rule);
const light = (extra: Record<string, string>) => ({
  variants: { light: { tokens: { ...paper.variants.light.tokens, ...extra } } },
});
const sheet = (body: string) => `:root[data-theme="paper"] ${body}`;

describe('主題的驗證與過濾', () => {
  it('範例主題「纸张」沒有錯誤，掛勾換成核心的選擇器、排除受保護的畫面', () => {
    const output = checkTheme({
      id: 'paper',
      manifest: paper,
      css: paperCss,
      files: ['theme.json', 'theme.css', 'README.md', 'LICENSE'],
      tokens,
      harnesses,
    });
    expect(output.problems.filter((problem) => problem.level === 'error')).toEqual([]);
    expect(output.ok && output.usable).toBe(true);
    expect(output.schemes).toEqual(['light', 'dark']);
    expect(output.style).toContain(':root[data-theme="paper"][data-scheme="light"] {');
    expect(output.style).toContain('--bg: #f7f3ea;');
    expect(output.style).toContain(
      ':root[data-theme="paper"] :is(.button.is-primary):not([data-protected], [data-protected] *)',
    );
    expect(output.style).toContain(':root[data-theme="paper"] :is(.md) h1:not([data-protected]');
    expect(output.style).toContain(':is(.nav-row.is-active)');
    expect(output.style).toContain('@media (hover: hover)');
    expect(output.preview.bg).toBe('#f7f3ea');
  });

  it('選擇器只能以自己的 data-theme 開頭、只選掛勾（T-20、T-21）', () => {
    for (const bad of [
      '.button { color: red; }',
      ':root[data-theme="other"] [data-part="button"] { color: red; }',
      sheet('.button { color: red; }'),
      sheet('[data-part="button"]:has(span) { color: red; }'),
      sheet('[data-part="button"]::before { color: red; }'),
      sheet('[data-part="nope"] { color: red; }'),
      sheet('h1 { color: red; }'),
      sheet('[data-part="button"] + [data-part="chip"] { color: red; }'),
      sheet('* { color: red; }'),
      sheet('[data-part="button"][data-state~="pressed"] { color: red; }'),
      sheet('[data-part="button"]:not(.is-primary) { color: red; }'),
      sheet('[data-part="button"]:not([data-variant="nope"]) { color: red; }'),
      sheet('[data-part="button"]:not(:not(:hover)) { color: red; }'),
      sheet('[data-part="markdown"]::selection [data-part="button"] { color: red; }'),
    ]) {
      const output = check({}, bad);
      expect(rules(output), bad).toContain('T-21');
      expect(output.style, bad).not.toContain('color: red');
    }
  });

  it(':not() 只收狀態；受保護畫面的排除接在偽元素前面', () => {
    const output = check(
      {},
      [
        sheet('[data-part="button"]:not(:disabled):hover { color: #111111; }'),
        sheet(
          '[data-part="button"]:not([data-variant="primary"], :focus-visible) { color: #222222; }',
        ),
        sheet('[data-part="markdown"]::selection { background: #fde68a; }'),
        sheet('[data-part="composer"] { transform: none; }'),
      ].join('\n'),
    );
    expect(rules(output)).toEqual([]);
    expect(output.style).toContain(
      ':root[data-theme="paper"] :is(.button):hover:not(:disabled):not([data-protected], [data-protected] *) {',
    );
    expect(output.style).toContain(
      ':is(.button):not(:is(.button.is-primary), :focus-visible):not([data-protected], [data-protected] *) {',
    );
    expect(output.style).toContain(
      ':is(.md):not([data-protected], [data-protected] *)::selection {',
    );
    expect(output.style).toContain('transform: none');
  });

  it('只收外觀屬性，不收版面、內容與 !important（T-22、T-23）', () => {
    for (const bad of [
      'display: none',
      'position: fixed',
      'content: "允许"',
      'padding: 40px',
      'font-size: 40px',
      'color: red !important',
      'opacity: 0.3',
      'transition: color 2s',
      'transform: translateY(-2px)',
      'background: url(https://example.com/a.png)',
      'filter: blur(4px)',
    ]) {
      const output = check({}, sheet(`[data-part="button"] { ${bad}; }`));
      expect(rules(output).length, bad).toBeGreaterThan(0);
      expect(output.style, bad).not.toContain(bad.split(':')[0] + ':');
    }
    const hover = check({}, sheet('[data-part="button"]:hover { transform: translateY(-2px); }'));
    expect(rules(hover)).toEqual([]);
    expect(hover.style).toContain('transform: translateY(-2px)');
  });

  it('只收允許的 at-rule（T-24）', () => {
    for (const bad of [
      '@import url(https://example.com/x.css);',
      '@font-face { font-family: X; src: url(x.woff2); }',
      '@keyframes spin { to { opacity: 1; } }',
      `@media (orientation: portrait) { ${sheet('[data-part="button"] { color: red; }')} }`,
    ]) {
      const output = check({}, bad);
      expect(rules(output), bad).toContain('T-24');
      expect(output.style, bad).not.toMatch(
        /@import|@font-face \{\s*font-family: X|@keyframes|orientation/,
      );
    }
  });

  it('設計變數只收可主題化的名稱與合乎型別的值（T-10、T-11、T-12、T-15）', () => {
    expect(rules(check(light({ '--scale': '2' })))).toContain('T-10');
    expect(rules(check(light({ '--nope': 'red' })))).toContain('T-10');
    expect(rules(check(light({ '--bg': 'red; } body { display: none' })))).toContain('T-11');
    expect(rules(check(light({ '--app-bg': 'url(https://example.com/x.png)' })))).toContain('T-11');
    expect(rules(check(light({ '--radius-sm': 'calc(100vh)' })))).toContain('T-11');
    expect(rules(check(light({ '--surface': 'var(--nope)' })))).toContain('T-12');
    expect(
      rules(check(light({ '--muted': 'var(--muted-fg)', '--muted-fg': 'var(--muted)' }))),
    ).toContain('T-12');
    expect(rules(check(light({ '--dur': '1s' })))).toContain('T-15');
    const ok = check(light({ '--dur': '300ms', '--panel-backdrop': 'blur(20px) saturate(1.4)' }));
    expect(rules(ok)).toEqual([]);
  });

  it('T-12 的循環連官方的寫法一起找：跟官方的 var() 成圈的照樣報錯、不套用；主題自己蓋過官方的不算', () => {
    const only = (tokens: Record<string, string>, scheme: 'light' | 'dark' = 'light') =>
      check({ variants: { [scheme]: { tokens } } });
    const cycles = (output: ReturnType<typeof check>) =>
      output.problems
        .filter((problem) => problem.rule === 'T-12')
        .map((problem) => problem.message);
    // 官方的 --link 是 var(--brand)：主題寫 --brand: var(--link) 時，瀏覽器裡兩個都失效。
    const loop = only({ '--bg': '#ffffff', '--brand': 'var(--link)' });
    expect(cycles(loop)).toEqual([
      'light 的设计变数互相引用成一个圈：--brand → --link → --brand（--link 沿用官方写法）',
    ]);
    expect(loop.style).not.toContain('--brand: var(--link)');
    expect(loop.style).toContain('--bg: #ffffff;');
    // 主題自己也寫了 --link：照主題的，不成圈。
    expect(cycles(only({ '--brand': 'var(--link)', '--link': '#2563eb' }))).toEqual([]);
    // 官方的 --app-bg 是 var(--bg)；浅色的 --brand-fill 是 var(--brand)，深色的是寫死的顏色。
    expect(cycles(only({ '--bg': 'var(--app-bg)' }))).toHaveLength(1);
    expect(cycles(only({ '--brand': 'var(--brand-fill)' }))).toHaveLength(1);
    expect(cycles(only({ '--brand': 'var(--brand-fill)' }, 'dark'))).toEqual([]);
    // 引用了一個圈、自己不在圈裡的照樣套用；圈裡兩個都是主題寫的，只拿掉先寫的那一個（另一個照拿掉之後的官方寫法，不再成圈）。
    const chain = only({
      '--surface': 'var(--muted)',
      '--muted': 'var(--muted-fg)',
      '--muted-fg': 'var(--muted)',
    });
    expect(cycles(chain)).toEqual([
      'light 的设计变数互相引用成一个圈：--muted → --muted-fg → --muted',
    ]);
    expect(chain.style).toContain('--surface: var(--muted);');
    expect(chain.style).toContain('--muted-fg: var(--muted);');
    expect(chain.style).not.toContain('--muted: var(--muted-fg);');
    // harness 那一組照官方加上這一套深淺寫的一起找；成圈的不套用。
    const harness = check({
      variants: {
        light: {
          tokens: { '--bg': '#ffffff' },
          harness: { codex: { tokens: { '--brand': 'var(--link)' } } },
        },
      },
    });
    expect(cycles(harness)).toEqual([
      'light 的 codex 的设计变数互相引用成一个圈：--brand → --link → --brand（--link 沿用整套设计变数或官方写法）',
    ]);
    expect(harness.style).not.toContain('[data-harness="codex"]');
    // 這一套深淺自己寫了 --link：harness 那一組的 --brand: var(--link) 照它，不成圈。
    const own = check({
      variants: {
        light: {
          tokens: { '--bg': '#ffffff', '--link': '#2563eb' },
          harness: { codex: { tokens: { '--brand': 'var(--link)' } } },
        },
      },
    });
    expect(cycles(own)).toEqual([]);
    expect(own.style).toContain('[data-harness="codex"] {\n  --brand: var(--link);\n}');
  });

  it('對比度與語意顏色（T-13、T-14）', () => {
    expect(rules(check(light({ '--fg': '#f0f0f0' })))).toContain('T-13');
    expect(rules(check(light({ '--destructive': '#16a34a' })))).toContain('T-14');
    expect(rules(check(light({ '--success': '#dc2626' })))).toContain('T-14');
    expect(rules(check(light({ '--destructive': '#dc2626', '--success': '#16a34a' })))).toEqual([]);
  });

  it('終端的配色另外放一段，這台裝置關掉「终端配色」時不套；程式碼區塊照舊用主題寫的終端底色', () => {
    const tokens = (extra: Record<string, string>) => ({
      variants: { light: { tokens: { '--bg': '#ffffff', ...extra } } },
    });
    const output = check(
      tokens({
        '--term-bg': '#20201d',
        '--term-border': '#30302e',
        '--term-fg': '#eeeeee',
        '--term-red': '#ef4444',
      }),
    );
    expect(rules(output)).toEqual([]);
    expect(output.terminal).toEqual(['light']);
    expect(output.style).toContain(
      ':root[data-theme="paper"][data-scheme="light"] {\n  --bg: #ffffff;\n  --code-bg: #20201d;\n  --code-border: #30302e;\n}',
    );
    expect(output.style).toContain(
      ':root[data-theme="paper"][data-scheme="light"]:not([data-terminal="native"]) {\n  --term-bg: #20201d;\n  --term-border: #30302e;\n  --term-fg: #eeeeee;\n  --term-red: #ef4444;\n}',
    );
    // 自己寫了程式碼區塊的底色就照它。
    const own = check(tokens({ '--term-bg': '#20201d', '--code-bg': '#111111' }));
    expect(own.style).toContain('--code-bg: #111111;');
    expect(own.style).not.toContain('--code-bg: #20201d;');
    // 只寫了底色與邊框的不算帶了終端配色（主題頁沒有開關）。
    expect(check(tokens({ '--term-bg': '#20201d' })).terminal).toEqual([]);
    // 終端的字對終端的底至少 4.5:1；程式碼區塊跟著終端的底時，它的字與上色也照那個底檢查。
    expect(rules(check(tokens({ '--term-bg': '#20201d', '--term-fg': '#333333' })))).toContain(
      'T-13',
    );
    expect(rules(check(tokens({ '--term-bg': '#faf9f5' })))).toContain('T-13');
    // 顏色裡不能有字串（閱讀版把終端的顏色寫進 HTML）；樣式檔不能寫終端的配色（繞過開關）。
    const quoted = check(tokens({ '--term-red': 'rgb(1 2 3 " onmouseover=alert(1) x=")' }));
    expect(rules(quoted)).toContain('T-11');
    expect(quoted.style).not.toContain('onmouseover');
    const sheet = check(
      tokens({}),
      ':root[data-theme="paper"] [data-part="term-card"] { --term-bg: #ffffff; color: #111111; }',
    );
    expect(rules(sheet)).toContain('T-10');
    expect(sheet.style).not.toContain('--term-bg');
    expect(sheet.style).toContain('color: #111111');
  });

  it('跟著 CLI 換的配色（harness）：Claude Code、Codex 各一組，蓋過整套的，也照一樣的規則檢查', () => {
    const harness = (blocks: Record<string, unknown>) =>
      check({
        variants: {
          light: {
            tokens: { '--bg': '#ffffff', '--brand-fill': '#111111', '--brand-fg': '#ffffff' },
            harness: blocks,
          },
        },
      });
    const ok = harness({
      claude: { tokens: { '--brand-fill': '#ba5b3c' } },
      codex: { tokens: { '--brand-fill': '#3941ff' } },
    });
    expect(rules(ok)).toEqual([]);
    // 根元素寫的（正在看的會話、新会话頁選的 CLI），與會話欄、分頁、會話畫面各自寫的都蓋得到。
    expect(ok.style).toContain(
      ':root[data-theme="paper"][data-scheme="light"][data-harness="codex"],\n:root[data-theme="paper"][data-scheme="light"] [data-harness="codex"] {\n  --brand-fill: #3941ff;\n}',
    );
    expect(ok.style).toContain('[data-harness="claude"] {\n  --brand-fill: #ba5b3c;\n}');
    // 白字對填滿的強調色照樣要 4.5:1；終端的配色、不認得的 CLI、空的一組都不收。
    expect(rules(harness({ codex: { tokens: { '--brand-fill': '#8fa0ff' } } }))).toContain('T-13');
    expect(rules(harness({ codex: { tokens: { '--term-bg': '#000000' } } }))).toContain('T-10');
    expect(rules(harness({ gemini: { tokens: { '--brand-fill': '#3941ff' } } }))).toContain('T-03');
    expect(rules(harness({ codex: { tokens: {} } }))).toContain('T-03');
    expect(rules(harness({ codex: { tokens: { '--brand-fill': 'red; } body {' } } }))).toContain(
      'T-11',
    );
  });

  it('清單的欄位（T-01、T-02、T-03）', () => {
    expect(check({ id: 'other' }).usable).toBe(false);
    expect(check({ id: 'dark' }).usable).toBe(false);
    expect(check({ version: '1.0' }).usable).toBe(false);
    expect(check({ variants: {} }).usable).toBe(false);
    expect(rules(check({ extra: 1 }))).toContain('T-02');
  });

  it('oklch 換算成 sRGB，對比度照 WCAG', () => {
    expect(parseColor('oklch(1 0 0)')!.map((channel) => Math.round(channel * 255))).toEqual([
      255, 255, 255,
    ]);
    expect(parseColor('oklch(0 0 0)')!.map((channel) => Math.round(channel * 255))).toEqual([
      0, 0, 0,
    ]);
    expect(contrast(parseColor('#000')!, parseColor('#fff')!)).toBeCloseTo(21, 0);
  });

  it('分深淺：開頭可以接 [data-scheme]，用 prefers-color-scheme 時提醒；defaultVariant 要是有的那一套', () => {
    const scheme = check(
      {},
      ':root[data-theme="paper"][data-scheme="dark"] [data-part="button"] { color: red; }',
    );
    expect(rules(scheme)).toEqual([]);
    expect(scheme.style).toContain(
      ':root[data-theme="paper"][data-scheme="dark"] :is(.button):not([data-protected], [data-protected] *)',
    );
    for (const bad of [
      ':root[data-theme="paper"][data-scheme="dim"] [data-part="button"] { color: red; }',
      ':root[data-theme="paper"][data-scheme~="dark"] [data-part="button"] { color: red; }',
      ':root[data-scheme="dark"][data-theme="paper"] [data-part="button"] { color: red; }',
      ':root[data-theme="paper"][data-scheme="dark"][data-scheme="light"] [data-part="button"] { color: red; }',
    ])
      expect(rules(check({}, bad))).toContain('T-21');
    // 只有浅色的主題寫了深色的規則：用不到，提醒。
    const lightOnly = check(
      light({}),
      ':root[data-theme="paper"][data-scheme="dark"] [data-part="button"] { color: red; }',
    );
    expect(rules(lightOnly)).toEqual([]);
    expect(lightOnly.problems.some((problem) => problem.rule === 'T-20')).toBe(true);
    const media = check(
      {},
      '@media (prefers-color-scheme: dark) { :root[data-theme="paper"] [data-part="button"] { color: red; } }',
    );
    expect(rules(media)).toEqual([]);
    expect(
      media.problems.some((problem) => problem.rule === 'T-24' && problem.level === 'warning'),
    ).toBe(true);
    expect(rules(check({ defaultVariant: 'dark' }))).toEqual([]);
    expect(rules(check({ defaultVariant: 'dim' }))).toContain('T-03');
    expect(rules(check({ ...light({}), defaultVariant: 'dark' }))).toContain('T-03');
    const single = check({ ...light({}), defaultVariant: 'light' });
    expect(rules(single)).toEqual([]);
    expect(single.problems.some((problem) => problem.rule === 'T-03')).toBe(true);
  });
});
