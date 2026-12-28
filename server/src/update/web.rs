//! 網頁版單獨更新：網頁版跟著用戶端這條線發版，執行內核檢查時看用戶端
//! 這條線有沒有更新的網頁版，使用者按「下载更新」才下載、核對、解開在 `<app>/pending/web-<版本>/`，按「刷新页面以应用」
//! 時交給部署腳本的 `apply --web`：沿用正在用的執行檔與部署腳本，換掉網頁版、標注腳本與預設的插件、主題，不重啟。
//!
//! 網頁版的包只當靜態檔提供，裡面的程式一律不執行。解開時自己讀 tar（不交給系統的 tar），一項一項看過才寫出來：
//! - 只接受 `tap-code-web/` 底下的 `app-web/`、`bridge/`、`plugins/default/`、`themes/default/` 與 `web-release.json`；
//! - 擋掉 `..`、絕對路徑、反斜線與磁碟代號、符號連結、硬連結、裝置檔與管道；
//! - 解開後的總大小與項數有上限，下載的壓縮包也有上限。

use std::{
    collections::HashMap,
    fs,
    io::{self, Read, Write},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicU64, Ordering as AtomicOrdering},
        Arc, Mutex,
    },
};

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use super::releases::{format_bilingual_notes, Numbered, Version, WebRelease};
use super::{
    deserialize_canonical_repo_opt, folder_name, normalize_repo, now_ms, read_dev_config,
    read_info, release_dir, release_version, resolve_app_root, validate_token, Channel, DevConfig,
    Progress, Source, PUBLIC_REPO,
};

/// 網頁版的包最上層的資料夾。
const ROOT: &str = "tap-code-web";
/// 包裡的版本資訊。
pub(super) const META: &str = "web-release.json";
/// 解開在 pending/ 底下的資料夾名稱開頭（執行內核的版本號不會這樣開頭）。
pub(super) const FOLDER_PREFIX: &str = "web-";

/// 解開的上限：現在的網頁版約 105 MB、四百多個檔，留足餘裕。
#[derive(Debug, Clone, Copy)]
pub(super) struct Limits {
    /// 解開後所有檔案加起來最多幾個位元組
    pub(super) bytes: u64,
    /// 最多幾項（檔案與資料夾）
    pub(super) entries: usize,
}

pub(super) const LIMITS: Limits = Limits {
    bytes: 512 * 1024 * 1024,
    entries: 20_000,
};

/// 下載的壓縮包最多多大。
pub(super) const MAX_ARCHIVE: u64 = 512 * 1024 * 1024;

/// GNU 長檔名與 PAX 延伸標頭的內容最多多大（正常的只有幾百個位元組）。
const MAX_META_ENTRY: u64 = 64 * 1024;

/// 網頁版的版本資訊：Release 上的 `Tap-Code-<版本>-release.json` 與包裡的 `web-release.json`（只取用到的）。
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct WebMeta {
    #[serde(default)]
    pub(super) version: String,
    /// 內部建置號（數字或字串都收）
    #[serde(default, deserialize_with = "text_or_number")]
    pub(super) build: Option<String>,
    #[serde(default)]
    pub(super) commit: Option<String>,
    #[serde(default)]
    pub(super) web_tree: Option<String>,
    /// 網頁版需要的最低執行內核
    #[serde(default)]
    pub(super) min_core: Option<String>,
    /// 用戶端介面兼容等級（整數，跨公開倉／私有倉統一）
    #[serde(default, deserialize_with = "u32_opt")]
    pub(super) client_api_level: Option<u32>,
    /// 網頁版需要的最低執行內核介面兼容等級（整數，跨公開倉／私有倉統一）
    #[serde(default, deserialize_with = "u32_opt")]
    pub(super) min_core_level: Option<u32>,
    /// 對應 `min_core_level` 的可讀最低執行內核版本提示
    #[serde(default)]
    pub(super) min_core_version: Option<String>,
    /// 用戶端的發佈資訊裡，`minCoreLevel` 是五個平台共用的；網頁版要的比較高時（大檔只存 `.br`）另寫這一項，
    /// [`WebMeta::parse`] 併入 `min_core_level`。
    #[serde(default, deserialize_with = "u32_opt")]
    web_min_core_level: Option<u32>,
    /// 原生用戶端需要的最低等級與版本提示：發佈資訊原本寫的那兩項，不受網頁版自己的要求影響
    #[serde(skip)]
    pub(super) client_min_core_level: Option<u32>,
    #[serde(skip)]
    pub(super) client_min_core_version: Option<String>,
}

pub(super) fn u32_opt<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<u32>, D::Error> {
    Ok(match Value::deserialize(deserializer)? {
        Value::Number(number) => number
            .as_u64()
            .and_then(|value| u32::try_from(value).ok())
            .filter(|value| *value > 0),
        Value::String(text) => text.trim().parse::<u32>().ok().filter(|value| *value > 0),
        _ => None,
    })
}

fn text_or_number<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<String>, D::Error> {
    Ok(match Value::deserialize(deserializer)? {
        Value::String(text) => Some(text.trim().to_string()).filter(|text| !text.is_empty()),
        Value::Number(number) => Some(number.to_string()),
        _ => None,
    })
}

impl WebMeta {
    pub(super) fn parse(bytes: &[u8]) -> Option<Self> {
        let mut meta: Self = serde_json::from_slice(bytes).ok()?;
        meta.client_min_core_level = meta.min_core_level;
        meta.client_min_core_version = meta.min_core_version.clone();
        if let Some(level) = meta.web_min_core_level.take() {
            meta.min_core_level = Some(level);
            // `minCoreVersion` 說的不是網頁版要的等級：給使用者看的版本照 `minCore`。
            meta.min_core_version = None;
        }
        Some(meta)
    }
}

/// 用戶端這條線的網頁版比正在提供的新嗎。正在提供的是舊格式（切換之前的整數建置號）或看不出來時，新格式一律算新；
/// 本機建置跟同一個 cc 的預覽版算同一版。
pub(super) fn web_newer(candidate: &str, installed: Option<&str>) -> bool {
    match (
        Numbered::parse(candidate.trim()),
        installed.and_then(|text| Numbered::parse(text.trim())),
    ) {
        (Some(candidate), Some(installed)) => candidate > installed,
        (Some(_), None) => true,
        _ => false,
    }
}

/// 執行內核 `core` 夠不夠新、能不能提供需要 `min_core` 的網頁版：照版本順序比較，本機建置照它的 cc 算。舊格式的
/// 執行內核（橋接版與更早的）一律不夠新；`min_core` 讀不懂時也不算夠。
pub(super) fn core_satisfies(min_core: &str, core: Option<&str>) -> bool {
    let Some(min) = Numbered::parse(min_core.trim()) else {
        return false;
    };
    matches!(core.and_then(Version::parse), Some(Version::Numbered(core)) if core >= min)
}

/// 綜合兼容等級與舊版 `minCore` 判斷執行內核是否滿足網頁版需求：
/// - 新版發佈資訊帶 `minCoreLevel` 時以整數接口兼容等級判定（避免每次改 `server/` 都誤擋網頁版，且跨公開倉／私有倉一致）；
/// - 舊版無 `minCoreLevel` 時退回 [`core_satisfies`]。
pub(super) fn core_satisfies_compat(
    min_core_level: Option<u32>,
    core_api_level: Option<u32>,
    min_core: Option<&str>,
    core_version: Option<&str>,
) -> bool {
    if let Some(min_level) = min_core_level {
        return core_api_level.unwrap_or(crate::compat::CORE_API_LEVEL) >= min_level;
    }
    min_core.is_some_and(|min| core_satisfies(min, core_version))
}

/// 網頁版被擋住時的提示訊息。
pub(super) fn blocked_message(version: &str, min_core: &str) -> String {
    format!("网页客户端 {version} 需要执行内核 {min_core} 或更新版本，请先更新执行内核")
}

fn refuse(reason: impl std::fmt::Display) -> String {
    format!("网页客户端的更新包不安全，已拒绝：{reason}")
}

/// tar 標頭裡的八進位數字（前後的空白與 NUL 不算；全空是 0）。GNU 的 base-256（大於 8 GB）不收：一定超過上限。
fn octal(field: &[u8]) -> Option<u64> {
    let text: Vec<u8> = field
        .iter()
        .copied()
        .skip_while(|byte| *byte == b' ' || *byte == 0)
        .take_while(|byte| *byte != b' ' && *byte != 0)
        .collect();
    if text.is_empty() {
        return Some(0);
    }
    if !text.iter().all(|byte| (b'0'..=b'7').contains(byte)) {
        return None;
    }
    u64::from_str_radix(std::str::from_utf8(&text).ok()?, 8).ok()
}

/// 標頭的校驗和：把校驗和那一欄當成空白，其餘位元組加起來。
fn checksum_ok(block: &[u8; 512]) -> bool {
    let sum: u64 = block
        .iter()
        .enumerate()
        .map(|(index, byte)| {
            if (148..156).contains(&index) {
                u64::from(b' ')
            } else {
                u64::from(*byte)
            }
        })
        .sum();
    octal(&block[148..156]) == Some(sum)
}

/// 到第一個 NUL 為止。
fn c_string(field: &[u8]) -> &[u8] {
    let end = field
        .iter()
        .position(|byte| *byte == 0)
        .unwrap_or(field.len());
    &field[..end]
}

/// ustar 的檔名：POSIX 的 ustar（magic 是 `ustar\0`）前面還有 prefix；GNU 格式（`ustar  \0`）那一段另有用途，不接。
fn ustar_name(block: &[u8; 512]) -> Vec<u8> {
    let name = c_string(&block[0..100]);
    let prefix = c_string(&block[345..500]);
    if &block[257..263] == b"ustar\0" && !prefix.is_empty() {
        let mut full = prefix.to_vec();
        full.push(b'/');
        full.extend_from_slice(name);
        full
    } else {
        name.to_vec()
    }
}

/// 讀滿一塊 512 位元組；剛好在塊的邊界結束時是 false。
fn read_block(reader: &mut impl Read, block: &mut [u8; 512]) -> Result<bool, String> {
    let mut filled = 0;
    while filled < block.len() {
        match reader.read(&mut block[filled..]) {
            Ok(0) if filled == 0 => return Ok(false),
            Ok(0) => return Err(refuse("压缩包不完整")),
            Ok(read) => filled += read,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(_) => return Err(refuse("压缩包解不开")),
        }
    }
    Ok(true)
}

/// 跳過資料後面補齊到 512 的部分。
fn skip_padding(reader: &mut impl Read, size: u64) -> Result<(), String> {
    let pad = (512 - size % 512) % 512;
    let skipped =
        io::copy(&mut reader.take(pad), &mut io::sink()).map_err(|_| refuse("压缩包解不开"))?;
    if skipped != pad {
        return Err(refuse("压缩包不完整"));
    }
    Ok(())
}

/// GNU 長檔名與 PAX 延伸標頭的內容。
fn read_meta_entry(reader: &mut impl Read, size: u64) -> Result<Vec<u8>, String> {
    if size > MAX_META_ENTRY {
        return Err(refuse("扩展标头过大"));
    }
    let mut data = Vec::with_capacity(size as usize);
    reader
        .take(size)
        .read_to_end(&mut data)
        .map_err(|_| refuse("压缩包解不开"))?;
    if data.len() as u64 != size {
        return Err(refuse("压缩包不完整"));
    }
    skip_padding(reader, size)?;
    Ok(data)
}

/// PAX 延伸標頭：一行一筆「<長度> <鍵>=<值>\n」。只取 path 與 size；稀疏檔（GNU.sparse.*）不收。
fn pax_records(
    data: &[u8],
    path: &mut Option<Vec<u8>>,
    size: &mut Option<u64>,
) -> Result<(), String> {
    let mut rest = data;
    while !rest.is_empty() {
        let space = rest
            .iter()
            .position(|byte| *byte == b' ')
            .ok_or_else(|| refuse("扩展标头看不懂"))?;
        let length: usize = std::str::from_utf8(&rest[..space])
            .ok()
            .and_then(|text| text.parse().ok())
            .filter(|length| *length > space + 1 && *length <= rest.len())
            .ok_or_else(|| refuse("扩展标头看不懂"))?;
        let record = &rest[space + 1..length];
        let record = record.strip_suffix(b"\n").unwrap_or(record);
        let equals = record
            .iter()
            .position(|byte| *byte == b'=')
            .ok_or_else(|| refuse("扩展标头看不懂"))?;
        let (key, value) = (&record[..equals], &record[equals + 1..]);
        if key.starts_with(b"GNU.sparse") {
            return Err(refuse("含有稀疏文件"));
        }
        match key {
            b"path" => *path = Some(value.to_vec()),
            b"size" => {
                *size = Some(
                    std::str::from_utf8(value)
                        .ok()
                        .and_then(|text| text.parse().ok())
                        .ok_or_else(|| refuse("扩展标头看不懂"))?,
                )
            }
            b"linkpath" => return Err(refuse("含有链接")),
            _ => {}
        }
        rest = &rest[length..];
    }
    Ok(())
}

/// Windows 的裝置名稱（`CON`、`NUL`、`COM1` 這些，加了副檔名也是）。
fn reserved_on_windows(part: &str) -> bool {
    let stem = part.split('.').next().unwrap_or(part).to_ascii_uppercase();
    matches!(stem.as_str(), "CON" | "PRN" | "AUX" | "NUL")
        || (stem.len() == 4
            && (stem.starts_with("COM") || stem.starts_with("LPT"))
            && stem.as_bytes()[3].is_ascii_digit())
}

/// 一項的路徑：看過安全、在接受的範圍裡才傳回各段（第一段是 `tap-code-web`）。
fn safe_path(raw: &[u8], dir: bool) -> Result<Vec<String>, String> {
    let text = std::str::from_utf8(raw).map_err(|_| refuse("文件名不是 UTF-8"))?;
    if text.is_empty() {
        return Err(refuse("有一项没有名称"));
    }
    if text.starts_with('/') {
        return Err(refuse(format!("含有绝对路径（{text}）")));
    }
    if text.contains('\\') {
        return Err(refuse(format!("含有反斜线（{text}）")));
    }
    let mut rest = text.trim_end_matches('/');
    while let Some(next) = rest.strip_prefix("./") {
        rest = next;
    }
    let parts: Vec<&str> = rest.split('/').collect();
    if parts.contains(&"..") {
        return Err(refuse(format!("含有 ..（{text}）")));
    }
    if parts.iter().any(|part| {
        part.is_empty()
            || *part == "."
            || part.contains(':')
            || part.chars().any(char::is_control)
            || reserved_on_windows(part)
    }) {
        return Err(refuse(format!("路径不规范（{text}）")));
    }
    if parts[0] != ROOT {
        return Err(refuse(format!("不在 {ROOT}/ 底下（{text}）")));
    }
    let inside = &parts[1..];
    let accepted = match inside {
        [] => dir,
        [name] if *name == META => !dir,
        ["app-web" | "bridge"] => dir,
        ["app-web" | "bridge", ..] => true,
        ["plugins" | "themes"] => dir,
        ["plugins" | "themes", "default"] => dir,
        ["plugins" | "themes", "default", ..] => true,
        _ => false,
    };
    if !accepted {
        return Err(refuse(format!("含有不接受的文件（{text}）")));
    }
    Ok(parts.into_iter().map(String::from).collect())
}

/// 解開網頁版的包（tar.gz）到 `out`（新建、空的資料夾）：一項一項看過才寫出來，有一項不對就整份拒絕（已寫出的由
/// 呼叫的一方刪掉）。檔案一律寫成一般的靜態檔（不帶執行權限），資料夾照預設的權限。
pub(super) fn unpack_web(archive: &Path, out: &Path, limits: Limits) -> Result<(), String> {
    let file = fs::File::open(archive).map_err(|error| format!("解开网页客户端失败：{error}"))?;
    let mut tar = flate2::read::GzDecoder::new(io::BufReader::new(file));
    let mut long_name: Option<Vec<u8>> = None;
    let mut pax_path: Option<Vec<u8>> = None;
    let mut pax_size: Option<u64> = None;
    let mut total: u64 = 0;
    let mut entries: usize = 0;
    let mut block = [0u8; 512];
    loop {
        if !read_block(&mut tar, &mut block)? || block.iter().all(|byte| *byte == 0) {
            break;
        }
        if !checksum_ok(&block) {
            return Err(refuse("标头的校验和不对"));
        }
        let declared = octal(&block[124..136]).ok_or_else(|| refuse("标头的大小看不懂"))?;
        let kind = block[156];
        if matches!(kind, b'L' | b'x') {
            // 長檔名與延伸標頭本身也算一項、也算進大小：不讓一份包用大量的標頭繞過上限。
            entries += 1;
            if entries > limits.entries {
                return Err(refuse(format!("超过 {} 项的上限", limits.entries)));
            }
            total = total.saturating_add(declared);
            if total > limits.bytes {
                return Err(refuse(format!(
                    "解开后超过 {} MB 的上限",
                    limits.bytes / 1024 / 1024
                )));
            }
            let data = read_meta_entry(&mut tar, declared)?;
            if kind == b'L' {
                let mut name = data;
                name.truncate(c_string(&name).len());
                long_name = Some(name);
            } else {
                pax_records(&data, &mut pax_path, &mut pax_size)?;
            }
            continue;
        }
        let name = pax_path
            .take()
            .or(long_name.take())
            .unwrap_or_else(|| ustar_name(&block));
        let size = pax_size.take().unwrap_or(declared);
        match kind {
            b'0' | 0 | b'5' => {}
            b'1' => return Err(refuse("含有硬链接")),
            b'2' => return Err(refuse("含有符号链接")),
            b'3' | b'4' => return Err(refuse("含有设备文件")),
            b'6' => return Err(refuse("含有管道文件")),
            b'K' => return Err(refuse("含有链接")),
            b'S' => return Err(refuse("含有稀疏文件")),
            _ => return Err(refuse("含有不支持的条目")),
        }
        entries += 1;
        if entries > limits.entries {
            return Err(refuse(format!("超过 {} 项的上限", limits.entries)));
        }
        let dir = kind == b'5' || name.ends_with(b"/");
        let parts = safe_path(&name, dir)?;
        let target = parts
            .iter()
            .fold(out.to_path_buf(), |path, part| path.join(part));
        if dir {
            if size != 0 {
                return Err(refuse("文件夹带有内容"));
            }
            fs::create_dir_all(&target).map_err(|error| format!("解开网页客户端失败：{error}"))?;
            continue;
        }
        total = total.saturating_add(size);
        if total > limits.bytes {
            return Err(refuse(format!(
                "解开后超过 {} MB 的上限",
                limits.bytes / 1024 / 1024
            )));
        }
        if let Some(parent) = target.parent() {
            fs::create_dir_all(parent).map_err(|error| format!("解开网页客户端失败：{error}"))?;
        }
        let mut options = fs::OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o644);
        }
        let mut file = options.open(&target).map_err(|error| {
            if error.kind() == io::ErrorKind::AlreadyExists {
                refuse("同一个文件出现两次")
            } else {
                format!("解开网页客户端失败：{error}")
            }
        })?;
        let copied = io::copy(&mut (&mut tar).take(size), &mut file)
            .map_err(|error| format!("解开网页客户端失败：{error}"))?;
        if copied != size {
            return Err(refuse("压缩包不完整"));
        }
        // 每個檔寫到磁碟才算解開：機器在換版前後被強制重開時，不會留下 0 位元組的 index.html、main.dart.wasm。
        file.sync_all()
            .map_err(|error| format!("解开网页客户端失败：{error}"))?;
        skip_padding(&mut tar, size)?;
    }
    if long_name.is_some() || pax_path.is_some() || pax_size.is_some() {
        return Err(refuse("压缩包不完整"));
    }
    sync_dirs_under(out).map_err(|error| format!("解开网页客户端失败：{error}"))?;
    Ok(())
}

/// 資料夾裡的項目（新建、改名、換連結）寫到磁碟。Windows 開不了資料夾的檔案代號，略過（NTFS 的中繼資料有日誌）。
fn sync_dir(dir: &Path) -> io::Result<()> {
    #[cfg(unix)]
    {
        fs::File::open(dir)?.sync_all()
    }
    #[cfg(not(unix))]
    {
        let _ = dir;
        Ok(())
    }
}

/// `dir` 與底下所有的資料夾都寫到磁碟（檔案的內容解開時已各自寫好），補上新建的檔名與資料夾。
fn sync_dirs_under(dir: &Path) -> io::Result<()> {
    let mut stack = vec![dir.to_path_buf()];
    while let Some(next) = stack.pop() {
        for entry in fs::read_dir(&next)? {
            let entry = entry?;
            if entry.file_type()?.is_dir() {
                stack.push(entry.path());
            }
        }
        sync_dir(&next)?;
    }
    Ok(())
}

