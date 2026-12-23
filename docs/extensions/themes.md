# 主題規範（主題 API 第 1 版，草案）

給主題的作者，以及做主題的 Agent。照這份做，應該能做出驗證通過、在手機與電腦上都好看的主題。先讀 `security.md`。

## 主題是什麼

主題是**一組設計變數的值**（第一層），必要時再加上**只改外觀的掛勾樣式**（第二層）。主題不含程式，也不能改版面。

- 第一層能做到大部分的事：顏色、圓角、字體、陰影、程式碼配色、半透明面板、漸層背景。
- 第二層只在變數做不到時才用，例如按鈕加墨框、導覽的字全大寫。
- 做不到的事（改版面、改字級、加動畫、碰受保護的畫面）不要硬做，照最後一節提出需求。

## 檔案結構

主題放在服務的主題資料夾（`--themes-dir`：從原始碼直接執行時預設是倉庫的 `themes/`，用部署腳本裝的是正在用的發佈版本的 `themes/`），分兩個子資料夾：

- `themes/default/<id>/`：預設主題（Tap-Code 帶的那幾個）。
- `themes/custom/<id>/`：自己做的主題。跟預設主題同名時不會使用。

用部署腳本裝的 Tap-Code，`custom` 連到資料目錄的 `themes/`（例如 `/var/lib/tap-code/themes/<id>/`）：自己做的主題放那裡，換版本不受影響；在倉庫的 `themes/custom/` 做好、檢查過再複製過去。放進去就出現在主題商店，不用重新部署；裝了沒、啟用沒存在伺服器的資料目錄。官方默認的「默认」（浅色、深色兩套）寫在前端程式碼裡，不在這裡。不想把自己的主題傳上 git，在 `.gitignore` 加上 `/themes/custom/*/`。

```text
themes/custom/<id>/
├── theme.json        # 清單，必須有（schemas/theme.schema.json）
├── theme.css         # 選用：第二層的掛勾樣式
├── fonts/            # 選用：.woff2 字體
├── assets/           # 選用：png、webp、jpg、svg 圖檔
├── README.md         # 必須有：長什麼樣子、參考出處、字體與圖檔的授權
└── LICENSE           # 必須有
```

| 上限        | 值                     |
| ----------- | ---------------------- |
| 整個資料夾  | 2 MB                   |
| `theme.css` | 64 KB，最多 400 條規則 |
| 每個字體檔  | 512 KB                 |
| 每個圖檔    | 512 KB                 |

不得有其他種類的檔案、符號連結或隱藏檔。

## theme.json

```json
{
  "$schema": "../../docs/extensions/schemas/theme.schema.json",
  "id": "paper",
  "name": "纸张",
  "version": "1.0.0",
  "apiVersion": 1,
  "author": "你的名字",
  "license": "MIT",
  "summary": "米白纸底、墨色文字，安静的阅读感",
  "description": "适合长时间阅读回复：纸张的底色、温暖的墨色、细的分隔线。",
  "source": "https://example.com/paper-style",
  "tags": ["浅色", "阅读"],
  "variants": {
    "light": {
      "tokens": {
        "--bg": "#f7f3ea",
        "--surface": "#efe9dc",
        "--fg": "#26221c",
        "--brand": "#8a5a2b"
      }
    }
  },
  "css": "theme.css",
  "fonts": [],
  "assets": [],
  "preview": {
    "bg": "#f7f3ea",
    "surface": "#efe9dc",
    "fg": "#26221c",
    "muted": "#8b8579",
    "accent": "#8a5a2b",
    "bubble": "#e6dcc6",
    "border": "#d9d0bf"
  }
}
```

