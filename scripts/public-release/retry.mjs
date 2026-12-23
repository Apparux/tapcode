#!/usr/bin/env node
// 發佈或演練因為分不到機器而失敗時，重跑失敗的工作，最多 3 次。判斷不出原因時不重跑。
// 環境變數：GH_TOKEN（actions: write）、GITHUB_REPOSITORY、RUN_ID、RUN_ATTEMPT（剛結束的是第幾次執行，從 1 開始）。
// 結果寫進執行摘要。查詢或重跑的請求失敗時以錯誤結束，不再嘗試：手動重跑仍然可用。
import { appendFileSync } from 'node:fs';

const MAX_RETRIES = 3;
const { GH_TOKEN, GITHUB_REPOSITORY, RUN_ID, RUN_ATTEMPT, GITHUB_STEP_SUMMARY } = process.env;
const MANUAL = '需要时在那次运行的页面选择「Re-run failed jobs」。';

// 沒分到機器的工作：結果是 cancelled，沒有機器名稱，也沒有執行任何步驟。真正被中斷的工作有機器與步驟；欄位不齊時當成看不出原因。
function kind(job) {
  if (['success', 'skipped'].includes(job.conclusion)) return 'fine';
  if (job.conclusion !== 'cancelled') return typeof job.conclusion === 'string' ? 'failed' : 'unknown';
  if (job.runner_name === undefined || !Array.isArray(job.steps)) return 'unknown';
  if (!job.runner_name && job.steps.length === 0) return 'unassigned';
  return job.runner_name && job.steps.length > 0 ? 'failed' : 'unknown';
}

function decide(run, attempt, { jobs, total_count: total }) {
  const stop = (message) => ({ retry: false, message });
  if (run.conclusion === 'cancelled') return stop('运行已被取消，不自动重跑。');
  if (run.status !== 'completed' || run.run_attempt !== attempt) return stop('这次运行已经重新执行，不再处理。');
  if (run.conclusion !== 'failure') return stop(`运行的结果不是失败，不自动重跑：${run.conclusion}`);
  if (run.head_repository?.full_name !== GITHUB_REPOSITORY || !['push', 'workflow_dispatch'].includes(run.event)) {
    return stop('不是这个仓库的发布或演练，不自动重跑。');
  }
  if (!Array.isArray(jobs) || jobs.length === 0 || jobs.length !== total) return stop(`无法取得全部任务的结果，不自动重跑。${MANUAL}`);
  const names = (wanted) => jobs.filter((job) => kind(job) === wanted).map((job) => job.name).join('、');
  const [failed, unknown, unassigned] = ['failed', 'unknown', 'unassigned'].map(names);
  if (failed) return stop(`有任务真正失败，不自动重跑：${failed}`);
  if (unknown) return stop(`看不出这些任务失败的原因，不自动重跑：${unknown}。${MANUAL}`);
  if (!unassigned) return stop(`没有因分不到机器而取消的任务，不自动重跑。${MANUAL}`);
  if (attempt > MAX_RETRIES) return { retry: false, exhausted: true, message: `已重跑 ${attempt - 1} 次，仍分不到机器：${unassigned}。不再自动重跑，请稍后在那次运行的页面选择「Re-run failed jobs」。` };
  return { retry: true, message: `第 ${attempt} 次重跑（最多 ${MAX_RETRIES} 次），没有分到机器的任务：${unassigned}` };
}

async function api(path, method = 'GET') {
  const response = await fetch(`${process.env.GITHUB_API_URL || 'https://api.github.com'}/repos/${GITHUB_REPOSITORY}/actions/runs/${RUN_ID}${path}`, {
    method,
    headers: { Authorization: `Bearer ${GH_TOKEN}`, Accept: 'application/vnd.github+json' },
    signal: AbortSignal.timeout(60_000),
  });
  if (!response.ok) throw new Error(`${method} ${path || '/'}: HTTP ${response.status}`);
  return response.json();
}

function report(message, url) {
  console.log(message);
  if (GITHUB_STEP_SUMMARY) appendFileSync(GITHUB_STEP_SUMMARY, `${message}\n\n${url ? `[查看那次运行](${url})\n` : ''}`);
}

try {
  if (!GH_TOKEN || !GITHUB_REPOSITORY || !/^[1-9]\d*$/.test(RUN_ID) || !/^[1-9]\d*$/.test(RUN_ATTEMPT)) throw new Error('GH_TOKEN, GITHUB_REPOSITORY, RUN_ID and RUN_ATTEMPT are required');
  const run = await api('');
  const result = decide(run, Number(RUN_ATTEMPT), await api(`/attempts/${RUN_ATTEMPT}/jobs?per_page=100`));
  if (result.retry) await api('/rerun-failed-jobs', 'POST');
  if (result.exhausted) console.log('::warning::多次分不到机器，需要手动重跑');
  report(result.message, run.html_url);
} catch (error) {
  console.error(`::error::${error.message}`);
  report(`无法自动重跑。${MANUAL}`);
  process.exitCode = 1;
}
