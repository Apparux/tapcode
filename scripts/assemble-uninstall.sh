#!/usr/bin/env bash
# 公開版與離線 CLI 均可單獨使用；同步／封裝前可用 --check 核對已提交的輸出。
set -euo pipefail
cd "$(dirname "$0")"
case ${1:-} in ''|--check) ;; *) exit 2;; esac
python3 -I - "${1:-}" <<'PY'
from pathlib import Path
import sys
lib=Path('lib/uninstall.sh').read_text()
begin, end = '# BEGIN MANAGED UNINSTALL ENGINE\n', '# END MANAGED UNINSTALL ENGINE\n'
cli=Path('tap-code.sh')
head, sep, tail=cli.read_text().partition(begin)
_, closing, footer=tail.partition(end)
if not sep or not closing:
    sys.exit('卸载共用段边界有误。')
public=Path('uninstall.sh')
outputs={cli: head+begin+lib+end+footer,
         public: '#!/usr/bin/env bash\n# 由 scripts/assemble-uninstall.sh 组装，可独立执行。\nset -euo pipefail\n'+begin+lib+end+'command -v python3 >/dev/null || { echo "请先安装 Python 3。" >&2; exit 1; }\nmanaged_instances uninstall "$@"\n'}
for path,text in outputs.items():
    if sys.argv[1]=='--check':
        if not path.exists() or path.read_text()!=text:
            sys.exit(f'卸载共用段未同步：{path}')
    else:
        path.write_text(text)
        if path == public:
            path.chmod(0o755)
PY
