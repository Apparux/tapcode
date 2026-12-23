# CSV 表格

範例插件：把回覆裡標了 `csv` 或 `tsv` 的程式碼區塊畫成表格，最多 500 行。

- 權限 `markdown.render`：看得到回覆裡 `csv`、`tsv` 程式碼區塊的內容，用來畫表格。不需要其他權限。
- 每一格都先跳脫再組成 HTML，輸出只有 `table`、`thead`、`tbody`、`tr`、`th`、`td`、`p`。
- 沒有用到任何程式庫。

授權：MIT。
