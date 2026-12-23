//! 原生 media、上傳引用與 Markdown 圖片共用既有縮圖接口；圖片位置只從已綁定的紀錄讀取。
use super::parse;
use crate::{
    harness::ImageRequest,
    images::{contains, data_url, image_file, line_at, referenced_file, upload_file, Image, TYPES},
    transcript,
};
use serde_json::Value;
use std::{
    borrow::Cow,
    collections::HashMap,
    fs::File,
    io::{BufReader, Seek, SeekFrom},
    path::{Path, PathBuf},
    sync::Mutex,
};

enum Source<'a> {
    Media(&'a str),
    Upload(Cow<'a, str>),
}

/// 計數與讀圖沿用同一個順序，忽略音訊、未知協定與非使用者文字中的上傳路徑。
fn sources(value: &Value) -> Vec<Source<'_>> {
    if value["status"] != "DONE" {
        return Vec::new();
    }
    let prompt = parse::prompt(value);
    if prompt.is_none() && value["type"] != "GENERIC" {
        return Vec::new();
    }
    let mut sources = Vec::new();
    if let Some(media) = value["media"].as_array() {
        for item in media {
            let Some(mime) = item["mime_type"].as_str() else {
                continue;
            };
            let Some(uri) = item["uri"].as_str() else {
                continue;
            };
            if TYPES.contains(&mime)
                && (uri.starts_with("file://") || uri.starts_with("data:image/"))
            {
                sources.push(Source::Media(uri));
            }
        }
    }
    if let Some(prompt) = prompt {
        sources.extend(
            crate::uploads::image_paths(prompt)
                .into_iter()
                .map(Source::Upload),
        );
    }
    sources
}

pub fn count(value: &Value) -> Option<u32> {
    let count = sources(value).len() as u32;
    (count > 0).then_some(count)
}

#[derive(Default)]
struct Index {
    scanned: u64,
    lines: HashMap<String, u64>,
}

#[derive(Default)]
pub struct Lookup {
    files: Mutex<HashMap<PathBuf, Index>>,
}

impl Lookup {
    pub fn clear(&self) {
        self.files.lock().unwrap().clear();
    }

    pub fn get(&self, path: &Path, request: &ImageRequest) -> Option<Image> {
        let value = self.line(path, request.anchor)?;
        if let Some(src) = request.src {
            if value["type"] != "PLANNER_RESPONSE" && value["type"] != "GENERIC" {
                return None;
            }
            // 只接受這一則回覆實際引用的路徑，不把工具參數或系統封套當成引用。
            return referenced_file(&value["content"], src, request.project);
        }
        match sources(&value).into_iter().nth(request.index)? {
            Source::Upload(relative) => upload_file(request.project?, &relative),
            Source::Media(uri) if uri.starts_with("data:") => data_url(uri),
            Source::Media(uri) => {
                let target = reqwest::Url::parse(uri).ok()?.to_file_path().ok()?;
                let target = target.canonicalize().ok()?;
                // CLI 將圖片副本保存在同份紀錄旁的 media；不讀其他會話或連結到外面的檔案。
                let media = path.parent()?.join("media").canonicalize().ok()?;
                target.starts_with(media).then(|| image_file(&target))?
            }
        }
    }

