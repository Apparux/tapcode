#!/usr/bin/env node
// 示範資料「虛構團隊的一天」：給「按时间」織布頁、側欄與對話的截圖，以及公開展示圖用。內容全是虛構的「读书笔记」應用開發。
//
// 一位統籌與六位成員（Claude Code、Codex、Antigravity 都有）近 12 小時的工作：忙碌的早上、午後一段空檔、傍晚再忙起來。
// 現在有三位成員的任務正在進行，其中一位停在提問卡等使用者決定；另有兩個專案共五個不屬於團隊的會話，狀態各不同。
// 資料庫的內容經 flow-seed.mjs 的 `seedDataDir` 寫入，沿用它的安全檢查：只寫暫存目錄，後端使用中時拒絕。
//
// 用法：
//   node scripts/preview/weave-seed.mjs verify --server <執行檔> [--app <網頁目錄>]
//   node scripts/preview/weave-seed.mjs serve --server <執行檔> --app <網頁目錄> [--out <檔案>]
//   （verify 起後端、核對接口的數量後收尾；serve 停留到 Ctrl+C，連線資料寫在 --out 的檔案裡）
//
// 由預覽腳本匯入：`startWeaveBackend({ server, app, bridge })` 回傳 `{ backend, teamId, leaderId, sessions, timezoneId }`，
// `sessions` 是「顯示名稱 → 會話 ID」。時刻都照「現在往前幾分鐘」排，要讓畫面上的現在是晚上八點多，
// 開頁面時用 `inTimezone(browser, timezoneId)` 包住瀏覽器。
import { execFileSync } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { assertSafeTempDataDir, seedDataDir } from './flow-seed.mjs';
import { REPO, startBackend, until } from './kit.mjs';

const MIN = 60_000;
const DAY = 24 * 60 * MIN;
const DEFAULT_SERVER = path.join(REPO, 'server/target/debug/tap-code-server');

// ---- 內容：成員、任務與對話。時刻一律是「現在往前幾分鐘」 ----

const LEADER = 'leader';

/// 欄的順序就是布的左右順序：提問的成員放最右一束，線頭垂在布邊，不壓到別人的織紋。
const MEMBERS = [
  { key: LEADER, name: '统筹', role: 'leader', agent: 'claude' },
  { key: 'backend', name: '后端开发', role: 'member', agent: 'codex' },
  { key: 'web', name: '前端开发', role: 'member', agent: 'claude' },
  { key: 'mobile', name: '移动端开发', role: 'member', agent: 'agy' },
  { key: 'qa', name: '测试工程师', role: 'member', agent: 'claude' },
  { key: 'docs', name: '文档编辑', role: 'member', agent: 'agy' },
  { key: 'design', name: '界面设计', role: 'member', agent: 'claude' },
];

const REQUIREMENTS = [
  { id: 'R11', title: '书架与扫码', quote: '先把书架做成封面视图，再支持扫码添加图书。', from: 719, end: 478 },
  { id: 'R12', title: '批注与同步', quote: '批注放在侧栏，手机和平板之间保持同步。', from: 284, end: 89 },
  { id: 'R13', title: '桌面小组件', quote: '手机桌面加一个小组件，显示正在读的书。', from: 131, end: 39 },
  { id: 'R14', title: '年度报告与夜间模式', quote: '年度报告里加上每个月的阅读时长；晚上阅读使用夜间模式。', from: 283, end: null },
];

const BATCHES = [
  { id: 'B21', requirement: 'R11', title: '书架与扫码', from: 715, integrating: 498, end: 479, commit: '7c1e94b' },
  { id: 'B22', requirement: 'R12', title: '批注与同步', from: 282, integrating: 172, end: 90, commit: 'e05a3d8', rounds: 2 },
  { id: 'B23', requirement: 'R13', title: '桌面小组件', from: 130, integrating: 47, end: 40, commit: '2f8bb61' },
  { id: 'B24', requirement: 'R14', title: '年度报告与夜间模式', from: 244, integrating: null, end: null, commit: null },
];

// 步驟的簡寫：讀檔、改檔（舊、新）、找字、執行命令（說明、輸出）、思考（只有 Claude Code 的紀錄會畫）。
const read = (file) => ({ kind: 'read', file });
const edit = (file, before, after) => ({ kind: 'edit', file, before, after });
const grep = (pattern) => ({ kind: 'grep', pattern });
const bash = (command, description, output = '') => ({ kind: 'bash', command, description, output });
const think = (text) => ({ kind: 'think', text });

