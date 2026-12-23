//! Web Push 協定（RFC 8030）本身：後端的 VAPID 身分（RFC 8292，ES256 簽的 JWT）與
//! 訊息加密（RFC 8291，`aes128gcm`）。只用純 Rust 的 RustCrypto 套件；送出用 rustls 的
//! HTTP 用戶端，不依賴 OpenSSL。要推什麼、什麼時候推見 `push`。

use aes_gcm::{
    aead::{Aead, KeyInit},
    Aes128Gcm, Nonce,
};
use anyhow::{anyhow, bail, Context, Result};
use base64::{
    alphabet,
    engine::{
        general_purpose::URL_SAFE_NO_PAD, DecodePaddingMode, GeneralPurpose, GeneralPurposeConfig,
    },
    Engine,
};
use hkdf::Hkdf;
use p256::{
    ecdsa::{signature::Signer, Signature, SigningKey},
    elliptic_curve::sec1::ToEncodedPoint,
    PublicKey, SecretKey,
};
use rand::{rngs::OsRng, RngCore};
use sha2::Sha256;

/// 加密內容的紀錄大小（RFC 8188 的 `rs`）；推送服務至少要收 4096 位元組。
const RECORD: u32 = 4096;
/// 明文上限：4096 − 標頭 86 − 填充分隔 1 − GCM 標籤 16（RFC 8291 第 4 節）。
pub const PLAINTEXT_LIMIT: usize = 3993;
/// JWT 的有效時間：RFC 8292 規定不超過 24 小時，Apple 超過一天就回 BadJwtToken。
const TOKEN_SECONDS: u64 = 12 * 3600;

/// 瀏覽器給的 base64url 有時帶 `=`、有時不帶，兩種都收。
const LENIENT: GeneralPurpose = GeneralPurpose::new(
    &alphabet::URL_SAFE,
    GeneralPurposeConfig::new().with_decode_padding_mode(DecodePaddingMode::Indifferent),
);

pub fn decode(text: &str) -> Result<Vec<u8>> {
    LENIENT
        .decode(text.trim())
        .map_err(|_| anyhow!("不是有效的 base64url"))
}

pub fn encode(bytes: &[u8]) -> String {
    URL_SAFE_NO_PAD.encode(bytes)
}

/// 裝置的公鑰必須是未壓縮的 P-256 點（65 位元組、0x04 開頭）。
pub fn valid_public_key(bytes: &[u8]) -> bool {
    bytes.len() == 65 && bytes[0] == 4 && PublicKey::from_sec1_bytes(bytes).is_ok()
}

/// 推送服務的來源（`scheme://host[:port]`），也就是 JWT 的 `aud`。
pub fn audience(endpoint: &str) -> Result<String> {
    let url = reqwest::Url::parse(endpoint).context("推送地址无效")?;
    let origin = url.origin();
    if !origin.is_tuple() {
        bail!("推送地址无效");
    }
    Ok(origin.ascii_serialization())
}

/// 後端自己的 VAPID 金鑰（P-256）：產生一次、存起來，之後一直用同一把——
/// 瀏覽器的訂閱綁在這把公鑰上，換了金鑰舊訂閱就全部失效。
pub struct Vapid {
    key: SigningKey,
    public: String,
}

impl Vapid {
    pub fn generate() -> Self {
        Self::from_key(SecretKey::random(&mut OsRng))
    }

    /// 從保存的 32 位元組私鑰還原。
    pub fn from_secret(bytes: &[u8]) -> Result<Self> {
        Ok(Self::from_key(
            SecretKey::from_slice(bytes).map_err(|_| anyhow!("VAPID 私钥无效"))?,
        ))
    }

    fn from_key(secret: SecretKey) -> Self {
        let public = encode(secret.public_key().to_encoded_point(false).as_bytes());
        Self {
            key: SigningKey::from(secret),
            public,
        }
    }

    /// 要保存的私鑰（32 位元組）。
    pub fn secret(&self) -> Vec<u8> {
        self.key.to_bytes().to_vec()
    }

    /// 給瀏覽器 `applicationServerKey` 的公鑰（base64url，未壓縮的 65 位元組）。
    pub fn public_key(&self) -> &str {
        &self.public
    }

