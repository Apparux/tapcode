//! 管理確認只存在本次 Core；執行收據跟部署一起保留，重試不可再排另一個工作。
pub mod delivery;
use super::*;
use crate::system::access;
use axum::{
    body::{Body, Bytes},
    extract::{Json, Query, Request, State},
    http::{header, StatusCode},
    response::{IntoResponse, Response},
};
use std::{
    collections::HashMap,
    io::{self, Write},
    sync::Mutex,
};
use uuid::Uuid;
const TTL: u64 = 90_000;
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Action {
    Stop,
    Uninstall,
}
impl Action {
    fn word(self) -> &'static str {
        match self {
            Self::Stop => "stop",
            Self::Uninstall => "uninstall",
        }
    }
}
#[derive(Debug, Clone, PartialEq, Eq)]
struct Snapshot {
    backend: String,
    name: String,
    sessions: (usize, usize),
}
struct Confirmation {
    owner: String,
    action: Action,
    until: u64,
    snapshot: Snapshot,
}
#[derive(Default)]
pub(super) struct Control {
    tickets: Mutex<HashMap<Uuid, Confirmation>>,
    active: Mutex<Option<PathBuf>>,
}
impl Control {
    pub(super) fn busy(&self) -> bool {
        self.active
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
            .is_some_and(|p| matches!(receipt_state(p).as_str(), "ready" | "running"))
    }
}
#[derive(Clone)]
struct Target {
    app: PathBuf,
    name: String,
    release: String,
}
impl Target {
    fn root(&self) -> PathBuf {
        self.app.join("service-operations")
    }
    fn script(&self) -> PathBuf {
        self.app
            .join("releases")
            .join(&self.release)
            .join("tap-code")
    }
}
fn executable(p: &Path) -> bool {
    p.metadata()
        .is_ok_and(|m| m.is_file() && access::executable(&m))
}
fn scope_matches(name: &str, uid: u32, groups: &str) -> bool {
    let unit = format!("/{name}.service");
    let user = format!("/user.slice/user-{uid}.slice/user@{uid}.service/");
    groups
        .lines()
        .filter_map(|l| l.splitn(3, ':').nth(2))
        .any(|p| {
            p.ends_with(&unit)
                && if uid == 0 {
                    p.starts_with("/system.slice/")
                } else {
                    p.starts_with(&user)
                }
        })
}
fn receipt_state(dir: &Path) -> String {
    let read = || {
        fs::read_to_string(dir.join("state"))
            .unwrap_or_default()
            .trim()
            .to_owned()
    };
    let state = read();
    if !matches!(state.as_str(), "ready" | "running") {
        return state;
    }
    // fd 8 隨工作及其子程序結束而釋放；讀取舊收據時，缺少鎖檔不代表工作已退出。
    let Ok(f) = fs::File::open(dir.join("live.lock")) else {
        return state;
    };
    if !lock_free(&f) {
        return state;
    }
    let latest = read();
    if matches!(latest.as_str(), "ready" | "running") {
        let tmp = dir.join(format!(".failed-{}", Uuid::new_v4()));
        if write_private(&tmp, b"failed\n").is_ok() {
            let _ = fs::rename(tmp, dir.join("state"));
        }
        return "failed".into();
    }
    latest
}
/// 工作的鎖檔沒有人拿著（拿得到不等待的排他鎖）。只有 Unix（停止與卸載只在 Linux 的 systemd 部署提供）；
/// 其他系統當成還有人拿著，照收據寫的狀態。
fn lock_free(file: &fs::File) -> bool {
    #[cfg(unix)]
    {
        rustix::fs::flock(file, rustix::fs::FlockOperation::NonBlockingLockExclusive).is_ok()
    }
    #[cfg(not(unix))]
    {
        let _ = file;
        false
    }
}
fn target(up: &Updater) -> Option<Target> {
    if !cfg!(target_os = "linux")
        || !executable(Path::new("/usr/bin/systemd-run"))
        || !executable(Path::new("/usr/bin/systemctl"))
        || std::env::var_os("TAP_CODE_PREFIX").is_some()
        || !Path::new("/run/systemd/system").is_dir()
    {
        return None;
    }
    let layout = up.layout().ok()?;
    let name = &layout.name;
    if name.len() > 64
        || !name.starts_with(|c: char| c.is_ascii_lowercase())
        || !name
            .bytes()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-')
    {
        return None;
    }
    if !scope_matches(
        name,
        access::effective_user_id()?,
        &fs::read_to_string("/proc/self/cgroup").ok()?,
    ) {
        return None;
    }
    let t = Target {
        app: layout.app,
        name: layout.name,
        release: layout.current,
    };
    let current = t.app.join("current").canonicalize().ok()?;
    if current != t.app.join("releases").join(&t.release)
        || !executable(&t.script())
        || !executable(Path::new("/usr/bin/python3"))
        || !executable(Path::new("/usr/bin/flock"))
        || !script_capabilities(&t).0
    {
        return None;
    }
    Some(t)
}
// 舊部署腳本可能有 uninstall，但不會安全接手部署鎖；未整合 A 時只開放停止。
fn script_capabilities(t: &Target) -> (bool, bool) {
    use std::io::Read;
    // release 不可變；只在 current 換版時解析本實例的腳本，不在每次 /info 讀整份。
    type Flags = (bool, bool);
    static LAST: OnceLock<Mutex<Option<(PathBuf, Flags)>>> = OnceLock::new();
    let script = t.script();
    let mut last = LAST.get_or_init(Default::default).lock().unwrap();
    if let Some((key, value)) = &*last {
        if key == &script {
            return *value;
        }
    }
    let mut text = String::new();
    if fs::File::open(&script)
        .and_then(|f| f.take(1024 * 1024).read_to_string(&mut text))
        .is_err()
    {
        return (false, false);
    }
    let flags = (
        text.lines().any(|line| line == "cmd_service_enqueue() {"),
        text.lines()
            .any(|line| line == "# tap-code-capability: uninstall-inherited-lock-v1"),
    );
    *last = Some((script, flags));
    flags
}
fn co_operates(t: &Target, action: Action) -> bool {
    action == Action::Stop || script_capabilities(t).1
}
pub(crate) fn capabilities(state: &crate::AppState, req: &Request) -> (bool, bool) {
    if !direct(state, req) {
        return (false, false);
    }
    target(&state.updater).map_or((false, false), |t| {
        (true, co_operates(&t, Action::Uninstall))
    })
}
fn direct(state: &crate::AppState, req: &Request) -> bool {
    req.extensions()
        .get::<crate::storage::Credential>()
        .is_some_and(|c| crate::discovery::admin::allowed(state, req, c))
}
fn error(status: StatusCode, code: &str, msg: &str) -> Response {
    (
        status,
        [(header::CACHE_CONTROL, "no-store")],
        Json(json!({"code":code,"error":msg})),
    )
        .into_response()
}
pub(crate) fn denied() -> Response {
    error(
        StatusCode::FORBIDDEN,
        "direct_connection_required",
        "服务管理仅在直接连接时可用。",
    )
}
fn unavailable() -> Response {
    error(
        StatusCode::CONFLICT,
        "service_action_unavailable",
        "此部署不支持从客户端停止或卸载。",
    )
}
fn busy() -> Response {
    error(
        StatusCode::CONFLICT,
        "service_busy",
        "其他维护操作正在执行，请稍后重试。",
    )
}
fn stale() -> Response {
    error(
        StatusCode::CONFLICT,
        "confirmation_changed",
        "确认已失效或会话状态已变化，请重新查看影响。",
    )
}
fn failed() -> Response {
    error(
        StatusCode::SERVICE_UNAVAILABLE,
        "service_job_unavailable",
        "无法安全提交外部工作，请通过 SSH 检查部署。",
    )
}
fn snapshot(s: &crate::AppState, t: &Target) -> Option<Snapshot> {
    Some(Snapshot {
        backend: s.store.backend_id().ok()?,
        name: t.name.clone(),
        sessions: s.sessions.lifecycle_sessions(),
    })
}
fn is_system_scope() -> bool {
    access::effective_user_id() == Some(0)
}
fn start_command(instance: &str, system: bool) -> String {
    if system {
        format!("sudo systemctl start {instance}.service")
    } else {
        format!("systemctl --user start {instance}.service")
    }
}
fn ticket(
    control: &Control,
    snapshot: Snapshot,
    action: Action,
    owner: String,
    now: u64,
    system: bool,
) -> Result<Value, Response> {
    let mut tickets = control.tickets.lock().unwrap_or_else(|e| e.into_inner());
    tickets.retain(|_, v| v.until > now);
    if tickets.len() >= 256 {
        return Err(error(
            StatusCode::TOO_MANY_REQUESTS,
            "confirmation_limit",
            "待确认请求过多，请稍后重试。",
        ));
    }
    let id = Uuid::new_v4();
    let (total, held) = snapshot.sessions;
    let mut result = json!({"backendId":snapshot.backend,"instance":snapshot.name,"action":action,"runningSessions":total,"heldSessions":held,"unheldSessions":total-held,"retainData":true,"confirmationId":id,"expiresAt":now+TTL});
    if action == Action::Stop {
        result["startCommand"] = json!(start_command(&snapshot.name, system));
    }
    tickets.insert(
        id,
        Confirmation {
            owner,
            action,
            until: now + TTL,
            snapshot,
        },
    );
    Ok(result)
}
fn consume(
    control: &Control,
    id: Uuid,
    owner: &str,
    action: Action,
    s: &Snapshot,
    now: u64,
) -> bool {
    let mut tickets = control.tickets.lock().unwrap_or_else(|e| e.into_inner());
    if !tickets
        .get(&id)
        .is_some_and(|t| t.owner == owner && t.action == action)
    {
        return false;
    }
    let t = tickets.remove(&id).unwrap();
    t.until > now && t.snapshot == *s
}
#[derive(Deserialize)]
pub struct Impact {
    action: Action,
}
pub async fn impact(
    State(s): State<Arc<crate::AppState>>,
    q: Result<Query<Impact>, axum::extract::rejection::QueryRejection>,
    req: Request,
) -> Response {
    if !direct(&s, &req) {
        return denied();
    }
    let Ok(Query(q)) = q else { return bad() };
    let Some(t) = target(&s.updater) else {
        return unavailable();
    };
    if !co_operates(&t, q.action) {
        return unavailable();
    }
    let owner = req
        .extensions()
        .get::<crate::storage::Credential>()
        .unwrap()
        .id
        .clone();
    if s.updater.updating_all()
        || s.updater.job_running()
        || s.updater.service.busy()
        || s.updater
            .downloading
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .is_some()
    {
        return busy();
    }
    let Some(ss) = snapshot(&s, &t) else {
        return failed();
    };
    match ticket(
        &s.updater.service,
        ss,
        q.action,
        owner,
        now_ms(),
        is_system_scope(),
    ) {
        Ok(v) => ([(header::CACHE_CONTROL, "no-store")], Json(v)).into_response(),
        Err(e) => e,
    }
}
fn bad() -> Response {
    error(StatusCode::BAD_REQUEST, "invalid_request", "请求格式有误。")
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Submit {
    confirmation_id: Uuid,
    request_id: String,
}
pub async fn stop(State(s): State<Arc<crate::AppState>>, req: Request) -> Response {
    submit(s, req, Action::Stop).await
}
pub async fn uninstall(State(s): State<Arc<crate::AppState>>, req: Request) -> Response {
    submit(s, req, Action::Uninstall).await
}
async fn submit(s: Arc<crate::AppState>, req: Request, action: Action) -> Response {
    if !direct(&s, &req) {
        return denied();
    }
    let Some(t) = target(&s.updater) else {
        return unavailable();
    };
    if !co_operates(&t, action) {
        return unavailable();
    }
    let Some(ingress) = req
        .extensions()
        .get::<axum::extract::ConnectInfo<crate::discovery::ingress::Ingress>>()
    else {
        return denied();
    };
    let Some(gate) = delivery::get(ingress.local, ingress.peer) else {
        return unavailable();
    };
    let owner = req
        .extensions()
        .get::<crate::storage::Credential>()
        .unwrap()
        .id
        .clone();
    let Ok(Ok(body)) = tokio::time::timeout(
        Duration::from_secs(5),
        axum::body::to_bytes(req.into_body(), 4096),
    )
    .await
    else {
        return bad();
    };
    let Ok(input) = serde_json::from_slice::<Submit>(&body) else {
        return bad();
    };
    if input.request_id.is_empty()
        || input.request_id.len() > 128
        || input.request_id.chars().any(char::is_control)
    {
        return bad();
    }
    tokio::task::spawn_blocking(move || prepare(&s, &t, owner, action, input, gate))
        .await
        .unwrap_or_else(|_| failed())
}
fn private_dir(p: &Path) -> io::Result<()> {
    match access::private_dir().create(p) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == io::ErrorKind::AlreadyExists && already_private(p)? => Ok(()),
        Err(e) => Err(e),
    }
}
/// 已經在的資料夾是不是只屬於這個程序的有效使用者（不是連結）。只有 Unix 看得出來；其他系統一律不算。
fn already_private(p: &Path) -> io::Result<bool> {
    #[cfg(unix)]
    {
        Ok(p.symlink_metadata()?.is_dir() && access::only_effective_mine(&p.metadata()?))
    }
    #[cfg(not(unix))]
    {
        let _ = p;
        Ok(false)
    }
}
fn write_private(p: &Path, b: &[u8]) -> io::Result<()> {
    let mut f = access::private_file(p)?;
    f.write_all(b)?;
    f.sync_all()
}
fn prepare(
    s: &crate::AppState,
    t: &Target,
    owner: String,
    action: Action,
    input: Submit,
    gate: Arc<delivery::Gate>,
) -> Response {
    let up = &s.updater;
    let _lock = up.lock.lock().unwrap_or_else(|e| e.into_inner());
    let key = format!("{:x}", Sha256::digest(input.request_id.as_bytes()));
    let dir = t.root().join(&key);
    let identity = format!(
        "{:x}",
        Sha256::digest(format!(
            "{}:{}:{}",
            owner,
            input.confirmation_id,
            action.word()
        ))
    );
    let binding = dir.join("binding");
    if dir.exists() {
        if fs::read_to_string(&binding).ok().as_deref() != Some(&identity) {
            return stale();
        }
        return replay(&t.name, &dir, &key, action, &gate);
    }
    if up.updating_all()
        || up.job_running()
        || up.service.busy()
        || up
            .downloading
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .is_some()
    {
        return busy();
    }
    let Some(ss) = snapshot(s, t) else {
        return failed();
    };
    if !consume(
        &up.service,
        input.confirmation_id,
        &owner,
        action,
        &ss,
        now_ms(),
    ) {
        return stale();
    }
    let setup = (|| -> io::Result<()> {
        private_dir(&t.root())?;
        access::private_dir().create(&dir)?;
        write_private(&binding, identity.as_bytes())?;
        write_private(
            &dir.join("request"),
            format!("{}\n{}\n{}\n{}\n", key, t.name, t.release, action.word()).as_bytes(),
        )?;
        let tool = dir.join("worker");
        fs::copy(t.script(), &tool)?;
        access::set_mode(&tool, 0o700)?;
        let mut cmd = Command::new("/bin/bash");
        cmd.env_clear().env("PATH", "/usr/bin:/bin");
        for k in [
            "HOME",
            "XDG_DATA_HOME",
            "XDG_CONFIG_HOME",
            "XDG_STATE_HOME",
            "XDG_RUNTIME_DIR",
        ] {
            if let Some(v) = std::env::var_os(k) {
                cmd.env(k, v);
            }
        }
        let mut child = cmd
            .arg(&tool)
            .args(["--name", &t.name, "service-enqueue", &key])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()?;
        let start = std::time::Instant::now();
        let mut exited = false;
        while start.elapsed() < Duration::from_secs(8) {
            if !exited {
                if let Some(status) = child.try_wait()? {
                    if !status.success() {
                        break;
                    }
                    exited = true
                }
            }
            if matches!(
                fs::read_to_string(dir.join("state"))
                    .unwrap_or_default()
                    .trim(),
                "busy" | "failed" | "cancelled"
            ) {
                break;
            }
            if exited
                && fs::read_to_string(dir.join("state"))
                    .unwrap_or_default()
                    .trim()
                    == "ready"
            {
                return Ok(());
            }
            std::thread::sleep(Duration::from_millis(25));
        }
        if !exited {
            let _ = child.kill();
            let _ = child.wait();
        }
        Err(io::Error::other("外部工作未就绪"))
    })();
    if setup.is_err() {
        let state = receipt_state(&dir);
        let reason = match state.as_str() {
            "busy" => "busy",
            "cancelled" => "changed",
            _ => "failed",
        };
        let _ = write_private(&dir.join("abort"), reason.as_bytes());
        return reason_error(reason);
    }
    if !confirm_ready(&dir, &ss, snapshot(s, t).as_ref()) {
        return stale();
    }
    if write_private(&dir.join("admitted"), b"accepted").is_err() {
        let _ = write_private(&dir.join("abort"), b"failed");
        return failed();
    }
    *up.service.active.lock().unwrap_or_else(|e| e.into_inner()) = Some(dir.clone());
    accepted(&t.name, &dir, &key, action, &gate)
}
fn confirm_ready(dir: &Path, original: &Snapshot, current: Option<&Snapshot>) -> bool {
    if current == Some(original) {
        true
    } else {
        let _ = write_private(&dir.join("abort"), b"changed");
        false
    }
}
fn reason_error(reason: &str) -> Response {
    match reason {
        "changed" | "cancelled" => stale(),
        "busy" => busy(),
        _ => failed(),
    }
}
fn replay(
    instance: &str,
    dir: &Path,
    key: &str,
    action: Action,
    gate: &delivery::Gate,
) -> Response {
    let state = receipt_state(dir);
    if let Ok(reason) = fs::read_to_string(dir.join("abort")) {
        // 舊版 busy 也寫 failed；worker 的明確鎖衝突優先。
        return reason_error(if state == "busy" {
            "busy"
        } else {
            reason.trim()
        });
    }
    if !dir.join("admitted").is_file() {
        return reason_error(&state);
    }
    match state.as_str() {
        "ready" => accepted(instance, dir, key, action, gate),
        "running" | "completed" => (
            StatusCode::ACCEPTED,
            [(header::CACHE_CONTROL, "no-store")],
            Json(receipt(
                instance,
                dir,
                key,
                action,
                &state,
                is_system_scope(),
            )),
        )
            .into_response(),
        _ => reason_error(&state),
    }
}
fn receipt(
    instance: &str,
    dir: &Path,
    key: &str,
    action: Action,
    state: &str,
    system: bool,
) -> Value {
    let unit = format!("{instance}-maint-{}.service", &key[..16.min(key.len())]);
    let (prefix, scope) = if system {
        ("sudo ", "")
    } else {
        ("", " --user")
    };
    let path = dir.join("state");
    let path = path.to_string_lossy().replace('\'', "'\"'\"'");
    let mut body = json!({
        "operationId": key,
        "state": state,
        "action": action,
        "recovery": "ssh",
        "unit": unit,
        "statusCommand": format!("{prefix}systemctl{scope} status {unit}"),
        "journalCommand": format!("{prefix}journalctl{scope} -u {unit}"),
        "receiptCommand": format!("{prefix}cat -- '{path}'")
    });
    if action == Action::Stop {
        body["startCommand"] = json!(start_command(instance, system));
    }
    body
}
fn accepted(
    instance: &str,
    dir: &Path,
    key: &str,
    action: Action,
    gate: &delivery::Gate,
) -> Response {
    // HTTP/1.1 允許管線化。加上每次回應專有的 JSON 尾端空白，避免之前的其他回應
    // 恰好包含相同收據文字而提早觸發；解碼後的物件仍完全相同。
    let mut payload =
        receipt(instance, dir, key, action, "accepted", is_system_scope()).to_string();
    let nonce = Uuid::new_v4().as_u128();
    for bit in 0..128 {
        payload.push(if nonce & (1 << bit) == 0 { ' ' } else { '\t' });
    }
    let bytes = Bytes::from(payload);
    let ack = delivery::acknowledged(gate, &bytes);
    let dir = dir.to_owned();
    tokio::spawn(async move {
        if matches!(
            tokio::time::timeout(Duration::from_secs(12), ack).await,
            Ok(Ok(()))
        ) {
            let _ = tokio::task::spawn_blocking(move || {
                write_private(&dir.join("release"), b"accepted")
            })
            .await;
        }
    });
    (
        StatusCode::ACCEPTED,
        [
            (header::CONTENT_TYPE, "application/json"),
            (header::CACHE_CONTROL, "no-store"),
            (header::CONTENT_ENCODING, "identity"),
        ],
        Body::from(bytes),
    )
        .into_response()
}

