# 第三方开源许可与素材声明

本文件列出 Tap-Code 仓库中包含的第三方素材、源码片段与三方依赖套件的许可信息。Tap-Code 自身代码依据仓库根目录的 `LICENSE`（Apache License 2.0）授权；以下各项保留其各自原有的版权与许可条款。凡仓库内无法核实上游来源或再分发许可的项目，均如实标为「待确认」；各厂商的标识与角色另行注明权利人。

---

## 一、仓库内直接附带的素材与源码

### 1. 字体文件

| 名称 | 来源 | 许可协议 | 仓库内路径 |
| --- | --- | --- | --- |
| Inter (v4.1) | https://github.com/rsms/inter | SIL Open Font License 1.1 | `app/assets/fonts/Inter-*.ttf`、`app/assets/fonts/Inter-OFL.txt`、`app/assets/fonts/web/Inter-*.woff2`、`app/assets/fonts/web/Inter-OFL.txt` |
| Noto Sans SC | https://github.com/notofonts/noto-cjk 与 https://github.com/google/fonts (`ofl/notosanssc`) | SIL Open Font License 1.1 | `app/assets/fonts/NotoSansSC-*.{otf,ttf}`、`app/assets/fonts/NotoSansSC-OFL.txt`、`app/assets/fonts/web/NotoSansSC-*.woff2`、`app/assets/fonts/web/NotoSansSC-OFL.txt` |
| Inconsolata | The Inconsolata Project Authors（具体上游版本与下载地址待确认） | SIL Open Font License 1.1 | `app/assets/fonts/Inconsolata.ttf`、`app/assets/fonts/Inconsolata-OFL.txt`、`app/assets/fonts/web/Inconsolata.woff2`、`app/assets/fonts/web/Inconsolata-OFL.txt` |
| Fira Code | https://github.com/tonsky/FiraCode（经 https://github.com/google/fonts `ofl/firacode`） | SIL Open Font License 1.1 | `app/assets/fonts/extra/FiraCode-*.ttf`、`app/assets/fonts/extra/FiraCode-OFL.txt` |
| Geist | https://github.com/vercel/geist-font（经 https://github.com/google/fonts `ofl/geist`） | SIL Open Font License 1.1 | `app/assets/fonts/extra/Geist-*.ttf`、`app/assets/fonts/extra/Geist-OFL.txt` |
| Geist Mono | https://github.com/vercel/geist-font（经 https://github.com/google/fonts `ofl/geistmono`） | SIL Open Font License 1.1 | `app/assets/fonts/extra/GeistMono-*.ttf`、`app/assets/fonts/extra/GeistMono-OFL.txt` |
| IBM Plex Sans | IBM Corp.（经 https://github.com/google/fonts `ofl/ibmplexsans`） | SIL Open Font License 1.1 | `app/assets/fonts/extra/IBMPlexSans-*.ttf`、`app/assets/fonts/extra/IBMPlexSans-OFL.txt` |
| IBM Plex Mono | IBM Corp.（经 https://github.com/google/fonts `ofl/ibmplexmono`） | SIL Open Font License 1.1 | `app/assets/fonts/extra/IBMPlexMono-*.ttf`、`app/assets/fonts/extra/IBMPlexMono-OFL.txt` |
| JetBrains Mono | https://github.com/JetBrains/JetBrainsMono（经 https://github.com/google/fonts `ofl/jetbrainsmono`） | SIL Open Font License 1.1 | `app/assets/fonts/extra/JetBrainsMono-*.ttf`、`app/assets/fonts/extra/JetBrainsMono-OFL.txt` |
| Maple Mono (v7.8) | https://github.com/subframe7536/maple-font | SIL Open Font License 1.1 | `app/assets/fonts/extra/MapleMono-*.ttf`、`app/assets/fonts/extra/MapleMono-OFL.txt` |
| Noto Serif SC | Google Inc.（经 https://github.com/google/fonts `ofl/notoserifsc`） | SIL Open Font License 1.1 | `app/assets/fonts/extra/NotoSerifSC-*.ttf`、`app/assets/fonts/extra/NotoSerifSC-OFL.txt` |
| Archivo | https://github.com/Omnibus-Type/Archivo（Copyright 2020 The Archivo Project Authors） | SIL Open Font License 1.1 | `themes/default/kinetic-constructivism/fonts/archivo-latin-wght-normal.woff2`、`Archivo-OFL.txt`、`app/test/fixtures/theme_fonts/archivo-latin-wght-normal.ttf` |
| Space Mono | https://github.com/googlefonts/spacemono（Copyright 2016 The Space Mono Project Authors） | SIL Open Font License 1.1 | `themes/default/kinetic-constructivism/fonts/space-mono-latin-*.woff2`、`SpaceMono-OFL.txt`、`app/test/fixtures/theme_fonts/space-mono-latin-*.ttf` |

### 2. 简繁转换词典与源码（OpenCC 及术语库）

| 名称 | 来源 | 许可协议 | 仓库内路径 |
| --- | --- | --- | --- |
| opencc-js | https://github.com/nk2028/opencc-js | MIT | `plugins/default/lang-convert/src/zhtw/opencc/core.js`、`core.d.ts`、`LICENSE`、`app/assets/zhtw/LICENSE-opencc-js.txt` |
| opencc-data / OpenCC 词典数据 | https://github.com/nk2028/opencc-data 与 https://github.com/BYVoid/OpenCC | Apache-2.0 | `plugins/default/lang-convert/data/opencc/dicts.js`、`dicts.d.ts`、`LICENSE-Apache-2.0.txt`、`plugins/default/lang-convert/src/zhtw/opencc/dicts-extra.js`、`plugins/default/lang-convert/data/candidates.ts`、`app/assets/zhtw/zhtw.json`（执行内核构建时由 `server/build.rs` 压缩内嵌供 `server/src/lang_convert.rs` 使用） |
| Taiwan.md 术语库改编子集 | https://taiwan.md/terminology/（https://github.com/frank890417/taiwan-md） | CC BY-SA 4.0 | `plugins/default/lang-convert/data/taiwan-md.ts`、`app/assets/zhtw/zhtw.json`（详情见 `app/assets/zhtw/THIRD_PARTY_LICENSES.md`） |
| rajatim/zhtw 术语核对条目 | https://github.com/rajatim/zhtw | MIT | `plugins/default/lang-convert/data/rules.ts`、`app/assets/zhtw/zhtw.json`（详情见 `plugins/default/lang-convert/data/THIRD_PARTY_LICENSES.md`） |

### 3. 图标集与语法高亮语言文件

| 名称 | 来源 | 许可协议 | 仓库内路径 |
| --- | --- | --- | --- |
| Lucide Icons (0.468.0) | https://github.com/lucide-icons/lucide | ISC | `app/lib/ui/icons.dart`、`app/tool/design/icons.json` |
| highlight.js 语言语法定义 (11.12.0) | https://github.com/highlightjs/highlight.js | BSD-3-Clause | `app/lib/plugins/code_highlight/languages/dart.dart`、`java.dart`、`perl.dart`、`swift.dart`、`typescript.dart` |

### 4. 主题与插件附带文件

| 名称 | 来源 | 许可协议 | 仓库内路径 |
| --- | --- | --- | --- |
| claude-theme 配色移植 | https://github.com/mundizzle/claude-theme（Copyright (c) 2025 Mundi Morgado） | MIT | `themes/default/claude/theme.json`、`LICENSE`、`README.md` |
| OpenUI Lang 1.0 规范参考与一致性测试样本 | https://github.com/thesysdev/openui（Copyright (c) 2011-2024 Thesys Inc.） | MIT | `plugins/default/ui-cards/`、`app/lib/plugins/ui_cards/`、`app/test/fixtures/openui_1_0/`（各目录内 `LICENSE`） |
| 其余默认主题、自定义主题与扩展示例 | 本项目编写（其中 `kinetic-constructivism`、`parallax-sections` 等参考公开设计风格示例，代码与 SVG 素材为本项目创作） | MIT（各目录内 `LICENSE`） | `themes/default/{apple-style,harness,kinetic-constructivism,liquid-glass,notion-style,stripe-style}/`、`themes/custom/parallax-sections/`、`docs/extensions/examples/` |