    /// RFC 8292 的 JWT：`{"typ":"JWT","alg":"ES256"}`，宣告 `aud`、`exp`、`sub`，以 ES256 簽名。
    pub fn token(&self, audience: &str, subject: &str, expires: u64) -> String {
        let header = encode(br#"{"typ":"JWT","alg":"ES256"}"#);
        let claims = serde_json::json!({ "aud": audience, "exp": expires, "sub": subject });
        let input = format!("{header}.{}", encode(claims.to_string().as_bytes()));
        let signature: Signature = self.key.sign(input.as_bytes());
        format!("{input}.{}", encode(&signature.to_bytes()))
    }

    /// `Authorization: vapid t=<JWT>, k=<公鑰>`；`now` 是秒。
    pub fn authorization(&self, endpoint: &str, subject: &str, now: u64) -> Result<String> {
        let token = self.token(&audience(endpoint)?, subject, now + TOKEN_SECONDS);
        Ok(format!("vapid t={token}, k={}", self.public))
    }
}

/// RFC 8291：用裝置的公鑰（`p256dh`）與驗證密鑰（`auth`）加密一則訊息；
/// 每一則都用新的隨機 salt 與臨時金鑰，只有那台裝置解得開。
pub fn encrypt(p256dh: &[u8], auth: &[u8], plaintext: &[u8]) -> Result<Vec<u8>> {
    let mut salt = [0u8; 16];
    OsRng.fill_bytes(&mut salt);
    encrypt_with(
        p256dh,
        auth,
        plaintext,
        &salt,
        &SecretKey::random(&mut OsRng),
    )
}

/// 加密的本體（salt 與臨時金鑰由呼叫端給，測試用 RFC 的範例值核對）。
fn encrypt_with(
    p256dh: &[u8],
    auth: &[u8],
    plaintext: &[u8],
    salt: &[u8; 16],
    ephemeral: &SecretKey,
) -> Result<Vec<u8>> {
    if plaintext.len() > PLAINTEXT_LIMIT {
        bail!("推送内容太长");
    }
    if !valid_public_key(p256dh) || auth.len() != 16 {
        bail!("推送订阅的密钥无效");
    }
    let device = PublicKey::from_sec1_bytes(p256dh).map_err(|_| anyhow!("推送订阅的密钥无效"))?;
    let local = ephemeral.public_key().to_encoded_point(false);
    let shared = p256::ecdh::diffie_hellman(ephemeral.to_nonzero_scalar(), device.as_affine());
    let (cek, nonce) = derive(
        shared.raw_secret_bytes(),
        auth,
        p256dh,
        local.as_bytes(),
        salt,
    )?;
    let mut record = Vec::with_capacity(plaintext.len() + 1);
    record.extend_from_slice(plaintext);
    // 只有一筆紀錄，也是最後一筆：填充分隔用 0x02，不另外填充。
    record.push(2);
    let sealed = Aes128Gcm::new_from_slice(&cek)
        .map_err(|_| anyhow!("加密失败"))?
        .encrypt(Nonce::from_slice(&nonce), record.as_slice())
        .map_err(|_| anyhow!("加密失败"))?;
    let mut body = Vec::with_capacity(86 + sealed.len());
    body.extend_from_slice(salt);
    body.extend_from_slice(&RECORD.to_be_bytes());
    body.push(local.as_bytes().len() as u8);
    body.extend_from_slice(local.as_bytes());
    body.extend_from_slice(&sealed);
    Ok(body)
}

/// RFC 8291 第 3.4 節：ECDH 共享密鑰與 auth 合成 IKM，再依 RFC 8188 導出內容金鑰與 nonce。
fn derive(
    shared: &[u8],
    auth: &[u8],
    device: &[u8],
    server: &[u8],
    salt: &[u8],
) -> Result<([u8; 16], [u8; 12])> {
    let mut info = Vec::with_capacity(14 + device.len() + server.len());
    info.extend_from_slice(b"WebPush: info\0");
    info.extend_from_slice(device);
    info.extend_from_slice(server);
    let mut ikm = [0u8; 32];
    Hkdf::<Sha256>::new(Some(auth), shared)
        .expand(&info, &mut ikm)
        .map_err(|_| anyhow!("密钥导出失败"))?;
    let prk = Hkdf::<Sha256>::new(Some(salt), &ikm);
    let mut cek = [0u8; 16];
    let mut nonce = [0u8; 12];
    prk.expand(b"Content-Encoding: aes128gcm\0", &mut cek)
        .and_then(|_| prk.expand(b"Content-Encoding: nonce\0", &mut nonce))
        .map_err(|_| anyhow!("密钥导出失败"))?;
    Ok((cek, nonce))
}

/// 裝置那一端的解密（只在測試裡用來證明推出去的內容解得開、內容正確）。
#[cfg(test)]
pub(crate) fn decrypt(device: &SecretKey, auth: &[u8], body: &[u8]) -> Result<Vec<u8>> {
    if body.len() < 21 {
        bail!("太短");
    }
    let salt = &body[..16];
    let id_length = body[20] as usize;
    let server = body.get(21..21 + id_length).context("标头不完整")?;
    let sealed = &body[21 + id_length..];
    let server_key = PublicKey::from_sec1_bytes(server)?;
    let shared = p256::ecdh::diffie_hellman(device.to_nonzero_scalar(), server_key.as_affine());
    let device_public = device.public_key().to_encoded_point(false);
    let (cek, nonce) = derive(
        shared.raw_secret_bytes(),
        auth,
        device_public.as_bytes(),
        server,
        salt,
    )?;
    let mut record = Aes128Gcm::new_from_slice(&cek)?
        .decrypt(Nonce::from_slice(&nonce), sealed)
        .map_err(|_| anyhow!("解密失败"))?;
    while record.last() == Some(&0) {
        record.pop();
    }
    if record.pop() != Some(2) {
        bail!("填充分隔不对");
    }
    Ok(record)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Urgency {
    Normal,
    High,
}

impl Urgency {
    fn header(self) -> &'static str {
        match self {
            Self::Normal => "normal",
            Self::High => "high",
        }
    }
}

/// 要推送到的一台裝置。
pub struct Target<'a> {
    pub endpoint: &'a str,
    pub p256dh: &'a str,
    pub auth: &'a str,
}

