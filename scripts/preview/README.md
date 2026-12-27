# 網頁預覽的共用工具

`kit.mjs` 把每項任務的網頁預覽都要做的事收在一起：測試後端與假的 CLI 的啟動與收尾、登入、打開設定、團隊頁與團隊設定、依讀屏標籤找元件與點擊、等待文字、依受影響畫面截圖與報告（預設四種，可用 `--views` 指定）。任務的預覽腳本只寫自己頁面的步驟與檢查。範例是 `example-team-rules.mjs`（團隊規則頁，接真的測試後端）。

前端依賴後端新接口時，接那個後端分支建好的測試後端，不只用攔截請求的假資料：只用假資料時會漏掉「送出後端已移除的欄位」「收不到其他視窗的修改」這類問題。

## 執行

步驟：先建置 `tap-code-server` 與預覽用網頁版（`app/build-web.sh --fast`，僅供預覽，打包與部署腳本會拒絕使用）、以 `node scripts/preview/<腳本>.mjs --server <執行檔> --app app/build/web --out <輸出目錄>` 執行（依受影響範圍加 `--views`）。

預覽只看受影響的畫面：只改電腦版看 `desktop-light,desktop-dark`；只改手機版看 `phone-light,phone-dark`；兩邊都會變或改共用元件四種都看（省略 `--views`）。

參數（也可用環境變數）：

| 參數 | 環境變數 | 說明 |
|---|---|---|
| `--server` | `PREVIEW_SERVER` | `tap-code-server` 執行檔 |
| `--app` | `PREVIEW_APP` | Flutter 網頁版建置（`app/build/web`） |
| `--dev-web` | `PREVIEW_DEV_WEB` | 選用的 Flutter debug 控制目錄。有指定時從常駐開發伺服器提供網頁 |
| `--bridge` | `PREVIEW_BRIDGE` | 標注腳本（`bridge/dist`）；沒有建時不給 `--bridge-dir` |
| `--out` | `PREVIEW_OUT` | 截圖與報告的目錄 |
| `--views` | `PREVIEW_VIEWS` | 只跑受影響的畫面，例如 `desktop-light,desktop-dark` 或 `phone-light,phone-dark` |
| `--keep` | `PREVIEW_KEEP=1` | 保留暫存目錄（資料目錄、假 CLI 收到的訊息），除錯用 |

輸出：`<名稱>-<畫面>.png`（畫面是 `desktop-light`、`desktop-dark`、`phone-light`、`phone-dark`）、`report.json` 與 `report.md`。腳本有失敗的檢查時以 1 結束。

### 用 debug 網頁快速調整

Debug 模式適合反覆核對元件與互動。全隊同時最多一份常駐服務，用完立刻執行 `stop`。交付前的驗收截圖仍使用 release 建置（`app/build-web.sh --fast`）。要檢查 Wasm、正式渲染結果或 release 效能時，也使用 release 版。

在編譯機的個人目錄內，先準備測試後端執行檔。從同步後的專案根目錄啟動 Flutter；控制目錄必須尚未存在，並位於個人的任務暫存目錄。

```bash
export PATH=/opt/flutter/bin:/opt/node/bin:$PATH
export NODE_PATH=/var/tmp/preview-kit/node_modules
node scripts/preview/dev-web.mjs serve ../task/debug app
```

在另一個終端用相同的控制目錄跑原有的預覽腳本。`--bridge` 仍可照常傳入已建好的標注腳本目錄。

```bash
/var/tmp/locks/web-slot node scripts/preview/example-team-rules.mjs \
  --server ../target/debug/tap-code-server --dev-web ../task/debug \
  --views desktop-light,phone-dark --out ../task/debug-out
```

工具使用非 Wasm 的 `flutter run -d web-server --machine`，透過 loopback 代理把頁面、API、WebSocket 與標注預覽放在同一個來源。每次預覽都啟動新的測試後端，並用新的瀏覽器 context 截圖。

