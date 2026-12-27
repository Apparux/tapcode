#!/usr/bin/env node
// 「团队动态」的群聊版面，接真的測試後端與假的 CLI。
// 先以真實接口做出一段歷史（派工、進度、結論、受阻、重試、移出成員），停下後端把時間拉開成一天多；再啟動後端，
// 做出七種「現在」：工作中、等你批准、等你回答、暫停、看守異常、驗證失敗、額度用完。
// 用法見 README.md：node scripts/preview/team-group-chat.mjs --server <tap-code-server> --app <app/build/web> --out <目錄>
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import {
  click,
  loadPlaywright,
  nodes,
  normalize,
  openApp,
  openTeamPage,
  options,
  Report,
  screenText,
  shoot,
  sleep,
  startBackend,
  until,
  waitText,
} from './kit.mjs';

const TEAM = '官网改版组';
const MEMBERS = [
  ['前端主力', 'claude'],
  ['后端开发', 'claude'],
  ['测试工程师', 'claude'],
  ['界面设计', 'claude'],
  ['文档编辑', 'claude'],
  ['数据分析', 'codex'],
  ['运维支持', 'claude'],
];

// 歷史：[成員, 標題, 說明, 進度（可無）, 結論]
const HISTORY = [
  ['界面设计', '首页首屏设计稿', '给出电脑与手机两份首屏稿：\n\n- 主标题不超过 14 字\n- 首屏只留一个主按钮\n- 配色沿用现有规范', '电脑稿已完成，正在处理手机稿的留白。', '两份首屏稿已完成。主按钮放在标题下方，手机上占满整行；配色沿用现有规范，没有新增颜色。'],
  ['数据分析', '整理旧官网的访问数据', '统计最近 30 天的访问路径，找出离开最多的三个页面。', null, '离开最多的是**价格页、下载页、常见问题**。价格页的平均停留只有 11 秒。'],
  ['前端主力', '搭建新首页的页面骨架', '按设计稿搭好首屏、产品介绍与页脚三段，先不接接口。', '首屏与页脚已完成，产品介绍还差轮播。', '三段骨架已完成，电脑与手机都按设计稿对过。\n\n```sh\nnpm run build\n```\n\n构建通过，首页体积 182 KB。'],
  ['后端开发', '新增产品列表接口', '返回名称、简介、封面与价格，支持分页。', null, '接口已完成，默认每页 20 条；空列表返回空数组。已补 6 项测试，全部通过。'],
  ['测试工程师', '编写首页回归清单', '覆盖电脑与手机两种宽度。', null, '清单共 18 项，已放进仓库的测试说明。'],
  ['文档编辑', '改写产品介绍文案', '每段不超过两句，去掉形容词堆砌。', '前两段已改完。', '五段文案都已改写，平均长度从 96 字降到 41 字。'],
  ['运维支持', '准备预发布环境', '与正式环境相同的配置，单独的域名。', null, '预发布环境已就绪，每次合入主分支后自动更新。'],
  ['前端主力', '首页接入产品列表接口', '加载中、空列表与出错三种情况都要有画面。', '已接上接口，正在补出错时的画面。', '三种情况的画面都已完成，出错时可以重试。'],
  ['测试工程师', '首页第一轮回归', '按回归清单逐项核对。', null, '18 项通过 16 项。未通过：手机上轮播会挡住按钮；价格在 320 宽时换行。'],
  ['前端主力', '修正首页回归问题', '处理轮播遮挡与价格换行。', null, '两处都已修正，并在 320、375、430 三种宽度下核对过。'],
  ['后端开发', '价格接口增加币种', '默认人民币，保留两位小数。', null, '已增加币种字段，旧的调用不受影响。'],
  ['临时外援', '翻译英文版文案', '先译首页与价格页。', null, '首页与价格页的英文版已译完。'],
  ['数据分析', '给新首页加上访问统计', '只记录页面与停留时间，不记录个人信息。', null, '统计已接上，预发布环境能看到数据。'],
];

const attachAt = process.argv.indexOf('--attach');
const acting = process.argv.includes('--act');
const opts = options();
const report = new Report(opts.out);
const root = fs.mkdtempSync(path.join(process.env.PREVIEW_TMP || '/var/tmp', 'preview-group-chat-'));
let backend = null;
let browser = null;

const start = () => startBackend({ server: opts.server, app: opts.app, bridge: opts.bridge, root, keep: true });
const idle = (id, what) => until(what, async () => (await backend.live(id))?.cli?.state === 'idle', 60000);