/// 網頁版一定要有、而且不能是 0 位元組的檔（機器在寫入途中被強制重開時會留下空檔）。
const REQUIRED_KEY_FILES: [&str; 2] = ["index.html", "version.json"];
/// 有才檢查的關鍵檔：JavaScript 與 Wasm 兩種建置的檔案不同，有的那幾個一樣不能是空的；大檔可能只存 `.br`，一起檢查。
const OPTIONAL_KEY_FILES: [&str; 5] = [
    "flutter_bootstrap.js",
    "flutter.js",
    "main.dart.js",
    "main.dart.mjs",
    "main.dart.wasm",
];

/// `app-web/` 的關鍵檔都在、都不是空的。
fn check_key_files(app_web: &Path) -> Result<(), String> {
    for name in REQUIRED_KEY_FILES {
        match fs::metadata(app_web.join(name)) {
            Ok(meta) if meta.is_file() && meta.len() > 0 => {}
            Ok(meta) if meta.is_file() => {
                return Err(format!("网页客户端的文件不完整（app-web/{name} 为空文件）"))
            }
            _ => return Err(format!("网页客户端的更新包不完整（缺少 app-web/{name}）")),
        }
    }
    for name in OPTIONAL_KEY_FILES
        .iter()
        .flat_map(|name| [name.to_string(), format!("{name}.br")])
    {
        if let Ok(meta) = fs::metadata(app_web.join(&name)) {
            if !meta.is_file() || meta.len() == 0 {
                return Err(format!("网页客户端的文件不完整（app-web/{name} 为空文件）"));
            }
        }
    }
    Ok(())
}

/// 解開的網頁版（`tap-code-web/` 那一層）是不是完整、跟 Release 上的版本資訊對得上。
pub(super) fn check_web(dir: &Path, expected: &WebMeta) -> Result<WebMeta, String> {
    let meta = fs::read(dir.join(META))
        .ok()
        .and_then(|bytes| WebMeta::parse(&bytes))
        .ok_or("网页客户端的更新包缺少 web-release.json")?;
    if meta.version != expected.version {
        return Err(format!(
            "网页客户端的版本对不上（应为 {}）",
            expected.version
        ));
    }
    if (meta.min_core.is_none() && meta.min_core_level.is_none())
        || meta.min_core != expected.min_core
    {
        return Err("网页客户端需要的执行内核版本与发布信息对不上".into());
    }
    if expected.min_core_level.is_some() && meta.min_core_level != expected.min_core_level {
        return Err("网页客户端的兼容等级与发布信息对不上".into());
    }
    let build = expected
        .build
        .as_deref()
        .ok_or("网页客户端的发布信息缺少建置号")?;
    if meta.build.as_deref() != Some(build) {
        return Err("网页客户端的建置号与发布信息对不上".into());
    }
    check_key_files(&dir.join("app-web"))?;
    let flutter = fs::read(dir.join("app-web/version.json"))
        .ok()
        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
        .ok_or("网页客户端的更新包不完整（缺少 app-web/version.json）")?;
    let number = match &flutter["build_number"] {
        Value::String(text) => Some(text.trim().to_string()),
        Value::Number(number) => Some(number.to_string()),
        _ => None,
    };
    if number.as_deref() != Some(build) {
        return Err("网页客户端的建置号与 app-web/version.json 对不上".into());
    }
    for part in ["bridge", "plugins/default", "themes/default"] {
        if !dir.join(part).is_dir() {
            return Err(format!("网页客户端的更新包不完整（缺少 {part}）"));
        }
    }
    Ok(meta)
}

/// 下載到 pending/ 底下的資料夾名稱。
pub(super) fn folder_of(version: &str) -> String {
    format!("{FOLDER_PREFIX}{}", folder_name(version))
}

/// 下載 `web`：先讀 Release 上的版本資訊，確認 `core`（換過之後的執行內核版本）夠新，再下載包、核對校驗碼、解開在
/// `<pending>/web-<版本>/`，看過沒問題才放上去。已經下載好的直接用；別的版本留下的網頁版先清掉（執行內核的不動）。
pub(super) async fn download_web(
    source: &Source,
    web: &WebRelease,
    pending: &Path,
    progress: &Progress,
    core: Option<&str>,
    core_level: Option<u32>,
) -> Result<PathBuf, String> {
    let expected = WebMeta::parse(&source.small(&web.meta).await?)
        .filter(|meta| meta.version == web.version)
        .ok_or_else(|| format!("{} 看不懂", web.meta.name))?;
    if expected.min_core.is_none() && expected.min_core_level.is_none() {
        return Err("网页客户端的发布信息缺少需要的执行内核版本".into());
    }
    if !core_satisfies_compat(
        expected.min_core_level,
        core_level,
        expected.min_core.as_deref(),
        core,
    ) {
        let display_min = expected
            .min_core_version
            .as_deref()
            .or(expected.min_core.as_deref())
            .unwrap_or("更新版本");
        return Err(blocked_message(&web.version, display_min));
    }
    let folder = folder_of(&web.version);
    let dir = pending.join(&folder);
    if check_web(&dir, &expected).is_ok() {
        return Ok(dir);
    }
    fs::create_dir_all(pending).map_err(|error| format!("建立下载文件夹失败：{error}"))?;
    for entry in fs::read_dir(pending).into_iter().flatten().flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        let ours =
            name.starts_with(FOLDER_PREFIX) || name.starts_with(&format!(".{FOLDER_PREFIX}"));
        if ours && name != folder {
            let path = entry.path();
            let _ = fs::remove_dir_all(&path).or_else(|_| fs::remove_file(&path));
        }
    }
    let expected_sum = String::from_utf8_lossy(&source.small(&web.checksum).await?)
        .split_whitespace()
        .next()
        .unwrap_or_default()
        .to_ascii_lowercase();
    if expected_sum.len() != 64 {
        progress.set_verifying();
        return Err("校验码文件看不懂".into());
    }
    let archive = pending.join(format!(".{folder}.tar.gz"));
    let sum = super::save(source, &web.bundle, &archive, progress, Some(MAX_ARCHIVE)).await?;
    progress.set_verifying();
    if sum != expected_sum {
        let _ = fs::remove_file(&archive);
        return Err("下载的网页客户端与校验码不符，已删除，请重试".into());
    }
    let temp = pending.join(format!(".{folder}.tmp"));
    let target = dir.clone();
    let guard = progress.unpack_guard();
    tokio::task::spawn_blocking(move || {
        let _guard = guard;
        place(&archive, &temp, &target, &expected)
    })
    .await
    .map_err(|error| format!("解开网页客户端失败：{error}"))??;
    Ok(dir)
}

/// 解開到暫存的資料夾、看過才換成 `dir`；不管成不成，壓縮包與暫存的都刪掉。
fn place(archive: &Path, temp: &Path, dir: &Path, expected: &WebMeta) -> Result<(), String> {
    let _ = fs::remove_dir_all(temp);
    let result = fs::create_dir_all(temp)
        .map_err(|error| format!("解开网页客户端失败：{error}"))
        .and_then(|()| unpack_web(archive, temp, LIMITS))
        .and_then(|()| check_web(&temp.join(ROOT), expected).map(|_| ()))
        .and_then(|()| {
            let _ = fs::remove_dir_all(dir);
            fs::rename(temp.join(ROOT), dir)
                .and_then(|()| dir.parent().map_or(Ok(()), sync_dir))
                .map_err(|error| format!("解开网页客户端失败：{error}"))
        });
    let _ = fs::remove_file(archive);
    let _ = fs::remove_dir_all(temp);
    result
}

/// 獨立 `WebUpdater` 檢查到的最新網頁端候選版本。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct WebCandidate {
    pub(super) release: WebRelease,
    pub(super) channel: String,
    #[serde(default)]
    pub(super) notes: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) published_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) commit: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) web_tree: Option<String>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "u32_opt"
    )]
    pub(super) client_api_level: Option<u32>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "deserialize_canonical_repo_opt"
    )]
    pub(super) repo: Option<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct WebChecked {
    at: u64,
    channel: String,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "deserialize_canonical_repo_opt"
    )]
    repo: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    latest: Option<WebCandidate>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct WebDownloadRecord {
    version: String,
    at: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    dir: Option<PathBuf>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    error: Option<String>,
    /// 下載時所選的頻道與倉庫：換了頻道、關掉開發環境或換了私有倉以後，這份包就不算數（見 `ready_bundle`）
    #[serde(default, skip_serializing_if = "Option::is_none")]
    channel: Option<String>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "deserialize_canonical_repo_opt"
    )]
    repo: Option<String>,
}

/// 換版回執 `web-client/installed.json`：正在提供的是哪一份、從哪個頻道與倉庫裝的，以及可以回退的前幾版。
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct WebInstalledReceipt {
    version: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    channel: Option<String>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "deserialize_canonical_repo_opt"
    )]
    repo: Option<String>,
    /// 換上去時 `current` 指向的資料夾（`releases/` 底下）：跟現在的 `current` 不同時，表示部署腳本換過，回執已過時
    #[serde(default, skip_serializing_if = "Option::is_none")]
    folder: Option<String>,
    /// 上一版的資料夾（`history` 的最後一筆；部署腳本的 `rollback --web` 也讀這一欄）
    #[serde(default, skip_serializing_if = "Option::is_none")]
    previous: Option<String>,
    /// 可以回退的版本，舊的在前、最近的一版在最後
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    history: Vec<WebHistoryEntry>,
    installed_at: u64,
}

/// 回執裡記著的一份舊版網頁端。
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct WebHistoryEntry {
    folder: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    channel: Option<String>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "deserialize_canonical_repo_opt"
    )]
    repo: Option<String>,
}

/// 回執最多記幾版可以回退的（加上正在提供的，`releases/` 底下至少留著這麼多份）。
const MAX_HISTORY: usize = 3;
/// `releases/` 底下最多留幾份（正在提供的與可以回退的一定留著，其餘照修改時間留最新的）。
const KEEP_RELEASES: usize = 5;

impl WebInstalledReceipt {
    /// 回執說的是不是現在的 `current`：有記資料夾時比資料夾，沒有（較早的回執）時比版本號。
    fn describes(&self, current_folder: Option<&str>, current_version: Option<&str>) -> bool {
        match self.folder.as_deref() {
            Some(folder) => Some(folder) == current_folder,
            None => current_version == Some(self.version.as_str()),
        }
    }

    /// 可以回退的版本；較早的回執只有 `previous`，當成只記了一版。
    fn history_entries(&self) -> Vec<WebHistoryEntry> {
        if !self.history.is_empty() {
            return self.history.clone();
        }
        self.previous
            .iter()
            .map(|folder| WebHistoryEntry {
                folder: folder.clone(),
                ..WebHistoryEntry::default()
            })
            .collect()
    }
}

/// 回執裡的資料夾名稱只收 `releases/` 底下的一層（不含路徑分隔、`..`、不以 `.` 開頭）。
fn plain_folder(name: &str) -> bool {
    !name.is_empty()
        && !name.starts_with('.')
        && !name.contains(['/', '\\'])
        && !name.contains("..")
}

fn read_receipt(web_client_dir: &Path) -> Option<WebInstalledReceipt> {
    let bytes = fs::read(web_client_dir.join("installed.json")).ok()?;
    serde_json::from_slice(&bytes).ok()
}

#[derive(Debug, Clone, Default)]
struct InstalledWeb {
    version: Option<String>,
    build: Option<String>,
    channel: Option<Channel>,
    repo: Option<String>,
    commit: Option<String>,
    web_tree: Option<String>,
    min_core: Option<String>,
    min_core_level: Option<u32>,
    min_core_version: Option<String>,
    client_api_level: Option<u32>,
    installed_at: Option<u64>,
    legacy_fallback: bool,
}

struct ReadyWebBundle {
    version: String,
    pending_dir: PathBuf,
    channel: Option<String>,
    repo: Option<String>,
}

pub(super) fn write_private_atomic(dir: &Path, name: &str, bytes: &[u8]) -> Result<(), String> {
    fs::create_dir_all(dir).map_err(|error| format!("保存配置失败：{error}"))?;
    let dest = dir.join(name);
    let tmp = dir.join(format!(".{name}-{}.tmp", uuid::Uuid::new_v4()));
    let mut file = crate::system::access::private_file(&tmp)
        .map_err(|error| format!("保存配置失败：{error}"))?;
    if let Err(error) = file.write_all(bytes).and_then(|_| file.sync_all()) {
        let _ = fs::remove_file(&tmp);
        return Err(format!("保存配置失败：{error}"));
    }
    drop(file);
    if let Err(error) = fs::rename(&tmp, &dest) {
        let _ = fs::remove_file(&tmp);
        return Err(format!("保存配置失败：{error}"));
    }
    // 改名也要寫到磁碟：換版回執與設定在強制重開後才對得上 current。
    let _ = sync_dir(dir);
    Ok(())
}

fn infer_channel_from_version(version: Option<&str>) -> Option<Channel> {
    let ver = version?.trim();
    if ver.starts_with("dev-") {
        return Some(Channel::Dev);
    }
    let parsed = Numbered::parse(ver)?;
    if parsed.is_dev() {
        Some(Channel::Dev)
    } else if parsed.is_preview() {
        Some(Channel::Preview)
    } else {
        Some(Channel::Stable)
    }
}

/// 一份網頁端與正在執行的執行內核相容不相容（兩個方向）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum WebCompat {
    Ok,
    /// 網頁端需要更新的執行內核
    CoreTooOld,
    /// 執行內核要求更新的網頁端（網頁端的用戶端等級低於本執行內核的 `MIN_CLIENT_LEVEL`）
    ClientTooOld,
}

/// 判斷網頁端能不能由這個執行內核提供：
/// - 執行內核夠不夠新：有 `minCoreLevel` 時照整數等級比（跨公開倉、私有倉一致）；沒有時（舊發佈）照 `minCore` 與正在
///   執行的執行內核版本比，執行內核的版本看不出來（舊格式、沒有發佈資訊）時保守處理、不放行。切換頻道不放寬。
/// - 網頁端夠不夠新：`clientApiLevel` 不低於本執行內核的 `MIN_CLIENT_LEVEL`；沒有這一欄的舊發佈算第 1 級。
pub(super) fn web_compat(
    min_core_level: Option<u32>,
    client_api_level: Option<u32>,
    min_core: Option<&str>,
    core_version: Option<&str>,
) -> WebCompat {
    CoreSide::running(core_version.map(str::to_string)).compat(
        min_core_level,
        client_api_level,
        min_core,
    )
}

/// 要跟網頁端比相容的那一份執行內核：正在執行的，或「全部更新」選定、即將換上的。
#[derive(Debug, Clone)]
pub(super) struct CoreSide {
    pub(super) level: u32,
    pub(super) min_client: u32,
    pub(super) version: Option<String>,
}

impl CoreSide {
    pub(super) fn running(version: Option<String>) -> Self {
        Self {
            level: crate::compat::CORE_API_LEVEL,
            min_client: crate::compat::MIN_CLIENT_LEVEL,
            version,
        }
    }

    pub(super) fn compat(
        &self,
        min_core_level: Option<u32>,
        client_api_level: Option<u32>,
        min_core: Option<&str>,
    ) -> WebCompat {
        let core_ok = match min_core_level {
            Some(level) => level <= self.level,
            None => min_core.is_some_and(|min| core_satisfies(min, self.version.as_deref())),
        };
        if !core_ok {
            return WebCompat::CoreTooOld;
        }
        if client_api_level.unwrap_or(1) < self.min_client {
            return WebCompat::ClientTooOld;
        }
        WebCompat::Ok
    }
}

/// 網頁端過舊、執行內核不再支援時的說法。
pub(super) fn client_too_old_message(version: &str) -> String {
    format!(
        "网页客户端 {version} 版本过旧，当前执行内核需要 {} 或更新版本的客户端",
        crate::compat::MIN_CLIENT_VERSION
    )
}

/// 不相容時給頁面看的原因；相容時是 None。
pub(super) fn compat_reason(
    compat: WebCompat,
    version: &str,
    display_min: Option<&str>,
) -> Option<String> {
    match compat {
        WebCompat::Ok => None,
        WebCompat::CoreTooOld => Some(blocked_message(version, display_min.unwrap_or("更新版本"))),
        WebCompat::ClientTooOld => Some(client_too_old_message(version)),
    }
}

/// 一份網頁端（檢查到的候選版或下載好的包）跟正在提供的比。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct WebOffer {
    /// 可以下載並換過去：比正在提供的新，或正在提供的不在所選頻道這條線上、而這一份跟它不是同一份
    pub(super) newer: bool,
    /// 正在提供的不是所選頻道（與它的倉庫）這條線上的版本
    pub(super) channel_switch: bool,
}

/// 正在提供的網頁端是不是所選頻道這條線上的版本：倉庫不同（公開倉與私有倉）一定不是；同一個倉庫時，正式版頻道只收
/// 正式版，預覽版頻道也收正式版（預覽版頻道的清單本來就列著正式版），開發版頻道收那個私有倉的任何版本。沒有回執
/// （部署腳本裝的、從舊版遷移的）時照版本號與發佈資訊裡的頻道判斷。看不出版本的（切換格式之前的整數建置號）不算
/// 切換：新格式本來就一律比它新。
fn installed_in_line(installed: &InstalledWeb, selected: Channel, repo: &str) -> bool {
    let Some(version) = installed.version.as_deref() else {
        return true;
    };
    match installed.repo.as_deref() {
        Some(installed_repo) if installed_repo != repo => return false,
        Some(_) => {}
        None if selected == Channel::Dev => return installed.channel == Some(Channel::Dev),
        None if installed.channel == Some(Channel::Dev) => return false,
        None => {}
    }
    match (selected, Numbered::parse(version.trim())) {
        (Channel::Dev, _) | (_, None) => true,
        (Channel::Preview, Some(parsed)) => !parsed.is_dev(),
        (Channel::Stable, Some(parsed)) => !parsed.is_preview(),
    }
}

/// 照 [`installed_in_line`] 與版本號判斷要不要提供這一份（檢查結果、`start_fetch`、`ready_bundle` 共用同一套規則，
/// 頁面上的「下载并切换」與後端接不接受一定一致）。
fn offer_for(
    installed: &InstalledWeb,
    selected: Channel,
    version: &str,
    web_tree: Option<&str>,
    build: Option<&str>,
    repo: &str,
) -> WebOffer {
    let channel_switch = !installed_in_line(installed, selected, repo);
    let strictly_newer = web_newer(version, installed.version.as_deref());
    let same_identity = installed.version.as_deref() == Some(version)
        && installed
            .repo
            .as_deref()
            .is_none_or(|installed| installed == repo)
        && match (installed.web_tree.as_deref(), web_tree) {
            (Some(a), Some(b)) => a == b,
            _ => match (installed.build.as_deref(), build) {
                (Some(a), Some(b)) => a == b,
                _ => true,
            },
        };
    WebOffer {
        newer: strictly_newer || (channel_switch && !same_identity),
        channel_switch,
    }
}

fn check_unpacked_web_dir(dir: &Path) -> Result<WebMeta, String> {
    let meta = fs::read(dir.join(META))
        .ok()
        .and_then(|bytes| WebMeta::parse(&bytes))
        .ok_or("网页客户端的更新包缺少 web-release.json")?;
    if meta.version.trim().is_empty() {
        return Err("网页客户端的 web-release.json 缺少版本号".into());
    }
    check_key_files(&dir.join("app-web"))?;
    for part in ["bridge", "plugins/default", "themes/default"] {
        if !dir.join(part).is_dir() {
            return Err(format!("网页客户端的更新包不完整（缺少 {part}）"));
        }
    }
    Ok(meta)
}