/// 每一項任務的每一輪：`from`、`to` 是起訖（`to` 為 null 是還在做），`ask` 是統籌的話，`report` 是回報，`reply` 是對話裡的回覆。
/// 還在做的那一輪沒有回覆，只有一句旁白（`narration`）。
const TASKS = [
  // 早上
  {
    key: 'shelf', member: 'web', title: '书架封面视图', batch: 'B21', branch: 'feature/shelf-grid',
    rounds: [
      {
        from: 712, to: 668,
        ask: '把书架从列表改为封面网格：封面统一比例，书名最多两行，点击进入图书详情。',
        steps: [
          read('web/src/shelf/ShelfPage.tsx'),
          grep('BookRow'),
          think('列表行可以直接换成封面卡片，滚动位置沿用原来的记录。'),
          edit('web/src/shelf/ShelfGrid.tsx', "display: 'block'", "display: 'grid'"),
          edit('web/src/shelf/BookCover.tsx', 'height: auto', 'aspect-ratio: 3 / 4'),
          bash('npm test -- shelf', '运行书架测试', '24 passed'),
        ],
        report: '封面网格已完成，一千本图书滚动流畅，书架测试 24 项全部通过。',
        reply: '书架已改为封面网格。\n\n- 封面统一为 3:4，缺少封面时显示书名\n- 书名最多两行，超出部分省略\n- 一千本图书滚动流畅，书架测试 24 项全部通过',
      },
      {
        from: 655, to: 626,
        ask: '每行多放几本：宽屏 8 本、平板 6 本、手机 3 本，封面间距相应缩小。',
        steps: [
          read('web/src/shelf/ShelfGrid.tsx'),
          edit('web/src/shelf/ShelfGrid.tsx', 'const columns = 5', 'const columns = columnsFor(width)'),
          edit('web/src/shelf/layout.ts', 'gap: 24', 'gap: 16'),
          bash('npm test -- shelf', '运行书架测试', '27 passed'),
        ],
        report: '每行数量已按屏幕宽度调整，旋转屏幕后阅读位置保持不变。',
        reply: '每行数量已按屏幕宽度调整：宽屏 **8** 本、平板 **6** 本、手机 **3** 本。\n\n封面间距由 24 改为 16，旋转屏幕后阅读位置保持不变。',
      },
    ],
  },
  {
    key: 'search', member: 'backend', title: '全文搜索索引', batch: 'B21', branch: 'feature/full-text-search',
    progress: [{ at: 618, text: '已建立 12 万条书摘的索引，正在压缩索引体积。' }],
    rounds: [
      {
        from: 706, to: 526,
        ask: '为图书、书摘与批注建立全文搜索索引，支持中文分词，12 万条书摘的查询在 50 毫秒内返回。',
        steps: [
          bash('rg "LIKE" server/src', '查找现有的查询方式', 'server/src/search.rs:41'),
          edit('server/src/search/index.rs', 'LIKE ?1', 'MATCH ?1'),
          edit('server/src/search/tokenizer.rs', 'split_whitespace()', 'segment(text)'),
          bash('cargo test search', '运行搜索测试', '31 passed'),
          bash('cargo bench search', '测量查询耗时', 'p95 18 ms'),
        ],
        report: '全文搜索索引已完成：12 万条书摘的查询 95% 在 18 毫秒内返回，索引占用 46 MB。',
        reply: '全文搜索索引已完成。\n\n- 支持中文分词，图书、书摘与批注合并排序\n- 12 万条书摘的查询 95% 在 18 毫秒内返回\n- 索引占用 46 MB，新增书摘后 1 秒内可搜索',
      },
    ],
  },
  {
    key: 'scan', member: 'mobile', title: '扫码添加图书', batch: 'B21', branch: 'feature/scan-isbn',
    rounds: [
      {
        from: 700, to: 615,
        ask: '支持扫描图书条码添加到书架：识别后显示封面与书名，确认后保存。',
        steps: [
          read('mobile/lib/scan/scan_page.dart'),
          edit('mobile/lib/scan/scan_page.dart', 'formats: const []', 'formats: const [BarcodeFormat.ean13]'),
          edit('mobile/lib/scan/confirm_card.dart', 'Text(isbn)', 'Text(book.title)'),
          bash('npm run test:mobile -- scan', '运行扫码测试', '16 passed'),
        ],
        report: '扫码添加图书已完成，识别平均用时 0.4 秒，连续扫描不重复添加。',
        reply: '扫码添加图书已完成。\n\n- 识别条码平均用时 0.4 秒\n- 识别后先显示封面与书名，确认后保存\n- 连续扫描同一本书时提示已在书架中',
      },
    ],
  },
  {
    key: 'empty', member: 'design', title: '空书架插图', batch: 'B21', branch: 'feature/empty-shelf',
    rounds: [
      {
        from: 695, to: 643,
        ask: '为空书架绘制一张插图，浅色与深色外观各一份，并附一句引导文字。',
        steps: [
          read('design/brand.md'),
          edit('design/empty-shelf.svg', '<g/>', '<g id="shelf"/>'),
          edit('web/src/shelf/EmptyShelf.tsx', 'return null', 'return <Illustration name="empty-shelf" />'),
          bash('npm run icons', '导出插图', '2 files'),
        ],
        report: '空书架插图已完成，浅色与深色各一份，引导文字为“添加第一本书”。',
        reply: '空书架插图已完成，浅色与深色外观各一份。\n\n引导文字使用“添加第一本书”，点击后直接打开扫码。',
      },
    ],
  },
  {
    key: 'guide', member: 'docs', title: '编写入门指南', batch: 'B21', branch: 'feature/guide',
    rounds: [
      {
        from: 668, to: 571,
        ask: '编写入门指南：添加图书、记录书摘、查找批注三个部分，每个部分配一张图。',
        steps: [
          read('docs/outline.md'),
          edit('docs/guide/start.md', '# 开始', '# 添加第一本书'),
          edit('docs/guide/excerpt.md', '（待补充）', '选中文字后点击“书摘”。'),
          bash('npm run docs:check', '检查文档链接', '0 broken links'),
        ],
        report: '入门指南已完成三个部分，共 1,800 字，链接检查通过。',
        reply: '入门指南已完成，共三个部分：\n\n1. 添加第一本书\n2. 记录书摘\n3. 查找批注\n\n配图位置已预留，封面视图合入后截取。',
      },
    ],
  },
  {
    key: 'palette', member: 'design', title: '书摘配色方案', batch: 'B21', branch: 'feature/excerpt-colors',
    rounds: [
      {
        from: 633, to: 604,
        ask: '为书摘定四种标记颜色，浅色与深色外观都要清晰可读。',
        steps: [
          read('design/tokens.json'),
          edit('design/tokens.json', '"mark": []', '"mark": ["amber", "sage", "sky", "rose"]'),
          bash('npm run contrast', '检查对比度', '8 passed'),
        ],
        report: '四种标记颜色已确定，浅色与深色外观的对比度全部达标。',
        reply: '四种标记颜色已确定：琥珀、鼠尾草绿、天蓝、玫瑰。浅色与深色外观的对比度全部达标。',
      },
    ],
  },
  {
    key: 'flicker', member: 'web', title: '修正封面闪烁', batch: 'B21', branch: 'feature/shelf-grid',
    rounds: [
      {
        from: 617, to: 611,
        ask: '快速滚动时封面会闪烁，请修正。',
        steps: [
          grep('onLoad'),
          edit('web/src/shelf/BookCover.tsx', 'opacity: 0', 'opacity: cached ? 1 : 0'),
          bash('npm test -- cover', '运行封面测试', '9 passed'),
        ],
        report: '封面闪烁已修正：已缓存的封面直接显示，不再重复淡入。',
        reply: '封面闪烁已修正。已缓存的封面直接显示，不再重复淡入。',
      },
    ],
  },
  {
    key: 'scanflow', member: 'qa', title: '核对扫码流程', batch: 'B21', branch: 'feature/regression',
    rounds: [
      {
        from: 612, to: 578,
        ask: '在三种光线条件下核对扫码添加图书的流程。',
        steps: [
          read('tests/cases/scan.md'),
          bash('npm run test:device -- scan', '在真机上运行扫码用例', '18 passed'),
          edit('tests/cases/scan.md', '- 光线：未测试', '- 光线：明亮、室内、昏暗均通过'),
        ],
        report: '扫码流程核对完成，三种光线条件下 18 项全部通过。',
        reply: '扫码流程核对完成。明亮、室内、昏暗三种光线条件下 18 项全部通过，昏暗时识别用时 0.9 秒。',
      },
    ],
  },
  {
    key: 'photo', member: 'mobile', title: '书摘拍照识别', batch: 'B21', branch: 'feature/photo-excerpt',
    rounds: [
      {
        from: 604, to: 498,
        ask: '拍摄书页后识别文字并保存为书摘，支持调整识别范围。',
        steps: [
          read('mobile/lib/excerpt/capture_page.dart'),
          edit('mobile/lib/excerpt/crop_box.dart', 'final rect = Rect.zero', 'final rect = detectText(image)'),
          edit('mobile/lib/excerpt/capture_page.dart', '保存照片', '保存书摘'),
          bash('npm run test:mobile -- excerpt', '运行书摘测试', '22 passed'),
        ],
        report: '拍照识别已完成，50 张书页样张的识别准确率为 97%。',
        reply: '拍照识别已完成。\n\n- 自动框选文字区域，可拖动调整范围\n- 50 张书页样张的识别准确率为 97%\n- 识别结果可先修改再保存',
      },
    ],
  },
  {
    key: 'card', member: 'web', title: '书摘卡片排版', batch: 'B21', branch: 'feature/excerpt-card',
    rounds: [
      {
        from: 602, to: 533,
        ask: '重新排版书摘卡片：正文、出处与标记颜色分为三个层次，长书摘可展开。',
        steps: [
          read('web/src/excerpt/ExcerptCard.tsx'),
          read('design/tokens.json'),
          edit('web/src/excerpt/ExcerptCard.tsx', '<p>{text}</p>', '<Clamp lines={6}>{text}</Clamp>'),
          edit('web/src/excerpt/Source.tsx', 'font-size: 14px', 'font-size: 12px'),
          bash('npm test -- excerpt', '运行书摘测试', '19 passed'),
        ],
        report: '书摘卡片已重新排版，超过六行的书摘折叠显示，可展开阅读。',
        reply: '书摘卡片已重新排版。\n\n- 正文、出处与标记颜色分为三个层次\n- 超过六行时折叠，点击展开\n- 四种标记颜色显示为卡片左侧的细线',
      },
    ],
  },
  {
    key: 'export', member: 'design', title: '导出图片模板', batch: 'B21', branch: 'feature/export-image',
    cancelled: '导出图片留到下个版本。',
    rounds: [
      {
        from: 598, to: 581,
        ask: '设计三种书摘导出图片的模板：纯文字、带封面、带批注。',
        steps: [
          read('design/tokens.json'),
          edit('design/export/plain.svg', '<g/>', '<g id="plain"/>'),
        ],
        reply: '已停止制作，完成一半的纯文字模板保留在设计文件中，供下个版本使用。',
      },
    ],
  },
  {
    key: 'paging', member: 'backend', title: '书摘接口分页', batch: 'B21', branch: 'feature/excerpt-paging',
    rounds: [
      {
        from: 518, to: 486,
        ask: '书摘接口改为分页返回，每页 50 条，按添加时间倒序。',
        steps: [
          bash('sed -n 1,80p server/src/excerpt.rs', '查看书摘接口'),
          edit('server/src/excerpt.rs', 'fetch_all()', 'fetch_page(cursor, 50)'),
          bash('cargo test excerpt', '运行书摘接口测试', '14 passed'),
        ],
        report: '书摘接口已改为分页返回，首页响应由 320 毫秒降至 24 毫秒。',
        reply: '书摘接口已改为分页返回，每页 50 条，按添加时间倒序。\n\n首页响应由 320 毫秒降至 24 毫秒，旧版本客户端仍可使用。',
      },
    ],
  },
  // 傍晚
  {
    key: 'sync', member: 'backend', title: '批注同步接口', batch: 'B22', branch: 'feature/note-sync',
    rounds: [
      {
        from: 278, to: 236,
        ask: '提供批注同步接口：多台设备按版本号合并，离线期间的修改不丢失。',
        steps: [
          bash('rg "struct Note" server/src', '查找批注的数据结构', 'server/src/note.rs:12'),
          edit('server/src/note/sync.rs', 'overwrite(remote)', 'merge(local, remote)'),
          bash('cargo test note', '运行批注测试', '21 passed'),
        ],
        report: '同步接口第一版已完成，按版本号合并，批注测试 21 项全部通过。',
        reply: '同步接口第一版已完成。\n\n- 每条批注带版本号，按版本合并\n- 离线期间的修改在恢复网络后提交\n- 批注测试 21 项全部通过',
      },
      {
        from: 222, to: 189,
        ask: '补充删除批注的同步，并把一次提交的上限定为 200 条。',
        steps: [
          edit('server/src/note/sync.rs', 'enum Change { Upsert }', 'enum Change { Upsert, Remove }'),
          edit('server/src/note/limits.rs', 'const MAX: usize = 1000', 'const MAX: usize = 200'),
          bash('cargo test note', '运行批注测试', '26 passed'),
        ],
        report: '删除批注的同步与单次 200 条的上限已完成，批注测试 26 项全部通过。',
        reply: '已补充两项：\n\n- 删除批注会同步到其他设备，30 天内可恢复\n- 单次提交上限为 200 条，超出时自动分批\n\n批注测试 26 项全部通过。',
      },
    ],
  },
  {
    key: 'sidebar', member: 'web', title: '批注侧栏', batch: 'B22', branch: 'feature/note-sidebar',
    rounds: [
      {
        from: 272, to: 203,
        ask: '在阅读页右侧增加批注侧栏，按章节分组，点击批注跳到原文位置。',
        steps: [
          read('web/src/reader/ReaderPage.tsx'),
          think('侧栏与正文共用滚动位置，跳转时不能打断阅读进度的记录。'),
          edit('web/src/reader/NoteSidebar.tsx', 'return null', 'return <NoteList groups={groups} />'),
          edit('web/src/reader/ReaderPage.tsx', '<Page />', '<Page aside={<NoteSidebar />} />'),
          bash('npm test -- reader', '运行阅读页测试', '33 passed'),
        ],
        report: '批注侧栏已完成，按章节分组，点击批注跳到原文并短暂高亮。',
        reply: '批注侧栏已完成。\n\n- 按章节分组，显示标记颜色与添加时间\n- 点击批注跳到原文，并高亮两秒\n- 阅读页测试 33 项全部通过',
      },
    ],
  },
  {
    key: 'offline', member: 'mobile', title: '离线批注缓存', batch: 'B22', branch: 'feature/offline-notes',
    progress: [{ at: 209, text: '离线写入已完成，正在处理恢复网络后的提交顺序。' }],
    rounds: [
      {
        from: 264, to: 156,
        ask: '没有网络时批注先保存在本地，恢复网络后按添加顺序提交。',
        steps: [
          read('mobile/lib/note/note_store.dart'),
          edit('mobile/lib/note/note_store.dart', 'await api.save(note)', 'await queue.add(note)'),
          edit('mobile/lib/note/sync_queue.dart', 'items.shuffle()', 'items.sort(byCreatedAt)'),
          bash('npm run test:mobile -- note', '运行批注测试', '28 passed'),
        ],
        report: '离线批注缓存已完成，离线添加 500 条批注后可完整提交。',
        reply: '离线批注缓存已完成。\n\n- 没有网络时批注保存在本地，并显示“待同步”\n- 恢复网络后按添加顺序提交\n- 离线添加 500 条批注后可完整提交',
      },
    ],
  },
  {
    key: 'chart', member: 'design', title: '统计图表样式', batch: 'B24', branch: 'feature/yearly-report',
    rounds: [
      {
        from: 240, to: 172,
        ask: '设计年度报告的图表：每月读完的本数、常读的分类、最长的连续阅读天数。',
        steps: [
          read('design/tokens.json'),
          edit('design/report/months.svg', '<g/>', '<g id="months"/>'),
          edit('design/report/streak.svg', '<g/>', '<g id="streak"/>'),
          bash('npm run contrast', '检查对比度', '12 passed'),
        ],
        report: '年度报告的三种图表已完成，浅色与深色外观各一套。',
        reply: '年度报告的三种图表已完成：\n\n- 每月读完的本数：十二本书脊，高度代表本数\n- 常读的分类：横向色带\n- 连续阅读天数：一条书签绳',
      },
    ],
  },
  {
    key: 'syncnotes', member: 'docs', title: '更新同步说明', batch: 'B22', branch: 'feature/sync-guide',
    rounds: [
      {
        from: 182, to: 136,
        ask: '在使用说明中增加批注同步一节，写明离线时的行为与冲突的处理方式。',
        steps: [
          read('docs/guide/notes.md'),
          edit('docs/guide/notes.md', '## 批注', '## 批注与同步'),
          bash('npm run docs:check', '检查文档链接', '0 broken links'),
        ],
        report: '批注同步一节已完成，包含离线行为与冲突处理方式。',
        reply: '批注同步一节已完成，共 640 字。\n\n已写明：离线时批注保存在本地；两台设备修改同一条批注时，两份内容都保留。',
      },
    ],
  },
  {
    key: 'synctest', member: 'qa', title: '批注同步测试', batch: 'B22', branch: 'feature/regression',
    rounds: [
      {
        from: 186, to: 165,
        ask: '用三台设备核对批注同步：同时添加、同时修改、离线后恢复。',
        steps: [
          read('tests/cases/sync.md'),
          bash('npm run test:device -- sync', '在三台设备上运行同步用例', '22 passed, 2 failed'),
          edit('tests/cases/sync.md', '- 结果：未测试', '- 结果：两项未通过'),
        ],
        report: '同步测试 24 项通过 22 项：窄屏时侧栏遮挡正文，两台设备同时修改时批注重复。',
        reply: '同步测试 24 项，通过 22 项，两项未通过：\n\n1. 窗口较窄时，批注侧栏遮挡正文\n2. 两台设备同时修改同一条批注时，出现重复的批注\n\n复现步骤已写入用例。',
      },
    ],
  },
  {
    key: 'overlap', member: 'web', title: '修正侧栏遮挡', batch: 'B22', branch: 'feature/note-sidebar', rework: 'sidebar',
    rounds: [
      {
        from: 160, to: 133,
        ask: '窗口较窄时批注侧栏遮挡正文，请改为从右侧滑出，关闭后正文恢复原宽度。',
        steps: [
          read('web/src/reader/NoteSidebar.tsx'),
          edit('web/src/reader/NoteSidebar.tsx', "position: 'fixed'", "position: narrow ? 'absolute' : 'static'"),
          bash('npm test -- reader', '运行阅读页测试', '36 passed'),
        ],
        report: '侧栏遮挡已修正：窄屏时从右侧滑出，关闭后正文恢复原宽度。',
        reply: '侧栏遮挡已修正。窗口宽度小于 900 时，侧栏改为从右侧滑出；关闭后正文恢复原宽度。新增 3 项窄屏测试，全部通过。',
      },
    ],
  },
  {
    key: 'conflict', member: 'backend', title: '修正同步冲突', batch: 'B22', branch: 'feature/note-sync', rework: 'sync',
    rounds: [
      {
        from: 141, to: 98,
        ask: '两台设备同时修改同一条批注时会出现重复，请修正合并规则并补充测试。',
        steps: [
          bash('cargo test note::conflict', '复现冲突', '1 failed'),
          edit('server/src/note/sync.rs', 'key: (id, device)', 'key: id'),
          edit('server/src/note/history.rs', 'keep_latest()', 'keep_both()'),
          bash('cargo test note', '运行批注测试', '31 passed'),
        ],
        report: '同步冲突已修正：同一条批注只保留一条，两份修改都记入历史。',
        reply: '同步冲突已修正。\n\n- 原因：合并时把设备编号算入批注的标识\n- 现在同一条批注只保留一条，两份修改都记入历史\n- 新增 5 项冲突测试，批注测试 31 项全部通过',
      },
    ],
  },
  {
    key: 'widget', member: 'mobile', title: '桌面小组件', batch: 'B23', branch: 'feature/home-widget',
    rounds: [
      {
        from: 128, to: 47,
        ask: '增加桌面小组件，显示正在阅读的图书、封面与进度，提供大小两种尺寸。',
        steps: [
          read('mobile/lib/widget/reading_widget.dart'),
          edit('mobile/lib/widget/reading_widget.dart', 'sizes: const [small]', 'sizes: const [small, medium]'),
          edit('mobile/lib/widget/refresh.dart', 'Duration(hours: 6)', 'Duration(minutes: 30)'),
          bash('npm run test:mobile -- widget', '运行小组件测试', '12 passed'),
        ],
        report: '桌面小组件已完成，大小两种尺寸，翻页后一分钟内更新进度。',
        reply: '桌面小组件已完成。\n\n- 小尺寸：封面与进度\n- 大尺寸：另外显示最近一条书摘\n- 翻页后一分钟内更新，点击直接回到上次阅读的位置',
      },
    ],
  },
  {
    key: 'report', member: 'web', title: '年度阅读报告页', batch: 'B24', branch: 'feature/yearly-report',
    rounds: [
      {
        from: 118, to: 82,
        ask: '按设计稿制作年度报告页，先使用示例数据。',
        steps: [
          read('design/report/months.svg'),
          edit('web/src/report/ReportPage.tsx', 'return null', 'return <Report year={year} />'),
          edit('web/src/report/Months.tsx', 'return null', 'return <Spines data={months} />'),
          bash('npm test -- report', '运行报告页测试', '15 passed'),
        ],
        report: '年度报告页的三种图表已完成，目前使用示例数据。',
        reply: '年度报告页已完成，目前使用示例数据。\n\n- 三种图表按设计稿制作，适配手机与电脑\n- 十二个月依次展开，全程不到一秒\n- 可切换年份',
      },
      {
        from: 70, to: null,
        ask: '增加每个月的阅读时长，数据由后端的统计接口提供，接口完成前先按约定的格式制作。',
        narration: '先按约定的格式补上月度时长，接口完成后替换示例数据。',
        steps: [
          read('web/src/report/Months.tsx'),
          think('时长与本数共用同一条月份轴，切换时只改变高度。'),
          edit('web/src/report/Months.tsx', 'data={months}', 'data={mode === "time" ? minutes : months}'),
          edit('web/src/report/Switch.tsx', 'return null', 'return <Segmented options={["本数", "时长"]} />'),
          bash('npm test -- report', '运行报告页测试'),
        ],
      },
    ],
  },
  {
    key: 'widgettest', member: 'qa', title: '小组件刷新测试', batch: 'B23', branch: 'feature/regression',
    rounds: [
      {
        from: 96, to: 61,
        ask: '核对桌面小组件的刷新：翻页、换书、重新启动手机后显示正确。',
        steps: [
          read('tests/cases/widget.md'),
          bash('npm run test:device -- widget', '在真机上运行小组件用例', '16 passed'),
          edit('tests/cases/widget.md', '- 结果：未测试', '- 结果：全部通过'),
        ],
        report: '小组件刷新测试 16 项全部通过，翻页后平均 20 秒更新。',
        reply: '小组件刷新测试 16 项全部通过。\n\n翻页后平均 20 秒更新，换书与重新启动手机后显示正确。',
      },
    ],
  },
  {
    key: 'stats', member: 'backend', title: '阅读时长统计接口', batch: 'B24', branch: 'feature/reading-stats',
    progress: [{ at: 19, text: '按月汇总已完成，正在处理跨时区的日期归属。' }],
    rounds: [
      {
        from: 52, to: null,
        ask: '提供阅读时长统计接口：按月汇总，跨午夜的阅读按当地日期拆分。',
        narration: '按月汇总已完成，接下来处理跨午夜的阅读记录。',
        steps: [
          bash('rg "reading_sessions" server/src', '查找阅读记录', 'server/src/reading.rs:27'),
          edit('server/src/stats/monthly.rs', 'todo!()', 'sum_by_month(rows, zone)'),
          edit('server/src/stats/split.rs', 'vec![row]', 'split_at_midnight(row, zone)'),
          bash('cargo test stats', '运行统计测试'),
        ],
      },
    ],
  },
  {
    key: 'night', member: 'design', title: '夜间阅读配色', batch: 'B24', branch: 'feature/night-reading',
    rounds: [
      {
        from: 38, to: null,
        ask: '为阅读页设计夜间配色：降低亮度，保持长时间阅读的舒适度，封面与标记颜色仍可辨认。',
        narration: '背景与正文的配色已完成，开启方式需要先确定。',
        steps: [
          read('design/tokens.json'),
          think('纯黑背景在暗处反差过大，改用带暖色的深灰。'),
          edit('design/tokens.json', '"night": {}', '"night": { "paper": "#1d1a17", "ink": "#cfc6b8" }'),
          bash('npm run contrast', '检查对比度', '8 passed'),
        ],
      },
    ],
  },
  {
    key: 'changelog', member: 'docs', title: '整理更新记录', batch: 'B24', branch: 'feature/changelog',
    rounds: [
      {
        from: 34, to: 11,
        ask: '整理本周的更新记录：书架、批注同步与桌面小组件，每项一句话。',
        steps: [
          read('docs/changelog.md'),
          edit('docs/changelog.md', '## 未发布', '## 本周更新'),
          bash('npm run docs:check', '检查文档链接', '0 broken links'),
        ],
        report: '本周更新记录已整理，共 9 项，待年度报告完成后补充一项。',
        reply: '本周更新记录已整理，共 9 项：\n\n- 新增：封面书架、扫码添加、批注同步、桌面小组件等 6 项\n- 改进：搜索速度、书摘加载等 3 项\n\n年度报告完成后再补充一项。',
      },
    ],
  },
];

