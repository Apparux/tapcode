# 插件規範（插件 API 第 2 版）

Flutter 是唯一客户端，内置插件在 `app/lib/plugins/` 执行 Dart 实现。本文保留的 JavaScript 沙箱与 React 宿主约定属于历史接口，当前客户端不执行第三方 JavaScript 插件。`plugins/` 的清单、数据与既有构建资源继续保留供接口相容与 Dart 资源生成使用；新增能力须接入现有 Flutter 组件，不建立替代客户端。

給插件的作者，以及做插件的 Agent。照這份做，應該能做出驗證通過、權限剛好夠用、不拖慢畫面的插件。先讀 `security.md`。

插件分兩種，放在 `plugins/` 的兩個子資料夾，用同一份清單格式：

|            | 預設插件                                                                        | 自己做的插件                                  |
| ---------- | ------------------------------------------------------------------------------- | --------------------------------------------- |
| 放在       | `plugins/default/<id>/`                                                         | `plugins/custom/<id>/`                        |
| 在哪裡執行 | 頁面裡（信任，跟核心一樣快）                                                    | 沙箱 iframe（不能連網、碰不到頁面與登入資訊） |
| 程式       | `src/main.ts`，`npm run build:plugins` 打包成 `dist/`（可以拆塊、帶樣式與字型） | 打包好的單一 `.js`                            |
| API        | `activate(tap)`，型別 `plugins/tap-plugin.d.ts`（`TapPageApi`）                 | 全域的 `tap`，型別 `api/tap-plugin.d.ts`      |

核心不認得任何一個插件，只提供宿主與接點：預設插件的宿主在 `web/src/extensions/pluginHost.ts`，沙箱在 `web/src/extensions/sandboxHost.ts`。Tap-Code 帶的「代码高亮」「图表与公式」「语言转换」都是預設插件，程式與程式庫在各自的資料夾裡。

下面的「執行環境」「權限」「擴充點」「時限與上限」講的是自己做的（沙箱裡的）插件；預設插件在頁面裡執行，用 `TapPageApi`，不受沙箱的限制，但同樣不能控制 CLI（S-08）。

## 插件是什麼

插件是**跑在沙箱裡的一段程式**，加上一份清單（`plugin.json`）。清單宣告兩件事：

- 它要接上哪些**擴充點**（contributes），例如「畫 mermaid 程式碼區塊」「輸入卡上的一個按鈕」。
- 它要哪些**權限**（permissions），例如「看得到輸入框的草稿」。

Tap-Code 的宿主負責把插件放到介面上、轉送資料、檢查權限、過濾輸出。插件自己碰不到 Tap-Code 的頁面。

## 執行環境

- 每個插件一個隱藏的沙箱 iframe（`sandbox="allow-scripts"`，opaque origin）。
- 先載入核心的 `tap-runtime.js`，再載入插件的 `entry`（通常是 `main.js`）。全域有 `tap`，型別在 `api/tap-plugin.d.ts`。
- 沙箱第一次用到時才建立，例如畫面上第一次出現它能畫的程式碼區塊、第一次按它的按鈕。停用或卸載時關掉。
- 不能連網（`connect-src 'none'`）、不能開新視窗、不能跳轉、不能用 `eval` 與 `new Function`。可以用 WebAssembly。
- 有 DOM（Mermaid 這類要量文字大小的程式庫能用），但畫面看不見；要給人看的東西用擴充點傳回，或用面板。
- 讀不到 Tap-Code 的瀏覽器儲存；自己的資料用 `tap.storage`。
- 面板頁（`panels`）與設定頁（`settingsPage`）是另外的可見沙箱 iframe，同樣有 `tap`，再加上 `tap.panel`。

## 檔案結構

自己做的插件：用部署腳本裝的 Tap-Code 讀資料目錄的 `plugins/<id>/`（例如 `/var/lib/tap-code/plugins/<id>/`，每個發佈版本的 `plugins/custom` 連到那裡，換版本不受影響）；從原始碼直接執行時是倉庫的 `plugins/custom/<id>/`。在倉庫裡做好、檢查過再複製過去。

```text
plugins/custom/<id>/
├── plugin.json      # 清單，必須有（schemas/plugin.schema.json）
├── main.js          # 主程式：打包好的單一檔案（ES2022，可以是 module）
├── panel.html       # 選用：面板頁
├── settings.html    # 選用：自己畫的設定頁
├── assets/          # 選用：圖檔、字體、wasm
├── src/             # 原始碼（main.js 是壓縮過的就必須附上，S-23）
├── README.md        # 必須有：做什麼、每個權限的用途、授權與致謝
└── LICENSE          # 必須有
```

