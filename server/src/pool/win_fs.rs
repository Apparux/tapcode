//! Windows 共享資料夾的底層安全檔案操作。
//!
//! 全部從已核對的本機 NTFS 卷根逐段以 `NtCreateFile(RootDirectory, FILE_OPEN_REPARSE_POINT)`
//! 相對開啟，每段在 handle 上核對 `FileAttributeTagInfo`（拒絕任何重解析點：符號連結、junction、
//! 掛載點、雲端佔位與未知 tag）及 128 位元 `FileIdInfo`，絕不跟隨已被置換的路徑。

#![cfg(windows)]

use super::snapshot::RootIdentity;
use super::PoolError;
use std::ffi::OsStr;
use std::fs::{self, File};
use std::io;
use std::mem::{offset_of, size_of, zeroed};
use std::os::windows::ffi::OsStrExt;
use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
use std::path::{Component, Path, Prefix};
use std::ptr::{null, null_mut};
use windows_sys::Wdk::Foundation::OBJECT_ATTRIBUTES;
use windows_sys::Wdk::Storage::FileSystem::{
    FileRenameInformationEx, NtCreateFile, NtFlushBuffersFileEx, NtSetInformationFile, FILE_CREATE,
    FILE_DIRECTORY_FILE, FILE_NON_DIRECTORY_FILE, FILE_OPEN, FILE_OPEN_REPARSE_POINT,
    FILE_RENAME_INFORMATION, FILE_SYNCHRONOUS_IO_NONALERT,
};
use windows_sys::Win32::Foundation::{
    DuplicateHandle, LocalFree, RtlNtStatusToDosError, DUPLICATE_SAME_ACCESS, ERROR_FILE_NOT_FOUND,
    ERROR_LOCK_VIOLATION, ERROR_NO_MORE_FILES, ERROR_SHARING_VIOLATION, HANDLE,
    INVALID_HANDLE_VALUE, UNICODE_STRING,
};
use windows_sys::Win32::Security::Authorization::{
    GetSecurityInfo, SetSecurityInfo, SE_FILE_OBJECT,
};
use windows_sys::Win32::Security::{ACL, DACL_SECURITY_INFORMATION, PSECURITY_DESCRIPTOR};
use windows_sys::Win32::Storage::FileSystem::{
    CreateFileW, FileAttributeTagInfo, FileBasicInfo, FileDispositionInfo, FileIdBothDirectoryInfo,
    FileIdBothDirectoryRestartInfo, FileIdInfo, FileStandardInfo, FileStreamInfo, FlushFileBuffers,
    GetDiskFreeSpaceExW, GetDriveTypeW, GetFileAttributesW, GetFileInformationByHandleEx,
    GetVolumeInformationByHandleW, LockFileEx, RemoveDirectoryW, SetFileInformationByHandle,
    UnlockFileEx, DELETE, FILE_ADD_FILE, FILE_ADD_SUBDIRECTORY, FILE_ATTRIBUTE_DIRECTORY,
    FILE_ATTRIBUTE_READONLY, FILE_ATTRIBUTE_REPARSE_POINT, FILE_ATTRIBUTE_TAG_INFO,
    FILE_BASIC_INFO, FILE_DISPOSITION_INFO, FILE_FLAG_BACKUP_SEMANTICS,
    FILE_FLAG_OPEN_REPARSE_POINT, FILE_ID_BOTH_DIR_INFO, FILE_ID_INFO, FILE_LIST_DIRECTORY,
    FILE_READ_ATTRIBUTES, FILE_READ_DATA, FILE_SHARE_DELETE, FILE_SHARE_READ, FILE_SHARE_WRITE,
    FILE_STANDARD_INFO, FILE_STREAM_INFO, FILE_TRAVERSE, FILE_WRITE_ATTRIBUTES, FILE_WRITE_DATA,
    INVALID_FILE_ATTRIBUTES, LOCKFILE_EXCLUSIVE_LOCK, LOCKFILE_FAIL_IMMEDIATELY, OPEN_EXISTING,
    READ_CONTROL, SYNCHRONIZE, WRITE_DAC,
};
use windows_sys::Win32::System::Threading::{GetCurrentProcess, GetCurrentProcessId};
use windows_sys::Win32::System::IO::{IO_STATUS_BLOCK, OVERLAPPED};

/// Win32 `DRIVE_FIXED`（本機固定磁碟）。
const DRIVE_FIXED: u32 = 3;
/// Windows FILETIME（1601-01-01）與 Unix Epoch（1970-01-01）之間的 100ns 刻度差。
const FILETIME_UNIX_DIFF_100NS: i64 = 116_444_736_000_000_000;

fn ntstatus_to_io(status: i32) -> io::Error {
    // SAFETY: RtlNtStatusToDosError 純數值轉換，不存取指標。
    let dos = unsafe { RtlNtStatusToDosError(status) };
    io::Error::from_raw_os_error(dos as i32)
}

fn wide_null(text: &OsStr) -> Vec<u16> {
    text.encode_wide().chain(Some(0)).collect()
}

fn filetime_to_unix(ticks: i64) -> (i64, u32) {
    let rel = ticks.saturating_sub(FILETIME_UNIX_DIFF_100NS);
    let sec = rel.div_euclid(10_000_000);
    let rem = rel.rem_euclid(10_000_000) as u32;
    (sec, rem * 100)
}

/// 在已開啟 handle 上核對屬性：回傳 `FILE_ATTRIBUTE_TAG_INFO`。
pub(super) fn query_attr_tag(handle: HANDLE) -> io::Result<FILE_ATTRIBUTE_TAG_INFO> {
    let mut info: FILE_ATTRIBUTE_TAG_INFO = unsafe { zeroed() };
    // SAFETY: handle 有效且 info 大小正確。
    let ok = unsafe {
        GetFileInformationByHandleEx(
            handle,
            FileAttributeTagInfo,
            (&mut info as *mut FILE_ATTRIBUTE_TAG_INFO).cast(),
            size_of::<FILE_ATTRIBUTE_TAG_INFO>() as u32,
        )
    };
    if ok == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(info)
}

/// 在已開啟 handle 上查詢 64-bit 卷序號 + 128-bit NTFS File ID。
pub(super) fn query_file_id(handle: HANDLE) -> io::Result<RootIdentity> {
    let mut info: FILE_ID_INFO = unsafe { zeroed() };
    // SAFETY: handle 有效且 info 大小正確。
    let ok = unsafe {
        GetFileInformationByHandleEx(
            handle,
            FileIdInfo,
            (&mut info as *mut FILE_ID_INFO).cast(),
            size_of::<FILE_ID_INFO>() as u32,
        )
    };
    if ok == 0 {
        return Err(io::Error::last_os_error());
    }
    let bytes = info.FileId.Identifier;
    let ino = u64::from_le_bytes(bytes[0..8].try_into().unwrap());
    let ino_hi = u64::from_le_bytes(bytes[8..16].try_into().unwrap());
    Ok(RootIdentity {
        dev: info.VolumeSerialNumber,
        ino,
        ino_hi,
    })
}