/// 使用者說的六句話與統籌的回覆。
const TALKS = [
  {
    at: 719, text: '今天先把书架做成封面视图，再支持扫码添加图书。',
    reply: '已安排，预计中午前合入：\n\n- **前端开发**：封面视图\n- **移动端开发**：扫码添加图书\n- **后端开发**：全文搜索索引，供书架与书摘共用\n- **界面设计**：空书架插图',
  },
  {
    at: 660, text: '封面视图每行多放几本，图书多的时候更容易找。',
    reply: '已转给前端开发：宽屏每行 8 本，平板 6 本，手机 3 本。',
  },
  {
    at: 583, text: '导出图片先不做，留到下个版本。',
    reply: '导出图片模板已取消，完成的部分保留在设计文件中。其余任务不受影响。',
  },
  {
    at: 284, text: '下午做批注和年度报告，批注要在手机和平板之间同步。',
    reply: '上午的书架与扫码已合入。下午分为两部分：\n\n- **批注与同步**：侧栏、同步接口、离线缓存，今天完成\n- **年度报告**：先定图表样式，再制作页面',
  },
  {
    at: 131, text: '手机桌面加一个小组件，显示正在读的书。',
    reply: '已安排移动端开发制作，提供大小两种尺寸，完成后由测试工程师在真机上核对。',
  },
  {
    at: 40, text: '晚上看书屏幕太亮，加上夜间模式。',
    reply: '夜间模式已安排：界面设计先确定配色，之后由前端开发接入阅读页。桌面小组件已通过测试并合入。',
  },
];

