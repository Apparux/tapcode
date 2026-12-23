//! 以已開啟的目錄 fd 相對存取，專案路徑被替換時不可跨目錄寫入。這套做法要 Unix 的 openat 一族；其他系統
//! （Windows 要改照目錄 handle 相對存取，是之後的工作）回「不支援」。
use super::{nearby::Link, ApiError, ApiResult, UploadQuery};
use crate::{uploads::LIMIT, AppState};
use axum::{
    body::to_bytes,
    extract::{Path, Query, Request, State},
    http::{header, StatusCode},
    Extension, Json,
};
#[cfg(unix)]
use rustix::fs::{self as fs, AtFlags, FileType, Mode, OFlags};
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    path::PathBuf,
    sync::{Arc, Mutex},
    time::Duration,
};
#[cfg(unix)]
use std::{io::Write, os::fd::OwnedFd, time::Instant};
#[derive(Clone)]
#[cfg_attr(not(unix), allow(dead_code))]
pub(super) struct Capacity {
    state: Arc<Mutex<HashMap<(u64, u64), usize>>>,
    project: usize,
    all: usize,
}
impl Default for Capacity {
    fn default() -> Self {
        Self {
            state: Default::default(),
            project: 256 << 20,
            all: 100 << 20,
        }
    }
}
#[cfg(unix)]
struct Reservation {
    cap: Capacity,
    root: OwnedFd,
    staging: OwnedFd,
    dir: OwnedFd,
    key: (u64, u64),
    bytes: usize,
}
/// 沒有 openat 的系統拿不到保留（`reserve` 一律回不支援）。
#[cfg(not(unix))]
struct Reservation(std::convert::Infallible);
#[cfg(unix)]
impl Drop for Reservation {
    fn drop(&mut self) {
        let mut m = self.cap.state.lock().unwrap();
        let n = m.get_mut(&self.key).unwrap();
        *n -= self.bytes;
        if *n == 0 {
            m.remove(&self.key);
        }
    }
}
fn storage() -> ApiError {
    ApiError(
        StatusCode::INSUFFICIENT_STORAGE,
        "无法安全计量或保存附件".into(),
    )
}
#[cfg(unix)]
fn folder(parent: &OwnedFd, name: &str) -> Result<OwnedFd, ApiError> {
    match fs::mkdirat(parent, name, Mode::from_raw_mode(0o700)) {
        Ok(()) | Err(rustix::io::Errno::EXIST) => {}
        Err(_) => return Err(storage()),
    }
    fs::openat(
        parent,
        name,
        OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
        Mode::empty(),
    )
    .map_err(|_| storage())
}
#[cfg(unix)]
fn used(fd: &OwnedFd) -> Result<usize, ApiError> {
    let start = Instant::now();
    let mut bytes = 0usize;
    for (i, item) in fs::Dir::read_from(fd).map_err(|_| storage())?.enumerate() {
        if i >= 16384 || start.elapsed() > Duration::from_secs(1) {
            return Err(storage());
        }
        let e = item.map_err(|_| storage())?;
        if matches!(e.file_name().to_bytes(), b"." | b"..") {
            continue;
        }
        let st = fs::statat(fd, e.file_name(), AtFlags::SYMLINK_NOFOLLOW).map_err(|_| storage())?;
        if FileType::from_raw_mode(st.st_mode) != FileType::RegularFile {
            return Err(storage());
        }
        bytes = bytes.saturating_add(st.st_size as usize);
    }
    Ok(bytes)
}
// 只回收專用暫存目錄中由本流程保留的名稱；不按檔名猜測 uploads 內哪些檔案可刪。
// 目錄 flock 串接不同 Core 的寫入與復原。程序崩潰時核心會釋鎖，下一次可安全清暫存。
#[cfg(unix)]
struct StagingLock<'a>(&'a OwnedFd);
#[cfg(unix)]
impl<'a> StagingLock<'a> {
    fn take(dir: &'a OwnedFd) -> Result<Self, ApiError> {
        fs::flock(dir, fs::FlockOperation::NonBlockingLockExclusive).map_err(|_| {
            ApiError(
                StatusCode::TOO_MANY_REQUESTS,
                "项目正在保存附件，请重试".into(),
            )
        })?;
        Ok(Self(dir))
    }
}
#[cfg(unix)]
impl Drop for StagingLock<'_> {
    fn drop(&mut self) {
        let _ = fs::flock(self.0, fs::FlockOperation::Unlock);
    }
}
#[cfg(unix)]
fn recover(dir: &OwnedFd) -> Result<(), ApiError> {
    let _lock = StagingLock::take(dir)?;
    let start = Instant::now();
    for (i, e) in fs::Dir::read_from(dir).map_err(|_| storage())?.enumerate() {
        if i > 1024 || start.elapsed() > Duration::from_secs(1) {
            return Err(storage());
        }
        let e = e.map_err(|_| storage())?;
        let name = e.file_name();
        if let Ok(text) = name.to_str() {
            if let Some(id) = text.strip_suffix(".part") {
                if id.len() == 32
                    && id.bytes().all(|b| b.is_ascii_hexdigit())
                    && fs::statat(dir, name, AtFlags::SYMLINK_NOFOLLOW)
                        .map(|s| FileType::from_raw_mode(s.st_mode) == FileType::RegularFile)
                        .unwrap_or(false)
                {
                    fs::unlinkat(dir, name, AtFlags::empty()).map_err(|_| storage())?;
                }
            }
        }
    }
    Ok(())
}
impl Capacity {
    #[cfg(test)]
    pub(super) fn with_limits(project: usize, all: usize) -> Self {
        Self {
            project,
            all,
            ..Default::default()
        }
    }
    #[cfg(test)]
    pub(super) fn has_reservations(&self) -> bool {
        !self.state.lock().unwrap().is_empty()
    }
    #[cfg(not(unix))]
    fn reserve(&self, _project: &std::path::Path, _bytes: usize) -> Result<Reservation, ApiError> {
        Err(ApiError(
            StatusCode::NOT_IMPLEMENTED,
            "此系统暂不支持通过局域网上传附件".into(),
        ))
    }
    #[cfg(unix)]
    fn reserve(&self, project: &std::path::Path, bytes: usize) -> Result<Reservation, ApiError> {
        let root = fs::open(
            project,
            OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::RDONLY | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .map_err(|_| storage())?;
        let top = folder(&root, ".tap-code")?;
        let dir = folder(&top, "uploads")?;
        let staging = folder(&top, "nearby-upload-staging")?;
        let st = fs::fstat(&dir).map_err(|_| storage())?;
        let key = (st.st_dev as u64, st.st_ino as u64);
        let mut map = self.state.lock().unwrap();
        if map.values().sum::<usize>().saturating_add(bytes) > self.all {
            return Err(ApiError(
                StatusCode::TOO_MANY_REQUESTS,
                "正在上传的附件过多".into(),
            ));
        }
        recover(&staging)?;
        if used(&dir)?
            .saturating_add(map.get(&key).copied().unwrap_or(0))
            .saturating_add(bytes)
            > self.project
        {
            return Err(storage());
        }
        *map.entry(key).or_default() += bytes;
        Ok(Reservation {
            cap: self.clone(),
            root: top,
            staging,
            dir,
            key,
            bytes,
        })
    }
}
#[cfg(not(unix))]
impl Reservation {
    fn save(&self, _name: &str, _data: &[u8]) -> Result<String, ApiError> {
        match self.0 {}
    }
}
#[cfg(unix)]
impl Reservation {
    fn save(&self, name: &str, data: &[u8]) -> Result<String, ApiError> {
        let lock = self.cap.state.lock().unwrap();
        let _staging_lock = StagingLock::take(&self.staging)?;
        if used(&self.dir)?.saturating_add(lock[&self.key]) > self.cap.project {
            return Err(storage());
        }
        let flags =
            OFlags::CREATE | OFlags::EXCL | OFlags::WRONLY | OFlags::CLOEXEC | OFlags::NOFOLLOW;
        match fs::openat(&self.root, ".gitignore", flags, Mode::from_raw_mode(0o600)) {
            Ok(fd) => std::fs::File::from(fd)
                .write_all(b"*\n")
                .map_err(|_| storage())?,
            Err(rustix::io::Errno::EXIST) => {}
            Err(_) => return Err(storage()),
        };
        let (stem, ext) = crate::uploads::split(name);
        let ext = ext.map(|v| format!(".{v}")).unwrap_or_default();
        let dest = format!("{stem}-{}{ext}", uuid::Uuid::new_v4().simple());
        let tmp = format!("{}.part", uuid::Uuid::new_v4().simple());
        let fd = fs::openat(
            &self.staging,
            tmp.as_str(),
            flags,
            Mode::from_raw_mode(0o600),
        )
        .map_err(|_| storage())?;
        let mut f = std::fs::File::from(fd);
        let result = f.write_all(data).and_then(|_| f.sync_all()).and_then(|_| {
            fs::linkat(
                &self.staging,
                tmp.as_str(),
                &self.dir,
                dest.as_str(),
                AtFlags::empty(),
            )
            .map_err(Into::into)
        });
        let _ = fs::unlinkat(&self.staging, tmp.as_str(), AtFlags::empty());
        result.map_err(|_| storage())?;
        Ok(format!(".tap-code/uploads/{dest}"))
    }
}
pub(super) async fn upload(
    State(state): State<Arc<AppState>>,
    Extension(link): Extension<Link>,
    Path(id): Path<String>,
    Query(q): Query<UploadQuery>,
    req: Request,
) -> ApiResult<Json<Value>> {
    let bytes = req
        .headers()
        .get(header::CONTENT_LENGTH)
        .map(|h| {
            h.to_str()
                .ok()
                .and_then(|s| s.parse::<usize>().ok())
                .ok_or_else(storage)
        })
        .transpose()?
        .unwrap_or(LIMIT);
    if bytes > LIMIT || bytes == 0 {
        return Err(ApiError(
            StatusCode::PAYLOAD_TOO_LARGE,
            "附件大小无效".into(),
        ));
    }
    let path: PathBuf = state
        .sessions
        .project_path(&id)
        .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "会话不存在".into()))?;
    let cap = link.limits().upload.clone();
    let dir = path.clone();
    let r = tokio::task::spawn_blocking(move || cap.reserve(&dir, bytes))
        .await
        .map_err(ApiError::bad)??;
    let body = tokio::time::timeout(Duration::from_secs(30), to_bytes(req.into_body(), bytes))
        .await
        .map_err(|_| ApiError(StatusCode::REQUEST_TIMEOUT, "上传超时".into()))?
        .map_err(|_| ApiError(StatusCode::PAYLOAD_TOO_LARGE, "附件超过上限".into()))?;
    if body.is_empty() {
        return Err(ApiError::bad("文件为空"));
    }
    let relative = tokio::task::spawn_blocking(move || r.save(&q.name, &body))
        .await
        .map_err(ApiError::bad)??;
    Ok(Json(
        json!({"relative":relative,"path":path.join(&relative)}),
    ))
}