/// 單一普通檔的 handle 中繼資料（對應快照與寫回前像核對）。
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct WinFileStat {
    pub size: u64,
    pub mtime_sec: i64,
    pub mtime_nsec: u32,
    pub ctime_sec: i64,
    pub ctime_nsec: u32,
    pub dev: u64,
    pub ino: u64,
    pub ino_hi: u64,
    pub nlink: u32,
    pub attributes: u32,
}

pub(super) fn query_file_stat(handle: HANDLE) -> io::Result<WinFileStat> {
    let tag = query_attr_tag(handle)?;
    if (tag.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0
        || (tag.FileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "目标不是普通文件或为重解析点",
        ));
    }
    let mut basic: FILE_BASIC_INFO = unsafe { zeroed() };
    let mut std_info: FILE_STANDARD_INFO = unsafe { zeroed() };
    // SAFETY: handle 有效且結構體大小正確。
    let ok_basic = unsafe {
        GetFileInformationByHandleEx(
            handle,
            FileBasicInfo,
            (&mut basic as *mut FILE_BASIC_INFO).cast(),
            size_of::<FILE_BASIC_INFO>() as u32,
        )
    };
    if ok_basic == 0 {
        return Err(io::Error::last_os_error());
    }
    let ok_std = unsafe {
        GetFileInformationByHandleEx(
            handle,
            FileStandardInfo,
            (&mut std_info as *mut FILE_STANDARD_INFO).cast(),
            size_of::<FILE_STANDARD_INFO>() as u32,
        )
    };
    if ok_std == 0 {
        return Err(io::Error::last_os_error());
    }
    let ident = query_file_id(handle)?;
    let (mtime_sec, mtime_nsec) = filetime_to_unix(basic.LastWriteTime);
    let (ctime_sec, ctime_nsec) = filetime_to_unix(basic.ChangeTime);
    Ok(WinFileStat {
        size: std_info.EndOfFile.max(0) as u64,
        mtime_sec,
        mtime_nsec,
        ctime_sec,
        ctime_nsec,
        dev: ident.dev,
        ino: ident.ino,
        ino_hi: ident.ino_hi,
        nlink: std_info.NumberOfLinks,
        attributes: tag.FileAttributes,
    })
}

/// 目錄的 handle 中繼資料（供衝突預覽與身分比對）。
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct WinDirStat {
    pub dev: u64,
    pub ino: u64,
    pub ino_hi: u64,
    pub mtime_sec: i64,
    pub mtime_nsec: u32,
    pub ctime_sec: i64,
    pub ctime_nsec: u32,
}

pub(super) fn query_dir_stat(handle: HANDLE) -> io::Result<WinDirStat> {
    let mut basic: FILE_BASIC_INFO = unsafe { zeroed() };
    let ok = unsafe {
        GetFileInformationByHandleEx(
            handle,
            FileBasicInfo,
            (&mut basic as *mut FILE_BASIC_INFO).cast(),
            size_of::<FILE_BASIC_INFO>() as u32,
        )
    };
    if ok == 0 {
        return Err(io::Error::last_os_error());
    }
    let ident = query_file_id(handle)?;
    let (mtime_sec, mtime_nsec) = filetime_to_unix(basic.LastWriteTime);
    let (ctime_sec, ctime_nsec) = filetime_to_unix(basic.ChangeTime);
    Ok(WinDirStat {
        dev: ident.dev,
        ino: ident.ino,
        ino_hi: ident.ino_hi,
        mtime_sec,
        mtime_nsec,
        ctime_sec,
        ctime_nsec,
    })
}

#[derive(Debug)]
pub(super) enum WinChild {
    Missing,
    Directory(WinDirStat),
    File(WinFileStat),
    Other,
}

/// 透過 `NtCreateFile` 開啟相對單一名稱或 NT 路徑（始終帶 `FILE_OPEN_REPARSE_POINT`）。
pub(super) fn nt_open_relative(
    root: HANDLE,
    name_utf16: &[u16],
    desired_access: u32,
    share_access: u32,
    create_disposition: u32,
    create_options: u32,
    file_attributes: u32,
) -> io::Result<OwnedHandle> {
    let byte_len = name_utf16
        .len()
        .checked_mul(2)
        .and_then(|n| u16::try_from(n).ok())
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "路径段过长"))?;
    let mut buf = name_utf16.to_vec();
    let unicode = UNICODE_STRING {
        Length: byte_len,
        MaximumLength: byte_len,
        Buffer: buf.as_mut_ptr(),
    };
    let oa = OBJECT_ATTRIBUTES {
        Length: size_of::<OBJECT_ATTRIBUTES>() as u32,
        RootDirectory: root,
        ObjectName: &unicode,
        // 不設 OBJ_CASE_INSENSITIVE：在大小寫敏感目錄按精確拼寫匹配，普通目錄仍走核心設定。
        Attributes: 0,
        SecurityDescriptor: null_mut(),
        SecurityQualityOfService: null_mut(),
    };
    let mut iosb: IO_STATUS_BLOCK = unsafe { zeroed() };
    let mut handle: HANDLE = null_mut();
    // SAFETY: oa、unicode 與 iosb 在整個系統呼叫期間有效；不跟隨重解析點。
    let status = unsafe {
        NtCreateFile(
            &mut handle,
            desired_access,
            &oa,
            &mut iosb,
            null(),
            file_attributes,
            share_access,
            create_disposition,
            create_options | FILE_OPEN_REPARSE_POINT,
            null(),
            0,
        )
    };
    if status < 0 {
        return Err(ntstatus_to_io(status));
    }
    if handle.is_null() || handle == INVALID_HANDLE_VALUE {
        return Err(io::Error::other("NtCreateFile 返回无效句柄"));
    }
    // SAFETY: NtCreateFile 成功回傳的新所有權 handle。
    Ok(unsafe { OwnedHandle::from_raw_handle(handle) })
}

/// 檢查已開啟的卷或目錄 handle 是否位於本機 NTFS 檔案系統。
fn ensure_ntfs_volume(handle: HANDLE) -> Result<(), PoolError> {
    let mut fs_name = [0u16; 64];
    // SAFETY: handle 有效，緩衝區長度正確。
    let ok = unsafe {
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
    };
    if ok == 0 {
        return Err(PoolError::bad("invalid_path", "无法识别所在磁盘的文件系统"));
    }
    let len = fs_name
        .iter()
        .position(|&c| c == 0)
        .unwrap_or(fs_name.len());
    let name = String::from_utf16_lossy(&fs_name[..len]);
    if !name.eq_ignore_ascii_case("NTFS") {
        return Err(PoolError::bad(
            "invalid_path",
            format!("仅支持共享本机 NTFS 磁盘上的文件夹（当前为 {name}）"),
        ));
    }
    Ok(())
}

