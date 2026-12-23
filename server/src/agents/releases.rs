//! CLI 有沒有新版本：最新的版本號（npm 的 dist-tags、PyPI）與從現在這一版到最新的更新說明
//! （CHANGELOG.md、GitHub 的 releases）。只讀公開的網址；查不到時照實說。各 CLI 去哪裡查寫在它的外掛
//! （harness/ 的 `Cli::release`）或範本（`agents/defs.rs`）。

use anyhow::{bail, Context, Result};
use serde::Serialize;
use serde_json::Value;
use std::{cmp::Ordering, time::Duration};

/// 去哪裡查一個 CLI 的新版本。
#[derive(Clone, Copy, Debug)]
pub struct Source {
    pub registry: Registry,
    pub notes: Notes,
}

/// 最新的版本號從哪裡來。
#[derive(Clone, Copy, Debug)]
pub enum Registry {
    /// npm 套件（看 dist-tags）。
    Npm(&'static str),
    /// PyPI 套件。
    PyPi(&'static str),
}

/// 更新說明在哪裡。
#[derive(Clone, Copy, Debug)]
pub enum Notes {
    /// 一份 Markdown 的 CHANGELOG（「## 版本」一節一版，新的在前）：原始檔與給人看的網頁。
    Changelog {
        raw: &'static str,
        page: &'static str,
    },
    /// GitHub 的 releases：倉庫與標籤的前綴（Codex 是 `rust-v`）。
    Github {
        repo: &'static str,
        prefix: &'static str,
    },
}

impl Notes {
    /// 完整的更新說明（給人看的網頁）。
    pub fn page(&self) -> String {
        match self {
            Notes::Changelog { page, .. } => page.to_string(),
            Notes::Github { repo, .. } => format!("https://github.com/{repo}/releases"),
        }
    }
}

/// 一版的更新說明。
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Entry {
    pub version: String,
    /// 發布時間（GitHub 的 releases 才有，照原樣的 UTC 時間 `2026-10-23T04:48:10Z`）：頁面換成裝置所在時區的
    /// 日期。不在這裡截成日期：截出來的是 UTC 的日期，跟使用者所在地差一天的時候會寫錯。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub date: Option<String>,
    pub items: Vec<String>,
    /// 沒列出來的幾條：別的產品（VS Code、雲端會話…）、別的系統的，或太多了。
    #[serde(skip_serializing_if = "is_zero")]
    pub hidden: usize,
}

fn is_zero(value: &usize) -> bool {
    *value == 0
}

/// 一版最多列幾條（自動產生的說明一版可以上百條）。
const ITEMS: usize = 30;
/// CHANGELOG 只讀開頭這麼多（新的在前；整份上 MB）。
const CHANGELOG_BYTES: usize = 256 * 1024;

/// 查到的：最新的版本與讀到的更新說明（新的在前）。
#[derive(Clone, Debug)]
pub struct Found {
    pub latest: String,
    pub notes: Vec<Entry>,
    /// 更新說明讀不到時的原因（版本照樣有）。
    pub notes_error: Option<String>,
}

/// 版本號比大小：照數字一段一段比（`2.1.310` > `2.1.99`）；帶 `-alpha` 這類後綴的算比沒有的小。
pub fn compare(a: &str, b: &str) -> Ordering {
    let parse = |text: &str| {
        let text = text.trim().trim_start_matches('v');
        let (core, pre) = text
            .split_once('-')
            .map_or((text, false), |(core, _)| (core, true));
        let numbers: Vec<u64> = core
            .split('.')
            .map(|part| {
                part.chars()
                    .take_while(char::is_ascii_digit)
                    .collect::<String>()
                    .parse()
                    .unwrap_or(0)
            })
            .collect();
        (numbers, pre)
    };
    let (left, left_pre) = parse(a);
    let (right, right_pre) = parse(b);
    for index in 0..left.len().max(right.len()) {
        let order = left
            .get(index)
            .unwrap_or(&0)
            .cmp(right.get(index).unwrap_or(&0));
        if order != Ordering::Equal {
            return order;
        }
    }
    // 數字一樣：正式版比預覽版新。
    right_pre.cmp(&left_pre)
}

/// 預覽版（`-alpha`、`-nightly`、`-preview` 這類）。
fn prerelease(version: &str) -> bool {
    version.contains('-')
}

/// 從現在這一版（不含）到最新（含）之間的幾版，新的在前；不知道現在的版本時只給最新那一版。
pub fn between(notes: &[Entry], current: Option<&str>, latest: &str) -> Vec<Entry> {
    notes
        .iter()
        .filter(|entry| {
            compare(&entry.version, latest) != Ordering::Greater
                && match current {
                    Some(current) => compare(&entry.version, current) == Ordering::Greater,
                    None => compare(&entry.version, latest) == Ordering::Equal,
                }
        })
        .cloned()
        .collect()
}

/// 「- 」「* 」開頭的一行（縮排的子項不算）去掉記號、連結與結尾的 PR 編號。
fn bullet(line: &str) -> Option<String> {
    let text = line
        .strip_prefix("- ")
        .or_else(|| line.strip_prefix("* "))?;
    let text = clean(text);
    (!text.is_empty()).then_some(text)
}

/// 一條說明的文字：`[文字](網址)` 只留文字、去掉粗體記號、GitHub 自動產生的「by @someone in 網址」
/// 與結尾的「(#123, #456)」。
fn clean(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(start) = rest.find('[') {
        let after = &rest[start + 1..];
        let link = after.find(']').and_then(|close| {
            let target = after[close + 1..].strip_prefix('(')?;
            let end = target.find(')')?;
            Some((close, close + 2 + end + 1))
        });
        match link {
            Some((close, skip)) => {
                out.push_str(&rest[..start]);
                out.push_str(&after[..close]);
                rest = &after[skip..];
            }
            None => {
                out.push_str(&rest[..=start]);
                rest = after;
            }
        }
    }
    out.push_str(rest);
    let mut text = out.replace("**", "");
    if let Some(index) = text.find(" by @") {
        if text[index..].contains(" in http") {
            text.truncate(index);
        }
    }
    let trimmed = text.trim_end().to_string();
    if let Some(inner) = trimmed
        .strip_suffix(')')
        .and_then(|head| head.rfind(" (").map(|open| (open, &head[open + 2..])))
    {
        let (open, refs) = inner;
        let numbers = refs.split(',').map(str::trim).all(|part| {
            part.strip_prefix('#').is_some_and(|digits| {
                !digits.is_empty() && digits.chars().all(|c| c.is_ascii_digit())
            })
        });
        if numbers {
            return trimmed[..open].trim().to_string();
        }
    }
    trimmed.trim().to_string()
}

/// 只跟別的產品或別的系統有關：「[VSCode] …」「[Cloud sessions] …」，或 `os` 以外的「Windows: …」。
fn elsewhere(item: &str, os: &str) -> bool {
    if item.starts_with('[') {
        return true;
    }
    match item.split_once(':').map(|(head, _)| head.trim()) {
        Some("Windows") => os != "windows",
        Some("macOS") => os != "macos",
        Some("Linux") => os != "linux",
        _ => false,
    }
}

/// 一版的條目：照順序，最多 `ITEMS` 條，其餘算進 hidden。
fn entry(version: String, date: Option<String>, items: Vec<String>, hidden: usize) -> Entry {
    let extra = items.len().saturating_sub(ITEMS);
    Entry {
        version,
        date,
        items: items.into_iter().take(ITEMS).collect(),
        hidden: hidden + extra,
    }
}

/// 讀 CHANGELOG.md：「## 2.1.310」一節一版，底下「- 」開頭的一行一條。只跟別的產品或別的系統
/// （`os` 是 `std::env::consts::OS`）有關的不列。版本以外的「## 」那一節不算。
pub fn parse_changelog(text: &str, os: &str) -> Vec<Entry> {
    let mut entries = Vec::new();
    let mut current: Option<(String, Vec<String>, usize)> = None;
    for line in text.lines() {
        if let Some(heading) = line.strip_prefix("## ") {
            if let Some((version, items, hidden)) = current.take() {
                entries.push(entry(version, None, items, hidden));
            }
            let version = heading
                .trim()
                .trim_start_matches(['v', '['])
                .split(|c: char| c.is_whitespace() || c == ']')
                .next()
                .unwrap_or("")
                .to_string();
            if version.starts_with(|c: char| c.is_ascii_digit()) {
                current = Some((version, Vec::new(), 0));
            }
            continue;
        }
        let Some((_, items, hidden)) = current.as_mut() else {
            continue;
        };
        if let Some(item) = bullet(line) {
            if elsewhere(&item, os) {
                *hidden += 1;
            } else {
                items.push(item);
            }
        }
    }
    if let Some((version, items, hidden)) = current {
        entries.push(entry(version, None, items, hidden));
    }
    entries
}

/// 讀 GitHub 的 releases（新的在前）：標籤去掉前綴是版本，預覽版與草稿不算；內文「- 」「* 」開頭的
/// 一行一條。先寫重點、最後附 PR 清單的（Codex 的「## Changelog」、自動產生的「New Contributors」），
/// 那幾節不列；只有 PR 清單的照列。
pub fn parse_github(releases: &Value, prefix: &str) -> Vec<Entry> {
    let Some(list) = releases.as_array() else {
        return Vec::new();
    };
    list.iter()
        .filter_map(|release| {
            if release["draft"].as_bool() == Some(true)
                || release["prerelease"].as_bool() == Some(true)
            {
                return None;
            }
            let version = release["tag_name"].as_str()?.strip_prefix(prefix)?;
            if !version.starts_with(|c: char| c.is_ascii_digit()) || prerelease(version) {
                return None;
            }
            Some(entry(
                version.to_string(),
                release["published_at"].as_str().map(String::from),
                release_items(release["body"].as_str().unwrap_or("")),
                0,
            ))
        })
        .collect()
}

fn release_items(body: &str) -> Vec<String> {
    let mut sections: Vec<(String, Vec<String>)> = vec![(String::new(), Vec::new())];
    for line in body.lines() {
        if line.starts_with('#') {
            sections.push((
                line.trim_start_matches('#').trim().to_lowercase(),
                Vec::new(),
            ));
        } else if let Some(item) = bullet(line) {
            if let Some((_, items)) = sections.last_mut() {
                items.push(item);
            }
        }
    }
    let listing = |title: &str| title.contains("changelog") || title.contains("contributors");
    let curated: Vec<String> = sections
        .iter()
        .filter(|(title, _)| !listing(title))
        .flat_map(|(_, items)| items.clone())
        .collect();
    if curated.is_empty() {
        sections
            .into_iter()
            .filter(|(title, _)| !title.contains("contributors"))
            .flat_map(|(_, items)| items)
            .collect()
    } else {
        curated
    }
}

/// 上網查的位置（測試換成本機的假伺服器）。
#[derive(Clone, Debug)]
pub struct Endpoints {
    /// npm registry（照 npm 的設定，例如 npmmirror）。
    pub npm: String,
    pub pypi: String,
    pub github: String,
}

impl Endpoints {
    /// 公開的位置；npm 照 `NPM_CONFIG_REGISTRY` 或 `~/.npmrc` 的 registry（有的環境會換成鏡像）。
    pub fn public(home: Option<&std::path::Path>) -> Self {
        let configured = ["NPM_CONFIG_REGISTRY", "npm_config_registry"]
            .iter()
            .find_map(|name| std::env::var(name).ok())
            .or_else(|| {
                let text = std::fs::read_to_string(home?.join(".npmrc")).ok()?;
                text.lines().find_map(|line| {
                    let (key, value) = line.split_once('=')?;
                    (key.trim() == "registry").then(|| value.trim().to_string())
                })
            })
            .filter(|url| url.starts_with("http"));
        Self {
            npm: configured
                .unwrap_or_else(|| "https://registry.npmjs.org".into())
                .trim_end_matches('/')
                .to_string(),
            pypi: "https://pypi.org".into(),
            github: "https://api.github.com".into(),
        }
    }
}

/// 查網路用的 client：有代理時照它走（例如那個 CLI 預設那一組配置的 HTTPS_PROXY），不然照服務的
/// 環境變數。
pub fn client(proxy: Option<&str>) -> Result<reqwest::Client> {
    let mut builder = crate::net_proxy::apply_env_proxy(
        reqwest::Client::builder()
            .connect_timeout(Duration::from_secs(8))
            .timeout(Duration::from_secs(20))
            .user_agent(concat!("Tap-Code/", env!("CARGO_PKG_VERSION"))),
    );
    if let Some(proxy) = proxy {
        if let Some(url) = crate::net_proxy::normalize_proxy_url(proxy) {
            builder = builder.proxy(
                reqwest::Proxy::all(&url)
                    .context("代理地址写得不对")?
                    .no_proxy(crate::net_proxy::env_no_proxy()),
            );
        } else if !crate::net_proxy::is_unsupported_proxy_scheme(proxy) {
            reqwest::Proxy::all(proxy).context("代理地址写得不对")?;
        }
    }
    builder.build().context("建立网络连接失败")
}

fn host(url: &str) -> &str {
    url.split("://")
        .nth(1)
        .unwrap_or(url)
        .split('/')
        .next()
        .unwrap_or(url)
}

async fn get(
    client: &reqwest::Client,
    url: &str,
    range: Option<usize>,
) -> Result<reqwest::Response> {
    let mut request = client
        .get(url)
        .header("Accept", "application/json, text/plain, */*");
    if let Some(bytes) = range {
        request = request.header("Range", format!("bytes=0-{}", bytes - 1));
    }
    let response = request
        .send()
        .await
        .map_err(|error| anyhow::anyhow!("连不上 {}：{}", host(url), short(&error)))?;
    let status = response.status();
    if status.as_u16() == 403 && host(url) == "api.github.com" {
        bail!("GitHub 暂时不让查（每小时只能查 60 次），过一会儿再试");
    }
    if !status.is_success() {
        bail!("{} 回了 {}", host(url), status.as_u16());
    }
    Ok(response)
}

/// reqwest 的錯誤只留最裡面那一層原因（「connection refused」「timed out」）。
fn short(error: &reqwest::Error) -> String {
    if error.is_timeout() {
        return "等太久没有回应".into();
    }
    let mut source: &dyn std::error::Error = error;
    while let Some(next) = source.source() {
        source = next;
    }
    source.to_string()
}

async fn get_json(client: &reqwest::Client, url: &str) -> Result<Value> {
    let bytes = get(client, url, None)
        .await?
        .bytes()
        .await
        .map_err(|error| anyhow::anyhow!("{} 没有回完：{}", host(url), short(&error)))?;
    serde_json::from_slice(&bytes).with_context(|| format!("{} 回的不是 JSON", host(url)))
}

/// 讀一份文字檔的開頭（最多 `limit` 位元組；伺服器不照 Range 回時讀到這麼多就停）。
async fn get_head(client: &reqwest::Client, url: &str, limit: usize) -> Result<String> {
    let mut response = get(client, url, Some(limit)).await?;
    let mut bytes = Vec::new();
    while let Some(chunk) = response.chunk().await? {
        bytes.extend_from_slice(&chunk);
        if bytes.len() >= limit {
            bytes.truncate(limit);
            break;
        }
    }
    Ok(String::from_utf8_lossy(&bytes).into_owned())
}

/// 查一個 CLI 的最新版本與更新說明。`channel` 是 npm 的 dist-tag（Claude Code 設成穩定版時是
/// `stable`，沒有這個標籤時看 `latest`）；`os` 決定哪些只跟別的系統有關的說明不列。
pub async fn fetch(
    client: &reqwest::Client,
    endpoints: &Endpoints,
    source: &Source,
    channel: &str,
    os: &str,
) -> Result<Found> {
    let latest = match source.registry {
        Registry::Npm(package) => {
            let tags = get_json(
                client,
                &format!("{}/-/package/{package}/dist-tags", endpoints.npm),
            )
            .await?;
            tags[channel]
                .as_str()
                .or_else(|| tags["latest"].as_str())
                .context("npm 上没有这个版本标签")?
                .to_string()
        }
        Registry::PyPi(package) => {
            let info = get_json(client, &format!("{}/pypi/{package}/json", endpoints.pypi)).await?;
            info["info"]["version"]
                .as_str()
                .context("PyPI 没有给版本")?
                .to_string()
        }
    };
    let notes = match source.notes {
        Notes::Changelog { raw, .. } => get_head(client, raw, CHANGELOG_BYTES)
            .await
            .map(|text| parse_changelog(&text, os)),
        Notes::Github { repo, prefix } => get_json(
            client,
            &format!("{}/repos/{repo}/releases?per_page=50", endpoints.github),
        )
        .await
        .map(|releases| parse_github(&releases, prefix)),
    };
    Ok(match notes {
        Ok(notes) => Found {
            latest,
            notes,
            notes_error: None,
        },
        Err(error) => Found {
            latest,
            notes: Vec::new(),
            notes_error: Some(error.to_string()),
        },
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn versions_compare_by_number_and_previews_come_first() {
        assert_eq!(compare("2.1.310", "2.1.99"), Ordering::Greater);
        assert_eq!(compare("v0.164.0", "0.164.0"), Ordering::Equal);
        assert_eq!(compare("0.165.0-alpha.1", "0.165.0"), Ordering::Less);
        assert_eq!(compare("0.165.0-alpha.1", "0.164.0"), Ordering::Greater);
        assert_eq!(compare("1.2", "1.2.0"), Ordering::Equal);
    }

    #[test]
    fn the_changelog_lists_what_concerns_this_machine() {
        let text = "# Changelog\n\n## 2.1.310\n\n- Added the Monitor tool ([docs](https://x))\n\
                    - [VSCode] Fixed the panel\n- Windows: Fixed hooks\n- Linux: Improved `/sandbox`\n\
                    \n## Unreleased\n\n- not a version\n\n## 2.1.309\n\n- Fixed **sandboxed** Bash\n  - nested detail\n";
        let entries = parse_changelog(text, "linux");
        assert_eq!(entries.len(), 2);
        assert_eq!(entries[0].version, "2.1.310");
        assert_eq!(
            entries[0].items,
            [
                "Added the Monitor tool (docs)",
                "Linux: Improved `/sandbox`"
            ]
        );
        assert_eq!(entries[0].hidden, 2);
        // 版本以外的一節不混進前一版；縮排的子項不算。
        assert_eq!(entries[1].items, ["Fixed sandboxed Bash"]);
        assert_eq!(parse_changelog(text, "windows")[0].hidden, 2);
    }

    #[test]
    fn github_releases_skip_previews_and_the_pull_request_list() {
        let releases = json!([
            {"tag_name": "rust-v0.165.0-alpha.1", "prerelease": true, "draft": false, "body": "- x"},
            {"tag_name": "rust-v0.164.0", "prerelease": false, "draft": false,
             "published_at": "2026-10-23T04:48:10Z",
             "body": "## New Features\n\n- Save prompts in `/presets` slots. (#54380, #54381)\n\n## Bug Fixes\n\n- Fixed compaction (#53932)\n\n## Changelog\n\n- #53725 Render links @someone\n"},
            {"tag_name": "v0.66.0", "prerelease": false, "draft": false,
             "body": "## What's Changed\n* feat(core): faster startup by @dev in https://github.com/o/r/pull/1\n## New Contributors\n* @new made their first contribution"},
            {"tag_name": "sdk-typescript-v0.1.22", "prerelease": false, "draft": false, "body": "- sdk"},
        ]);
        let codex = parse_github(&releases, "rust-v");
        assert_eq!(codex.len(), 1);
        // 發布時間照原樣（UTC），頁面換成裝置所在時區的日期。
        assert_eq!(codex[0].date.as_deref(), Some("2026-10-23T04:48:10Z"));
        assert_eq!(
            codex[0].items,
            ["Save prompts in `/presets` slots.", "Fixed compaction"]
        );
        let other = parse_github(&releases, "v");
        assert_eq!(other.len(), 1);
        assert_eq!(other[0].items, ["feat(core): faster startup"]);
    }

    #[test]
    fn only_the_versions_after_the_installed_one_are_listed() {
        let notes: Vec<Entry> = ["2.1.311", "2.1.310", "2.1.309", "2.1.308"]
            .iter()
            .map(|version| entry(version.to_string(), None, vec![], 0))
            .collect();
        let versions = |list: Vec<Entry>| list.into_iter().map(|e| e.version).collect::<Vec<_>>();
        // 新的 2.1.311 還不是這個頻道的最新，不列。
        assert_eq!(
            versions(between(&notes, Some("2.1.308"), "2.1.310")),
            ["2.1.310", "2.1.309"]
        );
        assert_eq!(
            versions(between(&notes, Some("2.1.310"), "2.1.310")),
            Vec::<String>::new()
        );
        assert_eq!(versions(between(&notes, None, "2.1.310")), ["2.1.310"]);
    }

    #[test]
    fn long_release_notes_are_cut_and_counted() {
        let body: String = (0..40).map(|n| format!("- item {n}\n")).collect();
        let releases =
            json!([{"tag_name": "v1.0.0", "prerelease": false, "draft": false, "body": body}]);
        let entries = parse_github(&releases, "v");
        assert_eq!(entries[0].items.len(), ITEMS);
        assert_eq!(entries[0].hidden, 40 - ITEMS);
    }

    #[tokio::test]
    async fn fetch_reads_the_channel_and_the_notes_from_the_servers() {
        use axum::{routing::get, Router};
        let app = Router::new()
            .route(
                "/-/package/@anthropic-ai/claude-code/dist-tags",
                get(|| async { axum::Json(json!({"latest": "2.1.310", "stable": "2.1.308"})) }),
            )
            .route(
                "/CHANGELOG.md",
                get(|| async {
                    "# Changelog\n\n## 2.1.310\n\n- Added A\n\n## 2.1.309\n\n- Fixed B\n"
                }),
            )
            .route(
                "/missing.md",
                get(|| async { (axum::http::StatusCode::NOT_FOUND, "") }),
            );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let endpoints = Endpoints {
            npm: base.clone(),
            pypi: base.clone(),
            github: base.clone(),
        };
        let raw: &'static str = Box::leak(format!("{base}/CHANGELOG.md").into_boxed_str());
        let source = Source {
            registry: Registry::Npm("@anthropic-ai/claude-code"),
            notes: Notes::Changelog {
                raw,
                page: "https://example.com",
            },
        };
        let client = client(None).unwrap();
        let found = fetch(&client, &endpoints, &source, "latest", "linux")
            .await
            .unwrap();
        assert_eq!(found.latest, "2.1.310");
        assert_eq!(found.notes.len(), 2);
        let stable = fetch(&client, &endpoints, &source, "stable", "linux")
            .await
            .unwrap();
        assert_eq!(stable.latest, "2.1.308");
        // 說明讀不到時版本照樣有，寫出原因。
        let raw: &'static str = Box::leak(format!("{base}/missing.md").into_boxed_str());
        let source = Source {
            notes: Notes::Changelog {
                raw,
                page: "https://example.com",
            },
            ..source
        };
        let found = fetch(&client, &endpoints, &source, "latest", "linux")
            .await
            .unwrap();
        assert_eq!(found.latest, "2.1.310");
        assert!(found.notes_error.unwrap().contains("404"));
        // 連不上時照實說。
        let gone = Endpoints {
            npm: "http://127.0.0.1:9".into(),
            ..endpoints
        };
        let error = fetch(&client, &gone, &source, "latest", "linux")
            .await
            .unwrap_err();
        assert!(
            error.to_string().starts_with("连不上 127.0.0.1:9"),
            "{error}"
        );
    }
}
