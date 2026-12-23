//! cgroup v2 與 systemd 的暫時 scope：把一組程序放進有記憶體上限的群組（團隊成員的會話）。
//!
//! 只經 systemd 開 scope、改 slice 的屬性，不直接寫 cgroupfs：服務單元沒有 `Delegate=yes` 時，不能在自己
//! 的群組啟用記憶體控制器。讀數直接讀 `/sys/fs/cgroup` 下的小檔（`memory.events`、
//! `memory.current` 等，每個都有大小上限）；單元在哪個群組問 `systemctl show -p ControlGroup`。
//!
//! 只依賴 std 與 libc（`scripts/check-macos.sh` 會把整個 `system/` 單獨編成 macOS 版檢查）。Linux 以外、
//! 沒有 systemd、不是 cgroup v2 時回「不支援」，用到的功能照舊不加上限。

use std::{
    collections::HashMap,
    ffi::OsString,
    fmt, io,
    path::{Path, PathBuf},
    sync::{LazyLock, Mutex},
    time::{Duration, Instant},
};

/// 開 scope 的程式；放在命令前面：`systemd-run <scope_args…> <程式> <參數…>`。
pub const SYSTEMD_RUN: &str = "systemd-run";

/// 問哪一個 systemd：root 用系統的，其他使用者用自己的使用者管理器（`--user`），跟
/// `scripts/tap-code.sh` 選服務的方式一樣。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Manager {
    System,
    User,
}

impl Manager {
    fn flag(self) -> Option<&'static str> {
        match self {
            Self::System => None,
            Self::User => Some("--user"),
        }
    }
}

/// scope 裡有程序被核心因超過上限結束時，systemd 怎麼處理整個 scope。成員會話一定要 `Continue`：
/// scope 預設是 `Stop`，子程序被結束後連 CLI 一起停掉（附錄 E1、E2）。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OomPolicy {
    Continue,
    Stop,
    Kill,
}

impl OomPolicy {
    fn as_str(self) -> &'static str {
        match self {
            Self::Continue => "continue",
            Self::Stop => "stop",
            Self::Kill => "kill",
        }
    }
}

/// 為什麼不能用核心的記憶體上限。`message` 是給頁面看的簡體中文。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Unsupported {
    /// 不是 Linux。
    Platform,
    /// 沒有以 systemd 開機（容器、其他 init），或找不到 systemd-run。
    NoSystemd,
    /// 不是 cgroup v2，或根群組沒有記憶體控制器。
    NoMemoryController,
    /// 試開 scope 失敗：權限不夠、使用者管理器沒在跑、systemd 太舊不認得某個屬性。
    ProbeFailed(String),
    /// scope 開得起來，但上限沒有生效：使用者管理器沒有拿到記憶體控制器的委派。
    NotEnforced,
}

impl Unsupported {
    pub fn message(&self) -> String {
        match self {
            Self::Platform => "本机系统不支持内核级内存上限".to_string(),
            Self::NoSystemd => "未检测到 systemd，无法创建带内存上限的进程组".to_string(),
            Self::NoMemoryController => "本机未启用 cgroup v2 的内存控制器".to_string(),
            Self::ProbeFailed(detail) => format!("无法创建带内存上限的进程组：{detail}"),
            Self::NotEnforced => {
                "进程组的内存上限未生效：用户服务未获得内存控制器的委派".to_string()
            }
        }
    }
}

impl fmt::Display for Unsupported {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message())
    }
}

impl std::error::Error for Unsupported {}

/// 要開的 scope。名稱照 `unit_name` 產生；`slice` 裡的 `-` 代表上下層（`tapcode-members.slice` 在
/// `tapcode.slice` 底下）。
#[derive(Clone, Copy, Debug)]
pub struct Scope<'a> {
    pub unit: &'a str,
    pub slice: Option<&'a str>,
    /// `memory.max`（位元組）；`None` 不設。
    pub memory_max: Option<u64>,
    /// `memory.swap.max`（位元組）；`None` 不設，成員會話設 0（不准用置換空間）。
    pub swap_max: Option<u64>,
    pub oom: OomPolicy,
}

/// 單元名稱不合規定（只收英數字、`_`、`.`、`-`，英數字開頭，照種類結尾，最長 255 字）。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct InvalidUnit(pub String);

impl fmt::Display for InvalidUnit {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "单元名称无效：{}", self.0)
    }
}

impl std::error::Error for InvalidUnit {}

impl From<InvalidUnit> for io::Error {
    fn from(error: InvalidUnit) -> Self {
        io::Error::new(io::ErrorKind::InvalidInput, error)
    }
}

const UNIT_SUFFIXES: [&str; 3] = [".scope", ".slice", ".service"];

/// 檢查單元名稱：只收自己產生的那種簡單名稱，不收 systemd 的跳脫寫法與範本（`@`）。
pub fn valid_unit(name: &str) -> bool {
    let Some(stem) = UNIT_SUFFIXES
        .iter()
        .find_map(|suffix| name.strip_suffix(suffix))
    else {
        return false;
    };
    name.len() <= 255
        && stem.starts_with(|c: char| c.is_ascii_alphanumeric())
        && stem
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '.' | '-'))
}

/// 把幾段（前綴、會話 ID、序號）接成單元名稱：每段裡英數字、`_`、`.`、`-` 以外的字換成 `_`，段與段之間
/// 用 `-`。`suffix` 是 `.scope`、`.slice` 或 `.service`。slice 名稱裡的 `-` 代表上下層，組 slice 名稱時
/// 要留意各段本身帶的 `-`。
pub fn unit_name(parts: &[&str], suffix: &str) -> String {
    let stem = parts
        .iter()
        .map(|part| {
            part.chars()
                .map(|c| {
                    if c.is_ascii_alphanumeric() || matches!(c, '_' | '.' | '-') {
                        c
                    } else {
                        '_'
                    }
                })
                .collect::<String>()
        })
        .collect::<Vec<_>>()
        .join("-");
    format!("{stem}{suffix}")
}

/// slice 的各層上層，由近到遠：`tapcode-test-p1.slice` → `tapcode-test.slice`、`tapcode.slice`。開一個
/// slice 時 systemd 會一併開好這些上層，收的時候要照這個順序收空的（不要收不空的）。
pub fn parent_slices(slice: &str) -> Vec<String> {
    let mut stem = slice.strip_suffix(".slice").unwrap_or(slice);
    let mut parents = Vec::new();
    while let Some(end) = stem.rfind('-') {
        stem = &stem[..end];
        if stem.is_empty() {
            break;
        }
        parents.push(format!("{stem}.slice"));
    }
    parents
}