/// 解析並驗證本機磁碟絕對路徑：只接受 `X:\dir\...`（去除 `\\?\`），拒絕 UNC、網路磁碟、非固定磁碟與磁碟根目錄。
pub(super) fn parse_local_drive_path(path: &Path) -> Result<(char, Vec<String>), PoolError> {
    let raw = path.to_string_lossy();
    let stripped = crate::winpath::strip_verbatim(&raw);
    let clean_path = Path::new(stripped.as_ref());
    let mut comps = clean_path.components();
    let drive = match comps.next() {
        Some(Component::Prefix(prefix)) => match prefix.kind() {
            Prefix::Disk(letter) | Prefix::VerbatimDisk(letter) => {
                (letter as char).to_ascii_uppercase()
            }
            Prefix::UNC(_, _)
            | Prefix::VerbatimUNC(_, _)
            | Prefix::DeviceNS(_)
            | Prefix::Verbatim(_) => {
                return Err(PoolError::bad(
                    "invalid_path",
                    "不支持共享网络路径或设备路径，请选择本机 NTFS 文件夹",
                ));
            }
        },
        _ => {
            return Err(PoolError::bad(
                "invalid_path",
                "请提供本机盘符开头的绝对路径",
            ));
        }
    };
    if !matches!(comps.next(), Some(Component::RootDir)) {
        return Err(PoolError::bad(
            "invalid_path",
            "请提供本机盘符开头的绝对路径",
        ));
    }
    let mut segments = Vec::new();
    for comp in comps {
        match comp {
            Component::Normal(seg) => {
                let s = seg
                    .to_str()
                    .ok_or_else(|| PoolError::bad("invalid_path", "路径包含无效字符"))?;
                if !s.is_empty() {
                    segments.push(s.to_string());
                }
            }
            Component::CurDir => {}
            Component::ParentDir => {
                return Err(PoolError::bad("invalid_path", "路径不能包含 .."));
            }
            _ => {
                return Err(PoolError::bad("invalid_path", "路径格式有误"));
            }
        }
    }
    if segments.is_empty() {
        return Err(PoolError::bad("invalid_path", "不能共享磁盘根目录"));
    }
    let root_str = format!("{drive}:\\");
    let root_wide = wide_null(OsStr::new(&root_str));
    // SAFETY: root_wide 以 0 結尾。
    let drive_type = unsafe { GetDriveTypeW(root_wide.as_ptr()) };
    if drive_type != DRIVE_FIXED {
        return Err(PoolError::bad(
            "invalid_path",
            "仅支持共享本机固定 NTFS 磁盘上的文件夹",
        ));
    }
    Ok((drive, segments))
}

/// 已驗證的 NTFS 目錄 handle（無重解析點、限制刪除共用）。
pub(super) struct WinDir {
    handle: OwnedHandle,
}

/// 枚舉目錄項目（真實長名稱、8.3 短名別名與屬性）。
#[derive(Clone, Debug)]
pub(super) struct WinDirEntry {
    /// 若磁碟 UTF-16 含有孤立代理對，為 `None`（呼叫端計入 `unsupported`）。
    pub name: Option<String>,
    /// 若系統為此項目分配了 8.3 短名，保留其大寫正規化形式供別名衝突核對。
    pub short_name: Option<String>,
    pub attributes: u32,
    pub size: u64,
    pub mtime_sec: i64,
    pub mtime_nsec: u32,
    pub ctime_sec: i64,
    pub ctime_nsec: u32,
}

impl WinDirEntry {
    pub fn is_reparse(&self) -> bool {
        (self.attributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0
    }

    pub fn is_dir(&self) -> bool {
        (self.attributes & FILE_ATTRIBUTE_DIRECTORY) != 0
    }
}

impl WinDir {
    pub fn raw(&self) -> HANDLE {
        self.handle.as_raw_handle()
    }

    /// 查詢本目錄的卷序號與 128 位元 File ID。
    pub fn identity(&self) -> io::Result<RootIdentity> {
        query_file_id(self.raw())
    }

    /// 相對開啟單一子目錄（不跟隨重解析點，並於 handle 上核對屬性）。
    pub fn open_dir(&self, name: &str) -> io::Result<WinDir> {
        self.open_dir_with_access(
            name,
            FILE_LIST_DIRECTORY | FILE_TRAVERSE | FILE_READ_ATTRIBUTES | SYNCHRONIZE,
            FILE_SHARE_READ | FILE_SHARE_WRITE,
        )
    }