| 上限       | 值    |
| ---------- | ----- |
| 整個資料夾 | 10 MB |
| 單一檔案   | 5 MB  |

可收的檔案種類：`.js`、`.mjs`、`.map`、`.html`、`.css`、`.json`、`.svg`、`.png`、`.webp`、`.jpg`、`.woff2`、`.wasm`、`.md`、`.txt`，以及 `LICENSE`。不得有可執行檔、符號連結或隱藏檔。

## plugin.json

```json
{
  "$schema": "../../docs/extensions/schemas/plugin.schema.json",
  "id": "csv-table",
  "name": "CSV 表格",
  "version": "1.0.0",
  "apiVersion": 2,
  "author": "你的名字",
  "license": "MIT",
  "icon": "table",
  "summary": "把回复里的 csv 代码块画成表格",
  "entry": "main.js",
  "permissions": ["markdown.render"],
  "contributes": {
    "markdownRenderers": [
      { "language": "csv", "aliases": ["tsv"], "output": "html", "title": "表格" }
    ]
  },
  "engines": { "tap-code": ">=0.40.0" }
}
```

| 欄位                                                   | 必填 | 說明                                                                                       |
| ------------------------------------------------------ | ---- | ------------------------------------------------------------------------------------------ |
| `id`                                                   | 是   | 小寫英文、數字與連字號，2–40 個字，必須和資料夾名稱一樣；不得以 `tap-`、`official-` 開頭。 |
| `name`                                                 | 是   | 顯示的名稱（介面用簡體中文）。                                                             |
| `version`                                              | 是   | 語意化版本。                                                                               |
| `apiVersion`                                           | 是   | 固定 `2`。                                                                                 |
| `license`                                              | 是   | SPDX 授權代號。                                                                            |
| `entry`                                                | 是   | 主程式的路徑。                                                                             |
| `permissions`                                          | 是   | 要的權限，可以是空陣列；只寫用得到的。                                                     |
| `contributes`                                          | 是   | 接上的擴充點，至少一個。                                                                   |
| `icon`                                                 | 否   | Lucide 圖示名稱（kebab-case），插件市場與按鈕用。                                          |
| `author`、`summary`、`description`、`homepage`、`tags` | 否   | 插件市場顯示的資訊。                                                                       |
| `engines.tap-code`                                     | 否   | 支援的 Tap-Code 版本範圍。不合的插件列出來，但不能裝。                                     |

## 權限

| 權限                 | 拿到什麼、能做什麼                             | 什麼時候                                      |
| -------------------- | ---------------------------------------------- | --------------------------------------------- |
| `markdown.render`    | 它宣告的語言的程式碼區塊原文；傳回要顯示的內容 | 畫面上要畫那種區塊時                          |
| `markdown.highlight` | 程式碼區塊的原文與語言；傳回上色的片段         | 畫面上要畫程式碼區塊時                        |
| `composer.read`      | 輸入框裡的草稿                                 | 只在你按它的按鈕、或它的轉換被觸發時          |
| `composer.watch`     | 輸入框裡的草稿                                 | 你打字時（停手 300ms 後），只給開著的同步預覽 |
| `composer.write`     | 換掉輸入框裡的草稿（不會送出）                 | 只在回應你的操作時                            |
| `message.read`       | 一則回覆（最後的回答）的原文與這一輪的提問     | 只在你從那則回覆的「更多」選它時              |
| `storage`            | 自己的資料（最多 1 MB，手機與電腦共用）        | 隨時                                          |
| `notify`             | 畫面上方的提示（每分鐘最多 6 則）              | 隨時                                          |
| `panel`              | 在右側欄（手機上是底部的面板）顯示自己的畫面   | 你打開它時                                    |

| 編號 | 規則                                                                                                                                                                                                                                                                                |
| ---- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| P-01 | 只要用得到的權限（S-22）。檢查工具會列出宣告了、但程式裡沒用到對應 API 的權限。                                                                                                                                                                                                     |
| P-02 | 擴充點需要的權限一定要宣告，否則驗證失敗：<br>• `markdownRenderers` → `markdown.render`<br>• `highlighters` → `markdown.highlight`<br>• `draftTransforms` → `composer.write`<br>• `draftPreviews` → `composer.watch`<br>• `messageActions` → `message.read`<br>• `panels` → `panel` |
| P-03 | 沒有權限的呼叫會被拒絕（Promise reject，錯誤代碼 `permission-denied`）。程式要能處理被拒絕的情況。                                                                                                                                                                                  |
| P-04 | 沒有任何權限能拿到：登入資訊、伺服器 API、終端、送出訊息、批准權限、CLI 的選單、其他會話、其他插件的資料、連網（S-08、S-13）。                                                                                                                                                      |

