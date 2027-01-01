//! 檔案權限與身分：只給自己的檔案與資料夾、檔案的識別（同一個檔案被換掉了沒有）、執行權限、目前的使用者。
//! 憑據的鑰匙（storage.rs）、保管程序與 hook 的 socket（holder.rs、sockets.rs）、回退紀錄的掃描（rewinds.rs）、
//! 停止與卸載服務的工作目錄（update/lifecycle.rs）照這裡做，不直接用 Unix 的權限位元。
//!
//! Unix（Linux、macOS）照權限位元與 uid。Windows 的權限是 ACL：「只給自己」（`private_file`、別人沒有權限位元
//! 的 `set_mode`，例如資料目錄、資料庫與 credential.key）設成只有目前使用者能存取、不繼承上層的 ACL（資料夾的
//! 讓底下新建的檔案與資料夾繼承，SQLite 之後建的 -wal、-shm 也只給自己）；別人有權限位元的 `set_mode` 不做事。
//! 建資料夾（`private_dir`）照一般的建（繼承上層），從 `Metadata` 拿的檔案識別與使用者 ID 回「讀不到」（`None`）；
//! 照路徑問的檔案識別（`path_id`）是檔案索引（GetFileInformationByHandle）。保管程序的 named pipe 與每個會話的
//! Job Object（ipc.rs、job.rs）建立時帶的「只給目前使用者」安全描述元（`OnlyMine`）與核對連線另一端的使用者
//! （`User`）也在這裡。

use std::{
    fs::{DirBuilder, File, Metadata},
    io,
    path::Path,
};

/// 建一個新檔案、打開來寫，只給自己讀寫（Unix 的 0600，Windows 只給目前使用者的 ACL）。已經有時回
/// `AlreadyExists`。Windows 建檔時就帶著 ACL，沒有一段時間是別人讀得到的。
pub fn private_file(path: &Path) -> io::Result<File> {
    imp::private_file(path)
}

/// 建資料夾時只給自己（0700）。
pub fn private_dir() -> DirBuilder {
    imp::private_dir()
}

/// 改成這個權限（Unix 的權限位元，例如 0o600）。Windows 只處理「只給自己」（別人沒有權限位元，例如 0o700、
/// 0o600）：設成只有目前使用者能存取的 ACL，已經是了就不動（資料夾改 ACL 時系統會重算底下每個檔案）；其他的
/// 不做事。
pub fn set_mode(path: &Path, mode: u32) -> io::Result<()> {
    imp::set_mode(path, mode)
}

/// 檔案的識別（Unix 的 inode）：同一個路徑換成別的檔案時會變；讀不到時是 `None`。
pub fn file_id(meta: &Metadata) -> Option<u64> {
    imp::file_id(meta)
}

/// 已開啟檔案代碼的跨平台唯一識別（Unix 為 `(dev, ino)`，Windows 為 `(VolumeSerialNumber, 128-bit FileId)`）。
pub fn file_handle_id(file: &File) -> Option<(u64, u128)> {
    imp::file_handle_id(file)
}

/// 跨程序排他檔案鎖（Unix `flock(LOCK_EX)`，Windows `LockFileEx(LOCKFILE_EXCLUSIVE_LOCK)`），釋放時自動解鎖。
pub struct ExclusiveFileLock(#[allow(dead_code)] imp::ExclusiveFileLock);

pub fn lock_exclusive(path: &Path) -> io::Result<ExclusiveFileLock> {
    imp::lock_exclusive(path).map(ExclusiveFileLock)
}

/// 這個路徑上的檔案的識別（不跟著連結）：Unix 的 inode，Windows 的檔案索引。同一個路徑換成別的檔案時會變；
/// 不在了、讀不到時是 `None`。保管程序照它看自己的 socket（Windows 是寫著 pipe 名稱的標記檔）還在不在。
pub fn path_id(path: &Path) -> Option<u64> {
    imp::path_id(path)
}

/// 能不能執行（Unix 看執行權限位元；其他系統是一般檔案就算）。
pub fn executable(meta: &Metadata) -> bool {
    imp::executable(meta)
}

/// 這個程序的使用者 ID（Unix 的 uid）；沒有的系統是 `None`。
pub fn user_id() -> Option<u32> {
    imp::user_id()
}

/// 這個程序的有效使用者 ID（Unix 的 euid，0 是 root）；沒有的系統是 `None`。
pub fn effective_user_id() -> Option<u32> {
    imp::effective_user_id()
}

#[cfg(all(test, windows))]
pub(in crate::system) use imp::kernel_object_only_mine;
#[cfg(windows)]
pub(in crate::system) use imp::{OnlyMine, User};

/// 這個檔案或資料夾的 ACL 是不是只給目前使用者（不繼承上層、只有一條允許目前使用者完全控制的
/// ACE，或繼承自這樣的資料夾）。
#[cfg(windows)]
pub(crate) fn only_current_user(path: &Path) -> io::Result<bool> {
    imp::only_user(path, &imp::User::current()?)
}

/// 建立僅目前使用者可存取的私有資料夾（Unix 為 `0700`，Windows 建立時一併套用受保護可繼承 DACL）。
pub fn create_private_dir(path: &Path) -> io::Result<()> {
    #[cfg(windows)]
    {
        imp::create_private_dir(path)
    }
    #[cfg(not(windows))]
    {
        private_dir().create(path)
    }
}

/// Windows：以不跟隨重解析點的 handle 核對路徑類型、本機固定 NTFS 卷、擁有者與私有 DACL。
/// 路徑不存在時回傳 `Err(NotFound)`；存在但不符安全條件時回傳 `Ok(false)`。
#[cfg(windows)]
pub(crate) fn verify_private_path(path: &Path, expect_dir: bool) -> io::Result<bool> {
    imp::verify_private_path(path, expect_dir)
}

/// Windows：不跟隨重解析點、只開普通檔案供唯讀使用。
#[cfg(windows)]
pub(crate) fn open_regular_no_follow(path: &Path) -> io::Result<File> {
    imp::open_regular_no_follow(path)
}

/// 不覆蓋既有目標的同卷原子改名（Linux `renameat2(..., RENAME_NOREPLACE)`、macOS `renamex_np(..., RENAME_EXCL)`、
/// Windows `MoveFileExW(..., 0)`；Unix 檔案系統不支援旗標時退回 `hard_link` 加移除來源）。
pub fn move_no_replace(from: &Path, to: &Path) -> io::Result<()> {
    imp::move_no_replace(from, to)
}

/// Windows：同卷原子替換（`MoveFileExW(..., MOVEFILE_REPLACE_EXISTING)`），僅用於 Core 私有檔。
#[cfg(windows)]
pub(crate) fn move_replace(from: &Path, to: &Path) -> io::Result<()> {
    imp::move_replace(from, to)
}

/// Windows：不跟隨重解析點地刪除私有暫存樹（支援長路徑與清除唯讀屬性）。
#[cfg(windows)]
pub(crate) fn remove_tree_no_follow(path: &Path) -> io::Result<()> {
    imp::remove_tree_no_follow(path)
}

#[cfg(windows)]
#[allow(unused_imports)]
pub(crate) use imp::{
    apply_preserved_security_before_replace, apply_project_inherited_dacl_before_create,
    clear_readonly_no_follow, create_directory_junction, create_unprivileged_file_symlink,
    inspect_path_no_follow, is_single_link_regular_file_with_bytes, open_regular_for_secret_env,
    path_others_readable, replace_verified_regular_file, restore_preserved_security_after_replace,
    restore_project_inherited_dacl_after_create, verify_dir_no_follow, DirCheck,
    WindowsOpenRegularError, WindowsOpenedRegularFile, WindowsPreservedSecurity,
};

/// Windows：checkout 完成後逐段枚舉長名稱、reparse 與 128 位元 file ID，確認無 8.3 短名覆蓋或重解析點。
#[cfg(windows)]
pub(crate) fn verify_windows_stage_entries(
    stage: &Path,
    expected_paths: &[String],
) -> Result<(), String> {
    imp::verify_windows_stage_entries(stage, expected_paths)
}

/// Windows：在快進合併前檢查工作樹中是否已有重解析點或 8.3 短名稱別名與待寫入路徑碰撞。
#[cfg(windows)]
pub(crate) fn check_windows_short_name_collisions(
    root: &Path,
    incoming_paths: &[String],
) -> Result<(), String> {
    imp::check_windows_short_name_collisions(root, incoming_paths)
}

/// 這個資料夾（或檔案）是不是只屬於自己：擁有者是自己、別人沒有任何權限。只在 Unix 上有意義，
/// 呼叫的一方本身就只在 Unix 上用（/tmp 底下的 socket 資料夾、服務的工作目錄）。
#[cfg(unix)]
pub fn only_mine(meta: &Metadata) -> bool {
    use std::os::unix::fs::MetadataExt;
    Some(meta.uid()) == user_id() && meta.mode() & 0o077 == 0
}

/// 同 `only_mine`，照有效使用者 ID 比（以 root 執行、要確認是 root 自己的）。
#[cfg(unix)]
pub fn only_effective_mine(meta: &Metadata) -> bool {
    use std::os::unix::fs::MetadataExt;
    Some(meta.uid()) == effective_user_id() && meta.mode() & 0o077 == 0
}

#[cfg(unix)]
mod imp {
    use std::{
        fs::{DirBuilder, File, Metadata, OpenOptions},
        io,
        os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt},
        path::Path,
    };

    pub fn private_file(path: &Path) -> io::Result<File> {
        OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(path)
    }

    pub fn private_dir() -> DirBuilder {
        let mut builder = DirBuilder::new();
        builder.mode(0o700);
        builder
    }

    pub fn set_mode(path: &Path, mode: u32) -> io::Result<()> {
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode))
    }

    pub fn file_id(meta: &Metadata) -> Option<u64> {
        Some(meta.ino())
    }

    pub fn file_handle_id(file: &File) -> Option<(u64, u128)> {
        let meta = file.metadata().ok()?;
        Some((meta.dev(), u128::from(meta.ino())))
    }

    pub struct ExclusiveFileLock(File);

    impl Drop for ExclusiveFileLock {
        fn drop(&mut self) {
            use std::os::fd::AsRawFd;
            // SAFETY：`self.0` 仍開啟；解鎖失敗不影響緊接著關閉 fd。
            let _ = unsafe { libc::flock(self.0.as_raw_fd(), libc::LOCK_UN) };
        }
    }

    pub fn lock_exclusive(path: &Path) -> io::Result<ExclusiveFileLock> {
        use std::os::fd::AsRawFd;
        let file = OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .mode(0o600)
            .open(path)?;
        loop {
            // SAFETY：`file` 為有效的開啟檔案描述子。
            if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX) } == 0 {
                return Ok(ExclusiveFileLock(file));
            }
            let err = io::Error::last_os_error();
            if err.kind() != io::ErrorKind::Interrupted {
                return Err(err);
            }
        }
    }

    pub fn path_id(path: &Path) -> Option<u64> {
        std::fs::symlink_metadata(path)
            .ok()
            .and_then(|meta| file_id(&meta))
    }

    pub fn executable(meta: &Metadata) -> bool {
        meta.permissions().mode() & 0o111 != 0
    }

    pub fn user_id() -> Option<u32> {
        // SAFETY：getuid 沒有參數，不會失敗。
        Some(unsafe { libc::getuid() })
    }

    pub fn effective_user_id() -> Option<u32> {
        // SAFETY：geteuid 沒有參數，不會失敗。
        Some(unsafe { libc::geteuid() })
    }

    pub fn move_no_replace(from: &Path, to: &Path) -> io::Result<()> {
        #[cfg(any(target_os = "linux", target_os = "macos"))]
        {
            use std::{ffi::CString, os::unix::ffi::OsStrExt};
            let from_c = CString::new(from.as_os_str().as_bytes()).map_err(|_| {
                io::Error::new(io::ErrorKind::InvalidInput, "path contains interior NUL")
            })?;
            let to_c = CString::new(to.as_os_str().as_bytes()).map_err(|_| {
                io::Error::new(io::ErrorKind::InvalidInput, "path contains interior NUL")
            })?;
            #[cfg(target_os = "linux")]
            // SAFETY：`from_c` 與 `to_c` 皆為以 NUL 結尾的有效 C 字串指標，於系統呼叫期間保持有效。
            let ok = unsafe {
                libc::syscall(
                    libc::SYS_renameat2,
                    libc::AT_FDCWD,
                    from_c.as_ptr(),
                    libc::AT_FDCWD,
                    to_c.as_ptr(),
                    libc::RENAME_NOREPLACE,
                ) == 0
            };
            #[cfg(target_os = "macos")]
            // SAFETY：`from_c` 與 `to_c` 皆為以 NUL 結尾的有效 C 字串指標，於系統呼叫期間保持有效。
            let ok =
                unsafe { libc::renamex_np(from_c.as_ptr(), to_c.as_ptr(), libc::RENAME_EXCL) == 0 };
            if ok {
                return Ok(());
            }
            let err = io::Error::last_os_error();
            let unsupported = err.raw_os_error().is_some_and(|code| {
                [libc::ENOSYS, libc::EINVAL, libc::ENOTSUP, libc::EOPNOTSUPP].contains(&code)
            });
            if !unsupported {
                return Err(err);
            }
        }
        std::fs::hard_link(from, to)?;
        let _ = std::fs::remove_file(from);
        Ok(())
    }
}