    /// 相對開啟單一子目錄並指定權限與共用旗標。
    pub fn open_dir_with_access(
        &self,
        name: &str,
        desired_access: u32,
        share_access: u32,
    ) -> io::Result<WinDir> {
        if name.is_empty() || name == "." || name == ".." || name.contains(['/', '\\', '\0']) {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "非法目录段"));
        }
        let utf16: Vec<u16> = name.encode_utf16().collect();
        let handle = nt_open_relative(
            self.raw(),
            &utf16,
            desired_access,
            share_access,
            FILE_OPEN,
            FILE_DIRECTORY_FILE | FILE_SYNCHRONOUS_IO_NONALERT,
            0,
        )?;
        let tag = query_attr_tag(handle.as_raw_handle())?;
        if (tag.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "拒绝跟随符号链接或重解析点",
            ));
        }
        if (tag.FileAttributes & FILE_ATTRIBUTE_DIRECTORY) == 0 {
            return Err(io::Error::new(io::ErrorKind::NotADirectory, "目标不是目录"));
        }
        Ok(WinDir { handle })
    }

    /// 相對建立單一子目錄（不跟隨重解析點，已存在時回傳 `AlreadyExists`）。
    #[allow(dead_code)]
    pub fn create_dir_relative(&self, name: &str) -> io::Result<WinDir> {
        if name.is_empty() || name == "." || name == ".." || name.contains(['/', '\\', '\0']) {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "非法目录段"));
        }
        let utf16: Vec<u16> = name.encode_utf16().collect();
        let handle = nt_open_relative(
            self.raw(),
            &utf16,
            FILE_LIST_DIRECTORY
                | FILE_TRAVERSE
                | FILE_READ_ATTRIBUTES
                | FILE_ADD_FILE
                | FILE_ADD_SUBDIRECTORY
                | SYNCHRONIZE,
            FILE_SHARE_READ | FILE_SHARE_WRITE,
            FILE_CREATE,
            FILE_DIRECTORY_FILE | FILE_SYNCHRONOUS_IO_NONALERT,
            FILE_ATTRIBUTE_DIRECTORY,
        )?;
        Ok(WinDir { handle })
    }

    /// 相對唯讀開啟單一普通檔（不跟隨重解析點；允許其他程序讀寫刪，避免阻擋使用者編輯器）。
    pub fn open_regular_read(&self, name: &str) -> io::Result<(File, WinFileStat)> {
        if name.is_empty() || name == "." || name == ".." || name.contains(['/', '\\', '\0']) {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "非法文件名"));
        }
        let utf16: Vec<u16> = name.encode_utf16().collect();
        let handle = nt_open_relative(
            self.raw(),
            &utf16,
            FILE_READ_DATA | FILE_READ_ATTRIBUTES | SYNCHRONIZE,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            FILE_OPEN,
            FILE_NON_DIRECTORY_FILE | FILE_SYNCHRONOUS_IO_NONALERT,
            0,
        )?;
        let stat = query_file_stat(handle.as_raw_handle())?;
        Ok((File::from(handle), stat))
    }

    /// 列出此目錄內的全部項目（從頭重設游標，回傳真實長名稱與 8.3 短名）。
    pub fn read_entries(&self) -> Result<Vec<WinDirEntry>, PoolError> {
        let mut buf = vec![0u64; 8192]; // 64 KiB，8 位元組對齊
        let mut out = Vec::new();
        let mut first = true;
        loop {
            let class = if first {
                first = false;
                FileIdBothDirectoryRestartInfo
            } else {
                FileIdBothDirectoryInfo
            };
            // SAFETY: handle 有效且緩衝區已對齊並給出精確位元組長度。
            let ok = unsafe {
                GetFileInformationByHandleEx(
                    self.raw(),
                    class,
                    buf.as_mut_ptr().cast(),
                    (buf.len() * size_of::<u64>()) as u32,
                )
            };
            if ok == 0 {
                let err = io::Error::last_os_error();
                if matches!(
                    err.raw_os_error(),
                    Some(code) if code == ERROR_NO_MORE_FILES as i32 || code == ERROR_FILE_NOT_FOUND as i32
                ) {
                    break;
                }
                return Err(PoolError::snapshot_failed(format!("遍历目录失败：{err}")));
            }
            let bytes: &[u8] = unsafe {
                std::slice::from_raw_parts(buf.as_ptr().cast(), buf.len() * size_of::<u64>())
            };
            let mut offset = 0usize;
            loop {
                if offset + size_of::<FILE_ID_BOTH_DIR_INFO>() > bytes.len() {
                    break;
                }
                // SAFETY: FILE_ID_BOTH_DIR_INFO 在 8 位元組對齊邊界上。
                let info =
                    unsafe { &*(bytes.as_ptr().add(offset) as *const FILE_ID_BOTH_DIR_INFO) };
                let name_bytes = info.FileNameLength as usize;
                let name_start = offset + offset_of!(FILE_ID_BOTH_DIR_INFO, FileName);
                if name_start + name_bytes <= bytes.len() && name_bytes % 2 == 0 {
                    let units: Vec<u16> = bytes[name_start..name_start + name_bytes]
                        .chunks_exact(2)
                        .map(|c| u16::from_le_bytes([c[0], c[1]]))
                        .collect();
                    let is_dot = units == [b'.' as u16] || units == [b'.' as u16, b'.' as u16];
                    if !is_dot {
                        let name = String::from_utf16(&units).ok();
                        let short_len = (info.ShortNameLength.max(0) as usize) / 2;
                        let short_name = if short_len > 0 && short_len <= info.ShortName.len() {
                            String::from_utf16(&info.ShortName[..short_len]).ok()
                        } else {
                            None
                        };
                        let (mtime_sec, mtime_nsec) = filetime_to_unix(info.LastWriteTime);
                        let (ctime_sec, ctime_nsec) = filetime_to_unix(info.ChangeTime);
                        out.push(WinDirEntry {
                            name,
                            short_name,
                            attributes: info.FileAttributes,
                            size: info.EndOfFile.max(0) as u64,
                            mtime_sec,
                            mtime_nsec,
                            ctime_sec,
                            ctime_nsec,
                        });
                    }
                }
                if info.NextEntryOffset == 0 {
                    break;
                }
                offset = offset.saturating_add(info.NextEntryOffset as usize);
                if offset >= bytes.len() {
                    break;
                }
            }
        }
        Ok(out)
    }

    /// 逐段開啟相對路徑的普通檔（純相對 `NtCreateFile`，絕不跟隨重解析點）。
    pub fn open_scanned(&self, rel_path: &str) -> io::Result<(File, WinFileStat)> {
        if rel_path
            .split('/')
            .any(|p| p.is_empty() || p == "." || p == ".." || p.contains(['\\', '\0']))
        {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "非法路径"));
        }
        let (parents, name) = rel_path.rsplit_once('/').unwrap_or(("", rel_path));
        let mut owned: Option<WinDir> = None;
        for part in parents.split('/').filter(|p| !p.is_empty()) {
            let parent = owned.as_ref().unwrap_or(self);
            owned = Some(parent.open_dir(part)?);
        }
        owned.as_ref().unwrap_or(self).open_regular_read(name)
    }

    /// 相對 stat 單一普通檔（供快照雜湊前後一致性核對）。
    pub fn stat_relative_regular(&self, rel_path: &str) -> Option<WinFileStat> {
        self.open_scanned(rel_path).ok().map(|(_, stat)| stat)
    }
}

/// 從本機卷根逐段開啟並核對共享根目錄身分（不跟隨任何祖先或根上的重解析點）。
pub(super) fn open_root_verified(
    path: &Path,
    expected: Option<RootIdentity>,
    local_name: &str,
) -> Result<(WinDir, RootIdentity), PoolError> {
    let (drive, segments) = parse_local_drive_path(path)?;
    let vol_nt = format!("\\??\\{drive}:\\");
    let vol_utf16: Vec<u16> = vol_nt.encode_utf16().collect();
    let vol_handle = nt_open_relative(
        null_mut(),
        &vol_utf16,
        FILE_TRAVERSE | FILE_READ_ATTRIBUTES | SYNCHRONIZE,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        FILE_OPEN,
        FILE_DIRECTORY_FILE | FILE_SYNCHRONOUS_IO_NONALERT,
        0,
    )
    .map_err(|_| {
        if expected.is_some() {
            PoolError::missing(local_name)
        } else {
            PoolError::bad("invalid_path", "找不到该文件夹，请重新选择")
        }
    })?;
    ensure_ntfs_volume(vol_handle.as_raw_handle())?;

    let mut cur = WinDir { handle: vol_handle };
    let last_idx = segments.len().saturating_sub(1);
    for (idx, seg) in segments.iter().enumerate() {
        let access = if idx == last_idx {
            FILE_LIST_DIRECTORY | FILE_TRAVERSE | FILE_READ_ATTRIBUTES | SYNCHRONIZE
        } else {
            FILE_TRAVERSE | FILE_READ_ATTRIBUTES | SYNCHRONIZE
        };
        let share = if idx == last_idx {
            // 根目錄限制刪除共用，防止掃描／寫回期間被外部改名或移走。
            FILE_SHARE_READ | FILE_SHARE_WRITE
        } else {
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE
        };
        cur = match cur.open_dir_with_access(seg, access, share) {
            Ok(next) => next,
            Err(err) => {
                if expected.is_some() {
                    return Err(PoolError::missing(local_name));
                }
                if err.kind() == io::ErrorKind::InvalidData {
                    return Err(PoolError::bad(
                        "invalid_path",
                        "不支持共享符号链接、联接点或云端占位目录，请选择真实文件夹",
                    ));
                }
                return Err(PoolError::bad("invalid_path", "找不到该文件夹，请重新选择"));
            }
        };
    }

    let actual = cur.identity().map_err(|_| {
        if expected.is_some() {
            PoolError::missing(local_name)
        } else {
            PoolError::bad("invalid_path", "无法读取该文件夹信息")
        }
    })?;
    if let Some(exp) = expected {
        if actual != exp {
            return Err(PoolError::missing(local_name));
        }
    }
    Ok((cur, actual))
}

