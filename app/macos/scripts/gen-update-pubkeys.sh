#!/usr/bin/env bash
# 將倉庫中的 app/signing/client-update-pubkeys.txt 解析為 32 位元組 Ed25519 公鑰常數，
# 產生 app/macos/Runner/SelfUpdatePubkeys.swift 以便編進主執行檔（受 codesign 封印）。
# 不輸出檔案路徑、公鑰註解或任何建置環境資訊，以通過發佈前審計。
# 相容 macOS 內建 bash 3.2。
# 用法：gen-update-pubkeys.sh [--check] [--input PATH] [--output PATH]
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
app_dir=$(cd "$script_dir/../.." && pwd)
input="$app_dir/signing/client-update-pubkeys.txt"
output="$app_dir/macos/Runner/SelfUpdatePubkeys.swift"
check_only=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check)
      check_only=1
      shift
      ;;
    --input)
      [[ $# -ge 2 ]] || { echo "缺少 --input 參數" >&2; exit 2; }
      input=$2
      shift 2
      ;;
    --output)
      [[ $# -ge 2 ]] || { echo "缺少 --output 參數" >&2; exit 2; }
      output=$2
      shift 2
      ;;
    *)
      echo "未知參數：$1" >&2
      exit 2
      ;;
  esac
done

[[ -f $input ]] || { echo "找不到公鑰清單：$input" >&2; exit 1; }

python3 - "$input" "$output" "$check_only" <<'PY'
import base64
import struct
import sys
from pathlib import Path

input_path = Path(sys.argv[1])
output_path = Path(sys.argv[2])
check_only = sys.argv[3] == "1"

raw_lines = input_path.read_text(encoding="utf-8").splitlines()
keys = []
seen = set()

for lineno, line in enumerate(raw_lines, 1):
    stripped = line.strip()
    if not stripped or stripped.startswith("#"):
        continue
    parts = stripped.split()
    if len(parts) < 2:
        sys.stderr.write(f"錯誤：公鑰清單第 {lineno} 行格式不完整\n")
        sys.exit(1)
    key_type, b64_blob = parts[0], parts[1]
    if key_type != "ssh-ed25519":
        sys.stderr.write(f"錯誤：公鑰清單第 {lineno} 行僅支援 ssh-ed25519，收到 {key_type}\n")
        sys.exit(1)
    try:
        blob = base64.b64decode(b64_blob.encode("ascii"), validate=True)
    except Exception as exc:
        sys.stderr.write(f"錯誤：公鑰清單第 {lineno} 行 Base64 解碼失敗：{exc}\n")
        sys.exit(1)
    # OpenSSH ssh-ed25519 blob 固定結構：uint32(11) || "ssh-ed25519" || uint32(32) || <32 bytes>
    if len(blob) != 4 + 11 + 4 + 32:
        sys.stderr.write(f"錯誤：公鑰清單第 {lineno} 行 blob 長度應為 51 位元組，實際為 {len(blob)}\n")
        sys.exit(1)
    t_len = struct.unpack(">I", blob[0:4])[0]
    if t_len != 11 or blob[4:15] != b"ssh-ed25519":
        sys.stderr.write(f"錯誤：公鑰清單第 {lineno} 行內部金鑰類型不符\n")
        sys.exit(1)
    k_len = struct.unpack(">I", blob[15:19])[0]
    if k_len != 32:
        sys.stderr.write(f"錯誤：公鑰清單第 {lineno} 行公鑰長度應為 32，實際為 {k_len}\n")
        sys.exit(1)
    raw_key = blob[19:51]
    if raw_key in seen:
        sys.stderr.write(f"錯誤：公鑰清單第 {lineno} 行包含重複公鑰\n")
        sys.exit(1)
    seen.add(raw_key)
    keys.append(raw_key)

if not keys:
    sys.stderr.write("錯誤：公鑰清單不得為空\n")
    sys.exit(1)
if len(keys) > 2:
    sys.stderr.write(f"錯誤：公鑰清單最多允許 2 把公鑰（輪替過渡期），目前有 {len(keys)} 把\n")
    sys.exit(1)

lines = [
    "// 本檔案由 app/macos/scripts/gen-update-pubkeys.sh 依 app/signing/client-update-pubkeys.txt 產生，請勿手動修改。",
    "// 僅內嵌 32 位元組 Ed25519 原始公鑰常數，隨主執行檔一併受 codesign 封印。",
    "",
    "enum SelfUpdateEmbeddedPubkeys {",
    "  static let keys: [[UInt8]] = [",
]
for raw_key in keys:
    lines.append("    [")
    for offset in range(0, 32, 8):
        chunk = ", ".join(f"0x{b:02X}" for b in raw_key[offset : offset + 8])
        lines.append(f"      {chunk},")
    lines.append("    ],")
lines.append("  ]")
lines.append("}")
lines.append("")
generated = "\n".join(lines)

if check_only:
    if not output_path.is_file():
        sys.stderr.write(f"錯誤：缺少已產生的公鑰檔 {output_path}\n")
        sys.exit(1)
    existing = output_path.read_text(encoding="utf-8")
    if existing != generated:
        sys.stderr.write("錯誤：SelfUpdatePubkeys.swift 與 client-update-pubkeys.txt 不一致，請重跑 gen-update-pubkeys.sh\n")
        sys.exit(1)
    sys.exit(0)

if output_path.is_file() and output_path.read_text(encoding="utf-8") == generated:
    sys.exit(0)

output_path.parent.mkdir(parents=True, exist_ok=True)
output_path.write_text(generated, encoding="utf-8")
PY