#[cfg(windows)]
mod imp {
    use std::{
        collections::{HashMap, HashSet},
        ffi::{c_void, OsString},
        fs::{DirBuilder, File, Metadata, OpenOptions},
        io::{self, Read},
        mem::size_of,
        os::windows::{
            ffi::{OsStrExt, OsStringExt},
            io::{AsRawHandle, FromRawHandle, OwnedHandle},
        },
        path::{Component, Path, PathBuf, Prefix},
        ptr::{null, null_mut},
    };
    use windows_sys::Win32::{
        Foundation::{
            LocalFree, ERROR_INSUFFICIENT_BUFFER, ERROR_NO_MORE_FILES, GENERIC_ALL, GENERIC_READ,
            GENERIC_WRITE, HANDLE, INVALID_HANDLE_VALUE,
        },
        Security::{
            AddAccessAllowedAceEx, AddAce,
            Authorization::{
                ConvertSidToStringSidW, ConvertStringSecurityDescriptorToSecurityDescriptorW,
                GetNamedSecurityInfoW, GetSecurityInfo, SetNamedSecurityInfoW, SetSecurityInfo,
                SDDL_REVISION_1, SE_FILE_OBJECT,
            },
            CreateWellKnownSid, EqualSid, GetAce, GetLengthSid, GetSecurityDescriptorControl,
            GetTokenInformation, InitializeAcl, InitializeSecurityDescriptor,
            SetSecurityDescriptorControl, SetSecurityDescriptorDacl, SetSecurityDescriptorOwner,
            TokenOwner, TokenUser, WinBuiltinAdministratorsSid, WinLocalSystemSid,
            ACCESS_ALLOWED_ACE, ACE_FLAGS, ACE_HEADER, ACL, ACL_REVISION, CONTAINER_INHERIT_ACE,
            DACL_SECURITY_INFORMATION, INHERITED_ACE, INHERIT_ONLY_ACE, OBJECT_INHERIT_ACE,
            OWNER_SECURITY_INFORMATION, PROTECTED_DACL_SECURITY_INFORMATION, PSECURITY_DESCRIPTOR,
            SECURITY_ATTRIBUTES, SECURITY_DESCRIPTOR, SECURITY_MAX_SID_SIZE, SE_DACL_PROTECTED,
            TOKEN_OWNER, TOKEN_QUERY, TOKEN_USER, UNPROTECTED_DACL_SECURITY_INFORMATION,
            WELL_KNOWN_SID_TYPE,
        },
        Storage::FileSystem::{
            CreateDirectoryW, CreateFileW, CreateSymbolicLinkW, DeleteFileW, FileAttributeTagInfo,
            FileBasicInfo, FileIdInfo, FindClose, FindFirstFileW, FindNextFileW, GetDriveTypeW,
            GetFileInformationByHandle, GetFileInformationByHandleEx, GetFileType,
            GetFinalPathNameByHandleW, GetVolumeInformationByHandleW, LockFileEx, MoveFileExW,
            RemoveDirectoryW, SetFileAttributesW, SetFileInformationByHandle, UnlockFileEx,
            BY_HANDLE_FILE_INFORMATION, CREATE_NEW, FILE_ALL_ACCESS, FILE_ATTRIBUTE_DIRECTORY,
            FILE_ATTRIBUTE_HIDDEN, FILE_ATTRIBUTE_NORMAL, FILE_ATTRIBUTE_READONLY,
            FILE_ATTRIBUTE_REPARSE_POINT, FILE_ATTRIBUTE_TAG_INFO, FILE_BASIC_INFO,
            FILE_FLAG_BACKUP_SEMANTICS, FILE_FLAG_OPEN_REPARSE_POINT, FILE_ID_INFO,
            FILE_NAME_NORMALIZED, FILE_READ_ATTRIBUTES, FILE_READ_DATA, FILE_SHARE_DELETE,
            FILE_SHARE_READ, FILE_SHARE_WRITE, FILE_TYPE_DISK, FILE_WRITE_ATTRIBUTES,
            LOCKFILE_EXCLUSIVE_LOCK, MOVEFILE_REPLACE_EXISTING, OPEN_EXISTING, READ_CONTROL,
            SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE, VOLUME_NAME_DOS, WIN32_FIND_DATAW,
            WRITE_DAC,
        },
        System::{
            SystemServices::IO_REPARSE_TAG_MOUNT_POINT,
            Threading::{
                GetCurrentProcess, OpenProcess, OpenProcessToken, PROCESS_QUERY_LIMITED_INFORMATION,
            },
            IO::{DeviceIoControl, OVERLAPPED},
        },
    };

    const FSCTL_SET_REPARSE_POINT: u32 = 0x0009_00A4;

    /// `DRIVE_FIXED`（winbase.h）：本機固定磁碟。
    const DRIVE_FIXED: u32 = 3;

    /// ACCESS_ALLOWED_ACE_TYPE（winnt.h）。
    const ACCESS_ALLOWED_ACE_TYPE: u8 = 0;
    /// SECURITY_DESCRIPTOR_REVISION（winnt.h）。
    const SECURITY_DESCRIPTOR_REVISION: u32 = 1;

