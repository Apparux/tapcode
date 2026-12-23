//! 掃碼登入（配對）：登入著的裝置（多半是電腦）開一個限時、一次性的配對，畫成 QR code；手機掃了
//! 打開配對頁，送出它的名稱與一把只有它知道的鑰匙的雜湊（認領）；電腦上看到是哪台裝置、兩邊的
//! 核對數字一樣，按「允许」才簽發這台手機自己的裝置憑據（掛在開配對那台裝置的 token 底下，可以在
//! 裝置列表裡單獨撤銷）；手機拿鑰匙來領，領一次就沒了。
//!
//! QR code 裡只有配對碼，沒有任何長期的憑據；配對 5 分鐘內有效、只能認領一次，全都只在記憶體裡
//! （服務重新啟動就沒了）。另有 8 個字的短碼給主屏幕 App 手動輸入（iPhone 掃碼會在 Safari 打開，
//! 存不進主屏幕 App）。短碼猜錯太多次時暫停認領。
//!
//! 每台配對的裝置拿到自己的訪問凭据（名稱是裝置名稱，有效期在電腦上選），不跟電腦共用；撤銷、
//! 過期都只影響它自己。領取可以重試（手機切網路時回應丟了）：同一把鑰匙在寬限期內再領拿到同一把
//! 憑據；手機第一次用它連上後才算領走。寬限期內一直沒用的，撤銷掉，不留沒人用的憑據。

use crate::storage::{now, Store};
use anyhow::{bail, Result};
use rand::RngCore;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::sync::Mutex;
use subtle::ConstantTimeEq;

/// 配對多久有效。
const TTL_MS: u64 = 5 * 60_000;
/// 手動輸入的短碼用的字（去掉容易看錯的 0、O、1、I、L）：8 個字約 39 位元。
const SHORT_ALPHABET: &[u8] = b"23456789ABCDEFGHJKMNPQRSTUVWXYZ";
const SHORT_LENGTH: usize = 8;
/// 每分鐘清一次過期的配對（允許了卻一直沒用上的撤銷掉）。
pub fn spawn(state: std::sync::Arc<crate::AppState>) {
    tokio::spawn(async move {
        let mut shutdown = state.shutdown.subscribe();
        let mut tick = tokio::time::interval(std::time::Duration::from_secs(60));
        loop {
            tokio::select! {
                _ = shutdown.changed() => break,
                _ = tick.tick() => {}
            }
            let state = std::sync::Arc::clone(&state);
            let _ = tokio::task::spawn_blocking(move || state.pairings.prune(&state.store)).await;
        }
    });
}

/// 同時開著的配對最多幾個。
const LIMIT: usize = 16;
/// 認領時配對碼不對：最近 10 分鐘錯這麼多次就暫停認領（猜短碼）。
const MAX_FAILURES: usize = 30;
const FAILURE_WINDOW_MS: u64 = 10 * 60_000;
/// 允許之後多久還沒用上就撤銷（手機一直沒領到）。
const GRACE_MS: u64 = 10 * 60_000;
/// 裝置名稱、瀏覽器說明的長度上限（字）。
const NAME_LIMIT: usize = 64;
const AGENT_LIMIT: usize = 300;

#[derive(Default)]
pub struct Pairings {
    inner: Mutex<Inner>,
    /// 允許了、手機還沒用上的有幾個：驗證每個請求時先看這個，沒有就不必鎖。
    waiting: std::sync::atomic::AtomicUsize,
    /// 配對變了（開了、手機認領、允許、拒絕、領走、取消）就加一：事件連線告訴開著配對的頁面，
    /// 頁面不必每秒來問。
    revision: std::sync::atomic::AtomicU64,
}

#[derive(Default)]
struct Inner {
    entries: Vec<Entry>,
    failures: Vec<u64>,
    nearby_failures: Vec<(u64, std::net::IpAddr)>,
}

struct Entry {
    id: String,
    /// QR code 裡的配對碼（128 位元）。
    code: String,
    /// 手動輸入的短碼。
    short: String,
    /// 簽發的裝置憑據掛在哪個 token 底下（開配對的那台裝置的）。
    token_id: String,
    /// 開配對的裝置（手機上顯示「在 XX 上确认」）。
    by: String,
    expires_at: u64,
    claim: Option<Claim>,
    state: State,
}