### 5. 各 CLI 与供应商图标及品牌素材

以下标识与像素角色仅用于标明会话所使用的 CLI，版权与商标权属于各自的权利人，不随本项目的 Apache-2.0 授权一并授予。Tap-Code 与这些厂商没有隶属、合作或背书关系。

| 名称 | 来源 | 许可协议 | 仓库内路径 |
| --- | --- | --- | --- |
| Antigravity 官方标识与 Swarm 像素角色 | Google Antigravity 官方站点与 CLI 1.5.17（记录见 `app/assets/brands/README.md`） | 版权与商标权属于 Google，不在本项目 Apache-2.0 授权范围内 | `app/assets/brands/antigravity.png`、`app/assets/mascots/antigravity*.svg` |
| Claude Code 标识与像素小螃蟹素材 | Anthropic Claude Code 视觉标识 | 版权与商标权属于 Anthropic，不在本项目 Apache-2.0 授权范围内 | `app/lib/cli/claude.dart`（`CliMark` SVG 路径）、`app/assets/mascots/crab*.svg` |
| Codex 标识与像素图标素材 | OpenAI Codex 视觉标识 | 版权与商标权属于 OpenAI，不在本项目 Apache-2.0 授权范围内 | `app/lib/cli/codex.dart`（`CliMark` SVG 路径）、`app/assets/mascots/codex*.svg` |

---

## 二、第三方依赖套件清单

以下清单根据 `package-lock.json`、`server/Cargo.lock` 与 `app/pubspec.lock` 以及对应依赖自带的许可元数据自动生成。

### 需单独说明的非宽松或双协议依赖

- **`elkjs`（0.9.3，`EPL-2.0`）**：npm 传递依赖，由 `plugins/default/diagrams` 的 `mermaid` 引入，仅在构建传统网页插件产物时由 `esbuild` 打包至 `plugins/default/diagrams/dist/`，未修改其源码；Flutter 客户端使用 Dart 套件 `mermaid_flutter` / `mermaid_core`（MIT）绘制图表，不依赖 `elkjs`。
- **`dompurify`（3.4.17，`MPL-2.0 OR Apache-2.0`）**：npm 传递依赖，由 `plugins/default/diagrams` 的 `mermaid` 引入；属双协议，本项目采用其中的 `Apache-2.0` 协议。
- **`r-efi`（5.3.0、6.0.0，`MIT OR Apache-2.0 OR LGPL-2.1-or-later`）**：Cargo 传递依赖，由 `getrandom` 仅在 `uefi` 目标下声明，Linux／macOS／Windows 构建均不编译该 crate；属三协议，本项目采用其中的 `MIT` 或 `Apache-2.0` 协议，不触发 LGPL 条款。
- **`dbus`（0.8.0，`MPL-2.0`）**：Pub 传递依赖，由 `file_picker` 的 Linux 桌面实现 `file_picker_linux` 引入，仅用于 Linux 桌面构建并按原样链接，Web／iOS／macOS／Android／Windows 客户端均不包含该代码。
- 经核查，当前 npm、Cargo 与 Pub 锁文件中不存在纯 GPL、LGPL 或 AGPL 依赖。

### 1. npm 依赖（共 223 项，来源 `package-lock.json`）

