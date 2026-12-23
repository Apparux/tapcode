# Flutter 设计来源

客户端的设计资源在此维护，不依赖已退役的 React 网页。

- `tokens.css`：浅色、深色与代码高亮的设计变量。保留原有默认值，不包含页面、控件或管理界面。修改后在仓库根目录执行 `node app/tool/spec/tokens.mjs`，再格式化生成的 Dart 文件；脚本只在空白 Chromium 页面计算颜色与尺寸，无需构建网页。
- `icons.json`：Lucide 0.468.0 的 SVG 节点、来源与授权标识，完整授权见 `LUCIDE-LICENSE.txt`。现有 201 个图标的名称与路径保持不变。新增时填写图标名称及 SVG 节点，再执行 `node app/tool/icons.mjs` 并格式化生成的 Dart 文件。
- 字体来源、版本、SHA-256 与子集规则由 `../fonts/build.py` 的 `FAMILIES` 维护，不从其他客户端读取。

设计变量与图标生成文件分别为 `app/lib/theme/tokens.dart`、`app/lib/ui/icons.dart`。主题、颜色、终端重排与字体测试继续使用现有 Flutter 测试及独立参考实现。
