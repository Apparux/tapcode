# Apple 风格：需要的變數

從舊的內建主題（`web/src/themeApple.css`）轉成主題包時，下面這個效果用現有的設計變數與掛勾還做不到。附上原本的規則、少了什麼，以及建議。

## 新会话頁問候的行高

```css
:root[data-theme='apple'] .draft-hello {
  font-size: calc(30 * var(--u));
  font-weight: 600;
  line-height: 1.1;
  letter-spacing: -0.02em;
}
```

少了：行高照核心的 1.3，不是原稿的 1.1，30px 的問候每一行多出約 6px，換行時兩行分得比較開（T-23 不許改行高；字級已用 `--greeting-size`、字距已用 `greeting` 掛勾做到）。建議：變數 `--greeting-line-height`（數字，限 1–1.5，預設 1.3）。

## 側欄會話列的「改名中」狀態

深色那套把側欄滑過的列調淡（白 5%）：核心的滑過用 `--muted`，跟正在看的那塊（白 10%）幾乎一樣亮，分不出哪一列是正在看的；正在看的那塊又不能再加亮，上面藍字的「工作中」會掉到 4.5:1 以下。

```css
:root[data-theme='apple-style'][data-scheme='dark']
  [data-part='sidebar-row']:not([data-state~='active']):not([data-state~='selected']):not(
    :disabled
  ):hover {
  background: rgb(255 255 255 / 0.05);
}
```

少了：改名中的列（核心的 `.nav-row.is-renaming`，淡藍底）沒有對應的狀態，排除不掉；滑鼠停在改名中的列上時，淡藍底會暫時換成淡白，移開就恢復。建議：`sidebar-row` 加上狀態 `renaming`。