async fn download_standalone_web(
    source: &Source,
    web: &WebRelease,
    pending: &Path,
    progress: &Progress,
    core: &CoreSide,
) -> Result<PathBuf, String> {
    let expected = WebMeta::parse(&source.small(&web.meta).await?)
        .filter(|meta| meta.version == web.version)
        .ok_or_else(|| format!("{} 格式有误", web.meta.name))?;
    if expected.min_core.is_none() && expected.min_core_level.is_none() {
        return Err("网页客户端的发布信息缺少兼容要求字段".into());
    }
    let compat = core.compat(
        expected.min_core_level,
        expected.client_api_level,
        expected.min_core.as_deref(),
    );
    let display_min = expected
        .min_core_version
        .as_deref()
        .or(expected.min_core.as_deref());
    if let Some(reason) = compat_reason(compat, &web.version, display_min) {
        return Err(reason);
    }
    let folder = folder_of(&web.version);
    let dir = pending.join(&folder);
    if check_web(&dir, &expected).is_ok() {
        return Ok(dir);
    }
    fs::create_dir_all(pending).map_err(|error| format!("建立下载目录失败：{error}"))?;
    for entry in fs::read_dir(pending).into_iter().flatten().flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        let ours =
            name.starts_with(FOLDER_PREFIX) || name.starts_with(&format!(".{FOLDER_PREFIX}"));
        if ours && name != folder {
            let path = entry.path();
            let _ = fs::remove_dir_all(&path).or_else(|_| fs::remove_file(&path));
        }
    }
    let expected_sum = String::from_utf8_lossy(&source.small(&web.checksum).await?)
        .split_whitespace()
        .next()
        .unwrap_or_default()
        .to_ascii_lowercase();
    if expected_sum.len() != 64 {
        progress.set_verifying();
        return Err("校验码文件格式有误".into());
    }
    let archive = pending.join(format!(".{folder}.tar.gz"));
    let sum = super::save(source, &web.bundle, &archive, progress, Some(MAX_ARCHIVE)).await?;
    progress.set_verifying();
    if sum != expected_sum {
        let _ = fs::remove_file(&archive);
        return Err("下载的网页客户端与校验码不符，已删除，请重试".into());
    }
    let temp = pending.join(format!(".{folder}.tmp"));
    let target = dir.clone();
    let guard = progress.unpack_guard();
    tokio::task::spawn_blocking(move || {
        let _guard = guard;
        place(&archive, &temp, &target, &expected)
    })
    .await
    .map_err(|error| format!("解开网页客户端失败：{error}"))??;
    Ok(dir)
}

fn read_web_current_folder(web_client_dir: &Path) -> Option<String> {
    let link = web_client_dir.join("current");
    if let Ok(target) = fs::read_link(&link) {
        if let Some(name) = target.file_name().and_then(|n| n.to_str()) {
            if !name.is_empty() && !name.starts_with('.') {
                return Some(name.to_string());
            }
        }
    }
    super::read_current_pointer(web_client_dir)
}

fn replace_web_current_link(web_client_dir: &Path, folder: &str) -> Result<(), String> {
    #[cfg(unix)]
    {
        let tmp_link = web_client_dir.join(format!(".current-{}", uuid::Uuid::new_v4()));
        let rel_target = Path::new("releases").join(folder);
        std::os::unix::fs::symlink(&rel_target, &tmp_link)
            .map_err(|error| format!("建立网页端版本符号链接失败：{error}"))?;
        if let Err(error) = fs::rename(&tmp_link, web_client_dir.join("current")) {
            let _ = fs::remove_file(&tmp_link);
            return Err(format!("切换网页端版本符号链接失败：{error}"));
        }
        // 換連結寫到磁碟：強制重開後 current 指的就是換過去的那一份。
        let _ = sync_dir(web_client_dir);
        Ok(())
    }
    #[cfg(not(unix))]
    {
        write_private_atomic(
            web_client_dir,
            "current.txt",
            format!("{folder}\n").as_bytes(),
        )
    }
}

/// 修剪 `<app_root>/web-client/releases/*`：正在提供的與回執記著可以回退的（`keep`）一定留著，其餘照修改時間留最新的，
/// 合計最多 [`KEEP_RELEASES`] 份；另清掉換版留下的暫存資料夾。
fn prune_web_releases(releases_dir: &Path, current_folder: &str, keep: &[String]) {
    let Ok(entries) = fs::read_dir(releases_dir) else {
        return;
    };
    let mut protected = 0usize;
    let mut others: Vec<(Option<std::time::SystemTime>, String, PathBuf)> = Vec::new();
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        let path = entry.path();
        if name.starts_with(".replaced-") {
            let _ = fs::remove_dir_all(&path).or_else(|_| fs::remove_file(&path));
            continue;
        }
        if name.starts_with('.') {
            continue;
        }
        if name == current_folder || keep.contains(&name) {
            protected += 1;
            continue;
        }
        let modified = fs::symlink_metadata(&path).and_then(|m| m.modified()).ok();
        others.push((modified, name, path));
    }
    others.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| b.1.cmp(&a.1)));
    for (_, _, path) in others
        .into_iter()
        .skip(KEEP_RELEASES.saturating_sub(protected))
    {
        let _ = fs::remove_dir_all(&path);
    }
}

/// 執行內核還能回退到的舊版裡，配不上正在提供的網頁版（`current_folder`）的，各留一份配得上的：回退時部署腳本換成它
/// （`scripts/tap-code.sh` 的 `fit_web_to`），網頁不會停在舊執行內核提供不了的那一份。
fn kept_for_core_rollback(app_root: &Path, current_folder: &str) -> Vec<String> {
    let folders = |dir: &Path| -> Vec<(Option<std::time::SystemTime>, String, PathBuf)> {
        let mut found: Vec<_> = fs::read_dir(dir)
            .into_iter()
            .flatten()
            .flatten()
            .filter_map(|entry| {
                let name = entry.file_name().to_string_lossy().into_owned();
                let path = entry.path();
                let modified = fs::symlink_metadata(&path).and_then(|m| m.modified()).ok();
                (!name.starts_with('.') && path.is_dir()).then_some((modified, name, path))
            })
            .collect();
        found.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| b.1.cmp(&a.1)));
        found
    };
    let webs: Vec<(String, WebMeta)> = folders(&app_root.join("web-client/releases"))
        .into_iter()
        .filter_map(|(_, name, path)| Some((name, check_unpacked_web_dir(&path).ok()?)))
        .collect();
    let mut kept = Vec::new();
    for (_, _, path) in folders(&app_root.join("releases")) {
        let info = read_info(&path);
        if info.version.is_none() {
            continue;
        }
        let core = CoreSide {
            level: info.core_api_level.unwrap_or(1),
            min_client: info.min_client_level.unwrap_or(1),
            version: info.version,
        };
        let fits = |meta: &WebMeta| {
            core.compat(
                meta.min_core_level,
                meta.client_api_level,
                meta.min_core.as_deref(),
            ) == WebCompat::Ok
        };
        if webs
            .iter()
            .any(|(name, meta)| name == current_folder && fits(meta))
        {
            continue;
        }
        if let Some((name, _)) = webs.iter().find(|(_, meta)| fits(meta)) {
            if !kept.contains(name) {
                kept.push(name.clone());
            }
        }
    }
    kept
}

/// 新版放在 `releases/` 底下沒用過的資料夾：同一個版本號再裝一次（換了倉庫、建置不同）時不動正在提供的那一份，
/// `current` 換過去之前頁面照舊拿得到舊版，換的那一下是原子的。
fn fresh_release_folder(releases_dir: &Path, base: &str) -> String {
    let taken = |name: &str| fs::symlink_metadata(releases_dir.join(name)).is_ok();
    if !taken(base) {
        return base.to_string();
    }
    (2u32..)
        .map(|n| format!("{base}_{n}"))
        .find(|name| !taken(name))
        .unwrap_or_else(|| format!("{base}_{}", uuid::Uuid::new_v4().simple()))
}

/// 拿著部署腳本的部署鎖（`scripts/tap-code.sh` 的 `lock_deploy`）；放掉時關檔，flock 跟著解開。
pub(super) struct DeployLock {
    #[cfg(unix)]
    _file: fs::File,
}

/// 部署鎖的位置，照部署腳本 `setup` 的規則：測試用的 `TAP_CODE_PREFIX` 是 `$PREFIX/<名稱>-deploy.lock`；root（系統服務）
/// 是 `/run/lock/<名稱>-deploy.lock`；一般使用者是 `${XDG_RUNTIME_DIR:-/tmp}/<名稱>-<uid>-deploy.lock`。名稱是部署資料夾的
/// 名稱（`<app>` 的最後一段）。macOS 的部署腳本另用資料夾當鎖，那裡沒有獨立網頁端，不必處理。
fn deploy_lock_path(app_root: &Path) -> Option<PathBuf> {
    let name = app_root.file_name()?.to_str()?;
    let var = |key: &str| std::env::var(key).ok().filter(|value| !value.is_empty());
    if let Some(prefix) = var("TAP_CODE_PREFIX") {
        return Some(Path::new(&prefix).join(format!("{name}-deploy.lock")));
    }
    let uid = crate::system::access::effective_user_id()?;
    if uid == 0 {
        return Some(PathBuf::from(format!("/run/lock/{name}-deploy.lock")));
    }
    let dir = var("XDG_RUNTIME_DIR").unwrap_or_else(|| "/tmp".into());
    Some(Path::new(&dir).join(format!("{name}-{uid}-deploy.lock")))
}

/// 部署鎖正被別的部署（例如命令列更新）拿著。
pub(super) const DEPLOY_BUSY: &str = "另一项部署正在进行（例如命令行更新），请稍后再试";

/// 照部署腳本的規則拿 `app_root` 這個部署的部署鎖；不是 Linux（macOS、Windows 的腳本用別的方式互斥）時是 None。
pub(super) fn deploy_lock_of(
    app_root: &Path,
    wait: std::time::Duration,
) -> Result<Option<DeployLock>, String> {
    if !cfg!(target_os = "linux") {
        return Ok(None);
    }
    let path = deploy_lock_path(app_root).ok_or("无法确定部署锁的位置")?;
    acquire_deploy_lock(&path, wait).map(Some)
}

/// 等部署鎖最多多久：部署腳本可能正在下載或本機建置，等不到就請使用者稍後再試，不卡住頁面的請求。
const DEPLOY_LOCK_WAIT: std::time::Duration = std::time::Duration::from_secs(5);

/// 拿部署腳本的部署鎖（與 `tap-code update`、`apply --web`、`rollback` 互斥）：跟腳本一樣不接受符號連結、只接受自己
/// 擁有的一般檔案，沒有時建一個只有自己能讀寫的。
fn acquire_deploy_lock(path: &Path, wait: std::time::Duration) -> Result<DeployLock, String> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
        if let Some(parent) = path.parent() {
            let _ = fs::create_dir_all(parent);
        }
        let file = fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(path)
            .map_err(|error| format!("无法打开部署锁：{error}"))?;
        let meta = file
            .metadata()
            .map_err(|error| format!("无法打开部署锁：{error}"))?;
        if !meta.is_file() || Some(meta.uid()) != crate::system::access::effective_user_id() {
            return Err("部署锁的位置或所有者不符合，请通过 SSH 检查".into());
        }
        let deadline = std::time::Instant::now() + wait;
        loop {
            match rustix::fs::flock(&file, rustix::fs::FlockOperation::NonBlockingLockExclusive) {
                Ok(()) => return Ok(DeployLock { _file: file }),
                Err(rustix::io::Errno::INTR) => {}
                Err(rustix::io::Errno::WOULDBLOCK) => {
                    if std::time::Instant::now() >= deadline {
                        return Err(DEPLOY_BUSY.into());
                    }
                    std::thread::sleep(std::time::Duration::from_millis(100));
                }
                Err(error) => return Err(format!("无法取得部署锁：{error}")),
            }
        }
    }
    #[cfg(not(unix))]
    {
        let _ = (path, wait);
        Ok(DeployLock {})
    }
}

/// Linux 獨立網頁端更新器（`/api/v1/system/web-update*`）：管理 `<app_root>/web-client/{releases,pending,current}`，
/// 擁有完全獨立於執行內核的頻道（`web-update-channel`）與開發環境設定（`web-update-dev.json`）。
pub struct WebUpdater {
    data: PathBuf,
    app_root_override: Option<PathBuf>,
    release_dir_override: Option<PathBuf>,
    api_base_override: Option<String>,
    allow_non_linux: bool,
    hosted_web: Arc<crate::app_site::HostedWeb>,
    /// 測試用：部署鎖放在這裡（正式環境照部署腳本的規則找，見 [`deploy_lock_path`]）
    deploy_lock_override: Option<PathBuf>,
    /// 等部署鎖最多多久（測試縮短）
    deploy_lock_wait: std::time::Duration,
    /// 「全部更新」執行期間擋下手動的更新與切換頻道。
    pub(super) gate: super::all::Gate,
    lock: Mutex<()>,
    checked: Mutex<Option<WebChecked>>,
    channel_checks: Mutex<HashMap<String, WebChecked>>,
    checking: tokio::sync::Mutex<()>,
    downloading: Mutex<Option<String>>,
    progress: Progress,
    revision: AtomicU64,
}

impl WebUpdater {
    pub fn open(
        data_dir: &Path,
        app_root: Option<PathBuf>,
        rel_dir: Option<PathBuf>,
        hosted_web: Arc<crate::app_site::HostedWeb>,
    ) -> Self {
        Self {
            data: data_dir.to_path_buf(),
            app_root_override: app_root,
            release_dir_override: rel_dir,
            api_base_override: None,
            allow_non_linux: false,
            hosted_web,
            deploy_lock_override: None,
            deploy_lock_wait: DEPLOY_LOCK_WAIT,
            gate: Default::default(),
            lock: Mutex::new(()),
            checked: Mutex::new(None),
            channel_checks: Mutex::new(HashMap::new()),
            checking: tokio::sync::Mutex::new(()),
            downloading: Mutex::new(None),
            progress: Progress::default(),
            revision: AtomicU64::new(0),
        }
    }

    /// 建立隔離測試用 `WebUpdater`（直接綁定指定的 `app_root` 與 `release_dir`，不依賴全域 `OnceLock`）。
    pub fn open_for_root(
        data_dir: &Path,
        app_root: PathBuf,
        rel_dir: Option<PathBuf>,
        hosted_web: Arc<crate::app_site::HostedWeb>,
    ) -> Self {
        // 跟部署腳本的測試模式一樣（`APP=$PREFIX/$NAME`、`LOCK=$PREFIX/$NAME-deploy.lock`），不碰這台機器真的部署鎖。
        let deploy_lock_override = app_root.file_name().and_then(|name| {
            let parent = app_root.parent()?;
            Some(parent.join(format!("{}-deploy.lock", name.to_string_lossy())))
        });
        Self {
            data: data_dir.to_path_buf(),
            app_root_override: Some(app_root),
            release_dir_override: rel_dir,
            api_base_override: None,
            allow_non_linux: true,
            hosted_web,
            deploy_lock_override,
            deploy_lock_wait: std::time::Duration::from_millis(300),
            gate: Default::default(),
            lock: Mutex::new(()),
            checked: Mutex::new(None),
            channel_checks: Mutex::new(HashMap::new()),
            checking: tokio::sync::Mutex::new(()),
            downloading: Mutex::new(None),
            progress: Progress::default(),
            revision: AtomicU64::new(0),
        }
    }

    pub fn with_api_base(mut self, api_base: impl Into<String>) -> Self {
        self.api_base_override = Some(api_base.into());
        self
    }

    pub fn revision(&self) -> u64 {
        self.revision
            .load(AtomicOrdering::Relaxed)
            .wrapping_add(self.progress.revision.load(AtomicOrdering::Relaxed))
    }

    /// 不含下載進度的修訂號：檢查完成、換了頻道、開始或結束下載、換了版本。
    pub(super) fn settled_revision(&self) -> u64 {
        self.revision.load(AtomicOrdering::Relaxed)
    }

    pub fn bump(&self) {
        self.revision.fetch_add(1, AtomicOrdering::Relaxed);
        crate::events::notify();
    }

    fn effective_release_dir(&self) -> Option<PathBuf> {
        self.release_dir_override.clone().or_else(release_dir)
    }

    fn effective_app_root(&self) -> Option<PathBuf> {
        if !(cfg!(target_os = "linux") || self.allow_non_linux) {
            return None;
        }
        if self.hosted_web.is_explicit_static() {
            return None;
        }
        self.app_root_override
            .clone()
            .or_else(|| resolve_app_root(self.effective_release_dir().as_deref()))
    }

    pub fn is_available(&self) -> bool {
        self.effective_app_root().is_some()
    }

    fn channel_file(&self) -> PathBuf {
        self.data.join("web-update-channel")
    }

    fn dev_file(&self) -> PathBuf {
        self.data.join("web-update-dev.json")
    }

    fn check_file(&self) -> PathBuf {
        self.data.join("web-update-check.json")
    }

    fn channel_check_file(&self, channel: Channel) -> PathBuf {
        self.data
            .join(format!("web-update-check-{}.json", channel.as_str()))
    }

    fn download_file(&self) -> PathBuf {
        self.data.join("web-update-download.json")
    }

