# 自己做的主題

每個主題一個資料夾（`custom/<id>/`），放進來就會出現在主題商店，不用重新部署。寫法照 `docs/extensions/themes.md`，完成前用 `node scripts/ext-check.mjs themes/custom/<id>` 檢查。

用部署腳本裝的 Tap-Code 不讀這裡，讀資料目錄的 `themes/<id>/`（例如 `/var/lib/tap-code/themes/<id>/`）：在這裡做好、檢查過再複製過去。從原始碼直接執行時讀這裡。

跟 `../default/` 裡的預設主題同名時不會使用。不想把自己的主題傳上 git，可以在 `.gitignore` 加上 `/themes/custom/*/`。