const VERIFIES = [
  { id: 'v-31', name: '网页测试', batch: 'B21', from: 575, to: 570, ok: true },
  { id: 'v-32', name: '全部测试', batch: 'B21', from: 485, to: 481, ok: true },
  { id: 'v-33', name: '全部测试', batch: 'B22', from: 170, to: 163, ok: false, failed: ['窄屏时批注侧栏不遮挡正文', '两台设备同时修改时批注不重复'] },
  { id: 'v-34', name: '网页测试', batch: 'B22', from: 130, to: 124, ok: true },
  { id: 'v-35', name: '全部测试', batch: 'B22', from: 96, to: 92, ok: true },
  { id: 'v-36', name: '全部测试', batch: 'B23', from: 46, to: 42, ok: true },
];

const REVIEWS = [
  { task: 'shelf', at: 624, verdict: 'pass', optional: 1 },
  { task: 'search', at: 523, verdict: 'pass' },
  { task: 'sidebar', at: 162, verdict: 'rework', must: 1 },
  { task: 'sync', at: 161, verdict: 'rework', must: 1 },
  { task: 'overlap', at: 131, verdict: 'pass' },
  { task: 'conflict', at: 97, verdict: 'pass' },
];

/// 停在界面设计手上的提問卡。
export const WEAVE_QUESTION = {
  header: '夜间模式',
  question: '夜间模式要跟随系统切换吗？',
  multiSelect: false,
  options: [
    { label: '跟随系统切换', description: '系统使用深色外观时，阅读页同时切换为夜间配色' },
    { label: '按时间切换', description: '每天 19:00 至次日 6:00 使用夜间配色' },
    { label: '仅手动切换', description: '在阅读页的菜单中开启或关闭' },
  ],
};

/// 不屬於團隊的會話：兩個專案，狀態各不同。`state` 是 busy（工作中）、approval（等你批准）、idle（空閒）、ended（已結束）。
export const WEAVE_EXTRA_PROJECTS = [
  {
    name: '读书笔记官网', dir: 'reading-notes-site',
    sessions: [
      {
        name: '首页改版', agent: 'claude', state: 'busy',
        turns: [
          {
            from: 58, to: 41, ask: '首页改为三段：产品介绍、功能截图、下载入口，去掉旧的轮播图。',
            steps: [
              read('src/pages/index.astro'),
              edit('src/pages/index.astro', '<Carousel />', '<Intro />'),
              edit('src/sections/Download.astro', '<a>下载</a>', '<DownloadLinks />'),
              bash('npm run build', '构建网站', '12 pages'),
            ],
            reply: '首页已改为三段，旧的轮播图已移除。\n\n- 产品介绍：一句话说明与一张书架截图\n- 功能截图：书架、书摘、批注各一张\n- 下载入口：按访问设备显示对应的版本',
          },
          {
            from: 9, to: null, ask: '功能截图换成最新的封面书架，再补上批注侧栏的说明。',
            narration: '先替换书架截图，再补充批注侧栏的说明。',
            steps: [
              read('src/sections/Features.astro'),
              edit('src/sections/Features.astro', 'shelf-list.png', 'shelf-grid.png'),
              bash('npm run build', '构建网站'),
            ],
          },
        ],
      },
      {
        name: '更新隐私说明', agent: 'claude', state: 'idle',
        turns: [
          {
            from: 205, to: 192, ask: '隐私说明中补充批注同步的内容：保存在哪里、保存多久、如何删除。',
            steps: [
              read('src/pages/privacy.md'),
              edit('src/pages/privacy.md', '## 数据保存', '## 数据保存与同步'),
              bash('npm run build', '构建网站', '12 pages'),
            ],
            reply: '隐私说明已补充批注同步的内容。\n\n- 保存位置：你选择的服务器\n- 保存时间：删除后保留 30 天，可恢复\n- 删除方式：在设置中清除全部批注',
          },
        ],
      },
      {
        name: '发布读书周刊', agent: 'codex', state: 'approval',
        // 「等你」讓假的 CLI 停在審批，見 fake-cli.mjs。
        send: '第 12 期周刊已定稿，发布前先试运行，结果等你核对后再继续。',
        turns: [
          {
            from: 96, to: 84, ask: '整理第 12 期读书周刊：本周书单、一段书摘、一位读者的来信。',
            steps: [
              bash('ls content/weekly', '查看往期内容', '11.md'),
              edit('content/weekly/12.md', '（待补充）', '本周书单：三本关于散步的书。'),
              bash('npm run check', '检查链接', '0 broken links'),
            ],
            reply: '第 12 期周刊已整理完成，包含三本关于散步的书、一段书摘与一位读者的来信。链接检查通过，可以发布。',
          },
        ],
      },
    ],
  },
  {
    name: '图书数据整理', dir: 'book-catalog',
    sessions: [
      {
        name: '核对出版社名称', agent: 'agy', state: 'idle',
        turns: [
          {
            from: 152, to: 121, ask: '统一图书数据中的出版社名称，把简称与旧称合并为现用名称。',
            steps: [
              read('data/publishers.csv'),
              edit('scripts/normalize.py', 'return name', 'return ALIASES.get(name, name)'),
              bash('python3 scripts/normalize.py --check', '核对合并结果', '412 → 268'),
            ],
            reply: '出版社名称已统一，412 个名称合并为 268 个。\n\n另有 6 个名称无法确定，已列在 `data/unresolved.csv`，需要人工核对。',
          },
        ],
      },
      {
        name: '导入旧版书单', agent: 'claude', state: 'ended',
        turns: [
          {
            from: 412, to: 377, ask: '把旧版书单导入新的图书表，重复的图书合并阅读记录。',
            steps: [
              read('data/legacy.json'),
              edit('scripts/import.py', 'insert(row)', 'upsert(row, key="isbn")'),
              bash('python3 scripts/import.py --all', '导入旧版书单', '1,306 imported'),
            ],
            reply: '旧版书单已导入：共 1,306 本，其中 74 本与现有图书重复，阅读记录已合并。',
          },
        ],
      },
    ],
  },
];

// ---- 純資料：照 flow-seed.mjs 的資料物件組出團隊的一天 ----

const pendingId = (key) => `pending:weave-${key}`;