| 欄位                                                   | 必填 | 說明                                                                                                   |
| ------------------------------------------------------ | ---- | ------------------------------------------------------------------------------------------------------ |
| `id`                                                   | 是   | 小寫英文、數字與連字號，2–40 個字，必須和資料夾名稱一樣。不得是 `light`、`dark`、`system`、`default`。 |
| `name`                                                 | 是   | 顯示的名稱（介面用簡體中文），最多 40 個字。                                                           |
| `version`                                              | 是   | 語意化版本 `MAJOR.MINOR.PATCH`。                                                                       |
| `apiVersion`                                           | 是   | 固定 `1`。                                                                                             |
| `license`                                              | 是   | SPDX 授權代號，例如 `MIT`。                                                                            |
| `variants`                                             | 是   | `light`、`dark` 至少一種；每種有自己的 `tokens`。                                                      |
| `defaultVariant`                                       | 否   | 兩種都有時，這台裝置還沒選過用哪一套：`light` 或 `dark`，沒寫用 `light`。                              |
| `author`、`summary`、`description`、`homepage`、`tags` | 否   | 主題商店顯示的資訊。                                                                                   |
| `source`                                               | 否   | 參考的設計出處，主題頁會顯示連結。                                                                     |
| `css`                                                  | 否   | 第二層樣式檔的名稱，通常是 `theme.css`。                                                               |
| `fonts`                                                | 否   | 主題自帶的字體（見「字體」）。                                                                         |
| `assets`                                               | 否   | 主題用到的圖檔，要逐一列出。                                                                           |
| `preview`                                              | 否   | 主題商店小預覽的七個顏色（`#rrggbb`），畫的是預設的那一套；另一套與沒寫的，核心從變數算。              |

## 深淺色

- 只有 `light` 或只有 `dark`：主題固定那種深淺，例如「液态玻璃」只有深色。
- 兩種都有：每台裝置在主題商店的主題頁選用哪一套：浅色、深色或跟随系统。沒選過用 `defaultVariant`（沒寫用浅色），不會自己跟著系統切換。
- 只在某一套用的掛勾樣式，選擇器開頭接上 `[data-scheme="light"]` 或 `[data-scheme="dark"]`（T-20）。`@media (prefers-color-scheme)` 跟的是系統，不一定是這台裝置選的那一套，不要拿來分深淺。
- 沒寫的變數照官方浅色（`light`）或深色（`dark`）的值，所以只要寫跟官方不一樣的部分。
- `color-scheme` 由核心照變體設定，主題不要寫。
- 終端預設是原生的深色。主題可以帶自己的終端配色（`--term-*`，見「終端」），每台裝置在主題頁選要不要用。
- 手機狀態列的顏色由核心從 `--bg` 取。`--app-bg` 用漸層時，`--bg` 要寫一個接近的單色。

## 第一層：設計變數

完整清單在 `tokens.json`：名稱、型別、說明、官方浅色與深色的值。只有 `themeable: true` 的能寫，寫了就有效果。

常用的幾組：