fn require_unit(name: &str, suffix: &str) -> Result<(), InvalidUnit> {
    if name.ends_with(suffix) && valid_unit(name) {
        Ok(())
    } else {
        Err(InvalidUnit(name.to_string()))
    }
}

/// `systemd-run` 在程式之前的參數（含最後的 `--`）。用 `--scope`：systemd-run 原地 `exec` 進程式，PID、
/// 標準輸入輸出與環境變數都照舊（附錄 E5、E12），也不展開命令列裡的 `$`（服務模式會）。
pub fn scope_args(manager: Manager, scope: &Scope<'_>) -> Result<Vec<OsString>, InvalidUnit> {
    require_unit(scope.unit, ".scope")?;
    if let Some(slice) = scope.slice {
        require_unit(slice, ".slice")?;
    }
    let mut args: Vec<OsString> = Vec::new();
    if let Some(flag) = manager.flag() {
        args.push(flag.into());
    }
    args.extend(["--scope", "--quiet", "--collect"].map(OsString::from));
    args.push(format!("--unit={}", scope.unit).into());
    if let Some(slice) = scope.slice {
        args.push(format!("--slice={slice}").into());
    }
    let mut property = |value: String| {
        args.push("-p".into());
        args.push(value.into());
    };
    if let Some(max) = scope.memory_max {
        property(format!("MemoryMax={max}"));
    }
    if let Some(max) = scope.swap_max {
        property(format!("MemorySwapMax={max}"));
    }
    property(format!("OOMPolicy={}", scope.oom.as_str()));
    args.push("--".into());
    Ok(args)
}

/// 呼叫 `systemd-run`、`systemctl` 時要另外帶的環境變數：使用者管理器要 `XDG_RUNTIME_DIR` 才找得到
/// （沒有工作階段匯流排時走它底下的 `systemd/private`，附錄 E7）。
pub fn manager_env(manager: Manager) -> Vec<(OsString, OsString)> {
    imp::manager_env(manager)
}

/// `memory.events` 的計數（只增不減）。
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MemoryEvents {
    pub low: u64,
    pub high: u64,
    /// 用量碰到 `memory.max` 的次數。
    pub max: u64,
    pub oom: u64,
    /// 核心因超過上限結束的程序數。
    pub oom_kill: u64,
    pub oom_group_kill: u64,
}

/// 解析 `memory.events`；不認得的鍵略過（新核心會加），缺 `oom_kill` 或數字壞掉時回 `None`。
pub fn parse_memory_events(text: &str) -> Option<MemoryEvents> {
    let mut events = MemoryEvents::default();
    let mut saw_kill = false;
    for line in text.lines() {
        let line = line.trim();
        if line.is_empty() {
            continue;
        }
        let (key, value) = line.split_once(' ')?;
        let value: u64 = value.trim().parse().ok()?;
        match key {
            "low" => events.low = value,
            "high" => events.high = value,
            "max" => events.max = value,
            "oom" => events.oom = value,
            "oom_kill" => {
                events.oom_kill = value;
                saw_kill = true;
            }
            "oom_group_kill" => events.oom_group_kill = value,
            _ => {}
        }
    }
    saw_kill.then_some(events)
}

/// 解析 `memory.max` 這類上限：`max` 是沒有上限（`Some(None)`），數字是位元組，其他回 `None`。
pub fn parse_limit(text: &str) -> Option<Option<u64>> {
    match text.trim() {
        "max" => Some(None),
        value => value.parse().ok().map(Some),
    }
}

/// `systemctl show -p ControlGroup --value` 的結果換成 `/sys/fs/cgroup` 底下的路徑；空的（單元不在）回
/// `None`。只收絕對路徑、不收 `..`，讀出來的路徑一定在 `/sys/fs/cgroup` 底下。
pub fn parse_control_group(value: &str) -> Option<PathBuf> {
    let value = value.trim();
    if !value.starts_with('/')
        || value.contains('\0')
        || value.split('/').any(|part| part == "." || part == "..")
    {
        return None;
    }
    Some(Path::new("/sys/fs/cgroup").join(value.trim_start_matches('/')))
}

/// 一個群組這一刻的記憶體。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Memory {
    pub current: u64,
    /// `None` 是沒有上限。
    pub max: Option<u64>,
    /// 沒有置換空間的計帳（核心沒開）時讀不到，也是 `None`。
    pub swap_max: Option<u64>,
    /// 從群組建立以來的最高用量（`memory.peak`，核心 5.19 起才有）。
    pub peak: Option<u64>,
    /// 包含整個子樹的累計事件（`memory.events`）。
    pub events: MemoryEvents,
    /// 僅此群組本身觸發的事件（`memory.events.local`，不含子群組累計）；讀不到時為 `None`。
    pub local_events: Option<MemoryEvents>,
}

/// 讀一個群組目錄（`control_group` 回的路徑）的記憶體讀數。每個檔都很小，可以每幾秒讀一次。
pub fn read_memory(dir: &Path) -> io::Result<Memory> {
    imp::read_memory(dir)
}

/// 試開一個 64 MB 上限的 scope，在裡面讀自己的 `memory.max`，確認上限真的生效。後端啟動時做一次，
/// 結果放進能力清單；開成員會話時 `systemd-run` 仍失敗的話照舊不包。
pub fn probe() -> Result<Manager, Unsupported> {
    imp::probe()
}

/// 解析 `systemctl show -p MainPID -p Transient` 的輸出，回傳 `(main_pid, transient)`。
pub fn parse_service_info(text: &str) -> (Option<u32>, Option<bool>) {
    let mut main_pid = None;
    let mut transient = None;
    for line in text.lines() {
        let line = line.trim();
        if let Some(value) = line.strip_prefix("MainPID=") {
            main_pid = value.trim().parse::<u32>().ok().filter(|pid| *pid > 0);
        } else if let Some(value) = line.strip_prefix("Transient=") {
            transient = match value.trim() {
                "yes" => Some(true),
                "no" => Some(false),
                _ => None,
            };
        }
    }
    (main_pid, transient)
}

