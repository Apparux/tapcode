#!/usr/bin/env bash
# 吃記憶體的工作（cargo 編譯與測試、前端建置與測試、掃描大檔案）放進有上限的臨時 systemd 單元：超過上限
# 只結束這個工作，避免在記憶體較小的機器上同時執行多個編譯或整份載入大型對話紀錄時耗盡記憶體、導致系統長時間換頁。
#
#   scripts/limit.sh [--max 2G] [--outside] [--] 命令 [參數…]
#
# --max      上限，預設 2G（或環境變數 TAP_CODE_MEMORY_MAX）。一律不准用 swap。
# --outside  在服務的程序樹之外以臨時服務執行，沿用目前目錄與 PATH、HOME、CARGO_*、RUSTUP_* 等環境變數。
#            cargo test 要用它：在 Tap-Code 會話裡跑時上層程序帶著 TAP_CODE_SESSION，
#            resources::tests::only_what_a_session_started_can_be_ended 一定失敗。
#
# 沒有 systemd（容器、CI）時照常直接執行。
set -euo pipefail

max=${TAP_CODE_MEMORY_MAX:-2G}
outside=false
while (($#)); do
  case $1 in
    --max)
      max=$2
      shift 2
      ;;
    --outside)
      outside=true
      shift
      ;;
    --)
      shift
      break
      ;;
    *) break ;;
  esac
done
if ((!$#)); then
  echo "usage: scripts/limit.sh [--max 2G] [--outside] [--] command [args...]" >&2
  exit 2
fi

if ! command -v systemd-run >/dev/null 2>&1 || [[ ! -d /run/systemd/system ]]; then
  exec nice -n 10 "$@"
fi
run=(systemd-run)
((EUID == 0)) || run+=(--user)
limits=(-p MemoryMax="$max" -p MemorySwapMax=0 --nice=10)

if $outside; then
  pass=()
  for name in PATH HOME LANG TERM $(compgen -e | grep -E '^(CARGO|RUSTUP|RUSTFLAGS$|RUST_|NPM_|NODE_)' || true); do
    pass+=(--setenv="$name")
  done
  exec "${run[@]}" --wait --pipe --quiet --collect --same-dir "${limits[@]}" "${pass[@]}" -- "$@"
fi
exec "${run[@]}" --scope --quiet --collect "${limits[@]}" -- "$@"