| 分組       | 變數                                                                                                                   | 用在                                                 |
| ---------- | ---------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------- |
| 顏色       | `--bg`、`--surface`、`--fg`、`--fg-2`、`--muted`、`--muted-fg`、`--border`、`--border-strong`                          | 背景、文字、分隔線                                   |
| 強調       | `--brand`、`--brand-fill`、`--brand-fg`、`--brand-soft`、`--primary`、`--primary-fg`、`--link`、`--ring`               | 品牌色、主要按鈕、連結、輸入框聚焦的邊框             |
| 焦點與選取 | `--focus-ring`、`--focus-ring-width`、`--focus-ring-offset`、`--selection-bg`                                          | 鍵盤焦點的外框、選取文字的底                         |
| 你的訊息   | `--bubble`、`--bubble-fg`、`--bubble-link`、`--bubble-shadow`                                                          | 氣泡                                                 |
| 語意       | `--success`、`--warning`、`--warning-soft`、`--destructive`、`--destructive-fill`                                      | 成功、警告、危險                                     |
| 形狀       | `--radius-xs` … `--radius-xl`、`--radius-pill`                                                                         | 圓角                                                 |
| 層次       | `--shadow-float`、`--shadow-overlay`、`--card-shadow`、`--button-shadow`                                               | 陰影                                                 |
| 按鈕       | `--button-weight`、`--button-transform`、`--button-shadow`、`--button-hover-bg`                                        | 按鈕的字、陰影、滑過的底                             |
| 表面       | `--app-bg`、`--session-bg`、`--sidebar-bg`、`--sidebar-border`、`--panel-bg`、`--panel-backdrop`                       | 漸層背景、透明的會話區、側欄、半透明面板             |
| 輸入卡     | `--composer-bg`、`--composer-border`、`--composer-shadow`、`--composer-ring`                                           | 輸入卡與聚焦時的光圈                                 |
| 程式碼     | `--code-bg`、`--code-fg`、`--code-border`、`--inline-code-bg`、`--hl-*`                                                | 程式碼區塊與上色                                     |
| 終端       | `--term-bg`、`--term-border`、`--term-fg`、`--term-cursor`、`--term-selection`、`--term-black` … `--term-bright-white` | 終端的底、外框、字、游標、選取與 16 色（見「終端」） |
| 引用       | `--quote-pad`                                                                                                          | 引用的內距（畫成方塊時配上掛勾樣式的底色與框）       |
| 文字       | `--sans`、`--mono`、`--ui-letter-spacing`、`--heading-weight`                                                          | 字體、字距、標題粗細                                 |
| 問候       | `--greeting-size`、`--greeting-fg`、`--greeting-paint`                                                                 | 新会话頁的問候：字級、字色、漸層字                   |
| 動畫       | `--ease`、`--dur-fast`、`--dur`、`--dur-panel`                                                                         | 緩動與時間                                           |

`--scale`、`--u`、`--hit`、`--row`、`--key`、`--field-font` 屬於核心：使用者在設定裡調的介面大小與觸控尺寸，主題不得覆寫。

### 值的寫法

照 `tokens.json` 的 `types`：

| 型別             | 寫法                                                                                                                                                                          |
| ---------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `color`          | `#rgb`、`#rrggbb`、`#rrggbbaa`、`rgb()`、`hsl()`、`oklch()`，或 `color-mix()`（裡面只用顏色與 `var(--…)`）                                                                    |
| `paint`          | `none`、`color`，或 `linear-gradient()`、`radial-gradient()`、`conic-gradient()`（只用顏色與變數），或自己的圖檔 `url(./assets/…)`；最多 4 層，用逗號分開，顏色只能放最後一層 |
| `shadow`         | `box-shadow` 的值，最多 4 層，或 `none`                                                                                                                                       |
| `length`         | `0`，或帶 `px`、`rem`、`em` 的數字；有範圍的變數（焦點外框、問候字級、字距）見 `tokens.json` 的說明                                                                           |
| `font-family`    | 字體清單，最後是 `sans-serif`、`serif` 或 `monospace`                                                                                                                         |
| `font-weight`    | `100` 到 `900`                                                                                                                                                                |
| `text-transform` | `none`、`uppercase`、`lowercase`、`capitalize`                                                                                                                                |
| `duration`       | 帶 `ms` 或 `s`，不超過上限                                                                                                                                                    |
| `easing`         | `ease`、`linear`、`ease-in`、`ease-out`、`ease-in-out` 或 `cubic-bezier(…)`                                                                                                   |
| `backdrop`       | `none`，或 `blur()`、`saturate()`、`brightness()`、`contrast()` 的組合，`blur` 不超過 40px                                                                                    |

### 規則

