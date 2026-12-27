# 發佈前掃描的設定（以 source 引用）：另外擋提交者的信箱；公開倉庫不放行任何項目。
# 私有倉庫的開發版要連回自己檢查更新，建置時編進了倉庫名稱：只放行這幾個檔的這一條規則，其他檔與其他規則照擋。
_scripts=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
RELEASE_AUDIT_EXTRA_DENY=$("$_scripts/release-committers.sh")
RELEASE_AUDIT_ALLOW=''
if [[ ${REPO_PRIVATE:-false} == true && -f $_scripts/release-audit-rules.private.json ]]; then
  RELEASE_AUDIT_ALLOW='tap-code/tap-code-server:private_repo
tap-code/tap-code-server.exe:private_repo
lib/arm64-v8a/libapp.so:private_repo
Payload/Runner.app/Frameworks/App.framework/App:private_repo
Tap Code.app/Contents/Resources/install-local-service.sh:private_repo
Tap Code.app/Contents/Frameworks/App.framework/Versions/A/App:private_repo'
fi
export RELEASE_AUDIT_EXTRA_DENY RELEASE_AUDIT_ALLOW
