//! 整合測試共用輔助模組：提供統一的測試後端啟動與收尾（`TestBackend`）及脫鉤收尾看守（`HolderReaper`）。
//!
//! 測試開出的會話保管程序（`tap-code-server --data-dir <dir> hold <id>`）刻意自成獨立行程群組（`process_group(0)`）
//! 以便後端重啟時不中斷 CLI。正常結束或 panic 展開堆疊時由 `Drop` 收尾；若測試執行檔因逾時、`SIGTERM` 或 `SIGKILL`
//! 被強制結束而未執行 `Drop`，脫鉤的 `HolderReaper` 看守程序會透過 stdin 管線 EOF 立即偵測，結束該資料目錄下的
//! `serve`、`hold` 及其所有子孫程序，並清除已登記的暫存目錄。
#![allow(dead_code)]

use serde_json::Value;
use std::collections::{HashMap, HashSet};
use std::io::{BufRead, BufReader, Write};
use std::path::{Component, Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::Mutex;
use std::time::{Duration, Instant};

pub const SERVER: &str = env!("CARGO_BIN_EXE_tap-code-server");

pub type WsSocket =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

/// 讀到某一種且符合條件的文字 JSON 訊息為止；以單一整體 30 秒截止時間（`timeout_at`）限制，
/// 避免後端每 2 秒推送的 WebSocket Ping 不斷重設單次接收逾時而造成測試永久卡死。
pub async fn until_match(
    socket: &mut WsSocket,
    kind: &str,
    mut want: impl FnMut(&Value) -> bool,
) -> Value {
    use futures_util::StreamExt;
    use tokio_tungstenite::tungstenite::Message;

    let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
    let mut seen: Vec<Value> = Vec::new();
    loop {
        let message = tokio::time::timeout_at(deadline, socket.next())
            .await
            .unwrap_or_else(|_| panic!("等候 {kind} 超时（最近收到：{seen:?}）"))
            .expect("连接已关闭")
            .unwrap();
        if let Message::Text(text) = message {
            let message: Value = serde_json::from_str(text.as_str()).unwrap();
            if message["type"] == kind && want(&message) {
                return message;
            }
            if seen.len() >= 8 {
                seen.remove(0);
            }
            seen.push(message);
        }
    }
}

/// 讀到符合條件的文字 JSON 訊息為止（可同時觀察多種訊息類型），傳回期間收到的全部文字 JSON；
/// 同樣以單一整體 30 秒截止時間限制，不受 WebSocket Ping 重設。
pub async fn until_json(
    socket: &mut WsSocket,
    label: &str,
    mut done: impl FnMut(&Value) -> bool,
) -> Vec<Value> {
    use futures_util::StreamExt;
    use tokio_tungstenite::tungstenite::Message;

    let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
    let mut out = Vec::new();
    loop {
        let message = tokio::time::timeout_at(deadline, socket.next())
            .await
            .unwrap_or_else(|_| panic!("等候 {label} 超时，已收到：{out:?}"))
            .expect("连接已关闭")
            .unwrap();
        let Message::Text(text) = message else {
            continue;
        };
        let value: Value = serde_json::from_str(text.as_str()).unwrap();
        let stop = done(&value);
        out.push(value);
        if stop {
            return out;
        }
    }
}

/// 檢查路徑是否為可安全交由看守於異常結束時刪除的暫存目錄：
/// 必須為絕對路徑、不含 `.`／`..` 或換行、嚴格位於 `temp_root` 之下、第一層目錄名以 `.tmp` 開頭、
/// 相對路徑各段不含萬用字元（`*`、`?`、`[`），且 `temp_root` 以下已存在的每一段皆不得為符號連結。
pub fn is_safe_reaper_dir(path: &Path, temp_root: &Path) -> bool {
    if !path.is_absolute() || !temp_root.is_absolute() || temp_root == Path::new("/") {
        return false;
    }
    let Some(raw) = path.to_str() else {
        return false;
    };
    if raw.contains('\n')
        || raw.contains('\r')
        || raw.split('/').any(|seg| seg == "." || seg == "..")
    {
        return false;
    }
    if path
        .components()
        .any(|c| matches!(c, Component::CurDir | Component::ParentDir))
    {
        return false;
    }
    let Ok(rel) = path.strip_prefix(temp_root) else {
        return false;
    };
    let mut segments = rel.components();
    let Some(Component::Normal(first)) = segments.next() else {
        return false;
    };
    let Some(first_str) = first.to_str() else {
        return false;
    };
    if !first_str.starts_with(".tmp") || first_str.contains(['*', '?', '[']) {
        return false;
    }
    let mut cur = temp_root.to_path_buf();
    cur.push(first);
    if std::fs::symlink_metadata(&cur)
        .map(|meta| meta.file_type().is_symlink())
        .unwrap_or(false)
    {
        return false;
    }
    for comp in segments {
        let Component::Normal(seg) = comp else {
            return false;
        };
        let Some(seg_str) = seg.to_str() else {
            return false;
        };
        if seg_str.contains(['*', '?', '[']) {
            return false;
        }
        cur.push(seg);
        if std::fs::symlink_metadata(&cur)
            .map(|meta| meta.file_type().is_symlink())
            .unwrap_or(false)
        {
            return false;
        }
    }
    true
}

#[cfg(unix)]
pub const REAPER_SCRIPT: &str = r#"
set -f
dirs=""
if [ "${REAPER_RM_DATA_DIR:-1}" = "1" ] && [ -n "${REAPER_DATA_DIR:-}" ]; then
  dirs="$REAPER_DATA_DIR"
fi
while IFS= read -r line; do
  case "$line" in
    ok) exit 0 ;;
    watch\ *)
      extra=${line#watch }
      if [ -n "$extra" ]; then
        dirs="$dirs
$extra"
      fi
      ;;
  esac
done

self_pid=$$
scan_pids() {
  [ -n "${REAPER_DATA_DIR:-}" ] || return 0
  ps -eww -o pid=,ppid=,args= | REAPER_SELF_PID="$self_pid" awk '
    BEGIN {
      dir = ENVIRON["REAPER_DATA_DIR"]
      self_pid = ENVIRON["REAPER_SELF_PID"] + 0
      sq = sprintf("%c", 39)
      p_arg = "--data-dir " dir " "
      p_quoted = "--data-dir " sq dir sq
    }
    {
      pid = $1 + 0
      ppid = $2 + 0
      sub(/^[[:space:]]*[0-9]+[[:space:]]+[0-9]+[[:space:]]+/, "")
      if (pid <= 1 || pid == self_pid || ppid == self_pid) next
      parent[pid] = ppid
      all[pid] = 1
      if (index($0, p_arg) > 0 || index($0, p_quoted) > 0) {
        match_pid[pid] = 1
      }
    }
    END {
      changed = 1
      while (changed) {
        changed = 0
        for (p in all) {
          if (!(p in match_pid) && (parent[p] in match_pid)) {
            match_pid[p] = 1
            changed = 1
          }
        }
      }
      for (p in match_pid) print p
    }
  '
}

pid_token() {
  if [ -d /proc ]; then
    [ -r "/proc/$1/stat" ] || return 0
    awk '{ sub(/^.*\) /, ""); if ($1 != "Z") print $20 }' "/proc/$1/stat" 2>/dev/null
  else
    ps -o lstart= -p "$1" 2>/dev/null | tr -s ' '
  fi
}

add_tracked() {
  p="$1"
  case "
$tracked
" in
    *"
$p|"*) return 0 ;;
  esac
  tok=$(pid_token "$p")
  [ -n "$tok" ] || return 0
  tracked="$tracked
$p|$tok"
  kill -TERM "$p" 2>/dev/null || true
}

reap_round() {
  tracked=""
  for p in $(scan_pids); do
    add_tracked "$p"
  done
  [ -n "$tracked" ] || return 0
  i=0
  while [ "$i" -lt 20 ]; do
    for p in $(scan_pids); do
      add_tracked "$p"
    done
    next_tracked=""
    old_ifs="$IFS"
    IFS='
'
    for entry in $tracked; do
      [ -n "$entry" ] || continue
      p=${entry%%|*}
      orig=${entry#*|}
      cur=$(pid_token "$p")
      if [ -n "$cur" ] && [ "$cur" = "$orig" ]; then
        next_tracked="$next_tracked
$entry"
      fi
    done
    IFS="$old_ifs"
    tracked="$next_tracked"
    [ -n "$tracked" ] || return 0
    sleep 0.1 2>/dev/null || sleep 1
    i=$((i + 1))
  done
  # 升級 SIGKILL：對所有首次掃描以來仍存活且啟動時間相同的 PID（含父行程結束後成孤兒的子孫）送出 SIGKILL，
  # 既不放過忽略 TERM/HUP 的孤兒，也避免 PID 重用誤殺。
  for p in $(scan_pids); do
    add_tracked "$p"
  done
  old_ifs="$IFS"
  IFS='
'
  for entry in $tracked; do
    [ -n "$entry" ] || continue
    p=${entry%%|*}
    orig=${entry#*|}
    cur=$(pid_token "$p")
    if [ -n "$cur" ] && [ "$cur" = "$orig" ]; then
      kill -KILL "$p" 2>/dev/null || true
    fi
  done
  IFS="$old_ifs"
  i=0
  while [ "$i" -lt 10 ]; do
    still=0
    old_ifs="$IFS"
    IFS='
'
    for entry in $tracked; do
      [ -n "$entry" ] || continue
      p=${entry%%|*}
      orig=${entry#*|}
      cur=$(pid_token "$p")
      if [ -n "$cur" ] && [ "$cur" = "$orig" ]; then
        still=1
        break
      fi
    done
    IFS="$old_ifs"
    [ "$still" = "0" ] && break
    sleep 0.1 2>/dev/null || sleep 1
    i=$((i + 1))
  done
}

remove_dirs() {
  temp_root="${REAPER_TEMP_ROOT%/}"
  [ -n "$temp_root" ] && [ "$temp_root" != "/" ] || return 0
  old_ifs="$IFS"
  IFS='
'
  for d in $dirs; do
    [ -n "$d" ] || continue
    case "$d" in
      "$temp_root"/.tmp*) ;;
      *) continue ;;
    esac
    case "$d" in
      */.|*/..|*/./*|*/../*) continue ;;
    esac
    rel=${d#"$temp_root"/}
    case "$rel" in
      *\**|*\?*|*\[*) continue ;;
    esac
    cur="$temp_root"
    bad_link=0
    IFS='/'
    for seg in $rel; do
      [ -n "$seg" ] || continue
      cur="$cur/$seg"
      if [ -L "$cur" ]; then
        bad_link=1
        break
      fi
    done
    IFS='
'
    [ "$bad_link" = "1" ] && continue
    rm -rf -- "$d" 2>/dev/null || true
  done
  IFS="$old_ifs"
}

reap_round
remove_dirs
# 處理強制結束當下正在啟動中（剛 fork 尚未 exec 或正寫入資料目錄）的程序事後重建目錄的情況：
# 短暫複檢一次，確認無新出現行程與殘留目錄。
if [ -n "${REAPER_DATA_DIR:-}" ]; then
  sleep 0.3 2>/dev/null || sleep 1
  reap_round
  remove_dirs
fi
exit 0
"#;

/// 脫鉤收尾看守守衛：平時阻塞於 stdin 管線等待，不影響測試中途停開後端與保管程序交接；
/// 正常 `Drop` 時主動收掉殘留保管程序並送出 `ok` 結束看守；若測試程序被 `SIGKILL`／`SIGTERM` 強制結束，
/// 核心關閉管線寫端後看守程序立即接手清理保管程序、子孫程序與暫存目錄。
pub struct HolderReaper {
    data_dir: PathBuf,
    temp_root: PathBuf,
    stdin: Mutex<Option<ChildStdin>>,
    child: Option<Child>,
}

impl HolderReaper {
    pub fn new(data_dir: impl AsRef<Path>) -> Self {
        Self::new_in_temp_root(data_dir, std::env::temp_dir())
    }

    /// 指定允許看守刪除暫存目錄的根目錄（預設為 `std::env::temp_dir()`；供隔離測試使用）。
    pub fn new_in_temp_root(data_dir: impl AsRef<Path>, temp_root: impl AsRef<Path>) -> Self {
        let data_dir = data_dir.as_ref().to_path_buf();
        let temp_root = temp_root.as_ref().to_path_buf();
        let rm_data_dir = if is_safe_reaper_dir(&data_dir, &temp_root) {
            "1"
        } else {
            "0"
        };
        #[cfg(unix)]
        let (stdin, child) = {
            use std::os::unix::process::CommandExt;
            let mut cmd = Command::new("/bin/sh");
            cmd.args(["-c", REAPER_SCRIPT, "tap-code-test-reaper"])
                // 透過環境變數而非命令列參數傳遞 data_dir，避免其他測試的 pgrep -f 誤判看守程序本身。
                .env("REAPER_DATA_DIR", &data_dir)
                .env("REAPER_TEMP_ROOT", &temp_root)
                .env("REAPER_RM_DATA_DIR", rm_data_dir)
                .stdin(Stdio::piped())
                .stdout(Stdio::null())
                .stderr(Stdio::null());
            // SAFETY: setsid 屬 async-signal-safe，讓看守程序脫離測試行程群組，
            // 即使測試遭 SIGKILL 或整個行程群組被結束也能存活完成清理。
            unsafe {
                cmd.pre_exec(|| {
                    if libc::setsid() == -1 {
                        return Err(std::io::Error::last_os_error());
                    }
                    Ok(())
                });
            }
            match cmd.spawn() {
                Ok(mut child) => (child.stdin.take(), Some(child)),
                Err(_) => (None, None),
            }
        };
        #[cfg(not(unix))]
        let (stdin, child) = (None, None);
        Self {
            data_dir,
            temp_root,
            stdin: Mutex::new(stdin),
            child,
        }
    }

    /// 額外登記測試過程中建立的暫存目錄（如假 CLI 工具或工作區），
    /// 測試遭強制結束時一併刪除；正常結束則照舊由各自的 `TempDir` 清除。
    /// 僅接受通過 `is_safe_reaper_dir` 檢查的路徑，其餘一律略過。
    pub fn watch_dir(&self, dir: impl AsRef<Path>) {
        let dir = dir.as_ref();
        if !is_safe_reaper_dir(dir, &self.temp_root) {
            return;
        }
        let Some(path) = dir.to_str() else {
            return;
        };
        if let Ok(mut guard) = self.stdin.lock() {
            if let Some(stdin) = guard.as_mut() {
                let _ = writeln!(stdin, "watch {path}");
                let _ = stdin.flush();
            }
        }
    }

    /// 立即結束該資料目錄下殘留的 `hold`／`serve` 與其所有子孫程序。
    pub fn reap_now(&self) {
        reap_data_dir(&self.data_dir);
    }
}

impl Drop for HolderReaper {
    fn drop(&mut self) {
        reap_data_dir(&self.data_dir);
        if let Some(mut stdin) = self.stdin.lock().ok().and_then(|mut g| g.take()) {
            let _ = stdin.write_all(b"ok\n");
            let _ = stdin.flush();
        }
        if let Some(mut child) = self.child.take() {
            let deadline = Instant::now() + Duration::from_secs(2);
            loop {
                match child.try_wait() {
                    Ok(Some(_)) => break,
                    Ok(None) if Instant::now() < deadline => {
                        std::thread::sleep(Duration::from_millis(10));
                    }
                    _ => {
                        let _ = child.kill();
                        let _ = child.wait();
                        break;
                    }
                }
            }
        }
    }
}

/// 掃描與 `data_dir` 對應的 `serve`／`hold` 程序（含所有子孫 PID）。
#[cfg(unix)]
pub fn find_target_pids(data_dir: &Path) -> Vec<i32> {
    let Some(dir) = data_dir.to_str() else {
        return Vec::new();
    };
    let Ok(output) = Command::new("ps")
        .args(["-eww", "-o", "pid=,ppid=,args="])
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .output()
    else {
        return Vec::new();
    };
    let self_pid = std::process::id() as i32;
    let p_arg = format!("--data-dir {dir} ");
    let p_quoted = format!("--data-dir '{dir}'");

    let mut parents: HashMap<i32, i32> = HashMap::new();
    let mut matched: HashSet<i32> = HashSet::new();

    for line in String::from_utf8_lossy(&output.stdout).lines() {
        let trimmed = line.trim_start();
        let mut parts = trimmed.split_whitespace();
        let (Some(pid_s), Some(ppid_s)) = (parts.next(), parts.next()) else {
            continue;
        };
        let (Ok(pid), Ok(ppid)) = (pid_s.parse::<i32>(), ppid_s.parse::<i32>()) else {
            continue;
        };
        if pid <= 1 || pid == self_pid {
            continue;
        }
        parents.insert(pid, ppid);
        if line.contains(&p_arg) || line.contains(&p_quoted) {
            matched.insert(pid);
        }
    }

    if matched.is_empty() {
        return Vec::new();
    }

    let mut changed = true;
    while changed {
        changed = false;
        for (&pid, &ppid) in &parents {
            if !matched.contains(&pid) && matched.contains(&ppid) {
                matched.insert(pid);
                changed = true;
            }
        }
    }

    let mut pids: Vec<i32> = matched.into_iter().collect();
    pids.sort_unstable();
    pids
}

#[cfg(unix)]
pub fn pid_alive(pid: i32) -> bool {
    if pid <= 1 {
        return false;
    }
    // SAFETY: kill(pid, 0) 僅查詢行程是否存在，不送訊號也不碰記憶體。
    let rc = unsafe { libc::kill(pid, 0) };
    if rc == 0 {
        return true;
    }
    std::io::Error::last_os_error().raw_os_error() == Some(libc::EPERM)
}

/// 讀取行程的啟動身分標記（Linux 取 `/proc/<pid>/stat` 第 22 欄 `starttime` 且排除殭屍 `Z`；
/// 其他 Unix 退回 `ps -o lstart=`），用來比對 PID 是否仍為同一行程而未被重用。
#[cfg(target_os = "linux")]
fn pid_start_token(pid: i32) -> Option<String> {
    if pid <= 1 {
        return None;
    }
    let text = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    let rest = text.rsplit_once(") ")?.1;
    let mut fields = rest.split_whitespace();
    let state = fields.next()?;
    if state == "Z" {
        return None;
    }
    fields.nth(18).map(str::to_string)
}

#[cfg(all(unix, not(target_os = "linux")))]
fn pid_start_token(pid: i32) -> Option<String> {
    if pid <= 1 {
        return None;
    }
    let output = Command::new("ps")
        .args(["-o", "lstart=", "-p", &pid.to_string()])
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let token: String = String::from_utf8_lossy(&output.stdout)
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    (!token.is_empty()).then_some(token)
}

/// 精準結束 `data_dir` 相關的所有 `hold`／`serve`／`token` 與子孫程序：
/// 首次掃描時記下每個 PID 與其啟動時間並送 `SIGTERM`，輪詢最多 2 秒；
/// 即使父行程先結束使忽略 `SIGTERM`/`SIGHUP` 的子孫成為孤兒，只要 PID 仍在且啟動時間相同，
/// 滿 2 秒即升級 `SIGKILL`，同時避免 2 秒內 PID 重用誤殺。
#[cfg(unix)]
pub fn reap_data_dir(data_dir: &Path) {
    let mut tracked: HashMap<i32, String> = HashMap::new();
    let track_and_term = |tracked: &mut HashMap<i32, String>, pid: i32| {
        if tracked.contains_key(&pid) {
            return;
        }
        let Some(token) = pid_start_token(pid) else {
            return;
        };
        tracked.insert(pid, token);
        // SAFETY: 僅對掃描命中的本測試目標行程送訊號。
        unsafe {
            let _ = libc::kill(pid, libc::SIGTERM);
        }
    };

    for pid in find_target_pids(data_dir) {
        track_and_term(&mut tracked, pid);
    }
    if tracked.is_empty() {
        return;
    }

    let deadline = Instant::now() + Duration::from_secs(2);
    while Instant::now() < deadline {
        for pid in find_target_pids(data_dir) {
            track_and_term(&mut tracked, pid);
        }
        tracked.retain(|&pid, orig| pid_start_token(pid).as_deref() == Some(orig.as_str()));
        if tracked.is_empty() {
            return;
        }
        std::thread::sleep(Duration::from_millis(50));
    }

    for pid in find_target_pids(data_dir) {
        track_and_term(&mut tracked, pid);
    }
    for (&pid, orig) in &tracked {
        if pid_start_token(pid).as_deref() == Some(orig.as_str()) {
            unsafe {
                let _ = libc::kill(pid, libc::SIGKILL);
            }
        }
    }
    let kill_deadline = Instant::now() + Duration::from_secs(1);
    while Instant::now() < kill_deadline {
        tracked.retain(|&pid, orig| pid_start_token(pid).as_deref() == Some(orig.as_str()));
        if tracked.is_empty() {
            break;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
}

#[cfg(not(unix))]
pub fn reap_data_dir(_data_dir: &Path) {}

/// 測試用後端共用封裝：管理暫存資料目錄、訪問憑據、子行程啟停與脫鉤收尾看守。
/// 欄位宣告順序確保 `Drop` 時先停掉後端，再由 `reaper` 收尾並關閉看守，最後刪除 `data` 暫存目錄。
pub struct TestBackend {
    pub child: Option<Child>,
    pub address: String,
    pub token: String,
    reaper: HolderReaper,
    pub data: tempfile::TempDir,
}

impl TestBackend {
    /// 以預設設定建立資料目錄、產生一把訪問憑據並啟動後端。
    pub fn start() -> Self {
        Self::start_with(|_, _| {})
    }

    /// 允許呼叫端自訂啟動命令（環境變數、額外參數等），同時自動掛上 `HolderReaper`。
    pub fn start_with(configure: impl FnMut(&mut Command, &Path)) -> Self {
        Self::start_watching_with(&[], configure)
    }

    /// 與 `start_with` 相同，但在建立憑據與啟動後端之前就先登記額外暫存目錄給看守，
    /// 避免在後端啟動中途遭到 `SIGKILL` 時遺留尚未登記的暫存目錄（如 `home`、`bin`）。
    pub fn start_watching_with(
        extra_dirs: &[&Path],
        mut configure: impl FnMut(&mut Command, &Path),
    ) -> Self {
        let data = tempfile::tempdir().unwrap();
        let reaper = HolderReaper::new(data.path());
        for dir in extra_dirs {
            reaper.watch_dir(dir);
        }
        let token = create_token_for(data.path());
        let mut backend = Self {
            child: None,
            address: String::new(),
            token,
            reaper,
            data,
        };
        backend.restart_with(&mut configure);
        backend
    }

    /// 同一資料目錄再產生一把訪問憑據（供多裝置測試使用）。
    pub fn create_token(&self) -> String {
        create_token_for(self.data.path())
    }

    /// 啟動（或重啟）後端並等到印出監聽位址（接回既有保管程序之後才印出）。
    pub fn restart_with(&mut self, mut configure: impl FnMut(&mut Command, &Path)) {
        self.stop();
        let dir = self.data.path().to_str().unwrap().to_string();
        let mut command = Command::new(SERVER);
        command
            .env("TAP_CODE_PRICES_AUTO_SYNC", "0")
            .args(["--data-dir", &dir, "serve", "--listen", "127.0.0.1:0"])
            .env_remove("TAP_CODE_SESSION")
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        configure(&mut command, self.data.path());
        self.child = Some(command.spawn().unwrap());
        self.address = listening_address(self.child.as_mut().unwrap());
    }

    /// 僅停掉後端行程（保管程序照常存活，可供重啟測試接回）。
    pub fn stop(&mut self) {
        if let Some(mut child) = self.child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }

    /// 登記額外的暫存目錄給看守程序，測試遭強制結束時一併清除。
    pub fn watch_dir(&self, dir: impl AsRef<Path>) {
        self.reaper.watch_dir(dir);
    }

    pub fn data_dir(&self) -> &Path {
        self.data.path()
    }

    pub fn url(&self) -> String {
        format!("http://{}/", self.address)
    }

    pub fn api(&self, path: &str) -> String {
        format!("http://{}/api/v1{path}", self.address)
    }
}

impl Drop for TestBackend {
    fn drop(&mut self) {
        self.stop();
    }
}

pub fn create_token_for(data_dir: &Path) -> String {
    let dir = data_dir.to_str().unwrap();
    let created = Command::new(SERVER)
        .args(["--data-dir", dir, "token", "create"])
        .output()
        .unwrap();
    let token: Value = serde_json::from_slice(&created.stdout).unwrap();
    token["token"].as_str().unwrap().to_string()
}

/// 從已監聽的子程序取得核心配置的隨機埠，不先探測再釋放埠。
pub fn listening_address(child: &mut Child) -> String {
    let stdout = child.stdout.take().unwrap();
    let mut lines = BufReader::new(stdout).lines();
    let address = loop {
        let line = lines.next().expect("server exited").unwrap();
        if let Some(at) = line.find("http://127.0.0.1:") {
            break line[at + "http://".len()..].trim().to_string();
        }
    };
    // 之後印出的行在背景讀掉，避免 stdout 管線滿而卡住後端。
    std::thread::spawn(move || lines.for_each(drop));
    address
}
