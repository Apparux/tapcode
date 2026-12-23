// 測試後端的小工具：clear 拒絕所有掛著的請求；new [agent] [啟動參數…] 在第一個專案開一個新會話（例如 `new claude
// --fake-trust`：假的 Claude Code 先問要不要信任資料夾）；send 字 送訊息；
// pair 開一個配對、approve 允許它；state 印出各會話的狀態。
import { readFileSync, writeFileSync } from 'node:fs';
const { url, token } = JSON.parse(readFileSync(`${process.env.PREVIEW_DIR ?? '/var/tmp/tap-preview/flutter'}/backend.json`, 'utf8'));
const api = async (path, body) => (await fetch(url + '/api/v1' + path, { method: body ? 'POST' : 'GET', headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' }, body: body && JSON.stringify(body) })).json().catch(() => ({}));
const [what = 'state', arg] = process.argv.slice(2);
if (what === 'clear') {
  for (const s of await api('/sessions')) if (s.approval) console.log('deny', s.id.slice(0, 8), JSON.stringify(await api(`/sessions/${s.id}/approvals/${s.approval.id}`, { decision: 'deny' })).slice(0, 80));
} else if (what === 'new') {
  const [project] = await api('/projects');
  const made = await api('/sessions', { projectId: project.id, agent: arg ?? 'claude', args: process.argv.slice(4) });
  console.log('new', made.id ?? JSON.stringify(made));
} else if (what === 'pair') {
  // 開一個配對（像已登入的裝置按「扫码登录新设备」），印出 8 位短碼；配對的 ID 寫到 pairing.json 給 approve 用。
  const opened = await api('/pairings', { by: '预览的电脑' });
  writeFileSync(`${process.env.PREVIEW_DIR ?? '/var/tmp/tap-preview/flutter'}/pairing.json`, JSON.stringify(opened));
  console.log('short', opened.short);
} else if (what === 'approve') {
  // 允許剛才那個配對（像已登入的裝置核對數字後按「允许」）。
  const opened = JSON.parse(readFileSync(`${process.env.PREVIEW_DIR ?? '/var/tmp/tap-preview/flutter'}/pairing.json`, 'utf8'));
  const status = await api(`/pairings/${opened.id}`);
  console.log('claimed', JSON.stringify(status.claim ?? null));
  const approved = await api(`/pairings/${opened.id}/approve`, { name: status.claim?.name ?? '预览' });
  console.log('approved', approved.device ? 'ok' : JSON.stringify(approved));
} else if (what === 'send') {
  const target = (await api('/sessions')).filter((s) => s.agent === 'claude' && s.status === 'running').at(-1);
  console.log('send', JSON.stringify(await api(`/sessions/${target.id}/queue`, { text: arg })).slice(0, 80));
}
for (const s of await api('/sessions')) console.log(`${s.agent} ${s.status} cli=${s.cli?.state ?? '-'} approval=${s.approval ? s.approval.tool + '(' + (s.approval.questions?.length ?? 0) + '题)' : '-'} ${s.topic ?? s.title}`);
