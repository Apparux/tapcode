# Antigravity 官方交互样本

来自官方 CLI 1.5.17，使用隔离 HOME、项目目录与本机固定假 Gemini API 响应。未使用真实账号或密钥。

- `model.ansi`、`model-filter.ansi`：120×40，打开原生 `/model` 及搜索 Carbon 后的累计输出。
- `80x20-model.ansi`、`80x20-model-filter.ansi`：手机大小的原生列表，包含分页指示。
- `error-401.ansi`：本机服务固定返回 401，CLI 只在终端显示 `agent executor error`，不写 JSONL 错误。

私人路径替换为等长占位，保留 ANSI 定位。测试使用应用自己的 SessionTerminal 还原，不以去除 ANSI 后的累积文字判断屏幕。模型菜单显示家族名称，搜索后按 Enter 确认；思考强度来自实际模型变体，不推测未列出的能力。
