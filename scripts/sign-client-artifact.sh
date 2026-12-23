#!/usr/bin/env bash
# 對發佈的用戶端安裝包產生 Ed25519 OpenSSH SSHSIG 簽章（<檔案>.sig），並以倉庫釘選公鑰清單自驗。
# 用法：scripts/sign-client-artifact.sh --platform <macos|windows> [--pubkeys <公鑰清單>] <檔案>
#
# - 私鑰從環境變數 CLIENT_UPDATE_SIGNING_KEY_BASE64 讀取（單行 base64），在 umask 077 的暫存目錄解碼，
#   簽完與自驗結束後由 trap 強制刪除；任何路徑都不印出私鑰、不開 set -x。
# - 暫存目錄放 $RUNNER_TEMP，未設時放 /var/tmp，不放 /tmp。
# - 缺少金鑰、格式異常或公鑰不在允許清單時一律刪除 .sig 並以非 0 退出。
# - 相容 macOS bash 3.2、Ubuntu 24.04 與 Windows Git Bash。
set -euo pipefail

usage() {
  echo "usage: sign-client-artifact.sh --platform <macos|windows> [--pubkeys <path>] <file>" >&2
  exit 2
}

platform=""
pubkeys=""
artifact=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --platform)
      [[ $# -ge 2 ]] || usage
      platform=$2
      shift 2
      ;;
    --pubkeys)
      [[ $# -ge 2 ]] || usage
      pubkeys=$2
      shift 2
      ;;
    -h|--help)
      usage
      ;;
    -*)
      echo "sign-client-artifact: unknown option: $1" >&2
      usage
      ;;
    *)
      if [[ -n $artifact ]]; then
        usage
      fi
      artifact=$1
      shift
      ;;
  esac
done

case "$platform" in
  macos|windows) ;;
  *)
    echo "sign-client-artifact: --platform must be macos or windows" >&2
    exit 2
    ;;
esac

if [[ -z $artifact || ! -f $artifact ]]; then
  echo "sign-client-artifact: artifact not found: $artifact" >&2
  exit 2
fi

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
if [[ -z $pubkeys ]]; then
  pubkeys=${TAP_CLIENT_UPDATE_PUBKEYS:-$repo_root/app/signing/client-update-pubkeys.txt}
fi
if [[ ! -f $pubkeys ]]; then
  echo "sign-client-artifact: public key list not found: $pubkeys" >&2
  exit 1
fi

if ! command -v ssh-keygen >/dev/null 2>&1; then
  echo "sign-client-artifact: ssh-keygen is required" >&2
  exit 1
fi

key_b64=${CLIENT_UPDATE_SIGNING_KEY_BASE64:-}
unset CLIENT_UPDATE_SIGNING_KEY_BASE64
# 去掉前後空白與換行（不印出內容）
key_b64_clean=$(printf '%s' "$key_b64" | tr -d ' \t\r\n')
unset key_b64
if [[ -z $key_b64_clean ]]; then
  echo "sign-client-artifact: missing CLIENT_UPDATE_SIGNING_KEY_BASE64; refusing to skip signing" >&2
  exit 1
fi

umask 077

tmp_base=${RUNNER_TEMP:-/var/tmp}
if command -v cygpath >/dev/null 2>&1; then
  tmp_base=$(cygpath -u "$tmp_base")
fi
mkdir -p "$tmp_base"
keydir=$(mktemp -d "$tmp_base/client-sign.XXXXXX")
chmod 0700 "$keydir"

sig_file="${artifact}.sig"
signed_ok=0
cleanup() {
  if [[ -n ${keydir:-} && -d $keydir ]]; then
    rm -rf "$keydir"
  fi
  if [[ $signed_ok -ne 1 ]]; then
    rm -f "$sig_file"
  fi
}
trap cleanup EXIT

# 相容 GNU base64 (-d) 與舊 BSD base64 (-D)
b64_flag="-d"
if ! printf 'QQ==' | base64 -d >/dev/null 2>&1; then
  b64_flag="-D"
fi

key_file="$keydir/key"
if ! printf '%s' "$key_b64_clean" | base64 "$b64_flag" >"$key_file" 2>/dev/null; then
  unset key_b64_clean
  echo "sign-client-artifact: failed to decode CLIENT_UPDATE_SIGNING_KEY_BASE64" >&2
  exit 1
fi
unset key_b64_clean
chmod 0600 "$key_file"

if ! ssh-keygen -y -f "$key_file" >/dev/null 2>&1; then
  echo "sign-client-artifact: decoded key is not a valid unencrypted SSH private key" >&2
  exit 1
fi

# 讀取允許公鑰清單，組裝 allowed_signers（每行一把 ssh-ed25519 公鑰）
allowed_file="$keydir/allowed_signers"
: >"$allowed_file"
key_count=0
while IFS= read -r raw_line || [[ -n $raw_line ]]; do
  line=$(printf '%s' "$raw_line" | tr -d '\r')
  # 去除前導空白
  trimmed=${line#"${line%%[![:space:]]*}"}
  if [[ -z $trimmed || ${trimmed:0:1} == "#" ]]; then
    continue
  fi
  set -- $trimmed
  key_type=${1:-}
  key_data=${2:-}
  if [[ $key_type != "ssh-ed25519" || -z $key_data ]]; then
    echo "sign-client-artifact: unsupported public key entry in $pubkeys (expected ssh-ed25519)" >&2
    exit 1
  fi
  printf 'tap-code-update %s %s\n' "$key_type" "$key_data" >>"$allowed_file"
  key_count=$((key_count + 1))
done <"$pubkeys"

if [[ $key_count -eq 0 ]]; then
  echo "sign-client-artifact: no valid ssh-ed25519 public keys found in $pubkeys" >&2
  exit 1
fi

namespace="tap-code-update-$platform"
rm -f "$sig_file"
if ! ssh-keygen -q -Y sign -f "$key_file" -n "$namespace" "$artifact"; then
  echo "sign-client-artifact: ssh-keygen -Y sign failed" >&2
  exit 1
fi

if [[ ! -f $sig_file ]]; then
  echo "sign-client-artifact: expected signature file not produced: $sig_file" >&2
  exit 1
fi

# 檢查簽章檔格式與大小上限（< 1024 bytes，標準 SSHSIG armor）
sig_bytes=$(wc -c <"$sig_file" | tr -d ' \t\r\n')
if [[ -z $sig_bytes || $sig_bytes -le 0 || $sig_bytes -ge 1024 ]]; then
  echo "sign-client-artifact: unexpected signature size (${sig_bytes:-0} bytes)" >&2
  exit 1
fi
first_line=$(head -n 1 "$sig_file" | tr -d '\r')
last_line=$(tail -n 1 "$sig_file" | tr -d '\r')
if [[ $first_line != "-----BEGIN SSH SIGNATURE-----" || $last_line != "-----END SSH SIGNATURE-----" ]]; then
  echo "sign-client-artifact: invalid SSHSIG armor markers in $sig_file" >&2
  exit 1
fi

# 立即以倉庫釘選公鑰自驗：公鑰不在清單中或簽章無效時刪除 .sig 並失敗
if ! ssh-keygen -Y verify -f "$allowed_file" -I tap-code-update -n "$namespace" -s "$sig_file" <"$artifact" >/dev/null 2>&1; then
  echo "sign-client-artifact: signature self-verification failed against $pubkeys (namespace=$namespace)" >&2
  rm -f "$sig_file"
  exit 1
fi

signed_ok=1
echo "Signed $(basename "$artifact") -> $(basename "$sig_file") (namespace=$namespace, verified against $key_count key(s))"