async function wake(teamId, sessionId, name) {
  const woke = await backend.api('POST', `/teams/${teamId}/members/${encodeURIComponent(sessionId)}/wake`, {});
  const id = woke.sessionId ?? sessionId;
  await idle(id, `${name} 空闲`);
  return id;
}

/// 以統籌的身分依序派工（[成員, 標題, 說明]）：在統籌的會話裡跑真的 `tap-code-server team assign`，傳回各任務。
async function assign(teamId, leaderId, list) {
  await idle(leaderId, '统筹空闲');
  const commands = list.map(([to, title, prompt]) => ['assign', '--to', to, '--title', title, '--prompt', prompt]);
  await backend.api('POST', `/sessions/${leaderId}/queue`, { text: `FAKE_TEAM_CMD:${JSON.stringify(commands)}` });
  return until(
    `派工：${list.map(([, title]) => title).join('、')}`,
    async () => {
      const { tasks } = await detail(teamId);
      const found = list.map(([, title]) => tasks.find((task) => task.title === title));
      return found.every(Boolean) && found;
    },
    20000,
  );
}

const detail = (teamId) => backend.api('GET', `/teams/${teamId}`);
const tell = (teamId, sessionId, taskId, summary, status, extra = {}) =>
  backend.api('POST', `/teams/${teamId}/report`, { sessionId, taskId, summary, status, ...extra });

/// 後端停下時把歷史的時間拉開：一秒變成半小時，最後一則落在一小時前。
function stretch(teamId) {
  const script = `
import json, sqlite3, sys, time
db, team = sys.argv[1:3]
conn = sqlite3.connect(db)
end = conn.execute("SELECT max(created_at) FROM team_events WHERE team_id=?", (team,)).fetchone()[0]
base = int(time.time() * 1000) - 3600 * 1000
def move(v):
    return None if v is None else int(base - (end - v) * 1800)
for seq, at in conn.execute("SELECT seq, created_at FROM team_events WHERE team_id=?", (team,)).fetchall():
    conn.execute("UPDATE team_events SET created_at=? WHERE seq=?", (move(at), seq))
cols = ("created_at", "updated_at", "delivered_at", "finished_at")
for row in conn.execute("SELECT id, %s FROM team_tasks WHERE team_id=?" % ", ".join(cols), (team,)).fetchall():
    conn.execute("UPDATE team_tasks SET %s WHERE id=?" % ", ".join(c + "=?" for c in cols), [move(v) for v in row[1:]] + [row[0]])
conn.commit()
`;
  const done = spawnSync('python3', ['-I', '-c', script, path.join(backend.dirs.data, 'tap-code.sqlite3'), teamId], {
    encoding: 'utf8',
  });
  if (done.status !== 0) throw new Error(`調整歷史時間失敗：${done.stderr}`);
}

