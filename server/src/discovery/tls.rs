//! 附近連線的專用 TLS 1.3 金鑰世代儲存、自簽 P-256 葉憑證簽發／續簽／換鑰與 DER 校驗。
//!
//! 目錄佈局（位於 Core 資料目錄下）：
//! - `connection-guidance/`（權限 `0700`）
//! - `connection-guidance/keys/`（權限 `0700`）
//! - `connection-guidance/keys/<隨機世代>/`（權限 `0700`）
//!   - `key.pk8`（P-256 ECDSA PKCS#8 DER，權限 `0600`）
//!   - `cert.der`（X.509 v3 自簽葉憑證 DER，權限 `0600`）
//!
//! 安全與復原保證：
//! - 拒絕符號連結、非預期擁有者與群組／其他使用者的任何權限位元；讀取檔案使用 `O_NOFOLLOW | O_NONBLOCK`。
//! - 寫入一律採同磁碟私有暫存、排他建立（`O_CREAT | O_EXCL | O_NOFOLLOW`）、fsync 檔案、
//!   重讀核對私鑰與憑證 SPKI 相符並實際建構 `rustls::ServerConfig`，最後 `rename` 並 fsync 父目錄。
//! - 每次簽發（含同鑰續簽）均設定全新隨機 16 位元組正整數序號，符合 RFC 5280 唯一性要求。
//! - 私鑰以 `Zeroizing<Vec<u8>>` 保存，手動實作 `Debug` 僅輸出世代與 SPKI 指紋，不洩漏私鑰。
//! - 暫備新世代（`StagedGeneration`）與暫備續簽（`StagedCertRenewal`）未提交前於 Drop 自動回滾清理。

use anyhow::{anyhow, bail, Context, Result};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine as _};
use rand::RngCore;
use rcgen::{
    CertificateParams, DnType, ExtendedKeyUsagePurpose, IsCa, KeyPair, KeyUsagePurpose, SanType,
    SerialNumber, PKCS_ECDSA_P256_SHA256,
};
use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeSet,
    fmt,
    fs::{self, OpenOptions},
    io::{Read, Write},
    net::{IpAddr, Ipv4Addr, Ipv6Addr},
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use zeroize::Zeroizing;

#[cfg(unix)]
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt};

pub const GUIDANCE_DIR: &str = "connection-guidance";
pub const KEYS_DIR: &str = "keys";
pub const KEY_FILE: &str = "key.pk8";
pub const CERT_FILE: &str = "cert.der";

/// 自簽葉憑證有效期：90 天。
pub const CERT_LIFETIME_SECS: u64 = 90 * 24 * 60 * 60;
/// 剩餘 14 天以內觸發同鑰續簽（SPKI 不變）。
pub const RENEW_BEFORE_EXPIRY_SECS: u64 = 14 * 24 * 60 * 60;
/// 簽發 `notBefore` 往前預留的時鐘偏移緩衝（5 分鐘）。
const NOT_BEFORE_SKEW_SECS: u64 = 5 * 60;

const MAX_KEY_FILE_BYTES: u64 = 16 * 1024;
const MAX_CERT_FILE_BYTES: u64 = 64 * 1024;
const TMP_GEN_PREFIX: &str = ".tmp-";
const TMP_CERT_PREFIX: &str = ".cert.der.tmp-";

/// 產生 128 位元安全隨機世代識別（32 位小寫十六進位）。
pub fn random_generation_id() -> String {
    random_hex(16)
}

/// 產生本服務專用的隨機 `.local` 主機名（不取系統使用者名稱或主機名稱）。
pub fn random_service_host() -> String {
    format!("tap-code-{}.local", random_hex(6))
}

fn random_hex(bytes: usize) -> String {
    let mut buf = vec![0u8; bytes];
    rand::thread_rng().fill_bytes(&mut buf);
    let mut out = String::with_capacity(bytes * 2);
    for b in buf {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

/// 產生 16 位元組正整數隨機憑證序號（最高位元清零，且確保非零），避免 rcgen 預設沿用公鑰雜湊導致續簽同序號。
fn random_serial_number() -> SerialNumber {
    let mut bytes = [0u8; 16];
    rand::thread_rng().fill_bytes(&mut bytes);
    bytes[0] &= 0x7f;
    if bytes.iter().all(|&b| b == 0) {
        bytes[15] = 1;
    }
    SerialNumber::from_slice(&bytes)
}

/// 核對世代識別：僅允許 16 至 64 位小寫十六進位字元，杜絕任何路徑穿越或隱藏檔名。
pub fn validate_generation_id(generation: &str) -> bool {
    (16..=64).contains(&generation.len())
        && generation
            .bytes()
            .all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// 驗證 `.local` 專用主機名格式。
pub fn validate_service_host(host: &str) -> bool {
    let trimmed = host.trim();
    if trimmed.is_empty() || trimmed.len() > 253 || !trimmed.ends_with(".local") {
        return false;
    }
    trimmed.split('.').all(|label| {
        !label.is_empty()
            && label.len() <= 63
            && !label.starts_with('-')
            && !label.ends_with('-')
            && label
                .bytes()
                .all(|b| matches!(b, b'a'..=b'z' | b'0'..=b'9' | b'-'))
    })
}

/// 葉憑證的主體備選名稱（SAN）：包含專用 `.local` 主機名與選定介面的可用單播 IP。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CertSan {
    pub dns_names: Vec<String>,
    pub ip_addrs: Vec<IpAddr>,
}

impl CertSan {
    /// 建立正規化後的 SAN（DNS 轉小寫去重、IP 去重並拒絕未指定位址 `0.0.0.0` / `::`）。
    pub fn new(
        service_host: impl Into<String>,
        ip_addrs: impl IntoIterator<Item = IpAddr>,
    ) -> Result<Self> {
        let host = service_host.into().trim().to_ascii_lowercase();
        if !validate_service_host(&host) {
            bail!("无效的本地服务主机名");
        }
        let mut ips = BTreeSet::new();
        for ip in ip_addrs {
            if ip.is_unspecified() {
                bail!("证书 SAN 不允许包含未指定地址");
            }
            ips.insert(ip);
        }
        Ok(Self {
            dns_names: vec![host],
            ip_addrs: ips.into_iter().collect(),
        })
    }

    pub fn service_host(&self) -> Option<&str> {
        self.dns_names.first().map(String::as_str)
    }
}

/// 從 X.509 v3 DER 葉憑證解析出的安全屬性。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ParsedCertInfo {
    pub serial_number: Vec<u8>,
    pub spki_der: Vec<u8>,
    pub spki_sha256: [u8; 32],
    pub not_before_unix: i64,
    pub not_after_unix: i64,
    pub is_ca: bool,
    pub digital_signature: bool,
    pub key_cert_sign: bool,
    pub server_auth: bool,
    pub san_dns: Vec<String>,
    pub san_ips: Vec<IpAddr>,
}

impl ParsedCertInfo {
    /// 憑證於指定時間點是否已進入 14 天續簽窗口（或尚未生效）。
    pub fn needs_renewal(&self, now_unix: i64) -> bool {
        now_unix < self.not_before_unix
            || now_unix
                >= self
                    .not_after_unix
                    .saturating_sub(RENEW_BEFORE_EXPIRY_SECS as i64)
    }

    /// 核對憑證內 SAN 是否與期望集合完全一致。
    pub fn matches_san(&self, expected: &CertSan) -> bool {
        let actual_dns: BTreeSet<String> = self
            .san_dns
            .iter()
            .map(|d| d.to_ascii_lowercase())
            .collect();
        let want_dns: BTreeSet<String> = expected
            .dns_names
            .iter()
            .map(|d| d.to_ascii_lowercase())
            .collect();
        let actual_ips: BTreeSet<IpAddr> = self.san_ips.iter().copied().collect();
        let want_ips: BTreeSet<IpAddr> = expected.ip_addrs.iter().copied().collect();
        actual_dns == want_dns && actual_ips == want_ips
    }
}

/// 已通過完整驗證的金鑰世代材料。私鑰以 `Zeroizing` 保存且不經 `Debug` 輸出。
#[derive(Clone)]
pub struct LoadedKeyMaterial {
    pub generation: String,
    key_pkcs8_der: Zeroizing<Vec<u8>>,
    pub cert_der: Vec<u8>,
    pub cert_info: ParsedCertInfo,
}

impl fmt::Debug for LoadedKeyMaterial {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("LoadedKeyMaterial")
            .field("generation", &self.generation)
            .field("spki_sha256", &self.spki_sha256_base64url())
            .field("not_after_unix", &self.cert_info.not_after_unix)
            .finish()
    }
}

