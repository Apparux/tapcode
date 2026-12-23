//! 設定 → Agent 的「安装」與「检测本机的 Agent」。
//!
//! - 安裝：Claude Code、Codex 找不到時照它們外掛寫的方式安裝（官方的安裝程式或 npm，見 `Cli::installs`），先
//!   檢查必備的元件：安裝程式要 curl（或 wget）與 bash，npm 要 Node.js（照 npm 上那個套件要求的版本）與 npm。
//!   Node.js 沒有或太舊時由使用者決定要不要讓 Tap-Code 下載官方的 LTS，放在資料目錄的 tools/node（不需要管理員
//!   權限，不動系統原本的 Node）；之後 npm 裝的 CLI 也裝在它底下（`Native::search_list` 把它排在最前面）。
//! - 偵測：每個認得的 CLI 在這台機器上找得到幾份、各是什麼版本。
//!
//! 這裡只有檢查、命令與下載；接到哪個 CLI、背景的工作在 sessions/checks.rs。
use super::checks;
use anyhow::{bail, Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    ffi::OsString,
    fs,
    future::Future,
    path::{Path, PathBuf},
    sync::{Mutex, OnceLock},
    time::{Duration, Instant},
};

/// 問版本（`--version`）最多等多久。
const VERSION_WAIT: Duration = Duration::from_secs(10);
/// 官方 Node.js 的下載站（測試時用 TAP_CODE_NODE_DIST 換成假的）。
const NODE_DIST: &str = "https://nodejs.org/dist";
/// npm 的套件資料（測試時用 TAP_CODE_NPM_REGISTRY 換成假的）。
const NPM_REGISTRY: &str = "https://registry.npmjs.org";
/// 上網查到的（npm 上套件要求的 Node.js、最新的 LTS）記多久：查到的一小時，查不到的五分鐘。
const KEEP_FOUND: Duration = Duration::from_secs(3600);
const KEEP_MISSING: Duration = Duration::from_secs(300);

