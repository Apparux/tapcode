#!/usr/bin/env node
// 共享副本的一鍵更新與推送預覽（電腦 1280×860／手機 390×844 × 淺色／深色），接兩台真的測試後端：
// B（kit 開的那台，頁面連它，背景檢查縮短為 INTERVAL 秒）與 A（這裡另開的第二台，共享資料夾給 B）。每種畫面另建一個共享與副本：
// 1. 會話：A 改檔、B 背景檢查一輪後，輸入卡上方與右側欄「Git」出現「「A」上的共享文件夹有新版本」；這時 A 的影子倉庫
//    沒有多出提交、B 的檔也沒變；按「更新」之後 A 才快照、B 才更新。
// 2. 副本頁：本地狀態、更新到最新（成功、已是最新、本地改動與更新重疊的 dirty）、推送本地改动（提交說明、已寫回）。
// 3. 已分叉（B 有未推送的提交、A 又有新版本）：副本頁不給更新與推送、給「打开会话」；會話提示與「Git」寫要先合併。
// 4. 寫回衝突：A 的 git 包一層閘門，B 推送的 receive-pack 結束後先停住，這時改 A 的同一個檔再放行，B 收到 conflict。
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { click, fill, find, openApp, openSettings, replicaRow, run, startBackend, until, waitText } from './kit.mjs';

const A_NAME = 'dev-linux';
const B_NAME = '笔记本';
const INTERVAL = 4;
const HINT = `「${A_NAME}」上的共享文件夹有新版本`;
const CONFIRM = '提交全部修改并推送';
const DIVERGED = '本地与来源各有新的提交，无法直接更新或推送。请在会话中合并（例如执行 git pull --rebase）后再推送。';

/// 節點所在捲動區的可見範圍（上下緣）：往上找有裁切的祖先，取交集（與 pool-invite.mjs 相同）。
async function clipOf(page, node) {
  return page.evaluate(({ x, y }) => {
    const box = { top: 0, bottom: innerHeight };
    const hits = [...document.querySelectorAll('flt-semantics')].filter((el) => {
      const r = el.getBoundingClientRect();
      return Math.abs(r.left + r.width / 2 - x) < 0.5 && Math.abs(r.top + r.height / 2 - y) < 0.5;
    });
    for (let el = hits.at(-1)?.parentElement; el; el = el.parentElement) {
      const style = getComputedStyle(el);
      if (style.overflowY === 'visible' && style.overflowX === 'visible') continue;
      const r = el.getBoundingClientRect();
      box.top = Math.max(box.top, r.top);
      box.bottom = Math.min(box.bottom, r.bottom);
    }
    return box;
  }, { x: node.x, y: node.y });
}

/// 把節點捲進所在捲動區的可見範圍；給了 [at]（0 是上緣、0.5 是正中）時捲到那附近（截圖用）。
async function scrollInto(page, target, { at, timeout = 10000, ...match } = {}) {
  await find(page, target, { timeout, ...match });
  for (let i = 0; i < 16; i++) {
    const node = await find(page, target, { timeout: 2000, ...match });
    const clip = await clipOf(page, node);
    const visible = node.y >= clip.top + 8 && node.y <= clip.bottom - 8;
    const want = clip.top + (clip.bottom - clip.top) * (at ?? 0.5);
    const edge = at !== undefined && at < 0.5 ? node.top : node.y;
    if (visible && (at === undefined || Math.abs(edge - want) <= 48)) return node;
    await page.mouse.move(node.x, (clip.top + clip.bottom) / 2);
    await page.mouse.wheel(0, Math.max(-600, Math.min(600, edge - want)));
    await page.waitForTimeout(500);
    const after = await find(page, target, { timeout: 2000, ...match });
    if (Math.abs(after.y - node.y) < 1 && after.y >= clip.top + 8 && after.y <= clip.bottom - 8) return after;
  }
  throw new Error(`捲動 16 次後「${String(target)}」仍在可見範圍外`);
}

/// 點擊對話框裡的節點：先捲進所在捲動區的可見範圍，等位置不再變動（重讀時上方的提示可能出現或收起）再點。
async function tap(page, view, target, match = {}) {
  let node = await scrollInto(page, target, match);
  for (let i = 0; i < 10; i++) {
    await page.waitForTimeout(300);
    const again = await find(page, target, { timeout: 2000, ...match });
    const still = Math.abs(again.x - node.x) < 1 && Math.abs(again.y - node.y) < 1;
    node = again;
    if (still) break;
  }
  if (node.y > view.height) throw new Error(`「${String(target)}」在視窗外，已中止點擊`);
  if (node.disabled) throw new Error(`「${String(target)}」是停用的，沒有點`);
  await page.mouse.click(node.x, node.y);
  await page.waitForTimeout(350);
  return node;
}