impl LoadedKeyMaterial {
    /// `SHA-256(DER SubjectPublicKeyInfo)` 的 32 位元組雜湊。
    pub fn spki_sha256(&self) -> [u8; 32] {
        self.cert_info.spki_sha256
    }

    /// 原始 DER `SubjectPublicKeyInfo` 位元組。
    pub fn spki_der(&self) -> &[u8] {
        &self.cert_info.spki_der
    }

    /// QR 與管理介面使用的無填充 base64url SPKI 指紋。
    pub fn spki_sha256_base64url(&self) -> String {
        URL_SAFE_NO_PAD.encode(self.cert_info.spki_sha256)
    }

    /// 人工核對畫面使用的 8 組大寫十六進位指紋（每組 8 碼）。
    pub fn spki_sha256_groups(&self) -> [String; 8] {
        let mut hex = String::with_capacity(64);
        for b in self.cert_info.spki_sha256 {
            hex.push_str(&format!("{b:02X}"));
        }
        std::array::from_fn(|i| hex[i * 8..(i + 1) * 8].to_string())
    }

    pub fn needs_renewal(&self, now: SystemTime) -> bool {
        self.cert_info.needs_renewal(system_time_to_unix(now))
    }

    pub fn matches_san(&self, expected: &CertSan) -> bool {
        self.cert_info.matches_san(expected)
    }

    /// 建構僅使用 ring、強制 TLS 1.3、停用 early data 與 HTTP/2 的 `rustls::ServerConfig`。
    pub fn build_server_config(&self) -> Result<Arc<rustls::ServerConfig>> {
        build_tls13_server_config(&self.cert_der, self.key_pkcs8_der.as_slice())
    }
}

/// 已安全落盤並驗證完成的暫備新世代；若未呼叫 `mark_committed()` 即被丟棄，Drop 自動清理目錄。
pub struct StagedGeneration {
    keys_dir: PathBuf,
    generation_dir: PathBuf,
    pub material: LoadedKeyMaterial,
    committed: bool,
}

impl StagedGeneration {
    /// SQLite 已提交此世代後呼叫，保留目錄。
    pub fn mark_committed(mut self) -> LoadedKeyMaterial {
        self.committed = true;
        self.material.clone()
    }

    /// 明確刪除未提交的新世代目錄並 fsync 父目錄。
    pub fn rollback(mut self) -> Result<()> {
        self.committed = true;
        if self.generation_dir.exists() {
            fs::remove_dir_all(&self.generation_dir)?;
            fsync_dir(&self.keys_dir)?;
        }
        Ok(())
    }

    /// 僅供測試模擬「已 rename 至最終目錄、尚未寫入 SQLite 即程序崩潰」的情境。
    #[cfg(test)]
    pub(crate) fn leak_uncommitted_for_crash_test(mut self) -> LoadedKeyMaterial {
        self.committed = true;
        self.material.clone()
    }
}

impl Drop for StagedGeneration {
    fn drop(&mut self) {
        if !self.committed && self.generation_dir.exists() {
            let _ = fs::remove_dir_all(&self.generation_dir);
            let _ = fsync_dir(&self.keys_dir);
        }
    }
}

/// 已寫入暫存檔並完成重讀驗證的同鑰續簽結果；僅於 `commit()` 才原子替換 `cert.der`，
/// 若未提交即被丟棄，Drop 自動刪除暫存檔，磁碟原 `cert.der` 毫髮無傷。
pub struct StagedCertRenewal {
    gen_dir: PathBuf,
    tmp_cert_path: PathBuf,
    final_cert_path: PathBuf,
    pub material: LoadedKeyMaterial,
    committed: bool,
}

impl StagedCertRenewal {
    /// 原子將暫存憑證 `rename` 覆蓋 `cert.der` 並 fsync 世代目錄。
    pub fn commit(mut self) -> Result<LoadedKeyMaterial> {
        fs::rename(&self.tmp_cert_path, &self.final_cert_path).context("原子替换续签证书失败")?;
        fsync_dir(&self.gen_dir)?;
        self.committed = true;
        Ok(self.material.clone())
    }
}

impl Drop for StagedCertRenewal {
    fn drop(&mut self) {
        if !self.committed && self.tmp_cert_path.exists() {
            let _ = fs::remove_file(&self.tmp_cert_path);
            let _ = fsync_dir(&self.gen_dir);
        }
    }
}

/// 管理 `connection-guidance/keys/` 下各世代金鑰與憑證的安全儲存器。
#[derive(Clone, Debug)]
pub struct TlsKeyStore {
    data_dir: PathBuf,
    #[cfg(unix)]
    expected_uid_override: Option<u32>,
}

impl TlsKeyStore {
    pub fn new(data_dir: impl Into<PathBuf>) -> Self {
        Self {
            data_dir: data_dir.into(),
            #[cfg(unix)]
            expected_uid_override: None,
        }
    }

    #[cfg(all(unix, test))]
    pub(crate) fn with_expected_uid_for_test(mut self, uid: u32) -> Self {
        self.expected_uid_override = Some(uid);
        self
    }

    #[cfg(unix)]
    fn expected_uid(&self) -> u32 {
        self.expected_uid_override.unwrap_or_else(current_euid)
    }

    pub fn guidance_dir(&self) -> PathBuf {
        self.data_dir.join(GUIDANCE_DIR)
    }

    pub fn keys_dir(&self) -> PathBuf {
        self.guidance_dir().join(KEYS_DIR)
    }

    pub fn generation_dir(&self, generation: &str) -> Result<PathBuf> {
        if !validate_generation_id(generation) {
            bail!("无效的密钥世代标识");
        }
        Ok(self.keys_dir().join(generation))
    }