async function seed() {
  backend = await start();
  fs.writeFileSync(
    path.join(backend.dirs.project, 'tap-code.json'),
    JSON.stringify({
      verify: [
        { name: '页面测试', command: "echo '失败：手机宽度下价格不换行'; exit 1", group: 'local', timeoutMinutes: 5 },
        { name: '构建检查', command: 'echo ok', group: 'local', timeoutMinutes: 5 },
      ],
    }),
  );
  const { id: projectId } = await backend.ensureProject();
  const team = await backend.api('POST', '/teams', {
    projectId,
    name: TEAM,
    autoWorktree: false,
    notifyLeader: false,
    idleSleepMinutes: 0,
    members: [
      { displayName: '统筹', agent: 'claude', role: 'leader', useWorktree: false },
      ...[...MEMBERS, ['临时外援', 'claude']].map(([displayName, agent]) => ({ displayName, agent, useWorktree: false })),
    ],
  });
  const teamId = team.id;
  const seat = Object.fromEntries(team.members.map((m) => [m.displayName, m.sessionId]));
  const ids = {};
  const wakeAll = (list) =>
    Promise.all(
      list.map(async ([name, sessionId]) => {
        ids[name] = await wake(teamId, sessionId, name);
      }),
    );
  await wakeAll(Object.entries(seat));

  for (let at = 0; at < HISTORY.length; at += 3) {
    const wave = HISTORY.slice(at, at + 3);
    const tasks = await assign(teamId, ids['统筹'], wave);
    for (const [index, [name, , , progress]] of wave.entries())
      if (progress) await tell(teamId, ids[name], tasks[index].id, progress, 'running');
    await sleep(700);
    for (const [index, [name, , , , done]] of wave.entries()) await tell(teamId, ids[name], tasks[index].id, done, 'done');
    if (at === 6) {
      await backend.api('POST', `/teams/${teamId}/messages`, { text: '手机上的问题先处理，电脑版可以放到下一轮。' });
      await sleep(1500);
    }
  }
  await backend.api('POST', `/teams/${teamId}/verify`, { name: '构建检查' });
  await sleep(1500);
  await backend.api('DELETE', `/teams/${teamId}/members/${encodeURIComponent(ids['临时外援'])}`);
  await sleep(500);
  await backend.stop();
  stretch(teamId);

  backend = await start();
  const now = await detail(teamId);
  const members = now.members ?? now.team.members;
  await wakeAll(members.filter((m) => m.displayName !== '临时外援').map((m) => [m.displayName, m.sessionId]));

  const [paused] = await assign(teamId, ids['统筹'], [
    ['界面设计', '价格页设计稿', '参考离开最多的三个页面，重做价格页。'],
    ['数据分析', '统计下载页的离开原因', '按来源与设备拆开，额度用完前先给出结论。'],
    ['文档编辑', '编写常见问题', '先写 10 条，过程中一直工作到全部完成。'],
  ]);
  await tell(teamId, ids['界面设计'], paused.id, '缺少年付价格，无法排出对比表。', 'blocked', { waitingOn: 'user' });
  await backend.api('POST', `/teams/${teamId}/verify`, { name: '页面测试' });
  await assign(teamId, ids['统筹'], [
    ['前端主力', '价格页改版', '按价格页设计稿实现，一直工作到电脑与手机都核对完。'],
    ['测试工程师', '确认浏览器支持范围', '用提问卡列出选项，确认后再写进测试说明。'],
    ['后端开发', '发布产品列表接口', '先试运行发布脚本，执行前等你批准。'],
  ]);
  await until('文档编辑开始工作', async () => (await backend.live(ids['文档编辑']))?.cli?.state === 'busy');
  await until('后端开发在等你', async () => (await backend.live(ids['后端开发']))?.approval, 30000);
  await until('测试工程师在提问', async () => (await backend.live(ids['测试工程师']))?.approval, 30000);
  // 看守異常：工作到一半會話意外結束。
  for (const file of fs.readdirSync(path.join(backend.dirs.claude, 'sessions'))) {
    const pid = Number.parseInt(file, 10);
    const env = fs.existsSync(`/proc/${pid}/environ`) ? fs.readFileSync(`/proc/${pid}/environ`, 'utf8') : '';
    if (env.split('\0').includes(`TAP_CODE_SESSION=${ids['文档编辑']}`)) process.kill(pid, 'SIGKILL');
  }
  await sleep(4000);
  if (acting) {
    // 兩位新成員第一次啟動時都停在信任資料夾；標記用過就被假 CLI 刪掉，逐位放。
    for (const displayName of ['安全审查', '翻译校对']) {
      await backend.api('POST', `/teams/${teamId}/members`, { displayName, agent: 'claude', useWorktree: false });
      const data = await detail(teamId);
      const seat = (data.members ?? data.team.members).find((m) => m.displayName === displayName);
      fs.writeFileSync(path.join(backend.dirs.claude, 'trust-once'), '');
      const woke = await backend.api('POST', `/teams/${teamId}/members/${encodeURIComponent(seat.sessionId)}/wake`, {});
      ids[displayName] = woke.sessionId ?? seat.sessionId;
      await until(`${displayName} 停在信任文件夹`, async () => (await backend.live(ids[displayName]))?.cli?.prompt === 'trust');
    }
  }
  return { teamId, ids };
}