/// 查詢 `.service` 單元的主程序 PID 與是否為臨時單元（`systemd-run` 建出的臨時服務為 `Transient=yes`）。
pub fn service_info(manager: Manager, unit: &str) -> io::Result<(Option<u32>, Option<bool>)> {
    require_unit(unit, ".service")?;
    let text = imp::systemctl(manager, &["show", "-p", "MainPID", "-p", "Transient", unit])?;
    Ok(parse_service_info(&text))
}

/// 解析 `systemctl show -p CPUWeight --value` 的輸出；未設（`[not set]`）或超出 cgroup v2 範圍（1..=10000）時回 `None`。
pub fn parse_cpu_weight(text: &str) -> Option<u64> {
    text.trim()
        .parse::<u64>()
        .ok()
        .filter(|weight| (1..=10_000).contains(weight))
}

/// 查詢單元目前設定的 `CPUWeight`；未設定時回 `Ok(None)`。
pub fn unit_cpu_weight(manager: Manager, unit: &str) -> io::Result<Option<u64>> {
    if !valid_unit(unit) {
        return Err(InvalidUnit(unit.to_string()).into());
    }
    let text = imp::systemctl(manager, &["show", "-p", "CPUWeight", "--value", unit])?;
    Ok(parse_cpu_weight(&text))
}

/// 單元所在的群組目錄；單元不在（還沒開、已結束）時回 `None`。
pub fn control_group(manager: Manager, unit: &str) -> io::Result<Option<PathBuf>> {
    if !valid_unit(unit) {
        return Err(InvalidUnit(unit.to_string()).into());
    }
    imp::control_group(manager, unit)
}

/// 程序所在的 cgroup v2 群組目錄（`/proc/<pid>/cgroup` 的 `0::` 那一行）；程序不在、不是 cgroup v2、Linux 以外
/// 回 `None`。用來認出成員的 CLI 是不是在記憶體上限的 scope 裡（接回舊保管程序的會話也一樣認得出來）。
pub fn process_cgroup(pid: u32) -> Option<PathBuf> {
    imp::process_cgroup(pid)
}

/// 單元（scope 或 slice）這一刻的記憶體；單元不在時回 `None`。
pub fn unit_memory(manager: Manager, unit: &str) -> io::Result<Option<Memory>> {
    match control_group(manager, unit)? {
        Some(dir) => read_memory(&dir).map(Some),
        None => Ok(None),
    }
}

type UnitCgroupMap = HashMap<(Manager, String), (Option<PathBuf>, Instant)>;

/// 單元的 cgroup 目錄快取：避免高頻輪詢每次都開 `systemctl show` 子程序。
static UNIT_CGROUP_CACHE: LazyLock<Mutex<UnitCgroupMap>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

/// 以快取的 cgroup 路徑讀取單元記憶體：
/// - 快取已有目錄時直接讀 sysfs 小檔（不執行 `systemctl`）；
/// - 讀檔失敗或尚無目錄時，僅在距上次查詢滿 `refresh_after` 時才呼叫 `systemctl show -p ControlGroup` 重新定位。
pub fn cached_unit_memory(
    manager: Manager,
    unit: &str,
    refresh_after: Duration,
) -> io::Result<Option<Memory>> {
    if !valid_unit(unit) {
        return Err(InvalidUnit(unit.to_string()).into());
    }
    let key = (manager, unit.to_string());
    let cached = UNIT_CGROUP_CACHE
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .get(&key)
        .cloned();
    if let Some((Some(dir), _)) = &cached {
        if let Ok(mem) = read_memory(dir) {
            return Ok(Some(mem));
        }
    }
    let now = Instant::now();
    if let Some((None, checked)) = &cached {
        if !refresh_after.is_zero() && now.duration_since(*checked) < refresh_after {
            return Ok(None);
        }
    }
    let dir = imp::control_group(manager, unit)?;
    UNIT_CGROUP_CACHE
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .insert(key, (dir.clone(), now));
    match dir {
        Some(dir) => read_memory(&dir).map(Some),
        None => Ok(None),
    }
}

/// 組裝 `systemctl set-property --runtime` 的記憶體上限屬性參數（`MemoryMax`、`MemorySwapMax`）。
fn memory_property_args(unit: &str, max: Option<u64>, swap_max: Option<u64>) -> Vec<String> {
    let bytes =
        |value: Option<u64>| value.map_or_else(|| "infinity".to_string(), |v| v.to_string());
    vec![
        "set-property".to_string(),
        "--runtime".to_string(),
        unit.to_string(),
        format!("MemoryMax={}", bytes(max)),
        format!("MemorySwapMax={}", bytes(swap_max)),
    ]
}

/// 組裝 `systemctl set-property --runtime` 的 `CPUWeight` 屬性參數；超出 cgroup v2 合法範圍（1..=10000）時回 `None`。
fn cpu_weight_property_args(slice: &str, cpu_weight: u64) -> Option<Vec<String>> {
    (1..=10_000).contains(&cpu_weight).then(|| {
        vec![
            "set-property".to_string(),
            "--runtime".to_string(),
            slice.to_string(),
            format!("CPUWeight={cpu_weight}"),
        ]
    })
}

/// 設 slice 的記憶體上限（執行期設定，重開機後消失，由後端啟動時重設）：`None` 是不限。slice 還沒有
/// 任何 scope 時也可以先設，之後開進來的照它算（附錄 E10）。
pub fn set_slice_memory(
    manager: Manager,
    slice: &str,
    max: Option<u64>,
    swap_max: Option<u64>,
) -> io::Result<()> {
    require_unit(slice, ".slice")?;
    let owned = memory_property_args(slice, max, swap_max);
    let refs: Vec<&str> = owned.iter().map(String::as_str).collect();
    imp::systemctl(manager, &refs).map(drop)
}

/// 設根層 slice（例如 `tapcode.slice`）的 `CPUWeight`（執行期設定，重開機後由後端重設）。
/// cgroup v2 的權重只在同層兄弟之間比較，因此須設在與 `system.slice` 同層的根層 slice 上。
pub fn set_slice_cpu_weight(manager: Manager, slice: &str, cpu_weight: u64) -> io::Result<()> {
    require_unit(slice, ".slice")?;
    let Some(owned) = cpu_weight_property_args(slice, cpu_weight) else {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("CPUWeight 超出有效范围：{cpu_weight}"),
        ));
    };
    let refs: Vec<&str> = owned.iter().map(String::as_str).collect();
    imp::systemctl(manager, &refs).map(drop)
}

