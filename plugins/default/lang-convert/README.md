# 语言转换（lang-convert）

Tap-Code 的預設插件：在輸入卡把文字轉成另一種中文寫法。簡體、繁體（臺灣用語）、繁體（香港）、OpenCC 標準繁體與日文新字體之間都可以互轉，來源與目標自己選。全新安裝時為已安裝、未啟用（在插件清單中手動開啟），既有部署保持原有狀態。

## 做什麼

- **轉換按鈕**：送出鍵左邊的「转为繁体」（文字照目前的目標寫法）。有選取時只轉選取的文字，否則轉整則草稿；反引號裡的程式碼不轉。轉完的提示帶「撤销」，按一次整筆還原。
- **檔案引用不轉**：「@」開頭的路徑（Claude Code 的 @路徑）與上傳檔案的路徑（`.tap-code/uploads/…`，輸入框裡的小膠囊也是），到空白為止都照原樣，轉了就找不到檔案。轉換按鈕、同步預覽與發送前自動轉換都一樣，規則跟 App 的 `lib/plugins/lang_convert/text.dart` 相同。
- **選項**（按鈕旁的箭頭，Claude Code 與 Codex 才有）：「发送前自动转为…」（只影響這個會話，一開始照設定裡這種 CLI 的預設）、同步預覽、日常或正式寫法。
- **發送前自動轉換**：開著時，送出前先把整則草稿轉好（斜線命令除外）；轉換器載入失敗就不送出，草稿原樣留著。終端（shell）會話從不自動轉換。
- **同步預覽**：預設關閉。舊資料升級時只保留明確存過的選擇，從未存過的（沒有設定檔，或有設定但沒有 `preview`）一律關閉，與全新安裝相同；開啟時在輸入框下方顯示轉換後的樣子，跟按按鈕或發送前轉換逐字相同。簡體轉臺灣用語時，有底線的詞點擊可以換寫法（只套用在這則草稿）；同一個詞第二次選同一種寫法時，提議加進個人詞庫。
- **提問與拒絕的小輸入框**：提問卡「其他」的回答與「拒绝并说明」也有轉換按鈕、選項箭頭與同步預覽（按鈕在輸入框右邊），發送前自動轉換一樣生效。「发送前自动转为…」的切換跟同一個會話的輸入卡共用，在哪裡切換都一起變。
- **輸入法**：組字中不轉換，不會打斷注音、拼音的選字。
- **設定頁**（設定 → 插件 → 语言转换）：轉換方向、Claude Code 與 Codex 各自的「发送前自动转换」預設值、寫法、同步預覽、個人詞庫。設定搜尋找得到這些項目（例如搜「繁体」「词库」）。
- **跨裝置同步**：設定與個人詞庫存在伺服器上（`plugin-data/lang-convert/settings.json`），手機與電腦共用；這台裝置在 localStorage 另存一份（`tap-code.zhtw.*`），打開頁面不必等網路。第一次同步時兩邊的個人詞庫合併，同一個詞以伺服器上的為準。
- **對話搜尋**：搜尋對話時簡體與繁體視為相同（例如搜「设置」也找得到「設置」）。

引擎與 OpenCC 字典很大（約 1.1 MB），在獨立的 chunk 裡：開著預覽或自動轉換時，輸入框拿到焦點或草稿裡有漢字就趁閒置載入，或第一次按轉換、搜尋中文時才載入。建好的引擎約佔 6 MB（Chromium）、13 MB（Safari 與 App 的 JavaScriptCore）：字典以整個詞為鍵放進 Map（`src/zhtw/engine.ts` 的 `Trie`），不用一層一個字的字典樹（那樣要 17 MB、42 MB，電腦上新會話頁一打開就載入）。

## 怎麼接上 Tap-Code

在頁面裡執行（預設插件），入口是 `src/main.ts` 的 `activate(tap)`，型別見 `plugins/tap-plugin.d.ts`：

| tap                                                         | 用途                                                                 |
| ----------------------------------------------------------- | -------------------------------------------------------------------- |
| `addStylesheet`                                             | `dist/lang-convert.css`（建置時從 `src/zhtw.css` 複製）              |
| `composer.register`                                         | 每個輸入卡的按鈕、預覽、提示與發送前的轉換（`src/ZhTwComposer.tsx`） |
| `settings.registerPage`                                     | 設定頁（`src/ZhTwSettings.tsx`），用 `tap.ui` 的零件與草稿           |
| `settings.load`、`settings.save`、`settings.onRemoteChange` | 設定與個人詞庫跟伺服器同步（`src/sync.ts`）                          |
| `search.setFolding`                                         | 對話搜尋的繁體 → 簡體對照（`src/folding.ts`）                        |
| `agentName`                                                 | 設定頁與摘要裡的 CLI 名稱                                            |

停用、卸載或換了新版時，宿主把它加的東西都拿掉；停用期間沒有它的設定頁。

## 建置與測試

```sh
npm run build:plugins                       # 或 node scripts/build-plugins.mjs lang-convert
npx tsc --noEmit -p plugins/default/lang-convert
cd web && npx vitest run ../plugins/default/lang-convert
```

`src/zhtw/corpus.test.ts` 與 `parity.test.ts` 用 codeg 的介面字串把關轉換品質，預設讀旁邊的 codeg fork（`../codeg/codeg-web-fork/src/i18n/messages`），或由環境變數 `ZHTW_CORPUS_DIR` 指定；都找不到時略過。

## 授權

插件本身以 MIT 授權（見 `LICENSE`）。轉換程式改寫自 codeg fork 的 `src/lib/fork/zh-tw/` 與 `src/lib/fork/opencc/`（codeg 以 Apache-2.0 授權）。用到的第三方資料與程式各有自己的授權，散布時要一起附上：

- **OpenCC 字典**（opencc-data，Apache-2.0）與 **opencc-js 的核心**（MIT，© The nk2028 Project）：原樣複製在 `src/zhtw/opencc/`（字典在 `data/opencc/`），授權在各自資料夾的 `LICENSE`、`LICENSE-Apache-2.0.txt` 與 `THIRD_PARTY_LICENSES.md`。
- `data/candidates.ts`：由 OpenCC 的 `STCharacters.txt` 產生（Apache-2.0）。
- `data/taiwan-md.ts`：取自 Taiwan.md 的用語資料庫（<https://taiwan.md/terminology/>），CC BY-SA 4.0，© Taiwan.md contributors；這份檔案是改作（只留簡體鍵與臺灣用語），同樣以 CC BY-SA 4.0 授權。
- `data/rules.ts` 裡標著「zhtw」的用語參考 rajatim/zhtw（MIT，© 2025 tim Insight）的詞表。
- 圖示來自 lucide-react（ISC），打包進 `dist/main.js`，授權說明在建置出來的 `dist/main.js.LEGAL.txt`。

詳細的出處與授權全文見 `data/THIRD_PARTY_LICENSES.md`。

`data/` 是字典與用語規則：網頁端的插件與 App 的 Dart 版（`app/tool/zhtw.mjs` 產生 `app/assets/zhtw/zhtw.json`）共用，拿掉網頁端的插件時留著。
