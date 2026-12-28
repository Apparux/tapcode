#!/usr/bin/env node
// 验收「设置 → 插件 → 互动式卡片」的「让以下 Agent 主动输出卡片」（电脑 1280×860／手机 390×844 × 浅色／深色）：
// 1. 插件预先安装，三种 Agent 各一个开关，默认开启；点击后保存，后端存成关闭。
// 2. 不能使用时停用该行并写明原因：未安装、版本不足、Codex 配置已有同名设置。
// 3. 开关开启时，新会话的启动参数只多出说明那一组；关闭、停用插件或不能使用时与原来逐字相同。从 /proc 读假 CLI 的
//    程序（照环境变量 TAP_CODE_SESSION 找）。
// 用法：node scripts/preview/ui-cards-agents.mjs --server <tap-code-server> --app app/build/web --out <目录>
import fs from 'node:fs';
import path from 'node:path';
import { REPO, click, find, nodes, openFresh, openSettings, run, until, waitText } from './kit.mjs';

const NAMES = { claude: 'Claude Code', codex: 'Codex', agy: 'Antigravity' };
const IDS = Object.keys(NAMES);
const SECTION = '让以下 Agent 主动输出卡片';
const TAKEN = 'Codex 配置已设置 developer_instructions，为避免覆盖，不会加入卡片说明';
const OLD = '需要 1.5.32 或更高版本，当前为 1.5.26';

/// 这个会话的假 CLI 收到的参数（只看 Linux 的 /proc）；会话与对话的 ID 每次不同，换成固定的字。
function received(session) {
  for (const pid of fs.readdirSync('/proc').filter((name) => /^\d+$/.test(name))) {
    try {
      const env = fs.readFileSync(`/proc/${pid}/environ`, 'utf8').split('\0');
      if (!env.includes(`TAP_CODE_SESSION=${session}`)) continue;
      const argv = fs.readFileSync(`/proc/${pid}/cmdline`, 'utf8').split('\0').slice(0, -1);
      const at = argv.findIndex((arg) => arg.endsWith('fake-cli.mjs'));
      if (at < 0) continue;
      return argv
        .slice(at + 1)
        .map((arg) => arg.replaceAll(session, '<会话>'))
        .map((arg) => arg.replace(/^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/, '<对话>'));
    } catch {
      continue;
    }
  }
  return null;
}

