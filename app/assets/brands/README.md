# Antigravity 官方素材

核对日期：2026-11-25。标志与角色来自 Google Antigravity，不是 Tap-Code 自行设计的图像。

- `antigravity.png`：直接保存官方透明 PNG，未修改颜色或几何形状。来源：https://antigravity.google/assets/image/antigravity-logo.png 。SHA-256：`193ba1805de11c23cd0c7a1df92aa0a886708e57350f6f7766100afe5befed73`。
- `../mascots/antigravity*.svg`：官方 CLI 1.5.17 在 `/swarm board` 通过 Kitty graphics 输出的 Swarm 蜂后。官方更新说明：https://antigravity.google/docs/changelog/ （1.5.6：queen bee、colored bee cards、pixel art）；功能说明：https://antigravity.google/docs/swarm/ 。

角色通过已核对官方校验码的 Linux x64 CLI 获取：
`https://storage.googleapis.com/antigravity-public/antigravity-cli/1.5.17-4823843970351104/linux-x64/cli_linux_x64.tar.gz`。

在隔离 HOME 与项目目录中，以本机固定假模型回应用 `swarm` 工具建立测试成员，然后打开 `/swarm board`。终端声明 Kitty graphics 能力，将其上传的 PNG 分块进行 Base64 解码。此过程未使用 Google 账号、真实 API 密钥或云端模型。

SVG 是原始 192×192 PNG 的逐像素转换：原图每个像素块为 8×8，转换前验证每个块的所有像素相同；一个块对应 SVG 的一个单位方块，保留 RGBA。仅调整透明画布为 32×20，并将坐标平移 `(4, 1)`，适配既有宠物容器，未重画角色。原始 PNG 的 SHA-256：

| SVG | 官方原始 PNG | SHA-256 |
| --- | --- | --- |
| `antigravity.svg` | 静止姿势 | `8c29c9bdee5711ec358af82d52836cd4f5701106602f68b79deef1abbd35efda` |
| `antigravity-step.svg` | 振翅姿势 | `bfe9a36a18db8630076cccaf054e0c1318dc86eafb8c346f555ed415894a3b14` |
| `antigravity-hello.svg` | 提示姿势 | `f696885aec7d118c96d1d1acc4c8543ba6d3075f18bc9ac0739556cef45e269e` |

未取得的坐下、闭眼和休息姿势沿用静止原图；移动、倾斜、跳跃及状态提示由 Tap-Code 既有动画提供，不将自行绘制的姿势标为官方素材。
