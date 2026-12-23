// 程式碼編輯器（ui/code_editor.dart）的範例檔：放進另開的測試後端的專案（JSON、TOML、Markdown、Shell、專案的
// .claude/settings.local.json 與 CLAUDE.md、三千行的 TypeScript），量網頁端的編輯器（measure.mjs 的 editor 情境、pages.mjs
// 的 manage 加 EDIT=）與驗收用。設定檔的內容跟 test/code_editor_test.dart 的 settingsJson 同一份。
// 用法：node app/tool/preview/editor-samples.mjs <專案資料夾>（例如 $PREVIEW_DIR/p）
import { mkdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

const root = process.argv[2];
if (!root) {
  console.error('用法：node editor-samples.mjs <專案資料夾>');
  process.exit(2);
}
const settings = {
  $schema: 'https://json.schemastore.org/claude-code-settings.json',
  model: 'opus',
  env: { ANTHROPIC_BASE_URL: 'https://example.invalid', DISABLE_AUTOUPDATER: '1' },
  permissions: { allow: ['Bash(npm run test:*)', 'Read(./src/**)'], deny: ['Bash(rm -rf:*)'], defaultMode: 'acceptEdits' },
  hooks: {},
  includeCoAuthoredBy: false,
  cleanupPeriodDays: 30,
  statusLine: null,
};
const json = JSON.stringify(settings, null, 2) + '\n';
const markdown = `# 部署说明

本文件说明 **测试环境** 的部署步骤。

## 准备

1. 安装 \`node\` 与 \`cargo\`
2. 运行 \`npm run build\`

\`\`\`bash
scripts/limit.sh -- npm run build
\`\`\`

- 链接：[文档](https://example.invalid/docs)
`;
const files = {
  'settings.json': json,
  '.claude/settings.local.json': json,
  'CLAUDE.md': markdown,
  'notes.md': markdown,
  'config.toml': `# Codex 的设置
model = "gpt-5.5"
approval_policy = "on-request"
check_for_update_on_startup = false

[sandbox_workspace_write]
network_access = true
writable_roots = ["/tmp", "~/work"]

[mcp_servers.docs]
command = "npx"
args = ["-y", "@example/docs-mcp"]
`,
  'run.sh': `#!/usr/bin/env bash
# 启动开发服务器
set -euo pipefail
PORT=\${PORT:-5173}
if [ -z "$HOME" ]; then
  echo "缺少 HOME" >&2
  exit 1
fi
for dir in src tests; do
  echo "检查 $dir"
done
exec npx vite --port "$PORT"
`,
  'src/big.ts':
    Array.from(
      { length: 3000 },
      (_, i) => `export const item${i} = { id: ${i}, name: "item ${i}", tags: ["a", "b"], ok: ${i % 2 ? 'true' : 'false'} }; // 第 ${i} 项`,
    ).join('\n') + '\n',
};
for (const [name, content] of Object.entries(files)) {
  const path = join(root, name);
  mkdirSync(join(path, '..'), { recursive: true });
  writeFileSync(path, content);
}
console.log(`已放進 ${Object.keys(files).length} 個範例檔：${root}`);