    pub fn dev_config(&self) -> DevConfig {
        fs::read(self.dev_file())
            .ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())
            .unwrap_or_default()
    }

    fn write_dev(&self, config: &DevConfig) -> Result<(), String> {
        let bytes = serde_json::to_vec_pretty(config)
            .map_err(|error| format!("序列化网页端开发版配置失败：{error}"))?;
        write_private_atomic(&self.data, "web-update-dev.json", &bytes)
    }

    fn write_channel(&self, channel: Channel) -> Result<(), String> {
        write_private_atomic(
            &self.data,
            "web-update-channel",
            format!("{}\n", channel.as_str()).as_bytes(),
        )
    }

    fn installed_web(&self, app_root: Option<&Path>) -> InstalledWeb {
        if let Some(root) = app_root {
            let web_client = root.join("web-client");
            let current = web_client.join("current");
            if current.join(META).is_file() || current.join("app-web/index.html").is_file() {
                let raw_meta = fs::read(current.join(META)).ok();
                let raw_meta_json: Option<Value> = raw_meta
                    .as_deref()
                    .and_then(|b| serde_json::from_slice(b).ok());
                let meta = raw_meta
                    .as_deref()
                    .and_then(WebMeta::parse)
                    .unwrap_or_default();
                let receipt = read_receipt(&web_client);
                let flutter: Option<Value> = fs::read(current.join("app-web/version.json"))
                    .ok()
                    .and_then(|b| serde_json::from_slice(&b).ok());
                let version = (!meta.version.trim().is_empty())
                    .then(|| meta.version.clone())
                    .or_else(|| {
                        flutter
                            .as_ref()
                            .and_then(|v| v["version"].as_str().map(|s| s.trim().to_string()))
                            .filter(|s| !s.is_empty())
                    });
                let build = meta.build.or_else(|| {
                    flutter.as_ref().and_then(|v| match &v["build_number"] {
                        Value::String(s) => Some(s.trim().to_string()).filter(|s| !s.is_empty()),
                        Value::Number(n) => Some(n.to_string()),
                        _ => None,
                    })
                });
                let current_folder = read_web_current_folder(&web_client);
                let receipt_for_ver = receipt.filter(|r| {
                    r.describes(current_folder.as_deref(), version.as_deref())
                        && version.as_deref().is_none_or(|v| r.version == v)
                });
                let channel = receipt_for_ver
                    .as_ref()
                    .and_then(|r| r.channel.as_deref())
                    .and_then(Channel::parse)
                    .or_else(|| {
                        raw_meta_json
                            .as_ref()
                            .and_then(|v| v["channel"].as_str())
                            .and_then(Channel::parse)
                    })
                    .or_else(|| infer_channel_from_version(version.as_deref()));
                let repo = receipt_for_ver.as_ref().and_then(|r| r.repo.clone());
                let installed_at = receipt_for_ver.as_ref().map(|r| r.installed_at);
                return InstalledWeb {
                    version,
                    build,
                    channel,
                    repo,
                    commit: meta.commit,
                    web_tree: meta.web_tree,
                    min_core: meta.min_core,
                    min_core_level: meta.min_core_level,
                    min_core_version: meta.min_core_version,
                    client_api_level: meta.client_api_level,
                    installed_at,
                    legacy_fallback: false,
                };
            }
        }
        if let Some(rel_dir) = self.effective_release_dir() {
            let rel_info = read_info(&rel_dir);
            let has_legacy_dir = rel_dir.join("app-web/index.html").is_file();
            let flutter: Option<Value> = fs::read(rel_dir.join("app-web/version.json"))
                .ok()
                .and_then(|b| serde_json::from_slice(&b).ok());
            if has_legacy_dir || rel_info.web_version.is_some() || flutter.is_some() {
                let version = rel_info.web_version.clone().or_else(|| {
                    flutter
                        .as_ref()
                        .and_then(|v| v["version"].as_str().map(|s| s.trim().to_string()))
                        .filter(|s| !s.is_empty())
                });
                let build = rel_info.web_build.clone().or_else(|| {
                    flutter.as_ref().and_then(|v| match &v["build_number"] {
                        Value::String(s) => Some(s.trim().to_string()).filter(|s| !s.is_empty()),
                        Value::Number(n) => Some(n.to_string()),
                        _ => None,
                    })
                });
                let channel = rel_info
                    .channel
                    .as_deref()
                    .and_then(Channel::parse)
                    .or_else(|| infer_channel_from_version(version.as_deref()));
                return InstalledWeb {
                    version,
                    build,
                    channel,
                    repo: None,
                    commit: rel_info.commit,
                    web_tree: rel_info.web_tree,
                    min_core: rel_info.web_min_core,
                    min_core_level: None,
                    min_core_version: None,
                    client_api_level: None,
                    installed_at: None,
                    legacy_fallback: true,
                };
            }
        }
        InstalledWeb::default()
    }

    fn active_channel(&self, installed: &InstalledWeb) -> Channel {
        if let Some(saved) = fs::read_to_string(self.channel_file())
            .ok()
            .and_then(|text| Channel::parse(&text))
        {
            return saved;
        }
        let dev = self.dev_config();
        match installed.channel {
            Some(Channel::Dev) if dev.is_enabled() => Channel::Dev,
            Some(Channel::Dev) => Channel::Preview,
            Some(ch) => ch,
            None => {
                if let Some(rel_dir) = self.effective_release_dir() {
                    let core_info = read_info(&rel_dir);
                    if let Some(ch) = core_info.channel.as_deref().and_then(Channel::parse) {
                        if ch != Channel::Dev || dev.is_enabled() {
                            return ch;
                        }
                    }
                }
                Channel::Preview
            }
        }
    }

    /// 第一次由獨立更新器管理網頁端時（後端啟動時呼叫一次）沿用執行內核的設定：網頁端原本跟著執行內核更新，沒有自己的
    /// 頻道與開發環境；不抄過來的話，開發版安裝升級後會改查公開倉的預覽版，看不到私有倉的新版本。記下之後兩邊各自獨立，
    /// 再改執行內核的頻道不影響網頁端；已經有自己的設定時不動。
    pub fn adopt_core_settings(&self) -> Result<(), String> {
        if !self.is_available() || self.channel_file().exists() || self.dev_file().exists() {
            return Ok(());
        }
        let chosen = fs::read_to_string(self.data.join("update-channel"))
            .ok()
            .and_then(|text| Channel::parse(&text));
        let core_dev = read_dev_config(&self.data);
        let dev_enabled = core_dev.is_enabled();
        if dev_enabled {
            self.write_dev(&core_dev)?;
        }
        let channel = match chosen {
            Some(channel) if channel != Channel::Dev || dev_enabled => channel,
            // 執行內核沒有選過頻道，或開發環境是關的：照正在提供的網頁端判斷。
            _ => self.active_channel(&self.installed_web(self.effective_app_root().as_deref())),
        };
        self.write_channel(channel)
    }

    fn clear_channel_cache(&self, channel: Channel) {
        let _ = fs::remove_file(self.channel_check_file(channel));
        self.channel_checks
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(channel.as_str());
        let mut cached = self.checked.lock().unwrap_or_else(|e| e.into_inner());
        if cached
            .as_ref()
            .is_some_and(|c| c.channel == channel.as_str())
        {
            *cached = None;
        }
    }

    pub fn set_channel_config(
        &self,
        raw_channel: &str,
        repo: Option<&str>,
        token: Option<&str>,
        clear_token: bool,
    ) -> Result<(), String> {
        let _manual = self.gate.manual()?;
        let channel = Channel::parse(raw_channel).ok_or("更新频道须为 stable、preview 或 dev")?;
        let mut dev = self.dev_config();
        let old_repo = dev.repo.clone();
        let mut dev_changed = false;
        if let Some(raw_repo) = repo {
            let trimmed = raw_repo.trim();
            if trimmed.is_empty() {
                if channel == Channel::Dev {
                    return Err("请填写网页端开发环境的私有仓库地址（格式：owner/repo）".into());
                }
            } else {
                dev.repo = normalize_repo(trimmed)?;
                dev_changed = true;
            }
        }
        if clear_token {
            dev.token.clear();
            dev_changed = true;
        } else if let Some(raw_token) = token {
            let trimmed = raw_token.trim();
            if !trimmed.is_empty() {
                dev.token = validate_token(trimmed)?;
                dev_changed = true;
            }
        }
        if channel == Channel::Dev {
            let has_env_repo = std::env::var("TAP_CODE_UPDATE_REPO")
                .ok()
                .filter(|v| !v.trim().is_empty())
                .is_some();
            if !dev.repo.is_empty() && (repo.is_some() || dev.enabled.is_none()) {
                if dev.enabled != Some(true) {
                    dev.enabled = Some(true);
                    dev_changed = true;
                }
            }
            if !dev.is_enabled() && !has_env_repo {
                return Err("请先开启网页端开发环境并填写私有仓库地址".into());
            }
            if dev.repo.is_empty() && !has_env_repo {
                return Err("请填写网页端开发环境的私有仓库地址（格式：owner/repo）".into());
            }
        }
        if dev_changed {
            self.write_dev(&dev)?;
            if dev.repo != old_repo {
                self.clear_channel_cache(Channel::Dev);
            }
        }
        self.write_channel(channel)?;
        self.discard_stale_download();
        self.bump();
        Ok(())
    }

    pub fn set_dev_config(
        &self,
        enabled: bool,
        repo: Option<&str>,
        token: Option<&str>,
        clear_token: bool,
    ) -> Result<bool, String> {
        let _manual = self.gate.manual()?;
        let mut dev = self.dev_config();
        let old_repo = dev.repo.clone();
        dev.enabled = Some(enabled);
        if let Some(raw_repo) = repo {
            let trimmed = raw_repo.trim();
            if trimmed.is_empty() {
                if enabled {
                    return Err("请填写网页端开发环境的私有仓库地址（格式：owner/repo）".into());
                }
                dev.repo.clear();
            } else {
                dev.repo = normalize_repo(trimmed)?;
            }
        }
        if clear_token {
            dev.token.clear();
        } else if let Some(raw_token) = token {
            let trimmed = raw_token.trim();
            if !trimmed.is_empty() {
                dev.token = validate_token(trimmed)?;
            }
        }
        if enabled
            && dev.repo.is_empty()
            && std::env::var("TAP_CODE_UPDATE_REPO")
                .ok()
                .filter(|v| !v.trim().is_empty())
                .is_none()
        {
            return Err("请填写网页端开发环境的私有仓库地址（格式：owner/repo）".into());
        }
        self.write_dev(&dev)?;
        if dev.repo != old_repo || !enabled {
            self.clear_channel_cache(Channel::Dev);
        }
        let mut fell_back = false;
        if !enabled {
            let installed = self.installed_web(self.effective_app_root().as_deref());
            if self.active_channel(&installed) == Channel::Dev {
                let _ = self.write_channel(Channel::Preview);
                fell_back = true;
            }
        }
        self.discard_stale_download();
        self.bump();
        Ok(fell_back)
    }

    fn save_checked(&self, channel: Channel, is_active: bool, checked: WebChecked) {
        if let Ok(bytes) = serde_json::to_vec_pretty(&checked) {
            let _ = write_private_atomic(
                &self.data,
                &format!("web-update-check-{}.json", channel.as_str()),
                &bytes,
            );
            if is_active {
                let _ = write_private_atomic(&self.data, "web-update-check.json", &bytes);
            }
        }
        self.channel_checks
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(channel.as_str().into(), checked.clone());
        if is_active {
            *self.checked.lock().unwrap_or_else(|e| e.into_inner()) = Some(checked);
        }
    }

    fn checked_for(&self, channel: Channel, active_channel: Channel) -> Option<WebChecked> {
        let dev = self.dev_config();
        let validate = |checked: WebChecked| -> Option<WebChecked> {
            if checked.channel != channel.as_str() {
                return None;
            }
            if channel == Channel::Dev {
                let has_env_repo = std::env::var("TAP_CODE_UPDATE_REPO")
                    .ok()
                    .filter(|v| !v.trim().is_empty())
                    .is_some();
                if !dev.is_enabled() && !has_env_repo {
                    return None;
                }
                if !dev.repo.is_empty() && checked.repo.as_deref() != Some(dev.repo.as_str()) {
                    return None;
                }
            }
            Some(checked)
        };
        if channel == active_channel {
            let mut cur = self.checked.lock().unwrap_or_else(|e| e.into_inner());
            if cur.is_none() {
                *cur = fs::read(self.check_file())
                    .ok()
                    .and_then(|b| serde_json::from_slice(&b).ok());
            }
            if let Some(valid) = cur.clone().and_then(&validate) {
                return Some(valid);
            }
        }
        let from_map = {
            let mut map = self
                .channel_checks
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            if !map.contains_key(channel.as_str()) {
                if let Some(disk) = fs::read(self.channel_check_file(channel))
                    .ok()
                    .and_then(|b| serde_json::from_slice::<WebChecked>(&b).ok())
                {
                    map.insert(channel.as_str().into(), disk);
                }
            }
            map.get(channel.as_str()).cloned()
        };
        from_map.and_then(validate)
    }

    pub async fn check(&self) -> Result<(), String> {
        let installed = self.installed_web(self.effective_app_root().as_deref());
        let channel = self.active_channel(&installed);
        self.check_for_channel(channel).await
    }

    pub async fn check_for_channel(&self, channel: Channel) -> Result<(), String> {
        let installed = self.installed_web(self.effective_app_root().as_deref());
        let active_channel = self.active_channel(&installed);
        let is_active = active_channel == channel;
        let dev = self.dev_config();
        let source = match Source::for_web_channel_with_api(
            &dev,
            channel,
            self.api_base_override.as_deref(),
        ) {
            Ok(source) => source,
            Err(error) => {
                let checked = WebChecked {
                    at: now_ms(),
                    channel: channel.as_str().into(),
                    repo: None,
                    latest: None,
                    error: Some(error.clone()),
                };
                self.save_checked(channel, is_active, checked);
                self.bump();
                return Err(error);
            }
        };
        let _busy = self.checking.lock().await;
        let previous = self
            .checked_for(channel, active_channel)
            .filter(|c| c.repo.is_none() || c.repo.as_deref() == Some(source.repo.as_str()));
        let result = source.latest_web_candidate(channel).await;
        let checked = match &result {
            Ok(latest) => WebChecked {
                at: now_ms(),
                channel: channel.as_str().into(),
                repo: Some(source.repo.clone()),
                latest: latest.clone(),
                error: None,
            },
            Err(error) => WebChecked {
                at: now_ms(),
                channel: channel.as_str().into(),
                repo: Some(source.repo.clone()),
                latest: previous.and_then(|c| c.latest),
                error: Some(error.clone()),
            },
        };
        self.save_checked(channel, is_active, checked);
        self.bump();
        result.map(|_| ())
    }

    /// 正在執行的執行內核版本（發佈資訊裡的）：沒有 `minCoreLevel` 的舊發佈照它比。
    fn core_version(&self) -> Option<String> {
        self.effective_release_dir()
            .and_then(|dir| read_info(&dir).version)
            .or_else(release_version)
    }

    /// `channel` 現在從哪個倉庫下載（開發版頻道沒有開啟或沒設私有倉時是 None）。
    fn source_repo(&self, channel: Channel) -> Option<String> {
        Source::for_web_channel_with_api(
            &self.dev_config(),
            channel,
            self.api_base_override.as_deref(),
        )
        .ok()
        .map(|source| source.repo)
    }

    /// 拿部署腳本的部署鎖（換版與回退時）：拿不到時說明另一項部署正在進行。
    fn deploy_lock(&self, app_root: &Path) -> Result<DeployLock, String> {
        let path = self
            .deploy_lock_override
            .clone()
            .or_else(|| deploy_lock_path(app_root))
            .ok_or("无法确定部署锁的位置")?;
        acquire_deploy_lock(&path, self.deploy_lock_wait)
    }

    fn evaluate_candidate(
        &self,
        candidate: &WebCandidate,
        installed: &InstalledWeb,
        selected_channel: Channel,
        core: &CoreSide,
    ) -> (WebOffer, WebCompat) {
        let repo = candidate
            .repo
            .clone()
            .or_else(|| self.source_repo(selected_channel))
            .unwrap_or_else(|| PUBLIC_REPO.to_string());
        let offer = offer_for(
            installed,
            selected_channel,
            &candidate.release.version,
            candidate.web_tree.as_deref(),
            candidate.release.build.as_deref(),
            &repo,
        );
        let compat = core.compat(
            candidate.release.min_core_level,
            candidate.client_api_level,
            candidate.release.min_core.as_deref(),
        );
        (offer, compat)
    }

    fn running_core(&self) -> CoreSide {
        CoreSide::running(self.core_version())
    }

    fn download_record(&self) -> Option<WebDownloadRecord> {
        let bytes = fs::read(self.download_file()).ok()?;
        serde_json::from_slice(&bytes).ok()
    }

    /// 下載紀錄是不是目前所選頻道與倉庫的：換了頻道、關掉開發環境或換了私有倉以後，之前下載的包與失敗紀錄都不算數。
    fn record_matches(&self, record: &WebDownloadRecord, active_channel: Channel) -> bool {
        record.channel.as_deref() == Some(active_channel.as_str())
            && record.repo.is_some()
            && record.repo == self.source_repo(active_channel)
    }

    fn ready_bundle(
        &self,
        installed: &InstalledWeb,
        active_channel: Channel,
    ) -> Option<ReadyWebBundle> {
        let record = self.download_record()?;
        if !self.record_matches(&record, active_channel) {
            return None;
        }
        let repo = record.repo.clone()?;
        let dir = record.dir.clone()?;
        let meta = check_unpacked_web_dir(&dir).ok()?;
        if meta.version != record.version {
            return None;
        }
        let compat = web_compat(
            meta.min_core_level,
            meta.client_api_level,
            meta.min_core.as_deref(),
            self.core_version().as_deref(),
        );
        if compat != WebCompat::Ok {
            return None;
        }
        let offer = offer_for(
            installed,
            active_channel,
            &meta.version,
            meta.web_tree.as_deref(),
            meta.build.as_deref(),
            &repo,
        );
        if !offer.newer {
            return None;
        }
        Some(ReadyWebBundle {
            version: record.version,
            pending_dir: dir,
            channel: record.channel,
            repo: Some(repo),
        })
    }

    /// 換了頻道或開發環境之後：之前下載的包已經不屬於目前的頻道或倉庫，刪掉包（只刪 `web-client/pending/` 底下的）與
    /// 紀錄，免得一直佔著空間、徽章一直亮。正在下載時不動（下載完寫的紀錄照樣綁著當時的頻道，不會被當成可以套用）。
    fn discard_stale_download(&self) {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        if self
            .downloading
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .is_some()
        {
            return;
        }
        let Some(record) = self.download_record() else {
            return;
        };
        let app_root = self.effective_app_root();
        let installed = self.installed_web(app_root.as_deref());
        if self.record_matches(&record, self.active_channel(&installed)) {
            return;
        }
        if let (Some(dir), Some(root)) = (&record.dir, &app_root) {
            let pending = root.join("web-client").join("pending");
            let ours = dir.parent() == Some(pending.as_path())
                && dir
                    .file_name()
                    .and_then(|name| name.to_str())
                    .is_some_and(|name| name.starts_with(FOLDER_PREFIX));
            if ours {
                let _ = fs::remove_dir_all(dir);
            }
        }
        let _ = fs::remove_file(self.download_file());
    }

    /// 開始於背景下載並驗證最新網頁端資源包至 `<app_root>/web-client/pending/web-<ver>`。
    pub fn start_fetch(self: &Arc<Self>) -> Result<(), String> {
        let _manual = self.gate.manual()?;
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let app_root = self
            .effective_app_root()
            .ok_or("当前环境不支持独立更新网页端")?;
        let installed = self.installed_web(Some(&app_root));
        let channel = self.active_channel(&installed);
        let checked = self
            .checked_for(channel, channel)
            .and_then(|c| c.latest)
            .ok_or("尚未检查到网页端新版本，请先检查更新")?;
        let (offer, compat) =
            self.evaluate_candidate(&checked, &installed, channel, &self.running_core());
        if !offer.newer {
            return Err("当前网页端已是最新版本".into());
        }
        let display_min = checked
            .release
            .min_core_version
            .as_deref()
            .or(checked.release.min_core.as_deref());
        if let Some(reason) = compat_reason(compat, &checked.release.version, display_min) {
            return Err(reason);
        }
        self.begin_fetch(&checked)?;
        let updater = Arc::clone(self);
        let core = self.running_core();
        tokio::spawn(async move {
            let _ = updater.run_fetch(&app_root, &checked, channel, &core).await;
        });
        Ok(())
    }

    /// 記下正在下載（同一時間只下載一份），進度歸零。
    fn begin_fetch(&self, candidate: &WebCandidate) -> Result<(), String> {
        {
            let mut downloading = self.downloading.lock().unwrap_or_else(|e| e.into_inner());
            if downloading.is_some() {
                return Err("网页端更新包正在下载".into());
            }
            *downloading = Some(candidate.release.version.clone());
        }
        self.progress.begin(candidate.release.bundle.size);
        self.bump();
        Ok(())
    }

    /// 不再下載了（做完、失敗或取消）。
    pub(super) fn end_fetch(&self) {
        *self.downloading.lock().unwrap_or_else(|e| e.into_inner()) = None;
        self.bump();
    }

    /// 下載、核對、解開（照 `core` 判斷相容），結果記在 web-update-download.json；沒成功時傳回原因。
    async fn run_fetch(
        &self,
        app_root: &Path,
        candidate: &WebCandidate,
        channel: Channel,
        core: &CoreSide,
    ) -> Result<(), String> {
        let pending_dir = app_root.join("web-client").join("pending");
        let (outcome, repo) = match Source::for_web_channel_with_api(
            &self.dev_config(),
            channel,
            self.api_base_override.as_deref(),
        ) {
            Ok(source) => {
                let outcome = download_standalone_web(
                    &source,
                    &candidate.release,
                    &pending_dir,
                    &self.progress,
                    core,
                )
                .await;
                (outcome, Some(source.repo.clone()))
            }
            Err(error) => (Err(error), None),
        };
        let (dir, error) = match outcome {
            Ok(dir) => (Some(dir), None),
            Err(error) => (None, Some(error)),
        };
        let record = WebDownloadRecord {
            version: candidate.release.version.clone(),
            at: now_ms(),
            dir,
            error: error.clone(),
            channel: Some(channel.as_str().into()),
            repo,
        };
        if let Ok(bytes) = serde_json::to_vec_pretty(&record) {
            let _ = write_private_atomic(&self.data, "web-update-download.json", &bytes);
        }
        self.end_fetch();
        error.map_or(Ok(()), Err)
    }

    /// 原子切換 `<app_root>/web-client/current` 至已下載的網頁包、在記憶體內熱重載 `HostedWeb`（零重啟），並修剪舊版。
    /// 拿著部署腳本的部署鎖做，不跟 `tap-code update`、`apply --web` 同時改 `web-client/`。
    pub fn apply(&self) -> Result<Value, String> {
        let _manual = self.gate.manual()?;
        self.apply_ready(None)?;
        Ok(self.status())
    }

    /// 換上下載好的那一份；`only` 給了時只換那一版（「全部更新」選定的版本與選定時正在提供的版本），不是它就不動。
    fn apply_ready(&self, only: Option<(&str, Option<&str>)>) -> Result<(), String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let app_root = self
            .effective_app_root()
            .ok_or("当前环境不支持独立更新网页端")?;
        if self
            .downloading
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .is_some()
        {
            return Err("网页端更新包正在下载".into());
        }
        let _deploy = self.deploy_lock(&app_root)?;
        let installed = self.installed_web(Some(&app_root));
        let active_channel = self.active_channel(&installed);
        let ready = self
            .ready_bundle(&installed, active_channel)
            .filter(|ready| {
                // 拿著部署鎖再看一次：選定之後被別處換過時只換上更新的，不降版。
                only.is_none_or(|(version, from)| {
                    ready.version == version
                        && (installed.version.as_deref() == from
                            || web_newer(version, installed.version.as_deref()))
                })
            })
            .ok_or("尚未下载可应用的网页端更新包")?;
        let _ = check_unpacked_web_dir(&ready.pending_dir)?;

        let web_client_dir = app_root.join("web-client");
        let releases_dir = web_client_dir.join("releases");
        fs::create_dir_all(&releases_dir)
            .map_err(|error| format!("建立网页端发布目录失败：{error}"))?;
        let previous_folder = read_web_current_folder(&web_client_dir);
        let folder = fresh_release_folder(&releases_dir, &folder_name(&ready.version));
        let target_dir = releases_dir.join(&folder);
        fs::rename(&ready.pending_dir, &target_dir)
            .map_err(|error| format!("移动网页端版本目录失败：{error}"))?;
        let _ = sync_dir(&releases_dir);
        if let Some(pending) = ready.pending_dir.parent() {
            let _ = sync_dir(pending);
        }

        replace_web_current_link(&web_client_dir, &folder)?;

        // 換下來的那一份記進回執，可以回退；回執對不上換版前的 current（部署腳本換過）時，之前記的不再沿用。
        let mut history = read_receipt(&web_client_dir)
            .filter(|receipt| {
                receipt.describes(previous_folder.as_deref(), installed.version.as_deref())
            })
            .map(|receipt| receipt.history_entries())
            .unwrap_or_default();
        if let Some(prev) = previous_folder.as_deref().filter(|prev| *prev != folder) {
            history.retain(|entry| entry.folder != prev);
            history.push(WebHistoryEntry {
                folder: prev.to_string(),
                version: installed.version.clone(),
                channel: installed
                    .channel
                    .map(|channel| channel.as_str().to_string()),
                repo: installed.repo.clone(),
            });
        }
        history.retain(|entry| {
            entry.folder != folder
                && plain_folder(&entry.folder)
                && releases_dir.join(&entry.folder).is_dir()
        });
        let excess = history.len().saturating_sub(MAX_HISTORY);
        history.drain(..excess);
        let keep: Vec<String> = history.iter().map(|entry| entry.folder.clone()).collect();
        let receipt = WebInstalledReceipt {
            version: ready.version.clone(),
            channel: ready
                .channel
                .or_else(|| Some(active_channel.as_str().into())),
            repo: ready.repo,
            folder: Some(folder.clone()),
            previous: keep.last().cloned(),
            history,
            installed_at: now_ms(),
        };
        if let Ok(bytes) = serde_json::to_vec_pretty(&receipt) {
            let _ = write_private_atomic(&web_client_dir, "installed.json", &bytes);
        }
        let _ = fs::remove_file(self.download_file());

        self.hosted_web.reload();
        let mut keep = keep;
        keep.extend(kept_for_core_rollback(&app_root, &folder));
        prune_web_releases(&releases_dir, &folder, &keep);
        crate::log_info!("已应用网页客户端版本 {}", ready.version);
        self.bump();
        Ok(())
    }

    /// 給「全部更新」看的現況：所選頻道、正在提供的那一份，以及檢查到的候選版（跟換上 `core` 之後比）。
    pub(super) fn view_for(&self, core: Option<&CoreSide>) -> WebView {
        let app_root = self.effective_app_root();
        let installed = self.installed_web(app_root.as_deref());
        let channel = self.active_channel(&installed);
        let checked = self.checked_for(channel, channel);
        let running = self.running_core();
        let core = core.unwrap_or(&running);
        WebView {
            managed: app_root.is_some(),
            channel,
            checked_at: checked.as_ref().map(|checked| checked.at),
            latest: checked.and_then(|checked| checked.latest).map(|latest| {
                let (offer, compat) = self.evaluate_candidate(&latest, &installed, channel, core);
                (latest, offer, compat)
            }),
            client_api_level: installed.client_api_level,
            version: installed.version,
        }
    }

    pub(super) fn busy(&self) -> bool {
        self.downloading
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .is_some()
    }

    pub(super) fn progress(&self) -> &Progress {
        &self.progress
    }

    /// 「全部更新」下載選定的那一份；相容照即將換上的 `core` 判斷。
    pub(super) async fn fetch_selected(
        &self,
        candidate: &WebCandidate,
        core: Option<&CoreSide>,
    ) -> Result<(), String> {
        let app_root = self
            .effective_app_root()
            .ok_or("当前环境不支持独立更新网页端")?;
        let channel = self.active_channel(&self.installed_web(Some(&app_root)));
        let running = self.running_core();
        self.begin_fetch(candidate)?;
        self.run_fetch(&app_root, candidate, channel, core.unwrap_or(&running))
            .await
    }

    /// 選定的那一份現在能不能換上：照正在執行的執行內核與現在提供的版本重新判斷。`from` 是選定時正在提供的版本：
    /// 之後被別處換過時只換上更新的，不降版。
    pub(super) fn selected_state(&self, candidate: &WebCandidate, from: Option<&str>) -> Selected {
        let installed = self.installed_web(self.effective_app_root().as_deref());
        let channel = self.active_channel(&installed);
        let (offer, compat) =
            self.evaluate_candidate(candidate, &installed, channel, &self.running_core());
        let version = candidate.release.version.as_str();
        let moved = installed.version.as_deref() != from;
        if !offer.newer || (moved && !web_newer(version, installed.version.as_deref())) {
            return Selected::Current(installed.version);
        }
        let display_min = candidate
            .release
            .min_core_version
            .as_deref()
            .or(candidate.release.min_core.as_deref());
        if let Some(reason) = compat_reason(compat, version, display_min) {
            return Selected::Blocked(reason);
        }
        match self.ready_bundle(&installed, channel) {
            Some(ready) if ready.version == version => Selected::Ready,
            _ => Selected::Missing,
        }
    }

    pub(super) fn apply_selected(&self, version: &str, from: Option<&str>) -> Result<(), String> {
        self.apply_ready(Some((version, from)))
    }

    /// 回執記著、還能回退過去的上一版：從最近的一版往回找第一份還在而且完整的（被刪掉或寫壞的跳過）。回執對不上
    /// 現在的 `current`（部署腳本換過）時沒有。
    fn rollback_target(
        &self,
        web_client_dir: &Path,
        installed: &InstalledWeb,
    ) -> Option<RollbackTarget> {
        let current = read_web_current_folder(web_client_dir);
        let receipt = read_receipt(web_client_dir)?;
        if !receipt.describes(current.as_deref(), installed.version.as_deref()) {
            return None;
        }
        let mut history = receipt.history_entries();
        while let Some(entry) = history.pop() {
            if !plain_folder(&entry.folder) || Some(entry.folder.as_str()) == current.as_deref() {
                continue;
            }
            let Ok(meta) =
                check_unpacked_web_dir(&web_client_dir.join("releases").join(&entry.folder))
            else {
                continue;
            };
            let compat = web_compat(
                meta.min_core_level,
                meta.client_api_level,
                meta.min_core.as_deref(),
                self.core_version().as_deref(),
            );
            let display_min = meta
                .min_core_version
                .as_deref()
                .or(meta.min_core.as_deref());
            let blocked = compat_reason(compat, &meta.version, display_min);
            return Some(RollbackTarget {
                entry,
                meta,
                rest: history,
                blocked,
            });
        }
        None
    }

    /// 回到上一版網頁端（`POST /system/web-update/rollback`）：把 `web-client/current` 換回回執記著的上一版，在記憶體內
    /// 熱切換、不重啟；再按一次回到更早的一版（最多記 [`MAX_HISTORY`] 版）。跟換版一樣拿著部署鎖。
    pub fn rollback(&self) -> Result<Value, String> {
        let _manual = self.gate.manual()?;
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let app_root = self
            .effective_app_root()
            .ok_or("当前环境不支持独立更新网页端")?;
        let _deploy = self.deploy_lock(&app_root)?;
        let web_client_dir = app_root.join("web-client");
        let installed = self.installed_web(Some(&app_root));
        let target = self
            .rollback_target(&web_client_dir, &installed)
            .ok_or("没有可以回退的上一版网页客户端")?;
        if let Some(reason) = target.blocked {
            return Err(reason);
        }
        replace_web_current_link(&web_client_dir, &target.entry.folder)?;
        let channel = target.entry.channel.clone().or_else(|| {
            infer_channel_from_version(Some(&target.meta.version)).map(|c| c.as_str().to_string())
        });
        let receipt = WebInstalledReceipt {
            version: target.meta.version.clone(),
            channel,
            repo: target.entry.repo.clone(),
            folder: Some(target.entry.folder.clone()),
            previous: target.rest.last().map(|entry| entry.folder.clone()),
            history: target.rest,
            installed_at: now_ms(),
        };
        if let Ok(bytes) = serde_json::to_vec_pretty(&receipt) {
            let _ = write_private_atomic(&web_client_dir, "installed.json", &bytes);
        }
        self.hosted_web.reload();
        crate::log_info!("已将网页客户端回退到 {}", target.meta.version);
        self.bump();
        Ok(self.status())
    }

    fn candidate_json(
        &self,
        candidate: &WebCandidate,
        installed: &InstalledWeb,
        channel: Channel,
    ) -> Value {
        let (offer, compat) =
            self.evaluate_candidate(candidate, installed, channel, &self.running_core());
        let (notes_zh, notes_en, recent_zh, recent_en) = format_bilingual_notes(
            &candidate.notes,
            installed.version.as_deref(),
            offer.channel_switch,
        );
        let eff_channel = if channel == Channel::Dev {
            Channel::Dev.as_str()
        } else {
            candidate.channel.as_str()
        };
        let display_min = candidate
            .release
            .min_core_version
            .as_deref()
            .or(candidate.release.min_core.as_deref());
        let compatible = compat == WebCompat::Ok;
        let blocked_reason = compat_reason(compat, &candidate.release.version, display_min);
        let mut value = json!({
            "version": candidate.release.version,
            "build": candidate.release.build,
            "channel": eff_channel,
            "sourceChannel": channel.as_str(),
            "size": candidate.release.bundle.size,
            "page": candidate.release.page,
            "publishedAt": candidate.published_at,
            // newer 為真才可以下載（`start_fetch` 照同一個判斷接受或拒絕）；channelSwitch 只在可以下載時為真，
            // 頁面據此寫「切换网页客户端至 …」與「下载并切换」。
            "newer": offer.newer,
            "channelSwitch": offer.channel_switch && offer.newer,
            "compatible": compatible,
            "compatibleWithCurrentCore": compatible,
            "blocked": !compatible,
            "blockedReason": blocked_reason,
            "restart": false,
            "minCore": display_min,
            "notes": notes_zh,
            "notesZh": notes_zh,
            "notesEn": notes_en,
            "releaseNotes": recent_zh,
            "releaseNotesZh": recent_zh,
            "releaseNotesEn": recent_en,
        });
        if let Some(level) = candidate.release.min_core_level {
            value["minCoreLevel"] = json!(level);
        }
        if let Some(min_ver) = &candidate.release.min_core_version {
            value["minCoreVersion"] = json!(min_ver);
        }
        if let Some(level) = candidate.client_api_level {
            value["clientApiLevel"] = json!(level);
        }
        if let Some(commit) = &candidate.commit {
            value["commit"] = json!(commit);
        }
        if let Some(tree) = &candidate.web_tree {
            value["webTree"] = json!(tree);
        }
        value
    }

    /// 完整 `WebUpdateStatus` JSON。
    pub fn status(&self) -> Value {
        let app_root = self.effective_app_root();
        let available = app_root.is_some();
        let reason = (!available).then(|| {
            if self.hosted_web.is_explicit_static() {
                "当前使用显式指定的静态网页目录，不支持在线独立更新网页端".to_string()
            } else if !cfg!(target_os = "linux") && !self.allow_non_linux {
                "桌面平台由本机 Tap Code 客户端按需托管网页端，无需独立更新".to_string()
            } else {
                "此环境未使用部署脚本安装，不支持从此处独立更新网页端".to_string()
            }
        });
        let installed = self.installed_web(app_root.as_deref());
        let channel = self.active_channel(&installed);
        let dev = self.dev_config();
        let checked = self.checked_for(channel, channel);
        let checking = self.checking.try_lock().is_err();

        let running = self
            .downloading
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        let ready = if running.is_none() {
            self.ready_bundle(&installed, channel)
        } else {
            None
        };
        let ready_version = ready.as_ref().map(|r| r.version.clone());
        let failed = self
            .download_record()
            .filter(|record| record.error.is_some() && self.record_matches(record, channel));
        let download = if let Some(version) = running {
            json!({
                "state": "running",
                "version": version,
                "received": self.progress.received.load(AtomicOrdering::Relaxed),
                "total": self.progress.total.load(AtomicOrdering::Relaxed),
                "restart": false,
            })
        } else if let Some(ref ready_bundle) = ready {
            json!({
                "state": "ready",
                "version": ready_bundle.version,
                "web": ready_bundle.version,
                "readyVersion": ready_bundle.version,
                "restart": false,
            })
        } else if let Some(WebDownloadRecord {
            version,
            at,
            error: Some(error),
            ..
        }) = failed
        {
            json!({
                "state": "failed",
                "version": version,
                "error": error,
                "at": at,
                "restart": false,
            })
        } else {
            json!({
                "state": "idle",
                "restart": false,
            })
        };

        let mut channels_map = serde_json::Map::new();
        for ch in [Channel::Stable, Channel::Preview, Channel::Dev] {
            if ch == Channel::Dev && !dev.is_enabled() {
                continue;
            }
            if let Some(ch_checked) = self.checked_for(ch, channel) {
                channels_map.insert(
                    ch.as_str().into(),
                    json!({
                        "channel": ch.as_str(),
                        "checkedAt": ch_checked.at,
                        "error": ch_checked.error,
                        "latest": ch_checked
                            .latest
                            .as_ref()
                            .map(|cand| self.candidate_json(cand, &installed, ch)),
                    }),
                );
            }
        }

        // 可以回退的上一版：沒有時是 null（頁面不顯示「回退到上一版」）。
        let rollback = app_root
            .as_deref()
            .and_then(|root| self.rollback_target(&root.join("web-client"), &installed))
            .map(|target| {
                let channel = target.entry.channel.clone().or_else(|| {
                    infer_channel_from_version(Some(&target.meta.version))
                        .map(|c| c.as_str().to_string())
                });
                json!({
                    "version": target.meta.version,
                    "build": target.meta.build,
                    "channel": channel,
                    "compatible": target.blocked.is_none(),
                    "blockedReason": target.blocked,
                })
            });

        let mounted_bundle = self.hosted_web.active();
        let web_mode = self.hosted_web.web_mode(available);
        json!({
            "available": available,
            "reason": reason,
            "mode": web_mode,
            "webMode": web_mode,
            "channel": channel.as_str(),
            "dev": {
                "enabled": dev.is_enabled(),
                "repo": dev.repo,
                "hasToken": !dev.token.is_empty(),
            },
            "channels": Value::Object(channels_map),
            "installed": {
                "version": installed.version,
                "webVersion": installed.version,
                "build": installed.build,
                "channel": installed.channel.map(Channel::as_str),
                "commit": installed.commit,
                "webTree": installed.web_tree,
                "minCore": installed.min_core_version.as_deref().or(installed.min_core.as_deref()),
                "minCoreLevel": installed.min_core_level,
                "minCoreVersion": installed.min_core_version,
                "clientApiLevel": installed.client_api_level,
                "deployedAt": installed.installed_at,
                "legacyFallback": installed.legacy_fallback,
                "mounted": mounted_bundle.is_some(),
            },
            "check": {
                "checkedAt": checked.as_ref().map(|c| c.at),
                "error": checked.as_ref().and_then(|c| c.error.clone()),
                "checking": checking,
            },
            "latest": checked
                .as_ref()
                .and_then(|c| c.latest.as_ref())
                .map(|cand| self.candidate_json(cand, &installed, channel)),
            "readyVersion": ready_version,
            "download": download,
            "rollback": rollback,
        })
    }
}

