#!/usr/bin/env node
// 验收 Antigravity 切换模型：
// 1. 手机浅色（390×844）：忙碌中切换模型后，既有提示条写明目标并保留「取消」；
// 2. 电脑深色（1280×860）：空闲中切换模型且带入 CLI 实际回报过的 display_name，核对成功后提示「已切换到 …」。
import { click, find, run, sleep, until, waitText } from './kit.mjs';

await run(async ({ backend, eachView }) => {
  // 先开一个带新版 display_name 的临时会话，读一次 transcript 让后端通过 statusLine 被动采集「Gemini Neon (High)」的 observedAt。
  const seed = await backend.startSession({ agent: 'agy', args: ['--model', 'Gemini Neon (High)'] });
  await until('seed 会话空闲就绪', async () => (await backend.live(seed.id))?.cli?.state === 'idle', 20000);
  await until(
    '后端被动采集 Gemini Neon (High) 且带 observedAt',
    async () => {
      await backend.api('GET', `/sessions/${seed.id}/transcript`).catch(() => null);
      const res = await backend.api('GET', '/agents/agy/models').catch(() => null);
      const list = Array.isArray(res?.models) ? res.models : [];
      return list.some((m) => m.id === 'Gemini Neon (High)' && typeof m.observedAt === 'number' && m.observedAt > 0);
    },
    20000,
  );
  await backend.api('POST', `/sessions/${seed.id}/terminate`, {});

  // 忙碌会话：供手机浅色验收「排定中提示条写明目标并保留取消」。
  const busySession = await backend.startSession({ agent: 'agy', args: ['--model', 'Gemini Carbon (High)'] });
  await until('busySession 空闲就绪', async () => (await backend.live(busySession.id))?.cli?.state === 'idle', 20000);
  await backend.api('POST', `/sessions/${busySession.id}/queue`, { text: '一直工作：检查模型切换排定提示' });
  await until('busySession 进入 busy', async () => (await backend.live(busySession.id))?.cli?.state === 'busy', 20000);

  // 空闲会话：供电脑深色验收「立即重连并核对成功提示已切换到 …」。
  const idleSession = await backend.startSession({ agent: 'agy', args: ['--model', 'Gemini Carbon (High)'] });
  await until('idleSession 空闲就绪', async () => (await backend.live(idleSession.id))?.cli?.state === 'idle', 20000);
  await backend.api('POST', `/sessions/${idleSession.id}/queue`, { text: '先核对当前模型与对话记录' });
  await until(
    'idleSession 完成首轮并绑定对话记录',
    async () => {
      const live = await backend.live(idleSession.id);
      if (live?.cli?.state !== 'idle') return null;
      const tr = await backend.api('GET', `/sessions/${idleSession.id}/transcript`).catch(() => null);
      return tr?.agentSessionId ? tr : null;
    },
    20000,
  );

  await eachView(
    async ({ page, view, shoot, check }) => {
      if (view.id === 'phone-light') {
        await page.goto(`${backend.url}/#/s/${busySession.id}`, { waitUntil: 'domcontentloaded' });
        await waitText(page, '一直工作：检查模型切换排定提示', { timeout: 15000 });
        await click(page, view, (n) => n.role === 'button' && n.label.startsWith('模型：'), { timeout: 10000 });
        await click(page, view, (n) => n.label.includes('Gemini Neon'), { timeout: 10000 });

        await until(
          '排定中提示条出现且带目标与取消按钮',
          async () => {
            const live = await backend.live(busySession.id);
            return live?.reconnect?.pending === true;
          },
          15000,
        );
        // 等待瞬时 toast 淡出，确认持久的 ReconnectNote 提示条本身写明目标并保留「取消」。
        await waitText(page, '当前回合结束后切换到 Gemini Neon (High)', { timeout: 10000 });
        await sleep(3200);
        const pendingBanner = await find(page, (n) => n.label.includes('当前回合结束后切换到 Gemini Neon (High)'), {
          timeout: 10000,
        });
        const cancelBtn = await find(page, (n) => n.role === 'button' && n.label === '取消', { timeout: 10000 });
        const live = await backend.live(busySession.id);
        check(
          '忙碌时送出实际回报过的 Gemini Neon (High) 并在提示条写明目标',
          Boolean(pendingBanner && cancelBtn && live?.reconnect?.model === 'Gemini Neon (High)'),
          `reconnect=${JSON.stringify(live?.reconnect)}`,
        );
        await shoot('01-pending');
        return;
      }

      if (view.id === 'desktop-dark') {
        await page.goto(`${backend.url}/#/s/${idleSession.id}`, { waitUntil: 'domcontentloaded' });
        await waitText(page, '已处理：先核对当前模型与对话记录', { timeout: 15000 });
        await click(page, view, (n) => n.role === 'button' && n.label.startsWith('模型：'), { timeout: 10000 });
        await click(page, view, (n) => n.label.includes('Gemini Neon'), { timeout: 10000 });

        await waitText(page, '已切换到 Gemini Neon (High)', { timeout: 25000 });
        const okFlash = await find(page, (n) => n.label.includes('已切换到 Gemini Neon (High)'), { timeout: 10000 });
        const all = await backend.sessions();
        const replaced = all.find((s) => s.replaces === idleSession.id);
        check(
          '空闲切换立即重连、参数带 Gemini Neon (High) 并显示成功提示',
          Boolean(okFlash && replaced && Array.isArray(replaced.args) && replaced.args.includes('Gemini Neon (High)')),
          `replacedArgs=${JSON.stringify(replaced?.args)}`,
        );
        await shoot('02-succeeded');
      }
    },
    { open: { hash: `#/s/${idleSession.id}` } },
  );
});
