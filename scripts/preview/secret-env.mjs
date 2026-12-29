#!/usr/bin/env node
// 私密寫入 .env 預覽與端對端檢查腳本（接真實測試後端與假 CLI，不攔截請求）：
// 涵蓋電腦（1280×860）與手機（390×844）的淺色、深色四種畫面，驗證：
// 1. 「+」選單打開「私密写入 .env」卡片，邊界說明只顯示一次且無冗長贅句；
// 2. 危險變數名稱（如 LD_PRELOAD）即時拒絕；
// 3. 未忽略檔案顯示 .gitignore 提醒與勾選框，新增鍵寫入後建立 .env（0600）並更新 .gitignore；
// 4. 完成後卡片收起，在聊天輸入框另起一行追加「已写入 … → .env」，不覆蓋既有草稿且不自動送出；
// 5. 切換至既有 .env.local 覆寫已有鍵，保留註解與其他行；
// 6. 手機軟鍵盤彈起（模擬 iOS 視口收縮 300px）時暫時收起聊天輸入框，檔案、名稱、內容與按鈕同時可見；
// 7. 產出總覽拼圖 overview.png。
import fs from 'node:fs';
import path from 'node:path';
import {
  click,
  enableSemantics,
  fill,
  nodes,
  normalize,
  pickMatches,
  run,
  sleep,
  takeInputHere,
  until,
  waitText,
} from './kit.mjs';

const BOUNDARY_NOTICE = '内容不进入对话与 AI。写入后，项目内的程序与 AI 仍可读取该文件。';
const FAKE_NEW_SECRET = 'FAKE_PREVIEW_DEMO_KEY_0000_NOT_REAL';
const FAKE_REPLACED_SECRET = 'FAKE_PREVIEW_REPLACED_0000_NOT_REAL';
const FAKE_LONG_120_SECRET = `FAKE_LONG_SECRET_120_${'A1B2C3D4E5'.repeat(9)}_END_0000`;

async function readFieldValues(page) {
  return page.evaluate(() =>
    Array.from(document.querySelectorAll('textarea, input'))
      .map((el) => el.value || '')
      .filter(Boolean),
  );
}

async function fillSecretValue(page, view, text) {
  await click(
    page,
    view,
    (n) =>
      ['input', 'textarea', 'textbox'].includes(n.role) &&
      (normalize(n.label).includes('密钥内容') || normalize(n.placeholder).includes('粘贴或输入密钥内容')),
    { nth: 0 },
  );
  await page.keyboard.press('Control+A');
  await page.keyboard.press('Backspace');
  if (text) await page.keyboard.type(text, { delay: 20 });
  await page.waitForTimeout(300);
}

async function waitFieldValue(page, text, timeout = 15000) {
  const start = Date.now();
  for (;;) {
    const values = await readFieldValues(page);
    const hit = values.find((v) => v.includes(text));
    if (hit !== undefined) return hit;
    if (Date.now() - start > timeout) {
      throw new Error(`等待輸入框內容「${text}」逾時（目前值：${JSON.stringify(values)}）`);
    }
    await sleep(200);
  }
}

function resetProjectEnvFiles(projectDir) {
  for (const name of ['.gitignore', '.env', '.env.local', '.env.example']) {
    fs.rmSync(path.join(projectDir, name), { force: true });
  }
  fs.writeFileSync(path.join(projectDir, '.env.example'), 'EXAMPLE_ONLY=demo\n');
  const localPath = path.join(projectDir, '.env.local');
  fs.writeFileSync(
    localPath,
    '# local service config\nEXISTING_SERVICE_KEY=FAKE_OLD_PLACEHOLDER_0000\nKEEP_PORT=8080\n',
    { mode: 0o644 },
  );
  fs.chmodSync(localPath, 0o644);
}