/// 網頁端的現況（見 [`WebUpdater::view_for`]）。
pub(super) struct WebView {
    /// 由後端單獨更新（Linux 部署）；macOS、Windows 的網頁端隨桌面用戶端提供
    pub(super) managed: bool,
    pub(super) channel: Channel,
    pub(super) checked_at: Option<u64>,
    pub(super) latest: Option<(WebCandidate, WebOffer, WebCompat)>,
    pub(super) version: Option<String>,
    pub(super) client_api_level: Option<u32>,
}

/// 選定的網頁端現在的狀態（見 [`WebUpdater::selected_state`]）。
#[derive(Debug, PartialEq)]
pub(super) enum Selected {
    /// 正在提供的已經是這一份或更新的（帶正在提供的版本）
    Current(Option<String>),
    /// 正在執行的執行內核配不上（帶原因）
    Blocked(String),
    /// 還沒有下載好
    Missing,
    Ready,
}

/// 可以回退過去的一版（見 [`WebUpdater::rollback_target`]）。
struct RollbackTarget {
    entry: WebHistoryEntry,
    meta: WebMeta,
    /// 回退之後還記著的更早的版本
    rest: Vec<WebHistoryEntry>,
    /// 不能回退的原因（跟目前的執行內核不相容）
    blocked: Option<String>,
}

/// 算一個檔的 sha256（測試用）。
#[cfg(test)]
fn sha256_hex(bytes: &[u8]) -> String {
    use sha2::Digest;
    format!("{:x}", sha2::Sha256::digest(bytes))
}

#[cfg(test)]
mod tests {
    use super::*;
    use flate2::{write::GzEncoder, Compression};