function makeJob(spec, { teamId, projectDir, at, leader }) {
  const queuedAt = at(spec.from);
  const batch = BATCHES.find((b) => b.id === spec.batch);
  return {
    id: spec.id, team: teamId, name: spec.name, group: 'default', limit: 1, command: 'npm test', timeoutMinutes: 30,
    commit: `${batch.commit}00000`, tree: `tree-${spec.id}`, definitionHash: 'def-weave', repo: projectDir, branch: 'main',
    snapshot: path.join(projectDir, '.verify'), logPath: path.join(projectDir, `.verify/${spec.id}.log`),
    requesters: [leader], status: spec.ok ? 'passed' : 'failed', queuedAt, startedAt: queuedAt + 2000, finishedAt: at(spec.to),
    exitCode: spec.ok ? 0 : 1, tail: spec.ok ? '' : spec.failed.map((name) => `未通过：${name}`).join('\n'),
    pendingDelivery: [], noticePending: false, noticeStaged: false, failedTests: spec.failed ?? [],
    requestedAt: queuedAt, requests: { [leader]: queuedAt },
  };
}

/// 組出整份資料：`data` 是 `seedDataDir` 要的資料物件，`conversations` 是每個席位的對話（照成員的 key）。
export function buildWeaveDay({ projectDir = '/var/tmp/weave-seed-project', nowMs = Date.now() } = {}) {
  const at = (minutesAgo) => nowMs - minutesAgo * MIN;
  const teamId = 'team-weave-day';
  const leader = pendingId(LEADER);
  const memberOf = (key) => MEMBERS.find((m) => m.key === key);
  const requirementOf = (batch) => BATCHES.find((b) => b.id === batch).requirement;

  // 任務編號照開始的先後，從 T61 起：這個團隊之前已有工作。
  const ordered = [...TASKS].sort((a, b) => b.rounds[0].from - a.rounds[0].from);
  const codes = new Map(ordered.map((task, index) => [task.key, `T${61 + index}`]));

  const tasks = [];
  const attempts = [];
  const watchdogWork = [];
  const events = [];
  const conversations = Object.fromEntries(MEMBERS.map((m) => [m.key, []]));

  for (const spec of ordered) {
    const code = codes.get(spec.key);
    const id = `t-weave-${spec.key}`;
    const session = pendingId(spec.member);
    const memberName = memberOf(spec.member).name;
    const last = spec.rounds.at(-1);
    const open = last.to === null;
    const status = open ? 'running' : spec.cancelled ? 'cancelled' : 'done';
    const queueOf = (index) => `q-weave-${spec.key}-${index + 1}`;
    tasks.push({
      id, code, assigneeSessionId: session, title: spec.title, status, worktreeBranch: spec.branch,
      requirementId: requirementOf(spec.batch), batchId: spec.batch, reworkOf: spec.rework ? codes.get(spec.rework) : null,
      queueId: status === 'cancelled' ? null : queueOf(spec.rounds.length - 1), waitReason: null, prompt: spec.rounds[0].ask,
      createdAt: at(spec.rounds[0].from) - 5000, updatedAt: open ? at(3) : at(last.to), deliveredAt: at(last.from) - 1000,
      finishedAt: open ? null : at(last.to), stage: spec.member === 'qa' ? 'verify' : 'develop',
    });

    spec.rounds.forEach((round, index) => {
      const attemptId = `att-weave-${spec.key}-${index + 1}`;
      const start = at(round.from);
      const end = round.to === null ? null : at(round.to);
      const final = index === spec.rounds.length - 1;
      const written = start - 1000;
      attempts.push({
        id: attemptId, taskId: id, sessionId: session, queueId: queueOf(index),
        parentAttemptId: index ? `att-weave-${spec.key}-${index}` : null, kind: index ? 'followup' : 'assign',
        digest: `sha256:weave-${spec.key}-${index + 1}`, queuedAt: start - 5000, writeStartedAt: written - 200,
        writeFinishedAt: written, writtenAt: written, writeState: 'written', confirmedAt: start, eventAt: start,
        eventKey: `ev-weave-${spec.key}-${index + 1}`, corroborated: 1, body: round.ask,
      });
      watchdogWork.push({
        attemptId, progressAt: end ?? at(2), turnOpen: end === null ? 1 : 0, replyKey: null,
        reportKind: end === null ? null : 'conclusion', conclusionKey: end === null ? null : `conc-weave-${spec.key}-${index + 1}`,
        inheritsInput: 1, concludedAt: end,
      });
      events.push({
        kind: 'dispatch', sessionId: leader, taskId: id, createdAt: start - 5000,
        payload: {
          text: `已将任务 ${code} ${index ? '续派' : '分派'}给「${memberName}」：${spec.title}`,
          assignments: [{ code, title: spec.title, sessionId: session, memberName }],
          taskAction: index ? 'resume' : 'assign', prompt: round.ask,
        },
      });
      if (end !== null && !spec.cancelled) {
        events.push({
          kind: final ? 'task_done' : 'member_update', sessionId: session, taskId: id, createdAt: end,
          payload: {
            text: round.report, summary: round.report, taskCode: code, taskTitle: spec.title, status: final ? 'done' : 'running',
            workKind: 'conclusion', workTaskId: id, attemptId, conclusionKey: `conc-weave-${spec.key}-${index + 1}`,
          },
        });
      }
      conversations[spec.member].push({ ...round, start, end });
    });

    for (const step of spec.progress ?? []) {
      events.push({
        kind: 'task_progress', sessionId: session, taskId: id, createdAt: at(step.at),
        payload: { text: step.text, summary: step.text, taskCode: code, taskTitle: spec.title, status: 'running' },
      });
    }
    if (spec.cancelled) {
      events.push({
        kind: 'task_cancelled', sessionId: session, taskId: id, createdAt: at(last.to),
        payload: { taskCode: code, taskTitle: spec.title, text: `已取消任务 ${code}，不再处理：${spec.cancelled}` },
      });
    }
  }

  for (const talk of TALKS) {
    events.push({
      kind: 'user_msg', sessionId: leader, taskId: null, createdAt: at(talk.at),
      payload: { text: talk.text, targetSessionId: leader, targetName: memberOf(LEADER).name },
    });
    conversations[LEADER].push({ ask: talk.text, reply: talk.reply, steps: [read('docs/plan.md')], start: at(talk.at), end: at(talk.at) + 40_000 });
  }
  for (const turns of Object.values(conversations)) turns.sort((a, b) => a.start - b.start);

  const batches = BATCHES.map((b) => ({
    id: b.id, requirementId: b.requirement, title: b.title, status: b.end === null ? 'running' : 'merged', mergedCommit: b.commit,
    startedAt: at(b.from), updatedAt: b.end === null ? at(3) : at(b.end), endedAt: b.end === null ? null : at(b.end),
    integratingAt: b.integrating === null ? null : at(b.integrating), integrationRound: b.rounds ?? (b.end === null ? 0 : 1),
  }));
  for (const batch of batches.filter((b) => b.status === 'merged')) {
    const step = (from, to, when, text) => events.push({
      kind: 'batch_update', sessionId: leader, taskId: null, createdAt: when,
      payload: {
        batchId: batch.id, requirementId: batch.requirementId, title: batch.title, from, to, integrationRound: batch.integrationRound,
        mergedCommit: to === 'merged' ? batch.mergedCommit : null, text: `批次 ${batch.id}「${batch.title}」：${text}`,
      },
    });
    step('running', 'integrating', batch.integratingAt, '进行中 → 整合中');
    step('integrating', 'merged', batch.endedAt, `整合中 → 已合入（${batch.mergedCommit}）`);
  }

  const requirements = REQUIREMENTS.map((r) => ({
    id: r.id, title: r.title, quote: r.quote, status: r.end === null ? 'open' : 'done', createdAt: at(r.from) + 30_000,
    updatedAt: r.end === null ? at(3) : at(r.end), finishedAt: r.end === null ? null : at(r.end),
  }));
  for (const r of requirements.filter((item) => item.status === 'done')) {
    events.push({
      kind: 'requirement_update', sessionId: leader, taskId: null, createdAt: r.finishedAt,
      payload: { requirementId: r.id, title: r.title, from: 'open', to: 'done', finishedAt: r.finishedAt, text: `需求 ${r.id}「${r.title}」：开放 → 已完成` },
    });
  }

  const verifies = VERIFIES.map((spec) => {
    const data = makeJob(spec, { teamId, projectDir, at, leader });
    events.push({
      kind: 'verify', sessionId: null, taskId: null, createdAt: data.finishedAt,
      payload: {
        jobId: data.id, id: data.id, name: data.name, group: data.group, branch: data.branch, commit: data.commit, contentHash: data.tree,
        status: data.status, requesters: data.requesters, queuedAt: data.queuedAt, requestedAt: data.requestedAt,
        startedAt: data.startedAt, finishedAt: data.finishedAt, exitCode: data.exitCode,
        durationMs: data.finishedAt - data.startedAt, tail: data.tail, failedTests: data.failedTests,
      },
    });
    return { id: data.id, name: data.name, tree: data.tree, resource: 'default', status: data.status, finished: data.finishedAt, data };
  });

  const reviews = REVIEWS.map((review) => ({
    id: `rv-weave-${review.task}`, taskId: `t-weave-${review.task}`, reviewerSessionId: leader, must: review.must ?? 0, should: 0,
    optional: review.optional ?? 0, verdict: review.verdict, reportPath: null, createdAt: at(review.at),
  }));

  events.sort((a, b) => a.createdAt - b.createdAt);
  const data = {
    scenario: 'weave-day',
    project: { id: 'proj-weave-day', name: '读书笔记', path: projectDir },
    team: {
      id: teamId, name: '读书笔记开发组', projectId: 'proj-weave-day', autoWorktree: 0, status: 'active',
      createdAt: nowMs - 3 * DAY, updatedAt: at(3), idleSleepMinutes: 0, notifyLeader: 0, watchdogProfile: 'standard',
    },
    members: MEMBERS.map((m, index) => ({
      sessionId: pendingId(m.key), displayName: m.name, role: m.role, agent: m.agent, sortOrder: index,
    })),
    requirements, batches, tasks, reviews, attempts, watchdogWork, watchdogIncidents: [], verifies, events,
    livePlan: {
      leaderSessionId: leader,
      executingMembers: TASKS.filter((t) => t.rounds.at(-1).to === null).map((t) => pendingId(t.member)),
      questionCard: WEAVE_QUESTION,
    },
  };
  return { data, conversations };
}