/// 一種安裝方式（各 CLI 的外掛寫的，見 `Cli::installs`）。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Install {
    /// 官方的安裝程式：下載這個網址的 shell 腳本交給 bash（Claude Code 的 https://claude.ai/install.sh）。
    Script { url: &'static str },
    /// Windows 的官方 PowerShell 安裝程式，沿用頁面的 script 安裝方式。
    PowerShell { url: &'static str },
    /// npm 的全域套件；`node` 是 npm 上讀不到套件要求的版本（`engines.node`）時用的最低 Node.js 主版本。
    Npm { package: &'static str, node: u32 },
}

impl Install {
    pub fn method(&self) -> Method {
        match self {
            Install::Script { .. } | Install::PowerShell { .. } => Method::Script,
            Install::Npm { .. } => Method::Npm,
        }
    }
}

/// 安裝方式的名稱（頁面選的、傳回來的）。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Method {
    Script,
    Npm,
}

/// 一個必備的元件：找不找得到、版本夠不夠新。
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Requirement {
    /// curl、bash、node、npm
    pub name: &'static str,
    pub ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    /// 最低的主版本（node）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub need: Option<u32>,
}

/// 一種安裝方式在這台機器上能不能用、會跑什麼命令。
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Plan {
    pub method: Method,
    /// 給人看的命令。
    pub command: String,
    pub requirements: Vec<Requirement>,
    pub ready: bool,
}

/// 這台機器上的 Node.js：用哪一個 node、什麼版本、是不是 Tap-Code 自己下載的。
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct NodeInfo {
    pub path: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    pub managed: bool,
}

/// 版本號的主版本（「v22.3.0」「22.3.0」是 22）。
pub fn major(version: &str) -> Option<u32> {
    version
        .trim()
        .trim_start_matches('v')
        .split('.')
        .next()?
        .parse()
        .ok()
}

/// npm 套件要求的 Node.js（`engines.node`，例如「>=22.0.0」「>=16」「^18 || >=20」）最低的主版本：寫了幾個
/// 範圍時取最小的那一個；讀不出來是 None。
pub fn engines_major(range: &str) -> Option<u32> {
    range
        .split("||")
        .filter_map(|part| {
            let digits: String = part
                .trim()
                .trim_start_matches(['>', '=', '^', '~', ' ', 'v'])
                .chars()
                .take_while(char::is_ascii_digit)
                .collect();
            digits.parse().ok()
        })
        .min()
}

/// 一個程序的版本（`--version` 印出來的第一個版本號）；問不到是 None。
pub fn version(program: &Path, search: &[PathBuf], cwd: &Path) -> Option<String> {
    let path = super::child_path(program, search);
    let run = checks::run(
        program,
        &["--version".to_string()],
        &[],
        path.as_ref(),
        cwd,
        VERSION_WAIT,
    )
    .ok()?;
    if !run.ok() {
        return None;
    }
    checks::version_of(&run.stdout).or_else(|| checks::version_of(&run.stderr))
}

/// 用哪一個 node：Tap-Code 自己下載的優先（它在搜尋清單的最前面），其他照搜尋清單。
pub fn node(search: &[PathBuf], managed: Option<&Path>, cwd: &Path) -> Option<NodeInfo> {
    let path = super::find("node", search)?;
    Some(NodeInfo {
        version: version(&path, search, cwd),
        managed: managed.is_some_and(|dir| {
            if cfg!(windows) {
                crate::winpath::starts_with(&path.to_string_lossy(), &dir.to_string_lossy())
            } else {
                path.starts_with(dir)
            }
        }),
        path: path.to_string_lossy().into_owned(),
    })
}

/// 一個元件：找到第一個同名的程序。
fn tool(name: &'static str, search: &[PathBuf]) -> Requirement {
    let path = super::find(name, search);
    Requirement {
        name,
        ok: path.is_some(),
        path: path.map(|path| path.to_string_lossy().into_owned()),
        version: None,
        need: None,
    }
}

/// 這種安裝方式要的元件：安裝程式要 curl（沒有時 wget 也行）與 bash；npm 要 Node.js（主版本至少 `need`）與 npm。
pub fn requirements(
    install: &Install,
    search: &[PathBuf],
    node: Option<&NodeInfo>,
    need: u32,
) -> Vec<Requirement> {
    match install {
        Install::Script { .. } => {
            let curl = tool("curl", search);
            let fetch = if curl.ok {
                curl
            } else {
                let wget = tool("wget", search);
                if wget.ok {
                    wget
                } else {
                    curl
                }
            };
            vec![fetch, tool("bash", search)]
        }
        Install::PowerShell { .. } => vec![tool("powershell.exe", search)],
        Install::Npm { .. } => {
            let node = Requirement {
                name: "node",
                ok: node
                    .and_then(|node| node.version.as_deref())
                    .and_then(major)
                    .is_some_and(|major| major >= need),
                path: node.map(|node| node.path.clone()),
                version: node.and_then(|node| node.version.clone()),
                need: Some(need),
            };
            vec![node, tool("npm", search)]
        }
    }
}

/// 給人看的命令（安裝程式的那一行、npm install）。
pub fn command_text(install: &Install, prefix: Option<&Path>) -> String {
    match install {
        Install::Script { url } => format!("curl -fsSL {url} | bash"),
        Install::PowerShell { url } => {
            format!("powershell -ExecutionPolicy Bypass -Command \"irm {url} | iex\"")
        }
        Install::Npm { package, .. } => match prefix {
            Some(prefix) => format!("npm install -g --prefix {} {package}", prefix.display()),
            None => format!("npm install -g {package}"),
        },
    }
}

/// 安裝程式真正跑的那一行（交給 bash -c）：下載用 curl，沒有時用 wget。
pub fn script_line(url: &str, curl: bool) -> String {
    let fetch = if curl {
        format!("curl -fsSL '{url}'")
    } else {
        format!("wget -qO- '{url}'")
    };
    format!("set -o pipefail; {fetch} | bash")
}

/// URL 來自內建外掛。以獨立參數交給 Windows PowerShell，保留下載失敗的退出碼。
pub fn powershell_args(url: &str) -> Vec<String> {
    [
        "-NoProfile",
        "-NonInteractive",
        "-ExecutionPolicy",
        "Bypass",
        "-Command",
    ]
    .into_iter()
    .map(str::to_owned)
    .chain([format!("$ErrorActionPreference = 'Stop'; irm {url} | iex")])
    .collect()
}

/// npm install 的參數：裝最新版；全域目錄寫不進去（系統的 Node，要管理員權限）時改裝到 `prefix`（使用者的
/// ~/.local，CLI 在 ~/.local/bin）。
pub fn npm_args(package: &str, prefix: Option<&Path>) -> Vec<String> {
    let mut args = vec!["install".to_string(), "-g".to_string()];
    if let Some(prefix) = prefix {
        args.push("--prefix".into());
        args.push(prefix.to_string_lossy().into_owned());
    }
    args.push(format!("{package}@latest"));
    args
}

/// npm 的全域目錄（`npm prefix -g`）。
pub fn npm_prefix(npm: &Path, search: &[PathBuf], cwd: &Path) -> Option<PathBuf> {
    let path = super::child_path(npm, search);
    let run = checks::run(
        npm,
        &["prefix".to_string(), "-g".to_string()],
        &[],
        path.as_ref(),
        cwd,
        VERSION_WAIT,
    )
    .ok()?;
    let line = run
        .stdout
        .lines()
        .map(str::trim)
        .find(|line| !line.is_empty())?;
    run.ok().then(|| PathBuf::from(line))
}

/// npm 裝全域套件會寫的地方寫不寫得進去（Unix 是 `<prefix>/lib/node_modules`，還沒有時看 `<prefix>/lib`、`<prefix>`）。
pub fn npm_writable(prefix: &Path) -> bool {
    npm_writable_for(prefix, cfg!(windows))
}

fn npm_writable_for(prefix: &Path, windows: bool) -> bool {
    if windows {
        let modules = prefix.join("node_modules");
        return writable(if modules.is_dir() { &modules } else { prefix });
    }
    let lib = prefix.join("lib");
    [lib.join("node_modules"), lib, prefix.to_path_buf()]
        .into_iter()
        .find(|dir| dir.is_dir())
        .is_some_and(|dir| writable(&dir))
}

/// 這個資料夾能不能寫：建一個暫時的檔案再刪掉。
pub fn writable(dir: &Path) -> bool {
    let probe = dir.join(format!(".tap-code-write-{}", std::process::id()));
    let ok = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&probe)
        .is_ok();
    let _ = fs::remove_file(&probe);
    ok
}

