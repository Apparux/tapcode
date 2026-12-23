//! 新的版本號與 Release 的放法：執行內核與用戶端兩條版本線，每一版有自己的
//! tag（`core-pre-aa.bb.cc`、`core-aa.bb`、`app-pre-aa.bb.cc`、`app-aa.bb`）與 Release，附件的檔名都帶版本號。
//!
//! 切換發佈格式之前的舊格式照舊認得：版本號是 semver（`0.1.0-preview.N`），放在滾動的 `preview` Release 與舊的
//! 正式版（vX.Y.Z）裡，附件有固定檔名。舊格式一律比新格式小：裝的還是舊格式時（橋接版與更早的版本），新格式出現
//! 就換過去；裝的是新格式時不取舊格式，不會新舊來回換版。

use std::cmp::Ordering;
use std::fmt;

use serde::{Deserialize, Serialize};

use super::{
    bundle_ext, client_builds, label_build, pick_for, Asset, Channel, ClientBuild, GhRelease,
    Semver,
};

/// 清單一頁讀幾筆（GitHub 一頁最多 100 筆）。
pub(super) const PER_PAGE: usize = 100;
/// 清單最多讀幾頁：預覽版每條線只留 20 個，第一頁通常就夠；某個平台最新可用的一版太舊時才往下讀。
pub(super) const MAX_PAGES: u32 = 3;
/// 切換之前滾動的預覽版 Release 的 tag（切換之後凍結，只留著給舊後端與舊安裝腳本）。
pub(super) const LEGACY_PREVIEW: &str = "preview";

/// 原生用戶端的附件檔名在 `Tap-Code-<版本>-` 之後的部分，平台的順序與 `CLIENT_ASSETS` 相同。
const CLIENT_FILES: [(&str, &str); 4] = [
    ("ios", "ios-unsigned.ipa"),
    ("macos", "macos-unsigned.dmg"),
    ("android", "android-arm64.apk"),
    ("windows", "windows-x64-unsigned.zip"),
];

/// 另外列出、但不算進「四個原生用戶端都找到了」的附件：Windows 安裝檔（App 內自更新與下載都用它；
/// `windows` 那一項是便攜版壓縮包，舊用戶端照它提示）。舊格式的 `preview` 沒有這一項。
const EXTRA_CLIENT_FILES: [(&str, &str); 1] = [("windowsSetup", "windows-x64-setup.exe")];

/// 版本線。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Line {
    /// 執行內核
    Core,
    /// 用戶端：四個 App 與網頁版
    App,
}

impl Line {
    fn prefix(self) -> &'static str {
        match self {
            Line::Core => "core-",
            Line::App => "app-",
        }
    }
}

/// 預覽／開發版本的前綴種類：公開倉預覽版為 `pre-`，私有倉開發版為 `dev-`（同一個 `aa.bb.cc` 序號空間）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PrePrefix {
    Pre,
    Dev,
}

impl PrePrefix {
    fn as_str(self) -> &'static str {
        match self {
            Self::Pre => "pre",
            Self::Dev => "dev",
        }
    }
}

/// 新格式的版本號：正式版 `aa.bb`、預覽版 `pre-aa.bb.cc`、開發版 `dev-aa.bb.cc`、本機建置 `pre-aa.bb.cc-local.N`（十進位、不補零）。
#[derive(Debug, Clone, Copy)]
pub struct Numbered {
    major: u64,
    minor: u64,
    /// 預覽版／開發版的 cc（從 1 起）；正式版沒有
    pre: Option<u64>,
    /// `pre-` 或 `dev-`（保留原始字串以便拼出附件檔名）
    prefix: Option<PrePrefix>,
    /// 本機建置的 N：排序時不算，跟同一個 cc 的預覽版算同一版
    local: Option<u64>,
}

/// 十進位、不補零的數字（`0` 可以，`01` 不行）。
fn number(text: &str) -> Option<u64> {
    let digits = !text.is_empty() && text.bytes().all(|byte| byte.is_ascii_digit());
    (digits && (text == "0" || !text.starts_with('0')))
        .then(|| text.parse().ok())
        .flatten()
}

/// 從 1 起的數字（cc、本機建置的 N）。
fn positive(text: &str) -> Option<u64> {
    number(text).filter(|value| *value > 0)
}

impl Numbered {
    pub fn parse(text: &str) -> Option<Self> {
        let pre_match = text
            .strip_prefix("pre-")
            .map(|r| (PrePrefix::Pre, r))
            .or_else(|| text.strip_prefix("dev-").map(|r| (PrePrefix::Dev, r)));
        if let Some((prefix, rest)) = pre_match {
            let (main, local) = match rest.split_once("-local.") {
                Some((main, local)) => (main, Some(positive(local)?)),
                None => (rest, None),
            };
            let mut parts = main.split('.');
            let major = number(parts.next()?)?;
            let minor = number(parts.next()?)?;
            let pre = positive(parts.next()?)?;
            if parts.next().is_some() {
                return None;
            }
            return Some(Self {
                major,
                minor,
                pre: Some(pre),
                prefix: Some(prefix),
                local,
            });
        }
        let (major, minor) = text.split_once('.')?;
        let (major, minor) = (number(major)?, number(minor)?);
        // 第一個正式版至少是 0.1；0.0 只用來當預覽版的基礎。
        if (major, minor) == (0, 0) {
            return None;
        }
        Some(Self {
            major,
            minor,
            pre: None,
            prefix: None,
            local: None,
        })
    }

    pub fn is_preview(&self) -> bool {
        self.pre.is_some()
    }

    pub fn is_dev(&self) -> bool {
        self.prefix == Some(PrePrefix::Dev)
    }

    fn is_local(&self) -> bool {
        self.local.is_some()
    }
}

impl Ord for Numbered {
    /// 依序比 aa、bb；同一個 aa.bb 的預覽版比正式版新（預覽版是那個正式版之後的工作）；兩個都是預覽版時比 cc。
    fn cmp(&self, other: &Self) -> Ordering {
        (self.major, self.minor, self.pre).cmp(&(other.major, other.minor, other.pre))
    }
}

impl PartialOrd for Numbered {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl PartialEq for Numbered {
    fn eq(&self, other: &Self) -> bool {
        self.cmp(other) == Ordering::Equal
    }
}

impl Eq for Numbered {}

impl fmt::Display for Numbered {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        let pfx = self.prefix.unwrap_or(PrePrefix::Pre).as_str();
        match (self.pre, self.local) {
            (None, _) => write!(out, "{}.{}", self.major, self.minor),
            (Some(pre), None) => write!(out, "{pfx}-{}.{}.{pre}", self.major, self.minor),
            (Some(pre), Some(local)) => {
                write!(
                    out,
                    "{pfx}-{}.{}.{pre}-local.{local}",
                    self.major, self.minor
                )
            }
        }
    }
}

/// 版本號：新格式或切換之前的舊格式。舊格式一律比新格式小。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Version {
    Legacy(Semver),
    Numbered(Numbered),
}

impl Version {
    /// 先照新格式讀，讀不懂再照舊格式（兩種不會同時讀得懂：新格式的正式版只有兩段數字，預覽版以 `pre-` 開頭）。
    pub fn parse(text: &str) -> Option<Self> {
        let text = text.trim();
        Numbered::parse(text)
            .map(Self::Numbered)
            .or_else(|| Semver::parse(text).map(Self::Legacy))
    }

    pub fn is_legacy(&self) -> bool {
        matches!(self, Self::Legacy(_))
    }
}

impl Ord for Version {
    fn cmp(&self, other: &Self) -> Ordering {
        match (self, other) {
            (Self::Legacy(a), Self::Legacy(b)) => a.cmp(b),
            (Self::Numbered(a), Self::Numbered(b)) => a.cmp(b),
            (Self::Legacy(_), Self::Numbered(_)) => Ordering::Less,
            (Self::Numbered(_), Self::Legacy(_)) => Ordering::Greater,
        }
    }
}

