//! macOS：盯著幾個檔案本身的寫入（kqueue 的 EVFILT_VNODE）。FSEvents 要等檔案關閉才通知（實測：開著一直
//! 附加寫入的檔案沒有通知，關閉之後才有），Codex 寫 rollout 時一直開著，對話頁就收不到新的內容。目錄裡新建
//! 的檔案照舊由 FSEvents 通知（follow.rs）；這裡只管頁面正在看的那幾個紀錄檔，一個檔案一個描述元
//! （O_EVTONLY：只為了收事件，不擋住卸載磁碟）。檔案被刪掉、改名後不再盯，重新出現時由 follow.rs 再加。

use std::{
    collections::HashMap,
    ffi::CString,
    os::unix::ffi::OsStrExt,
    path::{Path, PathBuf},
    ptr,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
};

/// 等事件時每隔多久醒來看一次要不要停（只有 FileWatch 被丟掉時才停）。
const WAKE: libc::timespec = libc::timespec {
    tv_sec: 0,
    tv_nsec: 500_000_000,
};

#[derive(Default)]
struct State {
    by_path: HashMap<PathBuf, libc::c_int>,
    by_fd: HashMap<libc::c_int, PathBuf>,
}

impl State {
    fn forget(&mut self, fd: libc::c_int) {
        if let Some(path) = self.by_fd.remove(&fd) {
            self.by_path.remove(&path);
        }
        // SAFETY：這個描述元是 add 開的，只在這裡關一次（從表上拿掉之後不會再用）。
        unsafe { libc::close(fd) };
    }
}

pub struct FileWatch {
    kq: libc::c_int,
    state: Arc<Mutex<State>>,
    stop: Arc<AtomicBool>,
}

impl FileWatch {
    /// 開一個 kqueue 與等事件的執行緒；檔案寫入、被刪掉或改名時，以當初加進來的路徑呼叫 `changed`。
    pub fn new(changed: impl Fn(&Path) + Send + 'static) -> std::io::Result<Self> {
        // SAFETY：沒有參數。
        let kq = unsafe { libc::kqueue() };
        if kq < 0 {
            return Err(std::io::Error::last_os_error());
        }
        let state = Arc::new(Mutex::new(State::default()));
        let stop = Arc::new(AtomicBool::new(false));
        let (shared, stopping) = (Arc::clone(&state), Arc::clone(&stop));
        std::thread::Builder::new()
            .name("tap-kqueue".into())
            .spawn(move || {
                // SAFETY：kevent 全是數字與指標，全零是合法的值。
                let mut events: [libc::kevent; 16] = unsafe { std::mem::zeroed() };
                while !stopping.load(Ordering::Relaxed) {
                    // SAFETY：events 有 16 格，系統最多寫 16 個。
                    let count =
                        unsafe { libc::kevent(kq, ptr::null(), 0, events.as_mut_ptr(), 16, &WAKE) };
                    if count < 0 {
                        if std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted
                        {
                            continue;
                        }
                        break;
                    }
                    for event in &events[..count as usize] {
                        let fd = event.ident as libc::c_int;
                        let gone = event.fflags
                            & (libc::NOTE_DELETE | libc::NOTE_RENAME | libc::NOTE_REVOKE)
                            != 0;
                        // 鎖只拿來查表：呼叫 changed 時不拿著（它會去拿 follow.rs 的鎖）。
                        let path = {
                            let mut state = shared.lock().unwrap();
                            let path = state.by_fd.get(&fd).cloned();
                            if gone && path.is_some() {
                                state.forget(fd);
                            }
                            path
                        };
                        if let Some(path) = path {
                            changed(&path);
                        }
                    }
                }
                // SAFETY：FileWatch 已經丟掉、不會再登記；kqueue 由這條執行緒最後關掉。
                unsafe { libc::close(kq) };
            })?;
        Ok(FileWatch { kq, state, stop })
    }

    /// 盯這個檔案（已經在盯、或檔案不存在時什麼都不做）。
    pub fn add(&self, path: &Path) {
        let mut state = self.state.lock().unwrap();
        if state.by_path.contains_key(path) {
            return;
        }
        let Ok(name) = CString::new(path.as_os_str().as_bytes()) else {
            return;
        };
        // SAFETY：以 NUL 結尾的路徑；只為了收事件而開。
        let fd = unsafe { libc::open(name.as_ptr(), libc::O_EVTONLY | libc::O_CLOEXEC) };
        if fd < 0 {
            return;
        }
        // SAFETY：kevent 全是數字與指標，全零是合法的值。
        let mut change: libc::kevent = unsafe { std::mem::zeroed() };
        change.ident = fd as libc::uintptr_t;
        change.filter = libc::EVFILT_VNODE;
        change.flags = libc::EV_ADD | libc::EV_CLEAR;
        change.fflags = libc::NOTE_WRITE
            | libc::NOTE_EXTEND
            | libc::NOTE_DELETE
            | libc::NOTE_RENAME
            | libc::NOTE_REVOKE;
        // SAFETY：登記一個事件，不收。
        let result = unsafe { libc::kevent(self.kq, &change, 1, ptr::null_mut(), 0, ptr::null()) };
        if result < 0 {
            // SAFETY：剛開的描述元，還沒放進表裡。
            unsafe { libc::close(fd) };
            return;
        }
        state.by_path.insert(path.to_path_buf(), fd);
        state.by_fd.insert(fd, path.to_path_buf());
    }

    /// 不再盯（關掉描述元，kqueue 自己會拿掉它的登記）。
    pub fn remove(&self, path: &Path) {
        let mut state = self.state.lock().unwrap();
        if let Some(fd) = state.by_path.get(path).copied() {
            state.forget(fd);
        }
    }
}

impl Drop for FileWatch {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        let mut state = self.state.lock().unwrap();
        for fd in state.by_fd.keys().copied().collect::<Vec<_>>() {
            state.forget(fd);
        }
        // kqueue 本身由執行緒醒來後（最多 WAKE）關掉；這裡關的話它可能還在等。
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{io::Write, sync::mpsc, time::Duration};

    #[test]
    fn writes_to_an_open_file_are_announced() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("rollout.jsonl");
        std::fs::write(&path, "{}\n").unwrap();
        let (sender, changes) = mpsc::channel();
        let watch = FileWatch::new(move |path| {
            let _ = sender.send(path.to_path_buf());
        })
        .unwrap();
        watch.add(&path);
        // 開著一直附加寫入（Codex 的寫法）：每寫一次都有通知，不必等關閉。
        let mut file = std::fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap();
        writeln!(file, "{{}}").unwrap();
        file.flush().unwrap();
        assert_eq!(
            changes.recv_timeout(Duration::from_secs(3)),
            Ok(path.clone())
        );
        // 不再盯之後沒有通知。
        watch.remove(&path);
        while changes.try_recv().is_ok() {}
        writeln!(file, "{{}}").unwrap();
        file.flush().unwrap();
        assert!(changes.recv_timeout(Duration::from_millis(500)).is_err());
        // 刪掉：通知一次，之後不再盯。
        watch.add(&path);
        std::fs::remove_file(&path).unwrap();
        assert_eq!(
            changes.recv_timeout(Duration::from_secs(3)),
            Ok(path.clone())
        );
        assert!(watch.state.lock().unwrap().by_path.is_empty());
        // 不存在的檔案加不進來。
        watch.add(&dir.path().join("missing.jsonl"));
        assert!(watch.state.lock().unwrap().by_path.is_empty());
    }
}
