//! 內建與遠端公開靜態模型清單（`model-manifest.json`）：
//! - 編譯時內建 `server/src/model-manifest.json`，離線開箱即用。
//! - 預設可定期從自身 GitHub 公開倉拉取同名靜態檔（不攜帶任何帳號憑據，不連接任何官方模型供應商接口），
//!   可透過設定開關或 `TAP_CODE_MODEL_MANIFEST_AUTO_SYNC=0` 徹底關閉。
//! - 遠端清單通過格式與 `updatedAt` 單調遞增校驗後才原子落盤取代本地快取。

use super::{Effort, Model, Speed};
use anyhow::{bail, Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    cmp::Ordering,
    collections::BTreeMap,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, OnceLock, RwLock},
    time::{Duration, Instant},
};

const BUILTIN_JSON: &str = include_str!("../model-manifest.json");
const DEFAULT_URL: &str =
    "https://raw.githubusercontent.com/tapaixx/Tap-Code/main/model-manifest.json";
const LIMIT: usize = 2 * 1024 * 1024;
const SYNC_INTERVAL_MS: u64 = 6 * 3_600_000;
const RETRY_COOLDOWN: Duration = Duration::from_secs(300);

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq)]
#[serde(untagged)]
enum EffortEntry {
    Id(String),
    Full(Effort),
}