// ---- 對話紀錄：照三種 CLI 的原生格式寫，時間都在過去 ----

/// 把一段 `[start, end]` 平均分給各步驟，留一點頭尾。
function spread(start, end, count) {
  const span = Math.max(1000, end - start);
  return Array.from({ length: count }, (_, i) => Math.round(start + (span * (i + 0.6)) / (count + 0.8)));
}

/// 還在做的一輪：最後一步在兩分鐘前開始、還沒有結果。
const turnEnd = (turn, nowMs) => turn.end ?? nowMs - 2 * MIN;

const iso = (ms) => new Date(ms).toISOString();

function claudeConversation({ id, cwd, turns, nowMs }) {
  const lines = [];
  const replies = [];
  let parent = null;
  const entry = (when, fields) => {
    const uuid = randomUUID();
    lines.push(JSON.stringify({ parentUuid: parent, isSidechain: false, cwd, sessionId: id, uuid, timestamp: iso(when), ...fields }));
    parent = uuid;
    return uuid;
  };
  const usage = { input_tokens: 1200, output_tokens: 300, cache_read_input_tokens: 24000 };
  const assistant = (when, content, stop_reason, msgId = `msg_${randomUUID().slice(0, 12)}`) =>
    entry(when, { type: 'assistant', message: { role: 'assistant', model: 'claude-opus-5-5', id: msgId, stop_reason, content: [content], usage } });
  const say = (when, text, stop) => replies.push({ key: assistant(when, { type: 'text', text }, stop), at: when, text });
  const full = (file) => path.join(cwd, file);
  const call = {
    read: (s) => ['Read', { file_path: full(s.file) }],
    edit: (s) => ['Edit', { file_path: full(s.file), old_string: s.before, new_string: s.after }],
    grep: (s) => ['Grep', { pattern: s.pattern }],
    bash: (s) => ['Bash', { command: s.command, description: s.description }],
  };
  for (const turn of turns) {
    const end = turnEnd(turn, nowMs);
    entry(turn.start, { type: 'user', message: { role: 'user', content: turn.ask } });
    if (turn.narration) say(turn.start + 9000, turn.narration, 'tool_use');
    const times = spread(turn.start + 10_000, end, turn.steps.length);
    turn.steps.forEach((step, index) => {
      if (step.kind === 'think') {
        assistant(times[index], { type: 'thinking', thinking: step.text }, 'tool_use');
        return;
      }
      const [name, input] = call[step.kind](step);
      const useId = `toolu_${randomUUID().slice(0, 12)}`;
      assistant(times[index], { type: 'tool_use', id: useId, name, input }, 'tool_use');
      if (turn.end === null && index === turn.steps.length - 1) return;
      const done = Math.min(times[index] + 6000, times[index + 1] ?? end);
      entry(done, { type: 'user', message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: useId, content: step.output || 'ok' }] } });
    });
    if (turn.end === null) continue;
    say(end - 1000, turn.reply, 'end_turn');
    entry(end, { type: 'system', subtype: 'turn_duration', durationMs: end - turn.start, messageCount: turn.steps.length * 2 + 2 });
  }
  return { text: `${lines.join('\n')}\n`, replies };
}

function codexConversation({ id, cwd, turns, nowMs }) {
  let text = '';
  const replies = [];
  const write = (when, type, payload) => {
    const offset = Buffer.byteLength(text);
    text += `${JSON.stringify({ timestamp: iso(when), type, payload })}\n`;
    return offset;
  };
  // Codex 的回覆沒有識別碼：後端以「時刻:位元組數:這一行的位置」辨認（server/src/teams/replies.rs）。
  const say = (when, message, phase) => {
    const offset = write(when, 'event_msg', { type: 'agent_message', message, phase });
    replies.push({ key: `${when}:${Buffer.byteLength(message.trim())}:${offset}`, at: when, text: message });
  };
  write(turns[0].start - 1000, 'session_meta', { id, cwd, originator: 'codex_cli_rs', cli_version: '0.170.0' });
  turns.forEach((turn, turnIndex) => {
    const end = turnEnd(turn, nowMs);
    const turnId = `turn-${turnIndex + 1}`;
    write(turn.start, 'event_msg', { type: 'task_started', turn_id: turnId });
    write(turn.start, 'event_msg', { type: 'user_message', message: turn.ask });
    write(turn.start, 'response_item', { type: 'message', role: 'user', content: [{ type: 'input_text', text: turn.ask }] });
    if (turn.narration) say(turn.start + 9000, turn.narration, 'commentary');
    const times = spread(turn.start + 10_000, end, turn.steps.length);
    turn.steps.forEach((step, index) => {
      const callId = `call-${turnIndex + 1}-${index + 1}`;
      if (step.kind === 'edit') {
        const changes = { [path.join(cwd, step.file)]: { update: { unified_diff: `@@ -1 +1 @@\n-${step.before}\n+${step.after}\n`, move_path: null } } };
        write(times[index], 'event_msg', { type: 'patch_apply_begin', call_id: callId, auto_approved: true, changes });
        write(times[index] + 1000, 'event_msg', { type: 'patch_apply_end', call_id: callId, stdout: '', stderr: '', success: true });
        return;
      }
      write(times[index], 'response_item', { type: 'function_call', name: 'exec_command', call_id: callId, arguments: JSON.stringify({ cmd: step.command }) });
      if (turn.end === null && index === turn.steps.length - 1) return;
      const done = Math.min(times[index] + 6000, times[index + 1] ?? end);
      write(done, 'response_item', { type: 'function_call_output', call_id: callId, output: `Process exited with code 0\nOutput:\n${step.output}\n` });
    });
    if (turn.end === null) return;
    say(end - 1000, turn.reply, 'final_answer');
    write(end, 'event_msg', { type: 'task_complete', turn_id: turnId, last_agent_message: turn.reply });
  });
  return { text, replies };
}

function agyConversation({ cwd, turns, nowMs }) {
  const lines = [];
  const replies = [];
  const write = (when, fields) => {
    const step = lines.length;
    lines.push(JSON.stringify({ step_index: step, status: 'DONE', created_at: iso(when), ...fields }));
    return `step-${step}`;
  };
  const model = (when, fields) => write(when, { source: 'MODEL', type: 'PLANNER_RESPONSE', model: 'gemini-4-neon-medium', ...fields });
  const full = (file) => path.join(cwd, file);
  const call = {
    read: (s) => ['read_file', { Path: full(s.file) }],
    edit: (s) => ['replace_file_content', { TargetFile: full(s.file), TargetContent: s.before, ReplacementContent: s.after }],
    grep: (s) => ['grep_search', { Query: s.pattern }],
    bash: (s) => ['run_command', { CommandLine: s.command, toolSummary: s.description }],
  };
  for (const turn of turns) {
    const end = turnEnd(turn, nowMs);
    write(turn.start, { source: 'USER_EXPLICIT', type: 'USER_INPUT', content: `<USER_REQUEST>\n${turn.ask}\n</USER_REQUEST>` });
    const steps = turn.steps.filter((step) => step.kind !== 'think');
    const times = spread(turn.start, end, steps.length);
    steps.forEach((step, index) => {
      const [name, input] = call[step.kind](step);
      // 工具參數的每個欄位本身是一段 JSON 字串。
      const args = Object.fromEntries(Object.entries(input).map(([key, value]) => [key, JSON.stringify(value)]));
      model(times[index], { tool_calls: [{ name, args }] });
      const done = Math.min(times[index] + 6000, times[index + 1] ?? end);
      write(done, {
        source: 'MODEL', type: 'GENERIC',
        content: `Created At: ${iso(times[index])}\nCompleted At: ${iso(done)}\n${step.kind === 'bash' ? `Command exited with code 0.\n\nCommand output:\n${step.output}` : 'ok'}`,
      });
    });
    replies.push({ key: model(end - 1000, { content: turn.reply }), at: end - 1000, text: turn.reply });
  }
  return { text: `${lines.join('\n')}\n`, replies };
}

const CONVERSATION = { claude: claudeConversation, codex: codexConversation, agy: agyConversation };

/// 一段對話的檔案：已有的照編號找，沒有時是 CLI 會放的位置。
function conversationFile(dirs, { agent, id, cwd, start }) {
  if (agent === 'claude') return path.join(dirs.claude, 'projects', cwd.replace(/[^A-Za-z0-9]/g, '-'), `${id}.jsonl`);
  if (agent === 'agy') {
    return path.join(dirs.home, '.gemini/antigravity-cli/brain', id, '.system_generated/logs/transcript_full.jsonl');
  }
  const root = path.join(dirs.codex, 'sessions');
  const found = fs.existsSync(root) && fs.readdirSync(root, { recursive: true }).find((name) => name.endsWith(`-${id}.jsonl`));
  if (found) return path.join(root, found);
  const [day, time] = iso(start).slice(0, 19).split('T');
  return path.join(root, ...day.split('-'), `rollout-${day}T${time.replaceAll(':', '-')}-${id}.jsonl`);
}