/// 即時調整執行中 `.scope` 的記憶體上限（執行期設定）：`None` 是不限。
pub fn set_scope_memory(
    manager: Manager,
    scope: &str,
    max: Option<u64>,
    swap_max: Option<u64>,
) -> io::Result<()> {
    require_unit(scope, ".scope")?;
    let owned = memory_property_args(scope, max, swap_max);
    let refs: Vec<&str> = owned.iter().map(String::as_str).collect();
    imp::systemctl(manager, &refs).map(drop)
}

/// 停掉單元（scope 停掉時裡面的程序全部結束；slice 停掉時底下的單元全部停掉）。
pub fn stop(manager: Manager, unit: &str) -> io::Result<()> {
    if !valid_unit(unit) {
        return Err(InvalidUnit(unit.to_string()).into());
    }
    imp::systemctl(manager, &["stop", unit]).map(drop)
}

/// 清掉單元「失敗」的狀態（被核心結束程序後停掉的 scope 會留著 failed）。單元不在時回錯誤，呼叫的
/// 一方多半可以略過。
pub fn reset_failed(manager: Manager, unit: &str) -> io::Result<()> {
    if !valid_unit(unit) {
        return Err(InvalidUnit(unit.to_string()).into());
    }
    imp::systemctl(manager, &["reset-failed", unit]).map(drop)
}

/// 拿掉 `set_slice_memory` 這類執行期設定（`systemctl revert`）。
pub fn revert(manager: Manager, unit: &str) -> io::Result<()> {
    if !valid_unit(unit) {
        return Err(InvalidUnit(unit.to_string()).into());
    }
    imp::systemctl(manager, &["revert", unit]).map(drop)
}

#[cfg(target_os = "linux")]
mod imp {
    use super::{
        parse_control_group, parse_limit, parse_memory_events, scope_args, unit_name, Manager,
        Memory, OomPolicy, Scope, Unsupported, SYSTEMD_RUN,
    };
    use std::{
        ffi::OsString,
        fs::File,
        io::{self, Read},
        path::{Path, PathBuf},
        process::{Command, Stdio},
        sync::atomic::{AtomicU64, Ordering},
        thread,
        time::{Duration, Instant},
    };

    const CGROUP_ROOT: &str = "/sys/fs/cgroup";
    /// 試開 scope 用的上限；裡面只跑 `sh` 讀一個檔，用不到。
    const PROBE_LIMIT: u64 = 64 * 1024 * 1024;
    /// systemctl、systemd-run 最多等這麼久（systemd 忙的時候也只要幾十毫秒，附錄 E4）。
    const COMMAND_WAIT: Duration = Duration::from_secs(10);
    /// 群組的檔案與命令輸出最多讀這麼多。
    const READ_LIMIT: u64 = 4096;
    const OUTPUT_LIMIT: u64 = 64 * 1024;
    /// 群組裡沒有 `memory.max` 時腳本印的標記：使用者管理器沒拿到記憶體控制器的委派，scope 開得起來，但
    /// 群組裡沒有記憶體的檔案。
    const PROBE_MISSING: &str = "missing";
    /// 在 scope 裡讀自己群組的 `memory.max`（cgroup v2 是 `0::<路徑>` 那一行）。讀不到時印 `missing`，而且
    /// 一律以 0 結束：`systemd-run --scope` 原地 `exec`，結束碼就是腳本的；不這樣做時 `cat` 失敗的 1 會被
    /// 當成「開不起來」，走不到 `NotEnforced`。所以結束碼不是 0 只會是 systemd-run 自己失敗。
    pub(super) const PROBE_SCRIPT: &str = r#"while read -r line; do case $line in 0::*) f="/sys/fs/cgroup${line#0::}/memory.max"; if [ -r "$f" ]; then cat "$f"; else echo missing; fi;; esac; done < /proc/self/cgroup; exit 0"#;

    static SEQUENCE: AtomicU64 = AtomicU64::new(0);

    fn current_manager() -> Manager {
        // SAFETY: geteuid 沒有參數、不會失敗。
        if unsafe { libc::geteuid() } == 0 {
            Manager::System
        } else {
            Manager::User
        }
    }

    pub fn manager_env(manager: Manager) -> Vec<(OsString, OsString)> {
        if manager == Manager::User && std::env::var_os("XDG_RUNTIME_DIR").is_none() {
            // SAFETY: 同上。
            let dir = format!("/run/user/{}", unsafe { libc::geteuid() });
            if Path::new(&dir).is_dir() {
                return vec![("XDG_RUNTIME_DIR".into(), dir.into())];
            }
        }
        Vec::new()
    }

    struct Output {
        code: Option<i32>,
        stdout: String,
        stderr: String,
    }

    fn drain(stream: impl Read + Send + 'static) -> thread::JoinHandle<String> {
        thread::spawn(move || {
            let mut stream = stream;
            let mut kept = Vec::new();
            let _ = (&mut stream).take(OUTPUT_LIMIT).read_to_end(&mut kept);
            // 超過的部分照樣讀掉，不讓程式卡在寫滿的管線上。
            let _ = io::copy(&mut stream, &mut io::sink());
            String::from_utf8_lossy(&kept).into_owned()
        })
    }

    /// 執行一個短命令並等它結束；超過 `COMMAND_WAIT` 就結束它、回逾時。
    fn run(program: &str, args: &[OsString], manager: Manager) -> io::Result<Output> {
        let mut child = Command::new(program)
            .args(args)
            .envs(manager_env(manager))
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()?;
        let stdout = child.stdout.take().map(drain);
        let stderr = child.stderr.take().map(drain);
        let deadline = Instant::now() + COMMAND_WAIT;
        let status = loop {
            if let Some(status) = child.try_wait()? {
                break Some(status);
            }
            if Instant::now() >= deadline {
                let _ = child.kill();
                let _ = child.wait();
                break None;
            }
            thread::sleep(Duration::from_millis(10));
        };
        let stdout = stdout.and_then(|t| t.join().ok()).unwrap_or_default();
        let stderr = stderr.and_then(|t| t.join().ok()).unwrap_or_default();
        let Some(status) = status else {
            return Err(io::Error::new(
                io::ErrorKind::TimedOut,
                format!("{program} 执行超时"),
            ));
        };
        Ok(Output {
            code: status.code(),
            stdout,
            stderr,
        })
    }

    fn failure(program: &str, code: Option<i32>, stderr: &str) -> String {
        match stderr.lines().map(str::trim).find(|l| !l.is_empty()) {
            Some(line) => line.to_string(),
            None => match code {
                Some(code) => format!("{program} 退出码 {code}"),
                None => format!("{program} 被信号结束"),
            },
        }
    }