// ───── Node.js ─────

/// 這台機器在官方下載站的平台名稱，沒有官方版本的是 None。
pub fn platform() -> Option<&'static str> {
    platform_for(std::env::consts::OS, std::env::consts::ARCH)
}

fn platform_for(os: &str, arch: &str) -> Option<&'static str> {
    match (os, arch) {
        ("windows", "x86_64") => Some("win-x64"),
        ("linux", "x86_64") => Some("linux-x64"),
        ("linux", "aarch64") => Some("linux-arm64"),
        ("macos", "aarch64") => Some("darwin-arm64"),
        ("macos", "x86_64") => Some("darwin-x64"),
        _ => None,
    }
}

/// index.json 的 files 裡代表這個平台壓縮包的名稱（macOS 是 osx-arm64-tar 這種寫法）。
fn index_file(platform: &str) -> String {
    if platform == "win-x64" {
        return "win-x64-zip".into();
    }
    match platform.strip_prefix("darwin-") {
        Some(arch) => format!("osx-{arch}-tar"),
        None => platform.to_string(),
    }
}

/// 官方下載站最新的 LTS（index.json 新的在前；要有這個平台的壓縮包）。
pub fn pick_lts(index: &Value, platform: &str) -> Option<String> {
    let file = index_file(platform);
    index.as_array()?.iter().find_map(|release| {
        let lts = release.get("lts").is_some_and(|lts| lts.is_string());
        let has = release
            .get("files")
            .and_then(Value::as_array)
            .is_some_and(|files| files.iter().any(|item| item.as_str() == Some(&file)));
        (lts && has)
            .then(|| release.get("version")?.as_str().map(str::to_string))
            .flatten()
    })
}

/// SHASUMS256.txt 裡一個檔案的 SHA-256。
pub fn checksum_of(shasums: &str, file: &str) -> Option<String> {
    shasums.lines().find_map(|line| {
        let mut parts = line.split_whitespace();
        let sum = parts.next()?;
        (parts.next()? == file && sum.len() == 64).then(|| sum.to_ascii_lowercase())
    })
}

/// 下載站的位址（測試時換成假的）。
pub fn node_dist() -> String {
    env_or("TAP_CODE_NODE_DIST", NODE_DIST)
}

fn env_or(name: &str, default: &str) -> String {
    std::env::var(name)
        .ok()
        .filter(|value| !value.is_empty())
        .unwrap_or_else(|| default.to_string())
}

/// 查一次、記一陣子（見 KEEP_FOUND、KEEP_MISSING）。
async fn remembered(key: &str, fetch: impl Future<Output = Option<String>>) -> Option<String> {
    static LOOKUPS: OnceLock<Mutex<HashMap<String, (Option<String>, Instant)>>> = OnceLock::new();
    let lookups = LOOKUPS.get_or_init(Default::default);
    if let Some((value, at)) = lookups.lock().unwrap().get(key) {
        let keep = if value.is_some() {
            KEEP_FOUND
        } else {
            KEEP_MISSING
        };
        if at.elapsed() < keep {
            return value.clone();
        }
    }
    let value = fetch.await;
    lookups
        .lock()
        .unwrap()
        .insert(key.to_string(), (value.clone(), Instant::now()));
    value
}