/// 逐項在群聊裡按下會改變狀態的操作，再向後端核對真的收到；電腦與手機各用一份自己的資料，兩邊按的選項不同。
async function act(browser, target, view, ids, teamId) {
  const call = async (path) => {
    const response = await fetch(`${target.url}/api/v1${path}`, { headers: { authorization: `Bearer ${target.token}` } });
    if (!response.ok) throw new Error(`GET ${path}：${response.status}`);
    return response.json();
  };
  const task = async (title) => (await call(`/teams/${teamId}`)).tasks.find((item) => item.title === title);
  const approval = async (id) =>
    (await call(`/teams/${teamId}`)).events.findLast((item) => item.kind === 'approval' && item.sessionId === id)?.payload;
  const live = async (id) => [await call('/sessions')].flatMap((body) => body.sessions ?? body).find((item) => item.id === id);
  const page = await openApp(browser, target, view, { hash: `#/s/${ids['统筹']}` });
  const sent = [];
  page.on('request', (request) => {
    if (request.method() !== 'GET') sent.push(`${request.method()} ${new URL(request.url()).pathname.replace(/^\/api\/v1/, '')}`);
  });
  page.on('response', async (response) => {
    if (response.request().method() !== 'GET' && response.status() >= 400)
      sent.push(`${response.status()} ${(await response.text().catch(() => '')).slice(0, 200)}`);
  });
  const only = process.argv.includes('--only') ? process.argv[process.argv.indexOf('--only') + 1].split(',') : null;
  const step = async (name, run) => {
    if (only && !only.includes(name.split('：')[0])) return;
    const from = sent.length;
    try {
      const result = await run();
      report.check(view, name, true, [sent.slice(from).join('；'), result].filter(Boolean).join(' → '));
    } catch (error) {
      report.check(view, name, false, [`已送出：${sent.slice(from).join('；') || '无'}`, String(error?.message ?? error).slice(0, 1500)].join(' → '));
      await shoot(page, report, view, `fail-${report.checks.length}`).catch(() => {});
      await page.keyboard.press('Escape');
      await openTeamPage(page, view, { tab: '团队动态' }).catch(() => {});
    }
  };
  const focus = async (pattern) => {
    await all();
    await click(page, view, pattern);
    await page.waitForTimeout(500);
  };
  /// 還原成全部動態。
  const all = async () => {
    if ((await screenText(page)).includes('正在只看这一项')) await click(page, view, /正在只看这一项/);
    await page.waitForTimeout(400);
  };
  const back = async () => {
    // 手機的過程頁用頁面左上角的返回鍵；會話頁回到統籌走網址。
    const close = (await nodes(page)).find((node) => node.role === 'button' && /^(返回|关闭过程|关闭$)/.test(node.label) && node.y < 120);
    if (close) await page.mouse.click(close.x, close.y);
    else await page.goto(`${target.url}/#/s/${ids['统筹']}`);
    await page.waitForTimeout(1200);
    await openTeamPage(page, view, { tab: '团队动态' });
  };
  const phone = view.mobile ?? view.width < 700;
  await openTeamPage(page, view, { tab: '团队动态' });
  await waitText(page, '筛选');
  await page.waitForTimeout(800);

  /// 頁首兩個數字相加、狀態列（電腦另有側欄）與後端的 stats.pendingItems 都要相同。
  const numbers = async () => {
    const text = await screenText(page);
    const read = (pattern) => Number(text.match(pattern)?.[1] ?? 0);
    const want = (await call(`/teams/${teamId}`)).stats.pendingItems;
    const header = read(/(\d+) 项等你处理/) + read(/(\d+) 项异常/);
    const status = read(/(?:^|\n)(\d+) 项待处理/);
    const side = phone ? want : read(/个团队,\s*(\d+) 项待批/);
    if (new Set([want, header, status, side]).size !== 1) throw new Error(JSON.stringify({ 后端: want, 页首: header, 状态栏: status, 侧栏: side }));
    return `都是 ${want}`;
  };
  await step('数字：页首、状态栏、侧栏与后端一致', numbers);
  await step('筛选：成员、团队通知、验证失败与额度用完', async () => {
    const open = () => click(page, view, (node) => node.role === 'button' && (node.label === '筛选' || /更改筛选$/.test(node.label)));
    const seen = [];
    for (const [label, expected] of [['后端开发', ''], ['团队通知', ''], ['团队通知(仅异常)', ''], ['验证失败与额度用完', '验证失败:']]) {
      await open();
      // 選單的項目：名稱後面可能接著任務編號或「当前」。
      const rest = (node) => normalize(node.label).slice(label.length).trim();
      await click(page, view, (node) => node.leaf && normalize(node.label).startsWith(label) && /^(menuitem|button)/.test(node.role) && node.y > 90 && /^(T\d+|当前)?$/.test(rest(node)), { nth: 0 });
      await page.waitForTimeout(600);
      const text = await screenText(page);
      if (!text.includes(`只看「${label === '团队通知(仅异常)' ? '异常通知' : label}」`)) throw new Error(`没有选到「${label}」`);
      if (!text.includes(expected)) throw new Error(`只看「${label}」时没有「${expected}」`);
      seen.push(label);
    }
    await shoot(page, report, view, 'act-filter');
    await open();
    await click(page, view, (node) => node.leaf && node.label.startsWith('全部动态'));
    return `已选 ${seen.join('、')} 并还原`;
  });
  await step('时间：从「流程 → 按时间」点去处理', async () => {
    await openTeamPage(page, view, { tab: '流程' });
    await click(page, view, '按时间');
    await page.waitForTimeout(1200);
    await shoot(page, report, view, 'act-timeline');
    await click(page, view, /去处理/, { role: 'button', nth: 0 });
    await page.waitForTimeout(1200);
    await waitText(page, '筛选');
    await shoot(page, report, view, 'act-timeline-located');
    if (!/等你批准|等你回答|等你确认/.test(await screenText(page))) throw new Error('没有停在等你处理的那一则');
  });
  await step('定位：从对话点状态栏的待处理', async () => {
    await click(page, view, (node) => node.role === 'button' && node.label === '对话' && node.y > 40);
    await page.waitForTimeout(500);
    await click(page, view, (node) => node.role === 'button' && /^\d+ 项待处理$/.test(node.label) && node.y > view.height - 80);
    await page.waitForTimeout(900);
    await waitText(page, '项异常');
    await shoot(page, report, view, 'act-located');
  });
  await step('信任：全部信任两位新成员', async () => {
    await focus(/项等你处理/);
    await shoot(page, report, view, 'act-waiting');
    await click(page, view, /全部信任/);
    await until('两位都已启动', async () =>
      (await Promise.all(['安全审查', '翻译校对'].map((name) => live(ids[name])))).every((s) => s?.cli?.state === 'idle'));
    return '两位的 CLI 都转为空闲';
  });
  await step(phone ? '审批：拒绝' : '审批：允许', async () => {
    await click(page, view, phone ? '拒绝' : '允许', { exact: true });
    const got = await until('审批已处理', async () => {
      const value = await approval(ids['后端开发']);
      return value?.resolved && value;
    });
    return `resolved=${got.resolved} decision=${got.decision}`;
  });
  await step('提问：选择并提交', async () => {
    // 先捲到最上面再點：半露在標題列下面的選項，座標在視窗內卻點不到。第一次滾動後讀屏節點的位置才跟畫面一致，所以滾兩次。
    await page.mouse.move(view.width / 2, view.height / 2);
    for (let i = 0; i < 3; i++) {
      await page.mouse.wheel(0, i === 2 ? -40 : -3000);
      await page.waitForTimeout(500);
    }
    await click(page, view, phone ? /^仅 Windows 11/ : /^Windows 10 和 11/, { role: 'radio' });
    await click(page, view, /^提交回答/, { role: 'button' });
    const got = await until('提问已回答', async () => {
      const value = await approval(ids['测试工程师']);
      return value?.resolved && value;
    });
    return `resolved=${got.resolved} decision=${got.decision}`;
  });
  await page.waitForTimeout(800);
  await shoot(page, report, view, 'act-answered');
  await all();

  // 剛處理完，摘要與時間線各自更新：等到一致，8 秒仍不同才算失敗。
  await step('数字：批准或拒绝之后仍然一致', async () => {
    for (let i = 0; ; i++) {
      try {
        return await numbers();
      } catch (error) {
        if (i >= 8) throw error;
        await page.waitForTimeout(1000);
      }
    }
  });
  await step('异常：只看异常', async () => {
    await focus(/项异常/);
    await shoot(page, report, view, 'act-failed');
  });
  if (phone) {
    // 拒絕權限請求之後任務暫停：時間線上沒有暫停卡，自成一項放在最下面。
    await step('拒绝后：重试暂停的任务', async () => {
      const buttons = (await nodes(page)).filter((node) => node.role === 'button' && node.label === '重试此任务').length;
      await click(page, view, '重试此任务', { exact: true, nth: buttons - 1 });
      const got = await until('任务重新执行', async () => {
        const value = await task('发布产品列表接口');
        return value.status !== 'blocked' && value;
      });
      return `status=${got.status}`;
    });
  }
  await step(phone ? '受阻：转派给其他成员' : '受阻：重试此任务', async () => {
    const before = await task('价格页设计稿');
    await click(page, view, phone ? '转派给其他成员' : '重试此任务', { exact: true });
    if (phone) await click(page, view, /运维支持/);
    const got = await until('任务重新执行', async () => {
      const value = await task('价格页设计稿');
      return value.status !== 'blocked' && value;
    });
    if (phone && got.assigneeSessionId === before.assigneeSessionId) throw new Error('负责人没有改变');
    return `status=${got.status}`;
  });
  await step(phone ? '看守：不再处理' : '看守：重新发送', async () => {
    await click(page, view, phone ? '不再处理' : '重新发送', { exact: true });
    // 兩項都要再確認一次才送出。
    await click(page, view, phone ? /^确认不再处理|^确认/ : '确认重新发送', { role: 'button' });
    const got = await until('看守的任务已处理', async () => {
      const value = await task('编写常见问题');
      return (phone ? value.status === 'cancelled' : value.status !== 'blocked') && value;
    });
    return `status=${got.status}`;
  });
  await all();
  await step('停止：进行中的任务', async () => {
    await focus(/人正在执行/);
    await click(page, view, /^前端主力正在执行/);
    await shoot(page, report, view, 'act-working');
    await click(page, view, '停止', { exact: true });
    const got = await until('任务已停止', async () => {
      const value = await task('价格页改版');
      return value.status === 'blocked' && value;
    });
    return `status=${got.status}`;
  });
  await all();
  await step('恢复：停止后重试', async () => {
    await focus(/项异常/);
    await shoot(page, report, view, 'act-stopped');
    // 只看異常時可能不只一項可以重試：取停止的那一項（在受阻那項之後）。
    await click(page, view, '重试此任务', { exact: true, nth: (await nodes(page)).filter((node) => node.role === 'button' && node.label === '重试此任务').length - 1 });
    const got = await until('任务已恢复', async () => {
      const value = await task('价格页改版');
      return value.status !== 'blocked' && value;
    });
    return `status=${got.status}`;
  });
  await all();
  await step('追问：@ 成员带入输入框', async () => {
    await focus(/人正在执行/);
    // 重試後仍寫未完成的那一項；這一行在前面的步驟可能已經展開。
    await waitText(page, '前端主力正在执行：T17');
    if (!(await screenText(page)).includes('@ 追问')) await click(page, view, /^前端主力正在执行/, { role: 'button' });
    await click(page, view, '@ 追问', { exact: true });
    const text = await screenText(page);
    if (!/@/.test(text)) throw new Error('输入框没有 @');
    await shoot(page, report, view, 'act-mention');
    const working = (await call(`/teams/${teamId}`)).members.find((item) => item.sessionId === ids['前端主力']);
    await page.keyboard.type('手机宽度也请核对。', { delay: 20 });
    await click(page, view, '发送', { role: 'button', exact: true });
    const got = await until('后端收到发给成员的消息', async () =>
      (await call(`/teams/${teamId}`)).events.findLast((item) => item.kind === 'user_msg' && JSON.stringify(item.payload).includes('手机宽度也请核对')));
    if (got.sessionId !== working.sessionId && got.payload.targetSessionId !== working.sessionId) throw new Error(`送给了别人：${JSON.stringify(got).slice(0, 300)}`);
    return '已送到前端主力';
  });
  await step('过程：查看过程', async () => {
    await openTeamPage(page, view, { tab: '团队动态' });
    await all();
    // 最新處不一定有回報：往上捲到第一則有「查看过程」的。
    await page.mouse.move(view.width / 2, view.height / 2);
    for (let i = 0; i < 12 && !(await nodes(page)).some((node) => node.label === '查看过程' && node.y > 180 && node.y < view.height - 180); i++) {
      await page.mouse.wheel(0, -240);
      await page.waitForTimeout(350);
    }
    await click(page, view, (node) => node.label === '查看过程' && node.y > 180 && node.y < view.height - 180, { nth: 0 });
    await page.waitForTimeout(1200);
    await shoot(page, report, view, 'act-process');
    await back();
  });
  await step('会话：进入成员会话', async () => {
    await focus(/人正在执行/);
    if (!(await screenText(page)).includes('进入会话')) await click(page, view, /^前端主力正在执行/, { role: 'button' });
    await click(page, view, '进入会话', { exact: true });
    await page.waitForTimeout(1200);
    const hash = new URL(page.url()).hash;
    if (hash.includes(ids['统筹'])) throw new Error(`仍在统筹的会话：${hash}`);
    await back();
  });
  await step('阅读：往上看时新动态不推动画面', async () => {
    await all();
    await page.mouse.move(view.width / 2, view.height / 2);
    await page.mouse.wheel(0, -900);
    await page.waitForTimeout(700);
    // 看得見的每一列文字（標題列與輸入卡之間；太短的時間、按鈕不比）。
    const rows = async () => (await nodes(page))
      .filter((n) => n.leaf && n.label.length > 8 && n.x > view.width * (phone ? 0 : 0.22) && n.top > 116 && n.bottom < view.height - (phone ? 130 : 140))
      .map((n) => [n.label.slice(0, 40), Math.round(n.top)]);
    // 至少看得見兩則派工或回報才比得出有沒有移動。
    for (let i = 0; i < 8 && (await rows()).length < 2; i++) {
      await page.mouse.wheel(0, -300);
      await page.waitForTimeout(500);
    }
    // 讀屏節點的位置在第一次滾動後可能還沒跟上畫面：再滾一小段才量，前後各留一張圖對照。
    await page.mouse.wheel(0, -30);
    await page.waitForTimeout(900);
    await shoot(page, report, view, 'act-reading-before');
    const before = await rows();
    const working = (await call(`/teams/${teamId}`)).tasks.find((item) => item.status === 'running' && ['价格页改版', '确认浏览器支持范围', '发布产品列表接口'].includes(item.title));
    const response = await fetch(`${target.url}/api/v1/teams/${teamId}/report`, {
      method: 'POST',
      headers: { authorization: `Bearer ${target.token}`, 'content-type': 'application/json' },
      body: JSON.stringify({ sessionId: working.assigneeSessionId, taskId: working.id, summary: '两种宽度都已核对完。', status: 'done' }),
    });
    if (!response.ok) throw new Error(`回报：${response.status}`);
    await page.waitForTimeout(1800);
    await shoot(page, report, view, 'act-reading-after');
    const after = await rows();
    // 從最上面往下、前後文字相同的那一段（新的一則插在它下面）：每一列的位置都不能變。被推走時最上面的列就不同了。
    let kept = 0;
    while (kept < before.length && before[kept][0] === after[kept]?.[0]) kept++;
    const moved = before.slice(0, kept).filter(([, top], index) => after[index][1] !== top);
    if (kept < 2 || moved.length) throw new Error(`移动了：${JSON.stringify({ kept, before, after })}`);
    return `看得见的 ${kept} 列位置不变`;
  });
  await page.context().close();
}