| 套件名称 | 版本 | 许可协议 | 范围 |
| --- | --- | --- | --- |
| `@antfu/install-pkg` | `2.1.0` | MIT | runtime |
| `@braintree/sanitize-url` | `7.1.2` | MIT | runtime |
| `@chevrotain/cst-dts-gen` | `13.2.0` | Apache-2.0 | runtime |
| `@chevrotain/gast` | `13.2.0` | Apache-2.0 | runtime |
| `@chevrotain/regexp-to-ast` | `13.2.0` | Apache-2.0 | runtime |
| `@chevrotain/types` | `13.2.0` | Apache-2.0 | runtime |
| `@chevrotain/utils` | `13.2.0` | Apache-2.0 | runtime |
| `@esbuild/aix-ppc64` | `0.28.2` | MIT | dev |
| `@esbuild/android-arm` | `0.28.2` | MIT | dev |
| `@esbuild/android-arm64` | `0.28.2` | MIT | dev |
| `@esbuild/android-x64` | `0.28.2` | MIT | dev |
| `@esbuild/darwin-arm64` | `0.28.2` | MIT | dev |
| `@esbuild/darwin-x64` | `0.28.2` | MIT | dev |
| `@esbuild/freebsd-arm64` | `0.28.2` | MIT | dev |
| `@esbuild/freebsd-x64` | `0.28.2` | MIT | dev |
| `@esbuild/linux-arm` | `0.28.2` | MIT | dev |
| `@esbuild/linux-arm64` | `0.28.2` | MIT | dev |
| `@esbuild/linux-ia32` | `0.28.2` | MIT | dev |
| `@esbuild/linux-loong64` | `0.28.2` | MIT | dev |
| `@esbuild/linux-mips64el` | `0.28.2` | MIT | dev |
| `@esbuild/linux-ppc64` | `0.28.2` | MIT | dev |
| `@esbuild/linux-riscv64` | `0.28.2` | MIT | dev |
| `@esbuild/linux-s390x` | `0.28.2` | MIT | dev |
| `@esbuild/linux-x64` | `0.28.2` | MIT | dev |
| `@esbuild/netbsd-arm64` | `0.28.2` | MIT | dev |
| `@esbuild/netbsd-x64` | `0.28.2` | MIT | dev |
| `@esbuild/openbsd-arm64` | `0.28.2` | MIT | dev |
| `@esbuild/openbsd-x64` | `0.28.2` | MIT | dev |
| `@esbuild/openharmony-arm64` | `0.28.2` | MIT | dev |
| `@esbuild/sunos-x64` | `0.28.2` | MIT | dev |
| `@esbuild/win32-arm64` | `0.28.2` | MIT | dev |
| `@esbuild/win32-ia32` | `0.28.2` | MIT | dev |
| `@esbuild/win32-x64` | `0.28.2` | MIT | dev |
| `@iconify/types` | `2.0.0` | MIT | runtime |
| `@iconify/utils` | `3.1.7` | MIT | runtime |
| `@jridgewell/sourcemap-codec` | `1.6.0` | MIT | dev |
| `@mermaid-js/parser` | `2.0.1` | MIT | runtime |
| `@napi-rs/lzma-linux-x64-gnu` | `1.5.1` | MIT | dev |
| `@rollup/rollup-android-arm-eabi` | `4.64.6` | MIT | dev |
| `@rollup/rollup-android-arm64` | `4.64.6` | MIT | dev |
| `@rollup/rollup-darwin-arm64` | `4.64.6` | MIT | dev |
| `@rollup/rollup-darwin-x64` | `4.64.6` | MIT | dev |
| `@rollup/rollup-freebsd-arm64` | `4.64.6` | MIT | dev |
| `@rollup/rollup-freebsd-x64` | `4.64.6` | MIT | dev |
| `@rollup/rollup-linux-arm-gnueabihf` | `4.64.6` | MIT | dev |
| `@rollup/rollup-linux-arm-musleabihf` | `4.64.6` | MIT | dev |
| `@rollup/rollup-linux-arm64-gnu` | `4.64.6` | MIT | dev |
| `@rollup/rollup-linux-arm64-musl` | `4.64.6` | MIT | dev |
| `@rollup/rollup-linux-loong64-gnu` | `4.64.6` | MIT | dev |
| `@rollup/rollup-linux-loong64-musl` | `4.64.6` | MIT | dev |
| `@rollup/rollup-linux-ppc64-gnu` | `4.64.6` | MIT | dev |
| `@rollup/rollup-linux-ppc64-musl` | `4.64.6` | MIT | dev |
| `@rollup/rollup-linux-riscv64-gnu` | `4.64.6` | MIT | dev |
| `@rollup/rollup-linux-riscv64-musl` | `4.64.6` | MIT | dev |
| `@rollup/rollup-linux-s390x-gnu` | `4.64.6` | MIT | dev |
| `@rollup/rollup-linux-x64-gnu` | `4.64.6` | MIT | dev |
| `@rollup/rollup-linux-x64-musl` | `4.64.6` | MIT | dev |
| `@rollup/rollup-openbsd-x64` | `4.64.6` | MIT | dev |
| `@rollup/rollup-openharmony-arm64` | `4.64.6` | MIT | dev |
| `@rollup/rollup-win32-arm64-msvc` | `4.64.6` | MIT | dev |
| `@rollup/rollup-win32-ia32-msvc` | `4.64.6` | MIT | dev |
| `@rollup/rollup-win32-x64-gnu` | `4.64.6` | MIT | dev |
| `@rollup/rollup-win32-x64-msvc` | `4.64.6` | MIT | dev |
| `@standard-schema/spec` | `1.1.0` | MIT | dev |
| `@types/chai` | `5.2.3` | MIT | dev |
| `@types/d3` | `7.4.3` | MIT | runtime |
| `@types/d3-array` | `3.2.2` | MIT | runtime |
| `@types/d3-axis` | `3.0.6` | MIT | runtime |
| `@types/d3-brush` | `3.0.6` | MIT | runtime |
| `@types/d3-chord` | `3.0.6` | MIT | runtime |
| `@types/d3-color` | `3.1.3` | MIT | runtime |
| `@types/d3-contour` | `3.0.6` | MIT | runtime |
| `@types/d3-delaunay` | `6.0.4` | MIT | runtime |
| `@types/d3-dispatch` | `3.0.7` | MIT | runtime |
| `@types/d3-drag` | `3.0.7` | MIT | runtime |
| `@types/d3-dsv` | `3.0.7` | MIT | runtime |
| `@types/d3-ease` | `3.0.2` | MIT | runtime |
| `@types/d3-fetch` | `3.0.7` | MIT | runtime |
| `@types/d3-force` | `3.0.10` | MIT | runtime |
| `@types/d3-format` | `3.0.4` | MIT | runtime |
| `@types/d3-geo` | `3.1.1` | MIT | runtime |
| `@types/d3-hierarchy` | `3.1.7` | MIT | runtime |
| `@types/d3-interpolate` | `3.0.4` | MIT | runtime |
| `@types/d3-path` | `3.1.1` | MIT | runtime |
| `@types/d3-polygon` | `3.0.2` | MIT | runtime |
| `@types/d3-quadtree` | `3.0.6` | MIT | runtime |
| `@types/d3-random` | `3.0.4` | MIT | runtime |
| `@types/d3-scale` | `4.0.9` | MIT | runtime |
| `@types/d3-scale-chromatic` | `3.1.0` | MIT | runtime |
| `@types/d3-selection` | `3.0.12` | MIT | runtime |
| `@types/d3-shape` | `3.2.0` | MIT | runtime |
| `@types/d3-time` | `3.0.4` | MIT | runtime |
| `@types/d3-time-format` | `4.0.3` | MIT | runtime |
| `@types/d3-timer` | `3.0.2` | MIT | runtime |
| `@types/d3-transition` | `3.0.9` | MIT | runtime |
| `@types/d3-zoom` | `3.0.9` | MIT | runtime |
| `@types/deep-eql` | `4.0.2` | MIT | dev |
| `@types/estree` | `1.0.9` | MIT | dev |
| `@types/geojson` | `7946.0.16` | MIT | runtime |
| `@types/trusted-types` | `2.0.7` | MIT | runtime |
| `@upsetjs/venn.js` | `2.0.0` | MIT | runtime |
| `@vitest/expect` | `4.1.12` | MIT | dev |
| `@vitest/mocker` | `4.1.12` | MIT | dev |
| `@vitest/pretty-format` | `4.1.12` | MIT | dev |
| `@vitest/runner` | `4.1.12` | MIT | dev |
| `@vitest/snapshot` | `4.1.12` | MIT | dev |
| `@vitest/spy` | `4.1.12` | MIT | dev |
| `@vitest/utils` | `4.1.12` | MIT | dev |
| `@xterm/xterm` | `6.0.0` | MIT | dev |
| `assertion-error` | `2.0.1` | MIT | dev |
| `chai` | `6.3.0` | MIT | dev |
| `chevrotain` | `13.2.0` | Apache-2.0 | runtime |
| `commander` | `15.0.0` | MIT | runtime |
| `commander` | `7.2.0` | MIT | runtime |
| `convert-source-map` | `2.0.0` | MIT | dev |
| `cose-base` | `1.0.3` | MIT | runtime |
| `cose-base` | `2.2.0` | MIT | runtime |
| `cssesc` | `3.0.0` | MIT | dev |
| `cytoscape` | `3.34.4` | MIT | runtime |
| `cytoscape-cose-bilkent` | `4.1.0` | MIT | runtime |
| `cytoscape-fcose` | `2.2.0` | MIT | runtime |
| `d3` | `7.9.0` | ISC | runtime |
| `d3-array` | `2.12.1` | BSD-3-Clause | runtime |
| `d3-array` | `3.2.4` | ISC | runtime |
| `d3-axis` | `3.0.0` | ISC | runtime |
| `d3-brush` | `3.0.0` | ISC | runtime |
| `d3-chord` | `3.0.1` | ISC | runtime |
| `d3-color` | `3.1.0` | ISC | runtime |
| `d3-contour` | `4.0.2` | ISC | runtime |
| `d3-delaunay` | `6.0.4` | ISC | runtime |
| `d3-dispatch` | `3.0.1` | ISC | runtime |
| `d3-drag` | `3.0.0` | ISC | runtime |
| `d3-dsv` | `3.0.1` | ISC | runtime |
| `d3-ease` | `3.0.1` | BSD-3-Clause | runtime |
| `d3-fetch` | `3.0.1` | ISC | runtime |
| `d3-force` | `3.0.0` | ISC | runtime |
| `d3-format` | `3.1.2` | ISC | runtime |
| `d3-geo` | `3.1.1` | ISC | runtime |
| `d3-hierarchy` | `3.1.2` | ISC | runtime |
| `d3-interpolate` | `3.0.1` | ISC | runtime |
| `d3-path` | `1.0.9` | BSD-3-Clause | runtime |
| `d3-path` | `3.1.0` | ISC | runtime |
| `d3-polygon` | `3.0.1` | ISC | runtime |
| `d3-quadtree` | `3.0.1` | ISC | runtime |
| `d3-random` | `3.0.1` | ISC | runtime |
| `d3-sankey` | `0.12.3` | BSD-3-Clause | runtime |
| `d3-scale` | `4.0.2` | ISC | runtime |
| `d3-scale-chromatic` | `3.1.0` | ISC | runtime |
| `d3-selection` | `3.0.0` | ISC | runtime |
| `d3-shape` | `1.3.7` | BSD-3-Clause | runtime |
| `d3-shape` | `3.2.0` | ISC | runtime |
| `d3-time` | `3.1.0` | ISC | runtime |
| `d3-time-format` | `4.1.0` | ISC | runtime |
| `d3-timer` | `3.0.1` | ISC | runtime |
| `d3-transition` | `3.0.1` | ISC | runtime |
| `d3-zoom` | `3.0.0` | ISC | runtime |
| `dagre-d3-es` | `7.0.14` | MIT | runtime |
| `dayjs` | `1.11.23` | MIT | runtime |
| `delaunator` | `5.1.0` | ISC | runtime |
| `dompurify` | `3.4.17` | (MPL-2.0 OR Apache-2.0) | runtime |
| `elkjs` | `0.9.3` | EPL-2.0 | runtime |
| `es-module-lexer` | `2.3.2` | MIT | dev |
| `es-toolkit` | `1.52.0` | MIT | runtime |
| `esbuild` | `0.28.2` | MIT | dev |
| `estree-walker` | `3.0.3` | MIT | dev |
| `expect-type` | `1.4.0` | Apache-2.0 | dev |
| `fdir` | `6.5.0` | MIT | dev |
| `fsevents` | `2.3.3` | MIT | dev |
| `hachure-fill` | `0.5.2` | MIT | runtime |
| `highlight.js` | `11.12.0` | BSD-3-Clause | runtime |
| `iconv-lite` | `0.6.3` | MIT | runtime |
| `import-meta-resolve` | `4.2.0` | MIT | runtime |
| `internmap` | `1.0.1` | ISC | runtime |
| `internmap` | `2.0.3` | ISC | runtime |
| `katex` | `0.18.10` | MIT | runtime |
| `katex` | `0.19.0` | MIT | runtime |
| `khroma` | `2.1.0` | MIT | runtime |
| `layout-base` | `1.0.2` | MIT | runtime |
| `layout-base` | `2.0.1` | MIT | runtime |
| `lodash-es` | `4.18.1` | MIT | runtime |
| `lucide-react` | `0.468.0` | ISC | runtime |
| `magic-string` | `0.30.21` | MIT | dev |
| `marked` | `16.4.2` | MIT | runtime |
| `mermaid` | `12.2.0` | MIT | runtime |
| `modern-screenshot` | `4.7.0` | MIT | runtime |
| `nanoid` | `3.3.20` | MIT | dev |
| `obug` | `2.2.1` | MIT | dev |
| `package-manager-detector` | `1.9.0` | MIT | runtime |
| `path-data-parser` | `0.1.0` | MIT | runtime |
| `pathe` | `2.0.3` | MIT | dev |
| `picocolors` | `1.1.1` | ISC | dev |
| `picomatch` | `4.0.7` | MIT | dev |
| `playwright` | `1.64.1` | Apache-2.0 | dev |
| `playwright-core` | `1.64.1` | Apache-2.0 | dev |
| `points-on-curve` | `0.2.0` | MIT | runtime |
| `points-on-path` | `0.2.1` | MIT | runtime |
| `postcss` | `8.5.31` | MIT | dev |
| `postcss-selector-parser` | `7.1.6` | MIT | dev |
| `postcss-value-parser` | `4.2.0` | MIT | dev |
| `prettier` | `3.9.10` | MIT | dev |
| `react` | `19.3.1` | MIT | runtime |
| `robust-predicates` | `3.0.3` | Unlicense | runtime |
| `rollup` | `4.64.6` | MIT | dev |
| `roughjs` | `4.6.6` | MIT | runtime |
| `rw` | `1.3.3` | BSD-3-Clause | runtime |
| `safer-buffer` | `2.1.2` | MIT | runtime |
| `siginfo` | `2.0.0` | ISC | dev |
| `source-map-js` | `1.2.2` | BSD-3-Clause | dev |
| `stackback` | `0.0.2` | MIT | dev |
| `std-env` | `4.3.0` | MIT | dev |
| `stylis` | `4.4.0` | MIT | runtime |
| `tinybench` | `2.9.0` | MIT | dev |
| `tinyexec` | `1.3.1` | MIT | runtime |
| `tinyglobby` | `0.2.17` | MIT | dev |
| `tinyrainbow` | `3.2.0` | MIT | dev |
| `ts-dedent` | `2.3.0` | MIT | runtime |
| `typescript` | `5.9.3` | Apache-2.0 | dev |
| `util-deprecate` | `1.0.2` | MIT | dev |
| `uuid` | `14.0.3` | MIT | runtime |
| `vite` | `7.3.7` | MIT | dev |
| `vitest` | `4.1.12` | MIT | dev |
| `why-is-node-running` | `2.3.0` | MIT | dev |
| `ws` | `8.22.0` | MIT | dev |