/// 檢查已開啟檔案是否含有除預設 `::$DATA` 外的備用資料流（ADS）。
#[allow(dead_code)]
pub(super) fn has_alternate_data_streams(handle: HANDLE) -> io::Result<bool> {
    let mut size = 16 * 1024usize;
    let mut buf: Vec<u64>;
    loop {
        buf = vec![0u64; size.div_ceil(size_of::<u64>())];
        // SAFETY: handle 有效且緩衝區已對齊。
        let ok = unsafe {
            GetFileInformationByHandleEx(
                handle,
                FileStreamInfo,
                buf.as_mut_ptr().cast(),
                (buf.len() * size_of::<u64>()) as u32,
            )
        };
        if ok != 0 {
            break;
        }
        let err = io::Error::last_os_error();
        if err.raw_os_error() == Some(234) && size < 4 * 1024 * 1024 {
            size *= 2;
            continue;
        }
        return Err(err);
    }
    let bytes: &[u8] =
        unsafe { std::slice::from_raw_parts(buf.as_ptr().cast(), buf.len() * size_of::<u64>()) };
    let mut offset = 0usize;
    loop {
        if offset + size_of::<FILE_STREAM_INFO>() > bytes.len() {
            break;
        }
        let info = unsafe { &*(bytes.as_ptr().add(offset) as *const FILE_STREAM_INFO) };
        let name_bytes = info.StreamNameLength as usize;
        let name_start = offset + offset_of!(FILE_STREAM_INFO, StreamName);
        if name_start + name_bytes <= bytes.len() && name_bytes % 2 == 0 {
            let units: Vec<u16> = bytes[name_start..name_start + name_bytes]
                .chunks_exact(2)
                .map(|c| u16::from_le_bytes([c[0], c[1]]))
                .collect();
            let name = String::from_utf16_lossy(&units);
            if !name.eq_ignore_ascii_case("::$DATA") {
                return Ok(true);
            }
        }
        if info.NextEntryOffset == 0 {
            break;
        }
        offset = offset.saturating_add(info.NextEntryOffset as usize);
        if offset >= bytes.len() {
            break;
        }
    }
    Ok(false)
}

/// NTFS 目錄命名空間刷盤屏障：呼叫 `NtFlushBuffersFileEx(hDir, Flags=0)`（完整同步刷盤），
/// 僅在不支援該呼叫時退回 `FlushFileBuffers`。目錄須以具備寫入權限的 handle 開啟。
#[allow(dead_code)]
pub(super) fn flush_dir_handle(handle: HANDLE) -> io::Result<()> {
    let mut iosb: IO_STATUS_BLOCK = unsafe { zeroed() };
    // SAFETY: handle 為已開啟之有效 NTFS 目錄句柄，Flags=0 執行完整同步刷盤。
    let status = unsafe { NtFlushBuffersFileEx(handle, 0, null(), 0, &mut iosb) };
    if status >= 0 {
        return Ok(());
    }
    // STATUS_NOT_IMPLEMENTED (0xC0000002) 或 STATUS_INVALID_INFO_CLASS (0xC0000003) 時退回 FlushFileBuffers。
    if status == -1073741822 || status == -1073741821 {
        if unsafe { FlushFileBuffers(handle) } != 0 {
            return Ok(());
        }
        return Err(io::Error::last_os_error());
    }
    Err(ntstatus_to_io(status))
}

/// 依路徑開啟本機 NTFS 目錄（不跟隨重解析點）並執行命名空間刷盤。
pub(super) fn flush_dir_path(dir: &Path) -> io::Result<()> {
    let wide = wide_null(dir.as_os_str());
    // SAFETY: wide 以 0 結尾；僅開既有本機目錄且不跟隨重解析點。
    let raw = unsafe {
        CreateFileW(
            wide.as_ptr(),
            FILE_ADD_FILE | FILE_ADD_SUBDIRECTORY | SYNCHRONIZE,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            null(),
            OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
            null_mut(),
        )
    };
    if raw == INVALID_HANDLE_VALUE || raw.is_null() {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: CreateFileW 回傳的新所有權 handle。
    let owned = unsafe { OwnedHandle::from_raw_handle(raw) };
    let tag = query_attr_tag(owned.as_raw_handle())?;
    if (tag.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0
        || (tag.FileAttributes & FILE_ATTRIBUTE_DIRECTORY) == 0
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "拒绝刷盘符号链接或非目录路径",
        ));
    }
    flush_dir_handle(owned.as_raw_handle())
}

/// 不覆蓋的相對改名：`FileRenameInformationEx`，`Flags = 0`（不設替換）。目標以父目錄 handle 加單一檔名指定；
/// Win32 的 `SetFileInformationByHandle` 不接受帶目錄 handle 的改名（錯誤 87），所以直接呼叫 `NtSetInformationFile`。
#[allow(dead_code)]
pub(super) fn rename_no_replace(
    file_handle: HANDLE,
    target_dir: HANDLE,
    new_name: &str,
) -> io::Result<()> {
    if new_name.is_empty()
        || new_name == "."
        || new_name == ".."
        || new_name.contains(['/', '\\', '\0'])
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "非法目标文件名",
        ));
    }
    let units: Vec<u16> = new_name.encode_utf16().collect();
    let name_bytes = units.len() * 2;
    let total = offset_of!(FILE_RENAME_INFORMATION, FileName) + name_bytes + 2;
    let mut buf = vec![0u64; total.div_ceil(size_of::<u64>())];
    let ptr = buf.as_mut_ptr() as *mut FILE_RENAME_INFORMATION;
    // SAFETY: buf 已對齊且容量足以容納完整結構與檔名。
    unsafe {
        (*ptr).Anonymous.Flags = 0; // 不設 FILE_RENAME_FLAG_REPLACE_IF_EXISTS
        (*ptr).RootDirectory = target_dir;
        (*ptr).FileNameLength = name_bytes as u32;
        let dst = (buf.as_mut_ptr() as *mut u8).add(offset_of!(FILE_RENAME_INFORMATION, FileName))
            as *mut u16;
        std::ptr::copy_nonoverlapping(units.as_ptr(), dst, units.len());
        *dst.add(units.len()) = 0;
        let mut iosb: IO_STATUS_BLOCK = zeroed();
        let status = NtSetInformationFile(
            file_handle,
            &mut iosb,
            buf.as_ptr().cast(),
            total as u32,
            FileRenameInformationEx,
        );
        if status < 0 {
            return Err(ntstatus_to_io(status));
        }
    }
    Ok(())
}

/// 判斷 Win32 錯誤是否屬於外部程序佔用／鎖檔衝突。
#[allow(dead_code)]
pub(super) fn is_sharing_violation(err: &io::Error) -> bool {
    matches!(
        err.raw_os_error(),
        Some(code) if code == ERROR_SHARING_VIOLATION as i32 || code == ERROR_LOCK_VIOLATION as i32
    )
}

/// 非阻塞獨占鎖檔（`LockFileEx`）；已鎖定時回傳 `Ok(false)`。
pub(super) fn try_lock_exclusive(file: &File) -> io::Result<bool> {
    let mut ov: OVERLAPPED = unsafe { zeroed() };
    // SAFETY: file 有效且 ov 歸零（鎖定位移 0，長度 1 位元組）。
    let ok = unsafe {
        LockFileEx(
            file.as_raw_handle(),
            LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY,
            0,
            1,
            0,
            &mut ov,
        )
    };
    if ok != 0 {
        return Ok(true);
    }
    let err = io::Error::last_os_error();
    if err.raw_os_error() == Some(ERROR_LOCK_VIOLATION as i32) {
        return Ok(false);
    }
    Err(err)
}