#[cfg(test)]
#[cfg(unix)]
mod tests {
    use super::*;
    #[test]
    fn nearby_upload_project_and_global_reservations() {
        let a = tempfile::tempdir().unwrap();
        let b = tempfile::tempdir().unwrap();
        let cap = Capacity {
            state: Default::default(),
            project: 8,
            all: 10,
        };
        let first = cap.reserve(a.path(), 6).unwrap();
        assert!(cap.reserve(a.path(), 3).is_err());
        assert!(cap.reserve(b.path(), 5).is_err());
        let other = cap.reserve(b.path(), 4).unwrap();
        drop(other);
        std::fs::write(a.path().join(".tap-code/uploads/other"), b"external").unwrap();
        assert!(first.save("bad", b"x").is_err());
        drop(first);
        assert!(!cap.has_reservations());
        std::fs::remove_file(a.path().join(".tap-code/uploads/other")).unwrap();
        let first = cap.reserve(a.path(), 6).unwrap();
        // 用已移除的暫存目錄 fd 製造真正的 openat 寫檔失敗，不靠 root 也不靠 chmod。
        std::fs::remove_dir(a.path().join(".tap-code/nearby-upload-staging")).unwrap();
        assert!(first.save("bad", b"x").is_err());
        drop(first);
        assert!(!cap.has_reservations());
        let first = cap.reserve(a.path(), 6).unwrap();
        let name = first.save("photo.png", &[1; 6]).unwrap();
        drop(first);
        assert!(name.ends_with(".png"));
        let restarted = Capacity {
            state: Default::default(),
            project: 8,
            all: 10,
        };
        let orphan = a
            .path()
            .join(".tap-code/nearby-upload-staging/0123456789abcdef0123456789abcdef.part");
        std::fs::write(&orphan, b"tmp").unwrap();
        assert!(restarted.reserve(a.path(), 3).is_err());
        assert!(!orphan.exists());
        std::fs::remove_file(a.path().join(name)).unwrap();
        assert!(restarted.reserve(a.path(), 8).is_ok());
        std::os::unix::fs::symlink(b.path(), a.path().join(".tap-code/uploads/link")).unwrap();
        assert!(cap.reserve(a.path(), 1).is_err());
    }
}