有 debug 瀏覽器分頁連上 DWDS 時，可執行下列命令。`reload` 保留目前畫面狀態，適合當場調整。`restart` 重新執行 Dart 程式，能驗證初始化流程。自動預覽使用新的 context，會從已編譯版本的初始狀態執行。在重新執行預覽腳本前，先確認要截圖的改動已載入。瀏覽器全關時需要先重新連線才能送出 machine 命令。同一時間只能有一個預覽入口連上常駐服務，重新跑腳本前先關閉手動調整的分頁。SDK、依賴、網頁啟動檔或資產配置變動時，請停止後重新啟動開發伺服器。

```bash
node scripts/preview/dev-web.mjs status ../task/debug
node scripts/preview/dev-web.mjs reload ../task/debug
node scripts/preview/dev-web.mjs restart ../task/debug
node scripts/preview/dev-web.mjs stop ../task/debug
```

`serve` 先嘗試取得全機共用的 `/var/tmp/locks/dev-web.lock`，再進入 `web-slot` 排隊。已有服務在執行或等待工作槽時，第二份 `serve` 立即報錯，並顯示持有者的控制目錄與 PID。直接執行 `serve`，工具會自行排隊。常駐期間持有啟動時的工作槽，送控制命令沿用這個槽，預覽腳本則另走單槽排隊。15 分鐘沒有控制命令時，程序會停止並清理自己的暫存與子程序。用完立刻 `stop`，等原本的 `serve` 結束後就能開啟下一份。

### 重活槽記憶體門檻與預留

`web-slot` 排隊工具於取得槽位後檢查 `/proc/meminfo` 的 `MemAvailable`：預設單槽為 `max(6144 MiB, ceil(MemTotal × 3/8))`，雙槽（`--both`）為 `max(6144 MiB, ceil(MemTotal × 5/8))`；若設定 `WEB_SLOT_MIN_AVAIL_MB` 則以覆寫值為準。

若機器上有長時間佔用固定記憶體的程序，可在 `$WEB_SLOT_LOCK_DIR/reserve/<名稱>.lock`（預設 `/var/tmp/locks/reserve/`）寫入單行 `mib=<正整數>`，並於執行期間對該檔持有排他 `flock`（`LOCK_EX`）。`web-slot` 以非阻塞共享鎖試探有效預留，累計總量 `R` 後將雙槽門檻放寬為 `max(單槽門檻, 原雙槽門檻 - min(R, max(0, 原雙槽門檻 - ceil(MemTotal × 5/12) - 1024 MiB)))`（單槽門檻與 `WEB_SLOT_MIN_AVAIL_MB` 覆寫不受影響）；預留程序結束或異常終止時鎖自動釋放。

同源轉發與常駐鎖使用 Node 內建測試工具：`node --test scripts/preview/dev-web-proxy.test.mjs scripts/preview/dev-web-lock.test.mjs`。鎖的測試使用暫存目錄。

## 寫一個預覽腳本