/// 推送服務的回應。
#[derive(Debug, PartialEq, Eq)]
pub enum Outcome {
    Delivered,
    /// 404／410：訂閱已經不在了（裝置取消、換了訂閱），應該刪掉。
    Gone,
    /// 其他拒絕；`reason` 是推送服務給的原因（例如 Apple 的 `BadJwtToken`）。
    Rejected {
        status: u16,
        reason: String,
    },
}

/// 送出一則推送。`ttl` 秒內裝置不在線就由推送服務丟掉；不送 `Topic`：
/// Apple 目前對帶 `Topic` 的推送一律回 400 BadWebPushTopic，同一會話的新通知改由內容裡的 tag 取代。
pub async fn send(
    client: &reqwest::Client,
    vapid: &Vapid,
    subject: &str,
    target: Target<'_>,
    payload: &[u8],
    (ttl, urgency): (u32, Urgency),
) -> Result<Outcome> {
    let body = encrypt(&decode(target.p256dh)?, &decode(target.auth)?, payload)?;
    let authorization =
        vapid.authorization(target.endpoint, subject, crate::storage::now() / 1000)?;
    let response = client
        .post(target.endpoint)
        .header("TTL", ttl.to_string())
        .header("Urgency", urgency.header())
        .header(reqwest::header::CONTENT_ENCODING, "aes128gcm")
        .header(reqwest::header::CONTENT_TYPE, "application/octet-stream")
        .header(reqwest::header::AUTHORIZATION, authorization)
        .body(body)
        .send()
        .await
        // 錯誤訊息裡不要帶推送網址（等同裝置的收件地址）。
        .map_err(|error| anyhow!(error.without_url()))?;
    let status = response.status().as_u16();
    Ok(match status {
        200..=299 => Outcome::Delivered,
        404 | 410 => Outcome::Gone,
        _ => Outcome::Rejected {
            status,
            reason: reason(&response.text().await.unwrap_or_default()),
        },
    })
}