    /// 讀取或原子建立跨重啟保存的 32 位元組介面識別私有隨機 salt（`connection-guidance/interface-salt`，0600）。
    /// 拒絕符號連結、非預期擁有者與寬權限，絕不對外暴露內容。
    pub fn load_or_create_interface_salt(&self) -> Result<[u8; 32]> {
        let guidance_dir = self.guidance_dir();
        #[cfg(unix)]
        let uid = self.expected_uid();
        #[cfg(not(unix))]
        let uid = 0u32;

        ensure_secure_dir(&guidance_dir, uid)?;
        let salt_path = guidance_dir.join("interface-salt");
        if fs::symlink_metadata(&salt_path).is_ok() {
            let bytes = Zeroizing::new(read_secure_file(&salt_path, 32, uid)?);
            let arr: [u8; 32] = bytes
                .as_slice()
                .try_into()
                .map_err(|_| anyhow!("接口盐文件长度无效"))?;
            return Ok(arr);
        }

        let mut salt = Zeroizing::new([0u8; 32]);
        rand::thread_rng().fill_bytes(salt.as_mut());
        let tmp_path = guidance_dir.join(format!(".interface-salt.tmp-{}", random_hex(8)));
        write_secure_file_exclusive(&tmp_path, salt.as_ref(), uid)?;
        if let Err(err) = fs::rename(&tmp_path, &salt_path) {
            let _ = fs::remove_file(&tmp_path);
            // 併發首次建立時若另一端已成功落盤，改為嚴格重讀已存在檔。
            if fs::symlink_metadata(&salt_path).is_ok() {
                let bytes = Zeroizing::new(read_secure_file(&salt_path, 32, uid)?);
                let arr: [u8; 32] = bytes
                    .as_slice()
                    .try_into()
                    .map_err(|_| anyhow!("接口盐文件长度无效"))?;
                return Ok(arr);
            }
            return Err(err).context("原子保存接口盐失败");
        }
        fsync_dir(&guidance_dir)?;
        Ok(*salt)
    }

    /// 產生全新 P-256 金鑰與 90 天自簽葉憑證，以原子安全流程落盤為新世代（尚未寫入 SQLite）。
    pub fn stage_new_generation(&self, san: &CertSan, now: SystemTime) -> Result<StagedGeneration> {
        let key_pair =
            KeyPair::generate_for(&PKCS_ECDSA_P256_SHA256).context("生成 P-256 密钥失败")?;
        let key_pkcs8_der = Zeroizing::new(key_pair.serialize_der());
        self.stage_new_generation_with_key_pkcs8(key_pkcs8_der.as_slice(), san, now)
    }

    /// 以指定的 P-256 PKCS#8 DER 私鑰建立新世代（供合成金鑰測試與可重現驗證使用）。
    pub fn stage_new_generation_with_key_pkcs8(
        &self,
        key_pkcs8_der: &[u8],
        san: &CertSan,
        now: SystemTime,
    ) -> Result<StagedGeneration> {
        let guidance_dir = self.guidance_dir();
        let keys_dir = self.keys_dir();
        #[cfg(unix)]
        let uid = self.expected_uid();
        #[cfg(not(unix))]
        let uid = 0u32;

        ensure_secure_dir(&guidance_dir, uid)?;
        ensure_secure_dir(&keys_dir, uid)?;

        let cert_der = sign_leaf_cert(key_pkcs8_der, san, now)?;
        let generation = random_generation_id();
        let tmp_name = format!("{TMP_GEN_PREFIX}{}", random_hex(8));
        let tmp_dir = keys_dir.join(&tmp_name);
        let final_dir = keys_dir.join(&generation);

        create_private_dir_exclusive(&tmp_dir, uid)?;
        let write_result = (|| -> Result<LoadedKeyMaterial> {
            let tmp_key = tmp_dir.join(KEY_FILE);
            let tmp_cert = tmp_dir.join(CERT_FILE);
            write_secure_file_exclusive(&tmp_key, key_pkcs8_der, uid)?;
            write_secure_file_exclusive(&tmp_cert, &cert_der, uid)?;

            // 重讀剛落盤的檔案，核對私鑰與憑證 SPKI、SAN、用途、有效期並實際建構 ServerConfig。
            let reread_key = Zeroizing::new(read_secure_file(&tmp_key, MAX_KEY_FILE_BYTES, uid)?);
            let reread_cert = read_secure_file(&tmp_cert, MAX_CERT_FILE_BYTES, uid)?;
            let cert_info = verify_key_and_cert(
                reread_key.as_slice(),
                &reread_cert,
                Some(san),
                Some(system_time_to_unix(now)),
            )?;
            let _ = build_tls13_server_config(&reread_cert, reread_key.as_slice())?;

            fsync_dir(&tmp_dir)?;
            fs::rename(&tmp_dir, &final_dir).context("原子发布密钥世代失败")?;
            fsync_dir(&keys_dir)?;

            Ok(LoadedKeyMaterial {
                generation: generation.clone(),
                key_pkcs8_der: reread_key,
                cert_der: reread_cert,
                cert_info,
            })
        })();

        match write_result {
            Ok(material) => Ok(StagedGeneration {
                keys_dir,
                generation_dir: final_dir,
                material,
                committed: false,
            }),
            Err(err) => {
                let _ = fs::remove_dir_all(&tmp_dir);
                let _ = fsync_dir(&keys_dir);
                Err(err)
            }
        }
    }

    /// 嚴格載入 SQLite 已提交的指定世代；任何遺失、符號連結、寬權限或驗簽失敗皆回報錯誤，絕不靜默換鑰。
    pub fn load_generation(&self, generation: &str) -> Result<LoadedKeyMaterial> {
        let guidance_dir = self.guidance_dir();
        let keys_dir = self.keys_dir();
        let gen_dir = self.generation_dir(generation)?;
        #[cfg(unix)]
        let uid = self.expected_uid();
        #[cfg(not(unix))]
        let uid = 0u32;

        verify_existing_secure_dir(&guidance_dir, uid)?;
        verify_existing_secure_dir(&keys_dir, uid)?;
        verify_existing_secure_dir(&gen_dir, uid)?;

        let key_bytes = Zeroizing::new(read_secure_file(
            &gen_dir.join(KEY_FILE),
            MAX_KEY_FILE_BYTES,
            uid,
        )?);
        let cert_bytes = read_secure_file(&gen_dir.join(CERT_FILE), MAX_CERT_FILE_BYTES, uid)?;
        let cert_info = verify_key_and_cert(key_bytes.as_slice(), &cert_bytes, None, None)?;
        let _ = build_tls13_server_config(&cert_bytes, key_bytes.as_slice())?;

        Ok(LoadedKeyMaterial {
            generation: generation.to_string(),
            key_pkcs8_der: key_bytes,
            cert_der: cert_bytes,
            cert_info,
        })
    }