impl PartialOrd for Version {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

/// 裝的是舊格式（橋接版與更早的版本），或看不出版本（更早的部署方式）：還會看舊格式的版本。
pub(super) fn legacy_installed(version: Option<&str>) -> bool {
    version
        .and_then(Version::parse)
        .is_none_or(|version| version.is_legacy())
}

/// Release 的 tag 是哪一條線的哪一版；本機建置不會發佈，有也不算。
fn parse_tag(tag: &str) -> Option<(Line, Numbered)> {
    [Line::Core, Line::App].into_iter().find_map(|line| {
        let version = Numbered::parse(tag.strip_prefix(line.prefix())?)?;
        (!version.is_local()).then_some((line, version))
    })
}

pub(super) fn core_meta_name(version: &str) -> String {
    format!("tap-code-core-{version}-release.json")
}

/// 過渡格式與更早的執行內核包（舊的更新器與安裝腳本只認這個檔名）。
pub(super) fn core_bundle_name(version: &str, platform: &str) -> String {
    format!(
        "tap-code-core-{version}-{platform}.{}",
        bundle_ext(platform)
    )
}

/// 純執行內核的包換了舊程式不認得的檔名：舊的更新器與安裝腳本略過它，停在最近的過渡版本（帶網頁版、沿用
/// `core_bundle_name`），升上去之後再由新程式更新到這裡。
pub(super) fn core_pure_bundle_name(version: &str, platform: &str) -> String {
    format!(
        "tap-code-kernel-{version}-{platform}.{}",
        bundle_ext(platform)
    )
}

/// 這一版這個平台的執行內核包與校驗碼：兩種檔名都認，都有時用純執行內核。
fn core_bundle<'a>(
    release: &'a GhRelease,
    version: &str,
    platform: &str,
) -> Option<(&'a Asset, &'a Asset)> {
    [
        core_pure_bundle_name(version, platform),
        core_bundle_name(version, platform),
    ]
    .iter()
    .find_map(|name| {
        Some((
            named(release, name)?,
            named(release, &format!("{name}.sha256"))?,
        ))
    })
}

fn app_meta_name(version: &str) -> String {
    format!("Tap-Code-{version}-release.json")
}

fn web_bundle_name(version: &str) -> String {
    format!("Tap-Code-{version}-web.tar.gz")
}

fn client_name(version: &str, file: &str) -> String {
    format!("Tap-Code-{version}-{file}")
}

/// 清單裡一個新格式、頻道看得到的 Release。
pub(super) struct Listed<'a> {
    line: Line,
    version: Numbered,
    /// 版本號照 tag 寫的原樣（附件的檔名用它）
    text: String,
    release: &'a GhRelease,
}

/// 新格式的 Release：草稿、看不懂的 tag 不算；正式頻道只看正式版，預覽版與開發版兩種都看。
fn listed(releases: &[GhRelease], channel: Channel) -> Vec<Listed<'_>> {
    releases
        .iter()
        .filter(|release| !release.draft)
        .filter_map(|release| {
            let (line, version) = parse_tag(&release.tag_name)?;
            (channel.includes_previews() || !version.is_preview()).then(|| Listed {
                line,
                version,
                text: version.to_string(),
                release,
            })
        })
        .collect()
}

fn named<'a>(release: &'a GhRelease, name: &str) -> Option<&'a Asset> {
    release.assets.iter().find(|asset| asset.name == name)
}

/// 執行內核：有這個平台的包、校驗碼與版本資訊的最新一版（晚到的平台先用上一版）。
fn pick_core<'a, 'b>(
    listed: &'b [Listed<'a>],
    platform: &str,
) -> Option<(&'b Listed<'a>, &'a Asset, &'a Asset, &'a Asset)> {
    listed
        .iter()
        .filter(|item| item.line == Line::Core)
        .filter_map(|item| {
            let meta = named(item.release, &core_meta_name(&item.text))?;
            let (bundle, checksum) = core_bundle(item.release, &item.text, platform)?;
            Some((item, meta, bundle, checksum))
        })
        .max_by(|a, b| a.0.version.cmp(&b.0.version))
}

/// 用戶端這條線有網頁版的包的最新一版（只建了原生殼層的那一版沒有網頁版，照舊用上一版的）。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WebRelease {
    pub(super) version: String,
    /// 那一版的 Release 頁面
    #[serde(default)]
    pub(super) page: Option<String>,
    pub(super) bundle: Asset,
    pub(super) checksum: Asset,
    /// 用戶端的版本資訊（`Tap-Code-<版本>-release.json`，寫著網頁版需要的最低執行內核）
    pub(super) meta: Asset,
    /// 網頁版需要的最低執行內核（檢查時從版本資訊讀出來；讀不到時沒有）
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) min_core: Option<String>,
    /// 網頁版需要的最低執行內核兼容等級（新格式帶此欄時以等級判定）
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) min_core_level: Option<u32>,
    /// 對應 `min_core_level` 的可讀最低執行內核版本提示
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) min_core_version: Option<String>,
    /// 內部建置號（同上）
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) build: Option<String>,
}