    fn check(ok: i32) -> io::Result<()> {
        if ok == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    /// 結尾補 0 的 UTF-16 路徑；必要時替已正規化的本機磁碟絕對路徑加上 `\\?\` 以跨越 260 字元限制。
    fn wide(path: &Path) -> Vec<u16> {
        wide_with_long_opt(path, false)
    }

    fn wide_long(path: &Path) -> Vec<u16> {
        wide_with_long_opt(path, true)
    }

    fn wide_with_long_opt(path: &Path, always_verbatim: bool) -> Vec<u16> {
        let raw: Vec<u16> = path.as_os_str().encode_wide().collect();
        let needs_prefix = always_verbatim || raw.len() >= 240;
        if needs_prefix
            && !raw.starts_with(&[b'\\' as u16, b'\\' as u16, b'?' as u16, b'\\' as u16])
        {
            if let Some(normalized) = verbatim_drive_path(path) {
                return normalized.into_iter().chain(Some(0)).collect();
            }
        }
        raw.into_iter().chain(Some(0)).collect()
    }

    /// 僅當路徑為不含 `.`／`..` 的本機磁碟絕對路徑（例如 `C:\work\demo`）時回傳 `\\?\C:\work\demo` 的 UTF-16。
    fn verbatim_drive_path(path: &Path) -> Option<Vec<u16>> {
        let mut comps = path.components();
        let letter = match comps.next()? {
            Component::Prefix(prefix) => match prefix.kind() {
                Prefix::Disk(drive) => drive as char,
                _ => return None,
            },
            _ => return None,
        };
        if !matches!(comps.next(), Some(Component::RootDir)) {
            return None;
        }
        let mut out: Vec<u16> = format!(r"\\?\{}:\", letter).encode_utf16().collect();
        let mut first = true;
        for comp in comps {
            match comp {
                Component::Normal(seg) => {
                    if !first {
                        out.push(b'\\' as u16);
                    }
                    first = false;
                    out.extend(seg.encode_wide());
                }
                _ => return None,
            }
        }
        Some(out)
    }

    /// 一個程序的權杖上的使用者（目前使用者，或 named pipe 另一端的程序的使用者）的 SID，放在 TOKEN_USER 的
    /// 緩衝區裡（u64 對齊）。
    pub(in crate::system) struct User(Vec<u64>);

    impl User {
        /// 目前使用者（這個程序的權杖上的使用者）。
        pub(in crate::system) fn current() -> io::Result<Self> {
            // SAFETY：GetCurrentProcess 是不用關的虛擬代碼。
            Self::of_handle(unsafe { GetCurrentProcess() })
        }

        /// 另一個程序的使用者（named pipe 連線的另一端，照 GetNamedPipeClientProcessId／ServerProcessId 給的
        /// PID）：只以最低的查詢權限（PROCESS_QUERY_LIMITED_INFORMATION）打開它，再以 TOKEN_QUERY 打開它的權杖、
        /// 只讀權杖上的使用者。不讀它的記憶體、命令列與環境變數。打不開（別的使用者的程序、已經結束）時回錯誤。
        pub(in crate::system) fn of_process(pid: u32) -> io::Result<Self> {
            // SAFETY：只要查詢的權限、不繼承；傳回的程序代碼交給 OwnedHandle 關。
            let raw = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
            if raw.is_null() {
                return Err(io::Error::last_os_error());
            }
            // SAFETY：OpenProcess 剛給的程序代碼。
            let process = unsafe { OwnedHandle::from_raw_handle(raw) };
            Self::of_handle(process.as_raw_handle())
        }

        /// 已打開的程序代碼的使用者（代碼至少要有 `PROCESS_QUERY_LIMITED_INFORMATION`）。照代碼讀，不照 PID 重開：
        /// 核心池的 helper 核對父程序時，PID 已被重用也不會讀到別的程序。
        pub(in crate::system) fn of_handle(process: HANDLE) -> io::Result<Self> {
            let mut raw: HANDLE = null_mut();
            // SAFETY：只要查詢的權限；取得的權杖由下面的 OwnedHandle 關掉。
            check(unsafe { OpenProcessToken(process, TOKEN_QUERY, &mut raw) })?;
            // SAFETY：OpenProcessToken 成功時給的是那個程序的權杖，交給 OwnedHandle 關。
            let owned = unsafe { OwnedHandle::from_raw_handle(raw) };
            let token = owned.as_raw_handle();
            let mut length = 0u32;
            // SAFETY：先問要多大的緩衝區（這次一定因為緩衝區不夠而失敗）。
            unsafe { GetTokenInformation(token, TokenUser, null_mut(), 0, &mut length) };
            let error = io::Error::last_os_error();
            if error.raw_os_error() != Some(ERROR_INSUFFICIENT_BUFFER as i32) {
                return Err(error);
            }
            let mut buffer = vec![0u64; (length as usize).div_ceil(8)];
            // SAFETY：緩衝區至少 `length` 個位元組。
            check(unsafe {
                GetTokenInformation(
                    token,
                    TokenUser,
                    buffer.as_mut_ptr().cast(),
                    length,
                    &mut length,
                )
            })?;
            Ok(Self(buffer))
        }

        pub(in crate::system) fn sid(&self) -> *mut c_void {
            // SAFETY：緩衝區是 GetTokenInformation(TokenUser) 填好的 TOKEN_USER，對齊足夠。
            unsafe { (*self.0.as_ptr().cast::<TOKEN_USER>()).User.Sid }
        }

        /// 是不是同一個使用者（SID 一樣）。
        pub(in crate::system) fn same(&self, other: &User) -> bool {
            // SAFETY：兩個都是 TOKEN_USER 裡的有效 SID。
            unsafe { EqualSid(self.sid(), other.sid()) != 0 }
        }

        /// SID 的字串（S-1-5-21-…），寫進 SDDL 用。
        fn text(&self) -> io::Result<String> {
            let mut text: *mut u16 = null_mut();
            // SAFETY：SID 有效；成功時 `text` 是 LocalAlloc 配置、結尾有 0 的字串，下面讀完就釋放。
            check(unsafe { ConvertSidToStringSidW(self.sid(), &mut text) })?;
            // SAFETY：`text` 結尾有 0。
            let length = (0..)
                .take_while(|&index| unsafe { *text.add(index) } != 0)
                .count();
            // SAFETY：前 `length` 個 u16 都在配置的範圍裡。
            let value =
                String::from_utf16_lossy(unsafe { std::slice::from_raw_parts(text, length) });
            // SAFETY：ConvertSidToStringSidW 以 LocalAlloc 配置，只釋放一次。
            unsafe { LocalFree(text.cast()) };
            Ok(value)
        }
    }

    /// 目前程序權杖的預設擁有者 SID（`TokenOwner`）：一般使用者與 `TokenUser` 相同，
    /// 提權管理員則為 `BUILTIN\Administrators`。
    struct TokenDefaultOwner(Vec<u64>);

    impl TokenDefaultOwner {
        fn current() -> io::Result<Self> {
            let mut raw: HANDLE = null_mut();
            // SAFETY：GetCurrentProcess 是虛擬代碼，權杖交由 OwnedHandle 關閉。
            check(unsafe { OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut raw) })?;
            let owned = unsafe { OwnedHandle::from_raw_handle(raw) };
            let token = owned.as_raw_handle();
            let mut length = 0u32;
            unsafe { GetTokenInformation(token, TokenOwner, null_mut(), 0, &mut length) };
            let error = io::Error::last_os_error();
            if error.raw_os_error() != Some(ERROR_INSUFFICIENT_BUFFER as i32) {
                return Err(error);
            }
            let mut buffer = vec![0u64; (length as usize).div_ceil(8)];
            check(unsafe {
                GetTokenInformation(
                    token,
                    TokenOwner,
                    buffer.as_mut_ptr().cast(),
                    length,
                    &mut length,
                )
            })?;
            Ok(Self(buffer))
        }

        fn sid(&self) -> *mut c_void {
            // SAFETY：緩衝區已由 GetTokenInformation(TokenOwner) 填寫完成。
            unsafe { (*self.0.as_ptr().cast::<TOKEN_OWNER>()).Owner }
        }
    }

    /// 只給目前使用者的安全描述元：SDDL `D:P(A;;GA;;;<目前使用者的 SID>)`（不繼承上層、只有一條允許目前使用者
    /// 完全控制的 ACE；沒有 Everyone、沒有其他使用者）。保管程序的 named pipe（ipc.rs）與會話的 Job Object（job.rs）
    /// 建立時帶著它，建好的那一刻起就只有自己打得開。
    pub(in crate::system) struct OnlyMine(PSECURITY_DESCRIPTOR);

    // SAFETY：描述元是 ConvertStringSecurityDescriptorToSecurityDescriptorW 配置的唯讀資料，建好之後不再改，
    // 多條執行緒同時拿來建 pipe 的新 instance 沒有問題。
    unsafe impl Send for OnlyMine {}
    unsafe impl Sync for OnlyMine {}

    impl OnlyMine {
        pub(in crate::system) fn new() -> io::Result<Self> {
            let sddl = format!("D:P(A;;GA;;;{})", User::current()?.text()?);
            let wide: Vec<u16> = sddl.encode_utf16().chain(Some(0)).collect();
            let mut descriptor: PSECURITY_DESCRIPTOR = null_mut();
            // SAFETY：字串結尾有 0；成功時 `descriptor` 以 LocalAlloc 配置，由 Drop 釋放。
            check(unsafe {
                ConvertStringSecurityDescriptorToSecurityDescriptorW(
                    wide.as_ptr(),
                    SDDL_REVISION_1,
                    &mut descriptor,
                    null_mut(),
                )
            })?;
            Ok(Self(descriptor))
        }

        /// 建立 pipe 或 Job 時傳的（不讓子程序繼承代碼）；`self` 要活到那次呼叫結束。
        pub(in crate::system) fn attributes(&self) -> SECURITY_ATTRIBUTES {
            SECURITY_ATTRIBUTES {
                nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
                lpSecurityDescriptor: self.0,
                bInheritHandle: 0,
            }
        }
    }

    impl Drop for OnlyMine {
        fn drop(&mut self) {
            // SAFETY：ConvertStringSecurityDescriptorToSecurityDescriptorW 以 LocalAlloc 配置，只釋放一次。
            unsafe { LocalFree(self.0) };
        }
    }

    /// 測試用：這個核心物件（pipe、Job）的 DACL 是不是只有一條允許目前使用者的 ACE。
    #[cfg(test)]
    pub(in crate::system) fn kernel_object_only_mine(handle: HANDLE) -> io::Result<bool> {
        use windows_sys::Win32::Security::Authorization::{GetSecurityInfo, SE_KERNEL_OBJECT};
        let user = User::current()?;
        let mut dacl: *mut ACL = null_mut();
        let mut descriptor: PSECURITY_DESCRIPTOR = null_mut();
        // SAFETY：代碼有效；成功時 `descriptor` 由 `Described` 釋放，`dacl` 指在它裡面。
        let status = unsafe {
            GetSecurityInfo(
                handle,
                SE_KERNEL_OBJECT,
                DACL_SECURITY_INFORMATION,
                null_mut(),
                null_mut(),
                &mut dacl,
                null_mut(),
                &mut descriptor,
            )
        };
        if status != 0 {
            return Err(io::Error::from_raw_os_error(status as i32));
        }
        let descriptor = Described(descriptor);
        if dacl.is_null() {
            return Ok(false);
        }
        let mut control = 0u16;
        let mut revision = 0u32;
        // SAFETY：描述元是系統剛給的。
        check(unsafe { GetSecurityDescriptorControl(descriptor.0, &mut control, &mut revision) })?;
        // SAFETY：`dacl` 指在描述元裡。
        let count = unsafe { (*dacl).AceCount };
        let mut ace: *mut c_void = null_mut();
        // SAFETY：只在有一條 ACE 時讀第一條。
        if count != 1 || unsafe { GetAce(dacl, 0, &mut ace) } == 0 {
            return Ok(false);
        }
        // SAFETY：GetAce 給的是第一條 ACE；先看種類再照 ACCESS_ALLOWED_ACE 讀。
        let allowed = unsafe { &*ace.cast::<ACCESS_ALLOWED_ACE>() };
        let mine = allowed.Header.AceType == ACCESS_ALLOWED_ACE_TYPE
            && allowed.Mask != 0
            // SAFETY：ACE 的 SID 從 SidStart 開始。
            && unsafe { EqualSid((&allowed.SidStart as *const u32).cast_mut().cast(), user.sid()) }
                != 0;
        Ok(mine && control & SE_DACL_PROTECTED != 0)
    }

    /// 資料夾的 ACE 讓底下新建的檔案與資料夾繼承。
    fn inheritance(directory: bool) -> ACE_FLAGS {
        if directory {
            OBJECT_INHERIT_ACE | CONTAINER_INHERIT_ACE
        } else {
            0
        }
    }

    /// 只有一條「目前使用者完全控制」的 ACL（u64 對齊的緩衝區）。
    struct OnlyUser(Vec<u64>);

    impl OnlyUser {
        fn new(user: &User, directory: bool) -> io::Result<Self> {
            // SAFETY：SID 是 TOKEN_USER 裡的有效 SID。
            let sid_length = unsafe { GetLengthSid(user.sid()) } as usize;
            let size =
                size_of::<ACL>() + size_of::<ACCESS_ALLOWED_ACE>() - size_of::<u32>() + sid_length;
            let mut buffer = vec![0u64; size.div_ceil(8)];
            let acl = buffer.as_mut_ptr().cast::<ACL>();
            // SAFETY：緩衝區至少 `size` 個位元組，夠放一條 ACE。
            check(unsafe { InitializeAcl(acl, size as u32, ACL_REVISION) })?;
            // SAFETY：同上；ACE 複製一份 SID 進 ACL。
            check(unsafe {
                AddAccessAllowedAceEx(
                    acl,
                    ACL_REVISION,
                    inheritance(directory),
                    FILE_ALL_ACCESS,
                    user.sid(),
                )
            })?;
            Ok(Self(buffer))
        }

        fn acl(&self) -> *const ACL {
            self.0.as_ptr().cast()
        }
    }

    /// 系統配置的安全描述元（GetNamedSecurityInfoW 給的），用完以 LocalFree 釋放。
    struct Described(PSECURITY_DESCRIPTOR);

    impl Drop for Described {
        fn drop(&mut self) {
            // SAFETY：GetNamedSecurityInfoW 以 LocalAlloc 配置，只釋放一次。
            unsafe { LocalFree(self.0) };
        }
    }

    /// 這個檔案或資料夾的 ACL 是不是已經「只給目前使用者」：不繼承上層、只有一條允許目前使用者完全控制的
    /// ACE（資料夾的那一條讓底下繼承；繼承來的 ACE 也算，資料夾裡的新檔案就是這樣）。
    pub(super) fn only_user(path: &Path, user: &User) -> io::Result<bool> {
        let directory = std::fs::metadata(path)?.is_dir();
        let mut dacl: *mut ACL = null_mut();
        let mut descriptor: PSECURITY_DESCRIPTOR = null_mut();
        // SAFETY：路徑結尾有 0；成功時 `descriptor` 由 `Described` 釋放，`dacl` 指在它裡面。
        let status = unsafe {
            GetNamedSecurityInfoW(
                wide(path).as_ptr(),
                SE_FILE_OBJECT,
                DACL_SECURITY_INFORMATION,
                null_mut(),
                null_mut(),
                &mut dacl,
                null_mut(),
                &mut descriptor,
            )
        };
        if status != 0 {
            return Err(io::Error::from_raw_os_error(status as i32));
        }
        let descriptor = Described(descriptor);
        if dacl.is_null() {
            // 沒有 DACL：誰都能存取。
            return Ok(false);
        }
        let mut control = 0u16;
        let mut revision = 0u32;
        // SAFETY：描述元是系統剛給的。
        check(unsafe { GetSecurityDescriptorControl(descriptor.0, &mut control, &mut revision) })?;
        // SAFETY：`dacl` 指在描述元裡，描述元還沒釋放。
        let count = unsafe { (*dacl).AceCount };
        let mut ace: *mut c_void = null_mut();
        // SAFETY：只在有一條 ACE 時讀第一條。
        if count != 1 || unsafe { GetAce(dacl, 0, &mut ace) } == 0 {
            return Ok(false);
        }
        // SAFETY：GetAce 給的是 ACL 裡第一條 ACE；先看標頭的種類，是允許的 ACE 才照 ACCESS_ALLOWED_ACE 讀。
        let allowed = unsafe { &*ace.cast::<ACCESS_ALLOWED_ACE>() };
        let wanted = inheritance(directory);
        let mine = allowed.Header.AceType == ACCESS_ALLOWED_ACE_TYPE
            && allowed.Mask == FILE_ALL_ACCESS
            && u32::from(allowed.Header.AceFlags) & (OBJECT_INHERIT_ACE | CONTAINER_INHERIT_ACE)
                == wanted
            // SAFETY：ACE 的 SID 從 SidStart 開始；另一個是 TOKEN_USER 的 SID。
            && unsafe { EqualSid((&allowed.SidStart as *const u32).cast_mut().cast(), user.sid()) }
                != 0;
        // 自己的 ACL（不是繼承來的）要擋住上層的繼承；繼承來的那一條本來就照上層。
        let inherited = u32::from(allowed.Header.AceFlags) & INHERITED_ACE != 0;
        Ok(mine && (inherited || control & SE_DACL_PROTECTED != 0))
    }

    pub fn private_file(path: &Path) -> io::Result<File> {
        let user = User::current()?;
        let only = OnlyUser::new(&user, false)?;
        // SAFETY：SECURITY_DESCRIPTOR 是純資料的結構，全為 0 是合法的值，接著由 InitializeSecurityDescriptor 設好。
        let mut descriptor: SECURITY_DESCRIPTOR = unsafe { std::mem::zeroed() };
        let pointer: PSECURITY_DESCRIPTOR = (&mut descriptor as *mut SECURITY_DESCRIPTOR).cast();
        // SAFETY：`descriptor` 是夠大的絕對格式描述元；ACL 在 `only` 裡，到 CreateFileW 之後才釋放。
        check(unsafe { InitializeSecurityDescriptor(pointer, SECURITY_DESCRIPTOR_REVISION) })?;
        check(unsafe { SetSecurityDescriptorOwner(pointer, user.sid(), 0) })?;
        check(unsafe { SetSecurityDescriptorDacl(pointer, 1, only.acl(), 0) })?;
        check(unsafe {
            SetSecurityDescriptorControl(pointer, SE_DACL_PROTECTED, SE_DACL_PROTECTED)
        })?;
        let attributes = SECURITY_ATTRIBUTES {
            nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
            lpSecurityDescriptor: pointer,
            bInheritHandle: 0,
        };
        // 跟 std 的 `OpenOptions::new().write(true).create_new(true)` 一樣：只寫、共用讀寫刪、已有時失敗，
        // 只多帶建檔時的 ACL。
        // SAFETY：路徑結尾有 0；`attributes` 與它指的描述元、ACL 都活到這次呼叫結束。
        let handle = unsafe {
            CreateFileW(
                wide_long(path).as_ptr(),
                GENERIC_WRITE | WRITE_DAC,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                &attributes,
                CREATE_NEW,
                FILE_ATTRIBUTE_NORMAL,
                null_mut(),
            )
        };
        if handle == INVALID_HANDLE_VALUE {
            return Err(io::Error::last_os_error());
        }
        // SAFETY：CreateFileW 剛給的檔案代碼，交給 File 關。
        Ok(unsafe { File::from_raw_handle(handle) })
    }

    pub fn create_private_dir(path: &Path) -> io::Result<()> {
        let user = User::current()?;
        let only = OnlyUser::new(&user, true)?;
        let mut descriptor: SECURITY_DESCRIPTOR = unsafe { std::mem::zeroed() };
        let pointer: PSECURITY_DESCRIPTOR = (&mut descriptor as *mut SECURITY_DESCRIPTOR).cast();
        check(unsafe { InitializeSecurityDescriptor(pointer, SECURITY_DESCRIPTOR_REVISION) })?;
        check(unsafe { SetSecurityDescriptorOwner(pointer, user.sid(), 0) })?;
        check(unsafe { SetSecurityDescriptorDacl(pointer, 1, only.acl(), 0) })?;
        check(unsafe {
            SetSecurityDescriptorControl(pointer, SE_DACL_PROTECTED, SE_DACL_PROTECTED)
        })?;
        let attributes = SECURITY_ATTRIBUTES {
            nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
            lpSecurityDescriptor: pointer,
            bInheritHandle: 0,
        };
        check(unsafe { CreateDirectoryW(wide(path).as_ptr(), &attributes) })
    }

    fn handle_attribute_tag(handle: HANDLE) -> io::Result<FILE_ATTRIBUTE_TAG_INFO> {
        let mut info: FILE_ATTRIBUTE_TAG_INFO = unsafe { std::mem::zeroed() };
        check(unsafe {
            GetFileInformationByHandleEx(
                handle,
                FileAttributeTagInfo,
                (&mut info as *mut FILE_ATTRIBUTE_TAG_INFO).cast(),
                size_of::<FILE_ATTRIBUTE_TAG_INFO>() as u32,
            )
        })?;
        Ok(info)
    }

    fn handle_file_id(handle: HANDLE) -> io::Result<(u64, [u8; 16])> {
        let mut info: FILE_ID_INFO = unsafe { std::mem::zeroed() };
        check(unsafe {
            GetFileInformationByHandleEx(
                handle,
                FileIdInfo,
                (&mut info as *mut FILE_ID_INFO).cast(),
                size_of::<FILE_ID_INFO>() as u32,
            )
        })?;
        Ok((info.VolumeSerialNumber, info.FileId.Identifier))
    }

    fn is_local_ntfs_handle(handle: HANDLE) -> io::Result<bool> {
        let mut fs_name = [0u16; 64];
        check(unsafe {
            GetVolumeInformationByHandleW(
                handle,
                null_mut(),
                0,
                null_mut(),
                null_mut(),
                null_mut(),
                fs_name.as_mut_ptr(),
                fs_name.len() as u32,
            )
        })?;
        let fs_len = fs_name
            .iter()
            .position(|&c| c == 0)
            .unwrap_or(fs_name.len());
        let fs_str = String::from_utf16_lossy(&fs_name[..fs_len]);
        if !fs_str.eq_ignore_ascii_case("NTFS") {
            return Ok(false);
        }

        let mut buf = vec![0u16; 512];
        let flags = FILE_NAME_NORMALIZED | VOLUME_NAME_DOS;
        let len = loop {
            let needed = unsafe {
                GetFinalPathNameByHandleW(handle, buf.as_mut_ptr(), buf.len() as u32, flags)
            } as usize;
            if needed == 0 {
                return Err(io::Error::last_os_error());
            }
            if needed < buf.len() {
                break needed;
            }
            buf.resize(needed + 1, 0);
        };
        let final_path = String::from_utf16_lossy(&buf[..len]);
        let Some(rest) = final_path.strip_prefix(r"\\?\") else {
            return Ok(false);
        };
        let bytes = rest.as_bytes();
        if bytes.len() < 3
            || !bytes[0].is_ascii_alphabetic()
            || bytes[1] != b':'
            || bytes[2] != b'\\'
        {
            return Ok(false);
        }
        let root_wide: [u16; 4] = [bytes[0] as u16, b':' as u16, b'\\' as u16, 0];
        Ok(unsafe { GetDriveTypeW(root_wide.as_ptr()) } == DRIVE_FIXED)
    }

    fn dacl_only_user(
        descriptor: PSECURITY_DESCRIPTOR,
        dacl: *mut ACL,
        directory: bool,
        user: &User,
    ) -> io::Result<bool> {
        if dacl.is_null() {
            return Ok(false);
        }
        let mut control = 0u16;
        let mut revision = 0u32;
        check(unsafe { GetSecurityDescriptorControl(descriptor, &mut control, &mut revision) })?;
        let count = unsafe { (*dacl).AceCount };
        let mut ace: *mut c_void = null_mut();
        if count != 1 || unsafe { GetAce(dacl, 0, &mut ace) } == 0 {
            return Ok(false);
        }
        let allowed = unsafe { &*ace.cast::<ACCESS_ALLOWED_ACE>() };
        let wanted = inheritance(directory);
        let mine = allowed.Header.AceType == ACCESS_ALLOWED_ACE_TYPE
            && allowed.Mask == FILE_ALL_ACCESS
            && u32::from(allowed.Header.AceFlags) & (OBJECT_INHERIT_ACE | CONTAINER_INHERIT_ACE)
                == wanted
            && unsafe {
                EqualSid(
                    (&allowed.SidStart as *const u32).cast_mut().cast(),
                    user.sid(),
                )
            } != 0;
        let inherited = u32::from(allowed.Header.AceFlags) & INHERITED_ACE != 0;
        Ok(mine && (inherited || control & SE_DACL_PROTECTED != 0))
    }

    pub fn verify_private_path(path: &Path, expect_dir: bool) -> io::Result<bool> {
        let handle = unsafe {
            CreateFileW(
                wide(path).as_ptr(),
                READ_CONTROL | FILE_READ_ATTRIBUTES,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                std::ptr::null(),
                OPEN_EXISTING,
                FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
                null_mut(),
            )
        };
        if handle == INVALID_HANDLE_VALUE {
            return Err(io::Error::last_os_error());
        }
        let owned = unsafe { OwnedHandle::from_raw_handle(handle) };
        let tag = handle_attribute_tag(owned.as_raw_handle())?;
        if tag.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0 {
            return Ok(false);
        }
        if (tag.FileAttributes & FILE_ATTRIBUTE_DIRECTORY != 0) != expect_dir {
            return Ok(false);
        }
        if !is_local_ntfs_handle(owned.as_raw_handle())? {
            return Ok(false);
        }
        let user = User::current()?;
        let default_owner = TokenDefaultOwner::current()?;
        let mut owner: *mut c_void = null_mut();
        let mut dacl: *mut ACL = null_mut();
        let mut descriptor: PSECURITY_DESCRIPTOR = null_mut();
        let status = unsafe {
            GetSecurityInfo(
                owned.as_raw_handle(),
                SE_FILE_OBJECT,
                OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
                &mut owner,
                null_mut(),
                &mut dacl,
                null_mut(),
                &mut descriptor,
            )
        };
        if status != 0 {
            return Err(io::Error::from_raw_os_error(status as i32));
        }
        let descriptor = Described(descriptor);
        let owner_ok = !owner.is_null()
            && (unsafe { EqualSid(owner, user.sid()) != 0 }
                || unsafe { EqualSid(owner, default_owner.sid()) != 0 });
        if !owner_ok {
            return Ok(false);
        }
        dacl_only_user(descriptor.0, dacl, expect_dir, &user)
    }

    pub fn open_regular_no_follow(path: &Path) -> io::Result<File> {
        let handle = unsafe {
            CreateFileW(
                wide(path).as_ptr(),
                GENERIC_READ,
                FILE_SHARE_READ | FILE_SHARE_DELETE,
                std::ptr::null(),
                OPEN_EXISTING,
                FILE_FLAG_OPEN_REPARSE_POINT,
                null_mut(),
            )
        };
        if handle == INVALID_HANDLE_VALUE {
            return Err(io::Error::last_os_error());
        }
        let file = unsafe { File::from_raw_handle(handle) };
        let tag = handle_attribute_tag(file.as_raw_handle())?;
        if tag.FileAttributes & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DIRECTORY) != 0 {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "目标不是普通文件",
            ));
        }
        Ok(file)
    }

    pub fn move_no_replace(from: &Path, to: &Path) -> io::Result<()> {
        check(unsafe { MoveFileExW(wide_long(from).as_ptr(), wide_long(to).as_ptr(), 0) })
    }

    pub fn move_replace(from: &Path, to: &Path) -> io::Result<()> {
        check(unsafe {
            MoveFileExW(
                wide_long(from).as_ptr(),
                wide_long(to).as_ptr(),
                MOVEFILE_REPLACE_EXISTING,
            )
        })
    }

    fn utf16_cstr(slice: &[u16]) -> Result<String, String> {
        let len = slice.iter().position(|&c| c == 0).unwrap_or(slice.len());
        String::from_utf16(&slice[..len]).map_err(|_| "目录项名称不是有效的 UTF-16".to_string())
    }

    struct DirEntry {
        name: String,
        alt_name: Option<String>,
        attrs: u32,
    }

    fn list_dir_entries(dir: &Path) -> io::Result<Vec<DirEntry>> {
        let mut pattern = wide_long(dir);
        pattern.pop(); // remove NUL
        if pattern.last().copied() != Some(b'\\' as u16) {
            pattern.push(b'\\' as u16);
        }
        pattern.push(b'*' as u16);
        pattern.push(0);

        let mut data: WIN32_FIND_DATAW = unsafe { std::mem::zeroed() };
        let search = unsafe { FindFirstFileW(pattern.as_ptr(), &mut data) };
        if search == INVALID_HANDLE_VALUE {
            let err = io::Error::last_os_error();
            if err.raw_os_error() == Some(ERROR_NO_MORE_FILES as i32) {
                return Ok(Vec::new());
            }
            return Err(err);
        }
        struct FindGuard(HANDLE);
        impl Drop for FindGuard {
            fn drop(&mut self) {
                unsafe { FindClose(self.0) };
            }
        }
        let _guard = FindGuard(search);
        let mut entries = Vec::new();
        loop {
            let name = utf16_cstr(&data.cFileName)
                .map_err(|msg| io::Error::new(io::ErrorKind::InvalidData, msg))?;
            if name != "." && name != ".." {
                let alt_raw = utf16_cstr(&data.cAlternateFileName).unwrap_or_default();
                let alt_name = (!alt_raw.is_empty()).then_some(alt_raw);
                entries.push(DirEntry {
                    name,
                    alt_name,
                    attrs: data.dwFileAttributes,
                });
            }
            if unsafe { FindNextFileW(search, &mut data) } == 0 {
                let err = io::Error::last_os_error();
                if err.raw_os_error() == Some(ERROR_NO_MORE_FILES as i32) {
                    break;
                }
                return Err(err);
            }
        }
        Ok(entries)
    }

    pub fn remove_tree_no_follow(path: &Path) -> io::Result<()> {
        let handle = unsafe {
            CreateFileW(
                wide_long(path).as_ptr(),
                FILE_READ_ATTRIBUTES,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                std::ptr::null(),
                OPEN_EXISTING,
                FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
                null_mut(),
            )
        };
        if handle == INVALID_HANDLE_VALUE {
            let err = io::Error::last_os_error();
            return if err.kind() == io::ErrorKind::NotFound {
                Ok(())
            } else {
                Err(err)
            };
        }
        let owned = unsafe { OwnedHandle::from_raw_handle(handle) };
        let tag = handle_attribute_tag(owned.as_raw_handle())?;
        drop(owned);

        let is_dir = tag.FileAttributes & FILE_ATTRIBUTE_DIRECTORY != 0;
        let is_reparse = tag.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0;
        let wide_path = wide_long(path);
        if tag.FileAttributes & FILE_ATTRIBUTE_READONLY != 0 {
            let _ = unsafe {
                SetFileAttributesW(
                    wide_path.as_ptr(),
                    tag.FileAttributes & !FILE_ATTRIBUTE_READONLY,
                )
            };
        }
        if is_dir && !is_reparse {
            for entry in list_dir_entries(path)? {
                remove_tree_no_follow(&path.join(&entry.name))?;
            }
        }
        if is_dir {
            check(unsafe { RemoveDirectoryW(wide_path.as_ptr()) })
        } else {
            check(unsafe { DeleteFileW(wide_path.as_ptr()) })
        }
    }

    fn open_entry_id(path: &Path, expect_dir: bool) -> Result<(u64, [u8; 16]), String> {
        let handle = unsafe {
            CreateFileW(
                wide_long(path).as_ptr(),
                FILE_READ_ATTRIBUTES,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                std::ptr::null(),
                OPEN_EXISTING,
                FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
                null_mut(),
            )
        };
        if handle == INVALID_HANDLE_VALUE {
            return Err(format!(
                "无法核对检出的路径：{}",
                io::Error::last_os_error()
            ));
        }
        let owned = unsafe { OwnedHandle::from_raw_handle(handle) };
        let tag = handle_attribute_tag(owned.as_raw_handle())
            .map_err(|e| format!("无法读取路径属性：{e}"))?;
        if tag.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0 {
            return Err("检出结果包含不支持的重解析点".into());
        }
        if (tag.FileAttributes & FILE_ATTRIBUTE_DIRECTORY != 0) != expect_dir {
            return Err("检出结果的文件类型与树清单不符".into());
        }
        handle_file_id(owned.as_raw_handle()).map_err(|e| format!("无法读取文件标识：{e}"))
    }

    pub fn verify_windows_stage_entries(
        stage: &Path,
        expected_paths: &[String],
    ) -> Result<(), String> {
        let _ = open_entry_id(&stage.join(".git"), true)
            .map_err(|_| "副本缺少有效的 .git 目录".to_string())?;

        let mut expected_children: HashMap<String, HashSet<String>> = HashMap::new();
        for rel in expected_paths {
            let mut cur = String::new();
            let segments: Vec<&str> = rel.split('/').collect();
            for (idx, seg) in segments.iter().enumerate() {
                expected_children
                    .entry(cur.clone())
                    .or_default()
                    .insert((*seg).to_owned());
                if idx + 1 < segments.len() {
                    if !cur.is_empty() {
                        cur.push('/');
                    }
                    cur.push_str(seg);
                }
            }
        }

        let mut actual_files: HashMap<String, (u64, [u8; 16])> = HashMap::new();
        let mut stack: Vec<(PathBuf, String)> = vec![(stage.to_path_buf(), String::new())];
        while let Some((dir_path, rel_dir)) = stack.pop() {
            let entries =
                list_dir_entries(&dir_path).map_err(|e| format!("无法遍历检出目录：{e}"))?;
            let expected_here = expected_children.get(&rel_dir);
            let mut alt_to_real: HashMap<String, String> = HashMap::new();
            for entry in &entries {
                if rel_dir.is_empty() && entry.name.eq_ignore_ascii_case(".git") {
                    continue;
                }
                if let Some(alt) = &entry.alt_name {
                    alt_to_real.insert(alt.to_uppercase(), entry.name.clone());
                }
            }
            if let Some(expected_set) = expected_here {
                for wanted in expected_set {
                    if let Some(real) = alt_to_real.get(&wanted.to_uppercase()) {
                        if !real.eq_ignore_ascii_case(wanted) {
                            let full = if rel_dir.is_empty() {
                                wanted.clone()
                            } else {
                                format!("{rel_dir}/{wanted}")
                            };
                            return Err(format!("文件名与 8.3 短名称别名冲突：{full}"));
                        }
                    }
                }
            }
            for entry in entries {
                if rel_dir.is_empty() && entry.name.eq_ignore_ascii_case(".git") {
                    continue;
                }
                let child_rel = if rel_dir.is_empty() {
                    entry.name.clone()
                } else {
                    format!("{rel_dir}/{}", entry.name)
                };
                if entry.attrs & FILE_ATTRIBUTE_REPARSE_POINT != 0 {
                    return Err(format!("Windows 不支持符号链接或重解析点：{child_rel}"));
                }
                let child_path = dir_path.join(&entry.name);
                let is_dir = entry.attrs & FILE_ATTRIBUTE_DIRECTORY != 0;
                let id = open_entry_id(&child_path, is_dir)?;
                if is_dir {
                    stack.push((child_path, child_rel));
                } else {
                    actual_files.insert(child_rel, id);
                }
            }
        }

        let mut seen_ids: HashMap<(u64, [u8; 16]), String> = HashMap::new();
        for rel in expected_paths {
            let Some(id) = actual_files.get(rel) else {
                return Err(format!("检出结果缺少预期路径或发生短名称碰撞：{rel}"));
            };
            if let Some(prev) = seen_ids.insert(*id, rel.clone()) {
                return Err(format!("路径发生文件标识碰撞：{prev} 与 {rel}"));
            }
        }
        Ok(())
    }

    pub fn check_windows_short_name_collisions(
        root: &Path,
        incoming_paths: &[String],
    ) -> Result<(), String> {
        let mut dir_targets: HashMap<String, HashSet<String>> = HashMap::new();
        for rel in incoming_paths {
            let mut cur = String::new();
            let segments: Vec<&str> = rel.split('/').collect();
            for (idx, seg) in segments.iter().enumerate() {
                dir_targets
                    .entry(cur.clone())
                    .or_default()
                    .insert((*seg).to_owned());
                if idx + 1 < segments.len() {
                    if !cur.is_empty() {
                        cur.push('/');
                    }
                    cur.push_str(seg);
                }
            }
        }
        for (rel_dir, targets) in dir_targets {
            let dir_path = if rel_dir.is_empty() {
                root.to_path_buf()
            } else {
                let mut p = root.to_path_buf();
                for seg in rel_dir.split('/') {
                    p.push(seg);
                }
                p
            };
            let handle = unsafe {
                CreateFileW(
                    wide_long(&dir_path).as_ptr(),
                    FILE_READ_ATTRIBUTES,
                    FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                    std::ptr::null(),
                    OPEN_EXISTING,
                    FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
                    null_mut(),
                )
            };
            if handle == INVALID_HANDLE_VALUE {
                let err = io::Error::last_os_error();
                if err.kind() == io::ErrorKind::NotFound {
                    continue;
                }
                return Err(format!("无法核对本地副本目录：{err}"));
            }
            let owned = unsafe { OwnedHandle::from_raw_handle(handle) };
            let tag = handle_attribute_tag(owned.as_raw_handle())
                .map_err(|e| format!("无法读取本地副本属性：{e}"))?;
            drop(owned);
            if tag.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0 {
                return Err(format!("本地副本包含不支持的重解析点：{rel_dir}"));
            }
            if tag.FileAttributes & FILE_ATTRIBUTE_DIRECTORY == 0 {
                continue;
            }
            let entries =
                list_dir_entries(&dir_path).map_err(|e| format!("无法读取本地副本目录项：{e}"))?;
            for entry in entries {
                if let Some(alt) = &entry.alt_name {
                    for wanted in &targets {
                        if alt.eq_ignore_ascii_case(wanted)
                            && !entry.name.eq_ignore_ascii_case(wanted)
                        {
                            let full = if rel_dir.is_empty() {
                                wanted.clone()
                            } else {
                                format!("{rel_dir}/{wanted}")
                            };
                            return Err(format!("文件名与现有项目的 8.3 短名称别名冲突：{full}"));
                        }
                    }
                }
            }
        }
        Ok(())
    }

    pub fn private_dir() -> DirBuilder {
        DirBuilder::new()
    }

    pub fn set_mode(path: &Path, mode: u32) -> io::Result<()> {
        if mode & 0o077 != 0 {
            return Ok(());
        }
        let user = User::current()?;
        if only_user(path, &user)? {
            return Ok(());
        }
        let only = OnlyUser::new(&user, std::fs::metadata(path)?.is_dir())?;
        // SAFETY：路徑結尾有 0；ACL 活到這次呼叫結束。只改 DACL（擋住上層的繼承），不改擁有者。
        let status = unsafe {
            SetNamedSecurityInfoW(
                wide(path).as_ptr(),
                SE_FILE_OBJECT,
                DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
                null_mut(),
                null_mut(),
                only.acl(),
                null_mut(),
            )
        };
        if status != 0 {
            return Err(io::Error::from_raw_os_error(status as i32));
        }
        Ok(())
    }

    pub fn file_id(_meta: &Metadata) -> Option<u64> {
        None
    }

    pub fn file_handle_id(file: &File) -> Option<(u64, u128)> {
        handle_file_id(file.as_raw_handle())
            .ok()
            .map(|(vol, id)| (vol, u128::from_le_bytes(id)))
    }

    pub struct ExclusiveFileLock(File);

    impl Drop for ExclusiveFileLock {
        fn drop(&mut self) {
            // SAFETY：全零 OVERLAPPED 解鎖位移 0、長度 1 的排他區間；隨後關閉控制代碼。
            let mut overlapped: OVERLAPPED = unsafe { std::mem::zeroed() };
            let _ = unsafe { UnlockFileEx(self.0.as_raw_handle(), 0, 1, 0, &mut overlapped) };
        }
    }

    pub fn lock_exclusive(path: &Path) -> io::Result<ExclusiveFileLock> {
        let file = OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .open(path)?;
        // SAFETY：全零 OVERLAPPED 鎖定位移 0、長度 1 的排他區間（阻塞直到取得鎖）。
        let mut overlapped: OVERLAPPED = unsafe { std::mem::zeroed() };
        check(unsafe {
            LockFileEx(
                file.as_raw_handle(),
                LOCKFILE_EXCLUSIVE_LOCK,
                0,
                1,
                0,
                &mut overlapped,
            )
        })?;
        Ok(ExclusiveFileLock(file))
    }

    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    pub(crate) enum DirCheck {
        Ok((u64, u128)),
        ReparsePoint,
        NotADirectory,
    }

    pub(crate) fn verify_dir_no_follow(path: &Path) -> io::Result<DirCheck> {
        let handle = unsafe {
            CreateFileW(
                wide_long(path).as_ptr(),
                FILE_READ_ATTRIBUTES,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                null(),
                OPEN_EXISTING,
                FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
                null_mut(),
            )
        };
        if handle == INVALID_HANDLE_VALUE {
            return Err(io::Error::last_os_error());
        }
        let owned = unsafe { OwnedHandle::from_raw_handle(handle) };
        let tag = handle_attribute_tag(owned.as_raw_handle())?;
        if tag.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0 {
            return Ok(DirCheck::ReparsePoint);
        }
        if tag.FileAttributes & FILE_ATTRIBUTE_DIRECTORY == 0 {
            return Ok(DirCheck::NotADirectory);
        }
        let (vol, id) = handle_file_id(owned.as_raw_handle())?;
        Ok(DirCheck::Ok((vol, u128::from_le_bytes(id))))
    }

    /// 不跟隨重解析點查詢 `(is_dir, is_reparse, is_readonly)`；不存在時回傳 `Ok(None)`。
    pub(crate) fn inspect_path_no_follow(path: &Path) -> io::Result<Option<(bool, bool, bool)>> {
        let handle = unsafe {
            CreateFileW(
                wide_long(path).as_ptr(),
                FILE_READ_ATTRIBUTES,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                null(),
                OPEN_EXISTING,
                FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
                null_mut(),
            )
        };
        if handle == INVALID_HANDLE_VALUE {
            let err = io::Error::last_os_error();
            return if err.kind() == io::ErrorKind::NotFound {
                Ok(None)
            } else {
                Err(err)
            };
        }
        let owned = unsafe { OwnedHandle::from_raw_handle(handle) };
        let tag = handle_attribute_tag(owned.as_raw_handle())?;
        let is_dir = tag.FileAttributes & FILE_ATTRIBUTE_DIRECTORY != 0;
        let is_reparse = tag.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0;
        let is_readonly = tag.FileAttributes & FILE_ATTRIBUTE_READONLY != 0;
        Ok(Some((is_dir, is_reparse, is_readonly)))
    }

    pub(crate) fn clear_readonly_no_follow(path: &Path) -> io::Result<()> {
        if let Some((_, is_reparse, is_readonly)) = inspect_path_no_follow(path)? {
            if !is_reparse && is_readonly {
                let handle = unsafe {
                    CreateFileW(
                        wide_long(path).as_ptr(),
                        FILE_READ_ATTRIBUTES,
                        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                        null(),
                        OPEN_EXISTING,
                        FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
                        null_mut(),
                    )
                };
                if handle != INVALID_HANDLE_VALUE {
                    let owned = unsafe { OwnedHandle::from_raw_handle(handle) };
                    if let Ok(tag) = handle_attribute_tag(owned.as_raw_handle()) {
                        drop(owned);
                        let wide_path = wide_long(path);
                        let _ = unsafe {
                            SetFileAttributesW(
                                wide_path.as_ptr(),
                                tag.FileAttributes & !FILE_ATTRIBUTE_READONLY,
                            )
                        };
                    }
                }
            }
        }
        Ok(())
    }

    /// 以 `FILE_FLAG_OPEN_REPARSE_POINT` 核對路徑為單一連結、非重解析點、非唯讀的一般檔案，且內容與 `expected` 完全一致。
    pub(crate) fn is_single_link_regular_file_with_bytes(path: &Path, expected: &[u8]) -> bool {
        let handle = unsafe {
            CreateFileW(
                wide_long(path).as_ptr(),
                GENERIC_READ,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                null(),
                OPEN_EXISTING,
                FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
                null_mut(),
            )
        };
        if handle == INVALID_HANDLE_VALUE {
            return false;
        }
        let file = unsafe { File::from_raw_handle(handle) };
        if unsafe { GetFileType(file.as_raw_handle()) } != FILE_TYPE_DISK {
            return false;
        }
        let Ok(tag) = handle_attribute_tag(file.as_raw_handle()) else {
            return false;
        };
        let bad_attrs =
            FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_READONLY;
        if tag.FileAttributes & bad_attrs != 0 {
            return false;
        }
        let mut info: BY_HANDLE_FILE_INFORMATION = unsafe { std::mem::zeroed() };
        if unsafe { GetFileInformationByHandle(file.as_raw_handle(), &mut info) } == 0 {
            return false;
        }
        if info.dwFileAttributes & bad_attrs != 0 || info.nNumberOfLinks != 1 {
            return false;
        }
        let len = (u64::from(info.nFileSizeHigh) << 32) | u64::from(info.nFileSizeLow);
        if len != expected.len() as u64 {
            return false;
        }
        let mut buf = Vec::with_capacity(expected.len().saturating_add(1));
        file.take(expected.len() as u64 + 1)
            .read_to_end(&mut buf)
            .is_ok()
            && buf == expected
    }

    struct WellKnownSid(Vec<u64>);

    impl WellKnownSid {
        fn new(kind: WELL_KNOWN_SID_TYPE) -> io::Result<Self> {
            let mut size = SECURITY_MAX_SID_SIZE;
            let mut buf = vec![0u64; (size as usize).div_ceil(8)];
            check(unsafe {
                CreateWellKnownSid(kind, null_mut(), buf.as_mut_ptr().cast(), &mut size)
            })?;
            Ok(Self(buf))
        }

        fn sid(&self) -> *mut c_void {
            self.0.as_ptr().cast_mut().cast()
        }
    }

    fn dacl_others_readable(dacl: *const ACL) -> io::Result<bool> {
        if dacl.is_null() {
            return Ok(true);
        }
        let user = User::current()?;
        let owner = TokenDefaultOwner::current()?;
        let system = WellKnownSid::new(WinLocalSystemSid)?;
        let admins = WellKnownSid::new(WinBuiltinAdministratorsSid)?;
        let count = unsafe { (*dacl).AceCount };
        let read_mask = FILE_READ_DATA | GENERIC_READ | GENERIC_ALL;
        for idx in 0..count {
            let mut ace: *mut c_void = null_mut();
            if unsafe { GetAce(dacl, u32::from(idx), &mut ace) } == 0 || ace.is_null() {
                continue;
            }
            let header = unsafe { &*ace.cast::<ACE_HEADER>() };
            if header.AceType != ACCESS_ALLOWED_ACE_TYPE {
                continue;
            }
            if u32::from(header.AceFlags) & INHERIT_ONLY_ACE != 0 {
                continue;
            }
            let allowed = unsafe { &*ace.cast::<ACCESS_ALLOWED_ACE>() };
            if allowed.Mask & read_mask == 0 {
                continue;
            }
            let sid: *mut c_void = (&allowed.SidStart as *const u32).cast_mut().cast();
            let trusted = unsafe {
                EqualSid(sid, user.sid()) != 0
                    || EqualSid(sid, owner.sid()) != 0
                    || EqualSid(sid, system.sid()) != 0
                    || EqualSid(sid, admins.sid()) != 0
            };
            if !trusted {
                return Ok(true);
            }
        }
        Ok(false)
    }

    /// 從既有 `ACL` 複製指定條件的 ACE（並依 `filter_map_flags` 調整旗標），建立新的對齊 `ACL` 緩衝區。
    fn rebuild_acl(
        dacl: *const ACL,
        mut filter_map_flags: impl FnMut(&ACE_HEADER) -> Option<u8>,
    ) -> io::Result<Vec<u64>> {
        let revision = if dacl.is_null() {
            ACL_REVISION
        } else {
            u32::from(unsafe { (*dacl).AclRevision }).max(ACL_REVISION)
        };
        let mut raw_aces: Vec<Vec<u8>> = Vec::new();
        let mut total_bytes = size_of::<ACL>();
        if !dacl.is_null() {
            let count = unsafe { (*dacl).AceCount };
            for idx in 0..count {
                let mut ace: *mut c_void = null_mut();
                check(unsafe { GetAce(dacl, u32::from(idx), &mut ace) })?;
                let header = unsafe { &*ace.cast::<ACE_HEADER>() };
                let ace_len = usize::from(header.AceSize);
                if ace_len < size_of::<ACE_HEADER>() {
                    continue;
                }
                if let Some(new_flags) = filter_map_flags(header) {
                    let slice = unsafe { std::slice::from_raw_parts(ace.cast::<u8>(), ace_len) };
                    let mut copy = slice.to_vec();
                    copy[1] = new_flags;
                    total_bytes += copy.len();
                    raw_aces.push(copy);
                }
            }
        }
        let words = total_bytes.div_ceil(8).max(1);
        let mut buf = vec![0u64; words];
        let acl_ptr = buf.as_mut_ptr().cast::<ACL>();
        check(unsafe { InitializeAcl(acl_ptr, (words * 8) as u32, revision) })?;
        for ace in &raw_aces {
            check(unsafe {
                AddAce(
                    acl_ptr,
                    revision,
                    u32::MAX,
                    ace.as_ptr().cast(),
                    ace.len() as u32,
                )
            })?;
        }
        Ok(buf)
    }

    pub(crate) struct WindowsPreservedSecurity {
        all_aces_acl: Option<Vec<u64>>,
        explicit_aces_acl: Option<Vec<u64>>,
        was_protected: bool,
        hidden: bool,
    }

    pub(crate) struct WindowsOpenedRegularFile {
        pub file: File,
        pub len: u64,
        pub id: (u64, u128),
        pub others_readable: bool,
        pub security: WindowsPreservedSecurity,
    }

    pub(crate) enum WindowsOpenRegularError {
        Io,
        ReparsePoint,
        NotRegularFile,
        Hardlink,
        ReadOnly,
    }

    pub(crate) fn open_regular_for_secret_env(
        path: &Path,
        require_writable: bool,
    ) -> Result<Option<WindowsOpenedRegularFile>, WindowsOpenRegularError> {
        let handle = unsafe {
            CreateFileW(
                wide_long(path).as_ptr(),
                GENERIC_READ | READ_CONTROL,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                null(),
                OPEN_EXISTING,
                FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
                null_mut(),
            )
        };
        if handle == INVALID_HANDLE_VALUE {
            let err = io::Error::last_os_error();
            return if err.kind() == io::ErrorKind::NotFound {
                Ok(None)
            } else {
                Err(WindowsOpenRegularError::Io)
            };
        }
        let file = unsafe { File::from_raw_handle(handle) };
        let tag =
            handle_attribute_tag(file.as_raw_handle()).map_err(|_| WindowsOpenRegularError::Io)?;
        if tag.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0 {
            return Err(WindowsOpenRegularError::ReparsePoint);
        }
        if tag.FileAttributes & FILE_ATTRIBUTE_DIRECTORY != 0 {
            return Err(WindowsOpenRegularError::NotRegularFile);
        }
        if unsafe { GetFileType(file.as_raw_handle()) } != FILE_TYPE_DISK {
            return Err(WindowsOpenRegularError::NotRegularFile);
        }
        let mut info: BY_HANDLE_FILE_INFORMATION = unsafe { std::mem::zeroed() };
        if unsafe { GetFileInformationByHandle(file.as_raw_handle(), &mut info) } == 0 {
            return Err(WindowsOpenRegularError::Io);
        }
        if info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0 {
            return Err(WindowsOpenRegularError::ReparsePoint);
        }
        if info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY != 0 {
            return Err(WindowsOpenRegularError::NotRegularFile);
        }
        if info.nNumberOfLinks > 1 {
            return Err(WindowsOpenRegularError::Hardlink);
        }
        if info.nNumberOfLinks == 0 {
            return Err(WindowsOpenRegularError::Io);
        }
        if require_writable && (info.dwFileAttributes & FILE_ATTRIBUTE_READONLY != 0) {
            return Err(WindowsOpenRegularError::ReadOnly);
        }
        let len = (u64::from(info.nFileSizeHigh) << 32) | u64::from(info.nFileSizeLow);
        let (vol, raw_id) =
            handle_file_id(file.as_raw_handle()).map_err(|_| WindowsOpenRegularError::Io)?;
        let id = (vol, u128::from_le_bytes(raw_id));

        let mut dacl: *mut ACL = null_mut();
        let mut descriptor: PSECURITY_DESCRIPTOR = null_mut();
        let status = unsafe {
            GetSecurityInfo(
                file.as_raw_handle(),
                SE_FILE_OBJECT,
                DACL_SECURITY_INFORMATION,
                null_mut(),
                null_mut(),
                &mut dacl,
                null_mut(),
                &mut descriptor,
            )
        };
        if status != 0 {
            return Err(WindowsOpenRegularError::Io);
        }
        let descriptor = Described(descriptor);
        let mut control = 0u16;
        let mut revision = 0u32;
        check(unsafe { GetSecurityDescriptorControl(descriptor.0, &mut control, &mut revision) })
            .map_err(|_| WindowsOpenRegularError::Io)?;
        let was_protected = control & SE_DACL_PROTECTED != 0;
        let others_readable =
            dacl_others_readable(dacl).map_err(|_| WindowsOpenRegularError::Io)?;
        let all_aces_acl = if dacl.is_null() {
            None
        } else {
            Some(
                rebuild_acl(dacl, |hdr| Some(hdr.AceFlags & !(INHERITED_ACE as u8)))
                    .map_err(|_| WindowsOpenRegularError::Io)?,
            )
        };
        let explicit_aces_acl = if !dacl.is_null() && !was_protected {
            Some(
                rebuild_acl(dacl, |hdr| {
                    (u32::from(hdr.AceFlags) & INHERITED_ACE == 0).then_some(hdr.AceFlags)
                })
                .map_err(|_| WindowsOpenRegularError::Io)?,
            )
        } else {
            None
        };

        Ok(Some(WindowsOpenedRegularFile {
            file,
            len,
            id,
            others_readable,
            security: WindowsPreservedSecurity {
                all_aces_acl,
                explicit_aces_acl,
                was_protected,
                hidden: info.dwFileAttributes & FILE_ATTRIBUTE_HIDDEN != 0,
            },
        }))
    }

    pub(crate) fn path_others_readable(path: &Path) -> bool {
        let handle = unsafe {
            CreateFileW(
                wide_long(path).as_ptr(),
                READ_CONTROL | FILE_READ_ATTRIBUTES,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                null(),
                OPEN_EXISTING,
                FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
                null_mut(),
            )
        };
        if handle == INVALID_HANDLE_VALUE {
            return false;
        }
        let owned = unsafe { OwnedHandle::from_raw_handle(handle) };
        let Ok(tag) = handle_attribute_tag(owned.as_raw_handle()) else {
            return false;
        };
        if tag.FileAttributes & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DIRECTORY) != 0 {
            return false;
        }
        let mut dacl: *mut ACL = null_mut();
        let mut descriptor: PSECURITY_DESCRIPTOR = null_mut();
        let status = unsafe {
            GetSecurityInfo(
                owned.as_raw_handle(),
                SE_FILE_OBJECT,
                DACL_SECURITY_INFORMATION,
                null_mut(),
                null_mut(),
                &mut dacl,
                null_mut(),
                &mut descriptor,
            )
        };
        if status != 0 {
            return false;
        }
        let _descriptor = Described(descriptor);
        dacl_others_readable(dacl).unwrap_or(false)
    }

    pub(crate) fn apply_preserved_security_before_replace(
        tmp_file: &File,
        tmp_path: &Path,
        security: &WindowsPreservedSecurity,
    ) -> io::Result<()> {
        let pdacl: *const ACL = security
            .all_aces_acl
            .as_ref()
            .map_or(null(), |buf| buf.as_ptr().cast());
        let status = unsafe {
            SetSecurityInfo(
                tmp_file.as_raw_handle(),
                SE_FILE_OBJECT,
                DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
                null_mut(),
                null_mut(),
                pdacl,
                null(),
            )
        };
        if status != 0 {
            return Err(io::Error::from_raw_os_error(status as i32));
        }
        if security.hidden {
            check(unsafe {
                SetFileAttributesW(wide_long(tmp_path).as_ptr(), FILE_ATTRIBUTE_HIDDEN)
            })?;
        }
        Ok(())
    }

    /// Windows：替換經 128-bit file ID 驗證的一般檔案。若目標檔帶有 `FILE_ATTRIBUTE_HIDDEN` 且 `MoveFileExW`
    /// 因目標隱藏屬性回傳 `PermissionDenied`，先經不跟隨連結且核對同一 `expected_target_id` 的 handle 暫清目標隱藏位元，
    /// 再以已帶 `FILE_ATTRIBUTE_HIDDEN` 的來源檔原子替換（替換失敗時還原目標隱藏位元）。
    pub(crate) fn replace_verified_regular_file(
        from: &Path,
        to: &Path,
        expected_target_id: (u64, u128),
        security: &WindowsPreservedSecurity,
    ) -> io::Result<()> {
        match move_replace(from, to) {
            Ok(()) => Ok(()),
            Err(err) if security.hidden && err.kind() == io::ErrorKind::PermissionDenied => {
                let handle = unsafe {
                    CreateFileW(
                        wide_long(to).as_ptr(),
                        FILE_READ_ATTRIBUTES | FILE_WRITE_ATTRIBUTES,
                        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                        null(),
                        OPEN_EXISTING,
                        FILE_FLAG_OPEN_REPARSE_POINT,
                        null_mut(),
                    )
                };
                if handle == INVALID_HANDLE_VALUE {
                    return Err(err);
                }
                let owned = unsafe { OwnedHandle::from_raw_handle(handle) };
                let tag = handle_attribute_tag(owned.as_raw_handle())?;
                if tag.FileAttributes & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DIRECTORY)
                    != 0
                {
                    return Err(err);
                }
                let (vol, raw_id) = handle_file_id(owned.as_raw_handle())?;
                if (vol, u128::from_le_bytes(raw_id)) != expected_target_id {
                    return Err(io::Error::new(
                        io::ErrorKind::AlreadyExists,
                        "target file changed during replace",
                    ));
                }
                let cleared =
                    (tag.FileAttributes & !FILE_ATTRIBUTE_HIDDEN).max(FILE_ATTRIBUTE_NORMAL);
                let basic = FILE_BASIC_INFO {
                    CreationTime: 0,
                    LastAccessTime: 0,
                    LastWriteTime: 0,
                    ChangeTime: 0,
                    FileAttributes: cleared,
                };
                check(unsafe {
                    SetFileInformationByHandle(
                        owned.as_raw_handle(),
                        FileBasicInfo,
                        (&basic as *const FILE_BASIC_INFO).cast(),
                        size_of::<FILE_BASIC_INFO>() as u32,
                    )
                })?;
                drop(owned);
                match move_replace(from, to) {
                    Ok(()) => Ok(()),
                    Err(retry_err) => {
                        let _ = unsafe {
                            SetFileAttributesW(wide_long(to).as_ptr(), tag.FileAttributes)
                        };
                        Err(retry_err)
                    }
                }
            }
            Err(err) => Err(err),
        }
    }

    /// 讀取父目錄中可被子檔案繼承（`OBJECT_INHERIT_ACE`）的允許 ACE，轉為檔案直接可用的 `ACL`。
    fn parent_inheritable_file_acl(parent_dir: &Path) -> io::Result<Option<Vec<u64>>> {
        let handle = unsafe {
            CreateFileW(
                wide_long(parent_dir).as_ptr(),
                READ_CONTROL | FILE_READ_ATTRIBUTES,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                null(),
                OPEN_EXISTING,
                FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
                null_mut(),
            )
        };
        if handle == INVALID_HANDLE_VALUE {
            return Err(io::Error::last_os_error());
        }
        let owned = unsafe { OwnedHandle::from_raw_handle(handle) };
        let mut dacl: *mut ACL = null_mut();
        let mut descriptor: PSECURITY_DESCRIPTOR = null_mut();
        let status = unsafe {
            GetSecurityInfo(
                owned.as_raw_handle(),
                SE_FILE_OBJECT,
                DACL_SECURITY_INFORMATION,
                null_mut(),
                null_mut(),
                &mut dacl,
                null_mut(),
                &mut descriptor,
            )
        };
        if status != 0 {
            return Err(io::Error::from_raw_os_error(status as i32));
        }
        let _descriptor = Described(descriptor);
        if dacl.is_null() {
            return Ok(None);
        }
        let mut has_allow = false;
        let strip_mask =
            (OBJECT_INHERIT_ACE | CONTAINER_INHERIT_ACE | INHERIT_ONLY_ACE | INHERITED_ACE) as u8;
        let acl = rebuild_acl(dacl, |hdr| {
            if u32::from(hdr.AceFlags) & OBJECT_INHERIT_ACE == 0 {
                return None;
            }
            if hdr.AceType == ACCESS_ALLOWED_ACE_TYPE {
                has_allow = true;
            }
            Some(hdr.AceFlags & !strip_mask)
        })?;
        Ok(has_allow.then_some(acl))
    }

    fn apply_unprotected_dacl_to_verified_target(
        target_path: &Path,
        expected_id: (u64, u128),
        explicit_acl: *const ACL,
    ) -> io::Result<()> {
        let handle = unsafe {
            CreateFileW(
                wide_long(target_path).as_ptr(),
                WRITE_DAC | FILE_READ_ATTRIBUTES,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                null(),
                OPEN_EXISTING,
                FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
                null_mut(),
            )
        };
        if handle == INVALID_HANDLE_VALUE {
            return Err(io::Error::last_os_error());
        }
        let owned = unsafe { OwnedHandle::from_raw_handle(handle) };
        let tag = handle_attribute_tag(owned.as_raw_handle())?;
        if tag.FileAttributes & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DIRECTORY) != 0 {
            return Ok(());
        }
        let (vol, raw_id) = handle_file_id(owned.as_raw_handle())?;
        if (vol, u128::from_le_bytes(raw_id)) != expected_id {
            return Ok(());
        }
        let status = unsafe {
            SetSecurityInfo(
                owned.as_raw_handle(),
                SE_FILE_OBJECT,
                DACL_SECURITY_INFORMATION | UNPROTECTED_DACL_SECURITY_INFORMATION,
                null_mut(),
                null_mut(),
                explicit_acl,
                null(),
            )
        };
        if status != 0 {
            return Err(io::Error::from_raw_os_error(status as i32));
        }
        Ok(())
    }

    pub(crate) fn restore_preserved_security_after_replace(
        target_path: &Path,
        expected_id: (u64, u128),
        parent_dir: &Path,
        security: &WindowsPreservedSecurity,
    ) -> io::Result<()> {
        if security.was_protected {
            return Ok(());
        }
        let Some(explicit) = &security.explicit_aces_acl else {
            return Ok(());
        };
        if parent_inheritable_file_acl(parent_dir)?.is_none() {
            return Ok(());
        }
        apply_unprotected_dacl_to_verified_target(
            target_path,
            expected_id,
            explicit.as_ptr().cast(),
        )
    }

    pub(crate) fn apply_project_inherited_dacl_before_create(
        tmp_file: &File,
        parent_dir: &Path,
    ) -> io::Result<()> {
        let Some(inherited) = parent_inheritable_file_acl(parent_dir)? else {
            return Ok(());
        };
        let status = unsafe {
            SetSecurityInfo(
                tmp_file.as_raw_handle(),
                SE_FILE_OBJECT,
                DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
                null_mut(),
                null_mut(),
                inherited.as_ptr().cast(),
                null(),
            )
        };
        if status != 0 {
            return Err(io::Error::from_raw_os_error(status as i32));
        }
        Ok(())
    }

    pub(crate) fn restore_project_inherited_dacl_after_create(
        target_path: &Path,
        expected_id: (u64, u128),
        parent_dir: &Path,
    ) -> io::Result<()> {
        if parent_inheritable_file_acl(parent_dir)?.is_none() {
            return Ok(());
        }
        let empty = rebuild_acl(null(), |_| None)?;
        apply_unprotected_dacl_to_verified_target(target_path, expected_id, empty.as_ptr().cast())
    }

    fn normalize_local_junction_target(target: &Path) -> io::Result<PathBuf> {
        let canonical = target
            .canonicalize()
            .unwrap_or_else(|_| target.to_path_buf());
        let wide: Vec<u16> = canonical.as_os_str().encode_wide().collect();
        let stripped = if wide.starts_with(&[b'\\' as u16, b'\\' as u16, b'?' as u16, b'\\' as u16])
            || wide.starts_with(&[b'\\' as u16, b'?' as u16, b'?' as u16, b'\\' as u16])
        {
            PathBuf::from(OsString::from_wide(&wide[4..]))
        } else {
            canonical
        };
        let raw: Vec<u16> = stripped.as_os_str().encode_wide().collect();
        if raw.len() < 3
            || !u8::try_from(raw[0]).is_ok_and(|b| b.is_ascii_alphabetic())
            || raw[1] != b':' as u16
            || (raw[2] != b'\\' as u16 && raw[2] != b'/' as u16)
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "目录联结目标必须为本机磁盘绝对路径",
            ));
        }
        Ok(stripped)
    }

    /// 建立不需管理員權限或開發者模式的 NTFS 目錄聯結（`IO_REPARSE_TAG_MOUNT_POINT`）。
    pub(crate) fn create_directory_junction(junction: &Path, target: &Path) -> io::Result<()> {
        let clean_target = normalize_local_junction_target(target)?;
        let print_u16: Vec<u16> = clean_target.as_os_str().encode_wide().collect();
        let mut sub_u16: Vec<u16> = vec![b'\\' as u16, b'?' as u16, b'?' as u16, b'\\' as u16];
        sub_u16.extend_from_slice(&print_u16);

        let sub_bytes = u16::try_from(sub_u16.len() * 2)
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "目录联结路径过长"))?;
        let print_bytes = u16::try_from(print_u16.len() * 2)
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "目录联结路径过长"))?;
        let print_offset = sub_bytes
            .checked_add(2)
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "目录联结路径过长"))?;
        let path_buf_bytes = print_offset
            .checked_add(print_bytes)
            .and_then(|v| v.checked_add(2))
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "目录联结路径过长"))?;
        let reparse_data_len = path_buf_bytes
            .checked_add(8)
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "目录联结路径过长"))?;
        let total_len = 8 + usize::from(reparse_data_len);

        let mut buf = vec![0u8; total_len];
        buf[0..4].copy_from_slice(&IO_REPARSE_TAG_MOUNT_POINT.to_le_bytes());
        buf[4..6].copy_from_slice(&reparse_data_len.to_le_bytes());
        buf[6..8].copy_from_slice(&0u16.to_le_bytes());
        buf[8..10].copy_from_slice(&0u16.to_le_bytes());
        buf[10..12].copy_from_slice(&sub_bytes.to_le_bytes());
        buf[12..14].copy_from_slice(&print_offset.to_le_bytes());
        buf[14..16].copy_from_slice(&print_bytes.to_le_bytes());

        let mut cursor = 16usize;
        for &ch in &sub_u16 {
            buf[cursor..cursor + 2].copy_from_slice(&ch.to_le_bytes());
            cursor += 2;
        }
        cursor += 2;
        for &ch in &print_u16 {
            buf[cursor..cursor + 2].copy_from_slice(&ch.to_le_bytes());
            cursor += 2;
        }

        let wide_junc = wide_long(junction);
        check(unsafe { CreateDirectoryW(wide_junc.as_ptr(), null()) })?;
        let set_res = (|| -> io::Result<()> {
            let handle = unsafe {
                CreateFileW(
                    wide_junc.as_ptr(),
                    GENERIC_WRITE,
                    FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                    null(),
                    OPEN_EXISTING,
                    FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
                    null_mut(),
                )
            };
            if handle == INVALID_HANDLE_VALUE {
                return Err(io::Error::last_os_error());
            }
            let owned = unsafe { OwnedHandle::from_raw_handle(handle) };
            let mut returned = 0u32;
            check(unsafe {
                DeviceIoControl(
                    owned.as_raw_handle(),
                    FSCTL_SET_REPARSE_POINT,
                    buf.as_ptr().cast(),
                    total_len as u32,
                    null_mut(),
                    0,
                    &mut returned,
                    null_mut(),
                )
            })
        })();
        if let Err(err) = set_res {
            let _ = unsafe { RemoveDirectoryW(wide_junc.as_ptr()) };
            return Err(err);
        }
        Ok(())
    }

    /// 嘗試以非特權旗標建立單檔符號連結（開發者模式未開啟時可能失敗，由呼叫端回落至硬連結或複製）。
    pub(crate) fn create_unprivileged_file_symlink(link: &Path, target: &Path) -> io::Result<()> {
        let ok = unsafe {
            CreateSymbolicLinkW(
                wide_long(link).as_ptr(),
                wide_long(target).as_ptr(),
                SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE,
            )
        };
        if !ok {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    /// 檔案索引（GetFileInformationByHandle）：只要讀屬性的權限、跟別人共用讀寫刪（後端同時在刪、換這個檔也
    /// 不擋），不跟著連結（FILE_FLAG_OPEN_REPARSE_POINT），資料夾也打得開（FILE_FLAG_BACKUP_SEMANTICS）。
    pub fn path_id(path: &Path) -> Option<u64> {
        // SAFETY：路徑結尾有 0；成功時的代碼交給 OwnedHandle 關。
        let handle = unsafe {
            CreateFileW(
                wide(path).as_ptr(),
                FILE_READ_ATTRIBUTES,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                std::ptr::null(),
                OPEN_EXISTING,
                FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
                null_mut(),
            )
        };
        if handle == INVALID_HANDLE_VALUE {
            return None;
        }
        // SAFETY：CreateFileW 剛給的代碼。
        let owned = unsafe { OwnedHandle::from_raw_handle(handle) };
        // SAFETY：純資料的結構，全為 0 是合法的值。
        let mut information: BY_HANDLE_FILE_INFORMATION = unsafe { std::mem::zeroed() };
        // SAFETY：代碼有效，結果只寫進 `information`。
        if unsafe { GetFileInformationByHandle(owned.as_raw_handle(), &mut information) } == 0 {
            return None;
        }
        Some(u64::from(information.nFileIndexHigh) << 32 | u64::from(information.nFileIndexLow))
    }

    pub fn executable(meta: &Metadata) -> bool {
        meta.is_file()
    }

    pub fn user_id() -> Option<u32> {
        None
    }

    pub fn effective_user_id() -> Option<u32> {
        None
    }
}

#[cfg(not(any(unix, windows)))]
mod imp {
    use std::{
        fs::{DirBuilder, File, Metadata, OpenOptions},
        io,
        path::Path,
    };

    pub fn private_file(path: &Path) -> io::Result<File> {
        OpenOptions::new().write(true).create_new(true).open(path)
    }

    pub fn private_dir() -> DirBuilder {
        DirBuilder::new()
    }

    pub fn set_mode(_path: &Path, _mode: u32) -> io::Result<()> {
        Ok(())
    }

    pub fn file_id(_meta: &Metadata) -> Option<u64> {
        None
    }

    pub fn file_handle_id(_file: &File) -> Option<(u64, u128)> {
        None
    }

    pub struct ExclusiveFileLock(File);

    pub fn lock_exclusive(path: &Path) -> io::Result<ExclusiveFileLock> {
        OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .open(path)
            .map(ExclusiveFileLock)
    }

    pub fn path_id(_path: &Path) -> Option<u64> {
        None
    }

    pub fn executable(meta: &Metadata) -> bool {
        meta.is_file()
    }

    pub fn user_id() -> Option<u32> {
        None
    }

    pub fn effective_user_id() -> Option<u32> {
        None
    }

    pub fn move_no_replace(from: &Path, to: &Path) -> io::Result<()> {
        if std::fs::symlink_metadata(to).is_ok() {
            return Err(io::Error::new(
                io::ErrorKind::AlreadyExists,
                "target already exists",
            ));
        }
        std::fs::rename(from, to)
    }
}

#[cfg(test)]
#[cfg(unix)]
mod tests {
    use super::*;
    use std::os::unix::fs::{MetadataExt, PermissionsExt};

    #[test]
    fn private_files_and_folders_are_ours_alone() {
        let root = tempfile::tempdir().unwrap();
        let folder = root.path().join("private");
        private_dir().create(&folder).unwrap();
        let meta = std::fs::metadata(&folder).unwrap();
        assert_eq!(meta.permissions().mode() & 0o777, 0o700);
        assert!(only_mine(&meta));
        let file = folder.join("key");
        private_file(&file).unwrap();
        assert_eq!(
            private_file(&file).unwrap_err().kind(),
            io::ErrorKind::AlreadyExists
        );
        assert_eq!(
            std::fs::metadata(&file).unwrap().permissions().mode() & 0o777,
            0o600
        );
        set_mode(&folder, 0o755).unwrap();
        assert!(!only_mine(&std::fs::metadata(&folder).unwrap()));
        // 換成另一個檔案時識別會變（舊的改名留著，新的檔案不會拿到同一個 inode）。
        let first = file_id(&std::fs::metadata(&file).unwrap()).unwrap();
        assert_eq!(first, std::fs::metadata(&file).unwrap().ino());
        std::fs::rename(&file, folder.join("old")).unwrap();
        std::fs::write(&file, b"y").unwrap();
        assert_ne!(file_id(&std::fs::metadata(&file).unwrap()), Some(first));
        assert!(!executable(&std::fs::metadata(&file).unwrap()));
        set_mode(&file, 0o700).unwrap();
        assert!(executable(&std::fs::metadata(&file).unwrap()));
        assert_eq!(user_id(), Some(meta.uid()));
    }

    #[test]
    fn unix_move_no_replace_renames_single_link_and_rejects_existing_target() {
        use std::io::Write;

        let dir = tempfile::tempdir().unwrap();
        let src = dir.path().join("staged.tmp");
        let dst = dir.path().join("target.env");
        {
            let mut f = private_file(&src).unwrap();
            f.write_all(b"FIRST=1\n").unwrap();
        }
        move_no_replace(&src, &dst).unwrap();
        assert!(!src.exists());
        assert_eq!(std::fs::read(&dst).unwrap(), b"FIRST=1\n");
        assert_eq!(std::fs::symlink_metadata(&dst).unwrap().nlink(), 1);

        // 目標已存在時必須以 AlreadyExists 失敗，不得覆蓋既有目標，且來源檔仍留在原處由呼叫端清理。
        let src2 = dir.path().join("staged2.tmp");
        {
            let mut f = private_file(&src2).unwrap();
            f.write_all(b"SECOND=2\n").unwrap();
        }
        let err = move_no_replace(&src2, &dst).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::AlreadyExists);
        assert_eq!(std::fs::read(&dst).unwrap(), b"FIRST=1\n");
        assert!(src2.exists());

        let opened_dst = File::open(&dst).unwrap();
        let opened_src2 = File::open(&src2).unwrap();
        assert!(file_handle_id(&opened_dst).is_some());
        assert_ne!(file_handle_id(&opened_dst), file_handle_id(&opened_src2));

        let lock_file = dir.path().join("test.lock");
        let guard = lock_exclusive(&lock_file).unwrap();
        drop(guard);
        let _guard2 = lock_exclusive(&lock_file).unwrap();
    }
}

