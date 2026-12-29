# 互动式卡片（OpenUI Lang 1.0）

「互动式卡片」（插件标识 `ui-cards`）为内置插件，默认启用，可在「设置 → 插件」停用。启用时，客户端将对话回复、文件预览与分享图片中的 ```` ```openui ```` 与 ```` ```openui-lang ```` 围栏代码块渲染为内嵌互动式卡片；停用时按普通代码块原样显示，切换开关立即对新旧对话生效。网页端采用按需分块加载，未启用插件或页面未出现卡片时不下载解析与绘制代码。

解析与求值遵循 [OpenUI Lang 1.0](https://github.com/thesysdev/openui)（MIT）规范，组件名称与位置参数顺序对齐官方 `openuiChatLibrary` 与 `openuiLibrary`。

---

## 一、语法与围栏范围

1. **围栏标记**：仅识别 Markdown 围栏代码块 ```` ```openui ```` 与 ```` ```openui-lang ````。不识别围栏外的裸语句，也不接受 `]]>openui:` 宿主存储标记行（围栏内出现 `]]>openui:` 标记行时退回源码显示并注明原因）。
2. **入口规则**：优先取名为 `root` 的语句；未定义 `root` 时，按规范取第一条调用 `Card` 或 `Stack` 的值语句作为入口。支持先引用后定义（hoisting）、流式逐行闭合渲染与 `$variable` 状态求值。该则回复仍在流式输出时，卡片顶栏显示「生成中…」并对未到达的子槽位画虚线留位；回复已结束但内容未完整输出时不画留位，改在卡片底部以说明灰注明「内容不完整，部分组件未输出」。
3. **表达式与内置函数**：完整支持算术、比较、逻辑、三元运算符 `cond ? a : b`、对象成员访问、数组同名字段或下标提取（`rows.field`、`matrix.0`）、下标访问，以及内置 `@` 函数：`@Count`、`@First`、`@Last`、`@Sum`、`@Avg`、`@Min`、`@Max`、`@Filter`、`@Sort`、`@Round`、`@Abs`、`@Floor`、`@Ceil`、`@Each`。

```openui-lang
root = Card([header, kpis, chart, actions])
header = CardHeader("月度构建耗时", "近 4 周统计")
kpis = Stack([MetricIndicatorInline("1 分 28 秒", "平均耗时", { direction: "down", value: 14 })], "row")
chart = BarChart(["第1周", "第2周", "第3周", "第4周"], [Series("秒", [112, 98, 92, 88])])
actions = FollowUpBlock([FollowUpItem("对比各模块的耗时占比")])
```

---

## 二、支持的组件与位置参数顺序

参数按位置依次传入（带 `*` 为必填，尾部可选参数可省略，中间可选参数传 `null` 跳过）。所有文字字段一律按纯文本渲染，不解析 HTML、外部样式或图片；卡片、标签、按钮、分页条与提示条统一采用主题中性面色（sRGB 混色），品牌色仅用于「已选取／已填入输入框」状态。

### 1. 排版

| 组件 | 位置参数顺序 | 说明 |
| --- | --- | --- |
| `Card` | `(children*, variantOrSources?, direction?, gap?, align?, justify?, wrap?)` | 卡片容器。第 2 参兼容 `openuiLibrary` 的 `variant`（`"card" \| "sunk" \| "clear"`）与 `openuiChatLibrary` 的 `sources` 数组（外部链接不渲染）；最多两层有框，第 3 层起自动退化为无框小节。 |
| `CardHeader` | `(title?, subtitle?)` | 卡片主标题与副标题；位于卡片首位时与右上角 `</> 源码` 按钮同行排布。 |
| `Stack` | `(children*, direction?, gap?, align?, justify?, wrap?)` | 线性或网格排布。`direction` 为 `"row"` 且子项全为 `Card` 或指标组件时，桌面端按等宽等高分栏（最多 3–4 栏），手机窄屏自动转为单列或双列堆叠，不发生水平溢出；其余行内子项自动折行。`gap` 支持 `"none" \| "xs" \| "s" \| "m" \| "l" \| "xl" \| "2xl"`。 |
| `SectionBlock` | `(sections*, isFoldable?)` | 分节容器，`sections` 为 `SectionItem` 数组。`isFoldable` 默认为 `true`（可折叠且默认展开），传 `false` 时平铺显示各节标题与内容。 |
| `SectionItem` | `(value*, trigger*, content*)` | `SectionBlock` 的单节：`value` 为唯一标识，`trigger` 为节标题，`content` 为子组件数组。 |
| `Separator` | `(orientation?, decorative?)` | `1px` 分隔细线，`orientation` 支持 `"horizontal"`（默认）或 `"vertical"`。 |

### 2. 文字与清单

| 组件 | 位置参数顺序 | 说明 |
| --- | --- | --- |
| `TextContent` | `(text*, size?)` | 段落文字。`size` 支持 `"small" \| "default" \| "large" \| "small-heavy" \| "large-heavy"`。 |
| `Text` / `BoldText` | `(variant?, value*, subtext?, subtextVariant?, size?)` | 行内文字或数值（`BoldText` 加粗）。`variant` 为 `"text"`（默认）或 `"number"`（启用等宽数字）；`subtext` 默认以说明灰中性显示（不由正负号推断好坏）；亦兼容单参数简写 `Text("内容")`。`size` 支持 `"xs" \| "sm" \| "md" \| "lg"`。 |
| `InlineHeader` | `(heading*, description?)` | 小节标题与说明灰副文。 |
| `Callout` | `(variant*, title*, description*, visible?)` | 内嵌提示条，固定为左侧 `2px` 细色线与一般文字色标题（不使用系统审批整卡琥珀外框）；默认无底色，仅 `"warning"` 与 `"error"` 带极淡底色。`variant` 支持 `"info" \| "warning" \| "error" \| "success" \| "neutral"`，`info` 使用主题蓝色而非品牌色；`visible` 为 `false` 时隐藏。 |
| `TextCallout` | `(variant*, title*, description?)` | 轻量文字提示条，样式同 `Callout`，`variant` 支持 `"neutral" \| "info" \| "warning" \| "success" \| "danger"`。 |
| `Tag` | `(text*, icon?, size?, variant?)` | 单枚状态标签。第 2 参 `icon` 忽略不画（传 `null` 即可），`size` 支持 `"sm" \| "md" \| "lg"`，`variant` 支持 `"neutral" \| "info" \| "success" \| "warning" \| "danger"`。 |
| `TagBlock` | `(tags*, size?)` | 标签组，`tags` 支持字符串数组或 `Tag` 组件数组。 |
| `CodeBlock` | `(language*, codeString*)` | 卡片内等宽纯文本代码块。 |
| `ListBlock` | `(items*, variant?, size?)` | 编号或圆点清单，`items` 为 `ListItem` 数组；`size` 支持 `"default" \| "small"`。 |
| `ListItem` | `(title*, subtitle?, image?, actionLabel?, action?)` | 清单项。`image` 忽略不加载；仅当 `action` 含有效可执行动作且当前存在会话输入框时在右侧显示次级动作按钮，否则为只读文字。 |
| `Steps` | `(items*)` | 带序号的步骤清单，`items` 为 `StepsItem` 数组。 |
| `StepsItem` | `(title*, details*)` | 单步标题与说明文字。 |

### 3. 数据与图表

| 组件 | 位置参数顺序 | 说明 |
| --- | --- | --- |
| `Table` | `(columns*)` | 按列定义的纯文本表格，`columns` 为 `Col` 数组，复用会话表格自适应列宽与横向滚动规则。 |
| `Col` | `(label*, data?, type?)` | 表格单列：`label` 为表头，`data` 为该列各行的值数组（支持纯量或 `Tag`／`Text` 组件文字提取），`type` 为 `"number"` 时右对齐。 |
| `MetricIndicatorInline` | `(value*, subtext?, trend?)` | 关键指标：统一为第一行「等宽大字 `value` ＋ `trend` 变化标签」、第二行说明灰 `subtext`。`trend` 为 `{ direction: "up" \| "down", value: 数值, sentiment?: "success" \| "danger" \| "warning" }`（升降方向不推断好坏，默认一律中性色，仅显式指定 `sentiment` 时着色）。`MetricIndicator` 作为同参别名一并兼容。 |
| `MetricIndicatorWithStrikethrough` | `(value*, subtext?, previousValue?, trend?)` | 带历史值对比的关键指标：第一行同上，第二行以说明灰合并显示「`subtext` · 此前 `previousValue`」（不使用删除线）。 |
| `BarChart` | `(labels*, series*, variant?, xLabel?, yLabel?, height?, stackGroups?)` | 纵向柱状图，`series` 为 `Series` 数组。单系列，或 `variant` 为 `"stacked"` 且不超过 4 个非负系列时使用内置柱状图；分组多系列（`"grouped"`）或含负值时自动转为数据表格呈现。 |
| `HorizontalBarChart` | `(labels*, series*, variant?, xLabel?, yLabel?)` | 横向条形图。单系列非负数据使用内置横条组件，多系列或含负值时自动转为数据表格呈现。 |
| `LineChart` | `(labels*, series*, variant?, xLabel?, yLabel?, height?)` | 折线趋势图。1–3 个非负系列绘制多线趋势图（仅保留带读数的一行，不重复绘制图例），4 个及以上系列绘制同轴并排小图；少于 2 个刻度或含负值时自动转为数据表格呈现。 |
| `PieChart` | `(labels*, values*, variant?, appearance?)` | 客户端不内置圆饼图，自动转为含「项目、数值、占比」三列的数据表格呈现。 |
| `SingleStackedBarChart` | `(labels*, values*)` | 单条多段占比横条（1–3 段非负数据时绘制分段进度横条与图例，其余情况转为占比表格）。 |
| `Series` | `(category*, values*)` | 2D 图表系列：`category` 为系列名，`values` 为数值（或 `null` 缺值）数组。 |
| `Slice` | `(category*, value*)` | 1D 图表分片数据。 |

### 4. 收合与选择

| 组件 | 位置参数顺序 | 说明 |
| --- | --- | --- |
| `Tabs` | `(items*)` | 分段标签页，`items` 为 `TabItem` 数组；流式更新与滚出画面再返回时保留当前选中项。 |
| `TabItem` | `(value*, trigger*, content*)` | 单个标签页：`value` 为唯一标识，`trigger` 为标签文字，`content` 为子组件数组。 |
| `Accordion` | `(items*)` | 可折叠面板，`items` 为 `AccordionItem` 数组；会话内搜索命中折叠内容时自动展开。 |
| `AccordionItem` | `(value*, trigger*, content*)` | 单个折叠项：`value` 为唯一标识，`trigger` 为标题，`content` 为子组件数组。 |
| `Button` | `(label*, action?, variant?, type?, size?)` | 次级细框按钮（带 `↵` 图标，不绘制实心主按钮）。省略 `action` 时默认等同 `@ToAssistant(label)`。 |
| `Buttons` | `(buttons*, direction?)` | 按钮组，`buttons` 为 `Button` 数组，`direction` 支持 `"row"`（默认）或 `"column"`。 |
| `FollowUpBlock` | `(items*)` | 回复末尾的追问建议按钮组，`items` 为 `FollowUpItem` 数组。 |
| `FollowUpItem` | `(text*)` | 单条追问建议，点击效果等同 `@ToAssistant(text)`。 |

---

## 三、动作、未支持项与安全边界

1. **允许的动作**：
   - `@ToAssistant(message, context?)`：仅把 `message` 纯文本填入当前会话输入框并聚焦，**绝不自动发送**。`message` 非空、不超过 2000 字，且去除前导空白后不得以 `/`、`!`、`#` 开头（违反时该按钮不显示）。刚点击按钮且用户尚未改动该段文字时，再次点击其他按钮会直接替换该段；用户已自行输入或修改过草稿时，一律换行追加在末尾，不覆盖手写内容。
   - `@Set($var, value)` 与 `@Reset($var1, ...)`：仅更新当前卡片内部的 `$variable` 状态并即时重算视图。
   - 多个动作可通过 `Action([@Set(...), @ToAssistant(...)])` 组合执行。
   - 无会话输入框的场景（文件预览、复制为图片、导出、系统等待提问卡内）不显示填入输入框的按钮。
2. **禁止执行的动作与语句**：
   - `@OpenUrl`、`@Run`、`Query`、`Mutation` 与自定义动作：语法上可解析（`Query` 读取其第 3 参默认值，`Mutation` 保持 `idle`），但**一律不执行**，不发起网络或工具请求；仅绑定此类动作的按钮不显示。
3. **未支持的组件**：
   - 表单与输入类（`Form`、`FormControl`、`Label`、`Input`、`TextArea`、`Select`、`DatePicker`、`Slider`、`CheckBoxGroup`、`RadioGroup`、`SwitchGroup`、`Chips`、`OptionCards` 等）、图片与图标类（`Image`、`ImageBlock`、`ImageGallery`、`VisualCardBlock`、`IconButton` 等）、`Modal`、`Carousel`、`EditableTable` 以及其他未知组件：不渲染该组件外层，容器类保留内部可渲染的子组件，并在卡片底部单独一行以淡色小字完整注明「已略过不支持的组件：…」，不中断整张卡片。
4. **资源上限**：
   - 单个围栏源码不超过 `256 KB`；语句数与展开节点数不超过 `400`；组件嵌套不超过 `12` 层；单层子项不超过 `100` 个；`@Each` 展开不超过 `400` 项；表格不超过 `200` 行；图表数据点总数不超过 `400` 个。超出上限或缺少根组件时退回等宽源码显示并注明具体原因。

---

## 四、让 Agent 主动输出卡片

启用插件只决定卡片能否显示。Agent 并不知道 Tap-Code 支持卡片，因此启动会话时另外带入一份说明，使它在合适的回复中主动使用。「设置 → 插件 → 互动式卡片」中每种 Agent 各有一个开关，默认开启；更改只影响之后启动的会话（包括恢复与重新连接）。

1. **使用范围**：方案对比、测试或构建结果、一段时间的指标、步骤清单。一般问答、代码与简短的回复不使用；一则回复最多一张；关键结论仍以文字写出，未启用插件的地方也能读懂。
2. **带入方式**：常驻的只有一段说明（约 120 token），完整语法在需要时才读取（约 2,500 token）。说明随执行内核提供，存放在数据目录的 `agent-guides/ui-cards/`，每次带入前核对内容，不写入用户的 Agent 配置文件夹。

   | Agent | 启动参数 | 最低版本 |
   | --- | --- | --- |
   | Claude Code | `--plugin-dir <说明文件夹>`（技能 `tap-code:ui-cards`） | 2.1.76 |
   | Codex | `-c developer_instructions="…"`（其中写明说明文件的位置） | 0.166.0 |
   | Antigravity | `--add-dir <说明文件夹>`（技能 `ui-cards`） | 1.5.32 |

3. **不带入的情况**（启动参数与关闭时完全相同，会话正常打开）：
   - 开关关闭或插件停用；
   - 团队成员的会话。统筹的会话按开关带入；
   - 未安装、版本不足或无法读取版本；
   - Codex 已在用户配置、所用的配置档、项目配置或启动参数中设置 `developer_instructions`，或连接远程 Codex。Tap-Code 不读出该内容合并，也不显示；
   - 说明无法写入数据目录（在日志中记录一行）；
   - Windows 执行内核（暂不提供）。
4. **已知限制**：
   - Codex 恢复原对话时沿用对话开始时的说明，开关的更改需要新建会话才会生效；
   - Antigravity 将说明所在的文件夹列入对话的工作区，因此能写入该文件夹。文件夹中只有这一份说明，内容被改动时在下一次带入前恢复。

修改支持的组件或参数顺序时，同时更新 `server/src/harness/ui_cards/guide.md`；`app/test/plugins/ui_cards_guide_test.dart` 以正式的解析器核对其中的示例与参数顺序。