/// 推送服務的拒絕原因：Apple 回 `{"reason":"BadJwtToken"}`，其他服務多半是一段文字。
fn reason(body: &str) -> String {
    let text = serde_json::from_str::<serde_json::Value>(body)
        .ok()
        .and_then(|value| value["reason"].as_str().map(String::from))
        .unwrap_or_else(|| body.to_string());
    text.chars()
        .filter(|character| !character.is_control())
        .take(200)
        .collect::<String>()
        .trim()
        .to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    use p256::ecdsa::{signature::Verifier, VerifyingKey};

    fn bytes(text: &str) -> Vec<u8> {
        decode(&text.replace(char::is_whitespace, "")).unwrap()
    }

    /// RFC 8291 附錄 A 的範例：同樣的金鑰、salt 與明文，要逐位元組得到 RFC 給的結果。
    #[test]
    fn encryption_matches_rfc8291_appendix_a() {
        let plaintext = b"When I grow up, I want to be a watermelon";
        let device_public = bytes(
            "BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcx aOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4",
        );
        let device_secret =
            SecretKey::from_slice(&bytes("q1dXpw3UpT5VOmu_cf_v6ih07Aems3njxI-JWgLcM94")).unwrap();
        let server_secret =
            SecretKey::from_slice(&bytes("yfWPiYE-n46HLnH0KqZOF1fJJU3MYrct3AELtAQ-oRw")).unwrap();
        let auth = bytes("BTBZMqHH6r4Tts7J_aSIgg");
        let salt: [u8; 16] = bytes("DGv6ra1nlYgDCS1FRnbzlw").try_into().unwrap();
        assert_eq!(
            server_secret.public_key().to_encoded_point(false).as_bytes(),
            bytes("BP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIg Dll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A8"),
        );

        // 中間值：共享密鑰、內容金鑰與 nonce。
        let shared = p256::ecdh::diffie_hellman(
            server_secret.to_nonzero_scalar(),
            PublicKey::from_sec1_bytes(&device_public)
                .unwrap()
                .as_affine(),
        );
        assert_eq!(
            shared.raw_secret_bytes().as_slice(),
            bytes("kyrL1jIIOHEzg3sM2ZWRHDRB62YACZhhSlknJ672kSs"),
        );
        let server_public = server_secret.public_key().to_encoded_point(false);
        let (cek, nonce) = derive(
            shared.raw_secret_bytes(),
            &auth,
            &device_public,
            server_public.as_bytes(),
            &salt,
        )
        .unwrap();
        assert_eq!(cek.as_slice(), bytes("oIhVW04MRdy2XN9CiKLxTg"));
        assert_eq!(nonce.as_slice(), bytes("4h_95klXJ5E_qnoN"));

        let body = encrypt_with(&device_public, &auth, plaintext, &salt, &server_secret).unwrap();
        assert_eq!(
            body,
            bytes(
                "DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27ml
                 mlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A_yl95bQpu6cVPT
                 pK4Mqgkf1CXztLVBSt2Ks3oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Qulcy4a-fN"
            ),
        );
        // 標頭 86 + 明文 41 + 分隔 1 + 標籤 16。RFC 範例的 `Content-Length: 145` 多算了一個，
        // 它給的 base64 內容本身就是 144 位元組。
        assert_eq!(body.len(), 144);
        // 裝置那一端解得開，也拒絕被改過的內容。
        assert_eq!(decrypt(&device_secret, &auth, &body).unwrap(), plaintext);
        let mut tampered = body.clone();
        *tampered.last_mut().unwrap() ^= 1;
        assert!(decrypt(&device_secret, &auth, &tampered).is_err());
        assert!(decrypt(&device_secret, &[0; 16], &body).is_err());
    }

    #[test]
    fn random_encryption_round_trips_and_checks_limits() {
        let device = SecretKey::random(&mut OsRng);
        let public = device.public_key().to_encoded_point(false);
        let auth = [7u8; 16];
        let first = encrypt(public.as_bytes(), &auth, "需要你确认".as_bytes()).unwrap();
        let second = encrypt(public.as_bytes(), &auth, "需要你确认".as_bytes()).unwrap();
        // 每一則都用新的 salt 與臨時金鑰。
        assert_ne!(first[..86], second[..86]);
        assert_eq!(
            decrypt(&device, &auth, &first).unwrap(),
            "需要你确认".as_bytes()
        );
        assert!(encrypt(public.as_bytes(), &auth, &[b'x'; PLAINTEXT_LIMIT]).is_ok());
        assert!(encrypt(public.as_bytes(), &auth, &[b'x'; PLAINTEXT_LIMIT + 1]).is_err());
        assert!(encrypt(public.as_bytes(), &auth[..15], b"x").is_err());
        let compressed = device.public_key().to_encoded_point(true);
        assert!(!valid_public_key(compressed.as_bytes()));
        assert!(encrypt(compressed.as_bytes(), &auth, b"x").is_err());
    }

    fn verify(token: &str, key: &[u8]) -> serde_json::Value {
        let (input, signature) = token.rsplit_once('.').unwrap();
        let signature = Signature::from_slice(&decode(signature).unwrap()).unwrap();
        VerifyingKey::from_sec1_bytes(key)
            .unwrap()
            .verify(input.as_bytes(), &signature)
            .expect("ES256 签名要验得过");
        let (header, claims) = input.split_once('.').unwrap();
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&decode(header).unwrap()).unwrap(),
            serde_json::json!({"typ":"JWT","alg":"ES256"})
        );
        serde_json::from_slice(&decode(claims).unwrap()).unwrap()
    }

    /// RFC 8292 第 2.4 節的範例 JWT 用範例公鑰驗得過：確認簽名輸入與 r‖s 的格式。
    #[test]
    fn verifies_the_rfc8292_example_token() {
        let token = "eyJ0eXAiOiJKV1QiLCJhbGciOiJFUzI1NiJ9.eyJhdWQiOiJodHRwczovL3B1c2guZXhhbXBsZS5uZXQiLCJleHAiOjE0NTM1MjM3NjgsInN1YiI6Im1haWx0bzpwdXNoQGV4YW1wbGUuY29tIn0.i3CYb7t4xfxCDquptFOepC9GAu_HLGkMlMuCGSK2rpiUfnK9ojFwDXb1JrErtmysazNjjvW2L9OkSSHzvoD1oA";
        let key = bytes("BA1Hxzyi1RUM1b5wjxsn7nGxAszw2u61m164i3MrAIxHF6YK5h4SDYic-dRuU_RCPCfA5aq9ojSwk5Y2EmClBPs");
        assert_eq!(
            verify(token, &key),
            serde_json::json!({"aud":"https://push.example.net","exp":1453523768u64,"sub":"mailto:push@example.com"})
        );
    }

    #[test]
    fn vapid_tokens_are_signed_es256_jwts() {
        let vapid = Vapid::generate();
        let restored = Vapid::from_secret(&vapid.secret()).unwrap();
        assert_eq!(restored.public_key(), vapid.public_key());
        let key = decode(vapid.public_key()).unwrap();
        assert!(valid_public_key(&key));

        let header = vapid
            .authorization(
                "https://web.push.apple.com/QGuQyavXutnMH6?x=1",
                "https://tap.example.com",
                1_760_000_000,
            )
            .unwrap();
        let (token, public) = header
            .strip_prefix("vapid t=")
            .unwrap()
            .split_once(", k=")
            .unwrap();
        assert_eq!(public, vapid.public_key());
        assert_eq!(
            verify(token, &key),
            serde_json::json!({"aud":"https://web.push.apple.com","exp":1_760_000_000u64 + 12 * 3600,"sub":"https://tap.example.com"})
        );
        // 別把金鑰的簽名當成這把的：換一把就驗不過。
        let other = decode(Vapid::generate().public_key()).unwrap();
        let (input, signature) = token.rsplit_once('.').unwrap();
        let signature = Signature::from_slice(&decode(signature).unwrap()).unwrap();
        assert!(VerifyingKey::from_sec1_bytes(&other)
            .unwrap()
            .verify(input.as_bytes(), &signature)
            .is_err());
        assert_eq!(
            audience("http://127.0.0.1:4100/push/1").unwrap(),
            "http://127.0.0.1:4100"
        );
        assert!(audience("not a url").is_err());
    }

    #[test]
    fn reasons_are_short_and_plain() {
        assert_eq!(reason(r#"{"reason":"BadJwtToken"}"#), "BadJwtToken");
        assert_eq!(reason("  invalid\nsubscription "), "invalidsubscription");
        assert_eq!(reason(&"x".repeat(500)).len(), 200);
    }
}
