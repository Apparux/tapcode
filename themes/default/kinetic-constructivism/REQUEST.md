# 构成：還需要的變數與掛勾

內建的「构成」（`web/src/themeKinetic.css`）換成主題包後，用現有的變數與掛勾還做不到的部分。每組寫：舊版的樣子、現在怎麼處理、建議。

2.1.0 加了深色：下面各項深淺兩套都一樣（深色的情況寫在該項裡），第 8 項是深色才有的。

## 1. 側欄資料夾名稱的字型

- 舊版是 Archivo 800、大寫（`.nav-folder header strong`），沒有掛勾。
- 建議：掛勾 `folder-head`，或變數 `--display-font`（font-family）套在資料夾名稱。

## 2. 正在看的會話：墨底紙字

- 列裡的時間、狀態、圖示、已結束的標題，以及旁邊的「⋯」各有自己的顏色，換成墨底只剩 2.1–2.6:1。現在用紙底加 2px 墨框。
- 建議：變數 `--sidebar-row-active-bg`（paint）、`--sidebar-row-active-fg`（color），核心套在列和列裡的字、圖示與「⋯」。

## 3. 工作中膠囊：墨底紙字

- 膠囊裡的用時、分隔點與思考強度用 `--muted-fg`，放在墨底上只有 2.6:1。現在用紙底加 2px 墨框（「回到最新」照舊是墨色方塊）。
- 建議：變數 `--capsule-bg`（paint）、`--capsule-fg`（color），核心套在膠囊和裡面的用時、分隔點。

## 4. 警告的字

- 金黃當字太淡：核心把 `--warning` 跟 `--fg` 混成字色，放在紙上只有 2.4–3.9:1。舊版把約 14 處提醒字改成墨色粗體（`.details-status.is-attention`、`.nav-status.is-attention`、`.plan-state`、`.subagent-state.is-stopped`、`.plugin-status.is-unsupported`、`.chat-notice.is-error`、`.option-context.is-high`、`.option-limit.is-high` 等）、`.details` 的 `--details-warning-text` 設成墨，提示與工作區提醒的圖示（`.toast > svg`、`.worktree-note > svg`）也是墨。`badge`、`status-chip` 沒有狀態，選不到這幾種。
- 建議：變數 `--warning-fg`（color，警告的字與圖示），核心用它取代 `color-mix(var(--warning) …, var(--fg))`。

## 5. 選取的字色與你的訊息

- 舊版選到的字一律是墨色。沒有 `--selection-fg`：程式碼區塊用掛勾改成墨字，上了色的字（`.hljs-*`）要靠選取樣式的繼承才跟著變墨；不支援這種繼承的瀏覽器裡還是原本的淺色，放在金黃上看不清楚。
- 你的訊息是金黃底，金黃的選取色在上面看不出來（舊版也是；深色的選取色是 40% 的金黃，在氣泡上一樣看不出來）。`[data-part="bubble-user"]::selection` 碰不到裡面的字：字在 `.clamp-text` 裡，核心全域的 `::selection` 直接選中它，蓋過從氣泡繼承的顏色（Chromium 151 實測）。
- 建議：變數 `--selection-fg`（color）；`--bubble-selection-bg`（color），核心寫成 `.bubble ::selection`。

## 6. 其他 50% 的圓

- 舊版除了狀態小圓點都是方的。圓角變數管不到 50%，沒有掛勾的還是圓的：開關的鈕（`input[role='switch']::before`、`.plugin-switch::before`、`.zhtw-switch::before`）、分頁的關閉鈕（`.tab-close`）、選單鈕上等你的數字（`.badge`）、標注工具的色票。
- 建議：變數 `--radius-round`（length，狀態小圓點以外的圓），或開關的鈕跟著 `--radius-sm`。

## 7. 問候語底下的斜紅條

- 舊版：`::after` 畫一條 4.5em 寬、轉 -4° 的短紅條，置中在問候語下。現在：同色、同粗細的底線，跟字一樣寬，不斜。
- 建議：變數 `--greeting-accent`（paint），由核心畫在問候語下面。

## 8. 深色的中斷鍵與紅底的危險按鈕

- 深色的構成紅調亮成 `#ef4a3e`，上面的字要用墨色才夠清楚（白字只有 3.7:1）。中斷鍵（`.send-button.is-stop`）與紅底的危險按鈕（`.button.is-danger`）的字色是核心寫死的白色（`#fff`、`oklch(0.99 0 0)`），`--destructive-fill` 只能用白字放得下的紅，所以深色用淺色的那個 `#e0231b`（白字 4.61–4.75:1）：送出鍵是亮紅墨箭頭，工作時變成稍深的紅、白方塊。
- 建議：變數 `--destructive-fg`（color，紅底危險按鈕與中斷鍵上的字），預設白色。