    /// 試開 scope 的結果：先看輸出（腳本讀到什麼），再看結束碼。
    /// - 印 `missing`：scope 開起來了、群組裡沒有 `memory.max`（沒有委派）→ `NotEnforced`。
    /// - 結束碼不是 0：腳本一律以 0 結束，所以是 systemd-run 開不起來 → `ProbeFailed`。
    /// - 讀到的上限不是試開時設的 64 MB（例如 `max`）→ `NotEnforced`。
    pub(super) fn verdict(
        code: Option<i32>,
        stdout: &str,
        stderr: &str,
    ) -> Result<(), Unsupported> {
        let reading = stdout.trim();
        if reading == PROBE_MISSING {
            return Err(Unsupported::NotEnforced);
        }
        if code != Some(0) {
            return Err(Unsupported::ProbeFailed(failure(SYSTEMD_RUN, code, stderr)));
        }
        match parse_limit(reading) {
            Some(Some(PROBE_LIMIT)) => Ok(()),
            _ => Err(Unsupported::NotEnforced),
        }
    }

    pub fn systemctl(manager: Manager, args: &[&str]) -> io::Result<String> {
        let mut all: Vec<OsString> = Vec::new();
        if let Some(flag) = manager.flag() {
            all.push(flag.into());
        }
        all.extend(args.iter().map(OsString::from));
        let output = run("systemctl", &all, manager)?;
        if output.code != Some(0) {
            return Err(io::Error::other(format!(
                "systemctl {} 失败：{}",
                args.first().copied().unwrap_or_default(),
                failure("systemctl", output.code, &output.stderr)
            )));
        }
        Ok(output.stdout)
    }

    fn read_small(path: &Path) -> io::Result<String> {
        let mut text = String::new();
        File::open(path)?
            .take(READ_LIMIT)
            .read_to_string(&mut text)?;
        Ok(text)
    }

    fn invalid(path: &Path) -> io::Error {
        io::Error::new(
            io::ErrorKind::InvalidData,
            format!("无法解析 {}", path.display()),
        )
    }

    fn read_limit(path: &Path) -> io::Result<Option<u64>> {
        parse_limit(&read_small(path)?).ok_or_else(|| invalid(path))
    }

    pub fn read_memory(dir: &Path) -> io::Result<Memory> {
        let current_path = dir.join("memory.current");
        let current = read_small(&current_path)?
            .trim()
            .parse()
            .map_err(|_| invalid(&current_path))?;
        let max = read_limit(&dir.join("memory.max"))?;
        let swap_max = read_limit(&dir.join("memory.swap.max")).ok().flatten();
        let peak = read_small(&dir.join("memory.peak"))
            .ok()
            .and_then(|text| text.trim().parse().ok());
        let events_path = dir.join("memory.events");
        let events =
            parse_memory_events(&read_small(&events_path)?).ok_or_else(|| invalid(&events_path))?;
        let local_events = read_small(&dir.join("memory.events.local"))
            .ok()
            .and_then(|text| parse_memory_events(&text));
        Ok(Memory {
            current,
            max,
            swap_max,
            peak,
            events,
            local_events,
        })
    }

    pub fn probe() -> Result<Manager, Unsupported> {
        if !Path::new("/run/systemd/system").is_dir() {
            return Err(Unsupported::NoSystemd);
        }
        let controllers = read_small(&Path::new(CGROUP_ROOT).join("cgroup.controllers"))
            .map_err(|_| Unsupported::NoMemoryController)?;
        if !controllers.split_whitespace().any(|name| name == "memory") {
            return Err(Unsupported::NoMemoryController);
        }
        let manager = current_manager();
        let unit = unit_name(
            &[
                "tapcode-probe",
                &std::process::id().to_string(),
                &SEQUENCE.fetch_add(1, Ordering::Relaxed).to_string(),
            ],
            ".scope",
        );
        let scope = Scope {
            unit: &unit,
            slice: None,
            memory_max: Some(PROBE_LIMIT),
            swap_max: Some(0),
            oom: OomPolicy::Continue,
        };
        let mut args = scope_args(manager, &scope)
            .map_err(|error| Unsupported::ProbeFailed(error.to_string()))?;
        args.extend(["sh", "-c", PROBE_SCRIPT].map(OsString::from));
        let output = run(SYSTEMD_RUN, &args, manager).map_err(|error| {
            if error.kind() == io::ErrorKind::NotFound {
                Unsupported::NoSystemd
            } else {
                Unsupported::ProbeFailed(error.to_string())
            }
        })?;
        verdict(output.code, &output.stdout, &output.stderr).map(|()| manager)
    }

    pub fn control_group(manager: Manager, unit: &str) -> io::Result<Option<PathBuf>> {
        let value = systemctl(manager, &["show", "-p", "ControlGroup", "--value", unit])?;
        Ok(parse_control_group(&value))
    }

    pub fn process_cgroup(pid: u32) -> Option<PathBuf> {
        let text = read_small(&Path::new("/proc").join(pid.to_string()).join("cgroup")).ok()?;
        text.lines()
            .find_map(|line| line.strip_prefix("0::"))
            .and_then(parse_control_group)
    }
}

#[cfg(not(target_os = "linux"))]
mod imp {
    use super::{Manager, Memory, Unsupported};
    use std::{
        ffi::OsString,
        io,
        path::{Path, PathBuf},
    };

    fn unsupported() -> io::Error {
        io::Error::new(io::ErrorKind::Unsupported, Unsupported::Platform)
    }

    pub fn manager_env(_manager: Manager) -> Vec<(OsString, OsString)> {
        Vec::new()
    }

    pub fn systemctl(_manager: Manager, _args: &[&str]) -> io::Result<String> {
        Err(unsupported())
    }

    pub fn read_memory(_dir: &Path) -> io::Result<Memory> {
        Err(unsupported())
    }

    pub fn probe() -> Result<Manager, Unsupported> {
        Err(Unsupported::Platform)
    }

    pub fn control_group(_manager: Manager, _unit: &str) -> io::Result<Option<PathBuf>> {
        Err(unsupported())
    }