### 2. Cargo 依赖（共 356 项，来源 `server/Cargo.lock`）

| Crate 名称 | 版本 | 许可协议 |
| --- | --- | --- |
| `adler2` | `2.0.1` | 0BSD OR MIT OR Apache-2.0 |
| `aead` | `0.5.2` | MIT OR Apache-2.0 |
| `aes` | `0.8.4` | MIT OR Apache-2.0 |
| `aes-gcm` | `0.10.3` | Apache-2.0 OR MIT |
| `ahash` | `0.8.12` | MIT OR Apache-2.0 |
| `aho-corasick` | `1.1.5` | Unlicense OR MIT |
| `alloc-no-stdlib` | `3.0.0` | BSD-3-Clause |
| `alloc-stdlib` | `0.3.0` | BSD-3-Clause |
| `anstream` | `0.6.21` | MIT OR Apache-2.0 |
| `anstyle` | `1.0.13` | MIT OR Apache-2.0 |
| `anstyle-parse` | `0.2.7` | MIT OR Apache-2.0 |
| `anstyle-query` | `1.1.5` | MIT OR Apache-2.0 |
| `anstyle-wincon` | `3.0.11` | MIT OR Apache-2.0 |
| `anyhow` | `1.0.101` | MIT OR Apache-2.0 |
| `async-compression` | `0.4.50` | MIT OR Apache-2.0 |
| `atomic-waker` | `1.1.2` | Apache-2.0 OR MIT |
| `autocfg` | `1.5.0` | Apache-2.0 OR MIT |
| `axum` | `0.8.8` | MIT |
| `axum-core` | `0.5.6` | MIT |
| `base16ct` | `0.2.0` | Apache-2.0 OR MIT |
| `base64` | `0.22.1` | MIT OR Apache-2.0 |
| `base64ct` | `1.8.3` | Apache-2.0 OR MIT |
| `bitflags` | `1.3.2` | MIT/Apache-2.0 |
| `bitflags` | `2.13.2` | MIT OR Apache-2.0 |
| `block-buffer` | `0.10.4` | MIT OR Apache-2.0 |
| `brotli` | `9.0.0` | BSD-3-Clause AND MIT |
| `brotli-decompressor` | `6.0.1` | BSD-3-Clause/MIT |
| `bstr` | `1.14.0` | MIT OR Apache-2.0 |
| `bumpalo` | `3.19.1` | MIT OR Apache-2.0 |
| `bytemuck` | `1.25.0` | Zlib OR Apache-2.0 OR MIT |
| `byteorder-lite` | `0.1.0` | Unlicense OR MIT |
| `bytes` | `1.11.1` | MIT |
| `cc` | `1.2.55` | MIT OR Apache-2.0 |
| `cfg-if` | `1.0.4` | MIT OR Apache-2.0 |
| `cfg_aliases` | `0.2.2` | MIT |
| `chacha20` | `0.10.2` | MIT OR Apache-2.0 |
| `cipher` | `0.4.4` | MIT OR Apache-2.0 |
| `clap` | `4.5.57` | MIT OR Apache-2.0 |
| `clap_builder` | `4.5.57` | MIT OR Apache-2.0 |
| `clap_derive` | `4.5.55` | MIT OR Apache-2.0 |
| `clap_lex` | `0.7.7` | MIT OR Apache-2.0 |
| `colorchoice` | `1.0.4` | MIT OR Apache-2.0 |
| `compression-codecs` | `0.4.45` | MIT OR Apache-2.0 |
| `compression-core` | `0.4.33` | MIT OR Apache-2.0 |
| `const-oid` | `0.9.6` | Apache-2.0 OR MIT |
| `cpufeatures` | `0.2.17` | MIT OR Apache-2.0 |
| `cpufeatures` | `0.3.1` | MIT OR Apache-2.0 |
| `crc32fast` | `1.5.0` | MIT OR Apache-2.0 |
| `crossbeam-deque` | `0.8.8` | MIT OR Apache-2.0 |
| `crossbeam-epoch` | `0.9.21` | MIT OR Apache-2.0 |
| `crossbeam-utils` | `0.8.23` | MIT OR Apache-2.0 |
| `crypto-bigint` | `0.5.5` | Apache-2.0 OR MIT |
| `crypto-common` | `0.1.7` | MIT OR Apache-2.0 |
| `ctr` | `0.9.2` | MIT OR Apache-2.0 |
| `data-encoding` | `2.10.0` | MIT |
| `defmt` | `1.2.0` | MIT OR Apache-2.0 |
| `defmt-macros` | `1.2.0` | MIT OR Apache-2.0 |
| `defmt-parser` | `1.1.0` | MIT OR Apache-2.0 |
| `der` | `0.7.10` | Apache-2.0 OR MIT |
| `deranged` | `0.5.9` | MIT OR Apache-2.0 |
| `digest` | `0.10.7` | MIT OR Apache-2.0 |
| `displaydoc` | `0.2.7` | MIT OR Apache-2.0 |
| `downcast-rs` | `1.2.1` | MIT/Apache-2.0 |
| `ecdsa` | `0.16.9` | Apache-2.0 OR MIT |
| `elliptic-curve` | `0.13.8` | Apache-2.0 OR MIT |
| `equivalent` | `1.0.3` | Apache-2.0 OR MIT |
| `errno` | `0.3.14` | MIT OR Apache-2.0 |
| `fallible-iterator` | `0.3.0` | MIT/Apache-2.0 |
| `fallible-streaming-iterator` | `0.1.9` | MIT/Apache-2.0 |
| `fastrand` | `2.5.0` | Apache-2.0 OR MIT |
| `fdeflate` | `0.3.7` | MIT OR Apache-2.0 |
| `ff` | `0.13.1` | MIT/Apache-2.0 |
| `filedescriptor` | `0.8.3` | MIT |
| `filetime` | `0.2.29` | MIT/Apache-2.0 |
| `find-msvc-tools` | `0.1.9` | MIT OR Apache-2.0 |
| `flate2` | `1.1.9` | MIT OR Apache-2.0 |
| `flume` | `0.12.0` | Apache-2.0/MIT |
| `form_urlencoded` | `1.2.2` | MIT OR Apache-2.0 |
| `fsevent-sys` | `4.1.0` | MIT |
| `futures-channel` | `0.3.34` | MIT OR Apache-2.0 |
| `futures-core` | `0.3.34` | MIT OR Apache-2.0 |
| `futures-io` | `0.3.34` | MIT OR Apache-2.0 |
| `futures-macro` | `0.3.34` | MIT OR Apache-2.0 |
| `futures-sink` | `0.3.34` | MIT OR Apache-2.0 |
| `futures-task` | `0.3.34` | MIT OR Apache-2.0 |
| `futures-util` | `0.3.34` | MIT OR Apache-2.0 |
| `generic-array` | `0.14.7` | MIT |
| `getrandom` | `0.2.17` | MIT OR Apache-2.0 |
| `getrandom` | `0.3.4` | MIT OR Apache-2.0 |
| `getrandom` | `0.4.3` | MIT OR Apache-2.0 |
| `ghash` | `0.5.1` | Apache-2.0 OR MIT |
| `globset` | `0.4.22` | Unlicense OR MIT |
| `group` | `0.13.0` | MIT/Apache-2.0 |
| `hashbrown` | `0.14.5` | MIT OR Apache-2.0 |
| `hashbrown` | `0.17.1` | MIT OR Apache-2.0 |
| `hashlink` | `0.9.1` | MIT OR Apache-2.0 |
| `heck` | `0.5.0` | MIT OR Apache-2.0 |
| `hkdf` | `0.12.4` | MIT OR Apache-2.0 |
| `hmac` | `0.12.1` | MIT OR Apache-2.0 |
| `http` | `1.4.0` | MIT OR Apache-2.0 |
| `http-body` | `1.0.1` | MIT |
| `http-body-util` | `0.1.3` | MIT |
| `http-range-header` | `0.4.2` | MIT |
| `httparse` | `1.10.1` | MIT OR Apache-2.0 |
| `httpdate` | `1.0.3` | MIT OR Apache-2.0 |
| `hyper` | `1.8.1` | MIT |
| `hyper-rustls` | `0.27.10` | Apache-2.0 OR ISC OR MIT |
| `hyper-util` | `0.1.20` | MIT |
| `icu_collections` | `2.3.0` | Unicode-3.0 |
| `icu_locale_core` | `2.3.0` | Unicode-3.0 |
| `icu_normalizer` | `2.3.0` | Unicode-3.0 |
| `icu_normalizer_data` | `2.3.0` | Unicode-3.0 |
| `icu_properties` | `2.3.0` | Unicode-3.0 |
| `icu_properties_data` | `2.3.0` | Unicode-3.0 |
| `icu_provider` | `2.3.1` | Unicode-3.0 |
| `idna` | `1.1.0` | MIT OR Apache-2.0 |
| `idna_adapter` | `1.2.2` | Apache-2.0 OR MIT |
| `if-addrs` | `0.15.0` | MIT OR BSD-3-Clause |
| `ignore` | `0.4.35` | Unlicense OR MIT |
| `image` | `0.25.10` | MIT OR Apache-2.0 |
| `indexmap` | `2.14.2` | Apache-2.0 OR MIT |
| `inotify` | `0.9.6` | ISC |
| `inotify-sys` | `0.1.5` | ISC |
| `inout` | `0.1.4` | MIT OR Apache-2.0 |
| `ioctl-rs` | `0.1.6` | MIT |
| `ipnet` | `2.12.2` | MIT OR Apache-2.0 |
| `iri-string` | `0.7.14` | MIT OR Apache-2.0 |
| `is_terminal_polyfill` | `1.70.2` | MIT OR Apache-2.0 |
| `itoa` | `1.0.17` | MIT OR Apache-2.0 |
| `jiff` | `0.2.38` | Unlicense OR MIT |
| `jiff-core` | `0.1.1` | Unlicense OR MIT |
| `jiff-static` | `0.2.38` | Unlicense OR MIT |
| `jiff-tzdb` | `0.1.9` | Unlicense OR MIT |
| `jiff-tzdb-platform` | `0.1.3` | Unlicense OR MIT |
| `js-sys` | `0.3.106` | MIT OR Apache-2.0 |
| `kqueue` | `1.2.0` | MIT |
| `kqueue-sys` | `1.1.2` | MIT |
| `lazy_static` | `1.5.0` | MIT OR Apache-2.0 |
| `libc` | `0.2.191` | MIT OR Apache-2.0 |
| `libsqlite3-sys` | `0.30.1` | MIT |
| `linux-raw-sys` | `0.11.0` | Apache-2.0 WITH LLVM-exception OR Apache-2.0 OR MIT |
| `litemap` | `0.8.3` | Unicode-3.0 |
| `lock_api` | `0.4.14` | MIT OR Apache-2.0 |
| `log` | `0.4.29` | MIT OR Apache-2.0 |
| `lru-slab` | `0.1.3` | MIT OR Apache-2.0 OR Zlib |
| `matchit` | `0.8.4` | MIT AND BSD-3-Clause |
| `mdns-sd` | `0.22.1` | Apache-2.0 OR MIT |
| `memchr` | `2.8.0` | Unlicense OR MIT |
| `memoffset` | `0.6.5` | MIT |
| `mime` | `0.3.17` | MIT OR Apache-2.0 |
| `mime_guess` | `2.0.5` | MIT |
| `miniz_oxide` | `0.8.9` | MIT OR Zlib OR Apache-2.0 |
| `mio` | `0.8.11` | MIT |
| `mio` | `1.2.5` | MIT |
| `moxcms` | `0.8.1` | BSD-3-Clause OR Apache-2.0 |
| `nix` | `0.25.1` | MIT |
| `notify` | `6.1.1` | CC0-1.0 |
| `num-conv` | `0.2.2` | MIT OR Apache-2.0 |
| `num-traits` | `0.2.19` | MIT OR Apache-2.0 |
| `once_cell` | `1.21.3` | MIT OR Apache-2.0 |
| `once_cell_polyfill` | `1.70.2` | MIT OR Apache-2.0 |
| `opaque-debug` | `0.3.1` | MIT OR Apache-2.0 |
| `p256` | `0.13.2` | Apache-2.0 OR MIT |
| `parking_lot` | `0.12.5` | MIT OR Apache-2.0 |
| `parking_lot_core` | `0.9.12` | MIT OR Apache-2.0 |
| `pem-rfc7468` | `0.7.0` | Apache-2.0 OR MIT |
| `percent-encoding` | `2.3.2` | MIT OR Apache-2.0 |
| `pin-project-lite` | `0.2.16` | Apache-2.0 OR MIT |
| `pin-utils` | `0.1.0` | MIT OR Apache-2.0 |
| `pkcs8` | `0.10.2` | Apache-2.0 OR MIT |
| `pkg-config` | `0.3.32` | MIT OR Apache-2.0 |
| `png` | `0.18.1` | MIT OR Apache-2.0 |
| `polyval` | `0.6.2` | Apache-2.0 OR MIT |
| `portable-atomic` | `1.15.0` | Apache-2.0 OR MIT |
| `portable-atomic-util` | `0.2.8` | Apache-2.0 OR MIT |
| `portable-pty` | `0.8.1` | MIT |
| `potential_utf` | `0.1.6` | Unicode-3.0 |
| `powerfmt` | `0.2.1` | MIT OR Apache-2.0 |
| `ppv-lite86` | `0.2.21` | MIT OR Apache-2.0 |
| `primeorder` | `0.13.6` | Apache-2.0 OR MIT |
| `proc-macro2` | `1.0.106` | MIT OR Apache-2.0 |
| `pxfm` | `0.1.30` | BSD-3-Clause OR Apache-2.0 |
| `quinn` | `0.11.12` | MIT OR Apache-2.0 |
| `quinn-proto` | `0.11.19` | MIT OR Apache-2.0 |
| `quinn-udp` | `0.5.16` | MIT OR Apache-2.0 |
| `quote` | `1.0.44` | MIT OR Apache-2.0 |
| `r-efi` | `5.3.0` | MIT OR Apache-2.0 OR LGPL-2.1-or-later |
| `r-efi` | `6.0.0` | MIT OR Apache-2.0 OR LGPL-2.1-or-later |
| `rand` | `0.10.3` | MIT OR Apache-2.0 |
| `rand` | `0.8.6` | MIT OR Apache-2.0 |
| `rand` | `0.9.3` | MIT OR Apache-2.0 |
| `rand_chacha` | `0.3.1` | MIT OR Apache-2.0 |
| `rand_chacha` | `0.9.0` | MIT OR Apache-2.0 |
| `rand_core` | `0.10.1` | MIT OR Apache-2.0 |
| `rand_core` | `0.6.4` | MIT OR Apache-2.0 |
| `rand_core` | `0.9.5` | MIT OR Apache-2.0 |
| `rand_pcg` | `0.10.2` | MIT OR Apache-2.0 |
| `rcgen` | `0.13.2` | MIT OR Apache-2.0 |
| `redox_syscall` | `0.5.18` | MIT |
| `regex-automata` | `0.4.19` | MIT OR Apache-2.0 |
| `regex-syntax` | `0.8.12` | MIT OR Apache-2.0 |
| `reqwest` | `0.12.28` | MIT OR Apache-2.0 |
| `rfc6979` | `0.4.0` | Apache-2.0 OR MIT |
| `ring` | `0.17.14` | Apache-2.0 AND ISC |
| `rusqlite` | `0.32.1` | MIT |
| `rustc-hash` | `2.1.3` | Apache-2.0 OR MIT |
| `rustix` | `1.1.3` | Apache-2.0 WITH LLVM-exception OR Apache-2.0 OR MIT |
| `rustls` | `0.23.46` | Apache-2.0 OR ISC OR MIT |
| `rustls-pki-types` | `1.15.1` | MIT OR Apache-2.0 |
| `rustls-webpki` | `0.103.15` | ISC |
| `rustversion` | `1.0.23` | MIT OR Apache-2.0 |
| `ryu` | `1.0.23` | Apache-2.0 OR BSL-1.0 |
| `same-file` | `1.0.6` | Unlicense/MIT |
| `scopeguard` | `1.2.0` | MIT OR Apache-2.0 |
| `sec1` | `0.7.3` | Apache-2.0 OR MIT |
| `serde` | `1.0.228` | MIT OR Apache-2.0 |
| `serde_core` | `1.0.228` | MIT OR Apache-2.0 |
| `serde_derive` | `1.0.228` | MIT OR Apache-2.0 |
| `serde_json` | `1.0.151` | MIT OR Apache-2.0 |
| `serde_path_to_error` | `0.1.20` | MIT OR Apache-2.0 |
| `serde_spanned` | `1.1.2` | MIT OR Apache-2.0 |
| `serde_urlencoded` | `0.7.1` | MIT/Apache-2.0 |
| `serial` | `0.4.0` | MIT |
| `serial-core` | `0.4.0` | MIT |
| `serial-unix` | `0.4.0` | MIT |
| `serial-windows` | `0.4.0` | MIT |
| `sha1` | `0.10.6` | MIT OR Apache-2.0 |
| `sha2` | `0.10.9` | MIT OR Apache-2.0 |
| `shared_library` | `0.1.9` | Apache-2.0/MIT |
| `shell-words` | `1.1.1` | MIT/Apache-2.0 |
| `shlex` | `1.3.0` | MIT OR Apache-2.0 |
| `signal-hook-registry` | `1.4.8` | MIT OR Apache-2.0 |
| `signature` | `2.2.0` | Apache-2.0 OR MIT |
| `simd-adler32` | `0.3.8` | MIT |
| `slab` | `0.4.12` | MIT |
| `smallvec` | `1.15.1` | MIT OR Apache-2.0 |
| `socket-pktinfo` | `0.4.3` | MIT |
| `socket2` | `0.6.2` | MIT OR Apache-2.0 |
| `spin` | `0.9.9` | MIT |
| `spki` | `0.7.3` | Apache-2.0 OR MIT |
| `stable_deref_trait` | `1.2.1` | MIT OR Apache-2.0 |
| `strsim` | `0.11.1` | MIT |
| `subtle` | `2.6.1` | BSD-3-Clause |
| `syn` | `2.0.114` | MIT OR Apache-2.0 |
| `syn` | `3.0.6` | MIT OR Apache-2.0 |
| `sync_wrapper` | `1.0.2` | Apache-2.0 |
| `synstructure` | `0.14.0` | MIT |
| `tempfile` | `3.24.0` | MIT OR Apache-2.0 |
| `termios` | `0.2.2` | MIT |
| `thiserror` | `1.0.69` | MIT OR Apache-2.0 |
| `thiserror` | `2.0.18` | MIT OR Apache-2.0 |
| `thiserror-impl` | `1.0.69` | MIT OR Apache-2.0 |
| `thiserror-impl` | `2.0.18` | MIT OR Apache-2.0 |
| `time` | `0.3.55` | MIT OR Apache-2.0 |
| `time-core` | `0.1.9` | MIT OR Apache-2.0 |
| `tinystr` | `0.8.4` | Unicode-3.0 |
| `tinyvec` | `1.13.3` | Zlib OR Apache-2.0 OR MIT |
| `tokio` | `1.49.0` | MIT |
| `tokio-macros` | `2.6.0` | MIT |
| `tokio-rustls` | `0.26.6` | MIT OR Apache-2.0 |
| `tokio-tungstenite` | `0.28.0` | MIT |
| `tokio-util` | `0.7.18` | MIT |
| `toml` | `0.9.12+spec-1.1.0` | MIT OR Apache-2.0 |
| `toml_datetime` | `0.7.5+spec-1.1.0` | MIT OR Apache-2.0 |
| `toml_edit` | `0.23.10+spec-1.0.0` | MIT OR Apache-2.0 |
| `toml_parser` | `1.1.5+spec-1.1.0` | MIT OR Apache-2.0 |
| `toml_writer` | `1.1.3+spec-1.1.0` | MIT OR Apache-2.0 |
| `tower` | `0.5.3` | MIT |
| `tower-http` | `0.6.8` | MIT |
| `tower-layer` | `0.3.3` | MIT |
| `tower-service` | `0.3.3` | MIT |
| `tracing` | `0.1.44` | MIT |
| `tracing-core` | `0.1.36` | MIT |
| `try-lock` | `0.2.5` | MIT |
| `tungstenite` | `0.28.0` | MIT OR Apache-2.0 |
| `typenum` | `1.19.0` | MIT OR Apache-2.0 |
| `unicase` | `2.9.0` | MIT OR Apache-2.0 |
| `unicode-ident` | `1.0.23` | (MIT OR Apache-2.0) AND Unicode-3.0 |
| `unicode-width` | `0.2.3` | MIT OR Apache-2.0 |
| `universal-hash` | `0.5.1` | MIT OR Apache-2.0 |
| `untrusted` | `0.9.0` | ISC |
| `url` | `2.5.8` | MIT OR Apache-2.0 |
| `utf-8` | `0.7.6` | MIT OR Apache-2.0 |
| `utf8_iter` | `1.0.4` | Apache-2.0 OR MIT |
| `utf8parse` | `0.2.2` | Apache-2.0 OR MIT |
| `uuid` | `1.20.0` | Apache-2.0 OR MIT |
| `vcpkg` | `0.2.15` | MIT/Apache-2.0 |
| `version_check` | `0.9.5` | MIT/Apache-2.0 |
| `walkdir` | `2.5.0` | Unlicense/MIT |
| `want` | `0.3.2` | MIT |
| `wasi` | `0.11.1+wasi-snapshot-preview1` | Apache-2.0 WITH LLVM-exception OR Apache-2.0 OR MIT |
| `wasip2` | `1.0.4+wasi-0.2.12` | Apache-2.0 WITH LLVM-exception OR Apache-2.0 OR MIT |
| `wasm-bindgen` | `0.2.129` | MIT OR Apache-2.0 |
| `wasm-bindgen-futures` | `0.4.79` | MIT OR Apache-2.0 |
| `wasm-bindgen-macro` | `0.2.129` | MIT OR Apache-2.0 |
| `wasm-bindgen-macro-support` | `0.2.129` | MIT OR Apache-2.0 |
| `wasm-bindgen-shared` | `0.2.129` | MIT OR Apache-2.0 |
| `wasm-streams` | `0.4.2` | MIT OR Apache-2.0 |
| `web-sys` | `0.3.106` | MIT OR Apache-2.0 |
| `web-time` | `1.1.0` | MIT OR Apache-2.0 |
| `webpki-roots` | `0.26.11` | CDLA-Permissive-2.0 |
| `webpki-roots` | `1.0.9` | CDLA-Permissive-2.0 |
| `winapi` | `0.3.9` | MIT/Apache-2.0 |
| `winapi-i686-pc-windows-gnu` | `0.4.0` | MIT/Apache-2.0 |
| `winapi-util` | `0.1.11` | Unlicense OR MIT |
| `winapi-x86_64-pc-windows-gnu` | `0.4.0` | MIT/Apache-2.0 |
| `windows-link` | `0.2.1` | MIT OR Apache-2.0 |
| `windows-sys` | `0.48.0` | MIT OR Apache-2.0 |
| `windows-sys` | `0.52.0` | MIT OR Apache-2.0 |
| `windows-sys` | `0.60.2` | MIT OR Apache-2.0 |
| `windows-sys` | `0.61.2` | MIT OR Apache-2.0 |
| `windows-targets` | `0.48.5` | MIT OR Apache-2.0 |
| `windows-targets` | `0.52.6` | MIT OR Apache-2.0 |
| `windows-targets` | `0.53.5` | MIT OR Apache-2.0 |
| `windows_aarch64_gnullvm` | `0.48.5` | MIT OR Apache-2.0 |
| `windows_aarch64_gnullvm` | `0.52.6` | MIT OR Apache-2.0 |
| `windows_aarch64_gnullvm` | `0.53.1` | MIT OR Apache-2.0 |
| `windows_aarch64_msvc` | `0.48.5` | MIT OR Apache-2.0 |
| `windows_aarch64_msvc` | `0.52.6` | MIT OR Apache-2.0 |
| `windows_aarch64_msvc` | `0.53.1` | MIT OR Apache-2.0 |
| `windows_i686_gnu` | `0.48.5` | MIT OR Apache-2.0 |
| `windows_i686_gnu` | `0.52.6` | MIT OR Apache-2.0 |
| `windows_i686_gnu` | `0.53.1` | MIT OR Apache-2.0 |
| `windows_i686_gnullvm` | `0.52.6` | MIT OR Apache-2.0 |
| `windows_i686_gnullvm` | `0.53.1` | MIT OR Apache-2.0 |
| `windows_i686_msvc` | `0.48.5` | MIT OR Apache-2.0 |
| `windows_i686_msvc` | `0.52.6` | MIT OR Apache-2.0 |
| `windows_i686_msvc` | `0.53.1` | MIT OR Apache-2.0 |
| `windows_x86_64_gnu` | `0.48.5` | MIT OR Apache-2.0 |
| `windows_x86_64_gnu` | `0.52.6` | MIT OR Apache-2.0 |
| `windows_x86_64_gnu` | `0.53.1` | MIT OR Apache-2.0 |
| `windows_x86_64_gnullvm` | `0.48.5` | MIT OR Apache-2.0 |
| `windows_x86_64_gnullvm` | `0.52.6` | MIT OR Apache-2.0 |
| `windows_x86_64_gnullvm` | `0.53.1` | MIT OR Apache-2.0 |
| `windows_x86_64_msvc` | `0.48.5` | MIT OR Apache-2.0 |
| `windows_x86_64_msvc` | `0.52.6` | MIT OR Apache-2.0 |
| `windows_x86_64_msvc` | `0.53.1` | MIT OR Apache-2.0 |
| `winnow` | `0.7.15` | MIT |
| `winnow` | `1.0.4` | MIT |
| `winreg` | `0.10.1` | MIT |
| `wit-bindgen` | `0.57.1` | Apache-2.0 WITH LLVM-exception OR Apache-2.0 OR MIT |
| `writeable` | `0.6.4` | Unicode-3.0 |
| `yasna` | `0.5.2` | MIT OR Apache-2.0 |
| `yoke` | `0.8.3` | Unicode-3.0 |
| `yoke-derive` | `0.8.4` | Unicode-3.0 |
| `zerocopy` | `0.8.39` | BSD-2-Clause OR Apache-2.0 OR MIT |
| `zerocopy-derive` | `0.8.39` | BSD-2-Clause OR Apache-2.0 OR MIT |
| `zerofrom` | `0.1.8` | Unicode-3.0 |
| `zerofrom-derive` | `0.1.8` | Unicode-3.0 |
| `zeroize` | `1.9.1` | Apache-2.0 OR MIT |
| `zerotrie` | `0.2.5` | Unicode-3.0 |
| `zerovec` | `0.11.8` | Unicode-3.0 |
| `zerovec-derive` | `0.11.6` | Unicode-3.0 |
| `zmij` | `1.0.20` | MIT |
| `zune-core` | `0.5.1` | MIT OR Apache-2.0 OR Zlib |
| `zune-jpeg` | `0.5.15` | MIT OR Apache-2.0 OR Zlib |