struct Claim {
    name: String,
    agent: Option<String>,
    /// 手機那把鑰匙的 SHA-256。
    verifier: [u8; 32],
    at: u64,
}

enum State {
    Waiting,
    Claimed,
    /// 允許了：簽發的訪問凭据（`token`）與它底下這台裝置的憑據；手機用上之前可以重領。
    Approved {
        token: String,
        device: String,
        secret: String,
        at: u64,
    },
    Collected,
    Rejected,
}

impl State {
    fn name(&self) -> &'static str {
        match self {
            State::Waiting => "waiting",
            State::Claimed => "claimed",
            State::Approved { .. } => "approved",
            State::Collected => "collected",
            State::Rejected => "rejected",
        }
    }
}

fn random_hex(bytes: usize) -> String {
    let mut buffer = vec![0u8; bytes];
    rand::thread_rng().fill_bytes(&mut buffer);
    buffer.iter().map(|byte| format!("{byte:02x}")).collect()
}

fn random_short() -> String {
    let mut buffer = [0u8; SHORT_LENGTH];
    rand::thread_rng().fill_bytes(&mut buffer);
    buffer
        .iter()
        .map(|byte| SHORT_ALPHABET[*byte as usize % SHORT_ALPHABET.len()] as char)
        .collect()
}

/// 兩邊畫面上的核對數字（4 位）：手機鑰匙的雜湊算出來的，電腦上看到的跟手機上的一樣才是同一台。
pub fn check_digits(verifier: &[u8; 32]) -> String {
    format!(
        "{:04}",
        u16::from_be_bytes([verifier[0], verifier[1]]) % 10_000
    )
}

/// 短碼照手動輸入的樣子整理：去掉空白與連字號、轉大寫。
fn normalize(code: &str) -> String {
    code.chars()
        .filter(|letter| !letter.is_whitespace() && *letter != '-')
        .flat_map(char::to_uppercase)
        .collect()
}

fn decode_hex32(text: &str) -> Option<[u8; 32]> {
    if text.len() != 64 {
        return None;
    }
    let mut out = [0u8; 32];
    for (index, slot) in out.iter_mut().enumerate() {
        *slot = u8::from_str_radix(text.get(index * 2..index * 2 + 2)?, 16).ok()?;
    }
    Some(out)
}

fn clip(text: &str, limit: usize) -> String {
    text.trim().chars().take(limit).collect()
}

impl Pairings {
    /// 開一個配對（登入著的裝置）：傳回配對碼、短碼與到期時間。
    fn changed(&self) {
        self.revision
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        crate::events::notify();
    }

    /// 配對變了幾次（見 `revision` 欄位）。
    pub fn revision(&self) -> u64 {
        self.revision.load(std::sync::atomic::Ordering::Relaxed)
    }

    pub fn open(&self, token_id: &str, by: &str) -> Result<Value> {
        let mut inner = self.inner.lock().unwrap();
        let at = now();
        inner
            .entries
            .retain(|entry| entry.expires_at > at || matches!(entry.state, State::Approved { .. }));
        if inner.entries.len() >= LIMIT {
            bail!("同时进行的配对太多了，稍后再试");
        }
        let entry = Entry {
            id: random_hex(16),
            code: random_hex(16),
            short: random_short(),
            token_id: token_id.to_string(),
            by: clip(by, NAME_LIMIT),
            expires_at: at + TTL_MS,
            claim: None,
            state: State::Waiting,
        };
        let reply = json!({
            "id": entry.id,
            "code": entry.code,
            "short": entry.short,
            "expiresAt": entry.expires_at,
        });
        inner.entries.push(entry);
        self.changed();
        Ok(reply)
    }

    /// 配對的狀態（只有同一個 token 底下的裝置看得到）。
    pub fn status(&self, id: &str, token_id: &str) -> Option<Value> {
        let inner = self.inner.lock().unwrap();
        let entry = inner
            .entries
            .iter()
            .find(|entry| entry.id == id && entry.token_id == token_id)?;
        let expired =
            entry.expires_at <= now() && !matches!(entry.state, State::Collected | State::Rejected);
        Some(json!({
            "state": if expired { "expired" } else { entry.state.name() },
            "expiresAt": entry.expires_at,
            "claim": entry.claim.as_ref().map(|claim| json!({
                "name": claim.name,
                "agent": claim.agent,
                "at": claim.at,
                "check": check_digits(&claim.verifier),
            })),
        }))
    }