/// npm 上這個套件最新版要求的 Node.js 主版本（`engines.node`）；查不到是 None（照外掛寫的）。
pub async fn engines_need(client: &reqwest::Client, package: &str) -> Option<u32> {
    let range = remembered(&format!("npm:{package}"), async {
        let url = format!(
            "{}/{package}/latest",
            env_or("TAP_CODE_NPM_REGISTRY", NPM_REGISTRY)
        );
        let text = client
            .get(url)
            .send()
            .await
            .ok()?
            .error_for_status()
            .ok()?
            .text()
            .await
            .ok()?;
        let body: Value = serde_json::from_str(&text).ok()?;
        body.pointer("/engines/node")?.as_str().map(str::to_string)
    })
    .await?;
    engines_major(&range)
}

/// 可以下載的 Node.js（最新的 LTS）；查不到是 None。
pub async fn node_offer(client: &reqwest::Client) -> Option<String> {
    remembered("node:lts", async {
        latest_lts(client, &node_dist()).await.ok()
    })
    .await
}

/// 下載站（`dist`，見 `node_dist`）最新的 LTS 是哪一版（「安装 Node.js」寫的版本）。
pub async fn latest_lts(client: &reqwest::Client, dist: &str) -> Result<String> {
    let platform = platform().context("这台机器的系统没有官方的 Node.js")?;
    let text = client
        .get(format!("{dist}/index.json"))
        .send()
        .await?
        .error_for_status()?
        .text()
        .await?;
    let index: Value = serde_json::from_str(&text).context("官方下载站的版本列表格式有误")?;
    pick_lts(&index, platform).context("官方下载站没有这台机器能用的 LTS")
}

fn node_archive(version: &str, platform: &str) -> String {
    // https://nodejs.org/dist/index.json
    let extension = if platform == "win-x64" {
        "zip"
    } else {
        "tar.gz"
    };
    format!("node-{version}-{platform}.{extension}")
}

/// 從下載站（`dist`）下載 Node.js 最新的 LTS、核對 SHA-256，解開到 `tools`/node-<版本>，再把 `tools`/node 指過去
/// （之前下載的舊版刪掉）。`progress` 收到每一步的說明。傳回裝好的版本。
pub async fn install_node(
    client: &reqwest::Client,
    dist: &str,
    tools: &Path,
    progress: impl Fn(&str),
) -> Result<String> {
    let platform = platform().context("这台机器的系统没有官方的 Node.js")?;
    progress("正在查找最新的 LTS…");
    let version = latest_lts(client, dist).await?;
    let file = node_archive(&version, platform);
    let shasums = client
        .get(format!("{dist}/{version}/SHASUMS256.txt"))
        .send()
        .await?
        .error_for_status()?
        .text()
        .await?;
    let expected = checksum_of(&shasums, &file).context("校验文件里没有这个压缩包")?;
    progress(&format!("正在下载 Node.js {version}…"));
    fs::create_dir_all(tools)?;
    // 邊下載邊寫進檔案、一起算 SHA-256（壓縮包約 50 MB，不整個放在記憶體裡）。
    let archive = tools.join(format!(".{file}.{}", std::process::id()));
    let result = async {
        let mut response = client
            .get(format!("{dist}/{version}/{file}"))
            .send()
            .await?
            .error_for_status()?;
        let mut out = fs::File::create(&archive)?;
        let mut hasher = Sha256::new();
        while let Some(chunk) = response.chunk().await? {
            hasher.update(&chunk);
            std::io::Write::write_all(&mut out, &chunk)?;
        }
        if format!("{:x}", hasher.finalize()) != expected {
            bail!("下载的压缩包与官方的校验码不符");
        }
        progress("正在解开…");
        unpack_node(&archive, tools, &version, platform)
    }
    .await;
    let _ = fs::remove_file(&archive);
    result?;
    Ok(version)
}