    pub fn process_cgroup(_pid: u32) -> Option<PathBuf> {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn strings(args: Vec<OsString>) -> Vec<String> {
        args.into_iter()
            .map(|arg| arg.into_string().unwrap())
            .collect()
    }

    #[test]
    fn parse_service_info_reads_main_pid_and_transient() {
        assert_eq!(
            parse_service_info("MainPID=44051\nTransient=no\n"),
            (Some(44051), Some(false))
        );
        assert_eq!(
            parse_service_info("MainPID=0\nTransient=yes\n"),
            (None, Some(true))
        );
        assert_eq!(parse_service_info(""), (None, None));
    }

    #[test]
    fn parse_cpu_weight_and_property_args() {
        assert_eq!(parse_cpu_weight("20\n"), Some(20));
        assert_eq!(parse_cpu_weight("100\n"), Some(100));
        assert_eq!(parse_cpu_weight("10000"), Some(10_000));
        assert_eq!(parse_cpu_weight("[not set]\n"), None);
        assert_eq!(parse_cpu_weight("0"), None);
        assert_eq!(parse_cpu_weight("10001"), None);
        assert_eq!(parse_cpu_weight("18446744073709551615"), None);
        assert_eq!(parse_cpu_weight(""), None);

        assert_eq!(
            memory_property_args("tapcode-members-abc.slice", Some(1024), Some(0)),
            vec![
                "set-property",
                "--runtime",
                "tapcode-members-abc.slice",
                "MemoryMax=1024",
                "MemorySwapMax=0",
            ]
        );
        assert_eq!(
            memory_property_args("tapcode-m-1.scope", None, None),
            vec![
                "set-property",
                "--runtime",
                "tapcode-m-1.scope",
                "MemoryMax=infinity",
                "MemorySwapMax=infinity",
            ]
        );
        assert_eq!(
            cpu_weight_property_args("tapcode.slice", 20),
            Some(vec![
                "set-property".to_string(),
                "--runtime".to_string(),
                "tapcode.slice".to_string(),
                "CPUWeight=20".to_string(),
            ])
        );
        assert_eq!(cpu_weight_property_args("tapcode.slice", 0), None);
        assert_eq!(cpu_weight_property_args("tapcode.slice", 10_001), None);
    }

    #[test]
    fn scope_args_for_a_member_session() {
        let scope = Scope {
            unit: "tapcode-m-0123abcd-1.scope",
            slice: Some("tapcode-members.slice"),
            memory_max: Some(1_556_925_644),
            swap_max: Some(0),
            oom: OomPolicy::Continue,
        };
        assert_eq!(
            strings(scope_args(Manager::System, &scope).unwrap()),
            [
                "--scope",
                "--quiet",
                "--collect",
                "--unit=tapcode-m-0123abcd-1.scope",
                "--slice=tapcode-members.slice",
                "-p",
                "MemoryMax=1556925644",
                "-p",
                "MemorySwapMax=0",
                "-p",
                "OOMPolicy=continue",
                "--",
            ]
        );
        // 一般使用者的服務：最前面是 --user，其餘相同。
        let user = strings(scope_args(Manager::User, &scope).unwrap());
        assert_eq!(user[0], "--user");
        assert_eq!(
            user[1..],
            strings(scope_args(Manager::System, &scope).unwrap())[..]
        );
    }

    #[test]
    fn scope_args_leave_out_what_is_not_set() {
        let scope = Scope {
            unit: "tapcode-job-7.scope",
            slice: None,
            memory_max: None,
            swap_max: None,
            oom: OomPolicy::Stop,
        };
        assert_eq!(
            strings(scope_args(Manager::System, &scope).unwrap()),
            [
                "--scope",
                "--quiet",
                "--collect",
                "--unit=tapcode-job-7.scope",
                "-p",
                "OOMPolicy=stop",
                "--",
            ]
        );
        assert_eq!(OomPolicy::Kill.as_str(), "kill");
    }

    #[test]
    fn scope_args_refuse_bad_unit_names() {
        let base = Scope {
            unit: "tapcode-m-1.scope",
            slice: None,
            memory_max: None,
            swap_max: None,
            oom: OomPolicy::Continue,
        };
        for unit in [
            "tapcode-m-1",
            "tapcode-m-1.slice",
            "../x.scope",
            "a b.scope",
            "-x.scope",
            ".scope",
            "x@y.scope",
            "x;rm.scope",
        ] {
            assert!(
                scope_args(Manager::System, &Scope { unit, ..base }).is_err(),
                "{unit}"
            );
        }
        for slice in ["tapcode.scope", "a/b.slice", "-.slice"] {
            let scope = Scope {
                slice: Some(slice),
                ..base
            };
            assert!(scope_args(Manager::System, &scope).is_err(), "{slice}");
        }
        assert!(!valid_unit(&format!("{}.scope", "a".repeat(250))));
        assert!(valid_unit("tapcode-members.slice"));
        assert!(valid_unit("tap-code.service"));
    }

    #[test]
    fn unit_names_are_built_from_safe_parts() {
        assert_eq!(
            unit_name(&["tapcode-m", "ab/c d", "3"], ".scope"),
            "tapcode-m-ab_c_d-3.scope"
        );
        assert_eq!(
            unit_name(&["tapcode-test", "12.5"], ".slice"),
            "tapcode-test-12.5.slice"
        );
        assert!(valid_unit(&unit_name(&["tapcode-m", "會話"], ".scope")));
    }

    #[test]
    fn parent_slices_follow_the_dashes() {
        assert_eq!(
            parent_slices("tapcode-test-p1t2.slice"),
            ["tapcode-test.slice", "tapcode.slice"]
        );
        assert_eq!(parent_slices("tapcode-members.slice"), ["tapcode.slice"]);
        assert!(parent_slices("tapcode.slice").is_empty());
        assert!(parent_slices("-x.slice").is_empty());
    }

    /// 試開 scope 的結果判斷：沒有委派（群組裡沒有 `memory.max`）要回 `NotEnforced`，不是 `ProbeFailed`。
    #[cfg(target_os = "linux")]
    #[test]
    fn probe_verdict_tells_missing_delegation_from_failure() {
        use imp::verdict;
        assert_eq!(verdict(Some(0), "67108864\n", ""), Ok(()));
        assert_eq!(
            verdict(Some(0), "missing\n", ""),
            Err(Unsupported::NotEnforced)
        );
        // 舊版腳本 cat 失敗時以 1 結束；即使結束碼不是 0，讀到 missing 仍是沒有委派。
        assert_eq!(
            verdict(Some(1), "missing\n", "cat: x: No such file or directory"),
            Err(Unsupported::NotEnforced)
        );
        assert_eq!(verdict(Some(0), "max\n", ""), Err(Unsupported::NotEnforced));
        assert_eq!(verdict(Some(0), "", ""), Err(Unsupported::NotEnforced));
        assert_eq!(
            verdict(Some(1), "", "Unknown assignment: OOMPolicy=continue\n"),
            Err(Unsupported::ProbeFailed(
                "Unknown assignment: OOMPolicy=continue".to_string()
            ))
        );
        assert_eq!(
            verdict(None, "", ""),
            Err(Unsupported::ProbeFailed(
                "systemd-run 被信号结束".to_string()
            ))
        );
    }

    /// 實際用 sh 跑偵測腳本：`/proc/self/cgroup` 與 `/sys/fs/cgroup` 換成暫存目錄裡的檔案。
    #[cfg(target_os = "linux")]
    #[test]
    fn probe_script_reports_missing_memory_max_and_exits_zero() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("cgroup");
        std::fs::create_dir_all(root.join("app.slice/probe.scope")).unwrap();
        let proc_file = dir.path().join("self-cgroup");
        // 混合模式會多出 v1 的行，只看 `0::` 那一行。
        std::fs::write(&proc_file, "12:memory:/v1\n0::/app.slice/probe.scope\n").unwrap();
        let script = imp::PROBE_SCRIPT
            .replace("/proc/self/cgroup", proc_file.to_str().unwrap())
            .replace("/sys/fs/cgroup", root.to_str().unwrap());
        let run = || {
            let output = std::process::Command::new("sh")
                .args(["-c", &script])
                .output()
                .unwrap();
            (
                output.status.code(),
                String::from_utf8(output.stdout).unwrap(),
            )
        };

        let (code, stdout) = run();
        assert_eq!((code, stdout.as_str()), (Some(0), "missing\n"));
        assert_eq!(
            imp::verdict(code, &stdout, ""),
            Err(Unsupported::NotEnforced)
        );

        std::fs::write(root.join("app.slice/probe.scope/memory.max"), "67108864\n").unwrap();
        let (code, stdout) = run();
        assert_eq!((code, stdout.as_str()), (Some(0), "67108864\n"));
        assert_eq!(imp::verdict(code, &stdout, ""), Ok(()));
    }