    /// 允許：給認領的那台裝置簽發它自己的訪問凭据（名稱可以在電腦上改，`expires_at` 是到期時間，
    /// None 是永久），再用它建這台裝置的憑據。
    pub fn approve(
        &self,
        id: &str,
        token_id: &str,
        name: &str,
        expires_at: Option<u64>,
        store: &Store,
    ) -> Result<Value> {
        let mut inner = self.inner.lock().unwrap();
        let Some(entry) = inner
            .entries
            .iter_mut()
            .find(|entry| entry.id == id && entry.token_id == token_id)
        else {
            bail!("配对不存在或已过期");
        };
        if entry.expires_at <= now() {
            bail!("配对已过期，重新生成二维码");
        }
        if !matches!(entry.state, State::Claimed) {
            bail!("还没有设备扫码，或已经处理过了");
        }
        let claim = entry.claim.as_ref().expect("认领过");
        let name = if name.trim().is_empty() {
            claim.name.clone()
        } else {
            clip(name, NAME_LIMIT)
        };
        let access = store.create_pairing_token(&name, expires_at)?;
        let token = access["id"].as_str().unwrap_or_default().to_string();
        let created = match store.create_device(&token, &name, claim.agent.as_deref()) {
            Ok(created) => created,
            Err(error) => {
                let _ = store.revoke(&token);
                return Err(error);
            }
        };
        let device = created["id"].as_str().unwrap_or_default().to_string();
        let secret = created["secret"].as_str().unwrap_or_default().to_string();
        self.changed();
        entry.state = State::Approved {
            token: token.clone(),
            device: device.clone(),
            secret,
            at: now(),
        };
        self.waiting
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        Ok(json!({ "device": device, "token": token, "name": name, "expiresAt": expires_at }))
    }

    /// 某把裝置憑據用上了（每個驗證過的請求）：是配對發出去還沒用上的，就算手機領走了。
    pub fn seen(&self, device: &str) {
        if self.waiting.load(std::sync::atomic::Ordering::Relaxed) == 0 {
            return;
        }
        let mut inner = self.inner.lock().unwrap();
        for entry in &mut inner.entries {
            if matches!(&entry.state, State::Approved { device: issued, .. } if issued == device) {
                entry.state = State::Collected;
                self.changed();
                self.waiting
                    .fetch_sub(1, std::sync::atomic::Ordering::Relaxed);
            }
        }
    }

    /// 清掉過期的配對；允許後寬限期內一直沒用上的，撤銷發出去的訪問凭据。
    pub fn prune(&self, store: &Store) {
        self.prune_at(store, now());
    }

    fn prune_at(&self, store: &Store, at: u64) {
        let mut revoke = Vec::new();
        {
            let mut inner = self.inner.lock().unwrap();
            inner.entries.retain(|entry| match &entry.state {
                State::Approved {
                    token,
                    at: approved,
                    ..
                } => {
                    if at.saturating_sub(*approved) < GRACE_MS {
                        return true;
                    }
                    revoke.push(token.clone());
                    false
                }
                _ => entry.expires_at > at,
            });
        }
        for token in revoke {
            self.waiting
                .fetch_sub(1, std::sync::atomic::Ordering::Relaxed);
            let _ = store.revoke(&token);
        }
    }

    /// 拒絕：認領的那台裝置領不到憑據。
    pub fn reject(&self, id: &str, token_id: &str) -> bool {
        let mut inner = self.inner.lock().unwrap();
        match inner
            .entries
            .iter_mut()
            .find(|entry| entry.id == id && entry.token_id == token_id)
        {
            Some(entry) => {
                entry.state = State::Rejected;
                self.changed();
                true
            }
            None => false,
        }
    }

    /// 不配對了（關掉二維碼）。
    pub fn cancel(&self, id: &str, token_id: &str) {
        self.inner
            .lock()
            .unwrap()
            .entries
            .retain(|entry| !(entry.id == id && entry.token_id == token_id));
        self.changed();
    }

