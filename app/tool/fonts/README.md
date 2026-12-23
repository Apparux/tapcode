# 字体生成与清晰度验证

## Flutter 网页版固定字体

网页版固定使用 Inter、Noto Sans SC 与 Inconsolata，不读取旧的字体选择或主题字体。原生 iOS、macOS 继续支持更换字体。

`build-web.sh` 在 `build/web-project` 生成独立的字体清单，与原项目共用源码及同一份锁定文件，不修改原生的 `pubspec.yaml`。网页版预载九个带内容哈希的 WOFF2 文件（Inter 400–700、Noto Sans SC 400–700、Inconsolata），后端对其返回一年 `immutable` 缓存；其他可选字体不纳入网页产物，KaTeX 的 20 个公式字体抽离至 `assets/math_fonts.json` 在首次渲染数学公式时按需加载。

西文字体由原生同源静态文件无损压缩；中文字体仍从同一批带完整 CFF1 逐字形 `hstem`/`vstem`/`hintmask` 提示的静态文件切出网页精简子集（正文 400 涵盖全部界面字符与高频常用汉字，500/600/700 覆盖全部界面字符与标点，四份合计约 1.25 MB），完整保留原始笔画提示与度量，子集之外的罕见字或繁体字由网页引擎按字符分片向后端 `/fonts/` 按需下载并永久缓存。此前曾尝试以 Noto 2.004 的 CFF2 可变单档减少下载量，实测发现该上游 CFF2 文件缺少逐字形提示指令且默认 `StdHW`/`StdVW` 偏细，在 Skwasm／CanvasKit 下无论 1x 或 2x 屏幕均会导致中文小字明显发虚，因此不采用 CFF2。来源、SHA-256、大小记录在 `assets/fonts/web/fonts.json`，OFL 授权随网页产物提供。原生版仍使用原有 CFF／TrueType 文件。

重新生成须在开发服务器执行，先安装 FontTools 与 Brotli：

```sh
python3 app/tool/fonts/web_fonts.py
python3 -m unittest discover -s app/tool/fonts -p test_web.py -v
```

字重与低像素密度效果仍须在真实 Skwasm、CanvasKit 中验证。`tool/preview/web_font_weights.dart` 提供四个字重、两种字号的直接 Noto 与 Inter 后备对照，并输出中文区域坐标，供 DPR 1、2 截图比较。

部分系统控件不继承界面字体，例如 Cupertino 的选择文字工具栏。网页清单将引擎默认的 `Roboto` 名称也指向 `NotoSansSC-400.woff2`，避免“复制”“全选”显示方框；正文仍按明确指定的 Inter、思源黑体与 Inconsolata 显示。该别名不增加新的字体文件，原生清单不变。

原生 iOS、macOS 的“系统”字体继续由系统提供。Flutter 网页版使用打包的 Inter 与思源黑体，不将浏览器的系统字体名称当作已经加载的字体。

字体文件中的笔画对齐信息与渲染器的抗锯齿方式是两项不同的因素。保留对齐信息可以改善部分小字笔画，但不能让 CanvasKit 自动采用浏览器正文或 Windows ClearType 的渲染方式。

网页构建同时提供 Skwasm 与 CanvasKit，浏览器按能力选择。两者均由 Flutter 绘制文字；改用 WebAssembly 是执行与渲染路径的调整，不代表已经使用浏览器原生正文或消除字体观感差异。

## Flutter 3.50 浏览器文字排版预览

项目使用 Flutter 3.50.3、Dart 3.14.3，版本统一记录在 `app/sdk-version.env`。一般入口继续按浏览器能力使用 Skwasm 或 CanvasKit。

Flutter 的 Native browser text layout 仍是预览功能，默认关闭。当前仅 CanvasKit 支持，需要浏览器提供 Text Clusters API、`Intl.Segmenter`、`Intl.v8BreakIterator` 与 `ImageDecoder`。可在支持这些 API 的浏览器中，为地址增加 `?browserTextLayout=1`；已有查询参数时使用 `&browserTextLayout=1`。不支持时保留原有渲染路径。

Chrome 的官方测试目前需要 `--enable-experimental-web-platform-features`。仅添加页面参数，不会为浏览器开启这些 API。验证时使用独立的浏览器测试实例；Skwasm、Safari 或 Firefox 不应被当成已经启用此预览。