    /// 測試用的 tar 項目。
    enum Item<'a> {
        File(&'a str, &'a [u8]),
        Dir(&'a str),
        /// 任意種類（符號連結、裝置檔……），`link` 是連到哪裡
        Other(&'a str, u8, &'a str),
        /// 只寫標頭、宣稱的大小（不帶資料），看超過上限時是不是在寫檔之前就擋掉
        Huge(&'a str, u64),
        /// GNU 長檔名
        Long(&'a str, &'a [u8]),
        /// PAX 的 path
        Pax(&'a str, &'a [u8]),
        /// PAX 的任意紀錄（後面接一般的檔）
        PaxRecord(&'a str, &'a str, &'a [u8]),
    }

    fn header(name: &[u8], size: u64, kind: u8, link: &str) -> [u8; 512] {
        let mut block = [0u8; 512];
        block[..name.len().min(100)].copy_from_slice(&name[..name.len().min(100)]);
        block[100..108].copy_from_slice(b"0000644\0");
        block[108..116].copy_from_slice(b"0000000\0");
        block[116..124].copy_from_slice(b"0000000\0");
        block[124..136].copy_from_slice(format!("{size:011o}\0").as_bytes());
        block[136..148].copy_from_slice(b"00000000000\0");
        block[156] = kind;
        block[157..157 + link.len()].copy_from_slice(link.as_bytes());
        block[257..263].copy_from_slice(b"ustar\0");
        block[263..265].copy_from_slice(b"00");
        block[148..156].copy_from_slice(b"        ");
        let sum: u64 = block.iter().map(|byte| u64::from(*byte)).sum();
        block[148..156].copy_from_slice(format!("{sum:06o}\0 ").as_bytes());
        block
    }

    fn data(out: &mut Vec<u8>, bytes: &[u8]) {
        out.extend_from_slice(bytes);
        out.resize(out.len().div_ceil(512) * 512, 0);
    }

    fn pax(key: &str, value: &[u8]) -> Vec<u8> {
        // 長度包含自己的位數：先猜位數再修正。
        let body = 1 + key.len() + 1 + value.len() + 1;
        let mut length = body + 1;
        while length != body + length.to_string().len() {
            length = body + length.to_string().len();
        }
        let mut record = format!("{length} {key}=").into_bytes();
        record.extend_from_slice(value);
        record.push(b'\n');
        record
    }

    fn tar_gz(items: &[Item<'_>]) -> Vec<u8> {
        let mut out = Vec::new();
        for item in items {
            match item {
                Item::File(name, bytes) => {
                    out.extend_from_slice(&header(name.as_bytes(), bytes.len() as u64, b'0', ""));
                    data(&mut out, bytes);
                }
                Item::Dir(name) => out.extend_from_slice(&header(name.as_bytes(), 0, b'5', "")),
                Item::Other(name, kind, link) => {
                    out.extend_from_slice(&header(name.as_bytes(), 0, *kind, link))
                }
                Item::Huge(name, size) => {
                    out.extend_from_slice(&header(name.as_bytes(), *size, b'0', ""))
                }
                Item::Long(name, bytes) => {
                    let mut long = name.as_bytes().to_vec();
                    long.push(0);
                    out.extend_from_slice(&header(b"././@LongLink", long.len() as u64, b'L', ""));
                    data(&mut out, &long);
                    out.extend_from_slice(&header(b"short", bytes.len() as u64, b'0', ""));
                    data(&mut out, bytes);
                }
                Item::Pax(name, bytes) => {
                    let record = pax("path", name.as_bytes());
                    out.extend_from_slice(&header(b"PaxHeader", record.len() as u64, b'x', ""));
                    data(&mut out, &record);
                    out.extend_from_slice(&header(b"short", bytes.len() as u64, b'0', ""));
                    data(&mut out, bytes);
                }
                Item::PaxRecord(key, name, bytes) => {
                    let record = pax(key, b"1");
                    out.extend_from_slice(&header(b"PaxHeader", record.len() as u64, b'x', ""));
                    data(&mut out, &record);
                    out.extend_from_slice(&header(name.as_bytes(), bytes.len() as u64, b'0', ""));
                    data(&mut out, bytes);
                }
            }
        }
        out.extend_from_slice(&[0u8; 1024]);
        let mut encoder = GzEncoder::new(Vec::new(), Compression::fast());
        encoder.write_all(&out).unwrap();
        encoder.finish().unwrap()
    }

    const RELEASE: &[u8] =
        br#"{"version":"pre-0.1.4","build":812,"commit":"c1","webTree":"w4","minCore":"pre-0.0.38"}"#;

    /// 一份正常的網頁版的包。
    fn good() -> Vec<Item<'static>> {
        vec![
            Item::Dir("tap-code-web/"),
            Item::Dir("tap-code-web/app-web/"),
            Item::File("tap-code-web/app-web/index.html", b"<html>pre-0.1.4</html>"),
            Item::File(
                "tap-code-web/app-web/version.json",
                br#"{"app_name":"tap","version":"0.1.4","build_number":"812"}"#,
            ),
            Item::File("tap-code-web/bridge/tap-bridge.js", b"/* bridge */"),
            Item::Dir("tap-code-web/plugins/"),
            Item::File("tap-code-web/plugins/default/lang/plugin.json", b"{}"),
            Item::File("tap-code-web/themes/default/ink/theme.json", b"{}"),
            Item::File("tap-code-web/web-release.json", RELEASE),
        ]
    }

    fn expected() -> WebMeta {
        WebMeta::parse(br#"{"version":"pre-0.1.4","build":"812","minCore":"pre-0.0.38"}"#).unwrap()
    }

    fn unpack(items: &[Item<'_>], limits: Limits) -> (tempfile::TempDir, Result<(), String>) {
        let work = tempfile::tempdir().unwrap();
        let archive = work.path().join("web.tar.gz");
        fs::write(&archive, tar_gz(items)).unwrap();
        let out = work.path().join("out");
        fs::create_dir(&out).unwrap();
        let result = unpack_web(&archive, &out, limits);
        (work, result)
    }

    #[test]
    fn a_well_formed_web_bundle_unpacks_and_matches_its_release() {
        let (work, result) = unpack(&good(), LIMITS);
        result.unwrap();
        let dir = work.path().join("out").join(ROOT);
        let meta = check_web(&dir, &expected()).unwrap();
        assert_eq!(meta.web_tree.as_deref(), Some("w4"));
        assert_eq!(meta.commit.as_deref(), Some("c1"));
        assert_eq!(
            fs::read_to_string(dir.join("app-web/index.html")).unwrap(),
            "<html>pre-0.1.4</html>"
        );
        // 只當靜態檔：不帶執行權限。
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(dir.join("bridge/tap-bridge.js"))
                .unwrap()
                .permissions()
                .mode();
            assert_eq!(mode & 0o111, 0);
        }
    }

    #[test]
    fn long_names_from_gnu_and_pax_headers_are_read() {
        let long = format!("tap-code-web/app-web/assets/{}/main.js", "a".repeat(120));
        let pax_name = format!("tap-code-web/app-web/canvaskit/{}.wasm", "b".repeat(110));
        let mut items = good();
        items.push(Item::Long(&long, b"gnu"));
        items.push(Item::Pax(&pax_name, b"pax"));
        let (work, result) = unpack(&items, LIMITS);
        result.unwrap();
        let out = work.path().join("out");
        assert_eq!(fs::read(out.join(&long)).unwrap(), b"gnu");
        assert_eq!(fs::read(out.join(&pax_name)).unwrap(), b"pax");
        // GNU 長檔名的那一項本身的短名稱沒有被寫出來。
        assert!(!out.join("short").exists());
    }

    fn refused(items: Vec<Item<'_>>, limits: Limits, reason: &str) {
        let (work, result) = unpack(&items, limits);
        let error = result.expect_err(reason);
        assert!(error.contains(reason), "{error}");
        // 擋在寫出去之前：上一層的資料夾裡沒有多出別的東西。
        let names: Vec<String> = fs::read_dir(work.path())
            .unwrap()
            .flatten()
            .map(|entry| entry.file_name().to_string_lossy().into_owned())
            .collect();
        assert_eq!(names.len(), 2, "{names:?}");
    }

    fn with(extra: Item<'static>) -> Vec<Item<'static>> {
        let mut items = good();
        items.insert(3, extra);
        items
    }

    #[test]
    fn dangerous_entries_reject_the_whole_bundle() {
        refused(
            with(Item::File("tap-code-web/../escape", b"x")),
            LIMITS,
            "含有 ..",
        );
        refused(
            with(Item::File("tap-code-web/app-web/../../escape", b"x")),
            LIMITS,
            "含有 ..",
        );
        refused(with(Item::File("/etc/escape", b"x")), LIMITS, "绝对路径");
        refused(
            with(Item::File("tap-code-web\\app-web\\x", b"x")),
            LIMITS,
            "反斜线",
        );
        refused(
            with(Item::File("tap-code-web/app-web/C:x", b"x")),
            LIMITS,
            "路径不规范",
        );
        refused(
            with(Item::File("tap-code-web/app-web/nul.txt", b"x")),
            LIMITS,
            "路径不规范",
        );
        refused(
            with(Item::Other(
                "tap-code-web/app-web/link",
                b'2',
                "/etc/passwd",
            )),
            LIMITS,
            "符号链接",
        );
        refused(
            with(Item::Other(
                "tap-code-web/app-web/hard",
                b'1',
                "tap-code-web/web-release.json",
            )),
            LIMITS,
            "硬链接",
        );
        refused(
            with(Item::Other("tap-code-web/app-web/tty", b'3', "")),
            LIMITS,
            "设备文件",
        );
        refused(
            with(Item::Other("tap-code-web/app-web/disk", b'4', "")),
            LIMITS,
            "设备文件",
        );
        refused(
            with(Item::Other("tap-code-web/app-web/fifo", b'6', "")),
            LIMITS,
            "管道文件",
        );
        // 長檔名、PAX 的路徑一樣要看。
        refused(
            with(Item::Long("tap-code-web/app-web/../../escape", b"x")),
            LIMITS,
            "含有 ..",
        );
        refused(with(Item::Pax("/tmp/escape", b"x")), LIMITS, "绝对路径");
        refused(
            with(Item::PaxRecord(
                "GNU.sparse.major",
                "tap-code-web/app-web/sparse",
                b"x",
            )),
            LIMITS,
            "稀疏文件",
        );
        refused(
            with(Item::PaxRecord(
                "linkpath",
                "tap-code-web/app-web/link",
                b"x",
            )),
            LIMITS,
            "含有链接",
        );
    }

    #[test]
    fn only_the_accepted_parts_may_be_in_the_bundle() {
        // 部署腳本、執行檔與自己做的插件都不在網頁版的包裡。
        refused(
            with(Item::File("tap-code-web/tap-code", b"#!/bin/sh")),
            LIMITS,
            "不接受",
        );
        refused(
            with(Item::File("tap-code-web/tap-code-server", b"x")),
            LIMITS,
            "不接受",
        );
        refused(
            with(Item::File(
                "tap-code-web/plugins/custom/evil/plugin.json",
                b"{}",
            )),
            LIMITS,
            "不接受",
        );
        refused(
            with(Item::File("other/app-web/index.html", b"x")),
            LIMITS,
            "不在 tap-code-web/",
        );
        refused(
            with(Item::File("tap-code-web/app-web", b"x")),
            LIMITS,
            "不接受",
        );
        // 同一個檔出現兩次：不讓後面的蓋掉前面看過的。
        refused(
            with(Item::File("tap-code-web/app-web/index.html", b"again")),
            LIMITS,
            "两次",
        );
    }

    #[test]
    fn bundles_over_the_limits_are_refused_before_writing() {
        // 宣稱的大小超過上限：還沒讀資料就擋掉。
        refused(
            with(Item::Huge("tap-code-web/app-web/big.bin", LIMITS.bytes + 1)),
            LIMITS,
            "上限",
        );
        // 加起來超過上限。
        let small = Limits {
            bytes: 64,
            entries: LIMITS.entries,
        };
        refused(good(), small, "上限");
        // 項數超過上限。
        let few = Limits {
            bytes: LIMITS.bytes,
            entries: 3,
        };
        refused(good(), few, "项的上限");
    }

    #[test]
    fn gnu_long_names_and_pax_headers_count_toward_the_limits() {
        // 正常的包加一個 PAX 項目（標頭一項、檔案一項）：標頭也算進項數。
        let entries = good().len();
        let pax_name = format!("tap-code-web/app-web/canvaskit/{}.wasm", "b".repeat(110));
        let mut items = good();
        items.push(Item::Pax(&pax_name, b"pax"));
        let fits = Limits {
            bytes: LIMITS.bytes,
            entries: entries + 2,
        };
        unpack(&items, fits).1.unwrap();
        let tight = Limits {
            bytes: LIMITS.bytes,
            entries: entries + 1,
        };
        refused(items, tight, "项的上限");
        // GNU 長檔名的內容也算進大小。
        let file_bytes: u64 = good()
            .iter()
            .map(|item| match item {
                Item::File(_, bytes) => bytes.len() as u64,
                _ => 0,
            })
            .sum();
        let long = format!("tap-code-web/app-web/assets/{}/main.js", "a".repeat(120));
        let mut items = good();
        items.push(Item::Long(&long, b"gnu"));
        let header_bytes = long.len() as u64 + 1;
        let fits = Limits {
            bytes: file_bytes + 3 + header_bytes,
            entries: LIMITS.entries,
        };
        unpack(&items, fits).1.unwrap();
        let tight = Limits {
            bytes: file_bytes + 3 + header_bytes - 1,
            entries: LIMITS.entries,
        };
        refused(items, tight, "上限");
    }

    #[test]
    fn empty_key_files_left_by_a_forced_reboot_are_caught() {
        let (work, result) = unpack(&good(), LIMITS);
        result.unwrap();
        let dir = work.path().join("out").join(ROOT);
        check_unpacked_web_dir(&dir).unwrap();
        // index.html、version.json 是 0 位元組：兩種檢查都不放行。
        fs::write(dir.join("app-web/index.html"), b"").unwrap();
        assert!(check_unpacked_web_dir(&dir)
            .unwrap_err()
            .contains("index.html"));
        assert!(check_web(&dir, &expected()).unwrap_err().contains("空文件"));
        fs::write(dir.join("app-web/index.html"), b"<html></html>").unwrap();
        // 有 main.dart.wasm、main.dart.js 時一樣不能是空的；沒有時不要求（另一種建置）。
        fs::write(dir.join("app-web/main.dart.wasm"), b"").unwrap();
        assert!(check_unpacked_web_dir(&dir)
            .unwrap_err()
            .contains("main.dart.wasm"));
        fs::write(dir.join("app-web/main.dart.wasm"), b"\0asm").unwrap();
        check_unpacked_web_dir(&dir).unwrap();
        fs::write(dir.join("app-web/version.json"), b"").unwrap();
        assert!(check_unpacked_web_dir(&dir)
            .unwrap_err()
            .contains("version.json"));
    }

    #[test]
    fn a_reinstalled_version_goes_into_a_new_folder() {
        let dir = tempfile::tempdir().unwrap();
        assert_eq!(fresh_release_folder(dir.path(), "pre-0.1.5"), "pre-0.1.5");
        fs::create_dir(dir.path().join("pre-0.1.5")).unwrap();
        assert_eq!(fresh_release_folder(dir.path(), "pre-0.1.5"), "pre-0.1.5_2");
        fs::create_dir(dir.path().join("pre-0.1.5_2")).unwrap();
        assert_eq!(fresh_release_folder(dir.path(), "pre-0.1.5"), "pre-0.1.5_3");
    }

    #[cfg(unix)]
    #[test]
    fn the_deploy_lock_is_exclusive_and_refuses_links() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("tap-code-deploy.lock");
        let held = acquire_deploy_lock(&path, std::time::Duration::from_millis(50)).unwrap();
        // 部署腳本（flock）拿著鎖時等不到：說明另一項部署正在進行。
        let error = match acquire_deploy_lock(&path, std::time::Duration::from_millis(150)) {
            Ok(_) => panic!("the deploy lock was taken twice"),
            Err(error) => error,
        };
        assert!(error.contains("另一项部署"), "{error}");
        drop(held);
        drop(acquire_deploy_lock(&path, std::time::Duration::from_millis(50)).unwrap());
        // 鎖的位置是符號連結時不接受（跟部署腳本一樣）。
        let link = dir.path().join("linked-deploy.lock");
        std::os::unix::fs::symlink(&path, &link).unwrap();
        assert!(acquire_deploy_lock(&link, std::time::Duration::from_millis(50)).is_err());
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(
            fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o600
        );
    }

    #[test]
    fn a_corrupted_header_is_refused() {
        let mut bytes = Vec::new();
        let mut block = header(b"tap-code-web/app-web/index.html", 1, b'0', "");
        block[0] = b'x';
        bytes.extend_from_slice(&block);
        data(&mut bytes, b"x");
        bytes.extend_from_slice(&[0u8; 1024]);
        let mut encoder = GzEncoder::new(Vec::new(), Compression::fast());
        encoder.write_all(&bytes).unwrap();
        let work = tempfile::tempdir().unwrap();
        let archive = work.path().join("bad.tar.gz");
        fs::write(&archive, encoder.finish().unwrap()).unwrap();
        let out = work.path().join("out");
        fs::create_dir(&out).unwrap();
        let error = unpack_web(&archive, &out, LIMITS).unwrap_err();
        assert!(error.contains("校验和"), "{error}");
        // 不是 gzip 的也不收。
        fs::write(&archive, b"not a gzip").unwrap();
        assert!(unpack_web(&archive, &out, LIMITS).is_err());
    }

    #[test]
    fn the_unpacked_web_must_match_the_release_information() {
        let (work, result) = unpack(&good(), LIMITS);
        result.unwrap();
        let dir = work.path().join("out").join(ROOT);
        let mut other = expected();
        other.version = "pre-0.1.5".into();
        assert!(check_web(&dir, &other).unwrap_err().contains("版本对不上"));
        let mut other = expected();
        other.min_core = Some("pre-0.0.39".into());
        assert!(check_web(&dir, &other)
            .unwrap_err()
            .contains("执行内核版本"));
        let mut other = expected();
        other.build = Some("813".into());
        assert!(check_web(&dir, &other).unwrap_err().contains("建置号"));
        // Flutter 的 version.json 寫的建置號也要一樣。
        fs::write(
            dir.join("app-web/version.json"),
            br#"{"build_number":"811"}"#,
        )
        .unwrap();
        assert!(check_web(&dir, &expected())
            .unwrap_err()
            .contains("version.json"));
        fs::write(dir.join("app-web/version.json"), br#"{"build_number":812}"#).unwrap();
        check_web(&dir, &expected()).unwrap();
        fs::remove_file(dir.join("app-web/index.html")).unwrap();
        assert!(check_web(&dir, &expected())
            .unwrap_err()
            .contains("index.html"));
    }

    #[test]
    fn a_newer_web_needs_a_new_enough_core() {
        // 新格式一律比切換之前的整數建置號新；同一個 cc 的本機建置算同一版。
        assert!(web_newer("pre-0.1.4", Some("812")));
        assert!(web_newer("pre-0.1.4", None));
        assert!(web_newer("pre-0.1.4", Some("pre-0.1.3")));
        assert!(!web_newer("pre-0.1.4", Some("pre-0.1.4")));
        assert!(!web_newer("pre-0.1.4", Some("pre-0.1.4-local.2")));
        assert!(!web_newer("pre-0.1.3", Some("pre-0.1.4")));
        assert!(web_newer("0.2", Some("pre-0.1.9")));
        // 執行內核：舊格式（橋接版）一律不夠新；本機建置照它的 cc 算。
        assert!(core_satisfies("pre-0.0.38", Some("pre-0.0.38")));
        assert!(core_satisfies("pre-0.0.38", Some("pre-0.0.40")));
        assert!(core_satisfies("pre-0.0.38", Some("pre-0.0.38-local.3")));
        assert!(core_satisfies("pre-0.0.38", Some("0.1")));
        assert!(!core_satisfies("pre-0.0.38", Some("pre-0.0.37")));
        assert!(!core_satisfies("pre-0.0.38", Some("0.1.0-preview.530")));
        assert!(!core_satisfies("pre-0.0.38", None));
        assert!(!core_satisfies("看不懂", Some("pre-0.0.40")));
        assert_eq!(
            blocked_message("pre-0.1.5", "pre-0.0.40"),
            "网页客户端 pre-0.1.5 需要执行内核 pre-0.0.40 或更新版本，请先更新执行内核"
        );
    }

    #[test]
    fn the_release_information_reads_numbers_and_strings() {
        let meta = WebMeta::parse(br#"{"version":"pre-0.1.4","build":812}"#).unwrap();
        assert_eq!(meta.build.as_deref(), Some("812"));
        let meta = WebMeta::parse(br#"{"version":"pre-0.1.4","build":"812"}"#).unwrap();
        assert_eq!(meta.build.as_deref(), Some("812"));
        assert_eq!(sha256_hex(b"").len(), 64);
    }

    #[test]
    fn web_compat_checks_both_directions_and_never_relaxes_for_channel_switches() {
        use crate::compat::{CORE_API_LEVEL, MIN_CLIENT_LEVEL};
        // 有 minCoreLevel 時照整數等級比，不因跨倉的字串 minCore 不同而誤擋。
        assert_eq!(
            web_compat(
                Some(CORE_API_LEVEL),
                Some(MIN_CLIENT_LEVEL),
                Some("pre-9.9.9"),
                Some("pre-0.0.1")
            ),
            WebCompat::Ok
        );
        assert_eq!(
            web_compat(
                Some(CORE_API_LEVEL + 1),
                Some(MIN_CLIENT_LEVEL),
                Some("pre-0.0.1"),
                Some("pre-9.9.9")
            ),
            WebCompat::CoreTooOld
        );
        // 另一個方向：網頁端的用戶端等級低於本執行內核要求的最低等級。
        assert_eq!(
            web_compat(Some(CORE_API_LEVEL), Some(MIN_CLIENT_LEVEL - 1), None, None),
            WebCompat::ClientTooOld
        );
        // 沒有 clientApiLevel 的舊發佈算第 1 級。
        assert_eq!(
            web_compat(Some(CORE_API_LEVEL), None, None, None),
            if MIN_CLIENT_LEVEL <= 1 {
                WebCompat::Ok
            } else {
                WebCompat::ClientTooOld
            }
        );
        // 沒有 minCoreLevel 的舊發佈照 minCore 與執行內核版本比；看不出執行內核版本時保守處理，不放行。
        assert_eq!(
            web_compat(None, None, Some("pre-0.0.5"), Some("pre-0.0.5")),
            WebCompat::Ok
        );
        assert_eq!(
            web_compat(None, None, Some("pre-0.0.9"), Some("pre-0.0.5")),
            WebCompat::CoreTooOld
        );
        assert_eq!(
            web_compat(None, None, Some("pre-0.0.5"), None),
            WebCompat::CoreTooOld
        );
        assert_eq!(
            web_compat(None, None, Some("pre-0.0.5"), Some("0.1.0-preview.530")),
            WebCompat::CoreTooOld
        );
        assert_eq!(
            web_compat(None, None, None, Some("pre-0.0.5")),
            WebCompat::CoreTooOld
        );
        assert!(client_too_old_message("pre-0.0.1").contains("pre-0.0.1"));
    }

    fn installed(version: &str, channel: Option<Channel>, repo: Option<&str>) -> InstalledWeb {
        InstalledWeb {
            version: Some(version.into()),
            build: Some("1".into()),
            channel,
            repo: repo.map(String::from),
            web_tree: Some(format!("tree-{version}")),
            ..InstalledWeb::default()
        }
    }

    #[test]
    fn channel_switches_follow_the_selected_line_not_the_candidate_channel() {
        let private = "private/tap";
        // 預覽版頻道裝著正式版 0.3，清單的最新一版也是正式版 0.3：同一頻道，不算切換、沒有可下載的。
        let stable_in_preview = installed("0.3", Some(Channel::Preview), Some(PUBLIC_REPO));
        let offer = offer_for(
            &stable_in_preview,
            Channel::Preview,
            "0.3",
            Some("tree-0.3"),
            Some("1"),
            PUBLIC_REPO,
        );
        assert_eq!(
            offer,
            WebOffer {
                newer: false,
                channel_switch: false
            }
        );
        // 預覽版頻道有更新的預覽版：照常是新版，不是切換。
        let offer = offer_for(
            &stable_in_preview,
            Channel::Preview,
            "pre-0.3.1",
            None,
            Some("2"),
            PUBLIC_REPO,
        );
        assert_eq!(
            offer,
            WebOffer {
                newer: true,
                channel_switch: false
            }
        );
        // 從預覽版換到正式版頻道：裝著的預覽版不在正式版這條線上，提供版本號較小的正式版。
        let preview = installed("pre-0.3.2", Some(Channel::Preview), Some(PUBLIC_REPO));
        let offer = offer_for(
            &preview,
            Channel::Stable,
            "0.3",
            Some("tree-0.3"),
            Some("1"),
            PUBLIC_REPO,
        );
        assert_eq!(
            offer,
            WebOffer {
                newer: true,
                channel_switch: true
            }
        );
        // 開發版私有倉裝著的，換回預覽版頻道：倉庫不同，即使版本字串相同、內容不同也提供。
        let from_private = installed("pre-0.1.5", Some(Channel::Dev), Some(private));
        let offer = offer_for(
            &from_private,
            Channel::Preview,
            "pre-0.1.5",
            Some("tree-public"),
            Some("1"),
            PUBLIC_REPO,
        );
        assert_eq!(
            offer,
            WebOffer {
                newer: true,
                channel_switch: true
            }
        );
        // 公開倉換到開發版的私有倉：同一個版本字串、不同的內容也提供；同一份內容（同一個倉庫）不提供。
        let public = installed("pre-0.1.5", Some(Channel::Preview), Some(PUBLIC_REPO));
        let offer = offer_for(
            &public,
            Channel::Dev,
            "pre-0.1.5",
            Some("tree-private"),
            Some("1"),
            private,
        );
        assert_eq!(
            offer,
            WebOffer {
                newer: true,
                channel_switch: true
            }
        );
        let same = installed("pre-0.1.5", Some(Channel::Dev), Some(private));
        let offer = offer_for(
            &same,
            Channel::Dev,
            "pre-0.1.5",
            Some("tree-pre-0.1.5"),
            Some("1"),
            private,
        );
        assert_eq!(
            offer,
            WebOffer {
                newer: false,
                channel_switch: false
            }
        );
        // 沒有回執（部署腳本裝的）：照版本號判斷；開發版（dev-）換到預覽版頻道算切換。
        let script_dev = installed("dev-0.0.2", Some(Channel::Dev), None);
        let offer = offer_for(
            &script_dev,
            Channel::Preview,
            "pre-0.1.5",
            None,
            None,
            PUBLIC_REPO,
        );
        assert_eq!(
            offer,
            WebOffer {
                newer: true,
                channel_switch: true
            }
        );
        let script_preview = installed("pre-0.1.5", Some(Channel::Preview), None);
        let offer = offer_for(
            &script_preview,
            Channel::Preview,
            "pre-0.1.5",
            Some("tree-pre-0.1.5"),
            None,
            PUBLIC_REPO,
        );
        assert_eq!(
            offer,
            WebOffer {
                newer: false,
                channel_switch: false
            }
        );
        // 切換格式之前的整數建置號：新格式一律比它新，不寫成切換。
        let legacy = installed("812", None, None);
        let offer = offer_for(&legacy, Channel::Stable, "0.3", None, None, PUBLIC_REPO);
        assert_eq!(
            offer,
            WebOffer {
                newer: true,
                channel_switch: false
            }
        );
    }

    #[test]
    fn prune_web_releases_keeps_current_previous_and_three_most_recent() {
        let dir = tempfile::tempdir().unwrap();
        let releases = dir.path().join("releases");
        fs::create_dir_all(&releases).unwrap();
        for name in [
            "pre-0.1.1",
            "pre-0.1.2",
            "pre-0.1.3",
            "pre-0.1.4",
            "pre-0.1.5",
            "pre-0.1.6",
            "pre-0.1.7",
            ".replaced-old",
        ] {
            fs::create_dir_all(releases.join(name)).unwrap();
        }
        prune_web_releases(&releases, "pre-0.1.7", &["pre-0.1.1".to_string()]);
        let mut kept: Vec<String> = fs::read_dir(&releases)
            .unwrap()
            .flatten()
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .collect();
        kept.sort();
        // current（pre-0.1.7）+ previous（pre-0.1.1）+ 其餘最新 3 個，共 5 個，且 .replaced-old 被清除。
        assert_eq!(kept.len(), 5, "{kept:?}");
        assert!(kept.contains(&"pre-0.1.7".to_string()));
        assert!(kept.contains(&"pre-0.1.1".to_string()));
        assert!(!kept.iter().any(|n| n.starts_with(".replaced-")));
    }

    /// 執行內核還能回退到舊版時，舊版提供得了的網頁版即使很久沒用也留著一份；舊的執行內核清掉之後就不再多留。
    #[test]
    fn prune_web_releases_keeps_one_that_fits_an_older_core() {
        let root = tempfile::tempdir().unwrap();
        let app = root.path();
        let releases = app.join("web-client/releases");
        let web = |name: &str, level: u32, day: u64| {
            let dir = releases.join(name);
            for part in ["app-web", "bridge", "plugins/default", "themes/default"] {
                fs::create_dir_all(dir.join(part)).unwrap();
            }
            fs::write(dir.join("app-web/index.html"), "<html></html>").unwrap();
            fs::write(dir.join("app-web/version.json"), "{}").unwrap();
            fs::write(
                dir.join(META),
                json!({"version": name, "minCore": "pre-0.0.1", "minCoreLevel": level}).to_string(),
            )
            .unwrap();
            fs::File::open(&dir)
                .unwrap()
                .set_modified(std::time::UNIX_EPOCH + std::time::Duration::from_secs(day * 86_400))
                .unwrap();
        };
        for (name, level) in [("pre-0.0.4", 1), ("pre-0.0.5", 2)] {
            let core = app.join("releases").join(name);
            fs::create_dir_all(&core).unwrap();
            fs::write(
                core.join("release.json"),
                json!({"version": name, "coreApiLevel": level}).to_string(),
            )
            .unwrap();
        }
        web("pre-0.1.1", 1, 1);
        web("pre-0.1.2", 1, 2);
        for day in 3..9 {
            web(&format!("pre-0.1.{day}"), 2, day);
        }
        let kept = kept_for_core_rollback(app, "pre-0.1.8");
        assert_eq!(kept, ["pre-0.1.2"]);
        prune_web_releases(&releases, "pre-0.1.8", &kept);
        let mut left: Vec<String> = fs::read_dir(&releases)
            .unwrap()
            .flatten()
            .map(|entry| entry.file_name().to_string_lossy().into_owned())
            .collect();
        left.sort();
        assert_eq!(
            left,
            [
                "pre-0.1.2",
                "pre-0.1.5",
                "pre-0.1.6",
                "pre-0.1.7",
                "pre-0.1.8"
            ]
        );
        // 正在提供的那一份舊執行內核也能用，或舊的執行內核已經清掉：不另外留。
        assert!(kept_for_core_rollback(app, "pre-0.1.2").is_empty());
        fs::remove_dir_all(app.join("releases/pre-0.0.4")).unwrap();
        assert!(kept_for_core_rollback(app, "pre-0.1.8").is_empty());
    }

    /// 開發版安裝升級後網頁端第一次由獨立更新器管理：沿用執行內核的頻道、私有倉庫與權杖，之後各自獨立。
    #[cfg(unix)]
    #[test]
    fn the_web_client_starts_with_the_core_channel_and_then_goes_its_own_way() {
        let open = |channel: Option<&str>, dev: Option<&str>| {
            let work = tempfile::tempdir().unwrap();
            let app_root = work.path().join("tap-code");
            let data = work.path().join("data");
            let web = app_root.join("web-client/releases/pre-0.0.15");
            fs::create_dir_all(web.join("app-web")).unwrap();
            fs::create_dir_all(&data).unwrap();
            fs::write(web.join("app-web/index.html"), "<html></html>").unwrap();
            fs::write(
                web.join(META),
                r#"{"version":"pre-0.0.15","channel":"dev","build":"850"}"#,
            )
            .unwrap();
            std::os::unix::fs::symlink("releases/pre-0.0.15", app_root.join("web-client/current"))
                .unwrap();
            if let Some(channel) = channel {
                fs::write(data.join("update-channel"), format!("{channel}\n")).unwrap();
            }
            if let Some(dev) = dev {
                fs::write(data.join("update-dev.json"), dev).unwrap();
            }
            let hosted = crate::app_site::HostedWeb::open(&data, None, None, None, Some(&app_root));
            let updater = WebUpdater::open_for_root(&data, app_root, None, hosted);
            (work, data, updater)
        };
        let channel = |updater: &WebUpdater| {
            updater.active_channel(&updater.installed_web(updater.effective_app_root().as_deref()))
        };
        let private = r#"{"enabled":true,"repo":"me/private","token":"ghp_secretToken123456"}"#;

        let (_work, data, updater) = open(Some("dev"), Some(private));
        updater.adopt_core_settings().unwrap();
        let status = updater.status();
        assert_eq!(status["channel"], "dev", "{status}");
        assert_eq!(status["dev"]["repo"], "me/private");
        assert_eq!(status["dev"]["hasToken"], true);
        assert!(!status.to_string().contains("ghp_secretToken123456"));
        use std::os::unix::fs::PermissionsExt;
        let mode = fs::metadata(updater.dev_file())
            .unwrap()
            .permissions()
            .mode();
        assert_eq!(mode & 0o777, 0o600);
        // 私有倉裝的這一份跟所選頻道同一條線：同一版不提供，新的一版是一般更新、不是切換。
        let installed = updater.installed_web(updater.effective_app_root().as_deref());
        let offer = |version: &str| {
            offer_for(
                &installed,
                Channel::Dev,
                version,
                None,
                Some("850"),
                "me/private",
            )
        };
        assert!(!offer("pre-0.0.15").newer);
        assert!(offer("pre-0.0.16").newer && !offer("pre-0.0.16").channel_switch);
        // 之後各自獨立：再改執行內核的設定、重新啟動，網頁端不變。
        fs::write(data.join("update-channel"), "stable\n").unwrap();
        fs::write(
            data.join("update-dev.json"),
            r#"{"enabled":false,"repo":""}"#,
        )
        .unwrap();
        updater.adopt_core_settings().unwrap();
        assert_eq!(channel(&updater), Channel::Dev);
        assert_eq!(updater.dev_config().repo, "me/private");

        // 執行內核的開發環境關著：不抄私有倉設定，也不停在沒有來源的開發版頻道。
        let off = r#"{"enabled":false,"repo":"me/private","token":"ghp_secretToken123456"}"#;
        let (_work, _data, updater) = open(Some("dev"), Some(off));
        updater.adopt_core_settings().unwrap();
        assert_eq!(channel(&updater), Channel::Preview);
        assert!(!updater.dev_file().exists());

        let (_work, _data, updater) = open(Some("stable"), None);
        updater.adopt_core_settings().unwrap();
        assert_eq!(channel(&updater), Channel::Stable);

        // 網頁端已經有自己的頻道：不動。
        let (_work, data, updater) = open(Some("dev"), Some(private));
        fs::write(data.join("web-update-channel"), "preview\n").unwrap();
        updater.adopt_core_settings().unwrap();
        assert_eq!(channel(&updater), Channel::Preview);
        assert!(!updater.dev_file().exists());
    }

    fn build_web_tar_gz(
        version: &str,
        build: &str,
        min_core: &str,
        min_core_level: u32,
    ) -> Vec<u8> {
        let meta = json!({
            "version": version,
            "build": build,
            "commit": format!("commit-{version}"),
            "webTree": format!("tree-{version}"),
            "minCore": min_core,
            "minCoreLevel": min_core_level,
            "minCoreVersion": "0.1",
            "clientApiLevel": 1,
        })
        .to_string();
        let html = format!("<html>{version}</html>");
        let ver_json =
            format!(r#"{{"app_name":"tap","version":"{version}","build_number":"{build}"}}"#);
        let plugin_json = r#"{"id":"lang-convert","name":"语言转换","version":"1.0.0","apiVersion":2,"entry":"main.js","preinstalled":true}"#;
        let theme_json = r#"{"id":"ink","name":"水墨"}"#;
        tar_gz(&[
            Item::Dir("tap-code-web/"),
            Item::Dir("tap-code-web/app-web/"),
            Item::File("tap-code-web/app-web/index.html", html.as_bytes()),
            Item::File("tap-code-web/app-web/version.json", ver_json.as_bytes()),
            Item::File("tap-code-web/bridge/tap-bridge.js", b"/* web-bridge */"),
            Item::Dir("tap-code-web/plugins/"),
            Item::File(
                "tap-code-web/plugins/default/lang-convert/plugin.json",
                plugin_json.as_bytes(),
            ),
            Item::File(
                "tap-code-web/plugins/default/lang-convert/main.js",
                b"/* plugin */",
            ),
            Item::File(
                "tap-code-web/themes/default/ink/theme.json",
                theme_json.as_bytes(),
            ),
            Item::File("tap-code-web/web-release.json", meta.as_bytes()),
        ])
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn web_updater_independent_channels_cross_channel_switch_and_live_hot_reload() {
        use axum::{
            extract::{Path as UrlPath, State as AxumState},
            http::{header, HeaderMap, StatusCode},
            response::IntoResponse,
            routing::get,
            Router,
        };
        use std::os::unix::fs::PermissionsExt;

        #[derive(Default)]
        struct FakeGh {
            public_releases: Vec<Value>,
            private_releases: Vec<Value>,
            files: HashMap<String, Vec<u8>>,
            expected_token: String,
        }

        let gh_state = Arc::new(Mutex::new(FakeGh {
            expected_token: "ghp_secretToken123456".into(),
            ..Default::default()
        }));
        let gh_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let gh_base = format!("http://{}", gh_listener.local_addr().unwrap());

        {
            let mut gh = gh_state.lock().unwrap();
            let mut add_web_release = |is_private: bool,
                                       version: &str,
                                       build: &str,
                                       min_core: &str,
                                       zh: &str,
                                       en: &str| {
                let archive = build_web_tar_gz(version, build, min_core, 1);
                let sum = format!("{}  Tap-Code-{version}-web.tar.gz\n", sha256_hex(&archive));
                let meta = json!({
                    "version": version,
                    "build": build,
                    "commit": format!("commit-{version}"),
                    "webTree": format!("tree-{version}"),
                    "minCore": min_core,
                    "minCoreLevel": 1,
                    "minCoreVersion": "0.1",
                    "clientApiLevel": 1,
                })
                .to_string()
                .into_bytes();
                let meta_name = format!("Tap-Code-{version}-release.json");
                let bundle_name = format!("Tap-Code-{version}-web.tar.gz");
                let sum_name = format!("{bundle_name}.sha256");
                let meta_len = meta.len();
                let bundle_len = archive.len();
                let sum_len = sum.len();
                gh.files.insert(meta_name.clone(), meta);
                gh.files.insert(bundle_name.clone(), archive);
                gh.files.insert(sum_name.clone(), sum.into_bytes());
                let rel = json!({
                    "tag_name": format!("app-{version}"),
                    "draft": false,
                    "prerelease": !version.chars().next().is_some_and(|c| c.is_ascii_digit()),
                    "html_url": format!("{gh_base}/releases/tag/app-{version}"),
                    "published_at": "2026-12-21T10:00:00Z",
                    "body": format!("### 更新记录 / Changelog\n\n- {zh}\n  {en}\n"),
                    "assets": [
                        {
                            "id": 1,
                            "name": meta_name,
                            "size": meta_len,
                            "url": format!("{gh_base}/files/{meta_name}"),
                            "browser_download_url": format!("{gh_base}/files/{meta_name}"),
                        },
                        {
                            "id": 2,
                            "name": bundle_name,
                            "size": bundle_len,
                            "url": format!("{gh_base}/files/{bundle_name}"),
                            "browser_download_url": format!("{gh_base}/files/{bundle_name}"),
                        },
                        {
                            "id": 3,
                            "name": sum_name,
                            "size": sum_len,
                            "url": format!("{gh_base}/files/{sum_name}"),
                            "browser_download_url": format!("{gh_base}/files/{sum_name}"),
                        },
                    ],
                });
                if is_private {
                    gh.private_releases.push(rel);
                } else {
                    gh.public_releases.push(rel);
                }
            };
            add_web_release(
                false,
                "pre-0.1.5",
                "815",
                "pre-0.0.5",
                "支持独立网页端热更新。",
                "Support standalone web hot updates.",
            );
            // 私有 dev 倉的版本號數值較低（dev-0.0.2 < pre-0.1.5），且 minCore 字串為跨倉的 pre-9.9.9，但 minCoreLevel=1 與目前核心相容。
            add_web_release(
                true,
                "dev-0.0.2",
                "902",
                "pre-9.9.9",
                "开发版网页客户端特性。",
                "Dev channel web client features.",
            );
        }

        let gh_router = Router::new()
            .route(
                "/repos/{owner}/{repo}/releases",
                get(
                    |AxumState(st): AxumState<Arc<Mutex<FakeGh>>>,
                     UrlPath((owner, repo)): UrlPath<(String, String)>,
                     headers: HeaderMap| async move {
                        let gh = st.lock().unwrap();
                        let full = format!("{owner}/{repo}");
                        if full == PUBLIC_REPO {
                            axum::Json(gh.public_releases.clone()).into_response()
                        } else if full == "private/tap" {
                            let expected = format!("Bearer {}", gh.expected_token);
                            let ok = headers
                                .get(header::AUTHORIZATION)
                                .and_then(|v| v.to_str().ok())
                                == Some(expected.as_str());
                            if !ok {
                                StatusCode::UNAUTHORIZED.into_response()
                            } else {
                                axum::Json(gh.private_releases.clone()).into_response()
                            }
                        } else {
                            StatusCode::NOT_FOUND.into_response()
                        }
                    },
                ),
            )
            .route(
                "/files/{name}",
                get(
                    |AxumState(st): AxumState<Arc<Mutex<FakeGh>>>,
                     UrlPath(name): UrlPath<String>| async move {
                        let gh = st.lock().unwrap();
                        match gh.files.get(&name).cloned() {
                            Some(bytes) => bytes.into_response(),
                            None => StatusCode::NOT_FOUND.into_response(),
                        }
                    },
                ),
            )
            .with_state(Arc::clone(&gh_state));
        let gh_task = tokio::spawn(async move {
            let _ = axum::serve(gh_listener, gh_router).await;
        });

        // 建立純內核部署目錄（<app_root>/releases/core-pre-0.0.5 與 current 符號連結，無 app-web/）。
        let work = tempfile::tempdir().unwrap();
        let app_root = work.path().join("tap-code");
        let core_rel = app_root.join("releases/core-pre-0.0.5");
        fs::create_dir_all(&core_rel).unwrap();
        fs::write(core_rel.join("tap-code-server"), "#!/bin/sh\n").unwrap();
        fs::write(
            core_rel.join("release.json"),
            r#"{"version":"pre-0.0.5","serverTree":"s1","channel":"stable"}"#,
        )
        .unwrap();
        std::os::unix::fs::symlink("releases/core-pre-0.0.5", app_root.join("current")).unwrap();

        let mut state = crate::AppState::for_test(work.path());
        let data_dir = work.path().join("data");
        let plugins_dir = work.path().join("plugins");
        let themes_dir = work.path().join("themes");
        let current_rel = app_root.join("current");
        let hosted_web = crate::app_site::HostedWeb::open(
            &data_dir,
            None,
            None,
            Some(&current_rel),
            Some(&app_root),
        );
        let plugins = crate::plugins::Plugins::open_with_hosted_web(
            &data_dir,
            &plugins_dir,
            Some(Arc::clone(&hosted_web)),
        )
        .unwrap();
        let themes = crate::themes::Themes::open_with_hosted_web(
            &data_dir,
            &themes_dir,
            Some(Arc::clone(&hosted_web)),
        )
        .unwrap();
        let web_updater = Arc::new(
            WebUpdater::open_for_root(
                &data_dir,
                app_root.clone(),
                Some(current_rel),
                Arc::clone(&hosted_web),
            )
            .with_api_base(&gh_base),
        );
        {
            let s = Arc::get_mut(&mut state).unwrap();
            s.hosted_web = hosted_web;
            s.plugins = plugins;
            s.themes = themes;
            s.web_updater = web_updater;
        }
        let token = state.store.create_token("管理设备").unwrap()["token"]
            .as_str()
            .unwrap()
            .to_string();

        let router = crate::http::hosted_router(Arc::clone(&state));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let srv_task = tokio::spawn(async move {
            let _ = axum::serve(
                crate::discovery::ingress::TaggedListener::new(
                    listener,
                    crate::discovery::ingress::Entry::Main,
                ),
                router.into_make_service_with_connect_info::<crate::discovery::ingress::Ingress>(),
            )
            .await;
        });

        let client = reqwest::Client::new();
        let base = format!("http://{addr}");
        let read_json = |res: reqwest::Response| async move {
            let bytes = res.bytes().await.unwrap();
            serde_json::from_slice::<Value>(&bytes).unwrap()
        };
        let with_json = |req: reqwest::RequestBuilder, body: &Value| {
            req.header("content-type", "application/json")
                .body(body.to_string())
        };

        // 初始尚未安裝 web-client/current：GET / 回 503，/info 回 webMode=standalone 與 standaloneWebUpdate=true。
        let init_home = client.get(format!("{base}/")).send().await.unwrap();
        assert_eq!(init_home.status(), StatusCode::SERVICE_UNAVAILABLE);

        let info: Value = read_json(
            client
                .get(format!("{base}/api/v1/info"))
                .bearer_auth(&token)
                .send()
                .await
                .unwrap(),
        )
        .await;
        assert_eq!(info["webMode"], "standalone");
        assert_eq!(info["capabilities"]["standaloneWebUpdate"], true);
        assert_eq!(info["capabilities"]["hostedWebLease"], true);

        // 中轉請求一律回 403。
        let relayed = client
            .get(format!("{base}/api/v1/system/web-update"))
            .bearer_auth(&token)
            .header(crate::memory_guard::api::RELAY_HEADER, "1")
            .send()
            .await
            .unwrap();
        assert_eq!(relayed.status(), StatusCode::FORBIDDEN);

        // 獨立設定頻道為 preview，確認與執行內核的 update-channel 互不干擾，且檔案權限為 0600。
        fs::write(data_dir.join("update-channel"), "stable\n").unwrap();
        let ch_status: Value = read_json(
            with_json(
                client
                    .put(format!("{base}/api/v1/system/web-update/channel"))
                    .bearer_auth(&token),
                &json!({ "channel": "preview" }),
            )
            .send()
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(ch_status["channel"], "preview");
        assert_eq!(
            fs::read_to_string(data_dir.join("update-channel"))
                .unwrap()
                .trim(),
            "stable"
        );
        assert_eq!(
            fs::read_to_string(data_dir.join("web-update-channel"))
                .unwrap()
                .trim(),
            "preview"
        );
        let ch_mode = fs::metadata(data_dir.join("web-update-channel"))
            .unwrap()
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(ch_mode, 0o600);
        assert_eq!(ch_status["latest"]["version"], "pre-0.1.5");
        assert_eq!(ch_status["latest"]["newer"], true);
        assert_eq!(ch_status["latest"]["compatible"], true);
        assert_eq!(ch_status["latest"]["blocked"], false);
        assert!(ch_status["latest"]["notesZh"]
            .as_str()
            .unwrap()
            .contains("支持独立网页端热更新"));
        assert!(ch_status["latest"]["notesEn"]
            .as_str()
            .unwrap()
            .contains("Support standalone web hot updates."));

        // fetch + 等待背景下載完成 + apply 原子切換符號連結並即時熱重載 HostedWeb。
        let fetch_resp = client
            .post(format!("{base}/api/v1/system/web-update/fetch"))
            .bearer_auth(&token)
            .send()
            .await
            .unwrap();
        assert_eq!(fetch_resp.status(), StatusCode::OK);

        let mut ready = false;
        for _ in 0..100 {
            let st: Value = read_json(
                client
                    .get(format!("{base}/api/v1/system/web-update"))
                    .bearer_auth(&token)
                    .send()
                    .await
                    .unwrap(),
            )
            .await;
            if st["download"]["state"] == "ready" {
                assert_eq!(st["readyVersion"], "pre-0.1.5");
                ready = true;
                break;
            }
            assert_ne!(st["download"]["state"], "failed", "{st}");
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert!(ready, "web update fetch did not become ready");
        assert!(app_root
            .join("web-client/pending/web-pre-0.1.5/app-web/index.html")
            .is_file());

        let applied: Value = read_json(
            client
                .post(format!("{base}/api/v1/system/web-update/apply"))
                .bearer_auth(&token)
                .send()
                .await
                .unwrap(),
        )
        .await;
        assert_eq!(applied["installed"]["version"], "pre-0.1.5");
        assert_eq!(applied["installed"]["legacyFallback"], false);
        assert_eq!(applied["installed"]["mounted"], true);
        assert!(app_root.join("web-client/current").is_symlink());

        // 無須重啟伺服器，GET / 立即由 503 切換為 200 並提供 pre-0.1.5 網頁與預設插件。
        let live_home = client.get(format!("{base}/")).send().await.unwrap();
        assert_eq!(live_home.status(), StatusCode::OK);
        assert_eq!(live_home.text().await.unwrap(), "<html>pre-0.1.5</html>");

        // 獨立設定網頁端 dev 私有倉庫與權杖（不影響內核 update-dev.json），並跨頻道切換至數值較低的 dev-0.0.2。
        let dev_status: Value = read_json(
            with_json(
                client
                    .put(format!("{base}/api/v1/system/web-update/dev"))
                    .bearer_auth(&token),
                &json!({
                    "enabled": true,
                    "repo": "private/tap",
                    "token": "ghp_secretToken123456",
                }),
            )
            .send()
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(dev_status["dev"]["enabled"], true);
        assert_eq!(dev_status["dev"]["repo"], "private/tap");
        assert_eq!(dev_status["dev"]["hasToken"], true);
        assert!(!dev_status.to_string().contains("ghp_secretToken123456"));
        assert!(!data_dir.join("update-dev.json").exists());
        let dev_mode = fs::metadata(data_dir.join("web-update-dev.json"))
            .unwrap()
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(dev_mode, 0o600);

        let sw_status: Value = read_json(
            with_json(
                client
                    .put(format!("{base}/api/v1/system/web-update/channel"))
                    .bearer_auth(&token),
                &json!({ "channel": "dev" }),
            )
            .send()
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(sw_status["channel"], "dev");
        assert_eq!(sw_status["latest"]["version"], "dev-0.0.2");
        assert_eq!(sw_status["latest"]["channelSwitch"], true);
        assert_eq!(sw_status["latest"]["newer"], true);
        assert_eq!(sw_status["latest"]["compatible"], true);
        assert_eq!(sw_status["latest"]["blocked"], false);

        /// 送出下載、等到下載好（失敗就停）。
        async fn fetch_until_ready(client: &reqwest::Client, base: &str, token: &str) -> Value {
            let fetched = client
                .post(format!("{base}/api/v1/system/web-update/fetch"))
                .bearer_auth(token)
                .send()
                .await
                .unwrap();
            assert_eq!(fetched.status(), StatusCode::OK);
            for _ in 0..200 {
                let bytes = client
                    .get(format!("{base}/api/v1/system/web-update"))
                    .bearer_auth(token)
                    .send()
                    .await
                    .unwrap()
                    .bytes()
                    .await
                    .unwrap();
                let st: Value = serde_json::from_slice(&bytes).unwrap();
                if st["download"]["state"] == "ready" {
                    return st;
                }
                assert_ne!(st["download"]["state"], "failed", "{st}");
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            }
            panic!("web update fetch did not become ready");
        }

        fetch_until_ready(&client, &base, &token).await;
        assert!(app_root
            .join("web-client/pending/web-dev-0.0.2/app-web/index.html")
            .is_file());

        // 下載好的開發版綁著頻道與私有倉：換回預覽版頻道後不算就緒，包與紀錄都刪掉，不能直接套用。
        let back: Value = read_json(
            with_json(
                client
                    .put(format!("{base}/api/v1/system/web-update/channel"))
                    .bearer_auth(&token),
                &json!({ "channel": "preview" }),
            )
            .send()
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(back["download"]["state"], "idle", "{back}");
        assert!(back["readyVersion"].is_null());
        assert!(!app_root.join("web-client/pending/web-dev-0.0.2").exists());
        assert!(!data_dir.join("web-update-download.json").exists());
        let refused_apply = client
            .post(format!("{base}/api/v1/system/web-update/apply"))
            .bearer_auth(&token)
            .send()
            .await
            .unwrap();
        assert_eq!(refused_apply.status(), StatusCode::BAD_REQUEST);
        // 預覽版頻道裝著的正是最新的預覽版：不提供「下载并切换」，後端也不接受下載。
        assert_eq!(back["latest"]["version"], "pre-0.1.5");
        assert_eq!(back["latest"]["newer"], false);
        assert_eq!(back["latest"]["channelSwitch"], false);
        let refused_fetch = client
            .post(format!("{base}/api/v1/system/web-update/fetch"))
            .bearer_auth(&token)
            .send()
            .await
            .unwrap();
        assert_eq!(refused_fetch.status(), StatusCode::BAD_REQUEST);

        let sw_again: Value = read_json(
            with_json(
                client
                    .put(format!("{base}/api/v1/system/web-update/channel"))
                    .bearer_auth(&token),
                &json!({ "channel": "dev" }),
            )
            .send()
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(sw_again["latest"]["channelSwitch"], true);
        fetch_until_ready(&client, &base, &token).await;

        let dev_applied: Value = read_json(
            client
                .post(format!("{base}/api/v1/system/web-update/apply"))
                .bearer_auth(&token)
                .send()
                .await
                .unwrap(),
        )
        .await;
        assert_eq!(dev_applied["installed"]["version"], "dev-0.0.2");
        let dev_home = client.get(format!("{base}/")).send().await.unwrap();
        assert_eq!(dev_home.status(), StatusCode::OK);
        assert_eq!(dev_home.text().await.unwrap(), "<html>dev-0.0.2</html>");

        // 可以回退到上一版（預覽版 pre-0.1.5）。
        assert_eq!(
            dev_applied["rollback"]["version"], "pre-0.1.5",
            "{dev_applied}"
        );
        assert_eq!(dev_applied["rollback"]["channel"], "preview");
        assert_eq!(dev_applied["rollback"]["compatible"], true);

        // 部署腳本拿著部署鎖時（例如命令行更新），回退等不到鎖就說明原因，不動 current。
        {
            let lock_path = work.path().join("tap-code-deploy.lock");
            let held =
                acquire_deploy_lock(&lock_path, std::time::Duration::from_millis(50)).unwrap();
            let busy = client
                .post(format!("{base}/api/v1/system/web-update/rollback"))
                .bearer_auth(&token)
                .send()
                .await
                .unwrap();
            assert_eq!(busy.status(), StatusCode::BAD_REQUEST);
            let body: Value = serde_json::from_slice(&busy.bytes().await.unwrap()).unwrap();
            assert!(
                body["error"].as_str().unwrap().contains("另一项部署"),
                "{body}"
            );
            drop(held);
        }
        assert_eq!(
            fs::read_link(app_root.join("web-client/current")).unwrap(),
            Path::new("releases/dev-0.0.2")
        );

        let rolled: Value = read_json(
            client
                .post(format!("{base}/api/v1/system/web-update/rollback"))
                .bearer_auth(&token)
                .send()
                .await
                .unwrap(),
        )
        .await;
        assert_eq!(rolled["installed"]["version"], "pre-0.1.5", "{rolled}");
        assert_eq!(rolled["installed"]["channel"], "preview");
        assert!(rolled["rollback"].is_null(), "{rolled}");
        let rolled_home = client.get(format!("{base}/")).send().await.unwrap();
        assert_eq!(rolled_home.text().await.unwrap(), "<html>pre-0.1.5</html>");
        let again = client
            .post(format!("{base}/api/v1/system/web-update/rollback"))
            .bearer_auth(&token)
            .send()
            .await
            .unwrap();
        assert_eq!(again.status(), StatusCode::BAD_REQUEST);
        // 回退後開發版頻道照舊提供開發版（倉庫不同，算切換）。
        assert_eq!(rolled["latest"]["version"], "dev-0.0.2");
        assert_eq!(rolled["latest"]["newer"], true);

        // 同一個版本再裝一次：放進新的資料夾，正在提供的那一份與舊資料夾都不動，current 一次換過去。
        fetch_until_ready(&client, &base, &token).await;
        let reapplied: Value = read_json(
            client
                .post(format!("{base}/api/v1/system/web-update/apply"))
                .bearer_auth(&token)
                .send()
                .await
                .unwrap(),
        )
        .await;
        assert_eq!(reapplied["installed"]["version"], "dev-0.0.2");
        assert_eq!(
            fs::read_link(app_root.join("web-client/current")).unwrap(),
            Path::new("releases/dev-0.0.2_2")
        );
        assert!(app_root
            .join("web-client/releases/dev-0.0.2/app-web/index.html")
            .is_file());
        assert!(app_root
            .join("web-client/releases/pre-0.1.5/app-web/index.html")
            .is_file());
        assert_eq!(reapplied["rollback"]["version"], "pre-0.1.5");
        let receipt: Value =
            serde_json::from_slice(&fs::read(app_root.join("web-client/installed.json")).unwrap())
                .unwrap();
        assert_eq!(receipt["folder"], "dev-0.0.2_2");
        assert_eq!(receipt["previous"], "pre-0.1.5");
        let reapplied_home = client.get(format!("{base}/")).send().await.unwrap();
        assert_eq!(
            reapplied_home.text().await.unwrap(),
            "<html>dev-0.0.2</html>"
        );

        gh_task.abort();
        srv_task.abort();
        state.sessions.shutdown();
    }

    #[cfg(unix)]
    #[test]
    fn legacy_public_repo_receipt_cache_and_pending_bundle_normalize_on_read_without_rewriting_disk(
    ) {
        let work = tempfile::tempdir().unwrap();
        let app_root = work.path().join("tap-code");
        let data = work.path().join("data");
        let web_client = app_root.join("web-client");
        let current_rel = web_client.join("releases/pre-0.1.5");
        fs::create_dir_all(current_rel.join("app-web")).unwrap();
        fs::create_dir_all(&data).unwrap();
        fs::write(current_rel.join("app-web/index.html"), "<html>0.1.5</html>").unwrap();
        fs::write(
            current_rel.join("app-web/version.json"),
            r#"{"version":"pre-0.1.5","build_number":"150"}"#,
        )
        .unwrap();
        fs::write(
            current_rel.join(META),
            r#"{"version":"pre-0.1.5","build":"150","webTree":"tree-150","minCore":"0.1","minCoreLevel":1,"clientApiLevel":1}"#,
        )
        .unwrap();
        std::os::unix::fs::symlink("releases/pre-0.1.5", web_client.join("current")).unwrap();
        fs::write(data.join("web-update-channel"), "preview\n").unwrap();

        // 1. 磁碟上的安裝回執記著改名前的舊公開倉名稱（混合大小寫亦須相容）。
        let raw_receipt = r#"{
  "version": "pre-0.1.5",
  "channel": "preview",
  "repo": "TAPAIXX/tap-code-releases",
  "folder": "pre-0.1.5",
  "installedAt": 1700000000000
}"#;
        let receipt_path = web_client.join("installed.json");
        fs::write(&receipt_path, raw_receipt).unwrap();

        let make_checked = |version: &str, build: &str, tree: &str, repo: &str| {
            json!({
                "at": 1700000005000u64,
                "channel": "preview",
                "repo": repo,
                "latest": {
                    "release": {
                        "version": version,
                        "build": build,
                        "minCore": "0.1",
                        "minCoreLevel": 1,
                        "minCoreVersion": "0.1",
                        "bundle": {
                            "id": 1,
                            "name": format!("Tap-Code-{version}-web.tar.gz"),
                            "size": 1024,
                            "url": "https://example.invalid/web.tar.gz"
                        },
                        "checksum": {
                            "id": 2,
                            "name": format!("Tap-Code-{version}-web.tar.gz.sha256"),
                            "size": 64,
                            "url": "https://example.invalid/web.tar.gz.sha256"
                        },
                        "meta": {
                            "id": 3,
                            "name": format!("Tap-Code-{version}-release.json"),
                            "size": 128,
                            "url": "https://example.invalid/release.json"
                        }
                    },
                    "channel": "preview",
                    "notes": "",
                    "webTree": tree,
                    "clientApiLevel": 1,
                    "repo": repo
                }
            })
        };

        // 候選為新公開倉名稱且版本相同：不提供更新、不標成跨倉切換，且不改寫磁碟回執檔。
        let same_checked = serde_json::to_string_pretty(&make_checked(
            "pre-0.1.5",
            "150",
            "tree-150",
            PUBLIC_REPO,
        ))
        .unwrap();
        fs::write(data.join("web-update-check.json"), &same_checked).unwrap();
        fs::write(data.join("web-update-check-preview.json"), &same_checked).unwrap();

        let hosted = crate::app_site::HostedWeb::open(&data, None, None, None, Some(&app_root));
        let updater = WebUpdater::open_for_root(&data, app_root.clone(), None, Arc::clone(&hosted));
        let status = updater.status();
        assert_eq!(status["latest"]["newer"], false, "{status}");
        assert_eq!(status["latest"]["channelSwitch"], false, "{status}");
        assert_eq!(fs::read_to_string(&receipt_path).unwrap(), raw_receipt);

        // 2. 候選版本較新時照一般更新提供（channelSwitch 為 false）；舊名稱下載紀錄中的已下載包不作廢。
        let pending_bundle = web_client.join("pending/web-pre-0.1.6");
        for part in ["app-web", "bridge", "plugins/default", "themes/default"] {
            fs::create_dir_all(pending_bundle.join(part)).unwrap();
        }
        fs::write(
            pending_bundle.join("app-web/index.html"),
            "<html>0.1.6</html>",
        )
        .unwrap();
        fs::write(
            pending_bundle.join("app-web/version.json"),
            r#"{"version":"pre-0.1.6","build_number":"160"}"#,
        )
        .unwrap();
        fs::write(
            pending_bundle.join(META),
            r#"{"version":"pre-0.1.6","build":"160","webTree":"tree-160","minCore":"0.1","minCoreLevel":1,"clientApiLevel":1}"#,
        )
        .unwrap();
        let raw_download = serde_json::to_string_pretty(&json!({
            "version": "pre-0.1.6",
            "at": 1700000006000u64,
            "dir": pending_bundle,
            "channel": "preview",
            "repo": "tapaixx/tap-code-releases"
        }))
        .unwrap();
        let download_path = data.join("web-update-download.json");
        fs::write(&download_path, &raw_download).unwrap();

        let newer_checked = serde_json::to_string_pretty(&make_checked(
            "pre-0.1.6",
            "160",
            "tree-160",
            PUBLIC_REPO,
        ))
        .unwrap();
        fs::write(data.join("web-update-check.json"), &newer_checked).unwrap();
        fs::write(data.join("web-update-check-preview.json"), &newer_checked).unwrap();

        let updater2 =
            WebUpdater::open_for_root(&data, app_root.clone(), None, Arc::clone(&hosted));
        updater2.discard_stale_download();
        assert!(
            pending_bundle.is_dir(),
            "legacy public repo download bundle must not be discarded"
        );
        assert_eq!(fs::read_to_string(&download_path).unwrap(), raw_download);
        let status2 = updater2.status();
        assert_eq!(status2["latest"]["newer"], true, "{status2}");
        assert_eq!(status2["latest"]["channelSwitch"], false, "{status2}");
        assert_eq!(status2["readyVersion"], "pre-0.1.6", "{status2}");

        // 3. 開發版設成私有倉 example/tap-code 時：不與新公開倉混淆，照常視為跨倉切換並清掉公開倉待套用包。
        updater2
            .set_dev_config(true, Some("example/tap-code"), Some("ghp_privToken"), false)
            .unwrap();
        updater2
            .set_channel_config("dev", None, None, false)
            .unwrap();
        assert!(
            !pending_bundle.exists(),
            "switching to private dev repo discards public pending bundle"
        );
        let installed_after = updater2.installed_web(Some(&app_root));
        let dev_offer = offer_for(
            &installed_after,
            Channel::Dev,
            "pre-0.1.5",
            Some("tree-priv"),
            Some("150"),
            "example/tap-code",
        );
        assert_eq!(
            dev_offer,
            WebOffer {
                newer: true,
                channel_switch: true,
            }
        );
    }
}