    /// 手機認領（不需要登入）：配對碼或短碼、它的名稱與鑰匙的雜湊。傳回開配對的裝置與核對數字。
    pub fn claim(
        &self,
        code: &str,
        name: &str,
        agent: Option<&str>,
        verifier: &str,
    ) -> Result<Value> {
        self.claim_from(None, code, name, agent, verifier)
    }
    pub(crate) fn claim_from(
        &self,
        peer: Option<std::net::IpAddr>,
        code: &str,
        name: &str,
        agent: Option<&str>,
        verifier: &str,
    ) -> Result<Value> {
        let verifier = decode_hex32(verifier).ok_or_else(|| anyhow::anyhow!("请求无效"))?;
        let mut inner = self.inner.lock().unwrap();
        let at = now();
        let limited = if let Some(ip) = peer {
            inner
                .nearby_failures
                .retain(|(t, _)| at.saturating_sub(*t) <= FAILURE_WINDOW_MS);
            inner.nearby_failures.len() >= MAX_FAILURES
                || inner
                    .nearby_failures
                    .iter()
                    .filter(|(_, p)| *p == ip)
                    .count()
                    >= 10
        } else {
            inner
                .failures
                .retain(|t| at.saturating_sub(*t) <= FAILURE_WINDOW_MS);
            inner.failures.len() >= MAX_FAILURES
        };
        if limited {
            bail!("配对码错误次数太多，请稍后再试");
        }
        let short = normalize(code);
        let found = inner.entries.iter_mut().find(|entry| {
            entry.expires_at > at
                && (bool::from(entry.code.as_bytes().ct_eq(code.trim().as_bytes()))
                    || bool::from(entry.short.as_bytes().ct_eq(short.as_bytes())))
        });
        let Some(entry) = found else {
            if let Some(ip) = peer {
                inner.nearby_failures.push((at, ip))
            } else {
                inner.failures.push(at)
            }
            bail!("配对码无效或已过期");
        };
        if let Some(claim) = &entry.claim {
            // 同一台（同一把鑰匙）重送認領：回應在切網路時丟了。照樣回答，不算錯。
            if bool::from(claim.verifier.ct_eq(&verifier)) {
                return Ok(json!({
                    "by": entry.by,
                    "check": check_digits(&verifier),
                    "expiresAt": entry.expires_at,
                }));
            }
            bail!("这个配对已经被其他设备使用，请在电脑上重新生成");
        }
        let name = clip(name, NAME_LIMIT);
        entry.claim = Some(Claim {
            name: if name.is_empty() {
                "新设备".into()
            } else {
                name
            },
            agent: agent.map(|agent| clip(agent, AGENT_LIMIT)),
            verifier,
            at,
        });
        entry.state = State::Claimed;
        self.changed();
        Ok(json!({
            "by": entry.by,
            "check": check_digits(&verifier),
            "expiresAt": entry.expires_at,
        }))
    }