/// 解開官方的壓縮包（裡面是 node-<版本>-<平台>/），放到 `tools`/node-<版本>，`tools`/node 換成指向它的連結，
/// 之前下載的別的版本刪掉。
pub fn unpack_node(archive: &Path, tools: &Path, version: &str, platform: &str) -> Result<PathBuf> {
    let windows = platform == "win-x64";
    let stage = if windows {
        tools.join(format!(".unpack-{}", uuid::Uuid::new_v4()))
    } else {
        tools.join(format!(".unpack-{}", std::process::id()))
    };
    let _ = fs::remove_dir_all(&stage);
    fs::create_dir_all(&stage)?;
    // Windows 內建 bsdtar 可讀 ZIP。https://learn.microsoft.com/en-us/windows/tar/
    let status = std::process::Command::new(if windows { "tar.exe" } else { "tar" })
        .arg(if windows { "-xf" } else { "-xzf" })
        .arg(archive)
        .arg("-C")
        .arg(&stage)
        .status()
        .context("无法执行 tar")?;
    if !status.success() {
        let _ = fs::remove_dir_all(&stage);
        bail!("解开压缩包失败");
    }
    let unpacked = stage.join(format!("node-{version}-{platform}"));
    let node = if windows { "node.exe" } else { "bin/node" };
    if !unpacked.join(node).is_file() {
        let _ = fs::remove_dir_all(&stage);
        bail!("压缩包里没有 {node}");
    }
    if windows {
        // 一般使用者未必能建立符號連結。Windows 使用固定目錄，換入失敗時還原舊版。
        let target = tools.join("node");
        let result = replace_windows_node(&unpacked, &target, &stage.join("previous"));
        if result.is_ok() {
            let _ = fs::remove_dir_all(&stage);
        }
        return result.map(|()| target);
    }
    let target = tools.join(format!("node-{version}"));
    let _ = fs::remove_dir_all(&target);
    fs::rename(&unpacked, &target)?;
    let _ = fs::remove_dir_all(&stage);
    // 先建好新的連結再換上去：換的那一下 tools/node 一直指得到東西。
    let next = tools.join(".node.next");
    let _ = fs::remove_file(&next);
    #[cfg(unix)]
    std::os::unix::fs::symlink(format!("node-{version}"), &next)?;
    fs::rename(&next, tools.join("node"))?;
    for entry in fs::read_dir(tools)?.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        if name.starts_with("node-v") && name != format!("node-{version}") {
            let _ = fs::remove_dir_all(entry.path());
        }
    }
    Ok(target)
}

// ───── 偵測 ─────

/// 一個 CLI 在這台機器上的一份：在哪裡、什麼版本。
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Found {
    pub path: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
}

/// 一個命令在搜尋清單裡的每一份（同一個實體檔案只算一次）與各自的版本（一起問）。
pub fn found(command: &str, search: &[PathBuf], cwd: &Path) -> Vec<Found> {
    let paths = super::candidates(command, search);
    std::thread::scope(|scope| {
        let asks: Vec<_> = paths
            .iter()
            .map(|path| scope.spawn(move || version(Path::new(path), search, cwd)))
            .collect();
        paths
            .iter()
            .zip(asks)
            .map(|(path, ask)| Found {
                path: path.clone(),
                version: ask.join().ok().flatten(),
            })
            .collect()
    })
}

fn replace_windows_node(unpacked: &Path, target: &Path, previous: &Path) -> Result<()> {
    let had_previous = target.try_exists()?;
    if had_previous {
        fs::rename(target, previous)?;
    }
    if let Err(err) = fs::rename(unpacked, target) {
        if had_previous {
            fs::rename(previous, target).context("无法恢复原有的 Node.js 目录")?;
        }
        return Err(err).context("无法启用下载的 Node.js");
    }
    Ok(())
}

/// 子程序的 PATH（`npm`、`bash` 跑的時候）：程序所在的目錄優先，接著是搜尋清單。
pub fn path_for(program: &Path, search: &[PathBuf]) -> Option<OsString> {
    super::child_path(program, search)
}