    /// 暫備同鑰續簽葉憑證（寫入私有暫存檔並重讀驗證，尚未覆寫磁碟 `cert.der`）；
    /// 僅在綁埠與 SQLite CAS 提交成功後由呼叫端呼叫 `StagedCertRenewal::commit()`。
    pub fn stage_renew_cert_same_key(
        &self,
        generation: &str,
        san: &CertSan,
        now: SystemTime,
    ) -> Result<StagedCertRenewal> {
        let existing = self.load_generation(generation)?;
        let old_spki = existing.cert_info.spki_der.clone();
        let gen_dir = self.generation_dir(generation)?;
        #[cfg(unix)]
        let uid = self.expected_uid();
        #[cfg(not(unix))]
        let uid = 0u32;

        let new_cert_der = sign_leaf_cert(existing.key_pkcs8_der.as_slice(), san, now)?;
        let tmp_cert_path = gen_dir.join(format!("{TMP_CERT_PREFIX}{}", random_hex(8)));
        let final_cert_path = gen_dir.join(CERT_FILE);

        let result = (|| -> Result<LoadedKeyMaterial> {
            write_secure_file_exclusive(&tmp_cert_path, &new_cert_der, uid)?;
            let reread_cert = read_secure_file(&tmp_cert_path, MAX_CERT_FILE_BYTES, uid)?;
            let cert_info = verify_key_and_cert(
                existing.key_pkcs8_der.as_slice(),
                &reread_cert,
                Some(san),
                Some(system_time_to_unix(now)),
            )?;
            if cert_info.spki_der != old_spki {
                bail!("同钥续签后 SPKI 发生变化");
            }
            let _ = build_tls13_server_config(&reread_cert, existing.key_pkcs8_der.as_slice())?;

            Ok(LoadedKeyMaterial {
                generation: generation.to_string(),
                key_pkcs8_der: existing.key_pkcs8_der,
                cert_der: reread_cert,
                cert_info,
            })
        })();

        match result {
            Ok(material) => Ok(StagedCertRenewal {
                gen_dir,
                tmp_cert_path,
                final_cert_path,
                material,
                committed: false,
            }),
            Err(err) => {
                let _ = fs::remove_file(&tmp_cert_path);
                let _ = fsync_dir(&gen_dir);
                Err(err)
            }
        }
    }

    /// 同鑰續簽並立即提交（供已確認啟動／排程續簽等無需等待前置綁埠或 CAS 的路徑使用）。
    pub fn renew_cert_same_key(
        &self,
        generation: &str,
        san: &CertSan,
        now: SystemTime,
    ) -> Result<LoadedKeyMaterial> {
        self.stage_renew_cert_same_key(generation, san, now)?
            .commit()
    }

    /// 清理 `keys/` 下未被引用的暫存與舊世代目錄，及目前活躍世代內殘留的暫存憑證檔。
    pub fn cleanup_unreferenced(&self, active_generation: Option<&str>) -> Result<usize> {
        let guidance_dir = self.guidance_dir();
        let keys_dir = self.keys_dir();
        if !keys_dir.exists() {
            return Ok(0);
        }
        #[cfg(unix)]
        let uid = self.expected_uid();
        #[cfg(not(unix))]
        let uid = 0u32;

        verify_existing_secure_dir(&guidance_dir, uid)?;
        verify_existing_secure_dir(&keys_dir, uid)?;

        let mut removed = 0usize;
        for entry in fs::read_dir(&keys_dir)? {
            let entry = entry?;
            let name = entry.file_name();
            let name_str = name.to_string_lossy();
            let path = entry.path();
            if active_generation.is_some_and(|active| active == name_str.as_ref()) {
                // 清掉活躍世代內因先前崩潰殘留的暫存 cert 檔。
                if path.is_dir() && !fs::symlink_metadata(&path)?.file_type().is_symlink() {
                    if let Ok(inner_entries) = fs::read_dir(&path) {
                        let mut cleaned_inner = false;
                        for inner in inner_entries.flatten() {
                            let inner_name = inner.file_name();
                            if inner_name.to_string_lossy().starts_with(TMP_CERT_PREFIX) {
                                let _ = fs::remove_file(inner.path());
                                removed += 1;
                                cleaned_inner = true;
                            }
                        }
                        if cleaned_inner {
                            let _ = fsync_dir(&path);
                        }
                    }
                }
                continue;
            }
            let meta = fs::symlink_metadata(&path)?;
            if meta.file_type().is_dir() {
                fs::remove_dir_all(&path)?;
            } else {
                fs::remove_file(&path)?;
            }
            removed += 1;
        }
        if removed > 0 {
            fsync_dir(&keys_dir)?;
        }
        Ok(removed)
    }
}

/// 建構強制使用 `ring` 與 TLS 1.3（停用 early data 與 HTTP/2）的 `rustls::ServerConfig`。
pub fn build_tls13_server_config(
    cert_der: &[u8],
    key_pkcs8_der: &[u8],
) -> Result<Arc<rustls::ServerConfig>> {
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let cert = CertificateDer::from(cert_der.to_vec());
    let key = PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(key_pkcs8_der.to_vec()));
    let mut config = rustls::ServerConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&rustls::version::TLS13])
        .context("配置 TLS 1.3 版本失败")?
        .with_no_client_auth()
        .with_single_cert(vec![cert], key)
        .context("加载 TLS 证书与私钥失败")?;
    config.max_early_data_size = 0;
    config.alpn_protocols = vec![b"http/1.1".to_vec()];
    Ok(Arc::new(config))
}

/// 使用 P-256 PKCS#8 DER 私鑰簽發自簽 X.509 v3 葉憑證（隨機序號、非 CA、digitalSignature、serverAuth、90 天）。
pub fn sign_leaf_cert(key_pkcs8_der: &[u8], san: &CertSan, now: SystemTime) -> Result<Vec<u8>> {
    let pkcs8 = PrivatePkcs8KeyDer::from(key_pkcs8_der);
    let key_pair = KeyPair::from_pkcs8_der_and_sign_algo(&pkcs8, &PKCS_ECDSA_P256_SHA256)
        .context("解析 P-256 PKCS#8 私钥失败")?;

    let mut params = CertificateParams::default();
    params.serial_number = Some(random_serial_number());
    params.is_ca = IsCa::NoCa;
    params.key_usages = vec![KeyUsagePurpose::DigitalSignature];
    params.extended_key_usages = vec![ExtendedKeyUsagePurpose::ServerAuth];

    let cn = san
        .service_host()
        .ok_or_else(|| anyhow!("证书 SAN 缺少服务主机名"))?;
    params.distinguished_name.push(DnType::CommonName, cn);

    for dns in &san.dns_names {
        params.subject_alt_names.push(SanType::DnsName(
            dns.clone().try_into().context("无效的 DNS SAN")?,
        ));
    }
    for ip in &san.ip_addrs {
        params.subject_alt_names.push(SanType::IpAddress(*ip));
    }

    let not_before = now
        .checked_sub(Duration::from_secs(NOT_BEFORE_SKEW_SECS))
        .unwrap_or(UNIX_EPOCH);
    let not_after = now
        .checked_add(Duration::from_secs(CERT_LIFETIME_SECS))
        .ok_or_else(|| anyhow!("计算证书过期时间溢出"))?;
    params.not_before = not_before.into();
    params.not_after = not_after.into();

    let cert = params
        .self_signed(&key_pair)
        .context("签发自签叶证书失败")?;
    Ok(cert.der().as_ref().to_vec())
}

/// 嚴格核對私鑰與 DER 葉憑證的一致性、用途、非 CA、可選 SAN 與有效時間窗口。
pub fn verify_key_and_cert(
    key_pkcs8_der: &[u8],
    cert_der: &[u8],
    expected_san: Option<&CertSan>,
    check_time_unix: Option<i64>,
) -> Result<ParsedCertInfo> {
    let pkcs8 = PrivatePkcs8KeyDer::from(key_pkcs8_der);
    let key_pair = KeyPair::from_pkcs8_der_and_sign_algo(&pkcs8, &PKCS_ECDSA_P256_SHA256)
        .context("私钥不是有效的 P-256 PKCS#8 DER")?;
    let expected_spki = key_pair.public_key_der();

    let info = parse_x509_der(cert_der).context("解析叶证书 DER 失败")?;
    if info.spki_der != expected_spki {
        bail!("证书公钥 SPKI 与私钥不匹配");
    }
    if info.is_ca || info.key_cert_sign {
        bail!("叶证书不得具有 CA 或签发证书权限");
    }
    if !info.digital_signature {
        bail!("叶证书缺少 digitalSignature 用途");
    }
    if !info.server_auth {
        bail!("叶证书缺少 serverAuth 扩展用途");
    }
    if info.not_after_unix <= info.not_before_unix {
        bail!("叶证书有效期无效");
    }
    if let Some(now_unix) = check_time_unix {
        if now_unix < info.not_before_unix || now_unix >= info.not_after_unix {
            bail!("叶证书当前不在有效期内");
        }
    }
    if let Some(san) = expected_san {
        if !info.matches_san(san) {
            bail!("叶证书 SAN 与预期不符");
        }
    }
    Ok(info)
}