这条路径使用浏览器排版与 Canvas2D 绘制文字，再将像素画回 Flutter 画布，页面并未变成 HTML 正文，选字仍由 Flutter 处理。浏览器负责系统后备字体，原有 `fontFallbackBaseUrl` 不负责这条路径的后备下载；打包字体与主题字体仍需验证。字型载入、行高、换行、选取范围与滚动都可能与原路径不同，不能只凭配置值判定成功。

验收入口为 `app/tool/preview/browser_text_layout.dart`。实际启用应以 `TextMetrics.getTextClusters` 与 `CanvasRenderingContext2D.fillTextCluster` 的调用证据确认，同时检查中文、表情符号、组合字、延迟载入字体与缩放后的拖选。

官方实现与限制见 [配置](https://github.com/flutter/flutter/blob/3.50.3/engine/src/flutter/lib/web_ui/lib/src/engine/configuration.dart)、[CanvasKit](https://github.com/flutter/flutter/blob/3.50.3/engine/src/flutter/lib/web_ui/lib/src/engine/canvaskit/renderer.dart) 与 [Skwasm](https://github.com/flutter/flutter/blob/3.50.3/engine/src/flutter/lib/web_ui/lib/src/engine/skwasm/skwasm_impl/renderer.dart)。

[Flutter #63043](https://github.com/flutter/flutter/issues/63043) 讨论子像素抗锯齿，主要针对 Windows 原生桌面版。截至 2026-11-18，该问题仍未关闭。它有助于解释低像素密度屏幕上的观感差异，但不能直接证明 Flutter 网页版的发虚来自同一个引擎缺陷。CanvasKit 没有通用的 CSS 设置可以将画布文字切换为浏览器原生文字；调整字重或放大画布像素密度也不能等同于补齐子像素抗锯齿。

清晰度验证应分别检查字体是否正确加载、画布像素密度、最终字级与位置，以及渲染器的抗锯齿差异。拖选时选中其他行属于坐标换算错误，应通过选中文字与游标位置验证，不能作为字体清晰度结论。

生成工具需要 Python 3 与 FontTools。在安装有开发依赖的机器上执行：

```sh
python3 app/tool/fonts/build.py
python3 -m unittest discover -s app/tool/fonts -p 'test_*.py' -v
```

来源、版本与 SHA-256 固定在 `build.py`，生成结果逐字重记录在 `app/assets/fonts/fonts.json`。重新生成后应核对字重、字符覆盖、字宽、行高和授权文件。中文 400、500、700 使用 Noto CJK 2.004 的静态 CFF；600 使用同版本可变 TTF 的精确字重，上游没有对应的静态 CFF。Inter 使用官方 4.1 发布包中带小字对齐信息的静态 TTF。子集保留原始提示信息，不自行加粗笔画。

## 浏览器对照

`app/tool/preview/text_clarity.dart` 在同一页面比较调整前后、直接设置字级与整页缩放的效果。每种字体显示 400、500、600、700 四个字重及三种字级。

```sh
cd app
flutter build web --release --no-web-resources-cdn --target tool/preview/text_clarity.dart -o build/text-clarity
```

在输出目录创建 `probe-fonts/`，放入下列文件；`.font` 仅作为比较文件的统一后缀，内容保持原始 TTF 或 OTF：

```text
previous-Inter-400.font
candidate-Inter-400.font
previous-NotoSansSC-400.font
candidate-NotoSansSC-400.font
```

每个字体还需要同名的 500、600、700 文件。调整前的字体从基准提交读取，调整后的字体使用本次生成结果。通过同源 HTTP 服务打开：

```text
/?font=Inter&size=14&dark=0
/?font=NotoSansSC&size=14&dark=1
```

分别检查像素密度 1 和 2、浅色和深色。画布实际宽度除以页面显示宽度应等于浏览器的像素密度。比较时保持字体、最终字级、字重、文字位置与背景一致。不能将字体文件缺失、后备字体或不同字级的画面用于清晰度结论。

## 原生验证

```sh
flutter test integration_test/font_rendering_test.dart -d <iOS 模拟器编号>
flutter test integration_test/font_rendering_test.dart -d macos
```

测试核对原生系统字体选择，绘制系统字体与打包字体的四个字重。`FONT_FILE` 输出测试应用保存的截图位置；`FONT_SHOT` 可供外部 `simctl` 脚本截取包含系统状态栏的 iPhone 画面。Mac 与 iOS 的测试使用独立应用标识，避免与日常使用的应用混淆。