/// 解除 `try_lock_exclusive` 取得的檔案鎖。
pub(super) fn unlock_exclusive(file: &File) -> io::Result<()> {
    let mut ov: OVERLAPPED = unsafe { zeroed() };
    // SAFETY: file 有效且區間與加鎖時一致。
    let ok = unsafe { UnlockFileEx(file.as_raw_handle(), 0, 1, 0, &mut ov) };
    if ok == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// 不跟隨重解析點／junction 的安全遞迴刪除（僅用於 Core 私有影子倉庫與暫存目錄）。
pub(super) fn remove_dir_no_follow(path: &Path) -> io::Result<()> {
    let wide = wide_null(path.as_os_str());
    // SAFETY: wide 以 0 結尾。
    let attrs = unsafe { GetFileAttributesW(wide.as_ptr()) };
    if attrs == INVALID_FILE_ATTRIBUTES {
        let err = io::Error::last_os_error();
        if err.kind() == io::ErrorKind::NotFound {
            return Ok(());
        }
        return Err(err);
    }
    if (attrs & FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
        if (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0 {
            if unsafe { RemoveDirectoryW(wide.as_ptr()) } == 0 {
                return Err(io::Error::last_os_error());
            }
            return Ok(());
        }
        return fs::remove_file(path);
    }
    if (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0 {
        if (attrs & FILE_ATTRIBUTE_READONLY) != 0 {
            let mut perms = fs::metadata(path)?.permissions();
            perms.set_readonly(false);
            let _ = fs::set_permissions(path, perms);
        }
        return fs::remove_file(path);
    }
    for entry in fs::read_dir(path)? {
        let entry = entry?;
        remove_dir_no_follow(&entry.path())?;
    }
    if unsafe { RemoveDirectoryW(wide.as_ptr()) } == 0 {
        let err = io::Error::last_os_error();
        if err.kind() != io::ErrorKind::NotFound {
            return Err(err);
        }
    }
    Ok(())
}

/// 刪除單一檔案或空目錄前確認無重解析點且需要時移除唯讀屬性（W4 寫回與刪除用）。
#[allow(dead_code)]
pub(super) fn open_for_delete(
    parent: &WinDir,
    name: &str,
    is_dir: bool,
) -> io::Result<OwnedHandle> {
    if name.is_empty() || name == "." || name == ".." || name.contains(['/', '\\', '\0']) {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "非法文件名"));
    }
    let utf16: Vec<u16> = name.encode_utf16().collect();
    let opts = if is_dir {
        FILE_DIRECTORY_FILE | FILE_SYNCHRONOUS_IO_NONALERT
    } else {
        FILE_NON_DIRECTORY_FILE | FILE_SYNCHRONOUS_IO_NONALERT
    };
    let handle = nt_open_relative(
        parent.raw(),
        &utf16,
        DELETE | FILE_READ_ATTRIBUTES | SYNCHRONIZE,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        FILE_OPEN,
        opts,
        0,
    )?;
    let tag = query_attr_tag(handle.as_raw_handle())?;
    if (tag.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "拒绝操作符号链接或重解析点",
        ));
    }
    Ok(handle)
}

/// 以相對路徑建立新普通檔（不覆蓋，不跟隨重解析點，供 W4 寫回 `.new` 用）。
pub(super) fn create_new_regular(parent: &WinDir, name: &str) -> io::Result<File> {
    if name.is_empty() || name == "." || name == ".." || name.contains(['/', '\\', '\0']) {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "非法文件名"));
    }
    let utf16: Vec<u16> = name.encode_utf16().collect();
    let handle = nt_open_relative(
        parent.raw(),
        &utf16,
        // 沿用原檔權限的 `SetSecurityInfo` 會先讀新檔目前的權限，只有 `WRITE_DAC` 不夠。
        FILE_WRITE_DATA | FILE_READ_ATTRIBUTES | DELETE | READ_CONTROL | WRITE_DAC | SYNCHRONIZE,
        0,
        FILE_CREATE,
        FILE_NON_DIRECTORY_FILE | FILE_SYNCHRONOUS_IO_NONALERT,
        0,
    )?;
    Ok(File::from(handle))
}

impl WinDir {
    /// 複製本目錄句柄（相同權限、不可繼承）。
    pub(super) fn try_clone(&self) -> io::Result<WinDir> {
        let mut out: HANDLE = null_mut();
        // SAFETY: self.raw() 有效，GetCurrentProcess 為虛擬句柄。
        let ok = unsafe {
            DuplicateHandle(
                GetCurrentProcess(),
                self.raw(),
                GetCurrentProcess(),
                &mut out,
                0,
                0,
                DUPLICATE_SAME_ACCESS,
            )
        };
        if ok == 0 || out.is_null() || out == INVALID_HANDLE_VALUE {
            return Err(io::Error::last_os_error());
        }
        Ok(WinDir {
            handle: unsafe { OwnedHandle::from_raw_handle(out) },
        })
    }

    /// 相對開啟單一子目錄並附帶目錄寫入／刷盤權限（不跟隨重解析點，限制刪除共用）。
    pub(super) fn open_dir_writable(&self, name: &str) -> io::Result<WinDir> {
        self.open_dir_with_access(
            name,
            FILE_LIST_DIRECTORY
                | FILE_TRAVERSE
                | FILE_READ_ATTRIBUTES
                | FILE_ADD_FILE
                | FILE_ADD_SUBDIRECTORY
                | SYNCHRONIZE,
            FILE_SHARE_READ | FILE_SHARE_WRITE,
        )
    }