## 擴充點

每個擴充點都要在 `contributes` 宣告，並且在 `main.js` 用 `tap` 註冊處理函式。宣告了卻沒註冊的，介面上照樣出現，但會提示「插件没有回应」。註冊了卻沒宣告的，不會生效。

### markdownRenderers：畫某種程式碼區塊

```js
tap.markdown.registerRenderer('csv', ({ source }) => ({ kind: 'html', html: toTable(source) }));
```

- 回覆、檔案預覽、計畫裡標了這個語言的程式碼區塊，交給插件畫。
- 畫好之前照原文顯示，畫壞了也照原文顯示。
- `output` 決定能傳回哪一種：

| `output` | 傳回                         | 顯示方式                             |
| -------- | ---------------------------- | ------------------------------------ |
| `html`   | `{ kind: 'html', html }`     | 過濾後插進正文，沿用正文的樣式       |
| `svg`    | `{ kind: 'svg', svg }`       | 當成圖片顯示，點了放大               |
| `mathml` | `{ kind: 'mathml', mathml }` | 過濾後插進正文，跟著正文的字體與顏色 |
| `text`   | `{ kind: 'text', text }`     | 等寬字體                             |

任何一種都可以傳回 `{ kind: 'error', message }`：照原文顯示，底下附這句說明。

