//! Codex 紀錄裡的圖片：事件的 uuid 是那一行的位置（`@位置`），取這一行的第幾張（順序見
//! `rollout::line_images`）；回覆裡以 Markdown 引用的本機圖檔，相對路徑以專案目錄為準。

use super::rollout::ImageSource;
use crate::images::{contains, data_url, image_file, line_at, referenced_file, upload_file, Image};
use serde_json::Value;
use std::{
    fs::File,
    io::{BufRead, BufReader, Seek, SeekFrom},
    path::Path,
};

/// Codex 紀錄裡的圖片：`offset` 是那一行的行首（事件的 uuid 寫成 `@位置`），取這一行的第 `index`
/// 張（順序見 `rollout::line_images`）。上傳的圖只從專案的 `.tap-code/uploads/` 讀；檔案都要是
/// 真的點陣圖（看檔頭，不看副檔名）。
pub fn image(path: &Path, offset: u64, index: usize, project: Option<&Path>) -> Option<Image> {
    let (value, length) = line_at(path, offset)?;
    match super::rollout::line_images(&value).into_iter().nth(index)? {
        ImageSource::Data(url) => data_url(&url),
        ImageSource::File(file) => {
            let file = Path::new(&file);
            let image = if file.is_absolute() {
                image_file(file)
            } else {
                project.and_then(|project| image_file(&project.join(file)))
            };
            // 查看的圖常是暫存的截圖，事後就刪了；同一張圖也在那次工具輸出裡（資料網址）。
            image.or_else(|| {
                (value["payload"]["item"]["type"] == "ImageView")
                    .then(|| viewed_in_output(path, offset + length))
                    .flatten()
            })
        }
        ImageSource::Upload(relative) => upload_file(project?, &relative),
    }
}

/// Codex 回覆裡以 Markdown 引用的本機圖檔：`offset` 是那則回覆那一行的行首，相對路徑以專案
/// 目錄為準。
pub fn markdown_image(
    path: &Path,
    offset: u64,
    src: &str,
    project: Option<&Path>,
) -> Option<Image> {
    referenced_file(&line_at(path, offset)?.0, src, project)
}

/// 從 `after` 往後找這次工具的輸出：一次工具呼叫裡連續查看的幾張圖（ImageView）會依序出現在
/// 輸出裡。往後每多一筆 ImageView，這一張就在輸出的圖片裡往前一張。新的一輪開始就不再找。
fn viewed_in_output(path: &Path, after: u64) -> Option<Image> {
    let mut file = File::open(path).ok()?;
    file.seek(SeekFrom::Start(after)).ok()?;
    let mut reader = BufReader::with_capacity(256 * 1024, file);
    let mut line = Vec::new();
    let mut later = 0;
    for _ in 0..VIEW_LOOKAHEAD {
        line.clear();
        if reader.read_until(b'\n', &mut line).ok()? == 0
            || line.len() > crate::transcript::LINE_LIMIT
        {
            return None;
        }
        if contains(&line, b"\"user_message\"") {
            return None;
        }
        let views = contains(&line, b"\"ImageView\"");
        let output = contains(&line, b"_output\"") && contains(&line, b"image");
        if !views && !output {
            continue;
        }
        let value: Value = serde_json::from_slice(&line).ok()?;
        if value["payload"]["item"]["type"] == "ImageView" {
            later += 1;
            continue;
        }
        let images = super::rollout::line_images(&value)
            .into_iter()
            .filter_map(|source| match source {
                ImageSource::Data(url) => Some(url),
                _ => None,
            })
            .collect::<Vec<_>>();
        if !images.is_empty() {
            return data_url(images.get(images.len().checked_sub(later + 1)?)?);
        }
    }
    None
}

/// 往後找工具輸出最多看幾行。
const VIEW_LOOKAHEAD: usize = 400;

#[cfg(test)]
mod tests {
    use super::*;
    use base64::{engine::general_purpose::STANDARD, Engine};

    #[test]
    fn codex_images_come_from_the_line_at_an_offset() {
        let directory = tempfile::tempdir().unwrap();
        let project = directory.path().join("app");
        let uploads = project.join(".tap-code/uploads");
        std::fs::create_dir_all(&uploads).unwrap();
        std::fs::write(uploads.join("shot-1.png"), b"\x89PNG\r\n\x1a\nrest").unwrap();
        // 副檔名是 png 但內容不是圖片：不給。
        std::fs::write(uploads.join("fake-2.png"), b"#!/bin/sh").unwrap();
        std::fs::write(project.join("outside.png"), b"\x89PNG\r\n\x1a\nsecret").unwrap();
        let jpeg = STANDARD.encode(b"\xff\xd8\xff jpeg");
        let first = serde_json::json!({"type":"event_msg","payload":{"type":"user_message","message":"hi","images":[],"local_images":[]}}).to_string() + "\n";
        let second = serde_json::json!({"type":"event_msg","payload":{
            "type":"user_message",
            "message":"看 .tap-code/uploads/shot-1.png 和 .tap-code/uploads/fake-2.png",
            "images":[format!("data:image/jpeg;base64,{jpeg}")],
            "local_images":[]
        }})
        .to_string()
            + "\n";
        let path = directory.path().join("rollout.jsonl");
        std::fs::write(&path, format!("{first}{second}")).unwrap();
        let offset = first.len() as u64;
        let pasted = image(&path, offset, 0, Some(&project)).unwrap();
        assert_eq!(pasted.mime, "image/jpeg");
        let uploaded = image(&path, offset, 1, Some(&project)).unwrap();
        assert_eq!(uploaded.mime, "image/png");
        assert!(image(&path, offset, 2, Some(&project)).is_none());
        assert!(image(&path, offset, 3, Some(&project)).is_none());
        // 位置不是一行的開頭、超出檔案：都讀不到。
        assert!(image(&path, offset + 3, 0, Some(&project)).is_none());
        assert!(image(&path, 1 << 40, 0, Some(&project)).is_none());
    }

    #[test]
    fn a_deleted_viewed_image_comes_from_the_tool_output() {
        let directory = tempfile::tempdir().unwrap();
        let first = STANDARD.encode(b"\x89PNG\r\n\x1a\nfirst");
        let second = STANDARD.encode(b"\xff\xd8\xff second");
        let view = |id: &str, file: &str| {
            serde_json::json!({"type":"event_msg","payload":{"type":"item_completed","item":{"type":"ImageView","id":id,"path":file}}}).to_string() + "\n"
        };
        let call = serde_json::json!({"type":"response_item","payload":{"type":"custom_tool_call","call_id":"x","name":"exec","input":"look"}}).to_string() + "\n";
        let a = view("exec-1", "/tmp/tap-code-gone-a.png");
        let b = view("exec-2", "/tmp/tap-code-gone-b.png");
        let output = serde_json::json!({"type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"x","output":[
            {"type":"input_text","text":"done"},
            {"type":"input_image","image_url":format!("data:image/png;base64,{first}")},
            {"type":"input_image","image_url":format!("data:image/jpeg;base64,{second}")}
        ]}}).to_string() + "\n";
        let path = directory.path().join("rollout.jsonl");
        std::fs::write(&path, format!("{call}{a}{b}{output}")).unwrap();
        let at_a = call.len() as u64;
        let at_b = at_a + a.len() as u64;
        assert_eq!(image(&path, at_a, 0, None).unwrap().mime, "image/png");
        assert_eq!(image(&path, at_b, 0, None).unwrap().mime, "image/jpeg");
    }
}