#[cfg(test)]
mod windows_tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn windows_offers_powershell_for_claude_and_agy_and_only_npm_for_codex() {
        for (agent, url) in [
            ("claude", "https://claude.ai/install.ps1"),
            ("agy", "https://antigravity.google/cli/install.ps1"),
        ] {
            let cli = crate::harness::cli::of(agent).unwrap();
            let win = &cli.installs_for(true)[0];
            assert_eq!(*win, Install::PowerShell { url });
            assert_eq!(win.method(), Method::Script);
            assert!(command_text(win, None).contains(&format!("irm {url} | iex")));
            assert_eq!(
                powershell_args(url).last().unwrap(),
                &format!("$ErrorActionPreference = 'Stop'; irm {url} | iex")
            );
            assert!(!cli
                .installs_for(false)
                .iter()
                .any(|i| matches!(i, Install::PowerShell { .. })));
        }
        let codex = crate::harness::cli::of("codex").unwrap();
        assert_eq!(
            codex.installs_for(true),
            &[Install::Npm {
                package: "@openai/codex",
                node: 16,
            }]
        );
        assert_eq!(codex.installs_for(true), codex.installs_for(false));
    }

    #[test]
    fn windows_node_uses_official_zip_and_can_restore_old_directory() {
        let platform = platform_for("windows", "x86_64").unwrap();
        let index = json!([{"version":"v26.0.0","lts":"Test","files":["win-x64-msi"]},{"version":"v24.0.0","lts":"Test","files":["win-x64-zip"]}]);
        let version = pick_lts(&index, platform).unwrap();
        assert_eq!(node_archive(&version, platform), "node-v24.0.0-win-x64.zip");
        assert_eq!(
            node_archive(&version, "linux-x64"),
            "node-v24.0.0-linux-x64.tar.gz"
        );
        let dir = tempfile::tempdir().unwrap();
        let active = dir.path().join("node");
        let old = dir.path().join("old");
        let new = dir.path().join("new");
        fs::create_dir(&active).unwrap();
        fs::write(active.join("node.exe"), "old").unwrap();
        assert!(replace_windows_node(&new, &active, &old).is_err());
        assert_eq!(fs::read_to_string(active.join("node.exe")).unwrap(), "old");
        fs::create_dir(&new).unwrap();
        fs::write(new.join("node.exe"), "new").unwrap();
        replace_windows_node(&new, &active, &old).unwrap();
        assert_eq!(fs::read_to_string(active.join("node.exe")).unwrap(), "new");
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use serde_json::json;
    use std::os::unix::fs::PermissionsExt;

    fn program(dir: &Path, name: &str, script: &str) -> PathBuf {
        fs::create_dir_all(dir).unwrap();
        let path = dir.join(name);
        fs::write(&path, format!("#!/bin/sh\n{script}\n")).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
        // 剛寫好的檔案：別的測試執行緒同時開子程序時，子程序在 exec 之前還拿著這個檔案的寫入代號，這時
        // 執行它會得到 ETXTBSY（Text file busy），`version` 當成問不到版本（偶發的「找到兩份卻沒有
        // 版本」）。先執行到不再是 ETXTBSY 為止（最多 30 秒），之後不會再有人拿著寫入代號。
        let start = Instant::now();
        while let Err(error) = std::process::Command::new(&path)
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
        {
            if error.kind() != std::io::ErrorKind::ExecutableFileBusy
                || start.elapsed() > Duration::from_secs(30)
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        path
    }

    #[test]
    fn reads_versions_and_the_node_the_package_needs() {
        assert_eq!(major("v22.3.0"), Some(22));
        assert_eq!(major("16"), Some(16));
        assert_eq!(major("abc"), None);
        assert_eq!(engines_major(">=22.0.0"), Some(22));
        assert_eq!(engines_major(">=16"), Some(16));
        assert_eq!(engines_major("^18 || >=20"), Some(18));
        assert_eq!(engines_major("*"), None);
    }

    #[test]
    fn checks_what_each_way_of_installing_needs() {
        let root = tempfile::tempdir().unwrap();
        let bin = root.path().join("bin");
        program(&bin, "bash", "exit 0");
        let search = vec![bin.clone()];
        let script = Install::Script {
            url: "https://example.com/install.sh",
        };
        // 沒有 curl、wget：安裝程式不能用，缺的寫 curl。
        let needs = requirements(&script, &search, None, 0);
        assert_eq!(needs[0].name, "curl");
        assert!(!needs[0].ok);
        assert!(needs[1].ok);
        // 只有 wget 也行。
        program(&bin, "wget", "exit 0");
        let needs = requirements(&script, &search, None, 0);
        assert!(needs[0].ok && needs[0].name == "wget");

        let npm = Install::Npm {
            package: "@openai/codex",
            node: 16,
        };
        let old = NodeInfo {
            path: "/x/node".into(),
            version: Some("20.11.0".into()),
            managed: false,
        };
        let needs = requirements(&npm, &search, Some(&old), 22);
        // Node.js 太舊、沒有 npm：兩項都不行，寫出要幾版。
        assert!(
            !needs[0].ok
                && needs[0].need == Some(22)
                && needs[0].version.as_deref() == Some("20.11.0")
        );
        assert!(!needs[1].ok);
        program(&bin, "npm", "exit 0");
        let needs = requirements(&npm, &search, Some(&old), 20);
        assert!(needs.iter().all(|need| need.ok));
        // 沒有 Node.js。
        assert!(!requirements(&npm, &search, None, 16)[0].ok);
    }

    #[test]
    fn finds_node_and_asks_its_version() {
        let root = tempfile::tempdir().unwrap();
        let managed = root.path().join("tools/node");
        let bin = managed.join("bin");
        program(&bin, "node", "echo v24.22.2");
        let search = vec![bin.clone()];
        let info = node(&search, Some(&managed), root.path()).unwrap();
        assert_eq!(info.version.as_deref(), Some("24.22.2"));
        assert!(info.managed);
        let other = node(&search, Some(&root.path().join("elsewhere")), root.path()).unwrap();
        assert!(!other.managed);
    }

    #[test]
    fn npm_installs_into_the_users_folder_when_the_global_one_is_not_writable() {
        assert_eq!(
            npm_args("@openai/codex", None),
            ["install", "-g", "@openai/codex@latest"]
        );
        assert_eq!(
            npm_args("@openai/codex", Some(Path::new("/home/u/.local"))),
            [
                "install",
                "-g",
                "--prefix",
                "/home/u/.local",
                "@openai/codex@latest"
            ]
        );
        let root = tempfile::tempdir().unwrap();
        fs::create_dir_all(root.path().join("lib/node_modules")).unwrap();
        assert!(npm_writable(root.path()));
        let locked = root.path().join("lib/node_modules");
        fs::set_permissions(&locked, fs::Permissions::from_mode(0o555)).unwrap();
        // root 寫得進唯讀的資料夾：這時只看得出寫得進去。
        let expected = !nix_root();
        assert_eq!(!npm_writable(root.path()), expected);
        fs::set_permissions(&locked, fs::Permissions::from_mode(0o755)).unwrap();
        assert_eq!(
            command_text(
                &Install::Npm {
                    package: "@openai/codex",
                    node: 16
                },
                None
            ),
            "npm install -g @openai/codex"
        );
        assert_eq!(
            script_line("https://claude.ai/install.sh", false),
            "set -o pipefail; wget -qO- 'https://claude.ai/install.sh' | bash"
        );
    }

    fn nix_root() -> bool {
        std::process::Command::new("id")
            .arg("-u")
            .output()
            .is_ok_and(|output| String::from_utf8_lossy(&output.stdout).trim() == "0")
    }

    #[test]
    fn picks_the_newest_lts_that_has_this_platform() {
        let index = json!([
            { "version": "v27.0.0", "lts": false, "files": ["linux-x64", "osx-arm64-tar"] },
            { "version": "v26.13.0", "lts": "Lithium", "files": ["linux-arm64", "osx-arm64-tar"] },
            { "version": "v24.22.2", "lts": "Krypton", "files": ["linux-x64", "linux-arm64", "osx-arm64-tar"] }
        ]);
        assert_eq!(
            pick_lts(&index, "darwin-arm64").as_deref(),
            Some("v26.13.0")
        );
        assert_eq!(pick_lts(&index, "linux-x64").as_deref(), Some("v24.22.2"));
        assert_eq!(pick_lts(&index, "linux-s390x"), None);
        let sums = "aaa  other.tar.gz\n".to_string()
            + &"b".repeat(64)
            + "  node-v24.22.2-linux-x64.tar.gz\n";
        assert_eq!(
            checksum_of(&sums, "node-v24.22.2-linux-x64.tar.gz"),
            Some("b".repeat(64))
        );
        assert_eq!(checksum_of(&sums, "other.tar.gz"), None);
    }

    #[test]
    fn unpacks_node_and_points_the_link_at_it() {
        let root = tempfile::tempdir().unwrap();
        let tools = root.path().join("tools");
        let make = |version: &str| {
            let src = root.path().join(format!("src-{version}"));
            let top = src.join(format!("node-{version}-linux-x64"));
            program(&top.join("bin"), "node", &format!("echo {version}"));
            let archive = root.path().join(format!("{version}.tar.gz"));
            let status = std::process::Command::new("tar")
                .arg("-czf")
                .arg(&archive)
                .arg("-C")
                .arg(&src)
                .arg(format!("node-{version}-linux-x64"))
                .status()
                .unwrap();
            assert!(status.success());
            archive
        };
        unpack_node(&make("v24.0.0"), &tools, "v24.0.0", "linux-x64").unwrap();
        assert!(tools.join("node/bin/node").is_file());
        unpack_node(&make("v26.1.0"), &tools, "v26.1.0", "linux-x64").unwrap();
        assert_eq!(
            fs::read_link(tools.join("node")).unwrap(),
            Path::new("node-v26.1.0")
        );
        // 之前下載的舊版刪掉。
        assert!(!tools.join("node-v24.0.0").exists());
        // 壓縮包裡不是 Node.js：拒絕，原本的照舊。
        let bogus = root.path().join("bogus.tar.gz");
        let status = std::process::Command::new("tar")
            .arg("-czf")
            .arg(&bogus)
            .arg("-C")
            .arg(root.path())
            .arg("src-v24.0.0")
            .status()
            .unwrap();
        assert!(status.success());
        assert!(unpack_node(&bogus, &tools, "v99.0.0", "linux-x64").is_err());
        assert_eq!(
            fs::read_link(tools.join("node")).unwrap(),
            Path::new("node-v26.1.0")
        );
    }

    /// 假的下載站：照路徑回檔案，其他的回 404。
    async fn serve(files: Vec<(String, Vec<u8>)>) -> String {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        tokio::spawn(async move {
            while let Ok((mut socket, _)) = listener.accept().await {
                let files = files.clone();
                tokio::spawn(async move {
                    let mut request = vec![0u8; 4096];
                    let read = socket.read(&mut request).await.unwrap_or(0);
                    let request = String::from_utf8_lossy(&request[..read]);
                    let path = request.split_whitespace().nth(1).unwrap_or("/").to_string();
                    let body = files
                        .iter()
                        .find(|(name, _)| *name == path)
                        .map(|(_, body)| body.clone());
                    let (status, body) = match body {
                        Some(body) => ("200 OK", body),
                        None => ("404 Not Found", Vec::new()),
                    };
                    let head = format!(
                        "HTTP/1.1 {status}\r\ncontent-length: {}\r\nconnection: close\r\n\r\n",
                        body.len()
                    );
                    let _ = socket.write_all(head.as_bytes()).await;
                    let _ = socket.write_all(&body).await;
                });
            }
        });
        format!("http://{address}")
    }

    #[tokio::test]
    async fn downloads_node_checks_the_sum_and_unpacks_it() {
        let Some(platform) = platform() else { return };
        let root = tempfile::tempdir().unwrap();
        let version = "v24.0.0";
        let top = format!("node-{version}-{platform}");
        program(
            &root.path().join("src").join(&top).join("bin"),
            "node",
            "echo v24.0.0",
        );
        let archive = root.path().join("node.tar.gz");
        let status = std::process::Command::new("tar")
            .arg("-czf")
            .arg(&archive)
            .arg("-C")
            .arg(root.path().join("src"))
            .arg(&top)
            .status()
            .unwrap();
        assert!(status.success());
        let bytes = fs::read(&archive).unwrap();
        let file = format!("{top}.tar.gz");
        let index =
            json!([{ "version": version, "lts": "Krypton", "files": [index_file(platform)] }]);
        let site = |sum: String| {
            vec![
                ("/index.json".to_string(), index.to_string().into_bytes()),
                (
                    format!("/{version}/SHASUMS256.txt"),
                    format!("{sum}  {file}\n").into_bytes(),
                ),
                (format!("/{version}/{file}"), bytes.clone()),
            ]
        };
        let client = reqwest::Client::new();
        let steps = Mutex::new(Vec::new());
        let dist = serve(site(format!("{:x}", Sha256::digest(&bytes)))).await;
        let tools = root.path().join("tools");
        let installed = install_node(&client, &dist, &tools, |step| {
            steps.lock().unwrap().push(step.to_string())
        })
        .await
        .unwrap();
        assert_eq!(installed, version);
        assert!(tools.join("node/bin/node").is_file());
        assert!(steps
            .lock()
            .unwrap()
            .iter()
            .any(|step| step.contains("正在下载 Node.js v24.0.0")));
        // 校驗碼對不上：不裝，下載的檔案也不留。
        let other = root.path().join("other");
        let dist = serve(site("0".repeat(64))).await;
        let error = install_node(&client, &dist, &other, |_| {})
            .await
            .unwrap_err();
        assert!(error.to_string().contains("校验码不符"));
        assert!(!other.join("node").exists());
        assert_eq!(fs::read_dir(&other).unwrap().count(), 0);
    }

    #[test]
    fn finds_every_copy_of_a_command_with_its_version() {
        let root = tempfile::tempdir().unwrap();
        let first = root.path().join("a");
        let second = root.path().join("b");
        program(&first, "codex", "echo codex-cli 0.167.0");
        program(&second, "codex", "echo codex-cli 0.160.0");
        let search = vec![first.clone(), second.clone()];
        let copies = found("codex", &search, root.path());
        assert_eq!(copies.len(), 2);
        assert_eq!(copies[0].version.as_deref(), Some("0.167.0"));
        assert_eq!(copies[1].version.as_deref(), Some("0.160.0"));
        assert!(found("gemini", &search, root.path()).is_empty());
    }
}
