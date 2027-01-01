//! 附屬終端：右側欄「终端」分頁在會話底下開的 shell（`parent` 是主會話的 ID），在專案目錄裡
//! 跑測試、看日誌，不必離開對話。它們不出現在任何一般清單裡（會話欄、標籤列、搜尋、提醒、
//! 推送都看 `Manager::list` 與工作區事件的 `session`），另由 `shells` 依主會話列出、工作區事件
//! 另外送 `shells`／`shell`。主會話刪除或隱藏時一起結束並刪除；主會話的 CLI 結束時照樣留著；
//! 主會話恢復成新的執行時跟過去。
//!
//! 數量：不算進 16 個會話的上限（看不見的東西不該讓你開不了新會話），每個主會話最多 `LIMIT` 個；
//! 已結束的也佔一個位置，直到關掉或重新打開。
use super::{Launch, Manager, Runtime};
use crate::storage::SessionInfo;
use anyhow::{bail, Context, Result};
use serde_json::Value;
use std::{
    collections::{HashMap, HashSet},
    sync::{Arc, Mutex},
};
use uuid::Uuid;

/// 每個會話最多幾個附屬終端。
pub const LIMIT: usize = 4;

/// 開終端的請求一個一個來：數量的檢查與建立之間不會插進另一個。
static OPENING: Mutex<()> = Mutex::new(());

/// 附屬終端的名稱是「终端 N」：N 取還沒用掉的最小號碼（關掉 1 號再開，新的又是 1 號），
/// 重新打開沿用原來的號碼，分頁裡的位置不變。
fn ordinal(title: &str) -> Option<u32> {
    title.strip_prefix("终端 ")?.parse().ok()
}

pub fn next_title(siblings: &[SessionInfo]) -> String {
    let used = siblings
        .iter()
        .filter_map(|shell| ordinal(&shell.title))
        .collect::<HashSet<_>>();
    let number = (1..).find(|number| !used.contains(number)).unwrap_or(1);
    format!("终端 {number}")
}