/// 1000 則時捲動順不順：把團隊動態的回應換成合成的長清單，跟 100 則時比每一格的間隔。
async function long(browser, target, view, ids, teamId) {
  const measure = async (count) => {
    const page = await openApp(browser, target, view);
    await page.route(new RegExp(`/api/v1/teams/${teamId}(\\?.*)?$`), async (route) => {
      const response = await route.fetch();
      const data = await response.json();
      if (route.request().url().includes('Seq=')) return route.fulfill({ response, json: { ...data, events: [] } });
      const names = ['前端主力', '后端开发', '测试工程师', '界面设计', '文档编辑', '运维支持'];
      const base = Date.now() - 6 * 86400000;
      const events = Array.from({ length: count }, (_, i) => {
        const at = Math.floor(i / 4);
        const name = names[at % names.length];
        const common = { seq: i + 1, teamId, taskId: `long-${at}`, createdAt: base + i * 300000 };
        const code = `L${at + 1}`;
        const title = `第 ${at + 1} 项示例任务`;
        if (i % 4 === 0)
          return { ...common, kind: 'dispatch', sessionId: ids['统筹'], payload: { text: `分派 ${title}`, assignments: [{ code, title, sessionId: ids[name], memberName: name, prompt: '先核对现有页面。\n\n- 电脑与手机都要看\n- 写清楚改了什么' }] } };
        if (i % 4 === 1) return { ...common, kind: 'reply', sessionId: ids[name], payload: { text: '已开始处理。', key: `k${i}` } };
        if (i % 4 === 2) return { ...common, kind: 'task_progress', sessionId: ids[name], payload: { text: '已完成一半。', taskCode: code, taskTitle: title } };
        return { ...common, kind: 'task_done', sessionId: ids[name], payload: { taskCode: code, taskTitle: title, text: `**${title}**已完成。\n\n- 电脑与手机都已核对\n- 新增 3 项测试` } };
      });
      return route.fulfill({ response, json: { ...data, events, hasOlder: false } });
    });
    await page.goto(`${target.url}/#/s/${ids['统筹']}`);
    await page.reload();
    await page.waitForSelector('flutter-view');
    await page.waitForTimeout(2500);
    // 不開讀屏樹（會拖慢繪製）：照版面座標點「团队动态」，開到哪一頁看截圖核對。
    await page.mouse.click(view.mobile ? 219 : 420, view.mobile ? 61 : 66);
    await page.waitForTimeout(1500);
    await shoot(page, report, view, `long-${count}`);
    await page.mouse.move(view.width / 2, view.height / 2);
    await page.evaluate(() => {
      window.__gaps = [];
      let last = performance.now();
      const tick = (now) => {
        window.__gaps.push(now - last);
        last = now;
        window.__raf = requestAnimationFrame(tick);
      };
      window.__raf = requestAnimationFrame(tick);
    });
    for (let i = 0; i < 90; i++) {
      await page.mouse.wheel(0, -140);
      await page.waitForTimeout(16);
    }
    const gaps = await page.evaluate(() => (cancelAnimationFrame(window.__raf), window.__gaps.slice(2)));
    await shoot(page, report, view, `long-${count}-scrolled`);
    await page.context().close();
    gaps.sort((a, b) => a - b);
    const at = (p) => Math.round(gaps[Math.min(gaps.length - 1, Math.floor(gaps.length * p))] * 10) / 10;
    return { count, frames: gaps.length, p50: at(0.5), p95: at(0.95), p99: at(0.99), max: at(1) };
  };
  const few = await measure(100);
  const many = await measure(1000);
  // 沒有顯示卡的瀏覽器畫得慢，只比兩者：清單長十倍，每一格的時間不應跟著變長。
  report.check(view, '1000 则时滚动与 100 则相当', many.p95 <= few.p95 * 1.5 + 8, JSON.stringify([few, many]));
}