#[cfg(test)]
mod tests {
    use super::*;
    fn sample() -> Snapshot {
        Snapshot {
            backend: "fixture".into(),
            name: "one".into(),
            sessions: (2, 1),
        }
    }
    #[test]
    fn receipt_and_ticket_commands_follow_instance_scope_and_action() {
        let dir = tempfile::tempdir().unwrap();
        // 即使磁碟上的 unit 檔遭竄改或不存在，單元名仍由實例名與操作編號前 16 位推導，不退回 64 位舊名。
        fs::write(dir.path().join("unit"), "other.service").unwrap();
        let key = "abcdef0123456789".repeat(4);
        let path = dir.path().join("state");
        let unit = "alpha-maint-abcdef0123456789.service";
        let control = Control::default();
        let snap = Snapshot {
            backend: "fixture".into(),
            name: "alpha".into(),
            sessions: (2, 1),
        };
        for (system, prefix, scope, expected_start) in [
            (true, "sudo ", "", "sudo systemctl start alpha.service"),
            (false, "", " --user", "systemctl --user start alpha.service"),
        ] {
            let stop_receipt =
                receipt("alpha", dir.path(), &key, Action::Stop, "completed", system);
            assert_eq!(stop_receipt["unit"], unit);
            assert_eq!(
                stop_receipt["statusCommand"],
                format!("{prefix}systemctl{scope} status {unit}")
            );
            assert_eq!(
                stop_receipt["journalCommand"],
                format!("{prefix}journalctl{scope} -u {unit}")
            );
            assert_eq!(
                stop_receipt["receiptCommand"],
                format!("{prefix}cat -- '{}'", path.display())
            );
            assert_eq!(stop_receipt["startCommand"], expected_start);

            let uninstall_receipt = receipt(
                "alpha",
                dir.path(),
                &key,
                Action::Uninstall,
                "completed",
                system,
            );
            assert_eq!(uninstall_receipt["unit"], unit);
            assert_eq!(
                uninstall_receipt["statusCommand"],
                format!("{prefix}systemctl{scope} status {unit}")
            );
            assert_eq!(
                uninstall_receipt["journalCommand"],
                format!("{prefix}journalctl{scope} -u {unit}")
            );
            assert_eq!(
                uninstall_receipt["receiptCommand"],
                format!("{prefix}cat -- '{}'", path.display())
            );
            assert!(
                uninstall_receipt.get("startCommand").is_none(),
                "卸載收據不得包含 startCommand"
            );

            let stop_impact = ticket(
                &control,
                snap.clone(),
                Action::Stop,
                "owner".into(),
                10,
                system,
            )
            .unwrap();
            assert_eq!(stop_impact["startCommand"], expected_start);

            let uninstall_impact = ticket(
                &control,
                snap.clone(),
                Action::Uninstall,
                "owner".into(),
                10,
                system,
            )
            .unwrap();
            assert!(
                uninstall_impact.get("startCommand").is_none(),
                "卸載影響回應不得包含 startCommand"
            );
        }
    }
    #[test]
    fn lifecycle_confirmation_is_bound_and_expires() {
        let control = Control::default();
        let s = sample();
        let new = || {
            let result =
                ticket(&control, s.clone(), Action::Stop, "user".into(), 10, false).unwrap();
            assert_eq!(result["runningSessions"], 2);
            assert_eq!(result["heldSessions"], 1);
            assert_eq!(result["startCommand"], "systemctl --user start one.service");
            Uuid::parse_str(result["confirmationId"].as_str().unwrap()).unwrap()
        };
        let id = new();
        assert!(!consume(&control, id, "other", Action::Stop, &s, 11));
        assert!(!consume(&control, id, "user", Action::Uninstall, &s, 11));
        assert!(!consume(&control, id, "user", Action::Stop, &s, 10 + TTL));
        let id = new();
        let mut changed = s.clone();
        changed.sessions.0 -= 1;
        assert!(!consume(&control, id, "user", Action::Stop, &changed, 20));
        let id = new();
        assert!(consume(&control, id, "user", Action::Stop, &s, 11));
        assert!(!consume(&control, id, "user", Action::Stop, &s, 12));
    }
    #[tokio::test]
    async fn lifecycle_handoff_replay_and_busy_use_fake_tool() {
        let tmp = tempfile::tempdir().unwrap();
        let s = crate::AppState::for_test(tmp.path());
        let t = Target {
            app: tmp.path().join("demo"),
            name: "demo".into(),
            release: "v1".into(),
        };
        fs::create_dir_all(t.script().parent().unwrap()).unwrap();
        fs::write(t.script(), "printf ready > \"${0%/*}/state\"\n").unwrap();
        let new = || {
            Uuid::parse_str(
                ticket(
                    &s.updater.service,
                    snapshot(&s, &t).unwrap(),
                    Action::Stop,
                    "owner".into(),
                    now_ms(),
                    is_system_scope(),
                )
                .unwrap()["confirmationId"]
                    .as_str()
                    .unwrap(),
            )
            .unwrap()
        };
        let run = |id, key: &str| {
            prepare(
                &s,
                &t,
                "owner".into(),
                Action::Stop,
                Submit {
                    confirmation_id: id,
                    request_id: key.into(),
                },
                Arc::new(delivery::Gate::default()),
            )
        };
        let id = new();
        let result = run(id, "first");
        assert_eq!(result.status(), 202);
        let body = axum::body::to_bytes(result.into_body(), 2048)
            .await
            .unwrap();
        let replay = run(id, "first");
        let op: Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(
            op["startCommand"],
            start_command(&t.name, is_system_scope())
        );
        assert_eq!(
            serde_json::from_slice::<Value>(
                &axum::body::to_bytes(replay.into_body(), 2048)
                    .await
                    .unwrap()
            )
            .unwrap(),
            op
        );
        let dir = t.root().join(op["operationId"].as_str().unwrap());
        assert!(!dir.join("release").exists(), "未送出不能放行");
        assert_eq!(run(new(), "second").status(), 409);
        fs::write(dir.join("state"), "completed").unwrap();
        for (phase, status) in [("busy", 409), ("failed", 503)] {
            fs::write(
                t.script(),
                format!("printf %s {phase} > \"${{0%/*}}/state\"\n"),
            )
            .unwrap();
            let id = new();
            let started = std::time::Instant::now();
            assert_eq!(run(id, phase).status(), status);
            assert!(
                started.elapsed() < Duration::from_secs(5),
                "已有工作結果仍等待啟動期限"
            );
            assert_eq!(run(id, phase).status(), status);
        }
        fs::write(t.script(), "exit 1\n").unwrap();
        assert_eq!(run(new(), "enqueue-failure").status(), 503);
        *s.updater.downloading.lock().unwrap() = Some("busy".into());
        assert_eq!(run(new(), "download").status(), 409);
        // 模擬下載狀態鎖被 poison 後，仍不 panic 並正確回傳忙碌。
        let state_for_poison = Arc::clone(&s);
        let _ = std::thread::spawn(move || {
            let _guard = state_for_poison.updater.downloading.lock().unwrap();
            panic!("intentional poison for test");
        })
        .join();
        assert_eq!(run(new(), "poisoned-download").status(), 409);
    }
    #[test]
    fn lifecycle_scope_and_release_cache() {
        assert!(scope_matches("alpha", 0, "0::/system.slice/alpha.service"));
        assert!(!scope_matches(
            "alpha",
            1001,
            "0::/system.slice/alpha.service"
        ));
        let user = "0::/user.slice/user-1001.slice/user@1001.service/app.slice/alpha.service";
        assert!(scope_matches("alpha", 1001, user));
        assert!(!scope_matches("alpha", 0, user));
        assert!(!scope_matches("beta", 1001, user));
        let tmp = tempfile::tempdir().unwrap();
        for (release, content, flags) in [
            ("one", "cmd_service_enqueue() {", (true, false)),
            (
                "two",
                "cmd_service_enqueue() {\n# tap-code-capability: uninstall-inherited-lock-v1",
                (true, true),
            ),
        ] {
            let t = Target {
                app: tmp.path().into(),
                name: "alpha".into(),
                release: release.into(),
            };
            fs::create_dir_all(t.script().parent().unwrap()).unwrap();
            fs::write(t.script(), content).unwrap();
            assert_eq!(script_capabilities(&t), flags);
            assert_eq!(script_capabilities(&t), flags);
        }
    }
    #[tokio::test]
    async fn lifecycle_replay_after_restart() {
        let tmp = tempfile::tempdir().unwrap();
        let t = Target {
            app: tmp.path().join("alpha"),
            name: "alpha".into(),
            release: "v2".into(),
        };
        let key = format!("{:x}", Sha256::digest(b"existing"));
        let dir = t.root().join(&key);
        fs::create_dir_all(&dir).unwrap();
        let id = Uuid::new_v4();
        fs::write(
            dir.join("binding"),
            format!("{:x}", Sha256::digest(format!("owner:{id}:stop"))),
        )
        .unwrap();
        fs::write(dir.join("admitted"), "").unwrap();
        let core = crate::AppState::for_test(tmp.path());
        let retry = || {
            prepare(
                &core,
                &t,
                "owner".into(),
                Action::Stop,
                Submit {
                    request_id: "existing".into(),
                    confirmation_id: id,
                },
                Default::default(),
            )
        };
        for (disk, status, value) in [
            ("cancelled", 409, "confirmation_changed"),
            ("busy", 409, "service_busy"),
            ("failed", 503, "service_job_unavailable"),
            ("completed", 202, "completed"),
            ("running", 202, "running"),
        ] {
            fs::write(dir.join("state"), disk).unwrap();
            let r = retry();
            assert_eq!(r.status(), status);
            let v: Value =
                serde_json::from_slice(&axum::body::to_bytes(r.into_body(), 4096).await.unwrap())
                    .unwrap();
            assert_eq!(v[if status == 202 { "state" } else { "code" }], value);
            assert!(!dir.join("release").exists());
        }
        let mut changed = sample();
        changed.sessions = (3, 1);
        assert!(!confirm_ready(&dir, &sample(), Some(&changed)));
        assert_eq!(retry().status(), 409);
        fs::remove_file(dir.join("abort")).unwrap();
        fs::write(dir.join("live.lock"), "").unwrap();
        *core.updater.service.active.lock().unwrap() = Some(dir.clone());
        assert!(!core.updater.service.busy());
        assert_eq!(
            fs::read_to_string(dir.join("state")).unwrap().trim(),
            "failed"
        );
    }
    #[tokio::test]
    async fn lifecycle_socket_flush_releases_only_complete_reply() {
        use tokio::io::AsyncWriteExt;
        let (tx, _rx) = tokio::io::duplex(256);
        let a = "127.0.0.1:31001".parse().unwrap();
        let b = "127.0.0.1:31002".parse().unwrap();
        let mut socket = delivery::DeliveryIo::new(tx, a, b);
        let g = delivery::get(a, b).unwrap();
        let mut ack = delivery::acknowledged(&g, b"expected");
        socket.write_all(b"expo").await.unwrap();
        socket.flush().await.unwrap();
        assert!(ack.try_recv().is_err());
        socket.write_all(b"expe").await.unwrap();
        socket.flush().await.unwrap();
        assert!(ack.try_recv().is_err());
        socket.write_all(b"cted").await.unwrap();
        assert!(ack.try_recv().is_err());
        socket.flush().await.unwrap();
        ack.await.unwrap();
    }
}