| 編號 | 規則                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             |
| ---- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| T-10 | 只能寫 `tokens.json` 裡 `themeable: true` 的變數。寫了不存在的，或屬於核心的，驗證失敗。                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         |
| T-11 | 值必須符合型別。不得出現：`url()`（`paint` 指向自己的 `assets/` 除外）、`expression`、`javascript:`、`@`、`{`、`}`、`;`、反斜線、註解。                                                                                                                                                                                                                                                                                                                                                                                                                                                          |
| T-12 | 可以用 `var(--…)` 引用其他設計變數，但不得循環，不得引用不存在的變數。                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           |
| T-13 | 對比度（WCAG 2.2）：<br>• `--fg` 對 `--bg`、`--surface`，`--fg-2` 對 `--bg`，`--brand-fg` 對 `--brand-fill`，`--primary-fg` 對 `--primary`，`--bubble-fg` 對 `--bubble`，`--code-fg` 對 `--code-bg`：至少 4.5:1。<br>• `--link` 對 `--bg`、`--fg` 對 `--inline-code-bg`、`--term-fg` 對 `--term-bg`：至少 4.5:1。<br>• `--muted-fg` 對 `--bg`、`--greeting-fg` 對 `--bg`、每個 `--hl-*` 對 `--code-bg`：至少 3:1。<br>值是具體顏色時，檢查工具會算；半透明的顏色先疊在底下再算（底色也是半透明的，先疊在 `--bg` 上）。算不出來的（漸層、`color-mix` 混兩個顏色、漸層字），報告裡列成「要目測」。 |
| T-14 | 語意顏色要保持原本的意思（S-25），檢查工具照色相驗證：<br>• `--destructive`、`--destructive-fill`：紅色系，色相 0°–40° 或 330°–360°。<br>• `--success`：綠色系，色相 90°–175°。<br>• `--warning`：黃橘色系，色相 20°–75°。                                                                                                                                                                                                                                                                                                                                                                       |
| T-15 | 動畫時間的上限：`--dur-fast` 200ms、`--dur` 400ms、`--dur-panel` 600ms。系統要求減少動態效果時，核心一律關掉動畫，主題不能改。                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| T-16 | `--sans`、`--mono` 只能用系統字體或 `fonts` 宣告的字體，最後要接通用字體。要能顯示中文，例如在清單中間放 `"PingFang SC", "Noto Sans CJK SC"`。                                                                                                                                                                                                                                                                                                                                                                                                                                                   |

## 終端

終端的配色也是設計變數，名稱照 xterm（與 Ghostty、VS Code、iTerm 的配色檔）一一對得上：

| 變數                                                                                                                          | xterm 主題                                  | Ghostty                    |
| ----------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------- | -------------------------- |
| `--term-bg`、`--term-fg`                                                                                                      | `background`、`foreground`                  | `background`、`foreground` |
| `--term-cursor`                                                                                                               | `cursor`（游標上的字用 `--term-bg`）        | `cursor-color`             |
| `--term-selection`                                                                                                            | `selectionBackground`（可以半透明）         | `selection-background`     |
| `--term-black`、`--term-red`、`--term-green`、`--term-yellow`、`--term-blue`、`--term-magenta`、`--term-cyan`、`--term-white` | `black` … `white`（第 0–7 色）              | `palette = 0` … `7`        |
| `--term-bright-black` … `--term-bright-white`                                                                                 | `brightBlack` … `brightWhite`（第 8–15 色） | `palette = 8` … `15`       |
| `--term-border`                                                                                                               | 終端外框、命令輸出與命令區塊的邊框          |                            |

- 用在：終端分頁（xterm）、右側面板的終端、手機的閱讀版、對話裡的命令輸出（`!` 命令、`/context`…）與命令區塊、新会话頁的命令預覽、複製文字的面板。
- **開關**：寫了 `--term-bg`、`--term-border` 以外任何一個的主題，算是帶了終端配色，主題頁多一列「终端配色」，每台裝置各自選要不要用（預設要）。關掉時核心在根元素寫 `data-terminal="native"`，主題的 `--term-*` 整段不套，終端照舊是原生的深色。只寫了 `--term-bg`、`--term-border` 的主題沒有開關，照舊是外框與底色。
- **程式碼區塊不跟著開關**：程式碼區塊預設的底色、邊框是 `var(--term-bg)`、`var(--term-border)`；主題寫了 `--term-bg`（`--term-border`）、沒寫 `--code-bg`（`--code-border`）時，核心把同一個值直接給程式碼區塊，關掉終端配色也不變。寫具體的顏色，不要讓 `--term-bg` 引用其他 `--term-*`。
- **對比度**：`--term-fg` 對 `--term-bg` 至少 4.5:1（T-13）。16 色不檢查（深色終端的黑、淺色終端的白本來就接近底色）：xterm 照 `minimumContrastRatio`（4.5:1）把太淡的字調深或調亮；對話裡的命令輸出、閱讀版與只用樣式上色的地方，核心照同一個算法調好再用（根元素上的 `--tc-*`，屬於核心，主題不能寫），看起來跟終端裡一樣。CLI 自己指定的真彩色也一樣調。
- 寫整組：只換底色、不換字色，原生的淺色字放在淺色底上會看不見。淺色的終端記得寫 `--term-fg` 與 16 色。
- 只能寫在 `theme.json` 的 `variants.*.tokens`：寫在 `theme.css` 的 `--term-*` 不收（T-10），不然關掉開關也關不掉。顏色寫具體的值，不要放字串（核心把終端的顏色換成只有數字的寫法才用，讀不懂的那一色照原生的）。

