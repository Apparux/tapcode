// 工具在會話欄第二行的動詞（「运行 npm test」「编辑 src/App.tsx」）。對應 web/src/transcript.ts 的 TOOL_LABELS、toolLabel。

const toolLabels = <String, String>{
  'Read': '读取',
  'Edit': '编辑',
  'MultiEdit': '编辑',
  'Write': '写入',
  'NotebookEdit': '编辑笔记本',
  'Bash': '运行',
  // 想好下一步（Codex 思考的標題，會話欄第二行「思考 Running tests」）。
  'Thinking': '思考',
  'BashOutput': '查看输出',
  'KillShell': '停止',
  'TaskStop': '停止',
  'Grep': '搜索',
  'Glob': '查找文件',
  'WebFetch': '抓取网页',
  'WebSearch': '搜索网页',
  'Agent': '子代理',
  'Task': '子代理',
  'Skill': '技能',
  'EnterPlanMode': '进入计划模式',
  'ExitPlanMode': '计划',
  'TodoWrite': '任务清单',
  'AskUserQuestion': '提问',
  'LS': '列出目录',
  'ToolSearch': '查找工具',
  'LSP': '代码索引',
};

String toolLabel(String name) {
  final label = toolLabels[name];
  if (label != null && label.isNotEmpty) return label;
  if (name.startsWith('mcp__')) return 'MCP';
  return name;
}