/// 生成一組合成 P-256 PKCS#8 DER 私鑰（供測試與初始化使用）。
pub fn generate_p256_pkcs8_der() -> Result<Zeroizing<Vec<u8>>> {
    let key = KeyPair::generate_for(&PKCS_ECDSA_P256_SHA256).context("生成 P-256 密钥失败")?;
    Ok(Zeroizing::new(key.serialize_der()))
}

fn system_time_to_unix(time: SystemTime) -> i64 {
    match time.duration_since(UNIX_EPOCH) {
        Ok(d) => i64::try_from(d.as_secs()).unwrap_or(i64::MAX),
        Err(e) => -i64::try_from(e.duration().as_secs()).unwrap_or(i64::MAX),
    }
}

// ---------------------------------------------------------------------------
// 檔案系統安全原語（拒絕 symlink、檢查擁有者與 0700/0600 權限、排他建立與 fsync）
// ---------------------------------------------------------------------------

#[cfg(unix)]
fn current_euid() -> u32 {
    // SAFETY: `geteuid` 無前置條件且只讀目前有效使用者識別。
    unsafe { libc::geteuid() }
}

fn ensure_secure_dir(path: &Path, expected_uid: u32) -> Result<()> {
    match fs::symlink_metadata(path) {
        Ok(_) => verify_existing_secure_dir(path, expected_uid),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            create_private_dir_exclusive(path, expected_uid)?;
            if let Some(parent) = path.parent() {
                let _ = fsync_dir(parent);
            }
            Ok(())
        }
        Err(err) => Err(err.into()),
    }
}

fn create_private_dir_exclusive(path: &Path, expected_uid: u32) -> Result<()> {
    let mut builder = fs::DirBuilder::new();
    #[cfg(unix)]
    builder.mode(0o700);
    builder
        .create(path)
        .with_context(|| format!("创建私有目录失败：{}", path.display()))?;
    #[cfg(unix)]
    fs::set_permissions(path, fs::Permissions::from_mode(0o700))?;
    verify_existing_secure_dir(path, expected_uid)
}

fn verify_existing_secure_dir(path: &Path, expected_uid: u32) -> Result<()> {
    let meta = fs::symlink_metadata(path)
        .with_context(|| format!("无法读取目录元数据：{}", path.display()))?;
    if meta.file_type().is_symlink() {
        bail!("拒绝符号链接目录：{}", path.display());
    }
    if !meta.file_type().is_dir() {
        bail!("路径不是普通目录：{}", path.display());
    }
    #[cfg(unix)]
    {
        // 用 O_NOFOLLOW 開啟目錄並 fstat，防止 symlink_metadata 與後續操作之間的替換。
        let dir_file = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_DIRECTORY)
            .open(path)
            .with_context(|| format!("安全打开目录失败：{}", path.display()))?;
        let fmeta = dir_file.metadata()?;
        if fmeta.uid() != expected_uid {
            bail!(
                "目录所有者不匹配（预期 {}，实际 {}）：{}",
                expected_uid,
                fmeta.uid(),
                path.display()
            );
        }
        let mode = fmeta.permissions().mode() & 0o777;
        if mode != 0o700 {
            bail!(
                "目录权限不符合 0700（实际 {:04o}）：{}",
                mode,
                path.display()
            );
        }
    }
    #[cfg(not(unix))]
    {
        let _ = expected_uid;
    }
    Ok(())
}

fn write_secure_file_exclusive(path: &Path, bytes: &[u8], expected_uid: u32) -> Result<()> {
    let mut opts = OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        opts.mode(0o600);
        opts.custom_flags(libc::O_NOFOLLOW);
    }
    let mut file = opts
        .open(path)
        .with_context(|| format!("排他创建私有文件失败：{}", path.display()))?;
    #[cfg(unix)]
    {
        // 顯式設為 0600 並以 fstat 核對，確保不受 umask 影響且無寬權限。
        file.set_permissions(fs::Permissions::from_mode(0o600))?;
        let meta = file.metadata()?;
        if meta.uid() != expected_uid || (meta.permissions().mode() & 0o777) != 0o600 {
            bail!("新创建文件权限或所有者异常：{}", path.display());
        }
    }
    #[cfg(not(unix))]
    {
        let _ = expected_uid;
    }
    file.write_all(bytes)?;
    file.sync_all()?;
    Ok(())
}

fn read_secure_file(path: &Path, max_bytes: u64, expected_uid: u32) -> Result<Vec<u8>> {
    let smeta = fs::symlink_metadata(path)
        .with_context(|| format!("无法读取文件元数据：{}", path.display()))?;
    if smeta.file_type().is_symlink() {
        bail!("拒绝符号链接文件：{}", path.display());
    }
    let mut opts = OpenOptions::new();
    opts.read(true);
    #[cfg(unix)]
    opts.custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
    let mut file = opts
        .open(path)
        .with_context(|| format!("安全打开文件失败：{}", path.display()))?;
    let meta = file.metadata()?;
    if !meta.is_file() {
        bail!("路径不是普通文件：{}", path.display());
    }
    #[cfg(unix)]
    {
        if meta.uid() != expected_uid {
            bail!(
                "文件所有者不匹配（预期 {}，实际 {}）：{}",
                expected_uid,
                meta.uid(),
                path.display()
            );
        }
        let mode = meta.permissions().mode() & 0o777;
        if mode != 0o600 {
            bail!(
                "文件权限不符合 0600（实际 {:04o}）：{}",
                mode,
                path.display()
            );
        }
    }
    #[cfg(not(unix))]
    {
        let _ = expected_uid;
    }
    if meta.len() > max_bytes {
        bail!("文件大小超过上限：{}", path.display());
    }
    let mut buf = Vec::with_capacity(meta.len() as usize);
    Read::by_ref(&mut file)
        .take(max_bytes + 1)
        .read_to_end(&mut buf)?;
    if buf.len() as u64 > max_bytes {
        bail!("文件大小超过上限：{}", path.display());
    }
    Ok(buf)
}

fn fsync_dir(path: &Path) -> Result<()> {
    #[cfg(unix)]
    {
        let dir = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_DIRECTORY)
            .open(path)
            .with_context(|| format!("打开目录执行 fsync 失败：{}", path.display()))?;
        dir.sync_all()?;
    }
    #[cfg(not(unix))]
    {
        let _ = path;
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// 精簡嚴格的 ASN.1 DER 解析器：從 X.509 v3 葉憑證提取序號、SPKI、有效期、用途與 SAN
// ---------------------------------------------------------------------------

struct DerElement<'a> {
    tag: u8,
    raw: &'a [u8],
    content: &'a [u8],
}