/// Windows 冒煙測試（windows-check.yml 照名稱裡的 `windows_smoke` 只跑這幾項）。
#[cfg(test)]
#[cfg(windows)]
mod windows_smoke {
    use super::*;

    /// icacls 列出的 ACE（「名稱:(權限)」那幾行，不看語言會變的結尾說明）。
    fn icacls(path: &Path) -> Vec<String> {
        let output = std::process::Command::new("icacls")
            .arg(path)
            .output()
            .unwrap();
        assert!(output.status.success(), "icacls 失败：{output:?}");
        String::from_utf8_lossy(&output.stdout)
            .lines()
            .filter(|line| line.contains(":("))
            .map(|line| line.trim().to_string())
            .collect()
    }

    #[test]
    fn windows_smoke_private_files_and_folders_are_only_for_the_current_user() {
        let root = tempfile::tempdir().unwrap();
        // 暫存資料夾照上層繼承（SYSTEM、Administrators、自己）：不是只給自己。
        assert!(!only_current_user(root.path()).unwrap());
        let file = root.path().join("key");
        private_file(&file).unwrap();
        assert!(only_current_user(&file).unwrap());
        assert_eq!(
            private_file(&file).unwrap_err().kind(),
            io::ErrorKind::AlreadyExists
        );
        // 另外用 icacls 看：只有一條，是目前的使用者、完全控制、不是繼承來的。
        let user = std::env::var("USERNAME").unwrap();
        let entries = icacls(&file);
        assert_eq!(entries.len(), 1, "{entries:?}");
        assert!(
            entries[0]
                .to_lowercase()
                .contains(&format!("\\{}:(f)", user.to_lowercase())),
            "{entries:?}"
        );

        // 資料夾：之前就在的、之後才建的檔案都照它繼承只給自己的那一條。
        let folder = root.path().join("data");
        std::fs::create_dir(&folder).unwrap();
        std::fs::write(folder.join("old"), b"x").unwrap();
        set_mode(&folder, 0o700).unwrap();
        assert!(only_current_user(&folder).unwrap());
        std::fs::write(folder.join("new"), b"y").unwrap();
        std::fs::create_dir(folder.join("inner")).unwrap();
        for path in [folder.join("old"), folder.join("new"), folder.join("inner")] {
            assert!(only_current_user(&path).unwrap(), "{}", path.display());
        }
        let entries = icacls(&folder);
        assert_eq!(entries.len(), 1, "{entries:?}");
        assert!(entries[0].contains("(OI)(CI)(F)"), "{entries:?}");

        // 別人有權限位元的不做事；只給自己的照設，再設一次也不出錯。
        let open = root.path().join("open");
        std::fs::write(&open, b"z").unwrap();
        set_mode(&open, 0o644).unwrap();
        assert!(!only_current_user(&open).unwrap());
        set_mode(&open, 0o600).unwrap();
        assert!(only_current_user(&open).unwrap());
        set_mode(&open, 0o600).unwrap();
        // 自己照樣讀寫得到。
        std::fs::write(&open, b"again").unwrap();
        assert_eq!(std::fs::read(&open).unwrap(), b"again");
    }