```js
import { click, fill, run, waitText } from '../../scripts/preview/kit.mjs';

await run(async ({ backend, eachView }) => {
  const session = await backend.startSession({ agent: 'claude' });
  await backend.api('POST', `/sessions/${session.id}/queue`, { text: '一直工作' }); // 停在工作中
  await eachView(
    async ({ page, view, shoot, check }) => {
      await waitText(page, '工作中');
      await click(page, view, '更多操作', { role: 'button', exact: true });
      check('菜单里有「管理会话」', await waitText(page, '管理会话').then(() => true, () => false));
      await shoot('menu');
    },
    { open: { hash: `#/s/${session.id}` } },
  );
});
```

`run(main)` 負責讀參數、啟動測試後端與瀏覽器、寫報告，不論成敗都收尾；`eachView(fn, { open })` 對每種畫面開一個新分頁並登入，`open` 可以是 `openApp` 的參數或「照畫面傳回參數」的函式（例如每種畫面建一個新團隊）。單一畫面出錯時記一項失敗、截一張 `error-<畫面>.png`，接著跑下一種。

## 提供的東西

測試後端（`startBackend`，`run` 會自動呼叫）：

- 暫存目錄（`/var/tmp/preview-run-*`，先經 `realpath` 正規化，結束、啟動失敗或中斷後都會刪除，除非指定 `--keep`；呼叫端顯式傳入 `root` 時一律不刪該目錄）放資料目錄、假的 HOME、`CLAUDE_CONFIG_DIR`、`CODEX_HOME`、一個有提交的 git 專案；`--listen 127.0.0.1:0`，從輸出讀實際的埠；建立登入憑據。
- 環境拿掉這個會話自己的 `TAP_CODE*`、`CLAUDE*`、`ANTHROPIC*`、`DISABLE_TELEMETRY`、`GIT_*` 等變數（避免子程序不寫對話紀錄或污染外部倉庫）。
- 預設 `TAP_CODE_HOLD=0`：後端自己開終端，結束後端時 CLI 跟著結束。要測保管程序時 `run(main, { hold: true })`。
- 外層的 `TAP_CODE*` 一律濾掉；要給測試後端設定時明確傳入，例如 `run(main, { env: { TAP_CODE_POOL_FETCH_INTERVAL_SECS: '5' } })`、`startBackend({ ..., env })`。
- `backend.api(method, path, body)`、`sessions()`、`live(id)`（會話這一刻的狀態只在清單裡有）、`ensureProject()`、`startSession({ agent })`、`createTeam({ name, members })`（叫醒統籌並等它空閒，傳回 `{ teamId, leaderId }`）、`cliLog()`（送到假 CLI 的每一則訊息）。
- 收尾 `stop()`：先經接口結束還在跑的會話，再結束後端，最後照跳脫過正規特殊字元並帶結尾邊界的資料目錄（`tap-code-server --data-dir <資料目錄>`）與標記（`--preview-root=<目錄>`）結束保管程序與假的 CLI。啟動失敗時立即收尾並刪除暫存目錄，確保程序正常結束、不佔用 `web-slot`；收到 `SIGINT`（結束碼 130）／`SIGTERM`（143）／`SIGHUP`（129）時會寫出標明中斷的報告、收掉程序並刪除暫存目錄；`run` 正常結束前也會檢查沒有留下程序並記成報告的一項。

假的 CLI（`fake-cli.mjs`，PATH 裡的 `claude`、`codex`、`agy`）：

- 都回應 `--version`（執行內核照版本決定掛哪些 hook，不回應的會讓開會話多等 5 秒）。
- 三種 CLI 均支援「一直工作」（停在工作中）、「等你」（要求批准、停在等你，批准或拒絕後完成）與一般訊息（回一句「已处理：…」後做完）；Claude Code 另支援「提问卡」或 `FAKE_ASK_QUESTION:<JSON>`（經 `PermissionRequest` hook 送出 `AskUserQuestion` 提問卡，停在等你直到頁面作答）。
- Claude Code 寫對話紀錄與程序登記，經 `PermissionRequest` hook 送審批；Codex 寫 `$CODEX_HOME/sessions/.../rollout-*.jsonl`（保持檔案開啟供執行內核綁定）並透過 OSC 7501 與 `PermissionRequest` hook 回報忙閒與審批；agy 經 `statusLine` 回報狀態。

頁面（Playwright）：

- `openApp(browser, backend, view, { hash })`：新分頁（畫面大小、深淺色、觸控），擋外部字型，打開讀屏樹，等到登入頁或主畫面出現後決定是否填憑據登入，前往 `hash`；會話頁的輸入權在別處時按「切换到这台」與「确认切换」。
- `openSettings(page, view, '外观')`：打開設定與某個分類（手機上側欄收著時先點左上角）。
- `openTeamPage(page, view, { teamName, tab = '面板' })`：從側欄打開團隊並切換至「面板」「团队动态」或「对话」分頁（未傳 `teamName` 時直接於目前統籌頁切換分頁）。
- `openTeamSettings(page, view)`：在統籌會話頁打開「团队设置与归档」。
- `find`、`click`、`fill`、`reveal`：依讀屏標籤找元件。字串優先等完全相同（`score=0`），等不到才退回開頭相同（`score=1`）或包含（`score=2`）；提示與占位字僅在 `{ loose: true }` 時比對。同分有兩個以上候選時會報錯並列出候選（可改用更精確標籤、`{ exact: true }` 或 `{ nth }`）。頂端列等已在視窗內的按鈕不捲動直接點擊；捲動結束後仍在視窗外時直接報錯，不對畫面外座標點擊；停用的元件不點。
- `waitText(page, '已保存')`、`waitText(page, '…', { gone: true })`：等待文字出現或消失。
- 找不到或逾時都丟出錯誤，附上目前畫面上的讀屏標籤清單。
- `collectTexts(page, view)`：邊捲邊收集整頁的說明句（數某句話出現在幾條說明裡），最後捲回頂端。
- `shoot(name)`（在 `eachView` 裡）、`check(name, ok, detail)`：截圖與記錄檢查。

## 團隊流程預覽與壓力樣本（`flow-seed.mjs`）

`scripts/preview/flow-seed.mjs` 只對測試後端的暫存資料目錄灌入團隊流程資料，供流程分頁的預覽與壓力驗收使用；**不得寫入正式產品或正式資料庫**。工具內建安全防護：

- 路徑解析（含符號連結）必須位於暫存根目錄（`/tmp`、`/var/tmp`、`os.tmpdir()`）的子目錄內，明確拒絕 `/var/lib/tap-code`、家目錄、`$XDG_DATA_HOME` 與呼叫會話的 `$TAP_CODE_DATA_DIR`。
- 探測 `<data-dir>/hooks.sock`、`holders/*.sock` 與執行中的 `tap-code-server` 程序，後端正在使用該目錄時拒絕寫入。

內建三種情境：

- `prototype`：對應原型的 4 項開放需求（R1 Windows 端支持、R2 私有版发布、R3 会话断线恢复、R4 团队面板优化）：3 人執行（小林 `codex`、阿泽 `claude`、小禾 `agy`）、1 人排隊（阿宁）、介面審查通過且核心待審、初審要求修改且返工 1 次（原任務含重試）後複審排隊、整合驗證失敗（`vj-42`）、一張統籌提問卡，另附 1 筆未歸屬任務（T12）與 1 個已取消需求（R5）。
- `stress`：20 個開放需求（R1～R20）、200 個任務（含已結束／已取消需求與未歸屬任務），混合並行執行、排隊、等待資源、2～3 輪返工、重試、部分／完整審查、整合驗證通過／失敗／歷史、受阻任務與開放看守事故，成員跨需求重複負責。
- `steps`：原型的需求、成員與任務（團隊 `team-flow-steps`，主鍵換成自己的，可與原型灌進同一個暫存目錄），再加統筹記下的流程記錄（需要能記錄階段、計畫步驟與依賴的內核）：
  - 任務階段：方案（T45，原名「复现」）、開發（T40、T41 原名「移植」、T44、T46、返工的 T47 沿用上一輪）、審查（T48）、整合驗證（T53，新增、已完成）、交付（T54，新增、已取消，原名「上传」）；T49 與未歸屬的 T12 沒記，計入 `stageNotRecorded`。
  - 計畫步驟 S1～S11：計畫中、完成（S1）、不適用（S4）、取消（S6）都有；S7、S8、S10 經派工接到 T47、T48、T53，狀態照任務算。
  - 依賴 L1～L10：同需求內（L1 T46 等 T45 完成）、跨需求的需求層級（L7 R3 等 R2 合入）、已滿足與未滿足、S3 等兩筆只滿足一筆（L4 T40 通過、L5 T41 完成）、已移除（L8，不在快照裡）、步驟當前置（L2 不適用的 S4、L3 完成的 S1）、一端是接到任務的步驟（L10 S9 等 S8；S8 接到 T48、同在審查欄而不列出，`beforeAnchor` 是 `task:T48`）。
  - 寫法：照統筹命令（`team assign --stage/--stage-name/--step`、`team step add|skip|set`、`team depend add|remove`）的順序在 `replayPlanCommands` 重播，套用 `server/src/teams/flow_records.rs` 的寫入檢查（含成環檢查的兩種隱含等待：返工任務 → 原任務、任務與步驟 → 所屬需求；接上步驟時也查）後離線寫入，不符合就拋錯。選離線寫入是因為：其餘資料本來就離線寫、時刻固定；正式命令要在統筹會話的程序樹裡呼叫（照 peer PID 認呼叫者），`--no-live` 沒有 CLI；而且下面這一筆只能離線寫。
  - 唯一的例外 L9：`wait:D1` 加 `decided`（S2 安装测试等統筹提問卡的決定）以離線紀錄模擬未知目標引用：讀到時 `before`、`satisfied` 是 `null` 並計入 `unknownReference`，前端照它畫「关联未知」。

### 命令列用法

```bash
# 1. 離線灌入暫存資料目錄（尚未初始化時會先用 tap-code-server 跑正式遷移）
node scripts/preview/flow-seed.mjs seed \
  --data-dir /var/tmp/my-preview/data \
  --scenario prototype \
  --server server/target/debug/tap-code-server

# 2. 端對端驗證：自動建立暫存目錄、灌入資料、起測試後端（--listen 127.0.0.1:0）、
#    喚醒假 CLI 進入真實忙碌並開出統籌提問卡、核對 API（含 /flow 若內核支援）後收尾並檢查無殘留程序
node scripts/preview/flow-seed.mjs verify \
  --server server/target/debug/tap-code-server \
  --scenario all
# 省略假 CLI 喚醒（僅核對離線資料庫與 API）時加 --no-live

# 3. 取前端測試的樣例：verify 時把每個情境的 /flow 快照存成 <目錄>/<情境>.json
#    （app/test/fixtures/flow/steps.json 就是這樣從 live 模式取的）
node scripts/preview/flow-seed.mjs verify \
  --server server/target/debug/tap-code-server \
  --scenario steps --save-flow /var/tmp/my-preview/flow
```

### 在預覽腳本中匯入

```js
import { startSeededBackend } from './flow-seed.mjs';

const { backend, seeded, live } = await startSeededBackend({
  server: opts.server,
  app: opts.app,
  bridge: opts.bridge,
  scenario: 'prototype', // 或 'stress'、'steps'
  live: true,            // 喚醒執行成員停在忙碌、統籌開出 AskUserQuestion 提問卡
});
try {
  // seeded.teamId、live.leaderId、live.executingSessionIds、live.approvalId
} finally {
  await backend.stop();
  backend.cleanup();
}
```

執行證據與限制說明：

- 離線灌入（`seedDataDir`、`seed`、`verify --no-live`）會寫入完整的結構化證據（`team_task_attempts` 的 `write_state='written'` 與 `confirmed_at`、`team_watchdog_work.turn_open=1` 且 `concluded_at IS NULL`、`team_tasks.status='running'`）；此時沒有執行中的假 CLI，`summary.executingMembers` 為 0。
- `startSeededBackend({ live: true })`（與 `verify` 預設）分三階段建立與核心 `attempts::replace_session` 一致的即時執行證據，且嚴格遵守「後端執行中不寫資料庫」：
  1. 先只灌入專案、團隊與成員，啟動暫時測試後端喚醒目標執行成員並跑一輪就緒對話，取得真會話 ID 與原生對話 ID（`agentSessionId`），接著完全停止暫時後端並確認無殘留程序；
  2. 在離線狀態經 `assertSafeTempDataDir` 與 `assertDataDirNotInUse` 檢查後寫入完整情境，讓執行中任務的嘗試同時綁定真會話 ID 與 `conversation_id`；
  3. 啟動最終測試後端，恢復上述執行成員（核心 `attempts::replace_session` 因 `conversation_id` 相同而自動將已寫入的嘗試搬到恢復後的真會話）並送入「一直工作」停在 `CliState::Busy`，最後才喚醒統籌開出 `AskUserQuestion` 提問卡（重啟後才開啟，不會被標成過期）。
- 若單獨呼叫 `seedDataDir` 後再啟動後端直接喚醒 `pending:*` 席位，核心的 `attempts::replace_session` 不會把 `pending:*` 上已寫入的嘗試搬到新對話；預覽與驗收請一律使用 `startSeededBackend({ live: true })`。
- `verify` 在核心回報 `capabilities.teamFlow` 時會核對 `/flow` 的 `summary`（原型與 `steps`：`executingMembers=3`、`queuedMembers=1`、`userPending.items=1`、`userPending.unknownTargets=1`、`failures=1` 且首位為 `R4`；`stress`：`executingMembers` 與 `livePlan` 一致、`userPending.items=1`、`failures>=1`）。
- `steps` 另由 `checkStepsFlow` 照 `STEPS_EXPECTED` 核對，不符時一次列出全部：
  - `capabilities.stages` 是 `explicit`、`explicitDependencies` 是 `true`；
  - 各需求的 `next`（R1 `S2`、`S3`，R2 `S5`，R3 `S9`，R4 `S11`）；
  - 11 個步驟節點的需求、階段、記錄的 `status`、`state`、`stateReason`、`taskCode`、`taskNode` 與在哪個需求底下；
  - 9 個任務的階段與原名，T12、T49 是 `other`、`notRecorded`；
  - 幾個欄的 `state` 與 `nodes`（接到任務的步驟只列任務、取消的步驟不列、不適用）；
  - 依賴只有 L1～L7、L9、L10（已移除的 L8 不在）、兩端、畫的節點（`beforeAnchor`、`afterAnchor`，L10 的前置畫在 T48 上，其餘與兩端相同）、所屬需求、條件與 `satisfied`，S3 的兩筆只滿足一筆；畫的節點都在某一欄、`unowned` 或需求裡；
  - `gaps` 只有 `legacyTasksWithoutRequirement`、`stageNotRecorded`（T12、T49）與 `unknownReference`（`dependency:L9` 的 `before`）；
  - 步驟與依賴的 `createdBy` 是統筹現在的會話 ID（live 模式是喚醒後的真會話）。
  - `--no-live` 時沒有執行證據，接到執行中、排隊任務的 S7、S8 與 R3 審查欄只核對節點，不核對狀態。
- 單元與防護測試：`node --test scripts/preview/flow-seed.test.mjs`。

## 團隊動態的群聊（`team-group-chat.mjs`）

接真的測試後端：先以接口做出 13 件派工的歷史並把時間拉開，再做出工作中、等你批准、等你回答、受阻、看守異常、驗證失敗與額度用完七種現況。

| 用法 | 做什麼 |
|---|---|
| 不加參數 | 灌好資料後照 `--views` 截最新處、往上三段、只看異常與只看等你處理 |
| `--serve` | 只灌資料並掛著（最多 30 分鐘），位址寫在 `<out>/live.json`，刪掉該檔即結束；加 `--act` 時另有兩位停在信任資料夾的成員 |
| `--attach <live.json>` | 連到上面那一份截圖，改版面後不必重灌 |
| `--act` | 只用第一種畫面，逐一按下會改變狀態的操作並向後端核對；會用掉現況，電腦與手機各灌一份（兩邊按的選項不同）。`--only 停止,恢复`（檢查名稱冒號前的字）可只跑其中幾項 |
| `--long` | 把團隊動態換成 100 則與 1000 則合成資料，比較捲動時每一格的間隔 |

## 問的那句停在頁頂與右緣縮影（`question-pin.mjs`）

接真的測試後端與假的 Claude Code，照它的紀錄格式寫一段二十四輪的長對話：截捲動中、被下一句推走、點了回到開頭、滑過與拖動縮影、提問清單、手機捲動與按住拖動。推走的那一段另存十八張逐格截圖（`<out>/push/`），並量每一格的位置，少於十格量得到就算失敗。改了停頂、縮影或對話清單的捲動時跑這一支。

## 之前各任務踩過的坑（工具已處理）

- Flutter 網頁版的讀屏樹預設是關的，要點 `flt-semantics-placeholder` 打開；畫面外太遠的列不在讀屏樹裡，要捲過去才找得到。
- 讀屏標籤常跟畫面上的字不完全一樣：入口列的名稱連著右邊的值（「团队规则 沿用默认规则」）、手機頁標題、全形逗號與冒號、「…」。所以字串比對會先等完全相同，等不到才退回開頭相同與包含，並先整理全形標點。
- 開關列的說明在提示（aria-description）裡，不在名稱裡；只看名稱會以為說明不見了。
- 節點的 textContent 含子節點的字：照整頁文字數某句話會重複計算，要用最底層的節點（`collectTexts`）。
- 新分頁算另一台裝置：會話頁要先「切换到这台」，之後還有「确认切换」對話框。
- 鍵帽等 TapButton 的語意節點沒有停用標記（aria-disabled）；要判斷停用，看送出的結果（例如 `cliLog()`）或截圖。
- 等待用輪詢加逾時，不用固定的 sleep；編譯機負載高時頁面載入可能要幾十秒。
- 團隊詳情的 JSON 是攤平的摘要（規則等欄位在最上層），攔截請求改資料時別包在 `team` 裡；能接真的後端就不要攔截。