/// 寫好一段對話，傳回其中每一則回覆的識別碼。檔案的修改時間設為最後一輪的時間，側欄照它顯示「多久以前」。
function writeConversation(dirs, { agent, id, cwd, turns, nowMs }) {
  const { text, replies } = CONVERSATION[agent]({ id, cwd, turns, nowMs });
  const file = conversationFile(dirs, { agent, id, cwd, start: turns[0].start });
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, text);
  const touched = new Date(turnEnd(turns.at(-1), nowMs));
  fs.utimesSync(file, touched, touched);
  return replies;
}

// ---- 啟動：預熱取得真會話 → 離線寫入 → 最終後端 ----

function gitProject(dir, title) {
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(path.join(dir, 'README.md'), `# ${title}\n`);
  const env = Object.fromEntries(Object.entries(process.env).filter(([key]) => !key.startsWith('GIT_')));
  const git = (...args) =>
    execFileSync('git', ['-C', dir, '-c', 'user.name=preview', '-c', 'user.email=preview@example.com', ...args], { stdio: 'ignore', env });
  git('init', '-q', '-b', 'main');
  git('add', '.');
  git('commit', '-q', '-m', 'init');
}

const stateOf = async (backend, id) => (await backend.live(id))?.cli?.state;
const send = (backend, id, text) => backend.api('POST', `/sessions/${encodeURIComponent(id)}/queue`, { text });

/// 以各 CLI 的恢復參數開一個接著原對話的會話，等它到指定的狀態。
async function resume(backend, { projectId, agent, conversationId, name, state = 'idle', replaces }) {
  const args = { claude: ['--resume', conversationId], codex: ['resume', conversationId], agy: ['--conversation', conversationId] }[agent];
  const { id } = await backend.api('POST', '/sessions', { projectId, agent, args, replaces });
  await until(`${name}就緒`, async () => (await stateOf(backend, id)) === state, 60_000);
  return id;
}

/// 預熱：叫醒全部席位、各送一則沒有回覆的初始訊息，取得真會話 ID 與 CLI 自己的對話 ID，之後離線寫入的資料才對得上。
async function warmUp(backend, teamId, members) {
  const bindings = {};
  await Promise.all(
    members.map(async (member) => {
      const seat = `/teams/${teamId}/members/${encodeURIComponent(member.sessionId)}`;
      const { sessionId } = await backend.api('POST', `${seat}/wake?force=true`, {});
      const idle = () => until(`${member.displayName}空閒`, async () => (await stateOf(backend, sessionId)) === 'idle', 60_000);
      await idle();
      await send(backend, sessionId, 'FAKE_INIT_SESSION');
      const conversationId = await until(`${member.displayName}的對話紀錄`, async () => {
        const page = await backend.api('GET', `/sessions/${encodeURIComponent(sessionId)}/transcript`).catch(() => null);
        return page?.available && page.events?.length ? page.agentSessionId : null;
      }, 45_000);
      await idle();
      bindings[member.sessionId] = { sessionId, conversationId };
    }),
  );
  return bindings;
}

/// Claude Code 的忙閒寫在程序登記裡：改成工作中，不必送一句「一直工作」進對話。
async function markClaudeBusy(backend, conversationId, sessionId, name) {
  const dir = path.join(backend.dirs.claude, 'sessions');
  for (const entry of fs.readdirSync(dir)) {
    const file = path.join(dir, entry);
    const row = JSON.parse(fs.readFileSync(file, 'utf8'));
    if (row.sessionId !== conversationId) continue;
    try {
      process.kill(row.pid, 0);
    } catch {
      continue;
    }
    fs.writeFileSync(file, JSON.stringify({ ...row, status: 'busy', statusUpdatedAt: Date.now() }));
  }
  await until(`${name}工作中`, async () => (await stateOf(backend, sessionId)) === 'busy', 30_000);
}

/// 讓界面设计停在提問卡。假的 CLI 靠一則帶 JSON 的訊息觸發，提問送出後把那一則從對話紀錄拿掉，畫面上只留下提問。
async function openQuestion(backend, conversationId, sessionId, cwd) {
  await send(backend, sessionId, `FAKE_ASK_QUESTION:${JSON.stringify({ questions: [WEAVE_QUESTION] })}`);
  await until('提問卡', async () => (await backend.live(sessionId))?.approval?.tool === 'AskUserQuestion', 30_000);
  const file = conversationFile(backend.dirs, { agent: 'claude', id: conversationId, cwd });
  const kept = fs.readFileSync(file, 'utf8').split('\n').filter((line) => line && !line.includes('FAKE_ASK_QUESTION:'));
  // 換成新檔再改名：後端看到檔案換過就從頭重讀，不會停在舊的位置。
  fs.writeFileSync(`${file}.tmp`, `${kept.join('\n')}\n`);
  fs.renameSync(`${file}.tmp`, file);
}

async function openExtraSessions(backend, root, nowMs) {
  const sessions = {};
  for (const spec of WEAVE_EXTRA_PROJECTS) {
    const dir = path.join(root, spec.dir);
    gitProject(dir, spec.name);
    const project = await backend.api('POST', '/projects', { name: spec.name, path: dir });
    await Promise.all(
      spec.sessions.map(async (item) => {
        const id = randomUUID();
        const turns = item.turns.map((t) => ({ ...t, start: nowMs - t.from * MIN, end: t.to === null ? null : nowMs - t.to * MIN }));
        writeConversation(backend.dirs, { agent: item.agent, id, cwd: dir, turns, nowMs });
        const session = await resume(backend, { projectId: project.id, agent: item.agent, conversationId: id, name: item.name });
        sessions[item.name] = session;
        await backend.api('PATCH', `/sessions/${session}`, { name: item.name });
        if (item.state === 'busy') await markClaudeBusy(backend, id, session, item.name);
        if (item.state === 'approval') {
          await send(backend, session, item.send);
          await until(`${item.name}等待批准`, async () => Boolean((await backend.live(session))?.approval), 30_000);
        }
        if (item.state === 'ended') await backend.api('POST', `/sessions/${session}/terminate`, {});
      }),
    );
  }
  return sessions;
}

/// 起一個灌好「虛構團隊的一天」的測試後端，約 15 秒。用完呼叫 `backend.stop()` 與 `backend.cleanup()`。
/// 寫資料庫只在後端停止時進行：先起一個後端取得真會話，停掉後寫入，再起最終的後端。
export async function startWeaveBackend({ server = DEFAULT_SERVER, app, bridge, keep = false } = {}) {
  const base = path.join(process.env.PREVIEW_TMP || '/var/tmp', 'weave-seed-');
  assertSafeTempDataDir(base);
  const root = fs.realpathSync(fs.mkdtempSync(base));
  const dataDir = path.join(root, 'data');
  const projectDir = path.join(root, 'reading-notes');
  const removeRoot = () => {
    process.off('exit', removeRoot);
    if (!keep) fs.rmSync(root, { recursive: true, force: true });
  };
  // 中斷時 kit.mjs 先收掉後端與假的 CLI 再結束程序，這裡接著刪除暫存目錄。
  process.on('exit', removeRoot);
  let running = null;
  try {
    let webDir = app;
    if (!webDir || !fs.existsSync(path.join(webDir, 'index.html'))) {
      webDir = path.join(root, 'web');
      fs.mkdirSync(webDir, { recursive: true });
      fs.writeFileSync(path.join(webDir, 'index.html'), '<!doctype html><title>weave-seed</title>\n');
    }
    gitProject(projectDir, '读书笔记');
    const start = () => startBackend({ server, app: webDir, bridge, root, keep: true });
    const seed = (options) => seedDataDir({ dataDir, server, projectDir, scenario: 'weave-day', ...options });

    const members = buildWeaveDay({ projectDir }).data.members;
    const { teamId } = await seed({ stage: 'bootstrap', dataBuilder: (opts) => buildWeaveDay(opts).data });
    running = await start();
    const bindings = await warmUp(running, teamId, members);
    await running.stop();
    const left = running.leftovers();
    running.cleanup();
    if (left.length) throw new Error(`预热后端收尾后仍残留进程：${left.join('；')}`);
    const { dirs } = running;
    running = null;

    const nowMs = Date.now();
    const day = buildWeaveDay({ projectDir, nowMs });
    const bound = (key) => bindings[pendingId(key)];
    for (const member of MEMBERS) {
      const replies = writeConversation(dirs, {
        agent: member.agent, id: bound(member.key).conversationId, cwd: projectDir, turns: day.conversations[member.key], nowMs,
      });
      // 回覆也是時間線的紀錄。先照同一個識別碼寫好，後端讀到對話時才不會當成剛說的話再記一次。
      for (const reply of replies) {
        day.data.events.push({ kind: 'reply', sessionId: pendingId(member.key), taskId: null, createdAt: reply.at, payload: reply });
      }
    }
    for (const event of day.data.events) {
      const target = event.payload.targetSessionId;
      if (target) event.payload.targetSessionId = bindings[target]?.sessionId ?? target;
    }
    day.data.events.sort((a, b) => a.createdAt - b.createdAt);
    // 先以歸檔的狀態寫入：後端每秒檢查一次未歸檔的團隊，成員還沒恢復時會在時間線記下「连接中断」。
    day.data.team.status = 'archived';
    const { projectId } = await seed({ nowMs, sessionBindings: bindings, dataBuilder: () => day.data });

    running = await start();
    const backend = running;
    const sessions = {};
    await Promise.all(
      MEMBERS.map(async (member) => {
        // 接替原會話（與頁面的恢復相同），團隊改指新的會話；叫醒成員的接口會在時間線多記一筆系統紀錄。
        // Codex 的忙閒照紀錄判斷：停在做到一半的一輪，一恢復就是工作中。
        const { sessionId: replaces, conversationId } = bound(member.key);
        const midTurn = member.agent === 'codex' && day.conversations[member.key].at(-1).end === null;
        const state = midTurn ? 'busy' : 'idle';
        sessions[member.name] = await resume(backend, { projectId, agent: member.agent, conversationId, name: member.name, state, replaces });
      }),
    );
    await markClaudeBusy(backend, bound('web').conversationId, sessions['前端开发'], '前端开发');
    await backend.api('PATCH', `/teams/${teamId}`, { archived: false });
    await Promise.all([
      openQuestion(backend, bound('design').conversationId, sessions['界面设计'], projectDir),
      openExtraSessions(backend, root, nowMs).then((extra) => Object.assign(sessions, extra)),
    ]);

    const cleanup = backend.cleanup.bind(backend);
    backend.cleanup = () => {
      cleanup();
      removeRoot();
    };
    return { backend, teamId, leaderId: sessions[MEMBERS[0].name], sessions, timezoneId: eveningTimezone(nowMs) };
  } catch (error) {
    if (running) {
      await running.stop().catch(() => {});
      running.cleanup();
    }
    removeRoot();
    throw error;
  }
}

