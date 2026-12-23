# 需求：Notion 风格

第 2 輪之後還做不到的：

- **手機上問候語的字級**：`max-width: 767px` 時核心寫死 `calc(21 * var(--u))`，`--greeting-size` 沒有效果（第 1 版手機上也是 30px）。建議手機照比例跟著變，例如 `calc(var(--greeting-size) * 21 / 24 * var(--scale))`。
- **幾處特別的焦點框**不跟 `--focus-ring`，寫死 `color-mix(in oklch, var(--brand) 55%, transparent)`（`.font-option` 是 `var(--brand)`）：`.tab-main`、`.segment`、`.font-option`、`.theme-option`、`.settings-seg label`、`.turn-row`、`.history-agents button`。建議顏色與粗細都改用 `--focus-ring`、`--focus-ring-width`，offset 照各自的需要。
- **行內程式碼的內距與字級**（差很小，可以不做）：第 1 版 `0.2em 0.4em`、85%，核心 `0.1em 0.35em`、0.88em。建議加 `--inline-code-padding`（一或兩個 length）與 `--inline-code-size`（em）。
