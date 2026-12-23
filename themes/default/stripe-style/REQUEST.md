# Stripe 风格：需要核心新增的變數或掛勾

第 1 版（`web/src/themeStripe.css`）改寫成主題包後，第 1 項用現有的變數與掛勾還做不到；第 2 項是 2.1 版加上深色那一套時碰到的。規則裡第 1 版的私有變數（`--st-*`）已換成它們的值。

## 1. 問候的行高（影響小）

```css
:root[data-theme='stripe'] .draft-hello {
  line-height: 1.15;
}
```

效果：問候照核心的行高 1.3。30px 的字一行時只差上下的留白，折成兩行（手機）時行距比第 1 版鬆一點。字級（`--greeting-size`）、粗細與字距都已經照第 1 版。

建議：變數 `--greeting-leading`（新的 number 型別，預設 1.3）。影響很小，維持核心的行高也可以。

## 2. 設定頁「CLI 程序」那一塊不在 `card` 掛勾裡（影響小，2.1 版深色）

想做的：深色時設定頁的卡片跟對話框（`--panel-bg`，`#0c2a47`）同色、靠細框分開，像浅色的白卡片放在白色對話框裡。

```css
:root[data-theme='stripe-style'][data-scheme='dark'] [data-part='card'] {
  background: var(--panel-bg);
}
```

做不到的原因：核心的 `.settings-card, .agent-paths` 用同一條樣式（底色 `--bg`），但 `card` 掛勾只對到 `.settings-card`。照上面寫，「CLI 与执行机器」頁的「CLI 程序」那一塊（`.agent-paths`）留在 `--bg`，同一頁一塊深一塊淺，所以 2.1 版沒有寫，深色的卡片照核心的 `--bg`（比對話框深一點）。

建議：`PARTS` 的 `card` 加上 `.agent-paths`；或新的變數 `--card-bg`（paint，預設 `var(--bg)`），用在 `.settings-card, .agent-paths`。

核心已照第一個建議支援（設定新增「Agent」頁，整頁都是 `.agent-paths` 的卡片）：`card` 掛勾現在也對到 `.agent-paths`，上面那條規則可以照寫。