fn read_der_element<'a>(input: &'a [u8]) -> Result<(DerElement<'a>, &'a [u8])> {
    if input.len() < 2 {
        bail!("DER 数据截断");
    }
    let tag = input[0];
    let (len, header_len) = if input[1] & 0x80 == 0 {
        (input[1] as usize, 2usize)
    } else {
        let count = (input[1] & 0x7f) as usize;
        if count == 0 || count > 4 || input.len() < 2 + count {
            bail!("DER 长度编码无效");
        }
        let mut len = 0usize;
        for &b in &input[2..2 + count] {
            len = (len << 8) | (b as usize);
        }
        (len, 2 + count)
    };
    let end = header_len
        .checked_add(len)
        .ok_or_else(|| anyhow!("DER 长度溢出"))?;
    if end > input.len() {
        bail!("DER 元素越界");
    }
    Ok((
        DerElement {
            tag,
            raw: &input[..end],
            content: &input[header_len..end],
        },
        &input[end..],
    ))
}

fn expect_tag<'a>(input: &'a [u8], expected: u8) -> Result<(DerElement<'a>, &'a [u8])> {
    let (el, rest) = read_der_element(input)?;
    if el.tag != expected {
        bail!(
            "DER 标签不匹配（预期 0x{expected:02x}，实际 0x{:02x}）",
            el.tag
        );
    }
    Ok((el, rest))
}

/// 解析 X.509 v3 DER 葉憑證，抽出序號、DER SPKI、SHA-256、有效期、BasicConstraints、KeyUsage、EKU 與 SAN。
pub fn parse_x509_der(cert_der: &[u8]) -> Result<ParsedCertInfo> {
    let (cert_seq, trailing) = expect_tag(cert_der, 0x30)?;
    if !trailing.is_empty() {
        bail!("证书 DER 存在多余尾随字节");
    }
    let (tbs, _) = expect_tag(cert_seq.content, 0x30)?;
    let mut cursor = tbs.content;

    // 可選 [0] version
    if cursor.first() == Some(&0xa0) {
        let (_, next) = read_der_element(cursor)?;
        cursor = next;
    }
    // serialNumber (INTEGER)
    let (serial_el, cursor) = expect_tag(cursor, 0x02)?;
    let serial_number = serial_el.content.to_vec();
    // signature AlgorithmIdentifier (SEQUENCE)
    let (_, cursor) = expect_tag(cursor, 0x30)?;
    // issuer Name (SEQUENCE)
    let (_, cursor) = expect_tag(cursor, 0x30)?;
    // validity (SEQUENCE { notBefore, notAfter })
    let (validity, cursor) = expect_tag(cursor, 0x30)?;
    let (not_before_el, v_rest) = read_der_element(validity.content)?;
    let (not_after_el, v_tail) = read_der_element(v_rest)?;
    if !v_tail.is_empty() {
        bail!("Validity 存在多余字段");
    }
    let not_before_unix = parse_x509_time(&not_before_el)?;
    let not_after_unix = parse_x509_time(&not_after_el)?;

    // subject Name (SEQUENCE)
    let (_, cursor) = expect_tag(cursor, 0x30)?;
    // subjectPublicKeyInfo (SEQUENCE) — 保留完整 TLV 原始 DER 位元組以計算 SPKI 指紋。
    let (spki_el, mut cursor) = expect_tag(cursor, 0x30)?;
    let spki_der = spki_el.raw.to_vec();
    let spki_sha256: [u8; 32] = Sha256::digest(&spki_der).into();

    // 略過可選 issuerUniqueID [1] (0x81) / subjectUniqueID [2] (0x82)，尋找 extensions [3] (0xa3)。
    let mut is_ca = false;
    let mut digital_signature = false;
    let mut key_cert_sign = false;
    let mut server_auth = false;
    let mut san_dns = Vec::new();
    let mut san_ips = Vec::new();

    while !cursor.is_empty() {
        let (el, next) = read_der_element(cursor)?;
        cursor = next;
        if el.tag == 0xa3 {
            let (ext_seq, ext_tail) = expect_tag(el.content, 0x30)?;
            if !ext_tail.is_empty() {
                bail!("Extensions 存在多余尾随字节");
            }
            let mut exts = ext_seq.content;
            while !exts.is_empty() {
                let (ext, next_ext) = expect_tag(exts, 0x30)?;
                exts = next_ext;
                let (oid_el, mut ext_body) = expect_tag(ext.content, 0x06)?;
                if ext_body.first() == Some(&0x01) {
                    let (_, after_bool) = read_der_element(ext_body)?;
                    ext_body = after_bool;
                }
                let (val_el, ext_tail) = expect_tag(ext_body, 0x04)?;
                if !ext_tail.is_empty() {
                    bail!("Extension 字段格式无效");
                }
                match oid_el.content {
                    // BasicConstraints: 2.5.29.19
                    [0x55, 0x1d, 0x13] => {
                        let (bc_seq, _) = expect_tag(val_el.content, 0x30)?;
                        if bc_seq.content.first() == Some(&0x01) {
                            let (ca_bool, _) = expect_tag(bc_seq.content, 0x01)?;
                            if ca_bool.content.len() == 1 && ca_bool.content[0] != 0 {
                                is_ca = true;
                            }
                        }
                    }
                    // KeyUsage: 2.5.29.15
                    [0x55, 0x1d, 0x0f] => {
                        let (bits, _) = expect_tag(val_el.content, 0x03)?;
                        if bits.content.len() >= 2 {
                            let first_byte = bits.content[1];
                            if first_byte & 0x80 != 0 {
                                digital_signature = true;
                            }
                            if first_byte & 0x04 != 0 {
                                key_cert_sign = true;
                            }
                        }
                    }
                    // ExtKeyUsage: 2.5.29.37
                    [0x55, 0x1d, 0x25] => {
                        let (eku_seq, _) = expect_tag(val_el.content, 0x30)?;
                        let mut oids = eku_seq.content;
                        while !oids.is_empty() {
                            let (eku_oid, rest_oids) = expect_tag(oids, 0x06)?;
                            oids = rest_oids;
                            if eku_oid.content == [0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01] {
                                server_auth = true;
                            }
                        }
                    }
                    // SubjectAltName: 2.5.29.17
                    [0x55, 0x1d, 0x11] => {
                        let (san_seq, _) = expect_tag(val_el.content, 0x30)?;
                        let mut names = san_seq.content;
                        while !names.is_empty() {
                            let (gn, rest_names) = read_der_element(names)?;
                            names = rest_names;
                            match gn.tag {
                                0x82 => {
                                    let dns = std::str::from_utf8(gn.content)
                                        .context("SAN DNS 非有效 UTF-8")?;
                                    san_dns.push(dns.to_string());
                                }
                                0x87 => match gn.content.len() {
                                    4 => {
                                        let octets: [u8; 4] = gn.content.try_into()?;
                                        san_ips.push(IpAddr::V4(Ipv4Addr::from(octets)));
                                    }
                                    16 => {
                                        let octets: [u8; 16] = gn.content.try_into()?;
                                        san_ips.push(IpAddr::V6(Ipv6Addr::from(octets)));
                                    }
                                    _ => bail!("SAN IP 长度无效"),
                                },
                                _ => {}
                            }
                        }
                    }
                    _ => {}
                }
            }
        }
    }

    Ok(ParsedCertInfo {
        serial_number,
        spki_der,
        spki_sha256,
        not_before_unix,
        not_after_unix,
        is_ca,
        digital_signature,
        key_cert_sign,
        server_auth,
        san_dns,
        san_ips,
    })
}