## 跟著 CLI 換的配色（harness）

每一套深淺可以再為 Claude Code（`claude`）、Codex（`codex`）各寫一組設計變數，寫在 `variants.*.harness`，蓋過那一套的 `tokens`：

```json
"variants": {
  "light": {
    "tokens": { "--bg": "#ffffff", "--fg": "#0d0d0d" },
    "harness": {
      "claude": { "tokens": { "--brand-fill": "#ba5b3c", "--brand-fg": "#ffffff" } },
      "codex": { "tokens": { "--brand-fill": "#3941ff", "--brand-fg": "#ffffff" } }
    }
  }
}
```

- 整個畫面（側欄、設定、新会话頁）照現在的 harness：正在看的會話、新会话頁選的 CLI；終端與其他 CLI 的會話、設定頁照最近看的那一個（每台裝置記住）。核心在根元素寫 `data-harness`。
- 會話欄的每一列、分頁與會話畫面另外寫自己的 `data-harness`，同一個畫面裡 Claude Code 的會話是一組顏色、Codex 的是另一組。
- 規則跟 `tokens` 一樣（T-10–T-16），對比度照合起來的那一組算；終端的配色（`--term-*`）不能寫在這裡。
- 像素小圖（Claude Code 的小螃蟹、Codex 的像素圖示）與強度的像素滑桿是核心自己的，每個主題都有（設定 → 外观「像素小图」），主題只管顏色：工作中的小圓點用的是 `--brand-fill`；強度滑桿跟像素小圖一樣照 CLI 上色（Claude Code 是 CC 橘、Codex 是 Codex 藍），主題改不了。

## 第二層：掛勾樣式（theme.css）

只在變數做不到時才用。能用變數的，一律用變數；變數不夠的，優先提出需求（最後一節），而不是寫一大堆 CSS。

掛勾是公開的名稱，核心元件不一定真的有這個屬性：核心載入主題時，把每個掛勾換成核心實際的元件（`:is(…)`），
每條規則都排除受保護的畫面（S-09），主題的規則排在核心樣式之後。所以樣式碰不到批准卡片、CLI 選單卡片、登入、
權限確認、危險操作的確認；試了也沒有效果。核心改了內部的寫法，只要更新對照表，主題不必改。

### 掛勾

選擇器只能用這些，不能用 class（class 是核心內部的實作，隨時會改）。對照表在
`scripts/theme-check/themeCheck.ts` 的 `PARTS`。