fn pick_web(listed: &[Listed<'_>]) -> Option<WebRelease> {
    listed
        .iter()
        .filter(|item| item.line == Line::App)
        .filter_map(|item| {
            let name = web_bundle_name(&item.text);
            let bundle = named(item.release, &name)?;
            let checksum = named(item.release, &format!("{name}.sha256"))?;
            let meta = named(item.release, &app_meta_name(&item.text))?;
            Some((item, bundle, checksum, meta))
        })
        .max_by(|a, b| a.0.version.cmp(&b.0.version))
        .map(|(item, bundle, checksum, meta)| WebRelease {
            version: item.text.clone(),
            page: item.release.html_url.clone(),
            bundle: bundle.clone(),
            checksum: checksum.clone(),
            meta: meta.clone(),
            min_core: None,
            min_core_level: None,
            min_core_version: None,
            build: None,
        })
}

/// 每個平台除最新一版外最多保留幾個較舊候選，供最新用戶端不相容目前執行內核時自動尋找相容回退版。
const MAX_OLDER_PER_PLATFORM: usize = 5;

fn client_channel_label(source_channel: Channel, version: &Numbered) -> String {
    if source_channel == Channel::Dev || version.is_dev() {
        Channel::Dev.as_str().into()
    } else if version.is_preview() {
        Channel::Preview.as_str().into()
    } else {
        Channel::Stable.as_str().into()
    }
}

/// 新格式的原生用戶端：每個平台依版本由新到舊挑出最新一版與若干較舊候選（供相容回退）。
fn pick_clients_ranked(
    listed: &[Listed<'_>],
    source_channel: Channel,
) -> (Vec<ClientBuild>, Vec<ClientBuild>) {
    let mut latest = Vec::new();
    let mut older = Vec::new();
    for (platform, file) in CLIENT_FILES.iter().chain(EXTRA_CLIENT_FILES.iter()) {
        let mut entries: Vec<_> = listed
            .iter()
            .filter(|item| item.line == Line::App)
            .filter_map(|item| {
                let name = client_name(&item.text, file);
                let asset = named(item.release, &name)?;
                let sha256 = named(item.release, &format!("{name}.sha256"))?;
                let sig = named(item.release, &format!("{name}.sig"));
                let meta_asset = named(item.release, &app_meta_name(&item.text)).cloned();
                let build = asset.label.as_deref().and_then(label_build)?;
                let url = asset.browser_download_url.clone()?;
                let sha256_url = sha256.browser_download_url.clone();
                let sig_url = sig.and_then(|sig| sig.browser_download_url.clone());
                let api_url = (!asset.url.is_empty()).then(|| asset.url.clone());
                let sha256_api_url = (!sha256.url.is_empty()).then(|| sha256.url.clone());
                let sig_api_url =
                    sig.and_then(|sig| (!sig.url.is_empty()).then(|| sig.url.clone()));
                let client = ClientBuild {
                    platform: (*platform).into(),
                    build,
                    name: asset.name.clone(),
                    size: asset.size,
                    url,
                    sha256_url,
                    sig_url,
                    api_url,
                    sha256_api_url,
                    sig_api_url,
                    page: item.release.html_url.clone(),
                    version: Some(item.text.clone()),
                    channel: Some(client_channel_label(source_channel, &item.version)),
                    client_api_level: None,
                    min_core_level: None,
                    min_core_version: None,
                    meta_asset,
                };
                Some((item.version, client))
            })
            .collect();
        entries.sort_by(|a, b| b.0.cmp(&a.0));
        let mut iter = entries.into_iter().map(|(_, client)| client);
        if let Some(first) = iter.next() {
            latest.push(first);
            older.extend(iter.take(MAX_OLDER_PER_PLATFORM));
        }
    }
    (latest, older)
}

/// 每個平台先用新格式的那一份，沒有時退回固定檔名的舊附件（過渡期）。
fn merge_clients(numbered: Vec<ClientBuild>, legacy: Vec<ClientBuild>) -> Vec<ClientBuild> {
    let mut numbered = numbered;
    let mut legacy = legacy;
    let mut merged: Vec<ClientBuild> = CLIENT_FILES
        .iter()
        .filter_map(|(platform, _)| {
            let take = |list: &mut Vec<ClientBuild>| {
                let index = list.iter().position(|item| item.platform == *platform)?;
                Some(list.swap_remove(index))
            };
            take(&mut numbered).or_else(|| take(&mut legacy))
        })
        .collect();
    // 額外的附件只有新格式才有，接在四個平台之後。
    for (platform, _) in EXTRA_CLIENT_FILES.iter() {
        if let Some(index) = numbered.iter().position(|item| item.platform == *platform) {
            merged.push(numbered.swap_remove(index));
        }
    }
    merged
}

/// 舊格式的 Release，跟以前看的一樣：預覽頻道是滾動的 preview 與舊的正式版，正式頻道只有舊的正式版（以前讀
/// releases/latest，那時 latest 一定是 vX.Y.Z）。
fn legacy_releases(releases: &[GhRelease], channel: Channel) -> Vec<(Channel, &GhRelease)> {
    releases
        .iter()
        .filter(|release| !release.draft)
        .filter_map(|release| {
            if release.tag_name == LEGACY_PREVIEW {
                channel
                    .includes_previews()
                    .then_some((Channel::Preview, release))
            } else {
                let stable = !release.prerelease
                    && release.tag_name.starts_with('v')
                    && Semver::parse(&release.tag_name)
                        .is_some_and(|version| version.pre.is_empty());
                stable.then_some((Channel::Stable, release))
            }
        })
        .collect()
}

/// 清單裡有沒有滾動的 preview Release（清單只讀前幾頁，舊的 preview 可能排在後面）。
pub(super) fn has_legacy_preview(releases: &[GhRelease]) -> bool {
    releases
        .iter()
        .any(|release| !release.draft && release.tag_name == LEGACY_PREVIEW)
}

/// 清單裡有沒有用戶端這條線的網頁版包（供獨立 `WebUpdater` 分頁讀取時提早停止）。
pub(super) fn web_complete(releases: &[GhRelease], channel: Channel) -> bool {
    let listed = listed(releases, channel);
    pick_web(&listed).is_some()
}

/// 讀到的清單夠不夠：執行內核、網頁版與四個原生用戶端都找到了，就不必再讀下一頁。
pub(super) fn complete(releases: &[GhRelease], channel: Channel, platform: &str) -> bool {
    let listed = listed(releases, channel);
    let (clients, _) = pick_clients_ranked(&listed, channel);
    pick_core(&listed, platform).is_some()
        && pick_web(&listed).is_some()
        && clients
            .iter()
            .filter(|client| {
                CLIENT_FILES
                    .iter()
                    .any(|(platform, _)| client.platform == *platform)
            })
            .count()
            == CLIENT_FILES.len()
}

/// 頻道裡要換的那一版執行內核，以及同一份清單看得到的原生用戶端與網頁版。
pub(super) struct Found<'a> {
    pub(super) version: String,
    /// 正式版或預覽版
    pub(super) channel: Channel,
    pub(super) release: &'a GhRelease,
    pub(super) notes: String,
    pub(super) app_notes: String,
    pub(super) meta: &'a Asset,
    pub(super) bundle: &'a Asset,
    pub(super) checksum: &'a Asset,
    pub(super) clients: Vec<ClientBuild>,
    /// 各平台較舊的候選用戶端（由新到舊，供最新用戶端不相容目前執行內核時挑選相容回退版）。
    pub(super) older_clients: Vec<ClientBuild>,
    pub(super) web: Option<WebRelease>,
}

/// 僅挑出頻道裡的原生用戶端候選與 `app-*` 更新說明（供該頻道尚無本平台執行內核包時，仍能為「设置 → 客户端」提供下載與切換）。
pub(super) fn find_clients_only(
    releases: &[GhRelease],
    channel: Channel,
) -> (Vec<ClientBuild>, Vec<ClientBuild>, String) {
    let listed = listed(releases, channel);
    let legacy = legacy_releases(releases, channel);
    let (latest_numbered, older_clients) = pick_clients_ranked(&listed, channel);
    let app_notes = collect_app_notes(&listed);
    let clients = merge_clients(
        latest_numbered,
        client_builds(legacy.iter().map(|(_, release)| *release)),
    );
    (clients, older_clients, app_notes)
}

/// 供獨立 `WebUpdater` 從 Release 清單挑出最新的網頁版候選、所屬頻道、發佈時間與聚合後的 `app-*` 更新說明。
pub(super) fn find_web_only(
    releases: &[GhRelease],
    channel: Channel,
) -> Option<(WebRelease, Channel, Option<String>, String)> {
    let listed = listed(releases, channel);
    let web = pick_web(&listed)?;
    let matched = listed
        .iter()
        .find(|item| item.line == Line::App && item.text == web.version)?;
    let eff_channel = if channel == Channel::Dev || matched.version.is_dev() {
        Channel::Dev
    } else if matched.version.is_preview() {
        Channel::Preview
    } else {
        Channel::Stable
    };
    let notes = collect_app_notes(&listed);
    Some((
        web,
        eff_channel,
        matched.release.published_at.clone(),
        notes,
    ))
}

/// 將單一 Release body 拆為（簡中版本段落, 英文版本段落），略過前方的「### 下载哪个」對照表。
pub(super) fn split_release_body_langs(body: &str) -> (String, String) {
    let has_headings = body.lines().any(|line| {
        let t = line.trim();
        t == "### Changelog"
            || t.starts_with("### Changelog ")
            || t == "### 更新日志"
            || t.starts_with("### 更新日志 ")
            || t.starts_with("### 更新记录")
    });
    if !has_headings {
        let trimmed = body.trim();
        return (trimmed.to_string(), trimmed.to_string());
    }
    #[derive(Clone, Copy, PartialEq, Eq)]
    enum Mode {
        Skip,
        En,
        Zh,
        Interleaved,
    }
    let mut mode = Mode::Skip;
    let mut zh = Vec::new();
    let mut en = Vec::new();
    let lines: Vec<&str> = body.lines().collect();
    let mut i = 0usize;
    while i < lines.len() {
        let line = lines[i];
        let trimmed = line.trim();
        if trimmed == "### Changelog" || trimmed.starts_with("### Changelog ") {
            mode = Mode::En;
            i += 1;
            continue;
        }
        if trimmed == "### 更新日志" || trimmed.starts_with("### 更新日志 ") {
            mode = Mode::Zh;
            i += 1;
            continue;
        }
        if let Some(rest) = trimmed.strip_prefix("### 更新记录") {
            if rest.is_empty() || rest.starts_with(' ') || rest.starts_with('/') {
                mode = Mode::Interleaved;
                i += 1;
                continue;
            }
        }
        if trimmed.starts_with("### ") {
            mode = Mode::Skip;
            i += 1;
            continue;
        }
        match mode {
            Mode::Skip => {}
            Mode::En => en.push(line.to_string()),
            Mode::Zh => zh.push(line.to_string()),
            Mode::Interleaved => {
                if line.starts_with("- ") {
                    let next = lines.get(i + 1).copied().unwrap_or("");
                    let next_trim = next.trim();
                    if next.starts_with("  ")
                        && !next_trim.is_empty()
                        && !next_trim.starts_with('-')
                        && !next_trim.starts_with('#')
                    {
                        zh.push(line.to_string());
                        en.push(format!("- {next_trim}"));
                        i += 2;
                        continue;
                    }
                }
                zh.push(line.to_string());
                en.push(line.to_string());
            }
        }
        i += 1;
    }
    let zh_text = zh.join("\n").trim().to_string();
    let en_text = en.join("\n").trim().to_string();
    match (zh_text.is_empty(), en_text.is_empty()) {
        (true, false) => (en_text.clone(), en_text),
        (false, true) => (zh_text.clone(), zh_text),
        _ => (zh_text, en_text),
    }
}

fn ensure_version_heading(item: &Listed<'_>, block: String) -> String {
    if block.is_empty() || block.starts_with("## ") {
        return block;
    }
    let date = item
        .release
        .published_at
        .as_deref()
        .and_then(|ts| ts.get(..10))
        .filter(|d| d.len() == 10 && d.as_bytes()[4] == b'-' && d.as_bytes()[7] == b'-');
    match date {
        Some(day) => format!("## {} · {day}\n{block}", item.text),
        None => format!("## {}\n{block}", item.text),
    }
}

/// 聚合頻道中最近多版的執行內核更新日誌（最新在前，最多 30 版）；只有一版時保留原樣以相容單版測試。
fn collect_core_notes(listed: &[Listed<'_>], top: &GhRelease) -> String {
    let mut cores: Vec<&Listed<'_>> = listed
        .iter()
        .filter(|item| item.line == Line::Core)
        .collect();
    if cores.len() <= 1 {
        return top.body.clone().unwrap_or_default();
    }
    cores.sort_by(|a, b| b.version.cmp(&a.version));
    let mut en_blocks = Vec::new();
    let mut zh_blocks = Vec::new();
    for item in cores.into_iter().take(30) {
        let Some(body) = item.release.body.as_deref() else {
            continue;
        };
        if body.trim().is_empty() {
            continue;
        }
        let (zh, en) = split_release_body_langs(body);
        if !en.is_empty() {
            en_blocks.push(ensure_version_heading(item, en));
        }
        if !zh.is_empty() {
            zh_blocks.push(ensure_version_heading(item, zh));
        }
    }
    if en_blocks.is_empty() && zh_blocks.is_empty() {
        return top.body.clone().unwrap_or_default();
    }
    let mut out = String::new();
    if !en_blocks.is_empty() {
        out.push_str("### Changelog\n\n");
        out.push_str(&en_blocks.join("\n\n"));
    }
    if !zh_blocks.is_empty() {
        if !out.is_empty() {
            out.push_str("\n\n");
        }
        out.push_str("### 更新日志\n\n");
        out.push_str(&zh_blocks.join("\n\n"));
    }
    out
}

/// 聚合頻道中最近多版的用戶端（`Line::App`）雙語更新日誌（最新在前，最多 30 版）；只有一版時保留原樣。
pub(super) fn collect_app_notes(listed: &[Listed<'_>]) -> String {
    let mut apps: Vec<&Listed<'_>> = listed
        .iter()
        .filter(|item| item.line == Line::App)
        .collect();
    if apps.is_empty() {
        return String::new();
    }
    apps.sort_by(|a, b| b.version.cmp(&a.version));
    if apps.len() == 1 {
        return apps[0].release.body.clone().unwrap_or_default();
    }
    let mut en_blocks = Vec::new();
    let mut zh_blocks = Vec::new();
    for item in apps.iter().copied().take(30) {
        let Some(body) = item.release.body.as_deref() else {
            continue;
        };
        if body.trim().is_empty() {
            continue;
        }
        let (zh, en) = split_release_body_langs(body);
        if !en.is_empty() {
            en_blocks.push(ensure_version_heading(item, en));
        }
        if !zh.is_empty() {
            zh_blocks.push(ensure_version_heading(item, zh));
        }
    }
    if en_blocks.is_empty() && zh_blocks.is_empty() {
        return apps[0].release.body.clone().unwrap_or_default();
    }
    let mut out = String::new();
    if !en_blocks.is_empty() {
        out.push_str("### Changelog\n\n");
        out.push_str(&en_blocks.join("\n\n"));
    }
    if !zh_blocks.is_empty() {
        if !out.is_empty() {
            out.push_str("\n\n");
        }
        out.push_str("### 更新日志\n\n");
        out.push_str(&zh_blocks.join("\n\n"));
    }
    out
}

/// 將聚合後的 Release 說明拆分為雙語的（較已安裝版新的 `notesZh`/`notesEn`, 最近完整的 `releaseNotesZh`/`releaseNotesEn`）。
pub(super) fn format_bilingual_notes(
    raw_notes: &str,
    installed_version: Option<&str>,
    channel_switch: bool,
) -> (String, String, String, String) {
    let (raw_zh, raw_en) = split_release_body_langs(raw_notes);
    let recent_zh = super::recent_notes(&raw_zh);
    let recent_en = super::recent_notes(&raw_en);
    let (notes_zh, notes_en) = if channel_switch {
        (recent_zh.clone(), recent_en.clone())
    } else {
        (
            super::newer_notes(&raw_zh, installed_version),
            super::newer_notes(&raw_en, installed_version),
        )
    };
    (notes_zh, notes_en, recent_zh, recent_en)
}

/// 從清單挑出頻道裡最新的執行內核：有新格式的就用新格式（一律比舊格式新）；沒有、而且裝的還是舊格式時，照以前
/// 從舊格式的 Release 挑。裝的是新格式時不取舊格式。
pub(super) fn find<'a>(
    releases: &'a [GhRelease],
    channel: Channel,
    platform: &str,
    legacy_installed: bool,
) -> Option<Found<'a>> {
    let listed = listed(releases, channel);
    let legacy = legacy_releases(releases, channel);
    let (latest_numbered, older_clients) = pick_clients_ranked(&listed, channel);
    let app_notes = collect_app_notes(&listed);
    let clients = merge_clients(
        latest_numbered,
        client_builds(legacy.iter().map(|(_, release)| *release)),
    );
    let web = pick_web(&listed);
    if let Some((item, meta, bundle, checksum)) = pick_core(&listed, platform) {
        let notes = collect_core_notes(&listed, item.release);
        return Some(Found {
            version: item.text.clone(),
            channel: if channel == Channel::Dev || item.version.is_dev() {
                Channel::Dev
            } else if item.version.is_preview() {
                Channel::Preview
            } else {
                Channel::Stable
            },
            release: item.release,
            notes,
            app_notes,
            meta,
            bundle,
            checksum,
            clients,
            older_clients,
            web,
        });
    }
    if !legacy_installed {
        return None;
    }
    let ((_, version, meta, bundle, checksum), channel, release) = legacy
        .iter()
        .filter_map(|(channel, release)| {
            Some((pick_for(&release.assets, platform)?, *channel, *release))
        })
        .max_by(|a, b| a.0 .0.cmp(&b.0 .0))?;
    let notes = release.body.clone().unwrap_or_default();
    Some(Found {
        version,
        channel,
        release,
        notes,
        app_notes,
        meta,
        bundle,
        checksum,
        clients,
        older_clients,
        web,
    })
}

/// 網頁的 releases/latest 轉到的位址（`…/releases/tag/core-0.1`）裡的 tag。還沒有正式版時轉到 `…/releases`，沒有 tag。
pub(super) fn tag_of_location(location: &str) -> Option<&str> {
    let (_, rest) = location.split_once("/releases/tag/")?;
    let tag = rest.split(['?', '#', '/']).next()?;
    (!tag.is_empty()).then_some(tag)
}

/// tag 是執行內核的正式版時，傳回它的版本號（Latest 只會指到執行內核的正式版）。
pub(super) fn stable_core(tag: &str) -> Option<String> {
    match parse_tag(tag)? {
        (Line::Core, version) if !version.is_preview() => Some(version.to_string()),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::super::CLIENT_ASSETS;
    use super::*;

    fn v(text: &str) -> Version {
        Version::parse(text).unwrap_or_else(|| panic!("读不懂 {text}"))
    }

    #[test]
    fn numbered_versions_follow_the_line_order() {
        // 預覽版排在它根據的正式版之後、下一個正式版之前。
        let chain = [
            "pre-0.0.1",
            "pre-0.0.37",
            "0.1",
            "pre-0.1.1",
            "pre-0.1.12",
            "0.2",
            "1.0",
        ];
        for pair in chain.windows(2) {
            assert!(v(pair[0]) < v(pair[1]), "{} < {}", pair[0], pair[1]);
        }
        // 十進位比大小，不是比字串。
        assert!(v("pre-0.0.10") > v("pre-0.0.9"));
        assert!(v("0.10") > v("0.9"));
        // 本機建置跟同一個 cc 的預覽版算同一版；比下一版小。
        assert_eq!(v("pre-0.0.37-local.2"), v("pre-0.0.37"));
        assert!(v("pre-0.0.37-local.9") < v("pre-0.0.38"));
        // 照原樣寫回去。
        for text in ["0.1", "pre-0.1.3", "pre-0.0.37-local.2", "12.30"] {
            let Version::Numbered(version) = v(text) else {
                panic!("{text} 应是新格式");
            };
            assert_eq!(version.to_string(), text);
        }
    }

    #[test]
    fn malformed_numbered_versions_are_not_read() {
        for bad in [
            "0.0",
            "01.2",
            "1.02",
            "1",
            "1.",
            ".1",
            "1.2.3.4",
            "pre-0.0.0",
            "pre-0.0",
            "pre-0.0.01",
            "pre-1.2.3.4",
            "pre-a.b.c",
            "pre-0.0.1-local.0",
            "pre-0.0.1-local.",
            "pre-0.0.1-local.1.2",
            "pre-0.0.1-beta",
            "pre--0.0.1",
            "",
        ] {
            assert!(Numbered::parse(bad).is_none(), "{bad}");
        }
        // 讀不懂新格式、照舊格式也讀不懂的：整個不算版本。
        for bad in ["0.0", "pre-0.0.0", "core-0.1", "preview", "v1"] {
            assert_eq!(Version::parse(bad), None, "{bad}");
        }
    }

    #[test]
    fn legacy_versions_are_older_than_every_numbered_one() {
        // 舊格式照 semver 比（切換之前照舊收更新）。
        assert!(v("0.1.0-preview.530") > v("0.1.0-preview.529"));
        assert!(v("v0.2.0") > v("0.1.0-preview.999"));
        // 新格式一律比舊格式新，號碼看起來變小也一樣（0.1.0-preview.5xx 換成 pre-0.0.1）。
        assert!(v("pre-0.0.1") > v("0.1.0-preview.530"));
        assert!(v("pre-0.0.1") > v("9.9.9"));
        assert!(v("0.1") > v("1.0.0"));
        assert!(v("0.1.0-preview.530").is_legacy());
        assert!(!v("pre-0.0.1").is_legacy());
    }

    #[test]
    fn the_old_and_new_formats_follow_the_table() {
        // 候選比已安裝的大才算新。
        let newer = |candidate: &str, installed: &str| v(candidate) > v(installed);
        // 已安裝舊格式：舊格式照 semver，新格式一律算新。
        assert!(newer("0.1.0-preview.531", "0.1.0-preview.530"));
        assert!(!newer("0.1.0-preview.529", "0.1.0-preview.530"));
        assert!(newer("pre-0.0.1", "0.1.0-preview.530"));
        // 已安裝新格式：舊格式一律不取，新格式照排序。
        assert!(!newer("0.1.0-preview.999", "pre-0.0.1"));
        assert!(!newer("9.9.9", "pre-0.0.1"));
        assert!(newer("pre-0.0.2", "pre-0.0.1"));
        assert!(!newer("pre-0.0.1", "pre-0.0.1-local.3"));
        // 看不出版本的部署（更早的部署方式）、舊格式：還會看舊格式。
        assert!(legacy_installed(None));
        assert!(legacy_installed(Some("0.1.0-preview.530")));
        assert!(legacy_installed(Some("1848023-not-a-version")));
        assert!(!legacy_installed(Some("pre-0.0.1")));
        assert!(!legacy_installed(Some("0.1")));
    }

    #[test]
    fn tags_name_a_line_and_a_version() {
        assert_eq!(
            parse_tag("core-pre-0.0.1").map(|(line, version)| (line, version.to_string())),
            Some((Line::Core, "pre-0.0.1".into()))
        );
        assert_eq!(
            parse_tag("app-0.1").map(|(line, version)| (line, version.to_string())),
            Some((Line::App, "0.1".into()))
        );
        // 本機建置不發佈；舊的 tag 與別的線都不算。
        for bad in [
            "core-pre-0.0.1-local.1",
            "preview",
            "v0.2.0",
            "web-pre-0.0.1",
            "core-",
            "core-0.0",
            "pre-0.0.1",
        ] {
            assert!(parse_tag(bad).is_none(), "{bad}");
        }
        assert_eq!(stable_core("core-0.1").as_deref(), Some("0.1"));
        assert_eq!(stable_core("core-pre-0.1.2"), None);
        assert_eq!(stable_core("app-0.1"), None);
        assert_eq!(
            tag_of_location("https://github.com/o/r/releases/tag/core-0.2"),
            Some("core-0.2")
        );
        assert_eq!(
            tag_of_location("/o/r/releases/tag/core-0.2?x=1"),
            Some("core-0.2")
        );
        // 還沒有正式版：轉到 /releases。
        assert_eq!(tag_of_location("https://github.com/o/r/releases"), None);
        assert_eq!(
            tag_of_location("https://github.com/o/r/releases/tag/"),
            None
        );
    }

    #[test]
    fn client_file_names_match_the_fixed_names() {
        for ((platform, legacy), (same, file)) in CLIENT_ASSETS.iter().zip(CLIENT_FILES.iter()) {
            assert_eq!(platform, same);
            if *platform == "macos" {
                assert_eq!(*legacy, "Tap-Code-macos-unsigned.zip");
                assert_eq!(*file, "macos-unsigned.dmg");
            } else {
                assert_eq!(*legacy, format!("Tap-Code-{file}"));
            }
        }
    }

    fn asset(id: u64, name: &str) -> Asset {
        Asset {
            id,
            name: name.into(),
            size: id * 10,
            url: format!("https://api.example/assets/{id}"),
            label: None,
            browser_download_url: Some(format!("https://github.example/download/{name}")),
        }
    }

    fn release(tag: &str, assets: Vec<Asset>) -> GhRelease {
        GhRelease {
            tag_name: tag.into(),
            html_url: Some(format!("https://github.example/releases/tag/{tag}")),
            body: Some(format!("## {tag}")),
            assets,
            ..Default::default()
        }
    }

    /// 執行內核一版的附件：版本資訊加上這些平台的包與校驗碼。
    fn core(version: &str, platforms: &[&str]) -> GhRelease {
        let mut assets = vec![asset(1, &core_meta_name(version))];
        for (index, platform) in platforms.iter().enumerate() {
            let name = core_bundle_name(version, platform);
            assets.push(asset(10 + index as u64, &name));
            assets.push(asset(20 + index as u64, &format!("{name}.sha256")));
        }
        release(&format!("core-{version}"), assets)
    }

    /// 用戶端一版的附件：版本資訊加上這些平台（web 是網頁版的包）與各自的校驗碼；原生用戶端的標籤寫著內部建置號。
    fn app(version: &str, platforms: &[&str], build: u64) -> GhRelease {
        let mut assets = vec![asset(1, &app_meta_name(version))];
        for (index, platform) in platforms.iter().enumerate() {
            let name = if *platform == "web" {
                web_bundle_name(version)
            } else {
                let file = CLIENT_FILES
                    .iter()
                    .chain(EXTRA_CLIENT_FILES.iter())
                    .find(|(name, _)| name == platform)
                    .unwrap()
                    .1;
                client_name(version, file)
            };
            let mut bundle = asset(30 + index as u64, &name);
            if *platform != "web" {
                bundle.label = Some(format!("{name} (build {build})"));
            }
            assets.push(bundle);
            assets.push(asset(40 + index as u64, &format!("{name}.sha256")));
        }
        release(&format!("app-{version}"), assets)
    }

    const HERE: &str = "linux-x64";
    const ALL: [&str; 3] = ["linux-x64", "macos-arm64", "windows-x64"];

    /// 純執行內核一版的附件：包改用 tap-code-kernel-…，版本資訊仍是 tap-code-core-<版本>-release.json。
    fn pure_core(version: &str, platforms: &[&str]) -> GhRelease {
        let mut assets = vec![asset(1, &core_meta_name(version))];
        for (index, platform) in platforms.iter().enumerate() {
            let name = core_pure_bundle_name(version, platform);
            assets.push(asset(50 + index as u64, &name));
            assets.push(asset(60 + index as u64, &format!("{name}.sha256")));
        }
        release(&format!("core-{version}"), assets)
    }

    /// 51e5af80 之前的更新器挑執行內核的規則（照當時的 pick_core 寫的副本）：只認舊檔名，取版本最新的一版。
    fn old_updater_pick(
        releases: &[GhRelease],
        channel: Channel,
        platform: &str,
    ) -> Option<String> {
        listed(releases, channel)
            .into_iter()
            .filter(|item| item.line == Line::Core)
            .filter(|item| {
                let name = core_bundle_name(&item.text, platform);
                named(item.release, &core_meta_name(&item.text)).is_some()
                    && named(item.release, &name).is_some()
                    && named(item.release, &format!("{name}.sha256")).is_some()
            })
            .max_by(|a, b| a.version.cmp(&b.version))
            .map(|item| item.text)
    }

    #[test]
    fn old_updaters_stop_at_the_transition_release_and_new_ones_take_the_pure_one() {
        // 舊格式 pre-0.0.1、過渡 pre-0.0.2（舊檔名）、純執行內核 pre-0.0.3 與 pre-0.0.4（新檔名）。
        let releases = vec![
            pure_core("pre-0.0.4", &ALL),
            pure_core("pre-0.0.3", &ALL),
            core("pre-0.0.2", &ALL),
            core("pre-0.0.1", &ALL),
        ];
        for platform in ALL {
            assert_eq!(
                old_updater_pick(&releases, Channel::Preview, platform).as_deref(),
                Some("pre-0.0.2")
            );
            let found = find(&releases, Channel::Preview, platform, false).unwrap();
            assert_eq!(found.version, "pre-0.0.4");
            assert_eq!(
                found.bundle.name,
                core_pure_bundle_name("pre-0.0.4", platform)
            );
            assert_eq!(found.checksum.name, format!("{}.sha256", found.bundle.name));
            assert_eq!(found.meta.name, "tap-code-core-pre-0.0.4-release.json");
        }
        assert_eq!(
            core_pure_bundle_name("pre-0.0.4", "windows-x64"),
            "tap-code-kernel-pre-0.0.4-windows-x64.zip"
        );
        // 正式頻道同樣：舊的停在過渡的正式版 0.2，新的取純執行內核 0.3。
        let stable = vec![pure_core("0.3", &ALL), core("0.2", &ALL), core("0.1", &ALL)];
        assert_eq!(
            old_updater_pick(&stable, Channel::Stable, HERE).as_deref(),
            Some("0.2")
        );
        assert_eq!(
            find(&stable, Channel::Stable, HERE, false).unwrap().version,
            "0.3"
        );
        // 純執行內核的 Mac 包還沒傳：Mac 先用上一版有自己的包的（兩種檔名都算）。
        let late = vec![pure_core("pre-0.0.5", &[HERE]), core("pre-0.0.2", &ALL)];
        assert_eq!(
            find(&late, Channel::Preview, "macos-arm64", false)
                .unwrap()
                .version,
            "pre-0.0.2"
        );
        // 只有新檔名的包、沒有校驗碼：不算。
        let mut half = pure_core("pre-0.0.6", &[HERE]);
        half.assets.retain(|asset| !asset.name.ends_with(".sha256"));
        assert_eq!(
            find(
                &[half, core("pre-0.0.2", &ALL)],
                Channel::Preview,
                HERE,
                false
            )
            .unwrap()
            .version,
            "pre-0.0.2"
        );
    }

    #[test]
    fn a_release_with_both_names_uses_the_pure_bundle() {
        let mut both = core("pre-0.0.7", &ALL);
        both.assets
            .extend(pure_core("pre-0.0.7", &ALL).assets.into_iter().skip(1));
        let releases = [both];
        let found = find(&releases, Channel::Preview, HERE, false).unwrap();
        assert_eq!(
            found.bundle.name,
            "tap-code-kernel-pre-0.0.7-linux-x64.tar.gz"
        );
        assert_eq!(
            found.checksum.name,
            "tap-code-kernel-pre-0.0.7-linux-x64.tar.gz.sha256"
        );
    }

    #[test]
    fn a_late_platform_takes_the_newest_release_with_its_own_assets() {
        // pre-0.0.3 還只有 Linux 的包（Mac 睡著）：Mac 先用 pre-0.0.2，Linux 用 pre-0.0.3。
        let releases = vec![
            core("pre-0.0.3", &["linux-x64"]),
            core("pre-0.0.2", &ALL),
            core("pre-0.0.1", &ALL),
        ];
        let linux = find(&releases, Channel::Preview, "linux-x64", false).unwrap();
        assert_eq!(linux.version, "pre-0.0.3");
        assert_eq!(
            linux.bundle.name,
            "tap-code-core-pre-0.0.3-linux-x64.tar.gz"
        );
        assert_eq!(
            linux.checksum.name,
            "tap-code-core-pre-0.0.3-linux-x64.tar.gz.sha256"
        );
        assert_eq!(linux.meta.name, "tap-code-core-pre-0.0.3-release.json");
        assert_eq!(linux.channel, Channel::Preview);
        let mac = find(&releases, Channel::Preview, "macos-arm64", false).unwrap();
        assert_eq!(mac.version, "pre-0.0.2");
        // Windows 是 zip。
        let windows = find(&releases, Channel::Preview, "windows-x64", false).unwrap();
        assert_eq!(
            windows.bundle.name,
            "tap-code-core-pre-0.0.2-windows-x64.zip"
        );
        // 包傳了、校驗碼還沒傳：不算。
        let mut half = core("pre-0.0.4", &[HERE]);
        half.assets.retain(|asset| !asset.name.ends_with(".sha256"));
        let mut with_half = vec![half];
        with_half.extend(releases);
        assert_eq!(
            find(&with_half, Channel::Preview, HERE, false)
                .unwrap()
                .version,
            "pre-0.0.3"
        );
    }

    #[test]
    fn a_client_release_with_some_platforms_keeps_the_others_on_the_previous_one() {
        // app-pre-0.1.4 只改了 iOS 的殼層：只有 iOS；網頁版與其他平台照舊用 app-pre-0.1.3。
        let releases = vec![
            core("pre-0.0.5", &ALL),
            app("pre-0.1.4", &["ios"], 772),
            app(
                "pre-0.1.3",
                &["web", "ios", "macos", "android", "windows"],
                769,
            ),
        ];
        let found = find(&releases, Channel::Preview, HERE, false).unwrap();
        let build = |platform: &str| {
            let client = found
                .clients
                .iter()
                .find(|client| client.platform == platform)
                .unwrap();
            (
                client.build,
                client.version.clone().unwrap(),
                client.name.clone(),
            )
        };
        assert_eq!(
            build("ios"),
            (
                772,
                "pre-0.1.4".into(),
                "Tap-Code-pre-0.1.4-ios-unsigned.ipa".into()
            )
        );
        assert_eq!(
            build("android"),
            (
                769,
                "pre-0.1.3".into(),
                "Tap-Code-pre-0.1.3-android-arm64.apk".into()
            )
        );
        assert_eq!(build("windows").0, 769);
        assert_eq!(
            build("macos"),
            (
                769,
                "pre-0.1.3".into(),
                "Tap-Code-pre-0.1.3-macos-unsigned.dmg".into()
            )
        );
        let ios = found
            .clients
            .iter()
            .find(|client| client.platform == "ios")
            .unwrap();
        assert_eq!(
            ios.page.as_deref(),
            Some("https://github.example/releases/tag/app-pre-0.1.4")
        );
        assert_eq!(
            ios.url,
            "https://github.example/download/Tap-Code-pre-0.1.4-ios-unsigned.ipa"
        );
        let web = found.web.unwrap();
        assert_eq!(web.version, "pre-0.1.3");
        assert_eq!(web.bundle.name, "Tap-Code-pre-0.1.3-web.tar.gz");
        assert_eq!(web.checksum.name, "Tap-Code-pre-0.1.3-web.tar.gz.sha256");
        assert_eq!(web.meta.name, "Tap-Code-pre-0.1.3-release.json");
        // 只建了網頁版的一版：網頁版用它，四個 App 不動。
        let mut only_web = vec![app("pre-0.1.5", &["web"], 775)];
        only_web.extend(releases);
        let found = find(&only_web, Channel::Preview, HERE, false).unwrap();
        assert_eq!(found.web.unwrap().version, "pre-0.1.5");
        assert!(found.clients.iter().all(|client| client.build != 775));
    }

    #[test]
    fn a_client_is_offered_only_with_its_build_number_and_checksum() {
        let mut no_label = app("pre-0.1.2", &["android"], 700);
        no_label
            .assets
            .iter_mut()
            .for_each(|asset| asset.label = None);
        let mut no_sum = app("pre-0.1.2", &["ios"], 700);
        no_sum
            .assets
            .retain(|asset| !asset.name.ends_with(".sha256"));
        let mut no_url = app("pre-0.1.2", &["macos"], 700);
        no_url
            .assets
            .iter_mut()
            .for_each(|asset| asset.browser_download_url = None);
        for release in [no_label, no_sum, no_url] {
            let releases = vec![core("pre-0.0.1", &[HERE]), release];
            assert!(find(&releases, Channel::Preview, HERE, false)
                .unwrap()
                .clients
                .is_empty());
        }
        // 網頁版缺版本資訊：不算（之後要靠它讀網頁版需要的最低執行內核）。
        let mut no_meta = app("pre-0.1.2", &["web"], 700);
        no_meta
            .assets
            .retain(|asset| !asset.name.ends_with("-release.json"));
        let releases = vec![core("pre-0.0.1", &[HERE]), no_meta];
        assert!(find(&releases, Channel::Preview, HERE, false)
            .unwrap()
            .web
            .is_none());
    }

    #[test]
    fn clients_carry_sha256_and_optional_sig_urls_without_requiring_sig() {
        let mut app_rel = app("pre-0.1.4", &["macos", "ios", "android"], 785);
        // 僅替 macOS 加上 .sig；iOS 與 Android 沒有 .sig，三者都必須照常列出。
        app_rel
            .assets
            .push(asset(999, "Tap-Code-pre-0.1.4-macos-unsigned.dmg.sig"));
        let releases = vec![core("pre-0.0.2", &[HERE]), app_rel];
        let found = find(&releases, Channel::Preview, HERE, false).unwrap();
        let mac = found
            .clients
            .iter()
            .find(|client| client.platform == "macos")
            .unwrap();
        assert_eq!(
            mac.sha256_url.as_deref(),
            Some("https://github.example/download/Tap-Code-pre-0.1.4-macos-unsigned.dmg.sha256")
        );
        assert_eq!(
            mac.sig_url.as_deref(),
            Some("https://github.example/download/Tap-Code-pre-0.1.4-macos-unsigned.dmg.sig")
        );
        for platform in ["ios", "android"] {
            let client = found
                .clients
                .iter()
                .find(|item| item.platform == platform)
                .unwrap();
            assert!(client.sha256_url.is_some());
            assert!(client.sig_url.is_none());
        }
        // 舊格式 preview 沒有 .sha256 與 .sig 時照常列出且兩欄為 None。
        let legacy = vec![legacy_preview("0.1.0-preview.517", 500)];
        let legacy_found = find(&legacy, Channel::Preview, HERE, true).unwrap();
        let legacy_mac = legacy_found
            .clients
            .iter()
            .find(|client| client.platform == "macos")
            .unwrap();
        assert_eq!(legacy_mac.build, 500);
        assert!(legacy_mac.sha256_url.is_none());
        assert!(legacy_mac.sig_url.is_none());
    }

    #[test]
    fn windows_setup_is_listed_with_sha256_and_sig_but_not_required() {
        let mut app_rel = app("pre-0.1.5", &["windows", "windowsSetup"], 790);
        app_rel
            .assets
            .push(asset(998, "Tap-Code-pre-0.1.5-windows-x64-setup.exe.sig"));
        let releases = vec![core("pre-0.0.2", &[HERE]), app_rel];
        let found = find(&releases, Channel::Preview, HERE, false).unwrap();
        let setup = found
            .clients
            .iter()
            .find(|client| client.platform == "windowsSetup")
            .unwrap();
        assert_eq!(setup.build, 790);
        assert_eq!(setup.name, "Tap-Code-pre-0.1.5-windows-x64-setup.exe");
        assert_eq!(setup.version.as_deref(), Some("pre-0.1.5"));
        assert_eq!(
            setup.sha256_url.as_deref(),
            Some("https://github.example/download/Tap-Code-pre-0.1.5-windows-x64-setup.exe.sha256")
        );
        assert_eq!(
            setup.sig_url.as_deref(),
            Some("https://github.example/download/Tap-Code-pre-0.1.5-windows-x64-setup.exe.sig")
        );
        // 便攜版壓縮包照舊是 windows 那一項（舊用戶端照它提示），沒有簽章。
        let zip = found
            .clients
            .iter()
            .find(|client| client.platform == "windows")
            .unwrap();
        assert_eq!(zip.name, "Tap-Code-pre-0.1.5-windows-x64-unsigned.zip");
        assert!(zip.sig_url.is_none());
        // 安裝檔放在四個平台之後。
        assert_eq!(found.clients.last().unwrap().platform, "windowsSetup");

        // 只有安裝檔、沒有壓縮包時，四個平台不算齊（仍要往下讀），安裝檔仍會列出。
        let only_setup = vec![
            core("pre-0.0.2", &[HERE]),
            app(
                "pre-0.1.6",
                &["web", "ios", "macos", "android", "windowsSetup"],
                791,
            ),
        ];
        assert!(!complete(&only_setup, Channel::Preview, HERE));
        let found = find(&only_setup, Channel::Preview, HERE, false).unwrap();
        assert!(found.clients.iter().any(|c| c.platform == "windowsSetup"));
        assert!(!found.clients.iter().any(|c| c.platform == "windows"));
        // 四個平台齊全、另有安裝檔時算齊。
        let all = vec![
            core("pre-0.0.2", &[HERE]),
            app(
                "pre-0.1.6",
                &["web", "ios", "macos", "android", "windows", "windowsSetup"],
                791,
            ),
        ];
        assert!(complete(&all, Channel::Preview, HERE));
    }

    #[test]
    fn the_stable_channel_only_sees_formal_versions() {
        let releases = vec![
            core("pre-0.1.2", &ALL),
            core("0.1", &ALL),
            core("pre-0.0.9", &ALL),
            app("pre-0.1.3", &["web", "ios"], 780),
            app("0.1", &["web", "ios"], 769),
        ];
        let stable = find(&releases, Channel::Stable, HERE, false).unwrap();
        assert_eq!(
            (stable.version.as_str(), stable.channel),
            ("0.1", Channel::Stable)
        );
        assert_eq!(stable.web.as_ref().unwrap().version, "0.1");
        assert_eq!(stable.clients[0].version.as_deref(), Some("0.1"));
        // 預覽頻道看兩種、取最大的。
        let preview = find(&releases, Channel::Preview, HERE, false).unwrap();
        assert_eq!(preview.version, "pre-0.1.2");
        assert_eq!(preview.web.unwrap().version, "pre-0.1.3");
        // 剛打了正式版、還沒有新的預覽版：預覽頻道也收到正式版。
        let releases = vec![core("0.1", &ALL), core("pre-0.0.9", &ALL)];
        let preview = find(&releases, Channel::Preview, HERE, false).unwrap();
        assert_eq!(
            (preview.version.as_str(), preview.channel),
            ("0.1", Channel::Stable)
        );
        // 還沒有正式版：正式頻道沒有。
        assert!(find(&[core("pre-0.0.9", &ALL)], Channel::Stable, HERE, false).is_none());
    }

    #[test]
    fn drafts_and_unknown_tags_are_skipped() {
        let mut draft = core("pre-0.0.9", &ALL);
        draft.draft = true;
        let releases = vec![
            draft,
            core("pre-0.0.8-local.1", &ALL),
            release("web-pre-0.0.9", vec![]),
            core("pre-0.0.7", &ALL),
        ];
        assert_eq!(
            find(&releases, Channel::Preview, HERE, false)
                .unwrap()
                .version,
            "pre-0.0.7"
        );
        // 附件寫的版本跟 tag 不同：不算。
        let mut wrong = core("pre-0.0.9", &ALL);
        wrong.tag_name = "core-pre-0.0.10".into();
        let releases = vec![wrong, core("pre-0.0.7", &ALL)];
        assert_eq!(
            find(&releases, Channel::Preview, HERE, false)
                .unwrap()
                .version,
            "pre-0.0.7"
        );
    }

    /// 切換之前的滾動 preview Release：舊格式的版本資訊、這個平台的包與校驗碼、固定別名，四個固定檔名的 App。
    fn legacy_preview(version: &str, build: u64) -> GhRelease {
        let bundle = format!("tap-code-{version}-{HERE}.tar.gz");
        let mut assets = vec![
            asset(1, &format!("tap-code-{version}-release.json")),
            asset(2, &bundle),
            asset(3, &format!("{bundle}.sha256")),
            asset(4, &format!("tap-code-{HERE}.tar.gz")),
        ];
        for (index, (_, name)) in CLIENT_ASSETS.iter().enumerate() {
            let mut client = asset(50 + index as u64, name);
            client.label = Some(format!("{name} (build {build})"));
            assets.push(client);
        }
        let mut release = release(LEGACY_PREVIEW, assets);
        release.body = Some(format!("## {version} · 12月18日"));
        release.prerelease = true;
        release
    }

    #[test]
    fn before_the_switch_the_rolling_preview_is_read_as_before() {
        let releases = vec![legacy_preview("0.1.0-preview.530", 769)];
        // 裝的是舊格式：照以前從 preview 挑，用戶端是固定檔名，沒有對外版本。
        let found = find(&releases, Channel::Preview, HERE, true).unwrap();
        assert_eq!(
            (found.version.as_str(), found.channel),
            ("0.1.0-preview.530", Channel::Preview)
        );
        assert_eq!(found.meta.name, "tap-code-0.1.0-preview.530-release.json");
        assert_eq!(
            found.bundle.name,
            format!("tap-code-0.1.0-preview.530-{HERE}.tar.gz")
        );
        assert_eq!(found.clients.len(), 4);
        assert!(found
            .clients
            .iter()
            .all(|client| client.build == 769 && client.version.is_none()));
        assert_eq!(found.clients, client_builds([&releases[0]]));
        assert!(found.web.is_none());
        // 正式頻道以前只看 releases/latest（vX.Y.Z），滾動的 preview 不看。
        assert!(find(&releases, Channel::Stable, HERE, true).is_none());
        let mut stable = legacy_preview("0.2.0", 700);
        stable.tag_name = "v0.2.0".into();
        stable.prerelease = false;
        let releases = vec![legacy_preview("0.1.0-preview.530", 769), stable];
        let found = find(&releases, Channel::Stable, HERE, true).unwrap();
        assert_eq!(
            (found.version.as_str(), found.channel),
            ("0.2.0", Channel::Stable)
        );
        assert!(found.clients.iter().all(|client| client.build == 700));
        // 預覽頻道兩個都看：以前同時讀 preview 與 latest，取版本大的；用戶端取建置號大的。
        let found = find(&releases, Channel::Preview, HERE, true).unwrap();
        assert_eq!(found.version, "0.2.0");
        assert!(found.clients.iter().all(|client| client.build == 769));
    }

    #[test]
    fn after_the_switch_the_new_format_wins_and_the_frozen_preview_is_not_taken() {
        let frozen = legacy_preview("0.1.0-preview.530", 769);
        let releases = vec![
            core("pre-0.0.1", &ALL),
            app("pre-0.0.1", &["web", "ios"], 770),
            frozen,
        ];
        // 橋接版（舊格式）：新格式一律比較新，換過去。
        let bridge = find(&releases, Channel::Preview, HERE, true).unwrap();
        assert_eq!(bridge.version, "pre-0.0.1");
        // 用戶端：iOS 用新格式；其他平台還沒有新格式時退回凍結的固定檔名。
        let ios = bridge
            .clients
            .iter()
            .find(|client| client.platform == "ios")
            .unwrap();
        assert_eq!(
            (ios.build, ios.version.as_deref()),
            (770, Some("pre-0.0.1"))
        );
        let android = bridge
            .clients
            .iter()
            .find(|client| client.platform == "android")
            .unwrap();
        assert_eq!((android.build, android.version.as_deref()), (769, None));
        assert_eq!(
            bridge
                .clients
                .iter()
                .map(|client| client.platform.as_str())
                .collect::<Vec<_>>(),
            ["ios", "macos", "android", "windows"]
        );
        // 已裝新格式：這個平台還沒有新格式的包時，也不退回凍結的舊格式。
        let releases = vec![
            core("pre-0.0.1", &["macos-arm64"]),
            legacy_preview("0.1.0-preview.530", 769),
        ];
        assert!(find(&releases, Channel::Preview, HERE, false).is_none());
        // 裝的還是舊格式：照舊取凍結的那一份（跟自己一樣大，不算新，見 newer）。
        assert_eq!(
            find(&releases, Channel::Preview, HERE, true)
                .unwrap()
                .version,
            "0.1.0-preview.530"
        );
    }

    #[test]
    fn the_list_is_complete_once_every_target_is_found() {
        let partial = vec![
            core("pre-0.0.1", &ALL),
            app("pre-0.0.1", &["web", "ios", "macos", "android"], 770),
        ];
        assert!(!complete(&partial, Channel::Preview, HERE));
        let mut full = partial;
        full.push(app("pre-0.0.0", &["windows"], 760));
        // pre-0.0.0 不是合法的版本號：仍不完整。
        assert!(!complete(&full, Channel::Preview, HERE));
        full.pop();
        full.push(app("0.1", &["windows"], 760));
        assert!(complete(&full, Channel::Preview, HERE));
        // 正式頻道看不到預覽版：不完整。
        assert!(!complete(&full, Channel::Stable, HERE));
        // 只有舊格式：不完整（舊的 preview 另外判斷）。
        let old = vec![legacy_preview("0.1.0-preview.530", 769)];
        assert!(!complete(&old, Channel::Preview, HERE));
        assert!(has_legacy_preview(&old));
        assert!(!has_legacy_preview(&full));
    }

    #[test]
    fn dev_channel_supersedes_dev_tags_with_old_core_compatible_pre_tags() {
        assert!(v("pre-0.0.7") > v("dev-0.0.6"));
        assert!(v("dev-0.0.6") > v("pre-0.0.5"));
        let releases = vec![
            core("pre-0.0.7", &ALL),
            core("dev-0.0.6", &ALL),
            app(
                "pre-0.0.8",
                &["web", "ios", "macos", "android", "windows"],
                820,
            ),
            app(
                "dev-0.0.7",
                &["web", "ios", "macos", "android", "windows"],
                815,
            ),
        ];
        let found = find(&releases, Channel::Dev, HERE, false).expect("dev candidate");
        assert_eq!(found.version, "pre-0.0.7");
        assert_eq!(found.channel, Channel::Dev);
        assert_eq!(
            found.web.as_ref().map(|w| w.version.as_str()),
            Some("pre-0.0.8")
        );
        assert!(found
            .clients
            .iter()
            .all(|client| client.channel.as_deref() == Some("dev")
                && client.version.as_deref() == Some("pre-0.0.8")));
    }

    #[test]
    fn app_release_notes_collect_bilingual_entries_across_app_line() {
        let mut a1 = app("pre-0.1.3", &["web"], 801);
        a1.body = Some(
            "### 更新记录 / Changelog\n\n- 修复终端滚动位置。\n  Fix terminal scroll position.\n"
                .into(),
        );
        let mut a2 = app("pre-0.1.4", &["ios", "macos"], 805);
        a2.body = Some(
            "### 更新记录 / Changelog\n\n- 新增桌面端网页托管租约。\n  Add desktop hosted web lease.\n"
                .into(),
        );
        let mut a3 = app("pre-0.1.5", &["web"], 810);
        a3.body = Some(
            "### 更新记录 / Changelog\n\n- 支持网页客户端独立更新。\n  Support standalone web client updates.\n"
                .into(),
        );
        let mut c1 = core("pre-0.0.9", &ALL);
        c1.body =
            Some("### 更新记录 / Changelog\n\n- 执行内核内部优化。\n  Core optimization.\n".into());

        // 刻意打亂順序輸入，確認 collect_app_notes 依版本由新到舊排序且不混入 core-* 說明。
        let releases = vec![a1, c1, a3, a2];
        let (web_rel, ch, _, raw_notes) =
            find_web_only(&releases, Channel::Preview).expect("web release");
        assert_eq!(web_rel.version, "pre-0.1.5");
        assert_eq!(ch, Channel::Preview);
        assert!(!raw_notes.contains("执行内核内部优化"));

        // 已安裝 pre-0.1.3（同頻道）：notesZh／notesEn 只列出較新的 pre-0.1.5 與 pre-0.1.4；releaseNotes 保留完整歷史。
        let (notes_zh, notes_en, rel_zh, rel_en) =
            format_bilingual_notes(&raw_notes, Some("pre-0.1.3"), false);
        assert!(notes_zh.contains("支持网页客户端独立更新"));
        assert!(notes_zh.contains("新增桌面端网页托管租约"));
        assert!(!notes_zh.contains("修复终端滚动位置"));
        assert!(notes_en.contains("Support standalone web client updates."));
        assert!(notes_en.contains("Add desktop hosted web lease."));
        assert!(!notes_en.contains("Fix terminal scroll position."));
        assert!(rel_zh.contains("修复终端滚动位置"));
        assert!(rel_en.contains("Fix terminal scroll position."));

        // 跨頻道切換時：notesZh／notesEn 同樣提供最近更新說明。
        let (sw_zh, sw_en, _, _) = format_bilingual_notes(&raw_notes, Some("0.9"), true);
        assert!(sw_zh.contains("支持网页客户端独立更新"));
        assert!(sw_en.contains("Support standalone web client updates."));
    }
}