fn parse_x509_time(el: &DerElement<'_>) -> Result<i64> {
    let text = std::str::from_utf8(el.content).context("证书时间非 UTF-8")?;
    let (year, rest) = match el.tag {
        0x17 => {
            if text.len() != 13 || !text.ends_with('Z') {
                bail!("UTCTime 格式无效：{text}");
            }
            let yy: i32 = text[0..2].parse()?;
            let year = if yy >= 50 { 1900 + yy } else { 2000 + yy };
            (year, &text[2..12])
        }
        0x18 => {
            if text.len() != 15 || !text.ends_with('Z') {
                bail!("GeneralizedTime 格式无效：{text}");
            }
            let year: i32 = text[0..4].parse()?;
            (year, &text[4..14])
        }
        other => bail!("不支持的证书时间标签 0x{other:02x}"),
    };
    let month: u32 = rest[0..2].parse()?;
    let day: u32 = rest[2..4].parse()?;
    let hour: u32 = rest[4..6].parse()?;
    let minute: u32 = rest[6..8].parse()?;
    let second: u32 = rest[8..10].parse()?;
    if !(1..=12).contains(&month)
        || !(1..=31).contains(&day)
        || hour > 23
        || minute > 59
        || second > 60
    {
        bail!("证书时间字段超出范围：{text}");
    }
    let days = days_from_civil(year, month, day);
    Ok(days * 86_400 + i64::from(hour) * 3_600 + i64::from(minute) * 60 + i64::from(second))
}

