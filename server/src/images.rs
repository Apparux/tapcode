//! 對話紀錄裡的圖片共用的部分：圖、縮圖與快取，以及讀檔、找引用的小工具。哪一行有哪些圖照各 CLI 的
//! 紀錄外掛找（`harness/claude/images.rs`、`harness/codex/images.rs`，見 [`crate::harness::Harness::image`]）。

use base64::{engine::general_purpose::STANDARD, Engine};
use serde_json::Value;
use std::{
    collections::HashMap,
    fs::File,
    io::{BufRead, BufReader, Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    sync::Mutex,
};

/// 一張圖片：MIME 類型與內容。
pub struct Image {
    pub mime: &'static str,
    pub bytes: Vec<u8>,
}

impl Image {
    /// 對話裡的縮圖：比框大的 PNG、JPEG 等比縮進框裡，不透明的存成 JPEG（截圖小很多），有透明的
    /// 存成 PNG。已經夠小、讀不了的格式（GIF、WebP）照原樣傳回。點開看圖時另外拿原圖。
    pub fn thumbnail(self, max_width: u32, max_height: u32) -> Image {
        if !matches!(self.mime, "image/png" | "image/jpeg") {
            return self;
        }
        let Ok(decoded) = image::load_from_memory(&self.bytes) else {
            return self;
        };
        if decoded.width() <= max_width && decoded.height() <= max_height {
            return self;
        }
        let small = decoded.thumbnail(max_width, max_height);
        let mut bytes = Vec::new();
        let opaque =
            !small.color().has_alpha() || small.to_rgba8().pixels().all(|pixel| pixel[3] == 255);
        let written = if opaque {
            image::codecs::jpeg::JpegEncoder::new_with_quality(&mut bytes, 82)
                .encode_image(&small.to_rgb8())
                .map(|()| "image/jpeg")
        } else {
            small
                .write_to(
                    &mut std::io::Cursor::new(&mut bytes),
                    image::ImageFormat::Png,
                )
                .map(|()| "image/png")
        };
        match written {
            Ok(mime) if bytes.len() < self.bytes.len() => Image { mime, bytes },
            _ => self,
        }
    }
}

/// 只回傳這些點陣圖格式；SVG 可能夾帶指令碼，不提供。
pub(crate) const TYPES: [&str; 4] = ["image/png", "image/jpeg", "image/gif", "image/webp"];

/// 做好的縮圖（各 CLI 的圖都用這一份）。
#[derive(Default)]
pub struct Images {
    thumbs: Mutex<Thumbs>,
}

/// 做好的縮圖最多留這麼多位元組（最久沒用的先丟）。
const THUMB_BUDGET: usize = 32 * 1024 * 1024;

/// 做好的縮圖：同一張圖（內容相同）縮進同樣大小的框，結果一樣，不必再解碼、縮放、重新編碼一次。
/// 鍵用原圖內容的雜湊與長度：紀錄還在寫、圖檔被重新產生時都不會拿錯，也不會因為檔案變了整個失效。
#[derive(Default)]
struct Thumbs {
    entries: HashMap<ThumbKey, Thumb>,
    bytes: usize,
    clock: u64,
}

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
struct ThumbKey {
    digest: u64,
    len: usize,
    width: u32,
    height: u32,
}

struct Thumb {
    /// 縮好的圖；`None` 是不必縮（已經夠小、不是 PNG／JPEG），照原圖送。
    image: Option<(&'static str, std::sync::Arc<[u8]>)>,
    used: u64,
}

impl Thumbs {
    fn get(&mut self, key: &ThumbKey) -> Option<Option<(&'static str, std::sync::Arc<[u8]>)>> {
        self.clock += 1;
        let clock = self.clock;
        let thumb = self.entries.get_mut(key)?;
        thumb.used = clock;
        Some(thumb.image.clone())
    }

    fn put(&mut self, key: ThumbKey, image: Option<(&'static str, std::sync::Arc<[u8]>)>) {
        let size = image.as_ref().map_or(0, |(_, bytes)| bytes.len()) + 64;
        if size > THUMB_BUDGET / 4 {
            return;
        }
        self.clock += 1;
        if let Some(old) = self.entries.insert(
            key,
            Thumb {
                image,
                used: self.clock,
            },
        ) {
            self.bytes -= old.image.as_ref().map_or(0, |(_, bytes)| bytes.len()) + 64;
        }
        self.bytes += size;
        while self.bytes > THUMB_BUDGET {
            let Some(oldest) = self
                .entries
                .iter()
                .min_by_key(|(_, thumb)| thumb.used)
                .map(|(key, _)| *key)
            else {
                break;
            };
            if let Some(thumb) = self.entries.remove(&oldest) {
                self.bytes -= thumb.image.as_ref().map_or(0, |(_, bytes)| bytes.len()) + 64;
            }
        }
    }
}

impl Images {
    /// 對話裡的縮圖（見 [`Image::thumbnail`]），做過的直接拿（同一張圖、同樣大小的框）。
    pub fn thumbnail(&self, image: Image, width: u32, height: u32) -> Image {
        use std::hash::{Hash, Hasher};
        let mut hasher = std::collections::hash_map::DefaultHasher::new();
        image.mime.hash(&mut hasher);
        image.bytes.hash(&mut hasher);
        let key = ThumbKey {
            digest: hasher.finish(),
            len: image.bytes.len(),
            width,
            height,
        };
        let known = self
            .thumbs
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .get(&key);
        match known {
            Some(Some((mime, bytes))) => {
                return Image {
                    mime,
                    bytes: bytes.to_vec(),
                }
            }
            Some(None) => return image,
            None => {}
        }
        let (mime, len) = (image.mime, image.bytes.len());
        let small = image.thumbnail(width, height);
        // 縮過了（換了格式或變小了）才存縮好的；照原圖送的只記下「不必縮」。
        let made = (small.mime != mime || small.bytes.len() != len).then(|| {
            (
                small.mime,
                std::sync::Arc::<[u8]>::from(small.bytes.as_slice()),
            )
        });
        self.thumbs
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .put(key, made);
        small
    }
}

/// 上傳或本機圖片檔的上限（和上傳的上限一樣）。
pub(crate) const FILE_LIMIT: u64 = crate::uploads::LIMIT as u64;

/// 專案 `.tap-code/uploads/` 裡上傳的圖：只從那裡讀（連結或 `..` 指到外面的不給）。
pub(crate) fn upload_file(project: &Path, relative: &str) -> Option<Image> {
    let root = project.join(".tap-code/uploads").canonicalize().ok()?;
    let target = project.join(relative).canonicalize().ok()?;
    target.starts_with(&root).then(|| image_file(&target))?
}

/// 從 `offset` 讀一行（不超過單行上限）解析成 JSON，連同這一行的長度。
pub(crate) fn line_at(path: &Path, offset: u64) -> Option<(Value, u64)> {
    let mut file = File::open(path).ok()?;
    if offset >= file.metadata().ok()?.len() {
        return None;
    }
    file.seek(SeekFrom::Start(offset)).ok()?;
    let mut line = Vec::new();
    BufReader::new(file.take(crate::transcript::LINE_LIMIT as u64 + 1))
        .read_until(b'\n', &mut line)
        .ok()?;
    let value = serde_json::from_slice(&line).ok()?;
    Some((value, line.len() as u64))
}

/// 這一行的文字裡以 Markdown（`](路徑` 或 `](<路徑`）引用了 `src` 才讀那個檔：網址編碼的
/// 路徑（空白、中文）先還原；`~/` 是家目錄，相對路徑接在 `base` 後面。
pub(crate) fn referenced_file(value: &Value, src: &str, base: Option<&Path>) -> Option<Image> {
    let src = src.strip_prefix("file://").unwrap_or(src);
    let decoded = percent_decode(src);
    let cited = |text: &str| {
        [src, decoded.as_str()]
            .iter()
            .any(|form| text.contains(&format!("]({form}")) || text.contains(&format!("](<{form}")))
    };
    if !strings(value, 0).into_iter().any(cited) {
        return None;
    }
    let target = if let Some(rest) = decoded.strip_prefix("~/") {
        PathBuf::from(std::env::var_os("HOME")?).join(rest)
    } else if Path::new(&decoded).is_absolute() {
        PathBuf::from(&decoded)
    } else if decoded.contains(':') {
        // 其他協定（網址、data:）由瀏覽器自己載入，不從這裡讀。
        return None;
    } else {
        base?.join(&decoded)
    };
    image_file(&target)
}

/// 一行 JSON 裡所有的字串（回覆的文字在哪一層依 CLI 而不同）。
fn strings(value: &Value, depth: usize) -> Vec<&str> {
    match value {
        Value::String(text) => vec![text.as_str()],
        Value::Array(items) if depth < 8 => items
            .iter()
            .flat_map(|item| strings(item, depth + 1))
            .collect(),
        Value::Object(map) if depth < 8 => map
            .values()
            .flat_map(|item| strings(item, depth + 1))
            .collect(),
        _ => Vec::new(),
    }
}

/// `%E5%9C%96` 這類網址編碼還原成原字；不是完整的 `%XX` 或還原後不是 UTF-8 時照原樣。
pub(crate) fn percent_decode(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut at = 0;
    while at < bytes.len() {
        let hex = (bytes[at] == b'%'
            && at + 2 < bytes.len()
            && bytes[at + 1].is_ascii_hexdigit()
            && bytes[at + 2].is_ascii_hexdigit())
        .then(|| std::str::from_utf8(&bytes[at + 1..at + 3]).ok())
        .flatten()
        .and_then(|digits| u8::from_str_radix(digits, 16).ok());
        match hex {
            Some(byte) => {
                out.push(byte);
                at += 3;
            }
            None => {
                out.push(bytes[at]);
                at += 1;
            }
        }
    }
    String::from_utf8(out).unwrap_or_else(|_| text.to_string())
}

/// `data:image/png;base64,...`：只收四種點陣圖。
pub(crate) fn data_url(url: &str) -> Option<Image> {
    let (meta, data) = url.strip_prefix("data:")?.split_once(',')?;
    let mime = meta.strip_suffix(";base64")?;
    let mime = TYPES.into_iter().find(|kind| *kind == mime)?;
    let bytes = STANDARD.decode(data.trim()).ok()?;
    Some(Image { mime, bytes })
}

/// 讀一個圖片檔：檔頭要是 PNG、JPEG、GIF 或 WebP。
pub(crate) fn image_file(path: &Path) -> Option<Image> {
    let metadata = path.metadata().ok()?;
    if !metadata.is_file() || metadata.len() > FILE_LIMIT {
        return None;
    }
    let bytes = std::fs::read(path).ok()?;
    let mime = sniff(&bytes)?;
    Some(Image { mime, bytes })
}

fn sniff(bytes: &[u8]) -> Option<&'static str> {
    if bytes.starts_with(b"\x89PNG\r\n\x1a\n") {
        Some("image/png")
    } else if bytes.starts_with(b"\xff\xd8\xff") {
        Some("image/jpeg")
    } else if bytes.starts_with(b"GIF87a") || bytes.starts_with(b"GIF89a") {
        Some("image/gif")
    } else if bytes.len() > 12 && &bytes[..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
        Some("image/webp")
    } else {
        None
    }
}

pub(crate) fn contains(haystack: &[u8], needle: &[u8]) -> bool {
    haystack
        .windows(needle.len())
        .any(|window| window == needle)
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    #[test]
    fn thumbnails_are_made_once_per_image_and_box() {
        let images = Images::default();
        let first = images.thumbnail(png(2000, 1000, 255), 640, 240);
        assert_eq!(first.mime, "image/jpeg");
        assert_eq!(images.thumbs.lock().unwrap().entries.len(), 1);
        // 同一張圖、同樣的框：直接拿做好的。
        let again = images.thumbnail(png(2000, 1000, 255), 640, 240);
        assert_eq!(again.bytes, first.bytes);
        assert_eq!(images.thumbs.lock().unwrap().entries.len(), 1);
        // 換了框就是另一張縮圖；不必縮的小圖只記下不必縮，照原圖送。
        images.thumbnail(png(2000, 1000, 255), 320, 120);
        let small = png(100, 50, 255);
        let original = small.bytes.clone();
        assert_eq!(images.thumbnail(small, 640, 240).bytes, original);
        assert_eq!(
            images.thumbnail(png(100, 50, 255), 640, 240).bytes,
            original
        );
        let thumbs = images.thumbs.lock().unwrap();
        assert_eq!(thumbs.entries.len(), 3);
        assert!(thumbs.entries.values().any(|thumb| thumb.image.is_none()));
    }

    #[test]
    fn thumbnail_cache_stays_within_its_budget() {
        let mut thumbs = Thumbs::default();
        let block = std::sync::Arc::<[u8]>::from(vec![0u8; 1024 * 1024]);
        for digest in 0..64u64 {
            let key = ThumbKey {
                digest,
                len: 1,
                width: 1,
                height: 1,
            };
            thumbs.put(key, Some(("image/jpeg", block.clone())));
            // 一直在用的那一張不會被丟。
            thumbs.get(&ThumbKey {
                digest: 0,
                len: 1,
                width: 1,
                height: 1,
            });
        }
        assert!(thumbs.bytes <= THUMB_BUDGET);
        assert!(thumbs.entries.len() < 64);
        assert!(thumbs.entries.contains_key(&ThumbKey {
            digest: 0,
            len: 1,
            width: 1,
            height: 1,
        }));
    }

    pub(crate) fn png(width: u32, height: u32, alpha: u8) -> Image {
        // 有點變化的內容（像截圖），壓縮後不會小到不合理。
        let picture = image::RgbaImage::from_fn(width, height, |x, y| {
            image::Rgba([
                (x % 256) as u8,
                (y % 256) as u8,
                ((x * y) % 256) as u8,
                alpha,
            ])
        });
        let mut bytes = Vec::new();
        image::DynamicImage::ImageRgba8(picture)
            .write_to(
                &mut std::io::Cursor::new(&mut bytes),
                image::ImageFormat::Png,
            )
            .unwrap();
        Image {
            mime: "image/png",
            bytes,
        }
    }

    #[test]
    fn thumbnails_shrink_screenshots_into_the_box() {
        // 手機截圖：等比縮到 480 高，存成 JPEG，比原圖小。
        let original = png(780, 1688, 255);
        let size = original.bytes.len();
        let thumb = original.thumbnail(1280, 480);
        assert_eq!(thumb.mime, "image/jpeg");
        assert!(thumb.bytes.len() < size);
        let decoded = image::load_from_memory(&thumb.bytes).unwrap();
        assert_eq!((decoded.width(), decoded.height()), (222, 480));
        // 有透明的存 PNG。
        let thumb = png(1600, 900, 120).thumbnail(1280, 480);
        assert_eq!(thumb.mime, "image/png");
        let decoded = image::load_from_memory(&thumb.bytes).unwrap();
        assert_eq!(decoded.height(), 480);
        // 已經夠小、讀不了的格式照原樣。
        let small = png(200, 100, 255);
        let bytes = small.bytes.clone();
        assert_eq!(small.thumbnail(1280, 480).bytes, bytes);
        let gif = Image {
            mime: "image/gif",
            bytes: b"GIF89a".to_vec(),
        };
        assert_eq!(gif.thumbnail(10, 10).bytes, b"GIF89a");
    }
}