/// 讓「現在」顯示為晚上八點多的時區（`Etc/GMT` 的正負號與一般寫法相反）。
export function eveningTimezone(nowMs = Date.now()) {
  let offset = (20 - new Date(nowMs).getUTCHours() + 24) % 24;
  if (offset > 14) offset -= 24;
  return offset === 0 ? 'Etc/GMT' : `Etc/GMT${offset > 0 ? '-' : '+'}${Math.abs(offset)}`;
}

/// 包住瀏覽器，之後開的分頁都用這個時區（`kit.mjs` 的 `openApp` 固定用 Asia/Shanghai）。
export function inTimezone(browser, timezoneId) {
  return { newContext: (options) => browser.newContext({ ...options, timezoneId }) };
}

// ---- 核對數量（單元測試與 verify 共用） ----

/// 接口應有的數量。
export const WEAVE_EXPECTED = {
  leaders: 1,
  members: 6,
  agents: 3,
  tasks: TASKS.length,
  rounds: TASKS.reduce((sum, task) => sum + task.rounds.length, 0),
  multiRound: 3,
  rework: 2,
  cancelled: 1,
  open: 3,
  shortestMinutes: 6,
  longestMinutes: 180,
  merged: 3,
  passed: 5,
  failed: 1,
  userMessages: 6,
};

/// 由 `GET /teams/{id}/timeline` 的內容算出各項數量。`gapMinutes` 是中間沒有任何人在做事的最長一段，
/// `together` 是每次合入時、這個批次期間有任務完成的成員數。
export function summarizeTimeline(timeline) {
  const byTask = Map.groupBy(timeline.segments, (s) => s.taskId);
  const works = [...byTask.values()];
  const minutes = timeline.segments.filter((s) => s.end !== null).map((s) => Math.round((s.end - s.start) / MIN));
  let gap = 0;
  let covered = null;
  for (const s of [...timeline.segments].sort((a, b) => a.start - b.start)) {
    if (covered !== null) gap = Math.max(gap, s.start - covered);
    covered = Math.max(covered ?? 0, s.end ?? timeline.asOf);
  }
  const count = (list, test) => list.filter(test).length;
  const crew = timeline.members.filter((m) => !m.left);
  const finished = works.map((rounds) => rounds.at(-1)).filter((s) => s.end !== null);
  return {
    leaders: count(crew, (m) => m.role === 'leader'),
    members: count(crew, (m) => m.role === 'member'),
    agents: new Set(crew.map((m) => m.agent)).size,
    tasks: works.length,
    rounds: timeline.segments.length,
    multiRound: count(works, (rounds) => rounds.length > 1),
    rework: count(works, (rounds) => rounds[0].reworkOf !== null),
    cancelled: count(works, (rounds) => rounds[0].taskStatus === 'cancelled'),
    open: count(timeline.segments, (s) => s.open),
    shortestMinutes: Math.min(...minutes),
    longestMinutes: Math.max(...minutes),
    merged: count(timeline.marks, (m) => m.kind === 'batchMerged'),
    passed: count(timeline.verifies, (v) => v.status === 'passed'),
    failed: count(timeline.verifies, (v) => v.status === 'failed'),
    userMessages: count(timeline.links, (l) => l.kind === 'user'),
    dispatches: count(timeline.links, (l) => l.kind === 'dispatch'),
    reports: count(timeline.links, (l) => l.kind === 'report'),
    waiting: count(timeline.waits, (w) => w.open),
    gapMinutes: Math.round(gap / MIN),
    together: timeline.marks
      .filter((m) => m.kind === 'batchMerged')
      .map((m) => {
        const from = timeline.marks.find((s) => s.kind === 'batchStarted' && s.ref === m.ref)?.at ?? m.at;
        return new Set(finished.filter((s) => s.end >= from && s.end <= m.at).map((s) => s.sessionId)).size;
      }),
  };
}

/// 對照應有的數量，傳回每一處不符（空的就是全部相符）。
export function timelineProblems(summary) {
  const problems = Object.entries(WEAVE_EXPECTED)
    .filter(([key, want]) => summary[key] !== want)
    .map(([key, want]) => `${key} 应为 ${want}，实际 ${summary[key]}`);
  if (summary.dispatches !== summary.rounds) problems.push(`每一轮都应有派工记录：${summary.rounds} 轮，${summary.dispatches} 条派工`);
  const reported = summary.rounds - summary.open - summary.cancelled;
  if (summary.reports < reported) problems.push(`完成的 ${reported} 轮都应有回报，实际 ${summary.reports} 条`);
  if (summary.gapMinutes <= 90) problems.push(`空档应超过 90 分钟，实际 ${summary.gapMinutes}`);
  if (!summary.together.some((n) => n >= 4)) problems.push(`至少一次合入应有 4 位以上成员一起完成，实际 ${summary.together.join('、')}`);
  return problems;
}

/// 會話清單裡各種狀態的數量：成員三位在做事（兩位工作中、一位等你決定），另五個會話是工作中、等你批准、兩個空閒、已結束。
export function sessionProblems(list, sessions) {
  const byId = new Map(list.map((s) => [s.id, s]));
  const stateName = (s) => (s?.status !== 'running' ? 'ended' : s.approval ? 'approval' : s.cli?.state);
  const want = {
    统筹: 'idle', 后端开发: 'busy', 前端开发: 'busy', 移动端开发: 'idle', 测试工程师: 'idle', 文档编辑: 'idle', 界面设计: 'approval',
    ...Object.fromEntries(WEAVE_EXTRA_PROJECTS.flatMap((p) => p.sessions.map((s) => [s.name, s.state]))),
  };
  return Object.entries(want)
    .filter(([name, state]) => stateName(byId.get(sessions[name])) !== state)
    .map(([name, state]) => `「${name}」应为 ${state}，实际 ${stateName(byId.get(sessions[name]))}`);
}

/// 起後端、核對接口與會話的狀態，再收尾並確認沒有留下程序。
async function verify({ server, app }) {
  const begin = Date.now();
  const { backend, teamId, sessions, timezoneId } = await startWeaveBackend({ server, app });
  let result;
  try {
    const seconds = Math.round((Date.now() - begin) / 1000);
    // 提問與回覆由背景輪詢寫進時間線，等幾秒再讀，才看得到有沒有多記。
    await until('提問寫進時間線', async () =>
      (await backend.api('GET', `/teams/${teamId}/timeline`)).waits.some((w) => w.open), 20_000);
    await new Promise((resolve) => setTimeout(resolve, 4000));
    const timeline = await backend.api('GET', `/teams/${teamId}/timeline?range=24h`);
    const summary = summarizeTimeline(timeline);
    const problems = [
      ...timelineProblems(summary),
      ...(summary.waiting === 1 ? [] : [`应有 1 件等待决定，实际 ${summary.waiting}`]),
      ...sessionProblems(await backend.sessions(), sessions),
    ];
    result = { ok: problems.length === 0, seconds, timezoneId, summary, problems };
  } finally {
    await backend.stop();
    const left = backend.leftovers();
    backend.cleanup();
    if (left.length) throw new Error(`收尾后仍残留进程：${left.join('；')}`);
  }
  console.log(JSON.stringify(result, null, 2));
  if (!result.ok) process.exitCode = 1;
}

/// 停留到 Ctrl+C，連線資料寫在檔案裡（含登入憑據，只有自己能讀）。
async function serve({ server, app, out }) {
  const { backend, ...rest } = await startWeaveBackend({ server, app });
  const file = path.resolve(out || path.join(backend.root, 'live.json'));
  fs.writeFileSync(file, JSON.stringify({ url: backend.url, token: backend.token, ...rest }, null, 2), { mode: 0o600 });
  console.log(`示範後端在 ${backend.url}，連線資料在 ${file}；按 Ctrl+C 結束`);
  await new Promise(() => setInterval(() => {}, 60_000));
}

const isDirectRun = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isDirectRun) {
  const [sub, ...argv] = process.argv.slice(2);
  const flag = (name) => (argv.includes(`--${name}`) ? argv[argv.indexOf(`--${name}`) + 1] : undefined);
  const command = { verify, serve }[sub];
  if (!command) {
    console.error('用法：node scripts/preview/weave-seed.mjs verify|serve --server <执行文件> [--app <网页目录>] [--out <文件>]');
    process.exit(2);
  }
  command({ server: flag('server'), app: flag('app'), out: flag('out') }).catch((error) => {
    console.error(`weave-seed 失败：${error.message}`);
    process.exit(1);
  });
}