/// 殼層起來（畫出提示字元，有了輸出）才把命令打進去、按回車，最多等 3 秒：有的殼層會吃掉太早打的字。
fn type_in(runtime: Arc<Runtime>, command: &str) {
    let line = format!("{command}\r");
    std::thread::spawn(move || {
        let start = std::time::Instant::now();
        while runtime.output_at.load(std::sync::atomic::Ordering::Relaxed) == 0
            && start.elapsed() < std::time::Duration::from_secs(3)
        {
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        std::thread::sleep(std::time::Duration::from_millis(150));
        let _ = runtime.write(line.as_bytes());
    });
}

/// 依號碼排，號碼相同（不該發生）或沒有號碼的依建立先後。
fn arrange(shells: &mut [SessionInfo]) {
    shells.sort_by_key(|shell| (ordinal(&shell.title).unwrap_or(u32::MAX), shell.created_at));
}

impl Manager {
    /// 這個會話的附屬終端（依號碼排）；仍在記憶體中的改用即時狀態。
    pub fn shells(&self, parent: &str) -> Result<Vec<Value>> {
        Uuid::parse_str(parent).context("会话不存在")?;
        self.store.session(parent).context("会话不存在")?;
        self.shell_snapshots(self.store.companions(Some(parent))?)
    }

    /// 全部的附屬終端：工作區事件連上時與清單變了時整份送出，頁面依 `parent` 分給各會話。
    pub fn all_shells(&self) -> Result<Vec<Value>> {
        self.shell_snapshots(self.store.companions(None)?)
    }

    fn shell_snapshots(&self, mut stored: Vec<SessionInfo>) -> Result<Vec<Value>> {
        arrange(&mut stored);
        stored
            .into_iter()
            .map(|info| match self.live_runtime(&info.id) {
                Some(runtime) => Ok(runtime.snapshot()),
                None => Ok(serde_json::to_value(&info)?),
            })
            .collect()
    }

    /// 在會話底下開一個終端。`reopen` 給同一個會話底下的另一個終端（通常已經結束）：
    /// 開新的取代它，號碼與位置不變，舊的連同輸出回放一起刪掉。專案動作（狀態列的「动作」）帶著
    /// `title`（動作的名稱，當終端的名稱）與 `command`：殼層起來就把命令打進去，像你自己打的一樣。
    pub fn open_shell(
        &self,
        parent: &str,
        cols: Option<u16>,
        rows: Option<u16>,
        reopen: Option<&str>,
        title: Option<&str>,
        command: Option<&str>,
    ) -> Result<SessionInfo> {
        let _opening = OPENING
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        Uuid::parse_str(parent).context("会话不存在")?;
        let main = self.store.session(parent).context("会话不存在")?;
        // 終端會話本身就是 shell，不需要再開；附屬終端底下也不能再開。
        if main.parent.is_some() || main.agent == "shell" {
            bail!("终端会话不需要另开终端");
        }
        if self.store.session_hidden()?.contains_key(parent) {
            bail!("会话已隐藏");
        }
        let siblings = self.store.companions(Some(parent))?;
        let replaced = match reopen {
            Some(id) => Some(
                siblings
                    .iter()
                    .find(|shell| shell.id == id)
                    .cloned()
                    .context("终端不存在")?,
            ),
            None => None,
        };
        if replaced.is_none() && siblings.len() >= LIMIT {
            bail!("每个会话最多开 {LIMIT} 个终端");
        }
        let title = match (&replaced, title) {
            (Some(shell), _) => shell.title.clone(),
            (None, Some(title)) => title.to_string(),
            (None, None) => next_title(&siblings),
        };
        // 工作目錄跟著主會話：在 worktree 裡的就開在同一個 worktree（`launch_worktree` 沿用
        // 主會話的），否則是專案目錄。
        let info = self.create(Launch {
            project_id: main.project_id,
            agent: "shell".into(),
            args: Vec::new(),
            title: Some(title),
            cols,
            rows,
            initial_prompt: None,
            replaces: None,
            worktree: None,
            parent: Some(parent.into()),
            fork_of: None,
            compare: None,
            origin: None,
            review_of: None,
            automation: None,
            aside: false,
            profile: None,
            ..Default::default()
        })?;
        if let Some(old) = replaced {
            let _ = self.remove(&old.id);
        }
        if let Some(command) = command {
            let runtime = self.live.lock().unwrap().get(&info.id).cloned();
            if let Some(runtime) = runtime {
                type_in(runtime, command);
            }
        }
        self.catalog_changed();
        Ok(info)
    }

    /// 在會話底下已經開著的終端裡再跑一次命令（再按一次專案動作，而它的終端在等輸入）：像你自己打的一樣
    /// 打進去、按回車。前景還有程式在跑（開發伺服器、還沒跑完的測試）時不打，免得打進那個程式裡。
    pub fn run_in_shell(&self, parent: &str, shell: &str, command: &str) -> Result<()> {
        Uuid::parse_str(parent).context("会话不存在")?;
        let siblings = self.store.companions(Some(parent))?;
        if !siblings.iter().any(|item| item.id == shell) {
            bail!("终端不存在");
        }
        let runtime = self
            .live
            .lock()
            .unwrap()
            .get(shell)
            .cloned()
            .context("终端已关闭")?;
        if runtime.info.lock().unwrap().status != "running" {
            bail!("终端已关闭");
        }
        if let Some(program) = runtime.foreground() {
            bail!("终端中的 {program} 仍在运行");
        }
        type_in(runtime, command);
        Ok(())
    }

    /// 主會話刪除或隱藏：它的附屬終端一起結束並刪除（清單由呼叫端通知一次）。傳回是否有任一附屬終端影響團隊歸屬。
    pub(super) fn remove_shells(&self, parent: &str) -> bool {
        let mut team_affected = false;
        for shell_id in self.store.companion_ids(parent).unwrap_or_default() {
            if let Ok(affected) = self.remove_without_sync(&shell_id) {
                team_affected |= affected;
            }
        }
        team_affected
    }

    /// 主會話恢復成新的執行（`replaces`）：附屬終端改掛到新的會話底下，還在跑的不中斷。
    /// 呼叫端（`create`）鎖著 `live`，所以直接傳進來。
    pub(super) fn adopt_shells(&self, live: &HashMap<String, Arc<Runtime>>, from: &str, to: &str) {
        for mut shell in self.store.companions(Some(from)).unwrap_or_default() {
            match live.get(&shell.id) {
                Some(runtime) => {
                    let mut info = runtime.info.lock().unwrap();
                    info.parent = Some(to.into());
                    let _ = self.store.update_session(&info);
                    drop(info);
                    runtime.touch();
                }
                None => {
                    shell.parent = Some(to.into());
                    let _ = self.store.update_session(&shell);
                }
            }
        }
    }
}

impl Runtime {
    /// 終端前景正在跑的程式（不是殼層自己在等你輸入）：關掉終端之前先問一聲。傳回程式名稱。
    /// 前景行程群組和殼層不同就是有程式在跑（殼層開著工作控制時，每個前景工作自成一組）。
    pub fn foreground(&self) -> Option<String> {
        #[cfg(unix)]
        {
            let shell = i32::try_from(self.pid?).ok()?;
            let group = match self.master.lock().unwrap().as_ref() {
                Some(master) => master.process_group_leader()?,
                // 保管程序拿著終端（見 holder.rs）：問系統殼層的終端前景行程群組。
                None => i32::try_from(crate::system::foreground_group(self.pid?)?).ok()?,
            };
            if group == shell {
                return None;
            }
            let name = crate::system::name(u32::try_from(group).ok()?);
            Some(name.unwrap_or_else(|| "程序".into()))
        }
        #[cfg(windows)]
        {
            let shell = self.pid?;
            let self_pid = std::process::id();
            let session_id = self.info.lock().unwrap().id.clone();
            let job = crate::system::job::get(&session_id)?;
            for pid in job.members().ok()? {
                if pid == 0 || pid == shell || pid == self_pid {
                    continue;
                }
                if !crate::system::alive(pid) {
                    continue;
                }
                let name = crate::system::name(pid);
                if let Some(ref exe) = name {
                    if exe.eq_ignore_ascii_case("conhost")
                        || exe.eq_ignore_ascii_case("conhost.exe")
                        || exe.eq_ignore_ascii_case("openconsole")
                        || exe.eq_ignore_ascii_case("openconsole.exe")
                    {
                        continue;
                    }
                }
                return Some(name.unwrap_or_else(|| "运行中的程序".into()));
            }
            None
        }
        #[cfg(not(any(unix, windows)))]
        {
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{native::Native, storage::Store};
    use std::{
        fs,
        time::{Duration, Instant},
    };

    struct Fixture {
        _directory: tempfile::TempDir,
        manager: Manager,
        store: Arc<Store>,
        project_id: String,
    }

    /// 測試沒過、中途停下時也收掉開過的終端。
    impl Drop for Fixture {
        fn drop(&mut self) {
            self.manager.shutdown();
        }
    }

    fn fixture() -> Fixture {
        let directory = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(&directory.path().join("data")).unwrap());
        let app = directory.path().join("app");
        fs::create_dir_all(&app).unwrap();
        let project = store.add_project("应用", app.to_str().unwrap()).unwrap();
        let native = Arc::new(Native::new(
            directory.path().join("claude"),
            directory.path().join("codex"),
        ));
        Fixture {
            manager: Manager::new(directory.path().join("replay"), Arc::clone(&store), native),
            store,
            project_id: project.id,
            _directory: directory,
        }
    }

    /// 存一個已結束的會話（沒有進程）。
    fn stored(fixture: &Fixture, agent: &str, parent: Option<&str>, title: &str) -> SessionInfo {
        let info = SessionInfo {
            context_window: None,
            directory: None,
            origin: None,
            review_of: None,
            automation: None,
            aside: false,
            hibernated: false,
            team_id: None,
            team_name: None,
            member_name: None,
            owner_backend_id: None,
            owner_project_id: None,
            pool_share_id: None,
            pool_replica_id: None,
            id: Uuid::new_v4().to_string(),
            project_id: fixture.project_id.clone(),
            title: title.into(),
            agent: agent.into(),
            executable: agent.into(),
            args: vec![],
            created_at: 1_767_225_600_000,
            status: "exited".into(),
            exit_code: Some(0),
            terminal_title: None,
            agent_session_id: None,
            replaces: None,
            worktree: None,
            parent: parent.map(String::from),
            compare: None,
            profile: None,
            interrupted_at: None,
        };
        fixture.store.save_session(&info).unwrap();
        info
    }

    fn ids(values: &[Value]) -> Vec<String> {
        values
            .iter()
            .map(|value| value["id"].as_str().unwrap().to_string())
            .collect()
    }

    fn titles(values: &[Value]) -> Vec<String> {
        values
            .iter()
            .map(|value| value["title"].as_str().unwrap().to_string())
            .collect()
    }

    /// 應該被拒絕的請求：傳回原因（`SessionInfo` 沒有 Debug，不能直接 unwrap_err）。
    fn refused(result: Result<SessionInfo>) -> String {
        match result {
            Ok(info) => panic!("不该成功：{}", info.id),
            Err(error) => error.to_string(),
        }
    }

    /// 輪詢到條件成立。整套測試平行跑時開殼層、收尾都較慢，最多等 30 秒（原本 5 秒偶爾不夠）。
    fn wait_until(mut done: impl FnMut() -> bool) -> bool {
        let deadline = Instant::now() + Duration::from_secs(30);
        while Instant::now() < deadline {
            if done() {
                return true;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        false
    }

    #[test]
    fn titles_take_the_smallest_free_number() {
        let fixture = fixture();
        let shell = |title: &str| stored(&fixture, "shell", Some("p"), title);
        assert_eq!(next_title(&[]), "终端 1");
        assert_eq!(next_title(&[shell("终端 1"), shell("终端 2")]), "终端 3");
        // 關掉 1 號之後再開，新的又是 1 號。
        assert_eq!(next_title(&[shell("终端 2"), shell("终端 3")]), "终端 1");
        assert_eq!(next_title(&[shell("别的名字")]), "终端 1");
        let mut list = vec![shell("终端 3"), shell("别的名字"), shell("终端 1")];
        arrange(&mut list);
        let order = list.iter().map(|s| s.title.as_str()).collect::<Vec<_>>();
        assert_eq!(order, ["终端 1", "终端 3", "别的名字"]);
    }

    #[test]
    fn companion_shells_stay_out_of_the_session_list() {
        let fixture = fixture();
        let main = stored(&fixture, "claude", None, "主会话");
        let other = stored(&fixture, "codex", None, "另一个");
        let second = stored(&fixture, "shell", Some(&main.id), "终端 2");
        let first = stored(&fixture, "shell", Some(&main.id), "终端 1");
        let elsewhere = stored(&fixture, "shell", Some(&other.id), "终端 1");

        let listed = fixture.manager.list().unwrap();
        let mut listed = ids(&listed);
        listed.sort();
        let mut expected = vec![main.id.clone(), other.id.clone()];
        expected.sort();
        assert_eq!(listed, expected);
        // 依主會話列出，依號碼排；全部的一次送出時也帶著 parent，頁面自己分。
        let shells = fixture.manager.shells(&main.id).unwrap();
        assert_eq!(ids(&shells), [first.id.clone(), second.id.clone()]);
        assert_eq!(shells[0]["parent"], main.id.as_str());
        assert_eq!(
            ids(&fixture.manager.shells(&other.id).unwrap()),
            [elsewhere.id.clone()]
        );
        assert_eq!(fixture.manager.all_shells().unwrap().len(), 3);
        assert!(fixture.manager.shells(&Uuid::new_v4().to_string()).is_err());
        assert!(fixture.manager.shells("../etc").is_err());
    }

    #[test]
    fn shells_open_in_the_project_and_end_with_their_session() {
        let fixture = fixture();
        let main = stored(&fixture, "claude", None, "主会话");
        let first = fixture
            .manager
            .open_shell(&main.id, Some(60), Some(20), None, None, None)
            .unwrap();
        let second = fixture
            .manager
            .open_shell(&main.id, None, None, None, None, None)
            .unwrap();
        assert_eq!(first.parent.as_deref(), Some(main.id.as_str()));
        assert_eq!(
            (first.agent.as_str(), first.status.as_str()),
            ("shell", "running")
        );
        assert_eq!(
            titles(&fixture.manager.shells(&main.id).unwrap()),
            ["终端 1", "终端 2"]
        );
        // 執行中的附屬終端也不在會話清單裡（推給頁面的快照帶著 parent）。
        assert_eq!(ids(&fixture.manager.list().unwrap()), [main.id.clone()]);
        let runtime = fixture.manager.find(&first.id).unwrap();
        assert_eq!(runtime.snapshot()["parent"], main.id.as_str());
        // 殼層在等輸入：沒有前景程式。先等兩個殼層都回到提示字元：剛啟動時收到結束的訊號偶爾不結束
        // （見 `Runtime::wait_shell_ready`）。
        runtime.wait_shell_ready();
        fixture.manager.find(&second.id).unwrap().wait_shell_ready();
        assert!(wait_until(|| runtime.foreground().is_none()));

        // 主會話的 CLI 結束（這裡本來就沒在跑）不影響它們；刪掉主會話時一起結束並刪除。
        fixture.manager.delete(&main.id).unwrap();
        assert!(fixture.store.session(&first.id).is_err());
        assert!(fixture.store.session(&second.id).is_err());
        assert!(fixture.store.companions(None).unwrap().is_empty());
        assert!(!fixture.manager.root.join(&first.id).exists());
        assert!(fixture.manager.live.lock().unwrap().is_empty());
        // 進程收到結束訊號後自己收尾。
        assert!(
            wait_until(|| runtime.info.lock().unwrap().status == "exited"),
            "删除主会话后终端未结束"
        );
    }

    #[test]
    fn an_action_opens_a_shell_named_after_it_and_types_its_command() {
        let fixture = fixture();
        let main = stored(&fixture, "claude", None, "主会话");
        let shell = fixture
            .manager
            .open_shell(
                &main.id,
                Some(80),
                Some(20),
                None,
                Some("测试"),
                Some("echo tap-action-$((40+2))"),
            )
            .unwrap();
        assert_eq!(shell.title, "测试");
        // 動作的終端不佔「终端 N」的號碼：再開一個一般的還是 1 號。
        let plain = fixture
            .manager
            .open_shell(&main.id, None, None, None, None, None)
            .unwrap();
        assert_eq!(plain.title, "终端 1");
        // 殼層起來後命令打進去、跑了：輸出裡有算出來的 42（打進去的字是 $((40+2))）。
        let runtime = fixture.manager.find(&shell.id).unwrap();
        assert!(wait_until(|| String::from_utf8_lossy(
            &runtime.recent_output()
        )
        .contains("tap-action-42")));
        // 再按一次動作（重新打開）：名稱與位置不變，照樣打進命令。
        let again = fixture
            .manager
            .open_shell(
                &main.id,
                None,
                None,
                Some(&shell.id),
                None,
                Some("echo again-$((1+1))"),
            )
            .unwrap();
        assert_eq!(again.title, "测试");
        let rerun = fixture.manager.find(&again.id).unwrap();
        assert!(wait_until(|| String::from_utf8_lossy(
            &rerun.recent_output()
        )
        .contains("again-2")));
        assert_eq!(
            titles(&fixture.manager.shells(&main.id).unwrap()),
            ["终端 1", "测试"]
        );
        // 終端還開著、在等輸入：再按一次就在同一個終端裡再跑一次。
        assert!(wait_until(|| rerun.foreground().is_none()));
        fixture
            .manager
            .run_in_shell(&main.id, &again.id, "echo third-$((1+2))")
            .unwrap();
        assert!(wait_until(|| String::from_utf8_lossy(
            &rerun.recent_output()
        )
        .contains("third-3")));
        // 前景還有程式在跑（例如開發伺服器）：不打進去。
        fixture
            .manager
            .run_in_shell(&main.id, &again.id, "sleep 30")
            .unwrap();
        assert!(wait_until(|| rerun.foreground().is_some()));
        let busy = fixture
            .manager
            .run_in_shell(&main.id, &again.id, "echo no")
            .unwrap_err();
        assert!(busy.to_string().contains("仍在运行"), "{busy}");
        // 別的會話的終端、不存在的終端都不行。
        let other = stored(&fixture, "claude", None, "另一个");
        assert!(fixture
            .manager
            .run_in_shell(&other.id, &again.id, "echo no")
            .is_err());
        fixture.manager.delete(&other.id).unwrap();
        fixture.manager.delete(&main.id).unwrap();
    }

    #[test]
    fn hiding_a_session_ends_its_shells_and_batches_cascade_too() {
        let fixture = fixture();
        let main = stored(&fixture, "claude", None, "主会话");
        let other = stored(&fixture, "codex", None, "另一个");
        let shell = fixture
            .manager
            .open_shell(&main.id, None, None, None, None, None)
            .unwrap();
        let kept = stored(&fixture, "shell", Some(&other.id), "终端 1");
        let runtime = fixture.manager.find(&shell.id).unwrap();
        runtime.wait_shell_ready();
        fixture.manager.hide(&main.id, true).unwrap();
        assert!(fixture.store.session(&shell.id).is_err());
        assert!(
            wait_until(|| runtime.info.lock().unwrap().status == "exited"),
            "隐藏主会话后终端未结束"
        );
        // 隱藏的會話不能再開終端；取消隱藏後可以。
        assert_eq!(
            refused(
                fixture
                    .manager
                    .open_shell(&main.id, None, None, None, None, None)
            ),
            "会话已隐藏"
        );
        fixture.manager.hide(&main.id, false).unwrap();
        assert!(fixture.manager.shells(&main.id).unwrap().is_empty());

        // 會話欄「选择多个」刪除也一樣。
        let outcome = fixture
            .manager
            .batch(super::super::BatchAction::Delete, &[other.id.clone()]);
        assert_eq!(outcome.done, [other.id.clone()]);
        assert!(fixture.store.session(&kept.id).is_err());
        fixture.manager.shutdown();
    }

    #[test]
    fn each_session_has_at_most_four_shells_and_they_do_not_count_against_sixteen() {
        let fixture = fixture();
        let main = stored(&fixture, "claude", None, "主会话");
        let mut opened = Vec::new();
        for _ in 0..LIMIT {
            opened.push(
                fixture
                    .manager
                    .open_shell(&main.id, None, None, None, None, None)
                    .unwrap(),
            );
        }
        assert_eq!(
            refused(
                fixture
                    .manager
                    .open_shell(&main.id, None, None, None, None, None)
            ),
            "每个会话最多开 4 个终端"
        );
        // 重新打開不多佔位置：取代原來那一個，號碼不變。
        let reopened = fixture
            .manager
            .open_shell(&main.id, None, None, Some(&opened[1].id), None, None)
            .unwrap();
        assert_eq!(reopened.title, "终端 2");
        assert!(fixture.store.session(&opened[1].id).is_err());
        assert_eq!(
            titles(&fixture.manager.shells(&main.id).unwrap()),
            ["终端 1", "终端 2", "终端 3", "终端 4"]
        );
        // 別的會話底下的終端不能拿來重新打開。
        let other = stored(&fixture, "claude", None, "另一个");
        assert_eq!(
            refused(fixture.manager.open_shell(
                &other.id,
                None,
                None,
                Some(&opened[0].id),
                None,
                None
            )),
            "终端不存在"
        );
        // 終端會話、附屬終端、不存在的會話都不能開。
        let plain = stored(&fixture, "shell", None, "终端");
        for parent in [plain.id.as_str(), opened[0].id.as_str(), "../etc"] {
            assert!(fixture
                .manager
                .open_shell(parent, None, None, None, None, None)
                .is_err());
        }

        // 會話上限只算一般會話：已有 4 個附屬終端在跑，照樣開得了 12 個以上的會話……
        let launch = || Launch {
            origin: None,
            review_of: None,
            automation: None,
            aside: false,
            project_id: fixture.project_id.clone(),
            agent: "shell".into(),
            args: Vec::new(),
            title: None,
            cols: None,
            rows: None,
            initial_prompt: None,
            replaces: None,
            worktree: None,
            parent: None,
            fork_of: None,
            compare: None,
            profile: None,
            ..Default::default()
        };
        for _ in 0..16 {
            fixture.manager.create(launch()).unwrap();
        }
        // ……到 16 個為止；附屬終端仍照各會話的上限開。
        assert!(refused(fixture.manager.create(launch())).contains("上限"));
        let shell = fixture
            .manager
            .open_shell(&other.id, None, None, None, None, None)
            .unwrap();
        assert_eq!(shell.title, "终端 1");
        fixture.manager.shutdown();
    }

    #[test]
    fn resumed_sessions_take_their_shells_along() {
        let fixture = fixture();
        let main = stored(&fixture, "claude", None, "主会话");
        let running = fixture
            .manager
            .open_shell(&main.id, None, None, None, None, None)
            .unwrap();
        let ended = stored(&fixture, "shell", Some(&main.id), "终端 2");
        // 恢復：新的執行取代原會話（這裡用 shell 代替 CLI，不必真的跑 claude）。
        let resumed = fixture
            .manager
            .create(Launch {
                project_id: fixture.project_id.clone(),
                agent: "shell".into(),
                args: Vec::new(),
                title: None,
                cols: None,
                rows: None,
                initial_prompt: None,
                replaces: Some(main.id.clone()),
                worktree: None,
                parent: None,
                fork_of: None,
                compare: None,
                origin: None,
                review_of: None,
                automation: None,
                aside: false,
                profile: None,
                ..Default::default()
            })
            .unwrap();
        assert!(fixture.manager.shells(&main.id).unwrap().is_empty());
        let shells = fixture.manager.shells(&resumed.id).unwrap();
        assert_eq!(ids(&shells), [running.id.clone(), ended.id.clone()]);
        // 還在跑的那一個沒有中斷，記憶體裡的狀態也跟著改。
        let runtime = fixture.manager.find(&running.id).unwrap();
        assert_eq!(runtime.info.lock().unwrap().status, "running");
        assert_eq!(
            runtime.info.lock().unwrap().parent.as_deref(),
            Some(resumed.id.as_str())
        );
        // 之後刪掉舊的那一個不會帶走它們。
        fixture.manager.delete(&main.id).unwrap();
        assert_eq!(fixture.manager.shells(&resumed.id).unwrap().len(), 2);
        fixture.manager.shutdown();
    }

    #[test]
    fn a_running_program_counts_as_foreground() {
        let fixture = fixture();
        let main = stored(&fixture, "claude", None, "主会话");
        let shell = fixture
            .manager
            .open_shell(&main.id, None, None, None, None, None)
            .unwrap();
        let runtime = fixture.manager.find(&shell.id).unwrap();
        // 等殼層準備好（印出提示字元）再下指令。
        assert!(wait_until(|| runtime.journal.lock().unwrap().latest() > 0));
        #[cfg(unix)]
        {
            runtime.write(b"sleep 30\r").unwrap();
            assert!(wait_until(
                || runtime.foreground().as_deref() == Some("sleep")
            ));
            // Ctrl+C 之後回到殼層。
            runtime.write(b"\x03").unwrap();
            assert!(wait_until(|| runtime.foreground().is_none()));
        }
        #[cfg(windows)]
        {
            assert!(runtime.foreground().is_none());
            runtime.write(b"ping -n 4 127.0.0.1\r\n").unwrap();
            assert!(wait_until(|| {
                runtime
                    .foreground()
                    .is_some_and(|name| name.eq_ignore_ascii_case("ping"))
            }));
            // ping 結束後回到殼層。
            assert!(wait_until(|| runtime.foreground().is_none()));
        }
        fixture.manager.shutdown();
    }
}