    fn line(&self, path: &Path, anchor: &str) -> Option<Value> {
        let mut files = self.files.lock().ok()?;
        let index = files.entry(path.into()).or_default();
        let len = path.metadata().ok()?.len();
        if len < index.scanned {
            *index = Index::default();
        }
        if len > index.scanned {
            let mut file = File::open(path).ok()?;
            file.seek(SeekFrom::Start(index.scanned)).ok()?;
            index.scanned = transcript::for_each_line_from(
                BufReader::new(file),
                transcript::LINE_LIMIT,
                index.scanned,
                |offset, raw| {
                    if contains(raw, b"\"media\"")
                        || contains(raw, b".tap-code/uploads/")
                        || contains(raw, br".tap-code\\uploads\\")
                        || contains(raw, b"![")
                    {
                        if let Ok(value) = serde_json::from_slice::<Value>(raw) {
                            if value["status"] == "DONE" {
                                index.lines.insert(parse::anchor(&value, offset), offset);
                            }
                        }
                    }
                    true
                },
            )
            .ok()?;
        }
        let offset = *index.lines.get(anchor)?;
        let value = line_at(path, offset)?.0;
        (parse::anchor(&value, offset) == anchor).then_some(value)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::io::Write;

    fn request<'a>(anchor: &'a str, index: usize, project: Option<&'a Path>) -> ImageRequest<'a> {
        ImageRequest {
            anchor,
            tool: None,
            index,
            src: None,
            project,
        }
    }

    fn user(text: &str) -> Value {
        json!({"type":"USER_INPUT","source":"USER_EXPLICIT","status":"DONE","step_index":1,
            "content":format!("<USER_REQUEST>\n{text}\n</USER_REQUEST>")})
    }

    fn append(path: &Path, value: &Value) {
        writeln!(
            File::options()
                .create(true)
                .append(true)
                .open(path)
                .unwrap(),
            "{value}"
        )
        .unwrap();
    }

    #[test]
    fn native_media_and_upload_references_use_the_existing_image_and_thumbnail_path() {
        let root = tempfile::tempdir().unwrap();
        let logs = root.path().join("logs with spaces");
        let media = logs.join("media");
        std::fs::create_dir_all(&media).unwrap();
        let prefix =
            "file:///native/brain/11111111-1111-4111-8111-111111111111/.system_generated/logs/";
        let actual = reqwest::Url::from_directory_path(&logs)
            .unwrap()
            .to_string();
        let text = include_str!("testdata/1.5.18-images.jsonl").replace(prefix, &actual);
        let original = crate::images::tests::png(1600, 900, 255).bytes;
        for name in ["step_404_media_0.jpg", "step_405_media_0.jpg"] {
            std::fs::write(media.join(name), &original).unwrap();
        }
        let lookup = Lookup::default();
        for name in ["transcript_full.jsonl", "transcript.jsonl"] {
            let path = logs.join(name);
            std::fs::write(&path, &text).unwrap();
            for anchor in ["step-404", "step-405"] {
                let image = lookup.get(&path, &request(anchor, 0, None)).unwrap();
                // 以檔頭核對實際格式，不信任原生 media 宣告或副檔名。
                assert_eq!(image.mime, "image/png");
                assert_eq!(image.bytes, original);
                let thumb = image.thumbnail(640, 240);
                let decoded = image::load_from_memory(&thumb.bytes).unwrap();
                assert!(decoded.width() <= 640 && decoded.height() <= 240);
            }
            assert!(lookup.get(&path, &request("step-404", 1, None)).is_none());
            assert!(lookup.get(&path, &request("step-999", 0, None)).is_none());
        }
        let uploads = root.path().join(".tap-code/uploads");
        std::fs::create_dir_all(&uploads).unwrap();
        std::fs::write(uploads.join("shot.png"), &original).unwrap();
        let path = logs.join("uploads.jsonl");
        append(&path, &user("请检查 .tap-code/uploads/shot.png"));
        let image = lookup
            .get(&path, &request("step-1", 0, Some(root.path())))
            .unwrap();
        assert_eq!(image.bytes, original);
    }

    // 建符號連結（Windows 要另外的權限）。
    #[cfg(unix)]
    #[test]
    fn only_recorded_raster_images_are_read_and_paths_cannot_escape_media_or_uploads() {
        let root = tempfile::tempdir().unwrap();
        let logs = root.path().join("logs");
        let media = logs.join("media");
        std::fs::create_dir_all(&media).unwrap();
        let outside = root.path().join("outside.png");
        std::fs::write(&outside, b"\x89PNG\r\n\x1a\noutside").unwrap();
        std::os::unix::fs::symlink(&outside, media.join("escape.png")).unwrap();
        let path = logs.join("transcript.jsonl");
        let uri = |path: &Path| reqwest::Url::from_file_path(path).unwrap().to_string();
        append(
            &path,
            &json!({"type":"GENERIC","status":"DONE","step_index":1,"media":[
                {"mime_type":"audio/wav","uri":uri(&outside)},
                {"mime_type":"image/svg+xml","uri":uri(&outside)},
                {"mime_type":"image/png","uri":"https://example.com/image.png"},
                {"mime_type":"image/png","uri":uri(&outside)},
                {"mime_type":"image/png","uri":uri(&media.join("escape.png"))}
            ]}),
        );
        let lookup = Lookup::default();
        assert!(lookup.get(&path, &request("step-1", 0, None)).is_none());
        assert!(lookup.get(&path, &request("step-1", 1, None)).is_none());
        let uploads = root.path().join(".tap-code/uploads");
        std::fs::create_dir_all(&uploads).unwrap();
        std::os::unix::fs::symlink(&outside, uploads.join("escape.png")).unwrap();
        append(&path, &user(".tap-code/uploads/escape.png"));
        assert!(lookup
            .get(&path, &request("step-1", 0, Some(root.path())))
            .is_none());
        assert_eq!(count(&user(".tap-code/uploads/../outside.png")), None);
        assert_eq!(
            count(
                &json!({"type":"SYSTEM_MESSAGE","status":"DONE","media":[{"mime_type":"image/png","uri":uri(&outside)}]})
            ),
            None
        );
    }

    #[test]
    fn incremental_lookup_waits_for_complete_lines_and_markdown_requires_an_actual_reference() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("transcript.jsonl");
        let original = b"\x89PNG\r\n\x1a\nimage";
        std::fs::write(root.path().join("shot.png"), original).unwrap();
        let value =
            json!({"type":"PLANNER_RESPONSE","status":"DONE","content":"![预览](shot.png)"});
        std::fs::write(&path, value.to_string()).unwrap();
        let lookup = Lookup::default();
        let markdown = ImageRequest {
            src: Some("shot.png"),
            ..request("@0", 0, Some(root.path()))
        };
        assert!(lookup.get(&path, &markdown).is_none());
        File::options()
            .append(true)
            .open(&path)
            .unwrap()
            .write_all(b"\n")
            .unwrap();
        assert_eq!(lookup.get(&path, &markdown).unwrap().bytes, original);
        let length = path.metadata().unwrap().len();
        assert_eq!(lookup.files.lock().unwrap()[&path].scanned, length);
        assert!(lookup
            .get(
                &path,
                &ImageRequest {
                    src: Some("other.png"),
                    ..markdown
                }
            )
            .is_none());
        std::fs::write(&path, "{}\n").unwrap();
        assert!(lookup.get(&path, &markdown).is_none());
        lookup.clear();
        assert!(lookup.files.lock().unwrap().is_empty());
    }
}