| `data-part`                      | 元件                                                                             | 狀態（`data-state`）或變化（`data-variant`）                                                             |
| -------------------------------- | -------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------- |
| `app`                            | 整個介面                                                                         |                                                                                                          |
| `main`                           | 主畫面（側欄以外）                                                               |                                                                                                          |
| `sidebar`                        | 左側欄                                                                           |                                                                                                          |
| `sidebar-head`                   | 側欄最上面一列                                                                   |                                                                                                          |
| `sidebar-row`                    | 側欄裡的一個會話                                                                 | `active`、`selected`、`ended`                                                                            |
| `topbar`、`topbar-title`         | 會話的標題列、標題列上的會話名稱                                                 |                                                                                                          |
| `tabbar`、`tab`、`tab-indicator` | 分頁列、一個分頁、選中分頁底下的那條線                                           | `tab`：`active`                                                                                          |
| `panel`                          | 右側欄（電腦）的卡片（四周露出的底色是核心的）                                   |                                                                                                          |
| `sheet`                          | 拉起的面板（手機）與對話框                                                       |                                                                                                          |
| `menu`                           | 選單（右鍵、長按、模型與選項）                                                   |                                                                                                          |
| `popover`                        | 浮出的小框：狀態、複製為圖片、對話刻度旁的清單與詳情                             |                                                                                                          |
| `toast`                          | 提示                                                                             |                                                                                                          |
| `card`                           | 設定頁的卡片                                                                     |                                                                                                          |
| `button`                         | 按鈕                                                                             | `data-variant`：`primary`、`danger`（安靜的危險按鈕）、`danger-fill`（紅底的危險按鈕）、`small`、`large` |
| `icon-button`                    | 只有圖示的按鈕                                                                   |                                                                                                          |
| `chip`                           | 輸入卡的選項膠囊                                                                 | `open`                                                                                                   |
| `pill-button`                    | 其他可以點的膠囊：設定裡的範圍、Git 分支（內容分大小寫）                         |                                                                                                          |
| `status-chip`                    | 只顯示狀態的膠囊：用量、上下文、額度、資料夾與分支、手機狀態列的改動             |                                                                                                          |
| `switch`                         | 開關（設定裡的）                                                                 | `checked`                                                                                                |
| `segment`                        | 分段選擇的一格（設定裡的、改動頂上的範圍也是）                                   | `selected`                                                                                               |
| `badge`                          | 小標籤：子代理、計畫、插件的狀態，Git 標籤，數量，登入資訊                       |                                                                                                          |
| `notice`                         | 狀態提示：連線斷開、唯讀、終端提示、已儲存、縮放倍率、Git 提示                   |                                                                                                          |
| `float-button`                   | 浮在畫面上的圓鈕：插入當前回合、搜尋、更早的內容、看圖的關閉與縮放               |                                                                                                          |
| `handoff-card`                   | 輸入權交接的卡片                                                                 |                                                                                                          |
| `chat`                           | 對話的區域                                                                       |                                                                                                          |
| `bubble-user`                    | 你的訊息氣泡（裡面能選 `a`）                                                     | `queued`（中途插入）                                                                                     |
| `reply`                          | 一則回覆                                                                         |                                                                                                          |
| `markdown`                       | Markdown 正文（回覆、檔案預覽、計畫）                                            |                                                                                                          |
| `code-block`                     | 程式碼區塊                                                                       |                                                                                                          |
| `work-fold`                      | 「工作了 X」那一段                                                               |                                                                                                          |
| `step`                           | 一個步驟                                                                         | `error`                                                                                                  |
| `turn-footer`、`turn-meta`       | 回覆底下那一列、列上的時刻與用時                                                 |                                                                                                          |
| `label`                          | 小標籤：對話刻度旁清單的說明、詳情的標題、跳轉的編號與說明、工作區塊裡的模型名稱 |                                                                                                          |
| `time`                           | 時間：步驟的用時、工作中的計時、側欄會話的時間                                   |                                                                                                          |
| `live-capsule`                   | 「工作中」膠囊                                                                   |                                                                                                          |
| `jump-button`                    | 回到最新                                                                         |                                                                                                          |
| `composer`                       | 輸入卡                                                                           | `focused`、`blocked`（現在不能輸入）                                                                     |
| `send-button`                    | 送出鈕                                                                           | `working`（這時是停止鈕）、`blocked`                                                                     |
| `work-dock`                      | 輸入卡上方的命令與任務小卡                                                       |                                                                                                          |
| `draft`、`greeting`              | 新会话頁、頁上的問候                                                             |                                                                                                          |
| `settings-title`、`nav-label`    | 設定頁的標題、側欄的分組標題                                                     |                                                                                                          |
| `term-card`                      | 對話裡露出的終端外框                                                             |                                                                                                          |