/// 一種畫面走一遍：開到「团队动态」、截最新處，再往上看三段。
async function tour(browser, target, view, ids) {
  let page = null;
  try {
    page = await openApp(browser, target, view, { hash: `#/s/${ids['统筹']}` });
    await openTeamPage(page, view, { tab: '团队动态' });
    await waitText(page, '等你处理');
    await page.waitForTimeout(1200);
    await shoot(page, report, view, 'latest');
    await page.mouse.move(view.width / 2, view.height / 2);
    for (const [name, pages] of [['up-1', 1], ['up-2', 1.6], ['up-3', 2.4]]) {
      await page.mouse.wheel(0, -view.height * pages);
      await page.waitForTimeout(700);
      await shoot(page, report, view, name);
    }
    for (const [name, label] of [['focus-failed', /项异常/], ['focus-waiting', /项等你处理/]]) {
      await click(page, view, label);
      await page.waitForTimeout(700);
      await shoot(page, report, view, name);
      await click(page, view, label);
      await page.waitForTimeout(400);
    }
  } catch (error) {
    report.check(view, '流程', false, String(error?.message ?? error).slice(0, 2000));
    if (page) await shoot(page, report, view, 'error').catch(() => {});
  } finally {
    await page?.context().close().catch(() => {});
  }
}

