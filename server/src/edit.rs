//! 檔案頁的編輯：讀出原始內容與版本（內容的雜湊），存回時比對版本，在你編輯時被別人
//! （例如 CLI）改過就不覆蓋。只能寫會話的專案目錄（或它的 worktree）裡的一般文字檔。

use sha2::{Digest, Sha256};
use std::{
    fs,
    io::Write,
    path::{Path, PathBuf},
    sync::Mutex,
};

/// 能在這裡編輯的最大檔案。
pub const MAX_BYTES: u64 = 1024 * 1024;

/// 讀出來要編輯的檔案。
#[derive(Debug, Clone, PartialEq)]
pub struct Opened {
    pub content: String,
    /// 內容的版本（SHA-256 的前 16 個十六進位字）。
    pub etag: String,
    pub readonly: bool,
}

static LOCK: Mutex<()> = Mutex::new(());

#[derive(Debug, Clone, PartialEq)]
pub enum Error {
    Missing,
    Exists,
    /// 不在會話的專案目錄（或 worktree）裡。
    Outside,
    NotFile,
    TooLarge,
    Binary,
    ReadOnly,
    /// 在你編輯時被改過了；帶著現在的版本。
    Conflict(String),
    Io(String),
}

impl Error {
    pub fn message(&self) -> String {
        match self {
            Self::Missing => "文件不存在".into(),
            Self::Exists => "文件已存在".into(),
            Self::Outside => "只能编辑这个会话项目目录里的文件".into(),
            Self::NotFile => "不是一般的文件（目录、符号链接或设备）".into(),
            Self::TooLarge => "文件超过 1 MB，不能在这里编辑".into(),
            Self::Binary => "不是文字文件，不能在这里编辑".into(),
            Self::ReadOnly => "文件是只读的".into(),
            Self::Conflict(_) => "文件在你编辑时被改过了".into(),
            Self::Io(error) => format!("读写文件失败：{error}"),
        }
    }
}

pub fn etag_of(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    digest[..8]
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

/// `path` 在 `roots`（會話的專案目錄、worktree）之一裡面：比對正規化後的路徑，符號連結
/// 跳出去的不算。檔案還不存在時看它所在的目錄。
fn inside(path: &Path, roots: &[PathBuf]) -> bool {
    let real = path.canonicalize().or_else(|_| {
        let parent = path.parent().ok_or(std::io::ErrorKind::NotFound)?;
        Ok::<_, std::io::Error>(
            parent
                .canonicalize()?
                .join(path.file_name().unwrap_or_default()),
        )
    });
    let Ok(real) = real else {
        return false;
    };
    // 版本控制自己的資料不讓改。
    if real.components().any(|part| part.as_os_str() == ".git") {
        return false;
    }
    roots
        .iter()
        .filter_map(|root| root.canonicalize().ok())
        .any(|root| real.starts_with(root))
}

/// 一般的檔案（不跟隨符號連結）且不太大。
fn regular(path: &Path) -> Result<fs::Metadata, Error> {
    let meta = fs::symlink_metadata(path).map_err(|_| Error::Missing)?;
    if !meta.file_type().is_file() {
        return Err(Error::NotFile);
    }
    if meta.len() > MAX_BYTES {
        return Err(Error::TooLarge);
    }
    Ok(meta)
}

fn text(bytes: Vec<u8>) -> Result<String, Error> {
    if bytes.contains(&0) {
        return Err(Error::Binary);
    }
    String::from_utf8(bytes).map_err(|_| Error::Binary)
}

pub fn read(path: &Path, roots: &[PathBuf]) -> Result<Opened, Error> {
    if !inside(path, roots) {
        return Err(Error::Outside);
    }
    let meta = regular(path)?;
    let bytes = fs::read(path).map_err(|error| Error::Io(error.to_string()))?;
    let etag = etag_of(&bytes);
    Ok(Opened {
        content: text(bytes)?,
        etag,
        readonly: meta.permissions().readonly(),
    })
}

/// 存回：現在的內容還是 `etag` 那一版才寫（`force` 時不比對）。先寫到同一個目錄的暫存檔、
/// 保留原本的權限，再改名蓋過去，寫到一半中斷不會留下壞掉的檔案。傳回新的版本。
pub fn write(
    path: &Path,
    roots: &[PathBuf],
    content: &str,
    etag: &str,
    force: bool,
) -> Result<String, Error> {
    let _guard = LOCK.lock().unwrap_or_else(|error| error.into_inner());
    if !inside(path, roots) {
        return Err(Error::Outside);
    }
    if content.len() as u64 > MAX_BYTES {
        return Err(Error::TooLarge);
    }
    let _ = text(content.as_bytes().to_vec())?;
    let meta = regular(path)?;
    if meta.permissions().readonly() {
        return Err(Error::ReadOnly);
    }
    let current = etag_of(&fs::read(path).map_err(|error| Error::Io(error.to_string()))?);
    if !force && current != etag {
        return Err(Error::Conflict(current));
    }
    let dir = path.parent().ok_or(Error::NotFile)?;
    let name = path.file_name().unwrap_or_default().to_string_lossy();
    let temporary = dir.join(format!(".{name}.tap-{}.tmp", std::process::id()));
    let result = (|| {
        let mut file = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&temporary)?;
        file.write_all(content.as_bytes())?;
        file.sync_all()?;
        fs::set_permissions(&temporary, meta.permissions())?;
        fs::rename(&temporary, path)
    })();
    if let Err(error) = result {
        let _ = fs::remove_file(&temporary);
        return Err(Error::Io(error.to_string()));
    }
    Ok(etag_of(content.as_bytes()))
}