async function runMobileKeyboardShot(browser, backend, report, opts, view, sessionId) {
  const iphoneUa =
    'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1';
  const context = await browser.newContext({
    viewport: { width: view.width, height: view.height },
    userAgent: iphoneUa,
    colorScheme: view.dark ? 'dark' : 'light',
    hasTouch: true,
    isMobile: true,
    deviceScaleFactor: 2,
    timezoneId: 'Asia/Shanghai',
  });
  await context.addInitScript(
    ({ dark }) => {
      if (!localStorage.getItem('tap-code.app.prefs.json')) {
        localStorage.setItem('tap-code.app.prefs.json', JSON.stringify({ themeVariant: dark ? 'dark' : 'light' }));
      }
    },
    { dark: view.dark },
  );
  const page = await context.newPage();
  try {
    await page.route(/https?:\/\/[^/]*(gstatic|googleapis|google)\.com\//, (route) => route.abort());
    await page.goto(`${backend.url}/`);
    await page.waitForSelector('flutter-view', { timeout: 30000 });
    await enableSemantics(page);

    const ready = await until(
      '手機鍵盤頁登入狀態',
      async () => {
        const list = await nodes(page);
        if (list.some((n) => normalize(n.label).includes('访问凭据') && ['input', 'textbox'].includes(n.role))) {
          return 'login';
        }
        if (
          list.some((n) => ['新会话', '设置', '更多操作', '会话'].includes(normalize(n.label))) ||
          list.some((n) => normalize(n.label).includes('新会话') || normalize(n.label).includes('查看会话'))
        ) {
          return 'app';
        }
        return null;
      },
      15000,
    );
    if (ready === 'login') {
      await fill(page, view, '访问凭据', backend.token);
      await click(page, view, '连接', { role: 'button', exact: true });
      await waitText(page, '访问凭据', { gone: true, timeout: 20000 });
    }
    await page.goto(`${backend.url}/#/s/${sessionId}`);
    if (ready === 'login') await page.reload();
    await page.waitForSelector('flutter-view', { timeout: 30000 });
    await page.waitForTimeout(1200);
    await enableSemantics(page);
    await takeInputHere(page, view);

    await click(page, view, '更多输入方式', { role: 'button' });
    await click(page, view, '私密写入 .env');
    await waitText(page, BOUNDARY_NOTICE);
    await fill(page, view, '变量名称', 'openai_api_key');
    await fillSecretValue(page, view, FAKE_LONG_120_SECRET);

    // 模擬手機系統軟鍵盤佔據底部 300px（visualViewport 高度縮為 544px）。
    await page.evaluate(() => {
      if (window.visualViewport) {
        Object.defineProperty(window.visualViewport, 'height', {
          get: () => 544,
          configurable: true,
        });
        window.visualViewport.dispatchEvent(new Event('resize'));
      }
      window.dispatchEvent(new Event('resize'));
    });
    await page.waitForTimeout(600);

    const list = await nodes(page);
    const hasChatComposer = list.some(
      (n) =>
        ['input', 'textarea', 'textbox'].includes(n.role) &&
        (normalize(n.label) === '会话输入' || normalize(n.placeholder).includes('下一步要做什么')),
    );
    const saveNode = list.find((n) => n.role === 'button' && normalize(n.label) === '保存');
    const cancelNode = list.find((n) => n.role === 'button' && normalize(n.label) === '取消');
    const fileNode = list.find((n) => normalize(n.label).startsWith('写入文件'));

    report.check(view, '手機軟鍵盤彈起時暫時收起聊天輸入框', !hasChatComposer);
    report.check(
      view,
      '手機軟鍵盤彈起時檔案、名稱、內容與保存按鈕皆位於鍵盤上方可視區（y <= 544）',
      Boolean(
        saveNode &&
          cancelNode &&
          fileNode &&
          saveNode.bottom <= 548 &&
          cancelNode.bottom <= 548 &&
          fileNode.top >= 0,
      ),
      `file.top=${Math.round(fileNode?.top ?? -1)}, save.bottom=${Math.round(saveNode?.bottom ?? -1)}`,
    );

    const shotFile = path.join(opts.out, `03-mobile-keyboard-${view.id}.png`);
    fs.mkdirSync(opts.out, { recursive: true });
    await page.screenshot({ path: shotFile });
    report.shots.push(shotFile);
  } finally {
    await context.close().catch(() => {});
  }
}

async function buildOverviewCollage(browser, outDir) {
  const candidates = [
    ['电脑深色 · 120 字符两行自适应无卷轴', '08-long-value-desktop-dark.png'],
    ['手机浅色 · 120 字符两行自适应无卷轴', '08-long-value-phone-light.png'],
    ['电脑深色 · 粘贴多行拒绝提示', '06-multiline-paste-desktop-dark.png'],
    ['手机浅色 · 粘贴多行拒绝提示', '06-multiline-paste-phone-light.png'],
    ['电脑深色 · 其他账号可读提醒', '07-others-readable-desktop-dark.png'],
    ['手机浅色 · 软键盘弹起（120 字符两行）全卡可见', '03-mobile-keyboard-phone-light.png'],
  ].filter(([, name]) => fs.existsSync(path.join(outDir, name)));

  if (!candidates.length) return;
  const tilesHtml = candidates
    .map(([caption, name]) => {
      const b64 = fs.readFileSync(path.join(outDir, name)).toString('base64');
      return `<div class="tile">
        <div class="cap">${caption}</div>
        <img src="data:image/png;base64,${b64}" />
      </div>`;
    })
    .join('\n');

  const html = `<!doctype html>
<html>
<head>
<meta charset="utf-8" />
<style>
  body {
    margin: 0;
    padding: 24px;
    background: #0d1117;
    color: #e6edf3;
    font-family: -apple-system, BlinkMacSystemFont, "Noto Sans CJK SC", sans-serif;
  }
  h1 {
    margin: 0 0 18px;
    font-size: 20px;
    font-weight: 600;
  }
  .grid {
    display: grid;
    grid-template-columns: repeat(2, minmax(0, 1fr));
    gap: 18px;
    align-items: start;
  }
  .tile {
    background: #161b22;
    border: 1px solid #30363d;
    border-radius: 10px;
    padding: 12px;
  }
  .cap {
    font-size: 13px;
    color: #8b949e;
    margin-bottom: 8px;
  }
  img {
    display: block;
    width: 100%;
    height: auto;
    border-radius: 6px;
    border: 1px solid #21262d;
  }
</style>
</head>
<body>
  <h1>私密写入 .env 预览总览（电脑／手机 × 浅色／深色）</h1>
  <div class="grid">${tilesHtml}</div>
</body>
</html>`;

  const page = await browser.newPage({ viewport: { width: 1600, height: 1200 }, deviceScaleFactor: 1 });
  try {
    await page.setContent(html, { waitUntil: 'load' });
    await page.screenshot({ path: path.join(outDir, 'overview.png'), fullPage: true });
  } finally {
    await page.close().catch(() => {});
  }
}

await run(async ({ backend, browser, report, opts, eachView }) => {
  await backend.ensureProject();
  const viewSessions = new Map();

  await eachView(
    async ({ page, view, shoot, check }) => {
      const session = viewSessions.get(view.id);
      const cliCountBefore = backend.cliLog().length;

      // 先在聊天輸入框預填一段既有草稿，驗證保存後另起一行追加且絕不覆蓋。
      // 手機上照占位文字定位輸入框（與 notice-round.mjs、pool-visibility.mjs 相同）。
      await fill(page, view, view.mobile ? '下一步要做什么' : '会话输入', '请读取刚写入的环境变量继续执行');

      // 打開「+」選單 → 點擊「私密写入 .env」。
      await click(page, view, '更多输入方式', { role: 'button' });
      await waitText(page, '私密写入 .env');
      await click(page, view, '私密写入 .env');
      await waitText(page, BOUNDARY_NOTICE);

      const allNodes = await nodes(page);
      const boundaryMatches = pickMatches(allNodes, BOUNDARY_NOTICE)?.matches ?? [];
      const wantBoundary = normalize(BOUNDARY_NOTICE);
      const boundaryCount = boundaryMatches.reduce(
        (sum, n) => sum + Math.max(0, normalize(`${n.label} ${n.description}`).split(wantBoundary).length - 1),
        0,
      );
      check('邊界說明固定顯示一次', boundaryCount === 1, `count=${boundaryCount}`);
      check(
        '不含已移除的贅句與 AI 用途區塊',
        !allNodes.some(
          (n) =>
            normalize(n.label).includes('粘贴时自动去除首尾空白') ||
            normalize(n.label).includes('AI 填写的用途') ||
            normalize(n.label).includes('0600'),
        ),
      );

      // 1. 拒絕態：輸入危險系統變數 LD_PRELOAD。
      await fill(page, view, '变量名称', 'ld_preload');
      await waitText(page, '不允许写入影响程序加载或运行环境的变量名称');
      check('危險變數名稱即時顯示拒絕原因', true);
      await shoot('01-rejected');

      // 2. 貼上多行內容：不可被濾成單行保存，必須顯示「内容不能包含换行，请改用文件编辑」。
      await fill(page, view, '变量名称', 'openai_api_key');
      await waitText(page, '新增键');
      await waitText(page, '.env 尚未被 Git 忽略，勾选后才可保存。');
      await fillSecretValue(page, view, '');
      await page.keyboard.insertText(
        'FAKE_MULTILINE_HEADER_0000\nFAKE_PREVIEW_MULTILINE_0000_NOT_REAL\nFAKE_MULTILINE_FOOTER_0000',
      );
      await waitText(page, '内容不能包含换行，请改用文件编辑');
      check('貼上含換行內容時即時顯示拒絕提示且不悄悄去除換行', !fs.existsSync(path.join(backend.dirs.project, '.env')));
      await shoot('06-multiline-paste');

      // 3. 測試 120 字元長金鑰自動長高為兩行（無捲軸、眼睛置中）並截圖 08-long-value，再換回單行完成新增鍵與 .gitignore 流程。
      await fillSecretValue(page, view, FAKE_NEW_SECRET);
      await waitText(page, '内容不能包含换行，请改用文件编辑', { gone: true });
      const singleFieldNode = (await nodes(page)).find(
        (n) => ['input', 'textarea', 'textbox'].includes(n.role) && normalize(n.label).includes('密钥内容'),
      );
      const singleHeight = singleFieldNode ? singleFieldNode.bottom - singleFieldNode.top : 0;

      await fillSecretValue(page, view, FAKE_LONG_120_SECRET);
      await page.waitForTimeout(250);
      const longFieldNode = (await nodes(page)).find(
        (n) => ['input', 'textarea', 'textbox'].includes(n.role) && normalize(n.label).includes('密钥内容'),
      );
      const longHeight = longFieldNode ? longFieldNode.bottom - longFieldNode.top : 0;
      check(
        '120 字元長金鑰輸入框自動展開為兩行高度',
        singleHeight > 0 && longHeight > singleHeight + 10,
        `single=${Math.round(singleHeight)}, long=${Math.round(longHeight)}`,
      );
      await shoot('08-long-value');

      await fillSecretValue(page, view, FAKE_NEW_SECRET);
      await page.waitForTimeout(250);
      await shoot('02-add-gitignore');

      await click(page, view, '同时将 .env 加入 .gitignore');
      await click(page, view, '保存', { role: 'button', exact: true });
      await waitText(page, BOUNDARY_NOTICE, { gone: true });
      await page.waitForTimeout(350);
      await shoot('04-saved-draft');
      // 觸控端保存後不主動拉起軟鍵盤，需點一下輸入框讓 Flutter Web 把最新草稿同步到 DOM textarea.value 以供斷言。
      if (view.mobile) {
        await click(page, view, '下一步要做什么', { loose: true });
      }
      const draftAfterAdd = await waitFieldValue(page, '已写入 OPENAI_API_KEY → .env');

      const envContent = fs.readFileSync(path.join(backend.dirs.project, '.env'), 'utf8');
      const gitignoreContent = fs.readFileSync(path.join(backend.dirs.project, '.gitignore'), 'utf8');
      const envMode = fs.statSync(path.join(backend.dirs.project, '.env')).mode & 0o777;
      check('新建 .env 寫入成功且權限為 0600', envContent === `OPENAI_API_KEY=${FAKE_NEW_SECRET}\n` && envMode === 0o600);
      check('.gitignore 已加入 /.env', gitignoreContent.includes('/.env'));
      check(
        '聊天輸入框保留原草稿並另起一行追加回執，且未自動送出',
        draftAfterAdd === '请读取刚写入的环境变量继续执行\n已写入 OPENAI_API_KEY → .env' &&
          backend.cliLog().length === cliCountBefore,
        `draft=${JSON.stringify(draftAfterAdd)}`,
      );

      // 4. 覆寫既有 .env.local（0644 -> othersReadable=true）並驗證「本机其他账号也可读取该文件」與模板過濾。
      await click(page, view, '更多输入方式', { role: 'button' });
      await click(page, view, '私密写入 .env');
      await waitText(page, BOUNDARY_NOTICE);
      const beforeSwitchNodes = await nodes(page);
      check(
        '0600 的 .env 不顯示其他帳號可讀提醒',
        !beforeSwitchNodes.some((n) => normalize(n.label).includes('本机其他账号也可读取该文件')),
      );
      await click(page, view, '写入文件 .env');
      const menuNodes = await nodes(page);
      check('檔案選單不列出模板檔 .env.example', !menuNodes.some((n) => normalize(n.label) === '.env.example'));
      await click(page, view, '.env.local');
      await waitText(page, '本机其他账号也可读取该文件');
      check('0644 的 .env.local 顯示其他帳號可讀提醒', true);
      await shoot('07-others-readable');

      await fill(page, view, '变量名称', 'existing_service_key');
      await waitText(page, '覆写已有键');
      await fillSecretValue(page, view, FAKE_REPLACED_SECRET);
      await click(page, view, '同时将 .env.local 加入 .gitignore');
      await shoot('05-overwrite');

      await click(page, view, '保存', { role: 'button', exact: true });
      await waitText(page, BOUNDARY_NOTICE, { gone: true });
      if (view.mobile) {
        await click(page, view, '下一步要做什么', { loose: true });
      }
      const draftAfterReplace = await waitFieldValue(page, '已写入 EXISTING_SERVICE_KEY → .env.local');
      check(
        '第二次保存繼續另起一行追加回執而不覆蓋先前內容',
        draftAfterReplace ===
          '请读取刚写入的环境变量继续执行\n已写入 OPENAI_API_KEY → .env\n已写入 EXISTING_SERVICE_KEY → .env.local',
      );

      const localEnvContent = fs.readFileSync(path.join(backend.dirs.project, '.env.local'), 'utf8');
      check(
        '覆寫 .env.local 只替換目標鍵並完整保留註解與其他行',
        localEnvContent ===
          `# local service config\nEXISTING_SERVICE_KEY=${FAKE_REPLACED_SECRET}\nKEEP_PORT=8080\n`,
      );

      // 4. 手機畫面另測軟鍵盤彈起時的收合佈局。
      if (view.mobile) {
        await runMobileKeyboardShot(browser, backend, report, opts, view, session.id);
      }
    },
    {
      open: async (view) => {
        resetProjectEnvFiles(backend.dirs.project);
        const session = await backend.startSession({ agent: 'claude' });
        viewSessions.set(view.id, session);
        return { hash: `#/s/${session.id}` };
      },
    },
  );

  await buildOverviewCollage(browser, opts.out);
});
