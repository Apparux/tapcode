// 測試共用的插件清單：Tap-Code 帶的三個預設插件（plugins/default/*/plugin.json 的內容，裝了、啟用著），跟測試後端的一樣。
// 設定 → 插件、插件頁與設定第一層的摘要照它畫。

/// `GET /plugins` 的回應；[enabled] 改某個插件的開關。
Map<String, Object?> defaultPluginList({Map<String, bool> enabled = const {}}) => {
  'folder': 'plugins',
  'path': '/srv/tap-code/plugins',
  'apiVersion': 2,
  'plugins': [
    for (final manifest in _manifests)
      {
        'manifest': manifest,
        'installed': true,
        'enabled': enabled[manifest['id']] ?? true,
        'group': 'default',
        'supported': true,
        'hash': manifest['id'],
      },
  ],
};

const _manifests = <Map<String, Object?>>[
  {
    'id': 'code-highlight',
    'name': '代码高亮',
    'version': '2.0.0',
    'apiVersion': 2,
    'author': 'Tap-Code',
    'license': 'MIT',
    'icon': 'code-xml',
    'tags': ['阅读', '代码'],
    'summary': '回复里的代码块照语言上色，颜色跟着主题',
    'description': '回复、计划与 Markdown 文件预览里标了语言的代码块照语言上色：关键字、字符串、数字、注释、函数、类型各有颜色，diff 的增删红绿分开。认得 TypeScript、JavaScript、Python、Rust、Go、Java、Swift、Kotlin、C/C++、C#、SQL、Shell、YAML、JSON、HTML、CSS 等近四十种常见语言；没标语言的代码块照原样显示，不猜语言。用 highlight.js（BSD-3-Clause），打开插件后第一次用到时才载入。',
    'entry': 'dist/main.js',
    'permissions': ['markdown.highlight'],
    'contributes': {
      'highlighters': [
        {
          'languages': ['*'],
        },
      ],
    },
    'preinstalled': true,
  },
  {
    'id': 'diagrams',
    'name': '图表与公式',
    'version': '2.0.0',
    'apiVersion': 2,
    'author': 'Tap-Code',
    'license': 'MIT',
    'icon': 'workflow',
    'tags': ['阅读', '图表'],
    'summary': '回复里的 Mermaid 画成流程图、时序图，\$…\$ 画成数学公式',
    'description': '回复里的 ```mermaid 代码块画成流程图、时序图、类图、状态图、甘特图等，颜色跟着浅色、深色主题；点图表可以放大看。数学公式写成 \$…\$、\$\$…\$\$、\\(…\\) 或 \\[…\\] 的画成公式（照 Pandoc 的规则，\$5 和 \$10 这种金额不会被当成公式）。写法有误时照原文显示。用 Mermaid（MIT）与 KaTeX（MIT），画面上第一次出现图表或公式时才载入。',
    'entry': 'dist/main.js',
    'permissions': ['markdown.render'],
    'contributes': {
      'markdownRenderers': [
        {'language': 'mermaid', 'output': 'svg', 'title': '图表'},
      ],
      'math': true,
    },
    'preinstalled': true,
  },
  {
    'id': 'lang-convert',
    'name': '语言转换',
    'version': '2.0.0',
    'apiVersion': 2,
    'author': 'Tap-Code',
    'license': 'MIT',
    'icon': 'languages',
    'tags': ['输入', '中文'],
    'summary': '在输入卡把文字转成另一种中文写法，发送前自动转换、同步预览',
    'description': '简体、繁体（台湾用语、香港、OpenCC 标准）与日文新字体之间互相转换，源语言和目标语言都可以选。简体转台湾用语时还能选日常或正式写法、在预览里点选换写法，并维护个人词库。',
    'entry': 'dist/main.js',
    'permissions': ['composer.read', 'composer.write', 'composer.watch', 'storage'],
    'contributes': {
      'composerActions': [
        {'id': 'convert', 'title': '转换'},
      ],
      'draftTransforms': [
        {'id': 'convert', 'title': '发送前转换'},
      ],
      'draftPreviews': [
        {'id': 'preview', 'title': '同步预览'},
      ],
      'settingsPage': {'title': '语言转换'},
    },
    'preinstalled': true,
  },
];