    /// 手機來領憑據：鑰匙對得上、電腦上已經允許才給，給一次就沒了。
    pub fn collect(&self, code: &str, secret: &str) -> Result<Value> {
        let digest: [u8; 32] = Sha256::digest(secret.trim().as_bytes()).into();
        let inner = self.inner.lock().unwrap();
        let at = now();
        let short = normalize(code);
        let Some(entry) = inner.entries.iter().find(|entry| {
            bool::from(entry.code.as_bytes().ct_eq(code.trim().as_bytes()))
                || bool::from(entry.short.as_bytes().ct_eq(short.as_bytes()))
        }) else {
            bail!("配对码无效或已过期");
        };
        let owned = entry
            .claim
            .as_ref()
            .is_some_and(|claim| bool::from(claim.verifier.ct_eq(&digest)));
        if !owned {
            bail!("这不是认领这个配对的设备");
        }
        // 允許了：同一把鑰匙在手機用上之前可以重領（回應在切網路時丟了），拿到的是同一把。
        match &entry.state {
            State::Approved { device, secret, .. } => Ok(json!({
                "state": "approved",
                "device": device,
                "token": secret,
            })),
            State::Rejected => bail!("电脑上拒绝了这次配对"),
            State::Collected => bail!("凭据已经领过了"),
            _ if entry.expires_at > at => Ok(json!({ "state": "waiting" })),
            _ => bail!("配对已过期，请在电脑上重新生成"),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hex(bytes: &[u8]) -> String {
        bytes.iter().map(|byte| format!("{byte:02x}")).collect()
    }

    fn store() -> (tempfile::TempDir, Store, String) {
        let directory = tempfile::tempdir().unwrap();
        let store = Store::open(directory.path()).unwrap();
        let token = store.create_token("电脑").unwrap();
        let token_id = token["id"].as_str().unwrap().to_string();
        (directory, store, token_id)
    }

    #[test]
    fn a_phone_gets_its_own_credential_once_after_the_desktop_approves() {
        let (_directory, store, token_id) = store();
        let pairings = Pairings::default();
        let opened = pairings.open(&token_id, "Mac · Chrome").unwrap();
        let (id, code) = (
            opened["id"].as_str().unwrap(),
            opened["code"].as_str().unwrap(),
        );
        let secret = "a".repeat(64);
        let verifier: [u8; 32] = Sha256::digest(secret.as_bytes()).into();
        // 配對每變一次（開了、認領、允許）版本就加一：事件連線靠它告訴開著配對的頁面，頁面不必每秒來問
        let opened_at = pairings.revision();
        assert!(opened_at > 0);
        // 還沒認領：領不到；別的 token 看不到這個配對
        assert!(pairings.collect(code, &secret).is_err());
        assert!(pairings.status(id, "other").is_none());
        let claimed = pairings
            .claim(
                code,
                "iPhone · Safari",
                Some("Mozilla/5.0 (iPhone)"),
                &hex(&verifier),
            )
            .unwrap();
        assert_eq!(claimed["by"], "Mac · Chrome");
        let claimed_at = pairings.revision();
        assert!(claimed_at > opened_at);
        let status = pairings.status(id, &token_id).unwrap();
        assert_eq!(status["state"], "claimed");
        // 兩邊的核對數字一樣
        assert_eq!(status["claim"]["check"], claimed["check"]);
        // 另一台裝置不能再認領，也不能用別的鑰匙領
        assert!(pairings
            .claim(code, "偷看的", None, &hex(&[1; 32]))
            .is_err());
        assert_eq!(pairings.collect(code, &secret).unwrap()["state"], "waiting");
        let approved = pairings
            .approve(id, &token_id, "我的 iPhone", None, &store)
            .unwrap();
        assert!(pairings.revision() > claimed_at);
        assert!(pairings.collect(code, &"b".repeat(64)).is_err());
        let collected = pairings.collect(code, &secret).unwrap();
        assert_eq!(collected["device"], approved["device"]);
        // 回應丟了再領：拿到同一把
        assert_eq!(
            pairings.collect(code, &secret).unwrap()["token"],
            collected["token"]
        );
        let credential = store
            .authenticate(collected["token"].as_str().unwrap())
            .unwrap();
        assert!(credential.device);
        // 這台裝置有自己的訪問凭据，不跟電腦共用
        assert_ne!(credential.token_id, token_id);
        assert_eq!(credential.token_id, approved["token"].as_str().unwrap());
        // 第一次用上之後就領不到了
        pairings.seen(&credential.id);
        assert!(pairings.collect(code, &secret).is_err());
        assert_eq!(
            pairings.status(id, &token_id).unwrap()["state"],
            "collected"
        );
    }

    #[test]
    fn an_unused_credential_is_revoked_after_the_grace_period() {
        let (_directory, store, token_id) = store();
        let pairings = Pairings::default();
        let opened = pairings.open(&token_id, "电脑").unwrap();
        let (id, code) = (
            opened["id"].as_str().unwrap(),
            opened["code"].as_str().unwrap(),
        );
        let secret = "d".repeat(64);
        let verifier: [u8; 32] = Sha256::digest(secret.as_bytes()).into();
        pairings.claim(code, "iPad", None, &hex(&verifier)).unwrap();
        let in_a_week = now() + 7 * 86_400_000;
        let approved = pairings
            .approve(id, &token_id, "", Some(in_a_week), &store)
            .unwrap();
        let issued = pairings.collect(code, &secret).unwrap()["token"]
            .as_str()
            .unwrap()
            .to_string();
        assert!(store.authenticate(&issued).is_some());
        // 寬限期內還在
        pairings.prune_at(&store, now() + GRACE_MS / 2);
        assert!(store.authenticate(&issued).is_some());
        // 寬限期過了還沒用上：撤銷
        pairings.prune_at(&store, now() + GRACE_MS + 1);
        assert!(store.authenticate(&issued).is_none());
        let tokens = store.tokens().unwrap();
        assert!(!tokens
            .as_array()
            .unwrap()
            .iter()
            .any(|token| token["id"] == approved["token"]));
    }

    #[test]
    fn short_codes_rejections_and_guessing() {
        let (_directory, store, token_id) = store();
        let pairings = Pairings::default();
        let opened = pairings.open(&token_id, "电脑").unwrap();
        let (id, short) = (
            opened["id"].as_str().unwrap(),
            opened["short"].as_str().unwrap(),
        );
        let secret = "c".repeat(64);
        let verifier: [u8; 32] = Sha256::digest(secret.as_bytes()).into();
        // 短碼小寫、加了連字號也認得
        let typed = format!("{}-{}", &short[..4], &short[4..]).to_lowercase();
        let claimed = pairings
            .claim(&typed, "iPad", None, &hex(&verifier))
            .unwrap();
        // 同一把鑰匙重送認領（回應丟了）：照樣回答同樣的核對數字；別的鑰匙認領不了
        assert_eq!(
            pairings
                .claim(short, "iPad", None, &hex(&verifier))
                .unwrap(),
            claimed
        );
        let other: [u8; 32] = Sha256::digest(b"someone else").into();
        assert!(pairings
            .claim(short, "别人", None, &hex(&other))
            .unwrap_err()
            .to_string()
            .contains("其他设备"));
        assert!(pairings.reject(id, &token_id));
        assert!(pairings.approve(id, &token_id, "", None, &store).is_err());
        assert!(pairings
            .collect(short, &secret)
            .unwrap_err()
            .to_string()
            .contains("拒绝"));
        // 猜錯太多次就暫停認領，連對的也不行
        let next = pairings.open(&token_id, "电脑").unwrap();
        for _ in 0..MAX_FAILURES {
            assert!(pairings
                .claim("ZZZZZZZZ", "猜", None, &hex(&verifier))
                .is_err());
        }
        let error = pairings
            .claim(
                next["code"].as_str().unwrap(),
                "手机",
                None,
                &hex(&verifier),
            )
            .unwrap_err();
        assert!(error.to_string().contains("太多"));
    }

    #[test]
    fn check_digits_are_four_digits() {
        assert_eq!(check_digits(&[0; 32]), "0000");
        assert_eq!(check_digits(&[0xff; 32]), "5535");
        assert_eq!(normalize(" ab-cd ef "), "ABCDEF");
    }
}

#[cfg(test)]
mod nearby_tests {
    use super::*;
    #[test]
    fn nearby_can_claim_after_original_failure_budget() {
        let p = Pairings::default();
        let code = p.open("fixture", "").unwrap()["code"]
            .as_str()
            .unwrap()
            .to_owned();
        let v = "0".repeat(64);
        for _ in 0..30 {
            assert!(p.claim("invalid", "", None, &v).is_err());
        }
        assert!(p.claim(&code, "", None, &v).is_err());
        assert!(p
            .claim_from(
                Some(std::net::Ipv4Addr::LOCALHOST.into()),
                &code,
                "",
                None,
                &v
            )
            .is_ok());
    }
    #[test]
    fn nearby_failure_window_does_not_pause_original() {
        let p = Pairings::default();
        let code = p.open("fixture", "name").unwrap()["code"]
            .as_str()
            .unwrap()
            .to_owned();
        let v = "a".repeat(64);
        for i in 1..=3 {
            let ip = Some(std::net::Ipv4Addr::new(127, 0, 1, i).into());
            for _ in 0..10 {
                assert!(p
                    .claim_from(ip, "invalid", "", None, &v)
                    .unwrap_err()
                    .to_string()
                    .contains("无效"));
            }
            assert!(p.claim_from(ip, &code, "", None, &v).is_err());
        }
        assert!(p.claim(&code, "", None, &v).is_ok());
        assert!(p.claim(&code, "", None, &"b".repeat(64)).is_err());
    }
}