    /// 查詢單一子項目的型別與屬性（不跟隨重解析點）。
    pub(super) fn lookup_child(&self, name: &str) -> io::Result<WinChild> {
        if name.is_empty() || name == "." || name == ".." || name.contains(['/', '\\', '\0']) {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "非法名称"));
        }
        let utf16: Vec<u16> = name.encode_utf16().collect();
        let handle = match nt_open_relative(
            self.raw(),
            &utf16,
            FILE_READ_ATTRIBUTES | SYNCHRONIZE,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            FILE_OPEN,
            FILE_SYNCHRONOUS_IO_NONALERT,
            0,
        ) {
            Ok(h) => h,
            Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(WinChild::Missing),
            Err(err) => return Err(err),
        };
        let tag = query_attr_tag(handle.as_raw_handle())?;
        if (tag.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
            return Ok(WinChild::Other);
        }
        if (tag.FileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0 {
            return Ok(WinChild::Directory(query_dir_stat(handle.as_raw_handle())?));
        }
        Ok(WinChild::File(query_file_stat(handle.as_raw_handle())?))
    }

    /// 不覆蓋相對改名：開啟來源檔（不跟隨重解析點），再以 `FileRenameInformationEx(Flags=0)` 改名。
    pub(super) fn rename_child_exclusive(
        &self,
        old: &str,
        target_dir: &WinDir,
        new: &str,
    ) -> io::Result<()> {
        if old.is_empty() || old == "." || old == ".." || old.contains(['/', '\\', '\0']) {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "非法源文件名"));
        }
        let utf16: Vec<u16> = old.encode_utf16().collect();
        let handle = nt_open_relative(
            self.raw(),
            &utf16,
            DELETE | FILE_READ_ATTRIBUTES | SYNCHRONIZE,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            FILE_OPEN,
            FILE_SYNCHRONOUS_IO_NONALERT,
            0,
        )?;
        let tag = query_attr_tag(handle.as_raw_handle())?;
        if (tag.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "拒绝重命名符号链接或重解析点",
            ));
        }
        rename_no_replace(handle.as_raw_handle(), target_dir.raw(), new)
    }

    /// 刪除單一普通檔（不跟隨重解析點；若帶唯讀屬性先清除後標記刪除）。
    pub(super) fn unlink_regular(&self, name: &str) -> io::Result<()> {
        if name.is_empty() || name == "." || name == ".." || name.contains(['/', '\\', '\0']) {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "非法文件名"));
        }
        let utf16: Vec<u16> = name.encode_utf16().collect();
        let handle = nt_open_relative(
            self.raw(),
            &utf16,
            DELETE | FILE_READ_ATTRIBUTES | FILE_WRITE_ATTRIBUTES | SYNCHRONIZE,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            FILE_OPEN,
            FILE_NON_DIRECTORY_FILE | FILE_SYNCHRONOUS_IO_NONALERT,
            0,
        )?;
        let tag = query_attr_tag(handle.as_raw_handle())?;
        if (tag.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0
            || (tag.FileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "拒绝删除非普通文件或重解析点",
            ));
        }
        if (tag.FileAttributes & FILE_ATTRIBUTE_READONLY) != 0 {
            let mut basic: FILE_BASIC_INFO = unsafe { zeroed() };
            basic.FileAttributes = (tag.FileAttributes & !FILE_ATTRIBUTE_READONLY).max(0x80);
            let _ = unsafe {
                SetFileInformationByHandle(
                    handle.as_raw_handle(),
                    FileBasicInfo,
                    (&basic as *const FILE_BASIC_INFO).cast(),
                    size_of::<FILE_BASIC_INFO>() as u32,
                )
            };
        }
        let disp = FILE_DISPOSITION_INFO { DeleteFile: true };
        if unsafe {
            SetFileInformationByHandle(
                handle.as_raw_handle(),
                FileDispositionInfo,
                (&disp as *const FILE_DISPOSITION_INFO).cast(),
                size_of::<FILE_DISPOSITION_INFO>() as u32,
            )
        } == 0
        {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    /// 刪除單一空目錄（不跟隨重解析點）。
    pub(super) fn rmdir_empty(&self, name: &str) -> io::Result<()> {
        let handle = open_for_delete(self, name, true)?;
        let disp = FILE_DISPOSITION_INFO { DeleteFile: true };
        if unsafe {
            SetFileInformationByHandle(
                handle.as_raw_handle(),
                FileDispositionInfo,
                (&disp as *const FILE_DISPOSITION_INFO).cast(),
                size_of::<FILE_DISPOSITION_INFO>() as u32,
            )
        } == 0
        {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    /// 複製原檔案的 DACL 到新寫回檔案，保留使用者目錄中原有的安全屬性。
    pub(super) fn copy_dacl_from_child(&self, src_name: &str, dst: &File) -> io::Result<()> {
        if src_name.is_empty()
            || src_name == "."
            || src_name == ".."
            || src_name.contains(['/', '\\', '\0'])
        {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "非法文件名"));
        }
        let utf16: Vec<u16> = src_name.encode_utf16().collect();
        let src = nt_open_relative(
            self.raw(),
            &utf16,
            READ_CONTROL | FILE_READ_ATTRIBUTES | SYNCHRONIZE,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            FILE_OPEN,
            FILE_NON_DIRECTORY_FILE | FILE_SYNCHRONOUS_IO_NONALERT,
            0,
        )?;
        let tag = query_attr_tag(src.as_raw_handle())?;
        if (tag.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "原文件为重解析点",
            ));
        }
        let mut dacl: *mut ACL = null_mut();
        let mut sd: PSECURITY_DESCRIPTOR = null_mut();
        // SAFETY: src 具備 READ_CONTROL；sd 成功時由 LocalFree 釋放。
        let err = unsafe {
            GetSecurityInfo(
                src.as_raw_handle(),
                SE_FILE_OBJECT,
                DACL_SECURITY_INFORMATION,
                null_mut(),
                null_mut(),
                &mut dacl,
                null_mut(),
                &mut sd,
            )
        };
        if err != 0 {
            return Err(io::Error::from_raw_os_error(err as i32));
        }
        let set_err = unsafe {
            SetSecurityInfo(
                dst.as_raw_handle(),
                SE_FILE_OBJECT,
                DACL_SECURITY_INFORMATION,
                null_mut(),
                null_mut(),
                dacl,
                null_mut(),
            )
        };
        if !sd.is_null() {
            unsafe { LocalFree(sd) };
        }
        if set_err != 0 {
            return Err(io::Error::from_raw_os_error(set_err as i32));
        }
        Ok(())
    }

    /// 檢查此目錄內是否已有某檔的 8.3 短名與待建立名稱衝突（不含同名長檔本身）。
    pub(super) fn conflicts_with_short_name(&self, candidate: &str) -> Result<bool, PoolError> {
        let want = super::names::windows_ordinal_key(candidate);
        for entry in self.read_entries()? {
            if let Some(short) = entry.short_name.as_deref() {
                if super::names::windows_ordinal_key(short) == want {
                    let same_long = entry
                        .name
                        .as_deref()
                        .is_some_and(|n| super::names::windows_ordinal_key(n) == want);
                    if !same_long {
                        return Ok(true);
                    }
                }
            }
        }
        Ok(false)
    }
}

/// 開啟已驗證的共享根目錄（含寫入與目錄刷盤權限，供寫回與衝突處理使用）。
pub(super) fn open_root_writable(
    path: &Path,
    expected: Option<RootIdentity>,
    local_name: &str,
) -> Result<(WinDir, RootIdentity), PoolError> {
    let (drive, segments) = parse_local_drive_path(path)?;
    let vol_nt = format!("\\??\\{drive}:\\");
    let vol_utf16: Vec<u16> = vol_nt.encode_utf16().collect();
    let vol_handle = nt_open_relative(
        null_mut(),
        &vol_utf16,
        FILE_TRAVERSE | FILE_READ_ATTRIBUTES | SYNCHRONIZE,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        FILE_OPEN,
        FILE_DIRECTORY_FILE | FILE_SYNCHRONOUS_IO_NONALERT,
        0,
    )
    .map_err(|_| PoolError::missing(local_name))?;
    ensure_ntfs_volume(vol_handle.as_raw_handle())?;

    let mut cur = WinDir { handle: vol_handle };
    let last_idx = segments.len().saturating_sub(1);
    for (idx, seg) in segments.iter().enumerate() {
        let access = if idx == last_idx {
            FILE_LIST_DIRECTORY
                | FILE_TRAVERSE
                | FILE_READ_ATTRIBUTES
                | FILE_ADD_FILE
                | FILE_ADD_SUBDIRECTORY
                | SYNCHRONIZE
        } else {
            FILE_TRAVERSE | FILE_READ_ATTRIBUTES | SYNCHRONIZE
        };
        let share = if idx == last_idx {
            FILE_SHARE_READ | FILE_SHARE_WRITE
        } else {
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE
        };
        cur = cur
            .open_dir_with_access(seg, access, share)
            .map_err(|_| PoolError::missing(local_name))?;
    }
    let actual = cur.identity().map_err(|_| PoolError::missing(local_name))?;
    if let Some(exp) = expected {
        if actual != exp {
            return Err(PoolError::missing(local_name));
        }
    }
    Ok((cur, actual))
}