    #[test]
    fn windows_pool_private_dir_and_helpers_reject_reparse_wide_acl_and_handle_long_paths() {
        let root = tempfile::tempdir().unwrap();
        // 一般暫存目錄是寬 ACL，verify_private_path 必須回 false。
        assert!(!verify_private_path(root.path(), true).unwrap());

        // create_private_dir 建好的那一刻起即為私有目錄。
        let priv_dir = root.path().join("priv");
        create_private_dir(&priv_dir).unwrap();
        assert!(verify_private_path(&priv_dir, true).unwrap());
        assert!(!verify_private_path(&priv_dir, false).unwrap());

        // junction（重解析點）指向私有目錄時，仍必須拒絕。
        let junction = root.path().join("link-priv");
        let status = std::process::Command::new("cmd")
            .args(["/C", "mklink", "/J"])
            .arg(&junction)
            .arg(&priv_dir)
            .status()
            .unwrap();
        assert!(status.success());
        assert!(!verify_private_path(&junction, true).unwrap());

        // move_no_replace 不覆蓋既有目標。
        let src = priv_dir.join("src");
        let dst = priv_dir.join("dst");
        create_private_dir(&src).unwrap();
        create_private_dir(&dst).unwrap();
        assert_eq!(
            move_no_replace(&src, &dst).unwrap_err().kind(),
            io::ErrorKind::AlreadyExists
        );
        let dst2 = priv_dir.join("dst2");
        move_no_replace(&src, &dst2).unwrap();
        assert!(!src.exists() && dst2.is_dir());

        // remove_tree_no_follow 不跟隨 junction，且可清掉唯讀檔與 >260 字元的深層路徑。
        let outside = root.path().join("outside");
        std::fs::create_dir(&outside).unwrap();
        std::fs::write(outside.join("keep.txt"), b"stay").unwrap();

        let stage = priv_dir.join("stage");
        create_private_dir(&stage).unwrap();
        let stage_link = stage.join("escape");
        let st2 = std::process::Command::new("cmd")
            .args(["/C", "mklink", "/J"])
            .arg(&stage_link)
            .arg(&outside)
            .status()
            .unwrap();
        assert!(st2.success());
        let ro = stage.join("pack.idx");
        std::fs::write(&ro, b"readonly").unwrap();
        let mut perms = std::fs::metadata(&ro).unwrap().permissions();
        perms.set_readonly(true);
        std::fs::set_permissions(&ro, perms).unwrap();

        let mut deep = stage.clone();
        for i in 0..8 {
            deep = deep.join(format!("segment_{i:02}_xxxxxxxxxxxxxxxxxxxx"));
            create_private_dir(&deep).unwrap();
        }
        assert!(deep.to_string_lossy().len() > 260);
        let deep_file = deep.join("deep.txt");
        let mut f = private_file(&deep_file).unwrap();
        use std::io::Write;
        f.write_all(b"deep").unwrap();
        drop(f);

        // verify_windows_stage_entries 在含 junction 的 stage 裡必須拒絕；拿掉 junction 後通過。
        let git_dir = stage.join(".git");
        create_private_dir(&git_dir).unwrap();
        let expected_deep = format!(
            "{}/deep.txt",
            (0..8)
                .map(|i| format!("segment_{i:02}_xxxxxxxxxxxxxxxxxxxx"))
                .collect::<Vec<_>>()
                .join("/")
        );
        assert!(verify_windows_stage_entries(
            &stage,
            &["pack.idx".to_string(), expected_deep.clone()]
        )
        .is_err());

        remove_tree_no_follow(&stage_link).unwrap();
        assert!(outside.join("keep.txt").is_file());
        verify_windows_stage_entries(&stage, &["pack.idx".to_string(), expected_deep]).unwrap();

        remove_tree_no_follow(&stage).unwrap();
        assert!(!stage.exists());
        assert_eq!(std::fs::read(outside.join("keep.txt")).unwrap(), b"stay");

        let _ = remove_tree_no_follow(&junction);
    }

