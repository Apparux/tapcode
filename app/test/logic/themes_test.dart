// 搬自 web/src/themes.test.ts：同一批案例、同樣的預期值（網頁端的 undefined 是 null）。另加清單一列的說明（ThemeStore.tsx 的
// StoreRow）與 /themes 的讀法。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/themes.dart';

ThemeEntry entry(
  String id, {
  ThemeManifest? manifest,
  bool noManifest = false,
  bool installed = true,
  bool enabled = true,
  List<String> problems = const [],
  String group = 'default',
}) => ThemeEntry(
  id: id,
  group: group,
  manifest: noManifest ? null : (manifest ?? ThemeManifest(id: id, name: id == 'paper' ? '纸张' : id, version: '1.0.0')),
  installed: installed,
  enabled: enabled,
  problems: problems,
  hash: 'abc',
);

ThemeList list(List<ThemeEntry> themes) => ThemeList(folder: 'themes', path: '/srv/tap-code/themes', themes: themes);

void main() {
  test('能選用的主題：裝了、啟用了、伺服器沒看出問題', () {
    expect(usableTheme(entry('a')), isTrue);
    expect(usableTheme(entry('a', installed: false)), isFalse);
    expect(usableTheme(entry('a', enabled: false)), isFalse);
    expect(usableTheme(entry('a', problems: ['不认得的文件：run.sh'])), isFalse);
    expect(usableTheme(entry('a', noManifest: true)), isFalse);
    final themes = list([entry('a'), entry('b', installed: false)]);
    expect(storeThemes(themes).map((item) => item.id), ['a', 'b']);
    expect(installedThemes(themes).map((item) => item.id), ['a']);
  });

  test('名稱：預設 Claude 與備選经典加上深淺，主題包照清單；不能用了回退預設 Claude', () {
    expect(themeName('claude', null), 'Claude · 跟随系统');
    expect(themeName('claude', null, {'claude': 'dark'}), 'Claude · 深色');
    expect(themeName('default', null), '经典 · 跟随系统');
    expect(themeName('default', null, {'default': 'light'}), '经典 · 浅色');
    final paper = entry('paper');
    expect(themeName('paper', list([paper])), '纸张');
    expect(themeName('paper', list([paper.copyWith(enabled: false)]), {'claude': 'dark'}), 'Claude · 深色');
    expect(themeName('paper', null), 'Claude · 跟随系统');
  });

  test('預覽的顏色：清單寫的為準，沒寫或寫錯的照官方浅色', () {
    final colors = previewOf(
      entry(
        'a',
        manifest: const ThemeManifest(
          id: 'a',
          name: 'a',
          version: '1.0.0',
          preview: {'bg': '#101010', 'accent': '#ff0000', 'fg': 'red'},
        ),
      ),
    );
    expect(colors.bg, '#101010');
    expect(colors.link, '#ff0000');
    expect(colors.fg, officialPreview['light']!.fg);
  });

  test('預覽照主題變數畫漸層、半透明與圓角；引用變數或圖檔的不收', () {
    ThemePreviewColors mist(Map<String, String> tokens) => previewOf(
      entry(
        'mist',
        manifest: ThemeManifest(
          id: 'mist',
          name: 'mist',
          version: '1.0.0',
          variants: {'dark': tokens},
          preview: const {'bg': '#191a31', 'surface': '#20213a'},
        ),
      ),
    );
    final colors = mist({
      '--app-bg': 'radial-gradient(circle at 20% 10%, rgb(168 85 247 / 0.4), transparent 60%), #191a31',
      '--sidebar-bg': 'rgb(255 255 255 / 0.06)',
      '--radius-pill': '0',
      '--radius-xs': '12px',
    });
    expect(colors.bg, contains('radial-gradient'));
    expect(colors.surface, 'rgb(255 255 255 / 0.06)');
    expect(colors.radiusPill, '0');
    expect(colors.radiusXs, '12px');
    final unsafe = mist({
      '--app-bg': 'url(https://example.com/x.png)',
      '--sidebar-bg': 'var(--bg)',
      '--radius-pill': 'calc(100% - 1px)',
    });
    expect(unsafe.bg, '#191a31');
    expect(unsafe.surface, '#20213a');
    expect(unsafe.radiusPill, isNull);
  });

  test('深淺兩套都有：照這台裝置選的那一套，沒選過用主題預設的（不跟系統）', () {
    ThemeEntry both([String? given]) => entry(
      'dusk',
      manifest: ThemeManifest(
        id: 'dusk',
        name: '暮色',
        version: '1.0.0',
        variants: const {
          'dark': {'--bg': '#0f172a', '--fg': '#f8fafc'},
          'light': {'--bg': '#eaf1fb', '--fg': '#1e3a5f'},
        },
        defaultVariant: given,
      ),
    );
    expect(schemesOf(both()), ['light', 'dark']);
    expect(defaultVariant(both()), 'light');
    expect(defaultVariant(both('dark')), 'dark');
    expect(variantOf(both('dark')), 'dark');
    expect(variantOf(both('dark'), {'dusk': 'light'}), 'light');
    expect(variantOf(both(), {'dusk': 'system'}), 'system');
    expect(variantOf(both(), {'other': 'dark'}), 'light');
    // 只有一套：就是那一套，選過的不算數。
    final night = entry(
      'night',
      manifest: const ThemeManifest(id: 'night', name: 'night', version: '1.0.0', variants: {'dark': {}}),
    );
    expect(variantOf(night, {'night': 'light'}), 'dark');
    expect(themeName('dusk', list([both('dark')]), {'dusk': 'light'}), '暮色 · 浅色');
    expect(themeName('dusk', list([both('dark')])), '暮色 · 深色');
    expect(themeName('night', list([night])), 'night');
  });

  test('終端配色：寫了終端的字色、游標、選取或 16 色才算，只寫底色與邊框的不算；沒選過是要換', () {
    ThemeEntry tokens(Map<String, String> light, [Map<String, String> dark = const {}]) => entry(
      'claude',
      manifest: ThemeManifest(id: 'claude', name: 'Claude', version: '1.0.0', variants: {'light': light, 'dark': dark}),
    );
    expect(hasTerminalColors(tokens({'--bg': '#faf9f5'})), isFalse);
    expect(hasTerminalColors(tokens({'--term-bg': '#2f3437', '--term-border': '#2f3437'})), isFalse);
    expect(hasTerminalColors(tokens({'--bg': '#faf9f5'}, {'--term-red': '#ef4444'})), isTrue);
    expect(hasTerminalColors(tokens({'--term-fg': '#141413'})), isTrue);
    expect(hasTerminalColors(entry('bare')), isFalse);
    // Claude 預設終端配色關閉；其他帶終端配色的主題預設開啟。
    expect(terminalColorsOn('claude'), isFalse);
    expect(terminalColorsOn('claude', {'other': false}), isFalse);
    expect(terminalColorsOn('claude', {'claude': false}), isFalse);
    expect(terminalColorsOn('claude', {'claude': true}), isTrue);
    expect(terminalColorsOn('other'), isTrue);
    expect(terminalColorsOn('other', {'other': false}), isFalse);
  });

  test('預覽照用的那一套畫：另一套的顏色從它的變數取，跟隨系統是一半一半', () {
    final dusk = entry(
      'dusk',
      manifest: const ThemeManifest(
        id: 'dusk',
        name: '暮色',
        version: '1.0.0',
        defaultVariant: 'light',
        variants: {
          'light': {'--app-bg': 'linear-gradient(#e3edfa, #f6f9fd)'},
          'dark': {
            '--bg': '#0f172a',
            '--fg': '#f8fafc',
            '--primary': '#2563eb',
            '--bubble': '#1e3a5f',
            '--border': 'rgb(147 197 253 / 0.14)',
            '--sidebar-bg': 'var(--surface)',
          },
        },
        preview: {'bg': '#eaf1fb', 'fg': '#1e3a5f'},
      ),
    );
    final light = previewOf(dusk);
    expect(light.bg, contains('linear-gradient'));
    expect(light.fg, '#1e3a5f');
    final dark = previewOf(dusk, 'dark');
    // 清單的 preview 只描述預設的那一套，深色不拿來用。
    expect(dark.bg, '#0f172a');
    expect(dark.fg, '#f8fafc');
    expect(dark.accent, '#2563eb');
    expect(dark.bubble, '#1e3a5f');
    expect(dark.border, 'rgb(147 197 253 / 0.14)');
    expect(dark.surface, officialPreview['dark']!.surface);
    expect(previewProps(dusk, 'dark').split, isNull);
    final system = previewProps(dusk, 'system');
    expect(system.colors.fg, '#1e3a5f');
    expect(system.split?.fg, '#f8fafc');
  });

  test('清單一列的說明：有問題寫第一個問題；自定义、已安装／已停用／未安装與一句話說明', () {
    const manifest = ThemeManifest(id: 'claude', name: 'Claude', summary: 'Anthropic 的品牌色');
    expect(themeDetail(entry('claude', manifest: manifest, installed: false)), '未安装 · Anthropic 的品牌色');
    expect(themeDetail(entry('claude', manifest: manifest)), '已安装 · Anthropic 的品牌色');
    expect(themeDetail(entry('claude', manifest: manifest, enabled: false)), '已停用 · Anthropic 的品牌色');
    expect(themeDetail(entry('mine', group: 'custom', installed: false)), '自定义 · 未安装');
    expect(themeDetail(entry('bad', problems: ['不认得的文件：run.sh', '另一个'])), '不认得的文件：run.sh');
  });

  test('讀 /themes：清單、主題的設計變數與預覽', () {
    final themes = ThemeList.fromJson({
      'folder': 'themes',
      'path': '/srv/tap-code/themes',
      'apiVersion': 1,
      'themes': [
        {
          'id': 'claude',
          'group': 'default',
          'installed': false,
          'enabled': true,
          'problems': <String>[],
          'hash': 'h1',
          'manifest': {
            'id': 'claude',
            'name': 'Claude',
            'version': '1.0.0',
            'apiVersion': 1,
            'author': 'mundizzle（Tap-Code 移植）',
            'tags': ['主题', '浅色'],
            'defaultVariant': 'light',
            'variants': {
              'light': {
                'tokens': {'--bg': '#faf9f5', '--term-fg': '#141413'},
              },
              'dark': {
                'tokens': {'--bg': '#141413'},
              },
            },
            'preview': {'bg': '#faf9f5', 'accent': '#b25435'},
          },
        },
        {
          'id': 'broken',
          'group': 'custom',
          'installed': true,
          'enabled': true,
          'problems': ['没有 theme.json'],
        },
      ],
    });
    expect(themes.folder, 'themes');
    expect(themes.themes.map((item) => item.id), ['claude', 'broken']);
    final claude = themes.themes.first;
    expect(claude.manifest!.tags, ['主题', '浅色']);
    expect(schemesOf(claude), ['light', 'dark']);
    expect(hasTerminalColors(claude), isTrue);
    expect(previewOf(claude).accent, '#b25435');
    expect(themes.themes.last.manifest, isNull);
    expect(usableTheme(themes.themes.last), isFalse);
  });
}