#[cfg(test)]
mod wire_tests {
    use super::*;
    #[tokio::test]
    async fn lifecycle_real_http_response_is_flushed_before_gate_opens() {
        use crate::discovery::ingress::{Entry, Ingress, TaggedListener};
        use axum::{extract::ConnectInfo, routing::get, Router};
        let dir = tempfile::tempdir().unwrap();
        let op = dir.path().to_owned();
        let socket = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = socket.local_addr().unwrap();
        let router = Router::new().route(
            "/",
            get(move |ConnectInfo(i): ConnectInfo<Ingress>| async move {
                let gate = delivery::get(i.local, i.peer).unwrap();
                accepted("fixture", &op, "synthetic", Action::Stop, &gate)
            }),
        );
        let task = tokio::spawn(async move {
            axum::serve(
                TaggedListener::new(socket, Entry::Main),
                router.into_make_service_with_connect_info::<Ingress>(),
            )
            .await
            .unwrap()
        });
        let response = reqwest::get(format!("http://{addr}/")).await.unwrap();
        assert_eq!(response.status(), 202);
        let b = response.bytes().await.unwrap();
        assert_eq!(
            serde_json::from_slice::<Value>(&b).unwrap()["operationId"],
            "synthetic"
        );
        tokio::time::timeout(Duration::from_secs(2), async {
            while !dir.path().join("release").exists() {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .unwrap();
        task.abort();
        let _ = task.await;
    }
}