fn is_git_component(part: &std::ffi::OsStr) -> bool {
    part.to_string_lossy().eq_ignore_ascii_case(".git")
}

/// 檢查要新建的路徑（中間多層父目錄可能尚不存在）：往上找到最深一層已存在的祖先目錄，
/// 確認其下無 `..` 或 `.git`，且已存在的祖先正規化後仍在 `roots` 之內（不經符號連結跳出）。
fn inside_for_create(path: &Path, roots: &[PathBuf]) -> Result<(), Error> {
    use std::path::Component;
    let Some(file_name) = path.file_name() else {
        return Err(Error::NotFile);
    };
    let name_str = file_name.to_string_lossy();
    if name_str.is_empty() || name_str == "." || name_str == ".." || name_str.contains('\0') {
        return Err(Error::NotFile);
    }
    for comp in path.components() {
        match comp {
            Component::ParentDir => return Err(Error::Outside),
            Component::Normal(seg) if is_git_component(seg) => return Err(Error::Outside),
            _ => {}
        }
    }
    let canon_roots: Vec<PathBuf> = roots
        .iter()
        .filter_map(|root| root.canonicalize().ok())
        .collect();
    if canon_roots.is_empty() {
        return Err(Error::Outside);
    }
    // 找出最深一層已存在的祖先路徑（含符號連結本身）。
    let mut cur = path.parent();
    while let Some(dir) = cur {
        if dir.as_os_str().is_empty() {
            return Err(Error::Outside);
        }
        if fs::symlink_metadata(dir).is_ok() {
            let real_dir = dir.canonicalize().map_err(|_| Error::Outside)?;
            if !real_dir.is_dir() {
                return Err(Error::NotFile);
            }
            if real_dir
                .components()
                .any(|part| is_git_component(part.as_os_str()))
            {
                return Err(Error::Outside);
            }
            if !canon_roots.iter().any(|root| real_dir.starts_with(root)) {
                return Err(Error::Outside);
            }
            // 若目標本身已存在且是跳出 roots 的符號連結，優先回報 Outside。
            if let Ok(meta) = fs::symlink_metadata(path) {
                if meta.file_type().is_symlink() {
                    let stays_in = path
                        .canonicalize()
                        .ok()
                        .is_some_and(|target| canon_roots.iter().any(|r| target.starts_with(r)));
                    if !stays_in {
                        return Err(Error::Outside);
                    }
                }
                return Err(Error::Exists);
            }
            return Ok(());
        }
        cur = dir.parent();
    }
    Err(Error::Outside)
}

