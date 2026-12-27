// 共享資料夾的 App 內使用說明，純資料（對齊 docs/shared-folders.md；倉庫是私有的，不放倉庫連結）。

/// 「设置 → 执行内核 → 共享文件夹」頁首的簡介。
const poolPageIntro = '项目保存在本机，由远程机器执行任务，改动再写回本机。';

/// 「使用说明」入口按鈕與設定子頁的標題。
const poolGuideActionLabel = '使用说明';

/// 從設定之外（新會話的「执行位置」選單）打開說明面板時的標題。
const poolGuideSheetTitle = '共享文件夹使用说明';

/// 新會話的「执行位置」選單在尚未授權任何遠端時的提示。
const poolExecutionHint = '任务在远程的副本中执行，完成后写回本机。';

/// 總覽圖讀屏說明（含 1–4 動作先後順序）。
const poolOverviewDiagramSemantics =
    '工作原理总览图：本机保存项目文件夹作为唯一来源，远程保存独立副本。顺序为：1 同步文件到远程，2 由 AI 在远程执行任务并改文件，3 推送并写回本机，4 在本机检查后自行提交。';

/// 日常 4 步流程圖讀屏說明。
const poolDailyFlowDiagramSemantics = '日常四步流程图：第一步在本机选分支，第二步在远程发任务，第三步从远程推送并写回本机，第四步在本机检查后自行提交。';

/// 分支對照圖讀屏說明。
const poolBranchesDiagramSemantics = '分支对照图：本机与远程在同一个分支时改动可直接写回本机；分支不同时无法写回，可在同步状态中为本机点击「切换本机分支」，或为远程点击「切换到 <分支名>」。';

/// 首次設定 3 步對應的小圖種類（說明頁與「共享文件夹」空白頁共用）。
enum PoolQuickStepKind { executionLocation, authorizeFiles, pushWriteback }

/// 「共享文件夹」空白頁與「使用说明」首次設定共用的三個步驟。
class PoolQuickStep {
  const PoolQuickStep({
    required this.number,
    required this.kind,
    required this.title,
    required this.detail,
    required this.diagramSemantics,
  });

  final int number;
  final PoolQuickStepKind kind;
  final String title;
  final String detail;
  final String diagramSemantics;
}

const poolQuickSteps = <PoolQuickStep>[
  PoolQuickStep(
    number: 1,
    kind: PoolQuickStepKind.executionLocation,
    title: '选择「执行位置」',
    detail: '在新会话页点击「执行位置：本机」，选择或连接远程机器。',
    diagramSemantics: '示意图：在新会话页点击「执行位置：本机」按钮，从菜单中选择远程机器。',
  ),
  PoolQuickStep(
    number: 2,
    kind: PoolQuickStepKind.authorizeFiles,
    title: '核对文件并授权',
    detail: '确认将要同步的文件范围后点击「授权并继续」，每台远程只需授权一次。',
    diagramSemantics: '示意图：核对将要同步的文件与忽略规则后，点击「授权并继续」按钮。',
  ),
  PoolQuickStep(
    number: 3,
    kind: PoolQuickStepKind.pushWriteback,
    title: '完成后「推送并写回本机」',
    detail: '任务完成后点击「推送并写回本机」，在本机检查改动后自行提交。',
    diagramSemantics: '示意图：任务完成后点击提示条中的「推送并写回本机」按钮，将改动写回本机。',
  ),
];

/// 日常 4 步流程中的單個步驟（選分支 → 發任務 → 寫回 → 提交）。
class PoolDailyStep {
  const PoolDailyStep({required this.number, required this.title, required this.machine, required this.detail});

  final int number;
  final String title;
  final String machine;
  final String detail;
}

const poolDailySteps = <PoolDailyStep>[
  PoolDailyStep(number: 1, title: '选分支', machine: '本机', detail: '切换到要开发的分支'),
  PoolDailyStep(number: 2, title: '发任务', machine: '远程', detail: '选远程位置并发送'),
  PoolDailyStep(number: 3, title: '写回', machine: '远程 → 本机', detail: '点击推送并写回本机'),
  PoolDailyStep(number: 4, title: '提交', machine: '本机', detail: '检查改动后自行提交'),
];

/// 「常见提示」中對應側欄真實記號的一條。
enum PoolSidebarTipTone { brand, warning }

class PoolSidebarTip {
  const PoolSidebarTip({required this.badge, required this.tone, required this.detail});

  final String badge;
  final PoolSidebarTipTone tone;
  final String detail;
}

const poolCommonSidebarTips = <PoolSidebarTip>[
  PoolSidebarTip(badge: '未写回', tone: PoolSidebarTipTone.brand, detail: '远程有未推送的改动，点击「推送并写回本机」。'),
  PoolSidebarTip(badge: '分支不同', tone: PoolSidebarTipTone.brand, detail: '两边不在同一分支，在同步状态中点击「切换本机分支」或「切换到 <分支名>」。'),
  PoolSidebarTip(badge: '已暂停', tone: PoolSidebarTipTone.warning, detail: '本机正在变基或不在任何分支上，切换回分支后自动继续。'),
  PoolSidebarTip(badge: '冲突', tone: PoolSidebarTipTone.warning, detail: '本机文件已被修改，点击「在本机处理冲突」选择保留方式。'),
];

/// 「更多」摺疊區裡的一條提示。
class PoolGuideTip {
  const PoolGuideTip({required this.label, required this.detail});

  final String label;
  final String detail;
}

/// 收在「更多」可展開區裡的少見提示。
const poolMoreGuideTips = <PoolGuideTip>[
  PoolGuideTip(label: '未找到原 Git 仓库', detail: '放回 .git 后自动继续；确定不再使用 Git 时选择「重建共享历史」。'),
  PoolGuideTip(label: '本机目录有新改动', detail: '本机文件比远程新，在同步状态中点击「同步到远程」（不会覆盖远程未提交改动）。'),
  PoolGuideTip(label: '本地与来源各有新的提交', detail: '两边各有新提交，在远程会话中合并（例如执行 git pull --rebase）后再推送。'),
  PoolGuideTip(label: '连接已断开', detail: '暂时无法通信，远程可继续工作，恢复连接后再推送。'),
  PoolGuideTip(label: '共享历史已重建', detail: '来源重新建立同步历史，重新取得副本（原有副本会保留）。'),
];

/// 收在「更多」可展開區裡的同步規則與大小限制。
const poolSyncLimitNotes = <String>[
  '符合 .gitignore 的文件（如 .env、node_modules）、符号链接、子模块与 .git 不同步，远程所需依赖请在远程另行准备。',
  '单个文件不超过 100 MiB，每个共享文件夹不超过 4 GiB；写回冲突的备份文件保留 30 天。',
  '任务执行期间可关闭页面或客户端，远程会继续工作；需要合并不同分支时请在本机进行。',
];
