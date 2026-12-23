# 一次發佈該有哪些附件（以 source 引用）：簽章與發佈都照這份清單核對，少一個或多一個都停止。
# expected_core_files <版本> <transition|pure>、expected_app_files <版本>：一行一個檔名。
expected_core_files() {
  local ver=$1 family=core file
  [[ $2 != pure ]] || family=kernel
  echo "tap-code-core-$ver-release.json"
  for file in linux-x64.tar.gz macos-arm64.tar.gz windows-x64.zip; do
    echo "tap-code-$family-$ver-$file"
    echo "tap-code-$family-$ver-$file.sha256"
  done
}
expected_app_files() {
  local ver=$1 file
  for file in web.tar.gz ios-unsigned.ipa macos-unsigned.dmg android-arm64.apk windows-x64-setup.exe windows-x64-unsigned.zip; do
    echo "Tap-Code-$ver-$file"
    echo "Tap-Code-$ver-$file.sha256"
  done
  echo "Tap-Code-$ver-macos-unsigned.dmg.sig"
  echo "Tap-Code-$ver-windows-x64-setup.exe.sig"
}
# 建置產物：還沒有這兩個 .sig，APK 是未簽名的檔名。
expected_unsigned_app_files() {
  expected_app_files "$1" | grep -v '\.sig$' | sed 's|-android-arm64\.apk|-android-arm64-unsigned.apk|'
}
# require_files <資料夾> <說明>：從標準輸入讀檔名清單，資料夾裡的檔案要正好是這些。
require_files() {
  local want have
  want=$(LC_ALL=C sort)
  have=$(cd "$1" 2>/dev/null && find . -type f | sed 's|^\./||' | LC_ALL=C sort)
  [[ $have == "$want" ]] || {
    echo "$2: the files are not exactly the expected ones:" >&2
    diff <(printf '%s\n' "$want") <(printf '%s\n' "$have") >&2 || true
    return 1
  }
}
# files_digest <資料夾>：整份檔案清單（SHA-256 與檔名，照檔名排序）的雜湊。核准、簽章與發佈以它確認是同一份內容。
files_digest() {
  local file
  (cd "$1" && find . -type f | sed 's|^\./||' | LC_ALL=C sort | while IFS= read -r file; do
    printf '%s  %s\n' "$(sha256sum <"$file" | cut -d' ' -f1)" "$file"
  done) | sha256sum | cut -d' ' -f1
}
# merge_files <來源> <目的地>：把各平台產物資料夾裡的檔案放在一起；同名的檔案出現兩次就停止，不讓後來的蓋掉前面的。
merge_files() {
  local file
  while IFS= read -r file; do
    [[ ! -e $2/${file##*/} ]] || { echo "duplicate file in the build artifacts: ${file##*/}" >&2; return 1; }
    cp "$file" "$2/"
  done < <(find "$1" -type f | LC_ALL=C sort)
}
