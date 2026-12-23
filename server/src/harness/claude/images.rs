//! Claude Code 紀錄裡的圖片：依紀錄行的 uuid 找到那一行（含圖片的行記下位置，檔案變長只掃新的部分），
//! 取訊息本身或某個工具結果裡的第幾張；你在訊息裡用 @路徑引用、從 Tap-Code 上傳的圖排在貼上的圖後面；
//! 回覆裡以 Markdown 引用的本機圖檔只給那一行真的引用到的路徑。

use crate::images::{contains, line_at, referenced_file, upload_file, Image, TYPES};
use base64::{engine::general_purpose::STANDARD, Engine};
use serde_json::Value;
use std::{
    collections::HashMap,
    fs::File,
    io::{BufRead, BufReader, Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    sync::Mutex,
};

/// 只檢查行內有沒有這段文字（圖片內容塊），才解析那一行。
const MARK: &[u8] = br#""type":"image""#;
/// Markdown 的圖片語法（`![說明](路徑)`）：回覆裡引用的圖檔。
const MARKDOWN_IMAGE: &[u8] = b"![";
/// 從 Tap-Code 上傳、在訊息裡用路徑引用的檔案。
const UPLOAD_MARK: &[u8] = b".tap-code/uploads/";

#[derive(Default)]
struct Index {
    /// 已經掃過的位置；檔案變短（被改寫）時整個重建。
    scanned: u64,
    /// 含圖片（或 Markdown 圖片語法）的行：uuid → 行首位置。
    lines: HashMap<String, u64>,
}

/// 每份紀錄裡含圖片的行。
#[derive(Default)]
pub struct Lookup {
    files: Mutex<HashMap<PathBuf, Index>>,
}

impl Lookup {
    /// 清除解析快取：每份紀錄重新尋找圖片所在的行。
    pub fn clear(&self) {
        self.files.lock().unwrap().clear();
    }

    /// 紀錄行 `uuid` 裡的第 `index` 張圖。`tool` 指定時取那個工具結果裡的圖，否則取訊息本身的圖。
    pub fn get(
        &self,
        path: &Path,
        uuid: &str,
        tool: Option<&str>,
        index: usize,
        project: Option<&Path>,
    ) -> Option<Image> {
        let value = self.line(path, uuid)?;
        // 工作中插入的話（queued_command）寫在 attachment.prompt，格式跟訊息內容一樣。
        let content = match &value["message"]["content"] {
            Value::Null => &value["attachment"]["prompt"],
            content => content,
        };
        let blocks = content.as_array().map(Vec::as_slice).unwrap_or_default();
        let parts = match tool {
            Some(tool) => blocks
                .iter()
                .find(|block| block["type"] == "tool_result" && block["tool_use_id"] == tool)?
                ["content"]
                .as_array()?,
            None => blocks,
        };
        let embedded: Vec<&Value> = parts
            .iter()
            .filter(|part| part["type"] == "image" && part["source"]["type"] == "base64")
            .collect();
        if let Some(part) = embedded.get(index) {
            let source = &part["source"];
            let mime = source["media_type"].as_str().unwrap_or("image/png");
            let mime = TYPES.into_iter().find(|kind| *kind == mime)?;
            let bytes = STANDARD.decode(source["data"].as_str()?).ok()?;
            return Some(Image { mime, bytes });
        }
        // 你的訊息裡用 @路徑引用、從 Tap-Code 上傳的圖：排在貼上的圖後面，照文字裡出現的順序
        // （跟 `parse.rs` 數的一樣），只從專案的 `.tap-code/uploads/` 讀。
        if tool.is_some() {
            return None;
        }
        let text = match content {
            Value::String(text) => text.clone(),
            Value::Array(blocks) => blocks
                .iter()
                .filter(|block| block["type"] == "text")
                .filter_map(|block| block["text"].as_str())
                .collect::<Vec<_>>()
                .join("\n\n"),
            _ => return None,
        };
        let relative = crate::uploads::image_paths(&text)
            .into_iter()
            .nth(index - embedded.len())?
            .to_string();
        upload_file(project?, &relative)
    }

    /// 紀錄行 `uuid` 的回覆裡以 Markdown 引用的本機圖檔 `src`（相對路徑以那一行的 cwd 為準，
    /// 沒有時用專案目錄）。只給那一行真的引用到的路徑。
    pub fn markdown(
        &self,
        path: &Path,
        uuid: &str,
        src: &str,
        project: Option<&Path>,
    ) -> Option<Image> {
        let value = self.line(path, uuid)?;
        let cwd = value["cwd"].as_str().map(Path::new);
        referenced_file(&value, src, cwd.or(project))
    }

    /// 紀錄行 `uuid` 解析成 JSON。
    fn line(&self, path: &Path, uuid: &str) -> Option<Value> {
        let offset = self.offset(path, uuid)?;
        let value = line_at(path, offset)?.0;
        (value["uuid"].as_str() == Some(uuid)).then_some(value)
    }

    fn offset(&self, path: &Path, uuid: &str) -> Option<u64> {
        let mut files = self.files.lock().ok()?;
        let index = files.entry(path.to_path_buf()).or_default();
        let len = path.metadata().ok()?.len();
        if len < index.scanned {
            *index = Index::default();
        }
        if let Some(offset) = index.lines.get(uuid) {
            return Some(*offset);
        }
        if len > index.scanned {
            index.scan(path).ok()?;
        }
        index.lines.get(uuid).copied()
    }
}

impl Index {
    /// 從上次掃到的地方讀到最後一個完整的行，記下含圖片的行。
    fn scan(&mut self, path: &Path) -> std::io::Result<()> {
        let mut file = File::open(path)?;
        file.seek(SeekFrom::Start(self.scanned))?;
        let mut reader = BufReader::with_capacity(256 * 1024, file.take(u64::MAX));
        let mut line = Vec::new();
        let mut at = self.scanned;
        loop {
            line.clear();
            let read = reader.read_until(b'\n', &mut line)?;
            if read == 0 || line.last() != Some(&b'\n') {
                // 檔尾還沒寫完的行下次再讀。
                break;
            }
            if contains(&line, MARK)
                || contains(&line, MARKDOWN_IMAGE)
                || contains(&line, UPLOAD_MARK)
            {
                if let Some(uuid) = serde_json::from_slice::<Value>(&line)
                    .ok()
                    .and_then(|value| value["uuid"].as_str().map(String::from))
                {
                    self.lines.insert(uuid, at);
                }
            }
            at += read as u64;
        }
        self.scanned = at;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::images::percent_decode;

    #[test]
    fn finds_message_and_tool_result_images() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("t.jsonl");
        let png = STANDARD.encode(b"\x89PNG fake");
        let jpg = STANDARD.encode(b"\xff\xd8 fake");
        let lines = [
            serde_json::json!({"type":"user","uuid":"a","message":{"content":"你好"}}),
            serde_json::json!({"type":"user","uuid":"b","message":{"content":[
                {"type":"text","text":"看这张图"},
                {"type":"image","source":{"type":"base64","media_type":"image/png","data":png}}
            ]}}),
            serde_json::json!({"type":"user","uuid":"c","message":{"content":[
                {"type":"tool_result","tool_use_id":"t1","content":[
                    {"type":"image","source":{"type":"base64","media_type":"image/jpeg","data":jpg}}
                ]}
            ]}}),
            serde_json::json!({"type":"user","uuid":"d","message":{"content":[
                {"type":"image","source":{"type":"base64","media_type":"image/svg+xml","data":png}}
            ]}}),
        ];
        let text = lines
            .iter()
            .map(|line| format!("{line}\n"))
            .collect::<String>();
        std::fs::write(&path, text).unwrap();
        let images = Lookup::default();
        let found = images.get(&path, "b", None, 0, None).unwrap();
        assert_eq!(
            (found.mime, found.bytes.as_slice()),
            ("image/png", &b"\x89PNG fake"[..])
        );
        let found = images.get(&path, "c", Some("t1"), 0, None).unwrap();
        assert_eq!(found.mime, "image/jpeg");
        assert!(
            images.get(&path, "c", None, 0, None).is_none(),
            "工具結果的圖要指定工具"
        );
        assert!(images.get(&path, "b", None, 1, None).is_none());
        assert!(
            images.get(&path, "d", None, 0, None).is_none(),
            "SVG 不提供"
        );
        assert!(images.get(&path, "a", None, 0, None).is_none());
    }

    #[test]
    fn uploaded_images_in_a_message_sent_while_working_come_from_the_project_uploads() {
        let directory = tempfile::tempdir().unwrap();
        let project = directory.path().join("project");
        let uploads = project.join(".tap-code/uploads");
        std::fs::create_dir_all(&uploads).unwrap();
        std::fs::write(uploads.join("shot-ab12cd.jpg"), b"\xff\xd8\xff fake").unwrap();
        let path = directory.path().join("t.jsonl");
        let line = serde_json::json!({"type":"attachment","uuid":"q","attachment":{
            "type":"queued_command",
            "prompt":"@.tap-code/uploads/shot-ab12cd.jpg 不需要这样",
            "commandMode":"prompt"
        }});
        std::fs::write(&path, format!("{line}\n")).unwrap();
        let image = Lookup::default()
            .get(&path, "q", None, 0, Some(&project))
            .unwrap();
        assert_eq!(image.mime, "image/jpeg");
        assert!(Lookup::default()
            .get(&path, "q", None, 1, Some(&project))
            .is_none());
    }

    #[test]
    fn uploaded_images_cited_in_a_message_come_from_the_project_uploads() {
        let directory = tempfile::tempdir().unwrap();
        let project = directory.path().join("proj");
        let uploads = project.join(".tap-code/uploads");
        std::fs::create_dir_all(&uploads).unwrap();
        std::fs::write(uploads.join("shot-ab12cd.png"), b"\x89PNG\r\n\x1a\nshot").unwrap();
        std::fs::write(project.join("secret.png"), b"\x89PNG\r\n\x1a\nsecret").unwrap();
        let png = STANDARD.encode(b"\x89PNG fake");
        let path = directory.path().join("t.jsonl");
        let lines = [
            // Claude Code 記下的就是輸入卡送出的字：@路徑在前面。
            serde_json::json!({"type":"user","uuid":"u","message":{"content":"@.tap-code/uploads/shot-ab12cd.png \n这里间距不对"}}),
            // 貼上的圖排前面，引用的接在後面；指到上傳目錄外面的不算。
            serde_json::json!({"type":"user","uuid":"v","message":{"content":[
                {"type":"text","text":"@.tap-code/uploads/shot-ab12cd.png @.tap-code/uploads/../secret.png 对照"},
                {"type":"image","source":{"type":"base64","media_type":"image/png","data":png}}
            ]}}),
        ];
        let text = lines
            .iter()
            .map(|line| format!("{line}\n"))
            .collect::<String>();
        std::fs::write(&path, text).unwrap();
        let images = Lookup::default();
        let found = images.get(&path, "u", None, 0, Some(&project)).unwrap();
        assert_eq!(found.bytes, b"\x89PNG\r\n\x1a\nshot");
        assert!(images.get(&path, "u", None, 1, Some(&project)).is_none());
        assert!(
            images.get(&path, "u", None, 0, None).is_none(),
            "不知道專案就不讀"
        );
        let pasted = images.get(&path, "v", None, 0, Some(&project)).unwrap();
        assert_eq!(pasted.bytes, b"\x89PNG fake");
        let cited = images.get(&path, "v", None, 1, Some(&project)).unwrap();
        assert_eq!(cited.bytes, b"\x89PNG\r\n\x1a\nshot");
        assert!(
            images.get(&path, "v", None, 2, Some(&project)).is_none(),
            "上傳目錄外面的不給"
        );
    }

    #[test]
    fn markdown_images_only_read_files_the_reply_cites() {
        let directory = tempfile::tempdir().unwrap();
        let project = directory.path().join("proj");
        std::fs::create_dir_all(project.join("docs")).unwrap();
        std::fs::write(project.join("docs/shot.png"), b"\x89PNG\r\n\x1a\nfake").unwrap();
        std::fs::write(project.join("docs/截圖 1.png"), b"\x89PNG\r\n\x1a\nzh").unwrap();
        std::fs::write(project.join("docs/notes.txt"), b"not an image").unwrap();
        let other = directory.path().join("other.png");
        std::fs::write(&other, b"\x89PNG\r\n\x1a\nother").unwrap();
        let path = directory.path().join("t.jsonl");
        let cwd = project.to_string_lossy();
        let absolute = other.to_string_lossy();
        let lines = [
            serde_json::json!({"type":"assistant","uuid":"a","cwd":cwd,"message":{"content":[
                {"type":"text","text":format!("改好了：\n\n![首頁](docs/shot.png)\n\n![](<docs/截圖 1.png>) ![x]({absolute})\n\n見 docs/notes.txt")}
            ]}}),
            serde_json::json!({"type":"assistant","uuid":"b","message":{"content":[
                {"type":"text","text":"![說明](docs/notes.txt)"}
            ]}}),
        ];
        let text = lines
            .iter()
            .map(|line| format!("{line}\n"))
            .collect::<String>();
        std::fs::write(&path, text).unwrap();
        let images = Lookup::default();
        let found = images.markdown(&path, "a", "docs/shot.png", None).unwrap();
        assert_eq!(found.bytes, b"\x89PNG\r\n\x1a\nfake");
        // markdown-it 把空白與中文編碼過；還原後對得上原文。
        let zh = images
            .markdown(&path, "a", "docs/%E6%88%AA%E5%9C%96%201.png", None)
            .unwrap();
        assert_eq!(zh.bytes, b"\x89PNG\r\n\x1a\nzh");
        assert!(images.markdown(&path, "a", &absolute, None).is_some());
        assert!(
            images
                .markdown(&path, "a", "docs/notes.txt", None)
                .is_none(),
            "只提到、沒有用圖片語法引用的不給"
        );
        assert!(images
            .markdown(&path, "a", "docs/other.png", None)
            .is_none());
        // 不是點陣圖的不給；沒有 cwd 時相對路徑接在專案目錄後面。
        assert!(images
            .markdown(&path, "b", "docs/notes.txt", Some(&project))
            .is_none());
        assert!(images
            .markdown(&path, "missing", "docs/shot.png", None)
            .is_none());
        assert_eq!(percent_decode("a%20b%zz%E5%9C%96%"), "a b%zz圖%");
        assert_eq!(percent_decode("%+5"), "%+5");
    }
}
