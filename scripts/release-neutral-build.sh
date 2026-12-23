# 在中性的路徑重跑原生用戶端的建置（app/build-macos.sh、app/build-ipa.sh、app/build-apk.sh 以 source 引用，目前目錄
# 是 app/）。
# 建置時的絕對路徑會編進執行檔：Swift 的 #file 與 ObjC 的 __FILE__（App 自己的程式與外掛，外掛在套件快取
# ~/.pub-cache 裡）、連結器記下的 .o 檔位置，以及 Dart 的外掛註冊檔（.dart_tool/flutter_build/
# dart_plugin_registrant.dart 以 file:// 網址編進 App.framework）。在 runner 的工作目錄（/Users/<使用者>/…）建置
# 會把使用者名稱帶進安裝包。編譯器的 -file-prefix-map 一類的設定換不到 Dart 的註冊檔與連結器的記錄，所以整個
# 換地方建（Android 的 libapp.so 一樣編進 Dart 的外掛註冊檔的位置）：
# - 設了 TAP_CODE_NEUTRAL_ROOT（絕對路徑，發佈流程在 Mac 上用 /private/var/tmp/tap-code-build、在 Linux 上用
#   /var/tmp/tap-code-build）時，把倉庫裡納入版本控制的檔（工作目錄裡的內容）複製到 <root>/<平台>/，每次重新
#   複製，不帶上一次的建置產物與其中的絕對路徑；套件快取
#   用 <root>/pub-cache（從原本快取的 hosted/、hosted-hashes/、git/ 複製，不帶憑據；之後每次補上原本快取有、這裡
#   沒有的套件，不覆寫已有的）。接著從那裡重跑同一支建置腳本，輸出檔照原本給的路徑；建置成功後刪掉
#   <root>/<平台>/（數 GB 的建置產物），失敗時留著查原因，下一次建置前刪掉。
# - 同一台機器只有一個 runner 建同一個平台，同一個平台的建置不會同時跑；加開 runner 時要給每個 runner 不同的 root。
# - Linux 的 GNU cp 沒有 APFS 的複本（-c 在那裡是另一個意思），失敗時退回一般複製。
# - 沒設時照原地建置（本機開發）。
# 不放在 /tmp：macOS 會定期清掉 /tmp 裡久未使用的檔，套件快取會缺一半。能用 macOS 的 bash 3.2 跑。
# 用法（在建置腳本裡，cd 到 app/ 之後、建置之前）：. ../scripts/release-neutral-build.sh <平台> "${0##*/}" <輸出檔>
tap_neutral_build() {
  local platform=$1 script=$2 out=$3 root repo dest cache from part
  [[ -n ${TAP_CODE_NEUTRAL_ROOT:-} && ${TAP_CODE_NEUTRAL_ACTIVE:-} != 1 ]] || return 0
  root=${TAP_CODE_NEUTRAL_ROOT%/}
  case $root in
    /?*) ;;
    *)
      echo "TAP_CODE_NEUTRAL_ROOT must be an absolute path: $root" >&2
      exit 2
      ;;
  esac
  case $out in /*) ;; *) out="$PWD/$out" ;; esac
  repo=$(cd .. && pwd -P)
  dest=$root/$platform
  cache=$root/pub-cache
  mkdir -p "$root"
  # 只有 runner 的使用者讀得到（套件快取與建置產物）。
  chmod 700 "$root"
  rm -rf "$dest"
  mkdir -p "$dest"
  # 清單與內容都從倉庫根目錄取；COPYFILE_DISABLE 讓 macOS 的 tar 不夾帶 ._ 中繼檔。
  (cd "$repo" && git ls-files -z | COPYFILE_DISABLE=1 tar --null -T - -cf -) | tar -xf - -C "$dest"
  from=${PUB_CACHE:-$HOME/.pub-cache}
  if [[ ! -d $cache ]]; then
    # 第一次：先複製到暫存的名稱再改名，中斷時不留下缺一半的快取。
    rm -rf "$cache.tmp"
    mkdir -p "$cache.tmp"
    for part in hosted hosted-hashes git; do
      [[ -d $from/$part ]] || continue
      # APFS 上 cp -c 是複本（不佔空間、幾乎不花時間）；不支援時照一般複製。
      cp -cR "$from/$part" "$cache.tmp/" 2>/dev/null || {
        rm -rf "${cache:?}.tmp/$part"
        cp -R "$from/$part" "$cache.tmp/"
      }
    done
    mv "$cache.tmp" "$cache"
  else
    # 之後：補上原本快取有、這裡沒有的（-n 不覆寫）。補不上的由 pub get 自己下載，所以失敗不中止。
    for part in hosted hosted-hashes git; do
      [[ -d $from/$part ]] || continue
      cp -cRn "$from/$part" "$cache/" 2>/dev/null || cp -Rn "$from/$part" "$cache/" 2>/dev/null || true
    done
  fi
  echo "==> Building in $dest (TAP_CODE_NEUTRAL_ROOT; package cache $cache)" >&2
  local status=0
  TAP_CODE_NEUTRAL_ACTIVE=1 PUB_CACHE=$cache "$dest/app/$script" "$out" || status=$?
  if ((status == 0)); then
    rm -rf "$dest"
  else
    echo "==> The build failed (exit $status); $dest is kept for inspection" >&2
  fi
  exit "$status"
}
tap_neutral_build "$@"