    #[test]
    fn memory_events_are_parsed_and_unknown_keys_skipped() {
        let text =
            "low 0\nhigh 3\nmax 38\noom 1\noom_kill 1\noom_group_kill 0\nsock_throttled 19024\n";
        assert_eq!(
            parse_memory_events(text),
            Some(MemoryEvents {
                low: 0,
                high: 3,
                max: 38,
                oom: 1,
                oom_kill: 1,
                oom_group_kill: 0,
            })
        );
        // 舊核心沒有 oom_group_kill：照 0 算。
        assert_eq!(
            parse_memory_events("low 0\nhigh 0\nmax 0\noom 0\noom_kill 2\n").map(|e| e.oom_kill),
            Some(2)
        );
        assert_eq!(parse_memory_events("low 0\nhigh 0\n"), None);
        assert_eq!(parse_memory_events("oom_kill many\n"), None);
        assert_eq!(parse_memory_events("garbage\n"), None);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn read_memory_keeps_local_events_separate_from_subtree_events() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("memory.current"), "1048576\n").unwrap();
        std::fs::write(dir.path().join("memory.max"), "67108864\n").unwrap();
        std::fs::write(
            dir.path().join("memory.events"),
            "low 0\nhigh 0\nmax 10\noom 3\noom_kill 3\noom_group_kill 0\n",
        )
        .unwrap();
        std::fs::write(
            dir.path().join("memory.events.local"),
            "low 0\nhigh 0\nmax 0\noom 0\noom_kill 0\noom_group_kill 0\n",
        )
        .unwrap();

        let mem = read_memory(dir.path()).unwrap();
        assert_eq!(mem.events.oom, 3);
        assert_eq!(mem.events.oom_kill, 3);
        assert_eq!(mem.local_events.map(|e| (e.oom, e.oom_kill)), Some((0, 0)));