- 數學公式：核心負責辨認 `$…$`、`$$…$$`、`\(…\)`、`\[…\]` 與 ` ```math `（照 Pandoc 的規則）。宣告 `language: "math"`、`inline: true` 的插件就會收到行內與獨立的公式；`inline` 為真時是行內。

| 編號 | 規則                                                                                                                                                                                                                                                                                                                                        |
| ---- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| P-10 | 畫的函式必須是純函式：同樣的輸入一定得到同樣的輸出。核心照插件版本、語言、原文、深淺色快取結果。                                                                                                                                                                                                                                            |
| P-11 | 時限 3 秒，輸入最多 200 KB（更長的不會送來），輸出最多 2 MB。                                                                                                                                                                                                                                                                               |
| P-12 | HTML 由核心照白名單過濾：<br>• 可以留的標籤：段落、清單、表格、`code`、`pre`、`strong`、`em`、`br`、`hr`、`figure`、`figcaption`、`details`、`summary`、`a`（只收 `http`、`https`）、`img`（只收 `data:`）。<br>• class 只留 `tc-` 開頭的工具類別，`style` 屬性一律拿掉。<br>• 想要不同的樣子，用正文原本的樣式或工具類別，不要自己帶 CSS。 |
| P-13 | SVG 一律當成圖片，所以裡面的程式不會執行、外部資源不會載入。顏色用 `input.theme.tokens` 的值，不要用 CSS 變數（圖片裡讀不到）。                                                                                                                                                                                                             |
| P-14 | MathML 只留數學標籤與它們的屬性。KaTeX 用 `output: 'mathml'` 即可。                                                                                                                                                                                                                                                                         |
| P-15 | 原文是不可信的輸入（S-26）：轉成 HTML 前要跳脫；圖表程式庫開最嚴格的安全設定。                                                                                                                                                                                                                                                              |

### highlighters：程式碼上色

```js
tap.markdown.registerHighlighter(({ code, language }) => tokenize(code, language)); // [{ text, scope? }] 或 null
```

- 傳回片段的陣列，`scope` 是 `keyword`、`string`、`number`、`comment`、`function`、`type`、`attr`、`meta`、`add`、`del` 之一。核心照主題的 `--hl-*` 上色，所以顏色跟著主題，插件不管顏色。
- 傳回 `null` 表示認不得這個語言，照原樣顯示。

| 編號 | 規則                                                         |
| ---- | ------------------------------------------------------------ |
| P-20 | 所有片段的 `text` 接起來必須等於原文，否則丟棄、照原樣顯示。 |
| P-21 | 時限 1 秒；超過 60 000 字的區塊不會送來。                    |
| P-22 | 同時只用一個上色插件：裝了兩個時，你在設定裡選一個。         |

### composerActions：輸入卡上的按鈕

```js
tap.composer.onAction('count', ({ draft }) => ({ notice: `共 ${[...(draft ?? '')].length} 字` }));
```

- 出現在輸入卡的「+」選單裡（電腦上也可以放到工具列），顯示 `title` 與 `icon`。
- `draft` 只在有 `composer.read` 時才有值。
- 傳回 `{ draft }` 換掉草稿（要有 `composer.write`），或 `{ notice }` 提示一句（要有 `notify`）。

### draftTransforms：改寫草稿

```js
tap.composer.onTransform('to-traditional', ({ draft }) => ({ draft: convert(draft) }));
```

- `on: "send"`：你按送出時先改寫再送。你要在插件設定裡打開才會生效；每次送出，輸入卡下方都會標出「已转换」。
- `on: "manual"`：出現一個轉換按鈕，按了才改寫。

| 編號 | 規則                                                                                         |
| ---- | -------------------------------------------------------------------------------------------- |
| P-30 | 時限 3 秒。逾時或出錯時照原稿送出，並提示「转换没有完成，已按原文发送」。                    |
| P-31 | 不得改變草稿的意思，只做你說明過的轉換（例如簡繁轉換、格式整理）。改寫的結果在送出前看得到。 |
| P-32 | 不能決定要不要送出，也不能自己觸發送出（S-08）。                                             |

### draftPreviews：輸入時的同步預覽

```js
tap.composer.onPreview('traditional', ({ draft }) => (draft ? { text: convert(draft) } : null));
```

- 輸入框下方的一塊預覽，你可以在設定裡收起。停手 300ms 後呼叫，時限 1 秒。

### messageActions：回覆的「更多」選單

```js
tap.messages.onAction('summarize', ({ reply }) => ({
  show: { title: '要点', text: summarize(reply), markdown: true },
}));
```

- 出現在每則回覆底下「…」的選單裡。
- 你選了才會收到那則回覆（最後的回答）與這一輪的提問。
- 傳回 `{ show }`：在小框顯示結果，可以複製或放進輸入卡。
- 傳回 `{ draft }`：放進輸入卡（要有 `composer.write`），不會送出。
- 時限 15 秒。

### panels：面板

- 右側欄多一個分頁（手機上是底部拉起的面板），內容是插件的 `page`，在可見的沙箱 iframe 裡。
- 面板頁可以用 `tap.theme.current()` 拿到主題的變數值來配色，用 `tap.panel.onResize` 跟著大小變化。
- 面板不能蓋住核心的畫面，也不能自己打開；你點了才顯示。

### settings 與 settingsPage：設定

- `contributes.settings`：由核心畫設定頁。
  - 型別有 `string`、`number`、`integer`、`boolean`、`string[]`，可以有 `enum`、`enumTitles`、`minimum`、`maximum`、`maxLength`、`multiline`。
  - 值存在 `plugin-data/<id>/settings.json`，手機與電腦共用，用 `tap.settings.get()` 讀。
- `contributes.settingsPage`：設定太複雜時（例如個人詞庫），自己畫設定頁，在沙箱 iframe 裡；用 `tap.storage` 存資料。

## 時限與上限

| 呼叫                   | 時限  | 其他上限                 |
| ---------------------- | ----- | ------------------------ |
| 畫程式碼區塊           | 3 秒  | 輸入 200 KB、輸出 2 MB   |
| 上色                   | 1 秒  | 輸入 60 000 字           |
| 輸入卡按鈕、回覆的動作 | 15 秒 | 結果 1 MB                |
| 改寫草稿               | 3 秒  | 結果 1 MB                |
| 同步預覽               | 1 秒  | 結果 64 KB               |
| 儲存                   |       | 整份 1 MB，鍵最長 200 字 |
| 提示                   |       | 每分鐘 6 則              |

逾時的呼叫會被丟棄（照原樣顯示或取消）。同一個插件 1 分鐘內連續出錯 5 次，暫時停用到重新整理（S-10）。

## 效能

| 編號 | 規則                                                                                                    |
| ---- | ------------------------------------------------------------------------------------------------------- |
| P-40 | 手機很在意記憶體：沙箱只在用到時建立，大的程式庫在第一次用到時才載入（例如 `import('./mermaid.js')`）。 |
| P-41 | 畫與上色會被頻繁呼叫：不要在每次呼叫時重新初始化程式庫。                                                |
| P-42 | 不要在背景跑計時器或迴圈；沒有呼叫時插件應該是閒著的。                                                  |

## 開發與檢查

1. 從範本開始（之後有 `tap-code-server ext new plugin <id>`），或照 `examples/plugins/` 抄一份。
2. 只改自己資料夾裡的檔案；有原始碼時放在 `src/`，打包成 `main.js`。
3. 跑 `node scripts/ext-check.mjs plugins/<id>`：沒有錯誤才算通過（退出碼 0）。它會檢查：
   - 清單、檔案種類與大小
   - 擴充點與權限是否對得上
   - 有沒有用到沙箱裡不能用的 API（`fetch`、`XMLHttpRequest`、`WebSocket`、`eval`、`new Function`、`window.open`、`parent`、`top`）
4. 在「设置 → 插件 → 开发者模式」載入資料夾。改了檔案會自動重新載入，紀錄（`tap.log`）也在那裡看。
5. 照擴充點逐一試過：
   - 正常的輸入、空的輸入、很長的輸入、亂七八糟的輸入。
   - 深色與淺色主題；手機 390×844 與電腦 1280×860。
6. README 寫清楚：做什麼、每個權限的用途、用到的程式庫與授權。

## API 不夠用時

不要改核心，也不要想辦法繞過沙箱。在插件資料夾寫一份 `REQUEST.md`，說明要什麼能力、用在什麼情境、為什麼現有的擴充點做不到。維護者決定要不要加進 API；加了之後，所有插件都能用。

## 預設插件

預設插件的資料夾：

```text
plugins/default/<id>/
├── plugin.json      # 清單（entry 指向 dist/main.js；preinstalled 為 true 時第一次啟動預先裝好，defaultEnabled 為 false 時新安裝預設停用）
├── package.json     # 它自己的相依套件（npm workspaces）
├── build.json       # 選用：建置時另外複製的檔案（例如 KaTeX 的樣式與字型）
├── src/main.ts      # 入口：export function activate(tap: TapPageApi)
├── dist/            # npm run build:plugins 產生（不進 git）
├── README.md
└── LICENSE
```

`activate(tap)` 透過 tap 註冊：程式碼上色（`markdown.setHighlighter`）、公式（`markdown.setMath`）、圍欄區塊畫成圖（`markdown.addBlock`）、自己的樣式（`addStylesheet`），以及輸入卡、設定頁等（見 `plugins/tap-plugin.d.ts`）。停用、卸載或換了新版時，宿主把它加的都拿掉；activate 傳回的函式在那時呼叫。

當初怎麼從核心遷移出來（給以後參考）：

| 插件             | 第 2 版的寫法                                                                                                                                                                                                                                |
| ---------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `code-highlight` | `highlighters: [{ languages: ["*"] }]`，權限 `markdown.highlight`。在沙箱裡用 highlight.js 切成片段。                                                                                                                                        |
| `diagrams`       | 兩個擴充點：<br>• `markdownRenderers: [{ language: "mermaid", output: "svg" }]`<br>• `markdownRenderers: [{ language: "math", output: "mathml", inline: true }]`<br>權限 `markdown.render`。Mermaid 用主題的變數值配色；KaTeX 輸出 MathML。  |
| `lang-convert`   | 擴充點：<br>• `draftTransforms`（`send` 與 `manual`）<br>• `draftPreviews`<br>• `settingsPage`（轉換方向、寫法、個人詞庫）<br>權限 `composer.read`、`composer.watch`、`composer.write`、`storage`。OpenCC 的字典在沙箱裡第一次用到時才載入。 |

## 範例

- `examples/plugins/csv-table/`：`markdownRenderers` 的最小範例（輸出 HTML 表格）。
- `examples/plugins/word-count/`：`composerActions` 與 `messageActions` 的最小範例。

## 規則總表

| 編號      | 一句話                                                                                       |
| --------- | -------------------------------------------------------------------------------------------- |
| P-01–P-04 | 權限：只要用得到的；擴充點需要的一定要宣告；被拒絕要能處理；有些事任何權限都做不到。         |
| P-10–P-15 | 畫程式碼區塊：純函式；時限與大小；HTML、SVG、MathML 的過濾；原文不可信。                     |
| P-20–P-22 | 上色：片段接回原文；時限；同時只用一個上色插件。                                             |
| P-30–P-32 | 改寫草稿：時限與逾時處理；不改意思；不能自己送出。                                           |
| P-40–P-42 | 效能：用到才載入；不重複初始化；沒有呼叫時閒著。                                             |
| S-20–S-27 | 不逃出沙箱；不外送內容；不要多餘權限；不混淆；不遠端更新；把內容當不可信的輸入；不夾帶追蹤。 |