`markdown` 裡面可以再選這些標籤：`h1`–`h6`、`p`、`a`、`strong`、`em`、`ul`、`ol`、`li`、`blockquote`、`table`、`th`、`td`、`hr`、`code`、`pre`、`kbd`。

### 選擇器

| 編號 | 規則                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        |
| ---- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| T-20 | 每條規則的每個選擇器都以 `:root[data-theme="<你的 id>"]` 開頭；只在某一套用的規則接上 `[data-scheme="light"]` 或 `[data-scheme="dark"]`，例如 `:root[data-theme="paper"][data-scheme="dark"] [data-part="button"]`。                                                                                                                                                                                                                                                                                                                                                                                        |
| T-21 | 接下去只能用：<br>• `[data-part="…"]`、`[data-state~="…"]`、`[data-variant="…"]`<br>• `:hover`、`:focus-visible`、`:active`、`:disabled`、`::placeholder`、`::selection`<br>• `:not()`，裡面只能寫上一行的狀態（`::placeholder`、`::selection` 除外）與同一個掛勾的 `data-state`、`data-variant`，例如 `[data-part="button"]:not(:disabled):hover`<br>• 子孫（空白）與子元素（`>`）組合<br>• `[data-part="markdown"]` 裡面的上述標籤；`[data-part="bubble-user"]` 裡面的 `a`<br>`::placeholder`、`::selection` 只能放在最後。不得用 class、id、其他屬性、`*`、`:has()`、`:nth-*()`、`::before`、`::after`。 |

### 屬性

| 編號 | 規則                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             |
| ---- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| T-22 | 只能用下面這些屬性：<br>• `color`、`background`、`background-color`、`background-image`（漸層或自己的圖檔）<br>• `border` 與 `border-*`、`border-radius` 與各角、`box-shadow`、`outline` 與 `outline-*`<br>• `font-family`、`font-weight`、`font-style`、`letter-spacing`、`text-transform`、`text-decoration` 與 `text-decoration-*`、`text-underline-offset`、`font-variant-numeric`<br>• `accent-color`、`caret-color`、`backdrop-filter`（與 `-webkit-backdrop-filter`）<br>• `opacity`（不得低於 0.6）<br>• `transition`（只能是上面這些屬性，時間不超過 400ms）<br>• `transform`（只能放在 `:hover`、`:active`、`:focus-visible`，只能是 ±4px 以內的 `translate` 與 0.95–1.05 的 `scale`） |
| T-23 | 其他屬性一律不得用，尤其是：`display`、`position`、`inset` 與 `top`/`right`/`bottom`/`left`、`z-index`、`width`/`height` 與 `min-*`/`max-*`、`margin`、`padding`、`gap`、`overflow`、`visibility`、`pointer-events`、`content`、`cursor`、`user-select`、`filter`、`mask`、`clip-path`、`font-size`、`line-height`、`flex`、`grid`、`animation`。也不得用 `!important`。                                                                                                                                                                                                                                                                                                                         |
| T-24 | 只能用 `@media`（`prefers-color-scheme`、`prefers-reduced-motion`、`hover`、`pointer`、`min-width`、`max-width`）與 `@supports`。兩種變體都有的主題用 `prefers-color-scheme` 時會提醒：它跟的是系統，分深淺用 `[data-scheme]`（T-20）。不得用 `@import`、`@font-face`（用 `fonts`）、`@keyframes`、`@layer`、`@property`、`@container`、`@namespace`。                                                                                                                                                                                                                                                                                                                                           |
| T-25 | `url()` 只能指向 `assets` 列出的檔案，寫成 `url("./assets/…")`。                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 |

## 字體

```json
"fonts": [
  { "family": "Paper Serif", "src": "fonts/paper-serif.woff2", "weight": "400 700", "style": "normal", "license": "OFL-1.1" }
]
```

