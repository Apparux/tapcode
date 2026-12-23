# 已發佈的狀態（以 source 引用；呼叫的腳本要先定義 fail）：準備與發佈都照 release-number.sh plan --status 的同一份結果判斷。
# load_state <頻道> <提交>：讀一次，之後以 state <名稱> 取值，例如 state core_changed。
load_state() {
  STATE=$(scripts/release-number.sh plan "$2" --channel "$1" --status kv) || fail "无法读取已发布的版本"
}
state() { sed -n "s/^$1=//p" <<<"$STATE"; }
# published <core|app> <版本> <提交>：這個提交已發出這一版時回 0（同一個標籤的重跑）；還沒發出時回 1；
# 號碼被別的提交用掉、比已發佈的舊，或預覽版不是接在最近的正式版之後時停止。
published() {
  local line=$1 version=$2 commit=$3 newest from top base kind
  newest=$(state "${line}_newest")
  newest=${newest#"$line-"}
  if [[ -n $newest && $newest == "$version" ]]; then
    from=$(state "${line}_newest_commit")
    [[ $from =~ ^[0-9a-f]{7,40}$ && $commit == "$from"* ]] || fail "$line-$version 已由其他提交发布，请使用新的版本号"
    return 0
  fi
  if [[ -n $newest ]]; then
    top=$(printf '%s\n' "$newest" "$version" | sed -E 's/^(pre|dev)-//' | sort -V | tail -n 1)
    [[ ${newest#*-} != "${version#*-}" ]] || fail "$line-$version 的号码已由 $line-$newest 使用，请使用新的版本号"
    [[ $version =~ ^((pre|dev)-)?"$top"$ ]] || fail "$line-$version 比已发布的 $line-$newest 旧"
  fi
  # pre-0.1.1 比 0.1 新：先發了它，正式版 0.1 就再也發不出去。
  if [[ $version =~ ^(pre|dev)- ]]; then
    kind=${BASH_REMATCH[1]}
    base=$(state "${line}_base")
    [[ $version == "$kind-$base."* ]] || fail "$line-$version 应以 $kind-$base. 开头（$base 是最近的正式版，尚未发布正式版时为 0.0）"
  fi
  return 1
}
