// 經中轉與直連同時打開同一個會話：輸入權與「设备」兩端要一致。兩台測試後端：B 是會話所在的那台，A 是中轉（B 用配對碼
// 加進 A 的「服务器」）。電腦頁直連 B，手機頁開 A 的網頁版，經 A 打開 B 的會話。淺色、深色各跑一輪：
// 1. 電腦頁先拿到輸入權；手機頁要看到「输入权属于其他设备」，兩端的「设备」都有對方，經中轉的寫「经…中转」。
// 2. 手機頁「切换到这台」；電腦頁要看到「输入权属于其他设备」，電腦頁打的字送不進 CLI。
// 用法見 scripts/preview/README.md（--server、--app、--out）；畫面照 --views 的 desktop-* 與 phone-* 配成一對。
import fs from 'node:fs';
import path from 'node:path';
import { click, fill, find, normalize, nodes, openApp, run, shoot, sleep, startBackend, takeInputHere, until, waitText } from './kit.mjs';

const has = async (page, text) => (await nodes(page)).some((node) => normalize(node.label).includes(text));
/// 輸入權在別台：輸入卡上寫「输入权属于其他设备」、有「切换到这台」。
const away = async (page) => (await has(page, '输入权属于其他设备')) && (await has(page, '切换到这台'));

/// 會話的「设备」（電腦版狀態列的設備鈕、手機的「更多 → 设备」）裡列的每一行的字。
async function deviceTexts(page, view) {
  // 電腦版狀態列放得下時是一顆設備鈕（「…，查看设备」），放不下或手機時收在「更多状态」裡。
  // 設備鈕的讀屏標籤是「2 台设备连接此会话，…，查看设备」。
  const direct = view.mobile
    ? null
    : (await nodes(page)).find((node) => node.role === 'button' && /台设备连接此会话.*查看设备$/.test(normalize(node.label)));
  if (direct) {
    await page.mouse.click(direct.x, direct.y);
  } else {
    await click(page, view, '更多状态', { role: 'button' });
    await sleep(800);
    await click(page, view, (node) => {
      const label = normalize(node.label);
      // 「更多状态」裡設備那一列：「设备 2 台 · …」。
      return /^设备 \d+ 台/.test(label);
    }, { role: 'button' });
  }
  // 清單打開時讀屏樹裡有「连接此会话的设备」與自己那一行的「这个页面」（幾行可能併成同一個節點）。
  const text = await until(
    '「设备」清單打開',
    async () => {
      const all = (await nodes(page)).map((node) => normalize(node.label)).join('｜');
      return all.includes('连接此会话的设备') && all.includes('这个页面') ? all : null;
    },
    15000,
  );
  return text.slice(text.indexOf('连接此会话的设备'));
}

async function closePopover(page) {
  await page.keyboard.press('Escape');
  await sleep(400);
}

/// 在輸入卡打一句、按「发送」（手機上 Enter 是換行）。沒有輸入權時輸入卡點不到，字打不進去。
async function sendText(page, view, text) {
  await fill(page, view, '会话输入', text).catch(() => {});
  const send = (await nodes(page)).find((node) => node.role === 'button' && normalize(node.label) === '发送');
  if (send && !send.disabled) await page.mouse.click(send.x, send.y);
  await sleep(1500);
}