    #[test]
    fn windows_smoke_file_handle_id_junction_and_lock_exclusive_work() {
        let root = tempfile::tempdir().unwrap();
        let f1_path = root.path().join("a.txt");
        let f2_path = root.path().join("b.txt");
        std::fs::write(&f1_path, b"one").unwrap();
        std::fs::write(&f2_path, b"two").unwrap();
        let f1 = File::open(&f1_path).unwrap();
        let f1_dup = File::open(&f1_path).unwrap();
        let f2 = File::open(&f2_path).unwrap();
        let id1 = file_handle_id(&f1).expect("NTFS 應可讀取 128-bit file_handle_id");
        assert_eq!(Some(id1), file_handle_id(&f1_dup));
        assert_ne!(Some(id1), file_handle_id(&f2));

        let target_dir = root.path().join("shared-target");
        std::fs::create_dir(&target_dir).unwrap();
        std::fs::write(target_dir.join("hello.txt"), b"world").unwrap();
        let junc = root.path().join("junc");
        create_directory_junction(&junc, &target_dir).unwrap();
        assert_eq!(std::fs::read(junc.join("hello.txt")).unwrap(), b"world");
        assert_eq!(
            inspect_path_no_follow(&junc).unwrap(),
            Some((true, true, false))
        );
        remove_tree_no_follow(&junc).unwrap();
        assert!(!junc.exists());
        assert_eq!(
            std::fs::read(target_dir.join("hello.txt")).unwrap(),
            b"world"
        );

        let lock_path = root.path().join("state.lock");
        let guard = lock_exclusive(&lock_path).unwrap();
        let (tx, rx) = std::sync::mpsc::channel();
        let lock_path2 = lock_path.clone();
        let handle = std::thread::spawn(move || {
            tx.send("waiting").unwrap();
            let _g2 = lock_exclusive(&lock_path2).unwrap();
            tx.send("acquired").unwrap();
        });
        assert_eq!(rx.recv().unwrap(), "waiting");
        std::thread::sleep(std::time::Duration::from_millis(40));
        assert!(rx.try_recv().is_err());
        drop(guard);
        assert_eq!(
            rx.recv_timeout(std::time::Duration::from_secs(5)).unwrap(),
            "acquired"
        );
        handle.join().unwrap();
    }
}
