#!/usr/bin/env python3
"""找出 shell 腳本裡「$變數」後面直接接非 ASCII 字元的寫法。

macOS 內建的 bash 3.2 在 UTF-8 語系會把這類位元組當成變數名稱的一部分（例如「$id（」讀成變數
「id\\xef」），搭配 set -u 就是 unbound variable。Linux 的 bash 不會重現，只能靠靜態檢查擋下：一律寫成
「${id}（」。註解行不檢查。用法：bash-unicode-check.py 檔案…（沒有給檔案時檢查 git 追蹤的 *.sh）。
"""
import re
import subprocess
import sys

PATTERN = re.compile(r'\$[A-Za-z_][A-Za-z0-9_]*(?=[^\x00-\x7f])')


def files():
    if len(sys.argv) > 1:
        return sys.argv[1:]
    listed = subprocess.run(['git', 'ls-files', '*.sh'], capture_output=True, text=True, check=True).stdout
    return [path for path in listed.splitlines() if path]


problems = []
for path in files():
    with open(path, encoding='utf-8', errors='surrogateescape') as handle:
        for number, line in enumerate(handle, 1):
            if line.lstrip().startswith('#'):
                continue
            for match in PATTERN.finditer(line):
                problems.append(f'{path}:{number}: {match.group(0)} 后面直接接非 ASCII 字符，请改用 ${{…}}')
for problem in problems:
    print(problem)
sys.exit(1 if problems else 0)
