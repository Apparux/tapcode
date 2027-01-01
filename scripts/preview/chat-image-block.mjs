#!/usr/bin/env node
// 對話回覆圖片與文字分行、同段相鄰圖片並排換行預覽與前後對照檢查腳本：
// - 在對話回覆中同時涵蓋「文字紧接图片」「一段两张图並排」「一段四张图在手机换排」「清单内图片」「句中图片」五類情境；
// - `--mode before` 僅擷取修改前的 `before-<view>.png` 對照基準；
// - 預設（after）擷取 `after-<view>.png`、逐項驗證圖片與文字分行、相鄰圖片並排與換排、清單縮排對齊及檔案預覽 README 行內徽章不受影響，
//   並在提供 `--before-dir` 時輸出左右並排的前後對照圖 `compare-<view>.png` 與總覽 `overview.png`。
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';
import { click, nodes, normalize, openFresh, run, sleep, until, waitText } from './kit.mjs';

const argv = process.argv.slice(2);
const argVal = (flag) => {
  const i = argv.indexOf(flag);
  return i >= 0 ? argv[i + 1] : null;
};
const isBeforeMode = argVal('--mode') === 'before';
const beforeDir = argVal('--before-dir');

function makePng(width, height, tint, stripeStep = 24) {
  const raw = Buffer.alloc((width * 3 + 1) * height);
  for (let y = 0; y < height; y++) {
    const row = y * (width * 3 + 1);
    raw[row] = 0;
    for (let x = 0; x < width; x++) {
      const border = x < 2 || x >= width - 2 || y < 2 || y >= height - 2;
      const grid = x % stripeStep === 0 || y % stripeStep === 0;
      const badgeBar = y >= height - 14 && x >= 10 && x <= width - 10 && y <= height - 8;
      for (let c = 0; c < 3; c++) {
        const grad = Math.round(tint[c] * (0.72 + (0.28 * x) / width));
        raw[row + 1 + x * 3 + c] = border
          ? Math.max(0, tint[c] - 40)
          : badgeBar
            ? 245
            : grid
              ? Math.min(255, grad + 28)
              : grad;
      }
    }
  }
  const chunk = (type, data) => {
    const body = Buffer.concat([Buffer.from(type), data]);
    const out = Buffer.alloc(body.length + 8);
    out.writeUInt32BE(data.length, 0);
    body.copy(out, 4);
    out.writeUInt32BE(zlib.crc32(body), body.length + 4);
    return out;
  };
  const head = Buffer.alloc(13);
  head.writeUInt32BE(width, 0);
  head.writeUInt32BE(height, 4);
  head.set([8, 2, 0, 0, 0], 8);
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    chunk('IHDR', head),
    chunk('IDAT', zlib.deflateSync(raw)),
    chunk('IEND', Buffer.alloc(0)),
  ]);
}

const dataImg = (alt, w, h, tint) =>
  `![${alt}](data:image/png;base64,${makePng(w, h, tint).toString('base64')})`;

// 108×52 縮圖（寬高比 <= 2.2）：電腦版一排可並排 4 張，手機 390 寬一排並排 3 張、第 4 張自動換到下一排且一屏完整容納。
const REPLY_MARKDOWN = [
  '下面核对五种配图写法（文件预览见 `README.md`）：',
  '',
  `文字紧接下一行配图\n${dataImg('紧接示意图', 108, 52, [66, 112, 184])}`,
  '',
  `${dataImg('并列图甲', 108, 52, [52, 142, 118])} ${dataImg('并列图乙', 108, 52, [176, 104, 68])}`,
  '',
  [
    dataImg('四图一', 108, 52, [72, 122, 176]),
    dataImg('四图二', 108, 52, [86, 146, 104]),
    dataImg('四图三', 108, 52, [168, 118, 72]),
    dataImg('四图四', 108, 52, [132, 98, 168]),
  ].join(' '),
  '',
  `- 清单项目内紧接配图\n  ${dataImg('清单示意图', 108, 52, [122, 96, 176])}`,
  '',
  `句子前半段说明 ${dataImg('句中示意图', 108, 52, [76, 134, 168])} 句子后半段结论。`,
].join('\n');

const README_BADGE_MARKDOWN = [
  '# Tap-Code 示例说明',
  '',
  `项目状态 ${dataImg('构建徽章', 76, 20, [58, 146, 94], 10)} ${dataImg('授权徽章', 76, 20, [68, 114, 178], 10)} 保持行内并排。`,
  '',
  '文件预览中的行内小徽章维持既有排法。',
].join('\n');