impl EffortEntry {
    fn into_effort(self) -> Option<Effort> {
        match self {
            Self::Id(id) => {
                let id = id.trim().to_string();
                (!id.is_empty() && !id.chars().any(char::is_control)).then_some(Effort {
                    id,
                    description: None,
                })
            }
            Self::Full(mut effort) => {
                effort.id = effort.id.trim().to_string();
                (!effort.id.is_empty() && !effort.id.chars().any(char::is_control))
                    .then_some(effort)
            }
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
struct ManifestModel {
    id: String,
    name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    description: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    context_window: Option<u64>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    efforts: Vec<EffortEntry>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    default_effort: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    speeds: Vec<Speed>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    default_speed: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    resolved: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    min_cli_version: Option<String>,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
struct RawManifest {
    version: u32,
    updated_at: String,
    agents: BTreeMap<String, Vec<ManifestModel>>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Manifest {
    pub version: u32,
    pub updated_at: String,
    pub agents: BTreeMap<String, Vec<Model>>,
    pub source: Option<String>,
    pub synced_at: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct StoredManifest {
    manifest: RawManifest,
    source: String,
    synced_at: u64,
}

#[derive(Clone, Copy, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
struct Settings {
    #[serde(default = "default_true")]
    auto_sync: bool,
}

fn default_true() -> bool {
    true
}

impl Default for Settings {
    fn default() -> Self {
        Self { auto_sync: true }
    }
}

#[derive(Default)]
struct Policy {
    settings: Settings,
    last_attempt: Option<Instant>,
    generation: u64,
}

static BUILTIN: OnceLock<Manifest> = OnceLock::new();
static CURRENT: RwLock<Option<Arc<Manifest>>> = RwLock::new(None);
static FILE: OnceLock<PathBuf> = OnceLock::new();
static POLICY: Mutex<Policy> = Mutex::new(Policy {
    settings: Settings { auto_sync: true },
    last_attempt: None,
    generation: 0,
});
static DOWNLOAD: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
static WAKE: tokio::sync::Notify = tokio::sync::Notify::const_new();

fn builtin() -> &'static Manifest {
    BUILTIN.get_or_init(|| {
        let raw = parse_raw(BUILTIN_JSON.as_bytes()).expect("内置 model-manifest.json 格式有误");
        to_manifest(raw, None, None)
    })
}

fn valid_timestamp(ts: &str) -> bool {
    let bytes = ts.as_bytes();
    bytes.len() >= 10
        && bytes.len() <= 40
        && ts.is_ascii()
        && !ts.chars().any(char::is_control)
        && bytes[0..4].iter().all(u8::is_ascii_digit)
        && bytes[4] == b'-'
        && bytes[5..7].iter().all(u8::is_ascii_digit)
        && bytes[7] == b'-'
        && bytes[8..10].iter().all(u8::is_ascii_digit)
}

fn parse_raw(bytes: &[u8]) -> Result<RawManifest> {
    let mut raw: RawManifest = serde_json::from_slice(bytes).context("模型清单格式有误")?;
    if raw.version != 1 {
        bail!("不支持的模型清单版本：{}", raw.version);
    }
    raw.updated_at = raw.updated_at.trim().to_string();
    if !valid_timestamp(&raw.updated_at) {
        bail!("模型清单缺少有效的更新时间");
    }
    if raw.agents.is_empty() {
        bail!("模型清单内容为空");
    }
    for (agent, list) in &mut raw.agents {
        if agent.trim().is_empty() {
            bail!("模型清单包含空的 Agent 标识");
        }
        for model in list.iter_mut() {
            model.id = model.id.trim().to_string();
            model.name = model.name.trim().to_string();
            if model.id.is_empty()
                || model.id.chars().count() > 160
                || model.id.chars().any(char::is_control)
            {
                bail!("模型清单包含无效的模型标识");
            }
            if model.name.is_empty()
                || model.name.chars().count() > 240
                || model.name.chars().any(char::is_control)
            {
                bail!("模型清单包含无效的模型名称");
            }
        }
    }
    Ok(raw)
}

fn to_manifest(raw: RawManifest, source: Option<String>, synced_at: Option<u64>) -> Manifest {
    let agents = raw
        .agents
        .into_iter()
        .map(|(agent, entries)| {
            let models = entries
                .into_iter()
                .map(|entry| Model {
                    context_window: entry.context_window.filter(|w| *w > 0),
                    id: entry.id,
                    name: entry.name,
                    description: entry
                        .description
                        .map(|d| d.trim().to_string())
                        .filter(|d| !d.is_empty()),
                    efforts: entry
                        .efforts
                        .into_iter()
                        .filter_map(EffortEntry::into_effort)
                        .collect(),
                    default_effort: entry
                        .default_effort
                        .map(|d| d.trim().to_string())
                        .filter(|d| !d.is_empty()),
                    speeds: entry.speeds,
                    default_speed: entry
                        .default_speed
                        .map(|d| d.trim().to_string())
                        .filter(|d| !d.is_empty()),
                    resolved: entry
                        .resolved
                        .map(|r| r.trim().to_string())
                        .filter(|r| !r.is_empty()),
                    min_cli_version: entry
                        .min_cli_version
                        .map(|v| v.trim().to_string())
                        .filter(|v| !v.is_empty()),
                    observed_at: None,
                })
                .collect();
            (agent, models)
        })
        .collect();
    Manifest {
        version: raw.version,
        updated_at: raw.updated_at,
        agents,
        source,
        synced_at,
    }
}

fn active() -> Arc<Manifest> {
    if let Some(current) = CURRENT.read().ok().and_then(|guard| guard.clone()) {
        if current.updated_at.as_str() >= builtin().updated_at.as_str() {
            return current;
        }
    }
    Arc::new(builtin().clone())
}

fn custom_url() -> Option<String> {
    std::env::var("TAP_CODE_MODEL_MANIFEST_URL")
        .ok()
        .map(|v| v.trim().to_string())
        .filter(|v| v.starts_with("https://") || v.starts_with("http://"))
}

fn manifest_url() -> String {
    custom_url().unwrap_or_else(|| DEFAULT_URL.to_string())
}

fn canonical_manifest_source(url: &str) -> String {
    let trimmed = url.trim();
    let is_public_default = crate::update::PUBLIC_REPO_ALIASES.iter().any(|repo| {
        let candidate =
            format!("https://raw.githubusercontent.com/{repo}/main/model-manifest.json");
        trimmed.eq_ignore_ascii_case(&candidate)
    });
    if is_public_default {
        DEFAULT_URL.to_string()
    } else {
        url.to_string()
    }
}

fn source_label(url: &str) -> String {
    if url == DEFAULT_URL {
        "GitHub（tapaixx/Tap-Code）".into()
    } else {
        crate::agents::probe::host(url)
    }
}

fn write_atomic(path: &Path, bytes: &[u8]) -> Result<()> {
    let parent = path.parent().context("模型清单目录无效")?;
    std::fs::create_dir_all(parent)?;
    let tmp = path.with_extension(format!("tmp-{}", uuid::Uuid::new_v4()));
    std::fs::write(&tmp, bytes)?;
    if let Err(error) = std::fs::rename(&tmp, path) {
        let _ = std::fs::remove_file(&tmp);
        return Err(error.into());
    }
    Ok(())
}

fn save_settings(settings: Settings) -> Result<()> {
    let Some(file) = FILE.get() else {
        return Ok(());
    };
    let path = file.with_file_name("model-manifest-settings.json");
    write_atomic(&path, &serde_json::to_vec(&settings)?).context("模型清单设置保存失败")
}

/// 啟動時從資料目錄載入設定與先前同步過的公開模型清單（不發起網路請求）。
pub fn open(data_dir: &Path) {
    let file = FILE.get_or_init(|| data_dir.join("model-manifest.json"));
    let settings_path = file.with_file_name("model-manifest-settings.json");
    let mut settings = match std::fs::read(&settings_path) {
        Ok(bytes) => serde_json::from_slice::<Settings>(&bytes).unwrap_or_default(),
        Err(_) => Settings::default(),
    };
    if std::env::var("TAP_CODE_MODEL_MANIFEST_AUTO_SYNC").as_deref() == Ok("0") {
        settings.auto_sync = false;
    }
    POLICY.lock().unwrap().settings = settings;

    let Ok(bytes) = std::fs::read(file) else {
        return;
    };
    if let Ok(stored) = serde_json::from_slice::<StoredManifest>(&bytes) {
        if let Some(raw) = serde_json::to_vec(&stored.manifest)
            .ok()
            .and_then(|b| parse_raw(&b).ok())
        {
            let loaded = to_manifest(
                raw,
                Some(canonical_manifest_source(&stored.source)),
                Some(stored.synced_at),
            );
            if loaded.updated_at.as_str() >= builtin().updated_at.as_str() {
                if let Ok(mut guard) = CURRENT.write() {
                    *guard = Some(Arc::new(loaded));
                }
            }
        }
    }
}

/// 取得某 CLI 在目前生效的公開／內建模型清單中的條目；若提供已安裝版本，過濾掉不滿足 `minCliVersion` 的模型。
pub fn models_for(agent: &str, installed_version: Option<&str>) -> Vec<Model> {
    let manifest = active();
    let Some(list) = manifest.agents.get(agent) else {
        return Vec::new();
    };
    list.iter()
        .filter(|model| match (&model.min_cli_version, installed_version) {
            (Some(min), Some(installed)) => {
                crate::agents::releases::compare(installed, min) != Ordering::Less
            }
            _ => true,
        })
        .cloned()
        .collect()
}

pub fn status() -> Value {
    let settings = POLICY.lock().unwrap().settings;
    let url = manifest_url();
    let current = active();
    let total: usize = current.agents.values().map(Vec::len).sum();
    json!({
        "version": current.version,
        "synced": current.synced_at.is_some(),
        "autoSync": settings.auto_sync,
        "updatedAt": current.updated_at,
        "builtinUpdatedAt": builtin().updated_at,
        "syncedAt": current.synced_at,
        "source": current.source.as_deref().map(source_label).unwrap_or_else(|| source_label(&url)),
        "customUrl": custom_url().is_some(),
        "count": total,
    })
}

pub fn update_settings(auto_sync: bool) -> Result<Value> {
    let mut p = POLICY.lock().unwrap();
    let enabled = auto_sync && !p.settings.auto_sync;
    p.settings.auto_sync = auto_sync;
    save_settings(p.settings)?;
    p.generation = p.generation.wrapping_add(1);
    if enabled {
        p.last_attempt = None;
        WAKE.notify_one();
    }
    drop(p);
    Ok(status())
}

fn allow_redirect(previous: &[reqwest::Url], next: &reqwest::Url) -> bool {
    previous.len() <= 5
        && matches!(next.scheme(), "http" | "https")
        && !previous
            .last()
            .is_some_and(|p| p.scheme() == "https" && next.scheme() == "http")
}

async fn download(url: &str) -> Result<Vec<u8>> {
    let client = crate::net_proxy::apply_env_proxy(
        reqwest::Client::builder()
            .connect_timeout(Duration::from_secs(10))
            .timeout(Duration::from_secs(20))
            .redirect(reqwest::redirect::Policy::custom(|attempt| {
                if allow_redirect(attempt.previous(), attempt.url()) {
                    attempt.follow()
                } else {
                    attempt.stop()
                }
            }))
            .user_agent(format!("Tap-Code/{}", crate::VERSION)),
    )
    .build()?;
    let mut response = client
        .get(url)
        .send()
        .await
        .with_context(|| format!("无法下载公开模型清单（{}）", source_label(url)))?;
    if !response.status().is_success() {
        bail!(
            "下载公开模型清单失败（HTTP {}）",
            response.status().as_u16()
        );
    }
    let mut out = Vec::new();
    while let Some(chunk) = response.chunk().await? {
        if out.len() + chunk.len() > LIMIT {
            bail!("公开模型清单文件过大，已取消更新");
        }
        out.extend_from_slice(&chunk);
    }
    Ok(out)
}

async fn refresh(cooldown: Option<Duration>) -> Result<bool> {
    let _guard = DOWNLOAD.lock().await;
    let generation = {
        let mut p = POLICY.lock().unwrap();
        if let Some(cooldown) = cooldown {
            let now = crate::storage::now();
            let current = active();
            let stale = current
                .synced_at
                .is_none_or(|at| now.saturating_sub(at) >= SYNC_INTERVAL_MS);
            let ready = p.last_attempt.is_none_or(|at| at.elapsed() >= cooldown);
            if !p.settings.auto_sync || !stale || !ready {
                return Ok(false);
            }
            p.last_attempt = Some(Instant::now());
        }
        p.generation
    };

    let url = manifest_url();
    let bytes = download(&url).await?;
    let raw = parse_raw(&bytes)?;
    let current = active();
    if raw.updated_at.as_str() < current.updated_at.as_str() {
        return Ok(false);
    }
    let now = crate::storage::now();
    let stored = StoredManifest {
        manifest: raw.clone(),
        source: url.clone(),
        synced_at: now,
    };
    let loaded = to_manifest(raw, Some(url.clone()), Some(now));

    if cooldown.is_some() {
        let p = POLICY.lock().unwrap();
        if !p.settings.auto_sync || p.generation != generation {
            return Ok(false);
        }
    }

    if let Some(file) = FILE.get() {
        let encoded = serde_json::to_vec_pretty(&stored)?;
        write_atomic(file, &encoded).context("公开模型清单保存失败")?;
    }
    if let Ok(mut guard) = CURRENT.write() {
        *guard = Some(Arc::new(loaded));
    }
    crate::log_info!(
        "已同步公开模型清单（{}），来源 {}",
        active().updated_at,
        source_label(&url)
    );
    Ok(true)
}

/// 顯式同步一次公開 `model-manifest.json`（零憑據、純公開靜態檔）。
pub async fn sync() -> Result<Value> {
    refresh(None).await?;
    Ok(status())
}

/// 背景定期同步公開 `model-manifest.json`（僅在開啟 autoSync 且未設 `TAP_CODE_MODEL_MANIFEST_AUTO_SYNC=0` 時運作）。
pub fn spawn_auto_sync(state: Arc<crate::AppState>) {
    if std::env::var("TAP_CODE_MODEL_MANIFEST_AUTO_SYNC").as_deref() == Ok("0") {
        return;
    }
    let delay = |key: &str, default: u64| {
        Duration::from_millis(
            std::env::var(key)
                .ok()
                .and_then(|v| v.parse::<u64>().ok())
                .unwrap_or(default)
                .max(1),
        )
    };
    let mut wait = delay("TAP_CODE_MODEL_MANIFEST_SYNC_DELAY_MS", 120_000);
    let interval = delay("TAP_CODE_MODEL_MANIFEST_SYNC_INTERVAL_MS", 3_600_000);
    let mut shutdown = state.shutdown.subscribe();
    tokio::spawn(async move {
        loop {
            tokio::select! {
                _ = shutdown.changed() => break,
                _ = WAKE.notified() => {},
                _ = tokio::time::sleep(wait) => {},
            }
            wait = interval;
            let result = tokio::select! {
                _ = shutdown.changed() => break,
                res = refresh(Some(RETRY_COOLDOWN)) => res,
            };
            match result {
                Ok(true) => {
                    super::seed_known(&state.store, &state.sessions.native);
                }
                Ok(false) => {}
                Err(error) => crate::log_warn!("自动同步公开模型清单失败：{error:#}"),
            }
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn builtin_manifest_parses_and_filters_by_min_cli_version() {
        let claude = models_for("claude", None);
        assert!(claude
            .iter()
            .any(|m| m.id == "opus" && !m.speeds.is_empty()));
        assert!(claude.iter().any(|m| m.id == "sonnet"));

        let codex_new = models_for("codex", Some("0.170.0"));
        assert!(codex_new.iter().any(|m| m.id == "gpt-6.1-sol"));

        let codex_old = models_for("codex", Some("0.150.0"));
        assert!(!codex_old.iter().any(|m| m.id == "gpt-6.1-sol"));
        assert!(codex_old.iter().any(|m| m.id == "gpt-5.4"));

        let agy = models_for("agy", Some("1.5.26"));
        assert_eq!(agy.len(), 44);
        assert!(agy.iter().any(|m| m.id == "Gemini 4 Neon (High)"
            && m.efforts
                .iter()
                .map(|e| e.id.as_str())
                .eq(["low", "medium", "high", "xhigh"])));
        assert!(agy.iter().any(|m| m.id == "Claude Opus 5.5 (High)"
            && m.resolved.as_deref() == Some("claude-opus-5-5-high")
            && m.efforts
                .iter()
                .map(|e| e.id.as_str())
                .eq(["low", "medium", "high", "max"])));
        assert!(agy.iter().any(|m| m.id == "Gemini Helium (High)"
            && m.resolved.as_deref() == Some("gemini-helium-high")
            && m.efforts
                .iter()
                .map(|e| e.id.as_str())
                .eq(["low", "medium", "high", "xhigh"])));

        let agy_1517 = models_for("agy", Some("1.5.17"));
        assert_eq!(agy_1517.len(), 25);

        let agy_old = models_for("agy", Some("1.5.0"));
        assert!(agy_old.is_empty());
    }

    #[test]
    fn invalid_manifest_payloads_are_rejected() {
        assert!(parse_raw(
            br#"{"version":2,"updatedAt":"2026-12-18T00:00:00Z","agents":{"claude":[]}}"#
        )
        .is_err());
        assert!(parse_raw(br#"{"version":1,"updatedAt":"bad","agents":{"claude":[]}}"#).is_err());
        assert!(
            parse_raw(br#"{"version":1,"updatedAt":"2026-12-18T00:00:00Z","agents":{}}"#).is_err()
        );
        assert!(parse_raw(br#"{"version":1,"updatedAt":"2026-12-18T00:00:00Z","agents":{"claude":[{"id":"bad\nid","name":"Bad"}]}}"#).is_err());
    }

    #[tokio::test]
    async fn download_fetches_public_manifest_without_credentials() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let body = r#"{"version":1,"updatedAt":"2026-12-19T00:00:00Z","agents":{"claude":[{"id":"opus","name":"Opus 6","efforts":["low","high"],"minCliVersion":"2.1.0"}]}}"#;
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buf = vec![0u8; 4096];
            let read = socket.read(&mut buf).await.unwrap();
            let reply = format!(
                "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                body.len()
            );
            socket.write_all(reply.as_bytes()).await.unwrap();
            String::from_utf8_lossy(&buf[..read]).into_owned()
        });
        let raw_bytes = download(&format!("http://{addr}/model-manifest.json"))
            .await
            .unwrap();
        let request = server.await.unwrap();
        assert!(!request.to_ascii_lowercase().contains("authorization:"));
        assert!(!request.to_ascii_lowercase().contains("x-api-key:"));
        let parsed = parse_raw(&raw_bytes).unwrap();
        assert_eq!(parsed.updated_at, "2026-12-19T00:00:00Z");
        let manifest = to_manifest(parsed, None, None);
        assert_eq!(manifest.agents["claude"][0].name, "Opus 6");
        assert_eq!(
            manifest.agents["claude"][0].min_cli_version.as_deref(),
            Some("2.1.0")
        );
    }

    #[test]
    fn canonical_manifest_source_recognizes_public_repo_aliases_without_matching_dev_suffix() {
        for alias in [
            "tapaixx/tapcode",
            "TAPAIXX/TAPCODE",
            "tapaixx/tap-code-releases",
            "TAPAIXX/Tap-Code-Releases",
            "tapaixx/Tap-Code",
            "TAPAIXX/tap-code",
        ] {
            let url =
                format!("  https://raw.githubusercontent.com/{alias}/main/model-manifest.json  ");
            let normalized = canonical_manifest_source(&url);
            assert_eq!(normalized, DEFAULT_URL);
            assert_eq!(source_label(&normalized), "GitHub（tapaixx/Tap-Code）");
        }

        let dev_repo = format!("tapaixx/{}-{}", "Tap-Code", "dev");
        let dev_url =
            format!("https://raw.githubusercontent.com/{dev_repo}/main/model-manifest.json");
        assert_eq!(canonical_manifest_source(&dev_url), dev_url);
        let branch_url =
            "https://raw.githubusercontent.com/tapaixx/Tap-Code/dev/model-manifest.json";
        assert_eq!(canonical_manifest_source(branch_url), branch_url);
    }
}