/// Howard Hinnant 公曆轉自 1970-01-01 起的天數。
fn days_from_civil(year: i32, month: u32, day: u32) -> i64 {
    let y = i64::from(year) - i64::from(month <= 2);
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let m = i64::from(month);
    let doy = (153 * (m + if m > 2 { -3 } else { 9 }) + 2) / 5 + i64::from(day) - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::{Ipv4Addr, Ipv6Addr};

    fn fixed_time(unix_secs: u64) -> SystemTime {
        UNIX_EPOCH + Duration::from_secs(unix_secs)
    }

    #[test]
    fn cert_der_spki_san_usages_validity_debug_redaction_and_server_config_work() {
        let dir = tempfile::tempdir().unwrap();
        let store = TlsKeyStore::new(dir.path());
        let synth_key = generate_p256_pkcs8_der().unwrap();
        let host = random_service_host();
        assert!(validate_service_host(&host));
        let san = CertSan::new(
            host.clone(),
            [
                IpAddr::V4(Ipv4Addr::LOCALHOST),
                IpAddr::V6(Ipv6Addr::LOCALHOST),
            ],
        )
        .unwrap();
        let now = fixed_time(1_765_000_000);

        let staged = store
            .stage_new_generation_with_key_pkcs8(synth_key.as_slice(), &san, now)
            .unwrap();
        let material = staged.mark_committed();

        // Debug 僅印世代與指紋，絕不包含私鑰原始內容。
        let debug_text = format!("{material:?}");
        assert!(debug_text.contains(&material.generation));
        assert!(debug_text.contains(&material.spki_sha256_base64url()));
        assert!(!debug_text.contains("key_pkcs8_der"));

        // 核對 DER SPKI 與私鑰公鑰完全一致，以及 base64url 與 8 組大寫 hex 指紋格式。
        let kp = KeyPair::from_pkcs8_der_and_sign_algo(
            &PrivatePkcs8KeyDer::from(synth_key.as_slice()),
            &PKCS_ECDSA_P256_SHA256,
        )
        .unwrap();
        assert_eq!(material.spki_der(), kp.public_key_der().as_slice());
        let expected_hash: [u8; 32] = Sha256::digest(kp.public_key_der()).into();
        assert_eq!(material.spki_sha256(), expected_hash);
        assert_eq!(
            material.spki_sha256_base64url(),
            URL_SAFE_NO_PAD.encode(expected_hash)
        );
        let groups = material.spki_sha256_groups();
        assert_eq!(groups.len(), 8);
        assert!(groups.iter().all(|g| g.len() == 8
            && g.bytes()
                .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_lowercase())));

        let info = &material.cert_info;
        assert!(!info.serial_number.is_empty());
        assert!(!info.is_ca);
        assert!(!info.key_cert_sign);
        assert!(info.digital_signature);
        assert!(info.server_auth);
        assert!(material.matches_san(&san));
        assert_eq!(
            info.not_before_unix,
            1_765_000_000 - NOT_BEFORE_SKEW_SECS as i64
        );
        assert_eq!(
            info.not_after_unix,
            1_765_000_000 + CERT_LIFETIME_SECS as i64
        );

        let day_75 = fixed_time(1_765_000_000 + 75 * 86_400);
        let day_76 = fixed_time(1_765_000_000 + 76 * 86_400);
        assert!(!material.needs_renewal(day_75));
        assert!(material.needs_renewal(day_76));

        let cfg = material.build_server_config().unwrap();
        assert_eq!(cfg.max_early_data_size, 0);
        assert_eq!(cfg.alpn_protocols, vec![b"http/1.1".to_vec()]);

        #[cfg(unix)]
        {
            let g_mode = fs::symlink_metadata(store.guidance_dir())
                .unwrap()
                .permissions()
                .mode()
                & 0o777;
            let k_mode = fs::symlink_metadata(store.keys_dir())
                .unwrap()
                .permissions()
                .mode()
                & 0o777;
            let gen_dir = store.generation_dir(&material.generation).unwrap();
            let gen_mode = fs::symlink_metadata(&gen_dir).unwrap().permissions().mode() & 0o777;
            let key_mode = fs::symlink_metadata(gen_dir.join(KEY_FILE))
                .unwrap()
                .permissions()
                .mode()
                & 0o777;
            let cert_mode = fs::symlink_metadata(gen_dir.join(CERT_FILE))
                .unwrap()
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(g_mode, 0o700);
            assert_eq!(k_mode, 0o700);
            assert_eq!(gen_mode, 0o700);
            assert_eq!(key_mode, 0o600);
            assert_eq!(cert_mode, 0o600);
        }
    }

    #[test]
    fn same_key_renewal_preserves_spki_rotates_serial_and_stages_before_commit() {
        let dir = tempfile::tempdir().unwrap();
        let store = TlsKeyStore::new(dir.path());
        let san1 =
            CertSan::new("tap-code-aabbcc.local", [IpAddr::V4(Ipv4Addr::LOCALHOST)]).unwrap();
        let t0 = fixed_time(1_765_000_000);
        let original = store
            .stage_new_generation(&san1, t0)
            .unwrap()
            .mark_committed();
        let gen_dir = store.generation_dir(&original.generation).unwrap();
        let disk_cert_before = fs::read(gen_dir.join(CERT_FILE)).unwrap();

        let san2 = CertSan::new(
            "tap-code-aabbcc.local",
            [
                IpAddr::V4(Ipv4Addr::LOCALHOST),
                IpAddr::V6(Ipv6Addr::LOCALHOST),
            ],
        )
        .unwrap();
        let t1 = fixed_time(1_765_000_000 + 80 * 86_400);
        assert!(original.needs_renewal(t1));

        // 暫備續簽後若放棄（模擬綁埠或 CAS 失敗），磁碟原 cert.der 完好且暫存檔已自動清除。
        {
            let staged_drop = store
                .stage_renew_cert_same_key(&original.generation, &san2, t1)
                .unwrap();
            assert!(staged_drop.tmp_cert_path.exists());
            assert_eq!(fs::read(gen_dir.join(CERT_FILE)).unwrap(), disk_cert_before);
        }
        assert_eq!(fs::read(gen_dir.join(CERT_FILE)).unwrap(), disk_cert_before);
        assert!(fs::read_dir(&gen_dir).unwrap().all(|e| !e
            .unwrap()
            .file_name()
            .to_string_lossy()
            .starts_with(TMP_CERT_PREFIX)));

        // 正式提交續簽：SPKI 不變、序號全新、SAN 與有效期已更新。
        let renewed = store
            .stage_renew_cert_same_key(&original.generation, &san2, t1)
            .unwrap()
            .commit()
            .unwrap();
        assert_eq!(renewed.generation, original.generation);
        assert_eq!(renewed.spki_sha256(), original.spki_sha256());
        assert_eq!(renewed.spki_der(), original.spki_der());
        assert_ne!(
            renewed.cert_info.serial_number,
            original.cert_info.serial_number
        );
        assert!(renewed.matches_san(&san2));
        assert!(!renewed.needs_renewal(t1));
        assert_ne!(renewed.cert_der, original.cert_der);

        let reloaded = store.load_generation(&original.generation).unwrap();
        assert_eq!(reloaded.spki_sha256(), original.spki_sha256());
        assert_eq!(
            reloaded.cert_info.serial_number,
            renewed.cert_info.serial_number
        );
        assert!(reloaded.matches_san(&san2));
    }

    #[test]
    fn staged_generation_auto_rolls_back_on_drop() {
        let dir = tempfile::tempdir().unwrap();
        let store = TlsKeyStore::new(dir.path());
        let san = CertSan::new("tap-code-drop01.local", [IpAddr::V4(Ipv4Addr::LOCALHOST)]).unwrap();
        let now = fixed_time(1_765_000_000);
        let leaked_path;
        {
            let staged = store.stage_new_generation(&san, now).unwrap();
            leaked_path = store.generation_dir(&staged.material.generation).unwrap();
            assert!(leaked_path.exists());
        }
        // 未呼叫 mark_committed() 時 Drop 應自動清除未提交世代目錄。
        assert!(!leaked_path.exists());
    }

    #[cfg(unix)]
    #[test]
    fn rejects_symlinks_loose_permissions_unexpected_owner_and_key_cert_mismatch() {
        use std::os::unix::fs::symlink;

        let dir = tempfile::tempdir().unwrap();
        let store = TlsKeyStore::new(dir.path());
        let san = CertSan::new("tap-code-112233.local", [IpAddr::V4(Ipv4Addr::LOCALHOST)]).unwrap();
        let now = fixed_time(1_765_000_000);
        let loaded = store
            .stage_new_generation(&san, now)
            .unwrap()
            .mark_committed();
        let gen_dir = store.generation_dir(&loaded.generation).unwrap();

        // 0. 非預期擁有者被拒。
        let wrong_uid = current_euid().wrapping_add(1);
        let other_owner_store = TlsKeyStore::new(dir.path()).with_expected_uid_for_test(wrong_uid);
        assert!(other_owner_store
            .load_generation(&loaded.generation)
            .is_err());
        assert!(other_owner_store.stage_new_generation(&san, now).is_err());

        // 1. 寬權限 key.pk8 (0644) 被拒。
        fs::set_permissions(gen_dir.join(KEY_FILE), fs::Permissions::from_mode(0o644)).unwrap();
        assert!(store.load_generation(&loaded.generation).is_err());
        fs::set_permissions(gen_dir.join(KEY_FILE), fs::Permissions::from_mode(0o600)).unwrap();
        assert!(store.load_generation(&loaded.generation).is_ok());

        // 2. 寬權限目錄 (0755) 被拒。
        fs::set_permissions(&gen_dir, fs::Permissions::from_mode(0o755)).unwrap();
        assert!(store.load_generation(&loaded.generation).is_err());
        fs::set_permissions(&gen_dir, fs::Permissions::from_mode(0o700)).unwrap();

        // 3. 符號連結檔案被拒。
        let outside = dir.path().join("outside.pk8");
        fs::write(&outside, loaded.key_pkcs8_der.as_slice()).unwrap();
        fs::set_permissions(&outside, fs::Permissions::from_mode(0o600)).unwrap();
        fs::remove_file(gen_dir.join(KEY_FILE)).unwrap();
        symlink(&outside, gen_dir.join(KEY_FILE)).unwrap();
        assert!(store.load_generation(&loaded.generation).is_err());

        // 4. key / cert 不相符被拒。
        fs::remove_file(gen_dir.join(KEY_FILE)).unwrap();
        let other_key = generate_p256_pkcs8_der().unwrap();
        write_secure_file_exclusive(
            &gen_dir.join(KEY_FILE),
            other_key.as_slice(),
            current_euid(),
        )
        .unwrap();
        assert!(store.load_generation(&loaded.generation).is_err());

        // 5. connection-guidance/ 為符號連結時拒絕初始化與寫入。
        let dir2 = tempfile::tempdir().unwrap();
        let target_dir = dir2.path().join("real-target");
        fs::create_dir(&target_dir).unwrap();
        fs::set_permissions(&target_dir, fs::Permissions::from_mode(0o700)).unwrap();
        symlink(&target_dir, dir2.path().join(GUIDANCE_DIR)).unwrap();
        let store2 = TlsKeyStore::new(dir2.path());
        assert!(store2.stage_new_generation(&san, now).is_err());
    }

    #[test]
    fn cleanup_removes_unreferenced_generations_and_tmp_artifacts_only() {
        let dir = tempfile::tempdir().unwrap();
        let store = TlsKeyStore::new(dir.path());
        let san = CertSan::new("tap-code-445566.local", [IpAddr::V4(Ipv4Addr::LOCALHOST)]).unwrap();
        let now = fixed_time(1_765_000_000);

        let g1 = store
            .stage_new_generation(&san, now)
            .unwrap()
            .mark_committed();
        let g2 = store
            .stage_new_generation(&san, now)
            .unwrap()
            .mark_committed();
        #[cfg(unix)]
        let uid = current_euid();
        #[cfg(not(unix))]
        let uid = 0u32;
        let stray_tmp_dir = store.keys_dir().join(format!("{TMP_GEN_PREFIX}deadbeef"));
        create_private_dir_exclusive(&stray_tmp_dir, uid).unwrap();
        let active_dir = store.generation_dir(&g2.generation).unwrap();
        let stray_tmp_cert = active_dir.join(format!("{TMP_CERT_PREFIX}abcd"));
        write_secure_file_exclusive(&stray_tmp_cert, b"partial", uid).unwrap();

        let removed = store.cleanup_unreferenced(Some(&g2.generation)).unwrap();
        assert_eq!(removed, 3);
        assert!(!store.generation_dir(&g1.generation).unwrap().exists());
        assert!(!stray_tmp_dir.exists());
        assert!(!stray_tmp_cert.exists());
        assert!(store.load_generation(&g2.generation).is_ok());
    }
}