function appendAssistantReply(claudeDir, agentSessionId, cwd, text) {
  const projects = path.join(claudeDir, 'projects');
  const file = fs
    .readdirSync(projects)
    .map((name) => path.join(projects, name, `${agentSessionId}.jsonl`))
    .find((p) => fs.existsSync(p));
  if (!file || !fs.readFileSync(file, 'utf8').includes('turn_duration')) return false;
  const line = {
    parentUuid: null,
    isSidechain: false,
    cwd,
    sessionId: agentSessionId,
    uuid: `img-row-${agentSessionId}`,
    timestamp: new Date().toISOString(),
    type: 'assistant',
    message: {
      role: 'assistant',
      model: 'claude-opus-5-5',
      id: 'msg-img-row',
      stop_reason: 'end_turn',
      content: [{ type: 'text', text }],
    },
  };
  fs.appendFileSync(file, `${JSON.stringify(line)}\n`);
  return true;
}

function stitchComparisons(beforeFolder, outFolder) {
  if (!beforeFolder || !fs.existsSync(beforeFolder)) return;
  for (const name of fs.readdirSync(beforeFolder)) {
    if (name.startsWith('before-') && name.endsWith('.png')) {
      fs.copyFileSync(path.join(beforeFolder, name), path.join(outFolder, name));
    }
  }
  const py = `
import os, sys
from PIL import Image, ImageDraw, ImageFont

out_dir = sys.argv[1]
views = ['desktop-light', 'desktop-dark', 'phone-light', 'phone-dark']

def load_font(size):
    for p in [
        '/usr/share/fonts/opentype/noto/NotoSansCJK-Bold.ttc',
        '/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc',
        '/usr/share/fonts/truetype/noto/NotoSansCJK-Regular.ttc',
        '/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf',
    ]:
        if os.path.exists(p):
            try:
                return ImageFont.truetype(p, size)
            except Exception:
                pass
    return ImageFont.load_default()

font_head = load_font(20)
rows = []
for v in views:
    bp = os.path.join(out_dir, f'before-{v}.png')
    ap = os.path.join(out_dir, f'after-{v}.png')
    if not (os.path.exists(bp) and os.path.exists(ap)):
        continue
    bi = Image.open(bp).convert('RGB')
    ai = Image.open(ap).convert('RGB')
    gap = 20
    top_h = 44
    dark = 'dark' in v
    bg = (22, 24, 29) if dark else (245, 243, 238)
    fg = (232, 235, 240) if dark else (38, 36, 33)
    canvas = Image.new('RGB', (bi.width + ai.width + gap * 3, max(bi.height, ai.height) + top_h + gap), bg)
    d = ImageDraw.Draw(canvas)
    d.text((gap, 11), f'修改前（{v}）', fill=fg, font=font_head)
    d.text((gap * 2 + bi.width, 11), f'修改后（{v}）', fill=fg, font=font_head)
    canvas.paste(bi, (gap, top_h))
    canvas.paste(ai, (gap * 2 + bi.width, top_h))
    comp_path = os.path.join(out_dir, f'compare-{v}.png')
    canvas.save(comp_path)
    target_w = 1360
    ratio = target_w / canvas.width
    rows.append(canvas.resize((target_w, int(canvas.height * ratio)), Image.Resampling.LANCZOS))

if rows:
    gap = 18
    ov = Image.new('RGB', (1360 + gap * 2, sum(r.height for r in rows) + gap * (len(rows) + 1)), (242, 240, 235))
    y = gap
    for r in rows:
        ov.paste(r, (gap, y))
        y += r.height + gap
    ov.save(os.path.join(out_dir, 'overview.png'))
`;
  spawnSync('python3', ['-c', py, outFolder], { stdio: 'inherit' });
}

let capturedOutDir = null;