await run(async ({ backend: remote, browser, report, opts }) => {
  // A：中轉。測試後端由 run 收掉 B；A 自己收。
  const relay = await startBackend({ server: opts.server, app: opts.app, bridge: opts.bridge, keep: opts.keep });
  try {
    const opened = await remote.api('POST', '/pairings', { by: '预览' });
    const added = await relay.api('POST', '/servers', { url: `${remote.url}/`, code: opened.short });
    await until('B 看到 A 的認領', async () => (await remote.api('GET', `/pairings/${opened.id}`))?.claim);
    const claim = (await remote.api('GET', `/pairings/${opened.id}`)).claim;
    await remote.api('POST', `/pairings/${opened.id}/approve`, { name: claim.name, validDays: null });
    await until('A 領到 B 的憑據', async () => !(await relay.api('GET', `/servers/${added.id}`)).pairing);
    await relay.api('PATCH', `/servers/${added.id}`, { name: '构建机' });
    const session = await remote.startSession({ agent: 'claude' });
    const hash = `#/s/${session.id}`;

    for (const dark of [false, true]) {
      const desk = opts.views.find((view) => !view.mobile && view.dark === dark);
      const phone = opts.views.find((view) => view.mobile && view.dark === dark);
      if (!desk || !phone) continue;
      const scheme = dark ? 'dark' : 'light';
      const check = (view, name, ok, detail) => report.check(view, name, ok, detail);
      let deskPage = null;
      let phonePage = null;
      try {
        deskPage = await openApp(browser, remote, desk, { hash, takeInput: true });
        await sleep(1500);
        phonePage = await openApp(browser, relay, phone, { hash, takeInput: false });
        await sleep(2500);
        check(phone, '經中轉打開：直連的電腦握著輸入權時，輸入卡寫「输入权属于其他设备」', await away(phonePage));
        check(desk, '直連的電腦：輸入權在自己', !(await away(deskPage)));
        await shoot(deskPage, report, desk, `before-${scheme}`);
        await shoot(phonePage, report, phone, `before-${scheme}`);

        const deskDevices = await deviceTexts(deskPage, desk);
        await shoot(deskPage, report, desk, `devices-before-${scheme}`);
        await closePopover(deskPage);
        const phoneDevices = await deviceTexts(phonePage, phone);
        await shoot(phonePage, report, phone, `devices-before-${scheme}`);
        await closePopover(phonePage);
        check(desk, '直連的「设备」有經中轉的手機，寫經哪台中轉', /经 .+ 中转/.test(deskDevices), deskDevices.slice(0, 400));
        check(phone, '經中轉的「设备」有直連的電腦', phoneDevices.includes('仅可查看') || phoneDevices.includes('正在输入'), phoneDevices.slice(0, 400));

        // 手機切到這台：電腦那頭要收到「另一台设备正在输入」。
        await takeInputHere(phonePage, phone);
        await sleep(2000);
        check(phone, '經中轉的手機拿到輸入權', !(await away(phonePage)));
        check(desk, '直連的電腦收到輸入權在別台（「输入权属于其他设备」）', await away(deskPage));
        await shoot(deskPage, report, desk, `after-${scheme}`);
        await shoot(phonePage, report, phone, `after-${scheme}`);

        // 經中轉送出、待發送佇列照輸入權核對由 server/tests/servers.rs 的整合測試涵蓋（手機畫面在 Playwright 裡打不進字）。
        const deskBefore = remote.cliLog().length;
        await sendText(deskPage, desk, `直连抢着发送-${scheme}`).catch(() => {});
        const leaked = remote.cliLog().slice(deskBefore).map((entry) => entry.text);
        check(desk, '直連的電腦沒有輸入權時，打的字沒有送進 CLI', !leaked.some((text) => String(text).includes('直连抢着发送')), leaked.join('｜'));
        await shoot(deskPage, report, desk, `after-typed-${scheme}`);
      } catch (error) {
        check(desk, `流程（${scheme}）`, false, String(error?.message ?? error).slice(0, 2000));
        if (deskPage) await shoot(deskPage, report, desk, `error-${scheme}`).catch(() => {});
        if (phonePage) await shoot(phonePage, report, phone, `error-${scheme}`).catch(() => {});
      } finally {
        await deskPage?.context().close().catch(() => {});
        await phonePage?.context().close().catch(() => {});
      }
    }

    // 統籌頁按成員啟動信任：成員會話停在資料夾信任且由直連電腦握著輸入權時，經中轉的統籌頁按「信任此文件夹」應放行並解除等待。
    const deskLight = opts.views.find((view) => !view.mobile && !view.dark) ?? opts.views[0];
    const phoneLight = opts.views.find((view) => view.mobile && !view.dark) ?? opts.views[0];
    if (deskLight && phoneLight) {
      const check = (view, name, ok, detail) => report.check(view, name, ok, detail);
      let memberDeskPage = null;
      let leaderPhonePage = null;
      try {
        const { team, teamId, leaderId } = await remote.createTeam({ name: '信任预览团队', members: ['后端开发'] });
        const member = team.members.find((m) => m.role !== 'leader');
        fs.writeFileSync(path.join(remote.dirs.claude, 'trust-once'), '1');
        const woke = await remote.api('POST', `/teams/${teamId}/members/${encodeURIComponent(member.sessionId)}/wake`, {});
        const memberId = woke.sessionId ?? member.sessionId;
        await until('成員停在資料夾信任畫面', async () => (await remote.live(memberId))?.cli?.prompt === 'trust', 30000);

        memberDeskPage = await openApp(browser, remote, deskLight, { hash: `#/s/${memberId}`, takeInput: true });
        await sleep(1200);
        leaderPhonePage = await openApp(browser, relay, phoneLight, { hash: `#/s/${leaderId}`, takeInput: true });
        await waitText(leaderPhonePage, '信任此文件夹', 30000);
        check(phoneLight, '統籌頁看到成員的「信任此文件夹」按鈕（成員會話由直連電腦握著輸入權）', true);
        await shoot(leaderPhonePage, report, phoneLight, 'team-trust-before');

        await click(leaderPhonePage, phoneLight, '信任此文件夹', { role: 'button' });
        const cleared = await until(
          '成員信任畫面解除並進入空閒',
          async () => {
            const snap = await remote.live(memberId);
            return snap?.cli?.state === 'idle' && !snap?.cli?.prompt ? snap : null;
          },
          20000,
        ).then(() => true).catch(() => false);
        await sleep(1200);
        check(phoneLight, '統籌頁點「信任此文件夹」不被 409 擋下並解除成員等待', cleared);
        await shoot(leaderPhonePage, report, phoneLight, 'team-trust-after');
      } catch (error) {
        check(phoneLight, '統籌頁按成員信任流程', false, String(error?.message ?? error).slice(0, 2000));
        if (leaderPhonePage) await shoot(leaderPhonePage, report, phoneLight, 'team-trust-error').catch(() => {});
      } finally {
        await memberDeskPage?.context().close().catch(() => {});
        await leaderPhonePage?.context().close().catch(() => {});
      }
    }

    await relay.api('DELETE', `/servers/${added.id}`).catch(() => {});
  } finally {
    await relay.stop().catch(() => {});
    relay.cleanup();
  }
});