### 3. Pub 依赖（共 131 项，来源 `app/pubspec.lock`）

| 套件名称 | 版本 | 许可协议 | 依赖类型 |
| --- | --- | --- | --- |
| `android_file_picker` | `2.1.5` | MIT | transitive |
| `archive` | `4.7.0` | MIT | transitive |
| `args` | `2.7.0` | BSD-3-Clause | transitive |
| `async` | `2.13.1` | BSD-3-Clause | transitive |
| `boolean_selector` | `2.1.2` | BSD-3-Clause | transitive |
| `characters` | `1.4.1` | BSD-3-Clause | transitive |
| `cli_util` | `0.6.0` | BSD-3-Clause | transitive |
| `clock` | `1.1.3` | Apache-2.0 | hosted |
| `code_assets` | `1.2.1` | BSD-3-Clause | transitive |
| `collection` | `1.19.1` | BSD-3-Clause | transitive |
| `convert` | `3.1.2` | BSD-3-Clause | transitive |
| `cross_file` | `0.3.5+5` | BSD-3-Clause | transitive |
| `crypto` | `3.0.8` | BSD-3-Clause | hosted |
| `cupertino_icons` | `2.0.0` | MIT | hosted |
| `cupertino_ui` | `1.1.7` | BSD-3-Clause | hosted |
| `dbus` | `0.8.0` | MPL-2.0 | transitive |
| `elk` | `0.2.1` | MIT | transitive |
| `equatable` | `2.1.0` | MIT | transitive |
| `fake_async` | `1.3.3` | Apache-2.0 | transitive |
| `ffi` | `2.2.0` | BSD-3-Clause | transitive |
| `ffi_leak_tracker` | `0.1.2` | BSD-3-Clause | transitive |
| `file` | `7.0.1` | BSD-3-Clause | transitive |
| `file_picker` | `13.3.3` | MIT | hosted |
| `file_picker_darwin` | `2.5.1` | MIT | transitive |
| `file_picker_linux` | `2.0.4` | MIT | transitive |
| `file_picker_platform_interface` | `4.2.0` | MIT | transitive |
| `file_picker_web` | `4.2.1` | MIT | transitive |
| `fixnum` | `1.1.1` | BSD-3-Clause | transitive |
| `flutter` | `0.0.0` | BSD-3-Clause (Flutter/Dart SDK) | sdk |
| `flutter_driver` | `0.0.0` | BSD-3-Clause (Flutter/Dart SDK) | sdk |
| `flutter_lints` | `6.0.0` | BSD-3-Clause | hosted |
| `flutter_localizations` | `0.0.0` | BSD-3-Clause (Flutter/Dart SDK) | sdk |
| `flutter_math_fork` | `0.7.4` | Apache-2.0 | hosted |
| `flutter_secure_storage` | `11.2.0` | BSD-3-Clause | hosted |
| `flutter_secure_storage_darwin` | `0.4.3` | BSD-3-Clause | transitive |
| `flutter_secure_storage_linux` | `3.0.3` | BSD-3-Clause | transitive |
| `flutter_secure_storage_platform_interface` | `2.1.1` | BSD-3-Clause | transitive |
| `flutter_secure_storage_web` | `2.1.1` | BSD-3-Clause | transitive |
| `flutter_secure_storage_windows` | `4.2.2` | BSD-3-Clause | transitive |
| `flutter_svg` | `2.3.2` | MIT | hosted |
| `flutter_test` | `0.0.0` | BSD-3-Clause (Flutter/Dart SDK) | sdk |
| `flutter_timezone` | `5.1.1` | Apache-2.0 | hosted |
| `flutter_web_plugins` | `0.0.0` | BSD-3-Clause (Flutter/Dart SDK) | transitive |
| `fuchsia_remote_debug_protocol` | `0.0.0` | BSD-3-Clause (Flutter/Dart SDK) | transitive |
| `hooks` | `2.0.2` | BSD-3-Clause | transitive |
| `http` | `1.6.0` | BSD-3-Clause | hosted |
| `http_parser` | `4.1.2` | BSD-3-Clause | transitive |
| `image` | `4.12.0` | MIT | hosted |
| `integration_test` | `0.0.0` | BSD-3-Clause (Flutter/Dart SDK) | sdk |
| `intl` | `0.20.3` | BSD-3-Clause | transitive |
| `jni` | `1.1.2` | BSD-3-Clause | transitive |
| `jni_flutter` | `1.0.4+1` | BSD-3-Clause | transitive |
| `jni_util` | `1.0.0` | BSD-3-Clause | transitive |
| `katex_dart` | `0.1.1` | MIT | transitive |
| `leak_tracker` | `11.0.2` | BSD-3-Clause | transitive |
| `leak_tracker_flutter_testing` | `3.0.10` | BSD-3-Clause | transitive |
| `leak_tracker_testing` | `3.0.2` | BSD-3-Clause | transitive |
| `lints` | `6.1.0` | BSD-3-Clause | transitive |
| `listen` | `1.0.1` | BSD-3-Clause | transitive |
| `logging` | `1.3.0` | BSD-3-Clause | transitive |
| `markdown` | `7.3.1` | BSD-3-Clause | hosted |
| `matcher` | `0.12.20` | BSD-3-Clause | transitive |
| `material_color_utilities` | `0.13.0` | Apache-2.0 | transitive |
| `material_ui` | `1.11.1` | BSD-3-Clause | hosted |
| `mermaid_core` | `0.3.2` | MIT | hosted |
| `mermaid_flutter` | `0.3.2` | MIT | hosted |
| `meta` | `1.19.0` | BSD-3-Clause | transitive |
| `mime` | `2.1.0` | BSD-3-Clause | transitive |
| `mobile_scanner` | `7.5.0` | BSD-3-Clause | hosted |
| `nested` | `1.0.0` | MIT | transitive |
| `objective_c` | `9.5.0` | BSD-3-Clause | transitive |
| `package_config` | `3.0.0` | BSD-3-Clause | transitive |
| `pasteboard` | `0.6.0` | Apache-2.0 | hosted |
| `path` | `1.9.1` | BSD-3-Clause | transitive |
| `path_parsing` | `1.1.0` | MIT | transitive |
| `path_provider` | `2.1.6` | BSD-3-Clause | hosted |
| `path_provider_android` | `2.3.1` | BSD-3-Clause | transitive |
| `path_provider_foundation` | `2.6.0` | BSD-3-Clause | transitive |
| `path_provider_linux` | `2.2.2` | BSD-3-Clause | transitive |
| `path_provider_platform_interface` | `2.1.3` | BSD-3-Clause | transitive |
| `path_provider_windows` | `2.3.0` | BSD-3-Clause | transitive |
| `petitparser` | `7.0.2` | MIT | transitive |
| `platform` | `3.2.0` | BSD-3-Clause | transitive |
| `plugin_platform_interface` | `2.1.8` | BSD-3-Clause | transitive |
| `posix` | `6.5.4` | MIT | transitive |
| `process` | `5.0.6` | BSD-3-Clause | transitive |
| `provider` | `6.1.5+1` | MIT | transitive |
| `pub_semver` | `2.2.1` | BSD-3-Clause | transitive |
| `qr` | `4.0.1` | BSD-3-Clause | hosted |
| `quiver` | `3.2.2` | Apache-2.0 | transitive |
| `re_highlight` | `0.0.3` | MIT | hosted |
| `record_use` | `0.6.0` | BSD-3-Clause | transitive |
| `share_plus` | `13.3.1` | BSD-3-Clause | hosted |
| `share_plus_platform_interface` | `7.2.0` | BSD-3-Clause | transitive |
| `sky_engine` | `0.0.0` | BSD-3-Clause (Flutter/Dart SDK) | transitive |
| `source_span` | `1.10.2` | BSD-3-Clause | transitive |
| `stack_trace` | `1.12.2` | BSD-3-Clause | transitive |
| `stream_channel` | `2.1.4` | BSD-3-Clause | transitive |
| `string_scanner` | `1.4.1` | BSD-3-Clause | transitive |
| `sync_http` | `0.3.1` | BSD-3-Clause | transitive |
| `term_glyph` | `1.2.2` | BSD-3-Clause | transitive |
| `test_api` | `0.7.14` | BSD-3-Clause | transitive |
| `tuple` | `2.0.2` | BSD-2-Clause | transitive |
| `typed_data` | `1.4.0` | BSD-3-Clause | transitive |
| `url_launcher` | `6.3.3` | BSD-3-Clause | hosted |
| `url_launcher_android` | `6.3.33` | BSD-3-Clause | transitive |
| `url_launcher_ios` | `6.4.2` | BSD-3-Clause | transitive |
| `url_launcher_linux` | `3.2.3` | BSD-3-Clause | transitive |
| `url_launcher_macos` | `3.2.6` | BSD-3-Clause | transitive |
| `url_launcher_platform_interface` | `2.3.2` | BSD-3-Clause | transitive |
| `url_launcher_web` | `2.4.3` | BSD-3-Clause | transitive |
| `url_launcher_windows` | `3.1.6` | BSD-3-Clause | transitive |
| `uuid` | `4.6.0` | MIT | transitive |
| `vector_graphics` | `1.2.6` | BSD-3-Clause | transitive |
| `vector_graphics_codec` | `1.2.0` | BSD-3-Clause | transitive |
| `vector_graphics_compiler` | `1.3.5` | BSD-3-Clause | transitive |
| `vector_math` | `2.4.4` | BSD-3-Clause | transitive |
| `vm_service` | `15.4.0` | BSD-3-Clause | transitive |
| `web` | `1.1.2` | BSD-3-Clause | hosted |
| `webdriver` | `3.2.0` | Apache-2.0 | transitive |
| `webview_flutter` | `4.14.1` | BSD-3-Clause | hosted |
| `webview_flutter_android` | `4.14.1` | BSD-3-Clause | transitive |
| `webview_flutter_platform_interface` | `2.15.1` | BSD-3-Clause | transitive |
| `webview_flutter_wkwebview` | `3.27.2` | BSD-3-Clause | hosted |
| `win32` | `6.4.0` | BSD-3-Clause | transitive |
| `windows_file_picker` | `2.0.2` | MIT | transitive |
| `xdg_directories` | `1.1.0` | BSD-3-Clause | transitive |
| `xml` | `7.0.1` | MIT | transitive |
| `xterm` | `4.0.0` | MIT | hosted |
| `yaml` | `3.1.4` | MIT | transitive |
| `zmodem` | `0.0.6` | MIT | transitive |