await run(async ({ backend, opts, eachView }) => {
  capturedOutDir = opts.out;
  await backend.ensureProject();
  fs.writeFileSync(path.join(backend.dirs.project, 'README.md'), README_BADGE_MARKDOWN, 'utf8');

  const session = await backend.startSession({ agent: 'claude' });
  await backend.api('POST', `/sessions/${encodeURIComponent(session.id)}/queue`, {
    text: '请展示五种配图排版样例',
  });
  await until('假 Claude 完成回覆並寫入五類配圖紀錄', async () => {
    const row = await backend.live(session.id);
    if (row?.cli?.state !== 'idle' || !row.agentSessionId) return false;
    return appendAssistantReply(backend.dirs.claude, row.agentSessionId, backend.dirs.project, REPLY_MARKDOWN);
  });

  await eachView(async ({ page, view, shoot, check }) => {
    await openFresh(page, backend, view, `#/s/${encodeURIComponent(session.id)}`);
    const allAlts = ['紧接示意图', '并列图甲', '并列图乙', '四图一', '四图二', '四图三', '四图四', '清单示意图', '句中示意图'];
    await until(
      `[${view.id}] 全部配圖縮圖載入完成`,
      async () => {
        const list = await nodes(page);
        return allAlts.every((w) =>
          list.some((n) => n.role === 'button' && normalize(n.label).includes(w) && !n.disabled),
        );
      },
      25000,
    );
    await sleep(450);
    await page.mouse.move(4, 4);
    await sleep(120);

    if (isBeforeMode) {
      await shoot('before');
      check('修改前对照截图已汇出', true);
      return;
    }

    await shoot('after');

    const sem = await nodes(page);
    const findImg = (alt) =>
      sem
        .filter((n) => n.role === 'button' && normalize(n.label).includes(alt))
        .sort((a, b) => a.width * a.height - b.width * b.height)[0];
    const replyBlock = sem
      .filter(
        (n) =>
          normalize(n.label).includes('文字紧接下一行配图') &&
          normalize(n.label).includes('句子后半段结论'),
      )
      .sort((a, b) => a.width * a.height - b.width * b.height)[0];

    const imgTight = findImg('紧接示意图');
    const imgTwoA = findImg('并列图甲');
    const imgTwoB = findImg('并列图乙');
    const imgFour1 = findImg('四图一');
    const imgFour2 = findImg('四图二');
    const imgFour3 = findImg('四图三');
    const imgFour4 = findImg('四图四');
    const imgList = findImg('清单示意图');
    const imgMid = findImg('句中示意图');

    // 1. 文字緊接圖片：位於首段與「文字紧接下一行配图」下方，不與文字同一行，左緣對齊正文左緣
    const tightOk = Boolean(
      replyBlock &&
        imgTight &&
        imgTight.top >= replyBlock.top + 38 &&
        Math.abs(imgTight.left - replyBlock.left) <= 3,
    );
    check(
      '文字紧接图片：图片在文字下一行且左缘对齐正文',
      tightOk,
      `replyTop=${Math.round(replyBlock?.top ?? -1)}, imgTop=${Math.round(imgTight?.top ?? -1)}, bodyLeft=${Math.round(replyBlock?.left ?? -1)}, imgLeft=${Math.round(imgTight?.left ?? -1)}`,
    );

    // 2. 一段兩張圖：同段相鄰兩張圖並排在同一排、上緣對齊、水平隔約 6px，左緣對齊正文
    const twoImgsOk = Boolean(
      replyBlock &&
        imgTight &&
        imgTwoA &&
        imgTwoB &&
        imgTwoA.top >= imgTight.bottom + 6 &&
        Math.abs(imgTwoA.left - replyBlock.left) <= 3 &&
        Math.abs(imgTwoA.top - imgTwoB.top) <= 2 &&
        imgTwoB.left - imgTwoA.right >= 4 &&
        imgTwoB.left - imgTwoA.right <= 9,
    );
    check(
      '一段两张图：相邻两张图片并排在同一排且上缘对齐',
      twoImgsOk,
      `topA=${Math.round(imgTwoA?.top ?? -1)}, topB=${Math.round(imgTwoB?.top ?? -1)}, rightA=${Math.round(imgTwoA?.right ?? -1)}, leftB=${Math.round(imgTwoB?.left ?? -1)}`,
    );

    // 3. 一段四張圖：電腦版四張並排在同一排；手機 390 寬前三張並排、第四張換到下一排且左對齊
    const fourRow1Ok = Boolean(
      replyBlock &&
        imgTwoA &&
        imgFour1 &&
        imgFour2 &&
        imgFour3 &&
        imgFour4 &&
        imgFour1.top >= imgTwoA.bottom + 6 &&
        Math.abs(imgFour1.left - replyBlock.left) <= 3 &&
        Math.abs(imgFour1.top - imgFour2.top) <= 2 &&
        Math.abs(imgFour1.top - imgFour3.top) <= 2 &&
        imgFour2.left > imgFour1.right &&
        imgFour3.left > imgFour2.right,
    );
    const fourWrapOk = view.mobile
      ? Boolean(
          fourRow1Ok &&
            Math.abs(imgFour4.left - replyBlock.left) <= 3 &&
            imgFour4.top - imgFour1.bottom >= 4 &&
            imgFour4.top - imgFour1.bottom <= 9,
        )
      : Boolean(
          fourRow1Ok &&
            Math.abs(imgFour4.top - imgFour1.top) <= 2 &&
            imgFour4.left > imgFour3.right,
        );
    check(
      view.mobile ? '一段四张图（手机）：前三张并排、第四张换到下一排且左缘对齐' : '一段四张图（电脑）：四张并排在同一排且上缘对齐',
      fourWrapOk,
      `top1=${Math.round(imgFour1?.top ?? -1)}, bottom1=${Math.round(imgFour1?.bottom ?? -1)}, top4=${Math.round(imgFour4?.top ?? -1)}, left4=${Math.round(imgFour4?.left ?? -1)}`,
    );

    const fourLastBottom = Math.max(imgFour1?.bottom ?? 0, imgFour4?.bottom ?? 0);

    // 4. 清單內圖片：位於清單文字行下方，不與文字同行，且保留清單項目的左縮排
    const listOk = Boolean(
      replyBlock &&
        imgList &&
        imgList.top >= fourLastBottom + 20 &&
        imgList.left >= replyBlock.left + 15 &&
        imgList.left <= replyBlock.left + 36,
    );
    check(
      '清单内图片：图片与文字分行并保留清单项目缩进',
      listOk,
      `bodyLeft=${Math.round(replyBlock?.left ?? -1)}, listImgLeft=${Math.round(imgList?.left ?? -1)}, prevBottom=${Math.round(fourLastBottom)}, listImgTop=${Math.round(imgList?.top ?? -1)}`,
    );

    // 5. 句中圖片：前半句在圖片上方、後半句在圖片下方各自成段，且後半句開頭無行首空格
    const rawReplyLines = String(replyBlock?.label || '').split('\n');
    const afterLine = rawReplyLines.find((line) => line.includes('句子后半段结论')) || '';
    const midOk = Boolean(
      replyBlock &&
        imgList &&
        imgMid &&
        imgMid.top >= imgList.bottom + 20 &&
        replyBlock.bottom >= imgMid.bottom + 20 &&
        Math.abs(imgMid.left - replyBlock.left) <= 3 &&
        afterLine.startsWith('句子后半段结论'),
    );
    check(
      '句中图片：前后文字拆成上下两段、顺序不变且下段无行首空格',
      midOk,
      `prevBottom=${Math.round(imgList?.bottom ?? -1)}, imgTop=${Math.round(imgMid?.top ?? -1)}, imgBottom=${Math.round(imgMid?.bottom ?? -1)}, replyBottom=${Math.round(replyBlock?.bottom ?? -1)}, afterLine=${JSON.stringify(afterLine)}`,
    );

    // 6. 檔案預覽（README.md）行內徽章保持並排（桌面淺色抽檢一次並截圖）
    if (view.id === 'desktop-light') {
      await click(page, view, '展开右侧栏（详情、改动、文件、Git、终端）', { role: 'button' });
      await click(page, view, '文件');
      await waitText(page, '搜索文件');
      await click(page, view, 'README.md');
      await until(
        'README.md 檔案預覽載入兩枚行內徽章',
        async () => {
          const list = await nodes(page);
          return (
            list.some((n) => normalize(n.label).includes('构建徽章')) &&
            list.some((n) => normalize(n.label).includes('授权徽章'))
          );
        },
        15000,
      );
      await sleep(350);
      await page.mouse.move(4, 4);
      await sleep(100);
      await shoot('readme-file-preview');

      const previewNodes = await nodes(page);
      const badge1 = previewNodes
        .filter((n) => n.role === 'button' && normalize(n.label).includes('构建徽章'))
        .sort((a, b) => a.width * a.height - b.width * b.height)[0];
      const badge2 = previewNodes
        .filter((n) => n.role === 'button' && normalize(n.label).includes('授权徽章'))
        .sort((a, b) => a.width * a.height - b.width * b.height)[0];
      const inlineBadgesOk = Boolean(
        badge1 && badge2 && Math.abs(badge1.top - badge2.top) <= 4 && badge2.left >= badge1.right - 2,
      );
      check(
        '文件预览（README.md）：行内小徽章保持同一行并排不受影响',
        inlineBadgesOk,
        `badge1Top=${Math.round(badge1?.top ?? -1)}, badge2Top=${Math.round(badge2?.top ?? -1)}, badge1Right=${Math.round(badge1?.right ?? -1)}, badge2Left=${Math.round(badge2?.left ?? -1)}`,
      );
    }
  });
});

if (!isBeforeMode && beforeDir && capturedOutDir) {
  stitchComparisons(beforeDir, capturedOutDir);
}