        // 缺少 memory.events.local 時照常回傳 Ok，local_events 為 None。
        std::fs::remove_file(dir.path().join("memory.events.local")).unwrap();
        let without_local = read_memory(dir.path()).unwrap();
        assert_eq!(without_local.events.oom_kill, 3);
        assert_eq!(without_local.local_events, None);
    }

    #[test]
    fn limits_and_control_groups_are_parsed() {
        assert_eq!(parse_limit("max\n"), Some(None));
        assert_eq!(parse_limit("67108864\n"), Some(Some(67_108_864)));
        assert_eq!(parse_limit("-1"), None);
        assert_eq!(parse_limit(""), None);
        assert_eq!(
            parse_control_group("/system.slice/tapcode-m-1.scope\n"),
            Some(PathBuf::from(
                "/sys/fs/cgroup/system.slice/tapcode-m-1.scope"
            ))
        );
        assert_eq!(parse_control_group(""), None);
        assert_eq!(parse_control_group("system.slice/x.scope"), None);
        assert_eq!(parse_control_group("/system.slice/../../etc"), None);
        assert_eq!(parse_control_group("/./x"), None);
    }

    #[test]
    fn messages_explain_why_limits_are_unavailable() {
        for reason in [
            Unsupported::Platform,
            Unsupported::NoSystemd,
            Unsupported::NoMemoryController,
            Unsupported::ProbeFailed("Unknown assignment".to_string()),
            Unsupported::NotEnforced,
        ] {
            assert!(!reason.message().is_empty());
        }
        assert!(Unsupported::ProbeFailed("x".into())
            .to_string()
            .ends_with('x'));
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn the_process_cgroup_is_read_from_proc() {
        // 自己一定在某個群組裡（cgroup v2 的機器）；不存在的 PID 回 None。
        if Path::new("/sys/fs/cgroup/cgroup.controllers").exists() {
            let dir = process_cgroup(std::process::id()).expect("自己的群組");
            assert!(dir.starts_with("/sys/fs/cgroup"), "{dir:?}");
        }
        assert_eq!(process_cgroup(u32::MAX), None);
    }

    #[cfg(not(target_os = "linux"))]
    #[test]
    fn other_platforms_report_unsupported() {
        assert_eq!(probe(), Err(Unsupported::Platform));
        assert!(manager_env(Manager::User).is_empty());
        let error = read_memory(Path::new("/sys/fs/cgroup")).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::Unsupported);
        assert!(control_group(Manager::System, "x.scope").is_err());
        assert_eq!(process_cgroup(std::process::id()), None);
    }

    /// 真的開 scope：上限 64 MB、裡面的子程序要 128 MB。只在設了 `TAP_CODE_CGROUP_TEST=1` 時跑（build-01；
    /// 要能開 systemd 的暫時單元），平常的 `cargo test` 直接通過。單元都叫 `tapcode-test-*`，結束或失敗時
    /// 一律 stop 加 reset-failed，slice 的執行期設定以 revert 拿掉。
    #[cfg(target_os = "linux")]
    #[test]
    fn scope_limits_memory_and_keeps_the_parent_alive() {
        use std::{
            io::{BufRead, BufReader},
            process::{Child, Command, Stdio},
            sync::mpsc,
            time::Duration,
        };

        if std::env::var_os("TAP_CODE_CGROUP_TEST").is_none() {
            return;
        }
        const MIB: u64 = 1024 * 1024;

        struct Cleanup {
            manager: Manager,
            scope: String,
            slice: String,
            child: Option<Child>,
        }
        impl Drop for Cleanup {
            fn drop(&mut self) {
                let _ = stop(self.manager, &self.scope);
                if let Some(mut child) = self.child.take() {
                    let _ = child.kill();
                    let _ = child.wait();
                }
                let _ = reset_failed(self.manager, &self.scope);
                let _ = stop(self.manager, &self.slice);
                let _ = reset_failed(self.manager, &self.slice);
                let _ = revert(self.manager, &self.slice);
                // slice 名稱的 `-` 是上下層，開 slice 時 systemd 一併開了各層上層：由近到遠收掉空的。
                // 遇到不空的就停（再上層也不會空）；成員會話的 `tapcode-members.slice` 在跑時
                // `tapcode.slice` 不是空的，不會被收掉。
                for parent in parent_slices(&self.slice) {
                    let empty = control_group(self.manager, &parent)
                        .ok()
                        .flatten()
                        .and_then(|dir| std::fs::read_dir(dir).ok())
                        .is_some_and(|mut entries| {
                            !entries.any(|e| e.is_ok_and(|e| e.path().is_dir()))
                        });
                    if !empty {
                        break;
                    }
                    let _ = stop(self.manager, &parent);
                }
            }
        }

        let manager = probe().expect("build-01 上應該開得了有上限的 scope");
        // ID 不帶 `-`：slice 名稱多一個 `-` 就多一層上層。
        let id = format!(
            "p{}t{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_millis()
        );
        let scope_unit = unit_name(&["tapcode-test", &id], ".scope");
        let slice_unit = unit_name(&["tapcode-test", &id], ".slice");
        let mut cleanup = Cleanup {
            manager,
            scope: scope_unit.clone(),
            slice: slice_unit.clone(),
            child: None,
        };

        set_slice_memory(manager, &slice_unit, Some(256 * MIB), Some(0)).unwrap();
        let scope = Scope {
            unit: &scope_unit,
            slice: Some(&slice_unit),
            memory_max: Some(64 * MIB),
            swap_max: Some(0),
            oom: OomPolicy::Continue,
        };
        // 子殼層把 128 MB 讀進變數，超過上限被核心結束；外層照樣往下走，印 ready 後等著被收掉。
        let script = r#"sh -c 'x=$(head -c 134217728 /dev/zero | tr "\000" a); echo survived'; echo "child=$?"; echo ready; exec sleep 60"#;
        let mut child = Command::new(SYSTEMD_RUN)
            .args(scope_args(manager, &scope).unwrap())
            .args(["sh", "-c", script])
            .envs(manager_env(manager))
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .expect("systemd-run");
        let stdout = child.stdout.take().unwrap();
        cleanup.child = Some(child);
        let (sender, receiver) = mpsc::channel();
        std::thread::spawn(move || {
            for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                if sender.send(line).is_err() {
                    break;
                }
            }
        });
        let mut lines = Vec::new();
        while lines.last().map(String::as_str) != Some("ready") {
            match receiver.recv_timeout(Duration::from_secs(60)) {
                Ok(line) => lines.push(line),
                Err(error) => panic!("沒等到 ready（{error:?}）：{lines:?}"),
            }
        }
        assert!(!lines.iter().any(|l| l == "survived"), "{lines:?}");
        assert!(
            lines
                .iter()
                .any(|l| l.starts_with("child=") && l != "child=0"),
            "{lines:?}"
        );

        let dir = control_group(manager, &scope_unit)
            .unwrap()
            .expect("scope 的群組");
        let memory = read_memory(&dir).unwrap();
        assert!(memory.events.oom_kill >= 1, "{memory:?}");
        assert_eq!(memory.max, Some(64 * MIB));
        assert!(matches!(memory.swap_max, Some(0) | None), "{memory:?}");
        assert!(memory.current <= 64 * MIB, "{memory:?}");
        assert!(
            memory.peak.is_none_or(|peak| peak <= 64 * MIB),
            "{memory:?}"
        );
        let again = unit_memory(manager, &scope_unit)
            .unwrap()
            .expect("scope 還在");
        assert_eq!(again.max, memory.max);
        assert!(again.events.oom_kill >= memory.events.oom_kill);

        let slice = unit_memory(manager, &slice_unit)
            .unwrap()
            .expect("slice 的群組");
        assert_eq!(slice.max, Some(256 * MIB));
        assert!(slice.current <= 256 * MIB, "{slice:?}");

        // 驗證 set_slice_cpu_weight 實際寫入該測試 slice 的 cpu.weight（不改共用 tapcode.slice）。
        set_slice_cpu_weight(manager, &slice_unit, 20).unwrap();
        let slice_dir = control_group(manager, &slice_unit)
            .unwrap()
            .expect("slice 群組目錄");
        let cpu_weight_file = slice_dir.join("cpu.weight");
        if cpu_weight_file.exists() {
            assert_eq!(
                std::fs::read_to_string(&cpu_weight_file).unwrap().trim(),
                "20"
            );
        }

        // 停掉 scope：裡面的程序全部結束；之後單元就不在了。
        stop(manager, &scope_unit).unwrap();
        let mut child = cleanup.child.take().unwrap();
        let _ = child.wait();
        let gone = (0..50).any(|_| {
            std::thread::sleep(Duration::from_millis(100));
            control_group(manager, &scope_unit).is_ok_and(|dir| dir.is_none())
        });
        assert!(gone, "scope 停掉後應該不在了");
    }
}