const has = (page, target, match = {}) => find(page, target, { timeout: 2500, ...match }).then(
  () => true,
  () => false,
);

// 腳本自己跑的 git（B 副本裡的本地提交、A 影子倉庫的提交數）：不讀外層的 git 設定與環境。
const gitEnv = Object.fromEntries(Object.entries(process.env).filter(([key]) => !/^(GIT_|TAP_CODE)/.test(key)));
Object.assign(gitEnv, { GIT_CONFIG_GLOBAL: '/dev/null', GIT_CONFIG_NOSYSTEM: '1' });
const git = (dir, ...args) =>
  execFileSync('git', ['-C', dir, '-c', 'user.name=preview', '-c', 'user.email=preview@example.com', ...args], {
    encoding: 'utf8',
    env: gitEnv,
  }).trim();

await run(
  async ({ backend: b, browser, report, opts, eachView }) => {
    const a = await startBackend({ server: opts.server, app: opts.app, keep: opts.keep });
    try {
      await a.api('PUT', '/system/identity', { name: A_NAME });
      await b.api('PUT', '/system/identity', { name: B_NAME });
      const bId = (await b.api('GET', '/info')).backendId;

      // A 的 git 包一層閘門（A 每次都照 PATH 找 git）：有 flag 時 receive-pack 跑完先停在 gate，等腳本改完 A 的檔才放行。
      const gate = path.join(a.root, 'gate');
      const realGit = execFileSync('sh', ['-c', 'command -v git'], { encoding: 'utf8' }).trim();
      fs.writeFileSync(
        path.join(a.dirs.bin, 'git'),
        `#!/bin/sh\ncase " $* " in *' receive-pack '*) hit=1 ;; esac\nif [ -n "$hit" ] && [ -f '${gate}.flag' ]; then\n  '${realGit}' "$@"; rc=$?\n  : > '${gate}.seen'\n` +
          `  while [ -f '${gate}' ]; do sleep 0.05; done\n  exit $rc\nfi\nexec '${realGit}' "$@"\n`,
        { mode: 0o755 },
      );

      // B 以 A 的訪問凭据添加 A：後端換成獨立裝置，A 自動登記 B。
      const server = await b.api('POST', '/servers', { url: a.url, token: a.token });
      report.check('', 'B 已連上 A', server.state === 'online', server.state);
      await until(
        'A 登記 B',
        async () => ((await a.api('GET', '/pool/peers')).peers ?? []).some((p) => p.backendId === bId && p.deviceValid),
        30000,
      );

      let current = null;
      const row = async () => (await b.api('GET', '/pool/replicas')).replicas.find((r) => r.id === current.replica.id);
      const waitRow = (what, pred, timeout = 30000) =>
        until(what, async () => {
          const r = await row();
          return pred(r) ? r : null;
        }, timeout);
      const commits = () =>
        Number(
          execFileSync(
            'git',
            ['--git-dir', path.join(a.dirs.data, 'pool/shares', current.share, 'shadow.git'), 'rev-list', '--count', 'main'],
            { encoding: 'utf8', env: gitEnv },
          ).trim(),
        );
      const writeA = (name, text) => fs.writeFileSync(path.join(current.source, name), text);
      const writeB = (name, text) => fs.writeFileSync(path.join(current.replica.path, name), text);
      const readB = (name) => fs.readFileSync(path.join(current.replica.path, name), 'utf8');

      /// 每種畫面：收掉上一種的會話、副本與共享，另建一個共享與副本，開一個在副本裡的會話，造出「來源有新版本」。
      async function setup(view) {
        if (current) {
          await b.api('POST', `/sessions/${current.session.id}/terminate`, {}).catch(() => {});
          await b.api('DELETE', `/pool/replicas/${current.replica.id}`).catch(() => {});
          await a.api('DELETE', `/pool/shares/${current.share}`).catch(() => {});
        }
        const source = path.join(a.root, `share-${view.id}`);
        fs.mkdirSync(source, { recursive: true });
        fs.writeFileSync(path.join(source, 'hello.txt'), 'v1\n');
        fs.writeFileSync(path.join(source, 'notes.md'), '# 笔记\n\n- 第一版\n');
        // 上一種畫面的共享停在寫回衝突時可能刪不掉：同名被佔用時換一個名稱。
        const create = (name) =>
          a.api('POST', '/pool/shares', { path: source, name, excludes: [], peers: [bId], useGitignore: true });
        const share = await create('api-core').catch(() => create(`api-core-${view.id}`));
        await b.api('GET', `/pool/servers/${server.id}/available`);
        const added = await b.api('POST', '/pool/replicas', { serverId: server.id, folderId: share.id });
        const cloned = await b.api('POST', `/pool/replicas/${added.id}/clone`);
        const session = await b.api('POST', '/sessions', { agent: 'claude', replicaId: added.id });
        await until('會話空閒', async () => (await b.live(session.id))?.cli?.state === 'idle', 60000);
        current = { share: share.id, source, replica: { ...added, path: cloned.path ?? added.path }, session };

        // 來源有新版本：A 改檔；B 另有一個未提交的檔（與更新不重疊）。等 B 背景檢查一輪。
        const before = commits();
        writeA('notes.md', '# 笔记\n\n- 第一版\n- A 加了第二条\n');
        writeB('draft.txt', 'B 的草稿\n');
        const seen = await waitRow('B 的背景檢查記下來源有改動', (r) => r?.sourceChanged === true, 30000);
        current.before = before;
        report.check(view, '背景檢查只記下「有新版本」：A 的影子倉庫沒有多出提交', commits() === before, `${before} → ${commits()}`);
        report.check(view, '背景檢查不動 B 的檔', !readB('notes.md').includes('第二条'));
        report.check(view, 'hasUpdate 隨 sourceChanged 為 true', seen.hasUpdate === true);
        return { hash: `#/s/${session.id}` };
      }

      /// 右側欄「Git」：右側欄收著時打開，再切到「Git」。
      async function openGit(page, view) {
        if (!(await has(page, '收起右侧栏', { role: 'button', exact: true }))) {
          await click(page, view, (n) => n.label.includes('右侧栏（详情') && n.role === 'button', { timeout: 15000 });
        }
        await click(page, view, 'Git', { exact: true, timeout: 15000, nth: 0 });
        await page.waitForTimeout(800);
      }

      async function closeGit(page, view) {
        if (view.mobile) await click(page, view, '关闭', { role: 'button', exact: true });
        else await click(page, view, '收起右侧栏', { role: 'button', exact: true });
        await page.waitForTimeout(600);
      }

      /// 副本頁：設定 → 共享文件夹 → 那一列。
      async function openReplica(view) {
        const page = await openApp(browser, b, view);
        // 手機上頁面可能在載入後才自動進入上次的會話，「设置」隨側欄收起：等畫面穩定後再開一次。
        await openSettings(page, view).catch(async () => {
          await page.waitForTimeout(1500);
          await openSettings(page, view);
        });
        await tap(page, view, '共享文件夹', { role: 'button', timeout: 20000 });
        await tap(page, view, replicaRow(), { timeout: 20000 });
        await waitText(page, '同步操作', { timeout: 20000 });
        return page;
      }

      await eachView(
        async ({ page, view, shoot, check }) => {
          // 1. 會話：輸入卡上方與「Git」的提示。
          await waitText(page, HINT, { timeout: 20000 });
          check('會話輸入卡上方提示來源有新版本', true);
          await shoot('session-hint');
          await openGit(page, view);
          await waitText(page, '更新不会覆盖本地未提交的改动');
          check('右側欄「Git」也有提示', true);
          await shoot('git-hint');
          await closeGit(page, view);
          check('按「更新」之前 A 仍沒有多出提交', commits() === current.before);
          await click(page, view, '更新', { role: 'button', exact: true });
          await waitText(page, '已更新到最新，改动 1 个文件', { timeout: 30000 });
          await shoot('session-updated');
          check('按「更新」之後 A 才快照（多一個提交）', commits() === current.before + 1, `${current.before} → ${commits()}`);
          check('按「更新」之後 B 才更新', readB('notes.md').includes('第二条'));
          check('B 未提交的草稿保留', readB('draft.txt') === 'B 的草稿\n');
          await waitText(page, HINT, { gone: true, timeout: 10000 });

          // 2. 副本頁：本地狀態與更新到最新。
          writeA('notes.md', '# 笔记\n\n- 第一版\n- A 加了第二条\n- A 加了第三条\n');
          await waitRow('來源又有改動', (r) => r?.sourceChanged === true);
          const detail = await openReplica(view);
          const snap = (name) =>
            detail.waitForTimeout(500).then(async () => {
              const file = path.join(report.dir, `${name}-${view.id}.png`);
              await detail.screenshot({ path: file });
              report.shots.push(file);
            });
          try {
            await waitText(detail, '本地有 1 个未提交的改动');
            check('本地狀態寫未提交的改動與來源有新版本', await has(detail, '来源有新版本'));
            await scrollInto(detail, '本地状态', { at: 0.15 });
            await snap('replica-update');
            await tap(detail, view, '更新到最新', { role: 'button', exact: true });
            await waitText(detail, '已更新到最新，改动 1 个文件', { timeout: 30000 });
            await scrollInto(detail, '已更新到最新，改动 1 个文件', { at: 0.3 });
            await snap('replica-updated');

            // 3. 已是最新：A 改了又改回，趁下一輪背景檢查之前按下。
            writeA('notes.md', '# 笔记\n\n- 改了又改回\n');
            await waitRow('來源又有改動（改了又改回之前）', (r) => r?.sourceChanged === true);
            await find(detail, '更新到最新', { role: 'button', exact: true, timeout: 10000 });
            writeA('notes.md', '# 笔记\n\n- 第一版\n- A 加了第二条\n- A 加了第三条\n');
            const kept = commits();
            await tap(detail, view, '更新到最新', { role: 'button', exact: true });
            await waitText(detail, '已是最新', { timeout: 30000 });
            check('改了又改回：已是最新，A 沒有多出提交', commits() === kept, `${kept} → ${commits()}`);
            await scrollInto(detail, '已是最新', { at: 0.3 });
            await snap('replica-uptodate');

            // 4. dirty：B 未提交的改動與這次更新重疊。
            writeB('hello.txt', 'B 本地改的\n');
            writeA('hello.txt', 'A 改的\n');
            await waitRow('A 改了 hello.txt', (r) => r?.sourceChanged === true);
            await tap(detail, view, '更新到最新', { role: 'button', exact: true });
            await waitText(detail, '无法更新到最新', { timeout: 30000 });
            check('dirty 給「打开会话」', await has(detail, '打开会话', { role: 'button', exact: true }));
            check('dirty 寫處理說明', await has(detail, '请在该副本的会话或右侧栏「Git」中提交或暂存本地改动后再更新。'));
            check('dirty 時本地的檔不變', readB('hello.txt') === 'B 本地改的\n');
            await scrollInto(detail, '无法更新到最新', { at: 0.25 });
            await snap('replica-dirty');
            git(current.replica.path, 'checkout', '--', 'hello.txt');
            await tap(detail, view, '更新到最新', { role: 'button', exact: true });
            await waitText(detail, '已更新到最新', { timeout: 30000 });

            // 5. 推送本地改动：確認要提交的檔、填提交說明，未提交的草稿先提交，已寫回。
            await waitText(detail, '推送本地改动', { timeout: 15000 });
            await tap(detail, view, '推送本地改动', { role: 'button', exact: true });
            await find(detail, CONFIRM, { role: 'button', exact: true, timeout: 20000 });
            await fill(detail, view, '提交说明（可留空）', '整理草稿');
            await snap('replica-push-form');
            await click(detail, view, CONFIRM, { role: 'button', exact: true });
            await waitText(detail, `已推送并写回「${A_NAME}」`, { timeout: 60000 });
            check('A 的目錄收到草稿', fs.existsSync(path.join(current.source, 'draft.txt')));
            check('提交說明照填的寫', git(current.replica.path, 'log', '-1', '--format=%s') === '整理草稿');
            await scrollInto(detail, `已推送并写回「${A_NAME}」`, { at: 0.3 });
            await snap('replica-pushed');

            // 6. 已分叉：B 有未推送的提交，A 又有新版本。
            writeB('local.txt', 'B 的本地提交\n');
            git(current.replica.path, 'add', 'local.txt');
            git(current.replica.path, 'commit', '-q', '-m', 'B 的本地提交');
            writeA('notes.md', '# 笔记\n\n- A 又改了\n');
            await waitRow('已分叉', (r) => r?.sourceChanged === true && r?.local?.ahead === 1);
            await waitText(detail, DIVERGED, { timeout: 15000 });
            check('已分叉時不給「更新到最新」', !(await has(detail, '更新到最新', { role: 'button', exact: true })));
            check('已分叉時不給「推送本地改动」', !(await has(detail, '推送本地改动', { role: 'button', exact: true })));
            check('已分叉時給「打开会话」', await has(detail, '打开会话', { role: 'button', exact: true }));
            check(
              '來源又有新版本時收起剛才的「已推送并写回」',
              !(await has(detail, (n) => n.label.includes(`已推送并写回「${A_NAME}」`), { nth: 0 })),
            );
            await scrollInto(detail, '在该副本的会话中合并来源的新提交，完成后可在本页推送本地改动。', { at: 0.5 });
            await snap('replica-diverged');

            const chat = await openApp(browser, b, view, { hash: `#/s/${current.session.id}` });
            try {
              await waitText(chat, `${HINT}。${DIVERGED}`, { timeout: 20000 });
              check('會話提示寫要先合併、不給「更新」', !(await has(chat, '更新', { role: 'button', exact: true })));
              check('會話提示給「在「Git」中处理」', await has(chat, '在「Git」中处理', { role: 'button', exact: true }));
              await chat.screenshot({ path: path.join(report.dir, `session-diverged-${view.id}.png`) });
              report.shots.push(path.join(report.dir, `session-diverged-${view.id}.png`));
              await click(chat, view, '在「Git」中处理', { role: 'button', exact: true });
              await chat.waitForTimeout(900);
              check('「在「Git」中处理」打開右側欄「Git」', await has(chat, '查看同步详情', { role: 'button', exact: true }));
              await chat.screenshot({ path: path.join(report.dir, `git-diverged-${view.id}.png`) });
              report.shots.push(path.join(report.dir, `git-diverged-${view.id}.png`));
            } finally {
              await chat.context().close().catch(() => {});
            }

            // 收掉分叉（丟掉本地提交、更新到最新），B 再改 hello.txt 準備推送。
            git(current.replica.path, 'reset', '-q', '--hard', 'HEAD~1');
            writeB('hello.txt', 'B 的版本\n');
            await b.api('POST', `/pool/replicas/${current.replica.id}/update`, {});
            await waitRow('收掉分叉', (r) => r?.local?.ahead === 0 && r?.hasUpdate === false);

            // 7. 寫回衝突：receive-pack 結束後停住，改 A 的同一個檔再放行。
            await waitText(detail, '推送本地改动', { timeout: 15000 });
            for (const name of ['gate', 'gate.seen']) fs.rmSync(path.join(a.root, name), { force: true });
            fs.writeFileSync(`${gate}.flag`, '');
            fs.writeFileSync(gate, '');
            try {
              await tap(detail, view, '推送本地改动', { role: 'button', exact: true });
              await click(detail, view, CONFIRM, { role: 'button', exact: true, timeout: 20000 });
              await waitText(detail, '正在推送…', { timeout: 10000 });
              await scrollInto(detail, '正在推送…', { at: 0.5 });
              await snap('replica-pushing');
              await until('A 收下推送、停在閘門', async () => fs.existsSync(`${gate}.seen`), 60000);
              writeA('hello.txt', 'A 在写回前又改了\n');
            } finally {
              fs.rmSync(gate, { force: true });
              fs.rmSync(`${gate}.flag`, { force: true });
            }
            // 背景的核心池事件可能先讓「最近推送」寫衝突，推送的回應稍後才到：等結果橫幅（標題接正文）出現。
            const banner = await find(detail, (n) => n.label.startsWith(`「${A_NAME}」有待处理的写回冲突\n`), {
              timeout: 60000,
            });
            check('寫回衝突沿用前往 A 處理的說明', banner.label.includes(`请前往「${A_NAME}」处理冲突`));
            check('A 的檔保留 A 的版本', fs.readFileSync(path.join(current.source, 'hello.txt'), 'utf8') === 'A 在写回前又改了\n');
            // 「最近推送」的膠囊也寫這一句：照結果橫幅（標題接正文）捲過去。
            await scrollInto(detail, (n) => n.label.startsWith(`「${A_NAME}」有待处理的写回冲突\n`), { at: 0.3 });
            await snap('replica-conflict');
          } catch (err) {
            // 流程中斷時另存副本頁的畫面（kit 的 error 截圖是會話那一頁）。
            await snap('error-detail').catch(() => {});
            throw err;
          } finally {
            await detail.context().close().catch(() => {});
          }
        },
        { open: setup },
      );
      if (current) await b.api('POST', `/sessions/${current.session.id}/terminate`, {}).catch(() => {});
    } finally {
      await a.stop().catch(() => {});
      const left = a.leftovers();
      report.check('', '收尾：A 測試後端已結束', left.length === 0, left.join('；'));
      a.cleanup();
    }
  },
  { env: { TAP_CODE_POOL_FETCH_INTERVAL_SECS: String(INTERVAL) } },
);