// 改版面時不必每次重灌：`--serve` 只灌資料並掛著（把位址寫進 <out>/live.json，最多半小時，刪掉該檔即結束），
// 另外以 `--attach <live.json>` 連上去截圖；網頁版重新建置後直接再跑一次即可。
const attached = attachAt >= 0 ? JSON.parse(fs.readFileSync(process.argv[attachAt + 1], 'utf8')) : null;
const serve = process.argv.includes('--serve');

try {
  let target = attached;
  let ids = attached?.ids;
  if (!attached) {
    const seeded = await seed();
    ids = seeded.ids;
    target = { url: backend.url, token: backend.token, teamId: seeded.teamId };
    const data = await detail(seeded.teamId);
    fs.mkdirSync(opts.out, { recursive: true });
    fs.writeFileSync(path.join(opts.out, 'team.json'), JSON.stringify(data, null, 1));
    report.check('', '动态有 40 则以上', data.events.length >= 40, data.events.length);
    if (serve) {
      const file = path.join(opts.out, 'live.json');
      const live = { url: backend.url, token: backend.token, teamId: seeded.teamId, ids };
      fs.writeFileSync(file, JSON.stringify(live), { mode: 0o600 });
      console.log('已就緒');
      const until = Date.now() + 30 * 60 * 1000;
      while (Date.now() < until && fs.existsSync(file)) await sleep(1000);
      fs.rmSync(file, { force: true });
    }
  }
  if (!serve) {
    const { chromium } = loadPlaywright();
    browser = await chromium.launch();
    if (process.argv.includes('--long')) for (const view of opts.views) await long(browser, target, view, ids, target.teamId);
    else if (acting) for (const view of opts.views.slice(0, 1)) await act(browser, target, view, ids, target.teamId);
    else await Promise.all(opts.views.map((view) => tour(browser, target, view, ids)));
  }
} catch (error) {
  report.check('', '執行', false, String(error?.stack ?? error).slice(0, 2000));
  for (const line of backend?.cliLog().slice(-6) ?? []) console.log('假 CLI 收到：', line.session, line.text?.slice(0, 300));
} finally {
  await browser?.close().catch(() => {});
  if (backend) {
    await backend.stop().catch(() => {});
    await sleep(500);
    const left = backend.leftovers();
    report.check('', '收尾：測試後端與假的 CLI 都已結束', left.length === 0, left.join('；'));
    backend.cleanup();
  }
  if (!opts.keep) fs.rmSync(root, { recursive: true, force: true });
  report.write();
  console.log(`檢查 ${report.checks.length} 項，失敗 ${report.failed} 項；報告在 ${report.dir}`);
}
process.exitCode = report.failed ? 1 : 0;