/// 新建文字檔：自動建立尚不存在的中間父目錄，以暫存檔同步寫入後原子發佈；目標已存在時回 `Error::Exists`。
pub fn create(path: &Path, roots: &[PathBuf], content: &str) -> Result<String, Error> {
    let _guard = LOCK.lock().unwrap_or_else(|error| error.into_inner());
    if content.len() as u64 > MAX_BYTES {
        return Err(Error::TooLarge);
    }
    let _ = text(content.as_bytes().to_vec())?;
    inside_for_create(path, roots)?;
    let dir = path.parent().ok_or(Error::NotFile)?;
    fs::create_dir_all(dir).map_err(|error| Error::Io(error.to_string()))?;
    if fs::symlink_metadata(path).is_ok() {
        return Err(Error::Exists);
    }
    let name = path.file_name().unwrap_or_default().to_string_lossy();
    let temporary = dir.join(format!(".{name}.tap-{}.tmp", std::process::id()));
    let _ = fs::remove_file(&temporary);
    let result: Result<(), Error> = (|| {
        let mut options = fs::OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        if name.starts_with(".env") {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut file = options
            .open(&temporary)
            .map_err(|error| Error::Io(error.to_string()))?;
        file.write_all(content.as_bytes())
            .map_err(|error| Error::Io(error.to_string()))?;
        file.sync_all()
            .map_err(|error| Error::Io(error.to_string()))?;
        drop(file);
        match fs::hard_link(&temporary, path) {
            Ok(()) => {
                let _ = fs::remove_file(&temporary);
                Ok(())
            }
            Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => Err(Error::Exists),
            Err(_) => {
                if fs::symlink_metadata(path).is_ok() {
                    return Err(Error::Exists);
                }
                fs::rename(&temporary, path).map_err(|error| Error::Io(error.to_string()))
            }
        }
    })();
    if let Err(error) = result {
        let _ = fs::remove_file(&temporary);
        return Err(error);
    }
    Ok(etag_of(content.as_bytes()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn saves_only_the_version_you_opened_inside_the_project() {
        let project = tempfile::tempdir().unwrap();
        let roots = [project.path().to_path_buf()];
        let path = project.path().join("a.txt");
        fs::write(&path, "one\r\n").unwrap();
        let opened = read(&path, &roots).unwrap();
        assert_eq!(opened.content, "one\r\n");
        // CLI 在你編輯時改了檔案：不覆蓋，告訴你現在的版本。
        fs::write(&path, "two\n").unwrap();
        let conflict = write(&path, &roots, "mine\n", &opened.etag, false).unwrap_err();
        assert_eq!(conflict, Error::Conflict(etag_of(b"two\n")));
        assert_eq!(fs::read_to_string(&path).unwrap(), "two\n");
        // 照現在的版本存，或明確要覆蓋。
        let etag = write(&path, &roots, "mine\n", &etag_of(b"two\n"), false).unwrap();
        assert_eq!(etag, etag_of(b"mine\n"));
        write(&path, &roots, "forced\n", "stale", true).unwrap();
        assert_eq!(fs::read_to_string(&path).unwrap(), "forced\n");
        // 沒有留下暫存檔。
        assert_eq!(fs::read_dir(project.path()).unwrap().count(), 1);
    }

    // 建符號連結（Windows 要另外的權限）。
    #[cfg(unix)]
    #[test]
    fn refuses_files_outside_binaries_links_and_git_data() {
        let project = tempfile::tempdir().unwrap();
        let other = tempfile::tempdir().unwrap();
        let roots = [project.path().to_path_buf()];
        fs::write(other.path().join("x.txt"), "x").unwrap();
        assert_eq!(
            read(&other.path().join("x.txt"), &roots).unwrap_err(),
            Error::Outside
        );
        std::os::unix::fs::symlink(other.path().join("x.txt"), project.path().join("link.txt"))
            .unwrap();
        assert_eq!(
            read(&project.path().join("link.txt"), &roots).unwrap_err(),
            Error::Outside
        );
        fs::write(project.path().join("b.bin"), [0u8, 1, 2]).unwrap();
        assert_eq!(
            read(&project.path().join("b.bin"), &roots).unwrap_err(),
            Error::Binary
        );
        fs::create_dir_all(project.path().join(".git")).unwrap();
        fs::write(project.path().join(".git/config"), "x").unwrap();
        assert_eq!(
            read(&project.path().join(".git/config"), &roots).unwrap_err(),
            Error::Outside
        );
        assert_eq!(
            read(&project.path().join("nope.txt"), &roots).unwrap_err(),
            Error::Missing
        );
    }

    #[test]
    fn creates_nested_files_and_rejects_duplicates_dot_git_and_escapes() {
        let project = tempfile::tempdir().unwrap();
        let other = tempfile::tempdir().unwrap();
        let roots = [project.path().to_path_buf()];

        let nested = project.path().join("src/components/Button.tsx");
        let etag = create(&nested, &roots, "export const Button = 1;\n").unwrap();
        assert_eq!(etag, etag_of(b"export const Button = 1;\n"));
        assert_eq!(
            fs::read_to_string(&nested).unwrap(),
            "export const Button = 1;\n"
        );

        // 已存在時回 Exists，不覆蓋原內容。
        assert_eq!(create(&nested, &roots, "other").unwrap_err(), Error::Exists);
        assert_eq!(
            fs::read_to_string(&nested).unwrap(),
            "export const Button = 1;\n"
        );

        // 拒絕 ..、.git、含空字元的二進位內容、外部目錄。
        assert_eq!(
            create(&project.path().join("../escape.txt"), &roots, "x").unwrap_err(),
            Error::Outside
        );
        assert_eq!(
            create(&project.path().join(".git/hooks/pre-commit"), &roots, "x").unwrap_err(),
            Error::Outside
        );
        assert_eq!(
            create(&other.path().join("out.txt"), &roots, "x").unwrap_err(),
            Error::Outside
        );
        assert_eq!(
            create(&project.path().join("bad.txt"), &roots, "a\0b").unwrap_err(),
            Error::Binary
        );

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let env_file = project.path().join(".env.local");
            create(&env_file, &roots, "SECRET=1\n").unwrap();
            let mode = fs::metadata(&env_file).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600);

            std::os::unix::fs::symlink(other.path(), project.path().join("out_dir")).unwrap();
            assert_eq!(
                create(&project.path().join("out_dir/sub/x.txt"), &roots, "x").unwrap_err(),
                Error::Outside
            );
        }
    }
}