await run(
  async ({ backend, eachView, report, opts }) => {
    const { bin, codex, data } = backend.dirs;
    const originals = Object.fromEntries(
      IDS.map((id) => [id, fs.readFileSync(path.join(bin, id), 'utf8')]),
    );
    /// 换掉一个假 CLI：没有 `version` 时移除（未安装）。先删再写，执行内核照文件大小与修改时间记着版本。
    const install = (id, version) => {
      const file = path.join(bin, id);
      fs.rmSync(file, { force: true });
      if (!version) return;
      const answer = `case " $* " in *" --version "*) echo "${version}"; exit 0;; esac`;
      fs.writeFileSync(file, originals[id].replace('\n', `\n${answer}\n`), { mode: 0o755 });
    };
    const config = path.join(codex, 'config.toml');
    const usable = () => {
      install('claude', '2.1.354 (Claude Code)');
      install('codex', 'codex-cli 0.179.0');
      install('agy', '1.6.4');
      fs.rmSync(config, { force: true });
    };
    const blocked = () => {
      install('claude');
      install('agy', '1.5.26');
      fs.writeFileSync(config, 'developer_instructions = "示例内容，不应显示"\n');
    };
    const rows = () => backend.api('GET', '/ui-cards/agents');
    const set = (id, enabled) => backend.api('PUT', `/ui-cards/agents/${id}`, { enabled });
    const setAll = async (enabled) => {
      for (const id of IDS) await set(id, enabled);
    };

    // 还没有任何设置时的默认值。
    usable();
    const plugin = (await backend.api('GET', '/plugins')).plugins.find(
      (item) => item.manifest.id === 'ui-cards',
    );
    report.check('', '插件预先安装并启用', plugin.installed && plugin.enabled && plugin.supported);
    const initial = await rows();
    report.check(
      '',
      '三种 Agent 都可以使用，默认开启',
      initial.length === 3 && initial.every((item) => item.enabled && !item.problem),
      JSON.stringify(initial),
    );

    const openPage = async (page, view) => {
      // 电脑版重新打开设置时停在上次的插件页，路径上也有「插件」：只点左栏的按钮。
      await openSettings(page, view);
      await click(page, view, '插件', { role: 'button', exact: !view.mobile });
      await page.waitForTimeout(600);
      await waitText(page, '插件市场');
      await click(page, view, '互动式卡片');
      await waitText(page, SECTION);
      await page.waitForTimeout(400);
    };
    const row = (id) => (node) => node.role === 'switch' && node.label.includes(NAMES[id]);

    await eachView(async ({ page, view, shoot, check }) => {
      usable();
      await setAll(true);
      await openPage(page, view);
      const shown = await nodes(page);
      check(
        '页面上有三个可以点击的开关',
        IDS.every((id) => shown.some((node) => row(id)(node) && !node.disabled)),
      );
      await shoot('1-all-on');

      // 「已保存」与「撤销」只显示几秒：点击后立即等「撤销」出现（读屏节点里不一定有「已保存」这几个字，照截图看），
      // 最后一次随即截图，再核对后端。
      for (const id of ['claude', 'codex']) {
        await click(page, view, row(id));
        await find(page, '撤销', { role: 'button', exact: true });
        if (id === 'codex') await shoot('2-two-off');
        await until(
          `${NAMES[id]} 已保存为关闭`,
          async () => (await rows()).find((item) => item.id === id)?.enabled === false,
        );
      }
      check('点击后保存，后端存成关闭；没有点击的保持开启', (await rows()).at(-1).enabled === true);

      blocked();
      await openFresh(page, backend, view, '');
      await openPage(page, view);
      for (const reason of ['未安装', OLD, TAKEN]) await waitText(page, reason);
      check('三种原因都写明', true);
      const body = (await nodes(page)).map((node) => node.label).join('\n');
      check('不显示 Codex 配置里的内容', !body.includes('示例内容'));
      const before = JSON.stringify(await rows());
      for (const id of IDS) {
        await click(page, view, row(id), { allowDisabled: true });
      }
      check('停用的开关点击后没有变化', JSON.stringify(await rows()) === before);
      await shoot('3-unavailable');
    });

    // 启动参数：真的执行内核加假 CLI。
    const launch = async (id) => {
      const session = await backend.startSession({ agent: id });
      const args = await until(
        `找到会话 ${session.id} 的假 CLI 程序`,
        async () => received(session.id),
        15000,
      );
      await backend.api('POST', `/sessions/${session.id}/terminate`).catch(() => {});
      return args;
    };
    const flags = { claude: '--plugin-dir', codex: '-c', agy: '--add-dir' };
    const evidence = [];
    usable();
    await setAll(false);
    for (const id of IDS) {
      const off = await launch(id);
      await set(id, true);
      const on = await launch(id);
      const folder = path.join(fs.realpathSync(data), 'agent-guides/ui-cards', id);
      const at = on.findIndex((arg) => arg.includes(folder));
      const rest = on.filter((_, index) => index !== at && index !== at - 1);
      report.check(
        '',
        `${NAMES[id]}：开启时只多出 ${flags[id]} 与说明的位置`,
        at > 0 && on[at - 1] === flags[id] && JSON.stringify(rest) === JSON.stringify(off),
        on[at],
      );
      await backend.api('PATCH', '/plugins/ui-cards', { enabled: false });
      const paused = await launch(id);
      await backend.api('PATCH', '/plugins/ui-cards', { enabled: true });
      await set(id, false);
      const again = await launch(id);
      report.check(
        '',
        `${NAMES[id]}：停用插件、关闭开关时参数逐字不变`,
        [paused, again].every((args) => JSON.stringify(args) === JSON.stringify(off)),
      );
      evidence.push({ cli: id, off, on });
    }
    const shown = JSON.stringify(evidence, null, 1).replaceAll(backend.root, '<暂存目录>');
    fs.writeFileSync(path.join(opts.out, 'launch-args.json'), `${shown}\n`);
  },
  { env: { TAP_CODE_PLUGINS_DIR: path.join(REPO, 'plugins') } },
);