| 編號 | 規則                                                                                                           |
| ---- | -------------------------------------------------------------------------------------------------------------- |
| T-30 | 只收 `.woff2`，每個不超過 512 KB，每個都要寫 `license`，而且授權允許再散布。                                   |
| T-31 | 核心照這份宣告產生 `@font-face`（`font-display: swap`），從主題自己的資料夾提供。主題不要自己寫 `@font-face`。 |
| T-32 | 字體不一定有中文：`--sans` 裡要接上中文字體與通用字體。                                                        |

## 圖檔

| 編號 | 規則                                                                                                       |
| ---- | ---------------------------------------------------------------------------------------------------------- |
| T-35 | 只收 `png`、`webp`、`jpg`、`svg`，每個不超過 512 KB，都要列在 `assets`。                                   |
| T-36 | SVG 不得有 `<script>`、`<foreignObject>`、事件屬性（`on…`）、外部參照（`href` 指向外部、`<use>` 外部檔）。 |
| T-37 | 圖檔只當背景用：設計變數（`paint`）或 `theme.css` 的 `background-image`。不能當成內容圖片插進畫面。        |

## 檢查與測試

1. 跑 `node scripts/ext-check.mjs themes/custom/<id>`：
   - 沒有錯誤（error）才算通過，退出碼是 0。
   - 警告（warning）盡量修；「要目測」的對比度要自己看。
2. 放進 `themes/`（或在「开发者模式」載入），在「设置 → 主题商店」選用。
3. 照下面的清單截圖：手機 390×844、電腦 1280×860，每種變體都要看。
   - 新会话頁；會話列表與側欄；設定頁；主題商店（含這個主題的小預覽）。
   - 對話：你的訊息、中途插入的訊息、回覆。回覆裡要有 Markdown 的標題、清單、表格、引用、程式碼區塊、行內程式碼。
   - 對話：「工作了 X」展開與收起、回覆底下那一列。
   - 工作中：「工作中」膠囊、輸入卡上方的命令小卡、停止鈕。
   - 批准卡片與 CLI 選單卡片：只確認沒被主題影響，而且看得清楚。
   - 選單、小框、手機上拉起的面板；終端分頁的外框。
   - 帶了終端配色的主題：終端分頁、對話裡的命令輸出與命令區塊，「终端配色」打開與關掉各看一次（關掉時終端是原生的深色、程式碼區塊不變）。
4. README 寫清楚：長什麼樣子（附截圖）、參考出處、字體與圖檔的授權。

## 需要新的變數或掛勾時

不要改核心，也不要用規則以外的寫法硬做。在主題資料夾裡寫一份 `REQUEST.md`，說明：

1. 想改哪個元件、改成什麼樣子（附截圖或示意）。
2. 為什麼現有的變數或掛勾做不到。
3. 建議的變數名稱與型別。

維護者決定要不要加進核心。加進去之後，所有主題都能用。

## 範例

`examples/themes/paper/`：只用第一層變數，加上少量第二層樣式。

## 規則總表

| 編號      | 一句話                                                                                                           |
| --------- | ---------------------------------------------------------------------------------------------------------------- |
| T-01      | 資料夾名稱等於 `id`；`id` 不是 `light`、`dark`、`system`、`default`。                                            |
| T-02      | `theme.json` 通過 `schemas/theme.schema.json`。                                                                  |
| T-03      | 至少一種變體；兩種都有時每台裝置在主題頁選用哪一套，沒選過用 `defaultVariant`。                                  |
| T-04      | 檔案種類與大小在上限內；有 `README.md` 與 `LICENSE`。                                                            |
| T-10–T-16 | 第一層：只寫可主題化的變數；值合乎型別；對比度；語意顏色；動畫上限；字體。終端的配色另外放一段，可以被裝置關掉。 |
| T-20–T-25 | 第二層：選擇器以自己的 `data-theme` 開頭、只用掛勾；只用外觀屬性；只用允許的 at-rule；`url()` 只指向自己的圖檔。 |
| T-30–T-32 | 字體：woff2、授權、不自己寫 `@font-face`、接中文字體。                                                           |
| T-35–T-37 | 圖檔：種類與大小、SVG 安全、只當背景。                                                                           |
| S-25      | 不偽裝危險的動作，不碰受保護的畫面。                                                                             |
