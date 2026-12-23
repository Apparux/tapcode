# 自己做的插件

每個插件一個資料夾（`custom/<id>/`），放進來就會出現在插件市場；安裝時會列出它要的權限讓你同意。自己做的插件在沙箱 iframe 裡執行：不能連網、碰不到 Tap-Code 的頁面與登入資訊，只能透過全域的 `tap` 用宣告過的權限。寫法照 `docs/extensions/plugins.md`，入口要是打包好的單一 `.js`；範例在 `docs/extensions/examples/plugins/`。

用部署腳本裝的 Tap-Code 不讀這裡，讀資料目錄的 `plugins/<id>/`（例如 `/var/lib/tap-code/plugins/<id>/`）：在這裡做好、檢查過再複製過去。從原始碼直接執行時讀這裡。

跟 `../default/` 裡的預設插件同名時不會使用。不想把自己的插件傳上 git，可以在 `.gitignore` 加上 `/plugins/custom/*/`。
