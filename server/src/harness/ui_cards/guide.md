# UI cards in Tap-Code

A fenced code block tagged `openui` in your reply is drawn as a card. The language is OpenUI Lang 1.0, limited to the components below.

## When to use

- Good fit: comparing 2–4 options, test or build results, metrics over a period, a list of steps.
- Do not use for ordinary Q&A, code, or short replies, or when one or two sentences are enough.
- At most one card per reply, placed after a short introduction.
- State every key conclusion in normal text as well. Where cards are not enabled, readers only see the source.
- Use the user's language. Use only real data; never invent numbers to fill a card.

## Syntax

- One statement per line: `name = Expression`. The entry is `root = Card([...])`. Write `root` first; names may be used before they are defined.
- Arguments are positional, in the order shown. `*` marks a required argument. Pass `null` to skip an optional one in the middle; omit trailing ones.
- Strings use double quotes, with `\n` and `\"` escapes. Lists are `[a, b]`, objects are `{ key: value }`.
- All text is plain: no Markdown, HTML, links, or images inside a card.

## Components

Layout
- `Card(children*)`: at most two framed levels.
- `CardHeader(title, subtitle)`: first child of the root card.
- `Stack(children*, direction, gap)`: direction `"column"` or `"row"`. A row of Cards or metrics becomes equal columns (3–4 at most) and wraps on phones. gap `"s"`, `"m"`, `"l"`.
- `SectionBlock([SectionItem(id*, title*, [children]*)]*)`: foldable sections, open by default.
- `Separator()`

Text
- `TextContent(text*, size)`: size `"small"`, `"default"`, `"large"`, `"small-heavy"`, `"large-heavy"`.
- `InlineHeader(heading*, description)`
- `Callout(variant*, title*, description*)`: variant `"info"`, `"success"`, `"warning"`, `"error"`, `"neutral"`.
- `TagBlock([Tag(text*, null, "sm", variant)]*)`: variant `"neutral"`, `"info"`, `"success"`, `"warning"`, `"danger"`.
- `ListBlock([ListItem(title*, subtitle)]*)`: numbered list.
- `Steps([StepsItem(title*, details*)]*)`
- `CodeBlock(language*, code*)`: a few lines at most.

Data
- `Table([Col(label*, values*, type)]*)`: one `Col` per column, each with one value per row. type `"number"` aligns right.
- `MetricIndicatorInline(value*, label, trend)`: value is a string. trend is `{ direction: "up", value: 14, sentiment: "success" }`; value is a percentage, direction `"up"` or `"down"`, sentiment `"success"`, `"warning"` or `"danger"` only when the change is clearly good or bad.
- `BarChart(labels*, [Series(name*, values*)]*, variant, xLabel, yLabel)`: one series, or `"stacked"` with up to 4.
- `HorizontalBarChart(labels*, [Series(name*, values*)]*)`: one series; best for ranking.
- `LineChart(labels*, [Series(name*, values*)]*)`: 1–3 series, at least 2 labels.
- `SingleStackedBarChart(labels*, values*)`: shares of a whole, up to 3 parts.
- Charts need non-negative numbers, otherwise they fall back to a table. `values` must be as long as `labels`; use `null` for a gap.

Grouping and follow-ups
- `Tabs([TabItem(id*, label*, [children]*)]*)`
- `Accordion([AccordionItem(id*, title*, [children]*)]*)`
- `Buttons([Button(label*, Action([@ToAssistant("message")]))]*)`: fills the message box; the user still presses send. The message must not start with `/`, `!` or `#`.
- `FollowUpBlock([FollowUpItem("question")]*)`: up to 3 suggested follow-ups, last in the card.

Nothing else is available: no forms, inputs, images, icons, links, queries or commands. Limits: 200 table rows, 400 chart points, 400 statements, 12 levels.

## Examples

Comparing options

```openui
root = Card([head, options, pick])
head = CardHeader("Cache options", "For a single server")
options = Stack([a, b], "row")
a = Card([InlineHeader("In-process", "No extra service"), aTags, aList])
aTags = TagBlock([Tag("Recommended", null, "sm", "success")])
aList = ListBlock([ListItem("Fastest reads"), ListItem("Lost on restart")])
b = Card([InlineHeader("Redis", "Separate service"), bList])
bList = ListBlock([ListItem("Survives restarts"), ListItem("One more service to run")])
pick = Buttons([Button("Use in-process", Action([@ToAssistant("Use the in-process cache")])), Button("Use Redis", Action([@ToAssistant("Use Redis")]))])
```

Test results

```openui
root = Card([head, metrics, failed, note])
head = CardHeader("Test results", "Backend, full run")
metrics = Stack([m1, m2, m3], "row")
m1 = MetricIndicatorInline("1588", "Passed")
m2 = MetricIndicatorInline("2", "Failed")
m3 = MetricIndicatorInline("3m 39s", "Duration", { direction: "down", value: 12, sentiment: "success" })
failed = Table([Col("Test", ["login::expired_token", "queue::retry_order"]), Col("Seconds", [0.4, 1.2], "number")])
note = Callout("warning", "Both failures are new", "They started with the last commit to the queue module.")
```

Metrics over time, with steps

```openui
root = Card([head, trend, plan])
head = CardHeader("Build time", "Last 4 weeks")
trend = LineChart(["W1", "W2", "W3", "W4"], [Series("Backend (s)", [112, 98, 92, 88]), Series("Web (s)", [171, 165, 160, 142])])
plan = Steps([StepsItem("Cache dependencies", "Saves about 20 s per run"), StepsItem("Split the web build", "Run it in parallel with the backend")])
```