/// 依路徑開啟 Core 私有目錄（不跟隨重解析點，含目錄寫入／刷盤權限）。
pub(super) fn open_dir_writable_path(dir: &Path) -> io::Result<WinDir> {
    let wide = wide_null(dir.as_os_str());
    let raw = unsafe {
        CreateFileW(
            wide.as_ptr(),
            FILE_LIST_DIRECTORY
                | FILE_TRAVERSE
                | FILE_READ_ATTRIBUTES
                | FILE_ADD_FILE
                | FILE_ADD_SUBDIRECTORY
                | SYNCHRONIZE,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            null(),
            OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
            null_mut(),
        )
    };
    if raw == INVALID_HANDLE_VALUE || raw.is_null() {
        return Err(io::Error::last_os_error());
    }
    let handle = unsafe { OwnedHandle::from_raw_handle(raw) };
    let tag = query_attr_tag(handle.as_raw_handle())?;
    if (tag.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0
        || (tag.FileAttributes & FILE_ATTRIBUTE_DIRECTORY) == 0
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "拒绝打开符号链接或非目录路径",
        ));
    }
    Ok(WinDir { handle })
}

/// 查詢目錄所在卷的 `(VolumeSerialNumber, 可用位元組)`。
pub(super) fn disk_space_of_path(path: &Path) -> io::Result<(u64, u64)> {
    let dir = open_dir_writable_path(path)?;
    let dev = dir.identity()?.dev;
    let wide = wide_null(path.as_os_str());
    let mut avail = 0u64;
    // SAFETY: wide 以 0 結尾。
    if unsafe { GetDiskFreeSpaceExW(wide.as_ptr(), &mut avail, null_mut(), null_mut()) } == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok((dev, avail))
}

/// 只針對 `ERROR_SHARING_VIOLATION` / `ERROR_LOCK_VIOLATION` 最多重試 2 秒。
pub(super) fn retry_sharing_violation<T>(
    path: &str,
    mut op: impl FnMut() -> io::Result<T>,
) -> Result<T, PoolError> {
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
    loop {
        match op() {
            Ok(v) => return Ok(v),
            Err(err) if is_sharing_violation(&err) => {
                if std::time::Instant::now() >= deadline {
                    return Err(PoolError::conflict(
                        "file_in_use",
                        format!("文件正在使用：{path}。请关闭占用该文件的程序后重试"),
                    ));
                }
                std::thread::sleep(std::time::Duration::from_millis(50));
            }
            Err(err) => {
                return Err(PoolError::internal(format!(
                    "操作文件失败：{path}（{err}）"
                )))
            }
        }
    }
}

/// 取得目前程序所屬的 Windows 登入工作階段 ID（`ProcessIdToSessionId`）。
pub(super) fn current_session_id() -> io::Result<u32> {
    extern "system" {
        fn ProcessIdToSessionId(dw_process_id: u32, p_session_id: *mut u32) -> i32;
    }
    let mut sid = 0u32;
    // SAFETY: GetCurrentProcessId 回傳本程序 ID，sid 為有效輸出位址。
    let ok = unsafe { ProcessIdToSessionId(GetCurrentProcessId(), &mut sid) };
    if ok == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(sid)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 改名與刪除在真的 NTFS 上各做一次：同目錄、跨目錄、目的已有檔、唯讀檔與空目錄。
    #[test]
    fn windows_pool_files_are_renamed_without_replacing_and_deleted() {
        let root = tempfile::tempdir().unwrap();
        let (a, b) = (root.path().join("a"), root.path().join("b"));
        for dir in [&a, &b] {
            fs::create_dir(dir).unwrap();
        }
        fs::write(a.join("一.txt"), "one").unwrap();
        fs::write(b.join("taken.txt"), "taken").unwrap();
        let from = open_dir_writable_path(&a).unwrap();
        let to = open_dir_writable_path(&b).unwrap();

        from.rename_child_exclusive("一.txt", &from, ".tap-pool-0.old")
            .expect("同目錄改名");
        assert!(!a.join("一.txt").exists());
        let error = from
            .rename_child_exclusive(".tap-pool-0.old", &to, "taken.txt")
            .unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::AlreadyExists);
        assert_eq!(fs::read(b.join("taken.txt")).unwrap(), b"taken");
        from.rename_child_exclusive(".tap-pool-0.old", &to, "二.txt")
            .expect("跨目錄改名");
        assert_eq!(fs::read(b.join("二.txt")).unwrap(), b"one");

        let mut locked = fs::metadata(b.join("二.txt")).unwrap().permissions();
        locked.set_readonly(true);
        fs::set_permissions(b.join("二.txt"), locked).unwrap();
        to.unlink_regular("二.txt").expect("刪除唯讀檔");
        to.unlink_regular("taken.txt").expect("刪除檔案");
        assert_eq!(fs::read_dir(&b).unwrap().count(), 0);
        fs::create_dir(a.join("empty")).unwrap();
        from.rmdir_empty("empty").expect("刪除空目錄");
    }

    /// 更新既有的檔案時，新檔沿用原檔的權限（含使用者另外加的規則），內容照常能寫入。
    #[test]
    fn windows_pool_new_files_take_over_the_permissions_of_the_old_one() {
        let root = tempfile::tempdir().unwrap();
        let old = root.path().join("old.txt");
        fs::write(&old, "old").unwrap();
        let icacls = |name: &str, grant: &[&str]| {
            let out = std::process::Command::new("icacls")
                .arg(name)
                .args(grant)
                .current_dir(root.path())
                .output()
                .unwrap();
            assert!(out.status.success(), "{out:?}");
            String::from_utf8_lossy(&out.stdout).replace(name, "")
        };
        // S-1-1-0 是「所有人」，不受系統語言影響。
        icacls("old.txt", &["/grant", "*S-1-1-0:(R)"]);
        let dir = open_dir_writable_path(root.path()).unwrap();
        let mut file = create_new_regular(&dir, "new.txt").unwrap();
        dir.copy_dacl_from_child("old.txt", &file)
            .expect("沿用原檔的權限");
        io::Write::write_all(&mut file, b"new").unwrap();
        drop(file);
        let lines = |name: &str| {
            let text = icacls(name, &[]);
            text.lines()
                .map(|line| line.trim().to_owned())
                .collect::<Vec<_>>()
        };
        assert_eq!(lines("new.txt"), lines("old.txt"));
        assert_eq!(fs::read(root.path().join("new.txt")).unwrap(), b"new");
    }
}
