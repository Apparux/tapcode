#!/usr/bin/env node
// 验收设置 → Agent →「任务清单」开关（电脑 1280×860／手机 390×844 × 浅色／深色）与启动时实际带上的设定：
// 1. Claude Code 的设置页「运行与维护」有「任务清单」开关，默认关闭并写明原因；点了以后说明换成「已开启」。
// 2. 打开后新开的会话：Claude Code 带环境变量 CLAUDE_CODE_ENABLE_TODO_TOOLS=1，Codex 带 -c tools.update_plan.enabled=true；
//    关闭时两者都不带。从 /proc 读假 CLI 的程序（照环境变量 TAP_CODE_SESSION 找）。
// 用法：node scripts/preview/settings-task-tools.mjs --server <tap-code-server> --app app/build/web --out <目录>
import fs from 'node:fs';
import { click, openSettings, run, until, waitText } from './kit.mjs';

/// 这个会话的假 CLI 程序：参数与环境变量（只看 Linux 的 /proc）。
function fakeCli(session) {
  for (const pid of fs.readdirSync('/proc').filter((name) => /^\d+$/.test(name))) {
    let env;
    let argv;
    try {
      env = fs.readFileSync(`/proc/${pid}/environ`, 'utf8').split('\0');
      argv = fs.readFileSync(`/proc/${pid}/cmdline`, 'utf8').split('\0').filter(Boolean);
    } catch {
      continue;
    }
    if (!env.includes(`TAP_CODE_SESSION=${session}`)) continue;
    if (!argv.some((arg) => arg.endsWith('fake-cli.mjs'))) continue;
    return { argv, env };
  }
  return null;
}

async function launched(backend, agent) {
  const session = await backend.startSession({ agent });
  const cli = await until(
    `找到会话 ${session.id} 的假 CLI 程序`,
    async () => fakeCli(session.id),
    15000,
  );
  await backend.api('POST', `/sessions/${session.id}/terminate`).catch(() => {});
  return cli;
}

await run(async ({ backend, eachView, report }) => {
  await eachView(async ({ page, view, shoot, check }) => {
    await backend.api('PUT', '/agents/claude/task-tools', { enabled: false });
    await openSettings(page, view, 'Agent');
    await click(page, view, 'Claude Code 的设置');
    await waitText(page, '运行与维护', { timeout: 20000 });
    await waitText(page, '默认关闭。Claude Code 用 Claude 5 系列模型时默认不提供任务清单工具', {
      timeout: 10000,
    });
    check('「任务清单」默认关闭，说明写明原因', true);
    // 电脑版的设置是浮在中间的窗口：读屏节点的位置不随窗口裁切，先把面板滚到底，
    // 免得点在窗口外的遮罩上把设置关掉。
    await page.mouse.move(view.width / 2, view.height / 2);
    await page.mouse.wheel(0, 1600);
    await page.waitForTimeout(500);
    await click(page, view, '任务清单', { exact: true });
    await waitText(page, '已开启。启动时加上环境变量 CLAUDE_CODE_ENABLE_TODO_TOOLS=1', {
      timeout: 10000,
    });
    const agent = await backend
      .api('GET', '/info')
      .then((info) => info.agents.find((item) => item.id === 'claude'));
    check('点了以后后端存成开启', agent?.taskTools === true, `taskTools=${agent?.taskTools}`);
    await page.waitForTimeout(400);
    await shoot('1-task-tools-on');
  });

  // 启动时实际带上的设定：开启与关闭各开一个会话对照。
  const has = (cli, name) => cli.env.some((item) => item.startsWith(`${name}=`));
  for (const enabled of [true, false]) {
    for (const agent of ['claude', 'codex']) {
      await backend.api('PUT', `/agents/${agent}/task-tools`, { enabled });
    }
    const claude = await launched(backend, 'claude');
    const codex = await launched(backend, 'codex');
    const flag = codex.argv.findIndex((arg) => arg === 'tools.update_plan.enabled=true');
    if (enabled) {
      report.check(
        '',
        '开启时 Claude Code 带 CLAUDE_CODE_ENABLE_TODO_TOOLS=1',
        claude.env.includes('CLAUDE_CODE_ENABLE_TODO_TOOLS=1'),
        '',
      );
      report.check(
        '',
        '开启时 Codex 带 -c tools.update_plan.enabled=true',
        flag > 0 && codex.argv[flag - 1] === '-c',
        codex.argv.slice(2).join(' '),
      );
    } else {
      report.check(
        '',
        '关闭时 Claude Code 不带这个环境变量',
        !has(claude, 'CLAUDE_CODE_ENABLE_TODO_TOOLS'),
        '',
      );
      report.check(
        '',
        '关闭时 Codex 不带 update_plan 的设定',
        flag < 0,
        codex.argv.slice(2).join(' '),
      );
    }
  }
});
