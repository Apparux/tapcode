//! 「设置 → 插件 → 互动式卡片」的「让以下 Agent 主动输出卡片」：每個 CLI 一個開關，預設開啟。開著時，啟動時把卡片的說明帶進
//! 最終啟動參數（各 CLI 的做法與說明檔見 `harness/ui_cards.rs`）；不寫進會話存的參數，恢復與重新連接照當下的開關重新帶，
//! 不會重複。關著時不碰參數。
//!
//! 開關不算進啟動設定的指紋：Codex 恢復原對話時不會讀到新的說明，提示「重新连接」反而誤導。

use super::{cli_version, Manager};
use crate::{
    agents::{self, defs::Kind},
    harness::{
        cli::{Cli, CLIS},
        ui_cards::{self, UiCards},
    },
};
use anyhow::{bail, Result};
use serde::Serialize;
use std::{cmp::Ordering, path::Path};

/// 帶不帶說明照它是否在作用。
pub const PLUGIN: &str = "ui-cards";

/// 設定頁的一列。
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CardAgent {
    pub id: String,
    pub name: String,
    /// 存著的選擇，沒存過時是開啟；`problem` 有值時不會生效。
    pub enabled: bool,
    /// 現在不能用的原因。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub problem: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<&'static str>,
}

/// 這一版能不能用：讀不到版本也不能，否則舊版 CLI 會因為不認得的參數而開不起來。
fn version_problem(cards: &UiCards, version: Option<&str>) -> Option<String> {
    match version {
        None => Some("无法读取版本".into()),
        Some(version) if agents::releases::compare(version, cards.since) == Ordering::Less => {
            Some(format!("需要 {} 或更高版本，当前为 {version}", cards.since))
        }
        Some(_) => None,
    }
}

impl Manager {
    /// 接上「插件是否在作用」的查詢；還沒接上時當成停用。
    pub fn bind_ui_cards(&self, active: impl Fn() -> bool + Send + Sync + 'static) {
        let _ = self.ui_cards_active.set(Box::new(active));
    }

    fn ui_cards_enabled(&self, agent: &str) -> bool {
        self.store
            .setting(&agents::ui_cards_key(agent))
            .ok()
            .flatten()
            .as_deref()
            != Some("false")
    }

    /// 做得到的每一種 CLI：開了沒有、現在能不能用。
    pub fn ui_card_agents(&self) -> Result<Vec<CardAgent>> {
        CLIS.iter()
            .filter_map(|cli| Some((*cli, cli.ui_cards()?)))
            .map(|(cli, cards)| {
                Ok(CardAgent {
                    id: cli.id().into(),
                    name: cli.name().into(),
                    enabled: self.ui_cards_enabled(cli.id()),
                    problem: self.ui_cards_problem(cli, &cards)?,
                    note: cards.note,
                })
            })
            .collect()
    }

    fn ui_cards_problem(&self, cli: &dyn Cli, cards: &UiCards) -> Result<Option<String>> {
        let agent = self.agent(cli.id())?;
        if !agent.available {
            return Ok(Some("未安装".into()));
        }
        let program = Path::new(&agent.executable);
        let home = self
            .native
            .home
            .clone()
            .filter(|path| path.is_dir())
            .unwrap_or_else(std::env::temp_dir);
        let version = cli_version(
            program,
            agents::child_path(program, &self.native.search_list()).as_ref(),
            &home,
        );
        if let Some(problem) = version_problem(cards, version.as_deref()) {
            return Ok(Some(problem));
        }
        // 啟動設定解不開時（`launchError`）不看它的參數，那是另一頁的問題。
        let args = self
            .profiles(cli.id())
            .map(|profiles| profiles.pick(None).args.clone())
            .unwrap_or_default();
        Ok(cli.ui_cards_taken(&self.native, None, &args))
    }

    /// 開關一種 CLI：只影響之後開的會話。不能用時不收「打開」，關掉照收。
    pub fn set_ui_cards(&self, id: &str, enabled: bool) -> Result<Vec<CardAgent>> {
        let Some((cli, cards)) = Kind::of(id)
            .cli()
            .and_then(|cli| Some((cli, cli.ui_cards()?)))
        else {
            bail!("该 CLI 不支持互动式卡片");
        };
        if enabled {
            if let Some(problem) = self.ui_cards_problem(cli, &cards)? {
                bail!("无法开启：{problem}");
            }
        }
        self.store.set_setting(
            &agents::ui_cards_key(id),
            Some(if enabled { "true" } else { "false" }),
        )?;
        self.ui_card_agents()
    }

    /// 啟動時：開關打開、插件在作用、不是團隊成員、這一版做得到時，把說明帶進 `args`。做不到時照常開會話。
    pub(super) fn apply_ui_cards(
        &self,
        cli: &dyn Cli,
        session: &str,
        args: &mut Vec<String>,
        env: &[(String, String)],
        cwd: &Path,
        version: Option<&str>,
    ) {
        if !self.ui_cards_enabled(cli.id())
            || !self.ui_cards_active.get().is_some_and(|active| active())
        {
            return;
        }
        // 成員的回覆主要由統籌讀，不帶；統籌的回覆使用者直接讀，照開關帶。
        let member = env
            .iter()
            .rev()
            .find(|(name, _)| name == "TAP_CODE_TEAM_ROLE")
            .is_some_and(|(_, role)| !crate::teams::leadership::is_leadership_seat(role));
        if member {
            return;
        }
        let Some(cards) = cli.ui_cards() else {
            return;
        };
        let problem = version_problem(&cards, version)
            .or_else(|| cli.ui_cards_taken(&self.native, Some(cwd), args));
        if let Some(problem) = problem {
            crate::log_info!("会话 {session} 未加入互动式卡片说明：{problem}");
            return;
        }
        let folder = self
            .data_dir()
            .ok_or_else(|| std::io::Error::from(std::io::ErrorKind::NotFound))
            .and_then(|data| ui_cards::install(&data, cli.id(), &cards.files));
        match folder {
            Ok(folder) => cli.apply_ui_cards(args, &folder),
            Err(error) => {
                crate::log_warn!(
                    "会话 {session} 未加入互动式卡片说明：无法写入说明文件（{error}）"
                );
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{harness::cli, native::Native, storage::Store};
    use std::{
        path::PathBuf,
        sync::{
            atomic::{AtomicBool, Ordering as AtomicOrdering},
            Arc,
        },
    };

    struct Fixture {
        directory: tempfile::TempDir,
        manager: Manager,
        store: Arc<Store>,
        plugin: Arc<AtomicBool>,
    }

    impl Fixture {
        /// 三個開關都沒設過（預設開啟）、插件在作用；`replay` 的上一層就是資料目錄。
        fn new() -> Self {
            let directory = tempfile::tempdir().unwrap();
            let store = Arc::new(Store::open(&directory.path().join("data")).unwrap());
            let native = Arc::new(
                Native::new(
                    directory.path().join("claude"),
                    directory.path().join("codex"),
                )
                // 不找到這台機器上真的 CLI。
                .with_search(
                    Some(directory.path().join("home")),
                    Some("/nonexistent".into()),
                ),
            );
            let manager = Manager::new(
                directory.path().join("data/replay"),
                Arc::clone(&store),
                native,
            );
            let plugin = Arc::new(AtomicBool::new(true));
            let active = Arc::clone(&plugin);
            manager.bind_ui_cards(move || active.load(AtomicOrdering::Relaxed));
            Self {
                directory,
                manager,
                store,
                plugin,
            }
        }

        fn guides(&self) -> PathBuf {
            crate::winpath::strip_verbatim_path(self.directory.path().canonicalize().unwrap())
                .join("data")
                .join("agent-guides")
                .join("ui-cards")
        }

        /// 這個 CLI 的最終參數；原本的是 `BEFORE`。
        fn launch(&self, id: &str, version: Option<&str>, role: Option<&str>) -> Vec<String> {
            let mut args = BEFORE.map(String::from).to_vec();
            let env: Vec<_> = role
                .map(|role| ("TAP_CODE_TEAM_ROLE".to_string(), role.to_string()))
                .into_iter()
                .collect();
            self.manager.apply_ui_cards(
                cli::of(id).unwrap(),
                "s-1",
                &mut args,
                &env,
                self.directory.path(),
                version,
            );
            args
        }
    }

    const BEFORE: [&str; 2] = ["--model", "使用者选的"];
    const NEW: [(&str, &str); 3] = [
        ("claude", "2.1.354"),
        ("codex", "0.179.0"),
        ("agy", "1.6.4"),
    ];

    #[test]
    fn each_cli_gets_its_guide_unless_switched_off() {
        let fixture = Fixture::new();
        for (id, version) in NEW {
            let args = fixture.launch(id, Some(version), None);
            assert_eq!(args.len(), 4, "{id}");
            let folder = fixture.guides().join(id);
            let folder_text = folder.display().to_string();
            let escaped = folder_text.replace('\\', "\\\\");
            assert!(
                args.iter()
                    .any(|arg| arg.contains(&folder_text) || arg.contains(&escaped)),
                "{id}: {args:?}"
            );
            assert!(folder.is_dir());
            // 原本的參數一字不差、順序不變。
            let at = args.iter().position(|arg| arg == BEFORE[0]).unwrap();
            assert_eq!(args[at..at + 2], BEFORE, "{id}");
        }
        for (id, version) in NEW {
            fixture
                .store
                .set_setting(&agents::ui_cards_key(id), Some("false"))
                .unwrap();
            assert_eq!(fixture.launch(id, Some(version), None), BEFORE, "{id}");
            fixture
                .store
                .set_setting(&agents::ui_cards_key(id), Some("true"))
                .unwrap();
            assert_eq!(fixture.launch(id, Some(version), None).len(), 4, "{id}");
        }
    }

    #[test]
    fn a_paused_plugin_or_an_old_cli_changes_nothing() {
        let fixture = Fixture::new();
        for (id, old) in [
            ("claude", "2.1.75"),
            ("codex", "0.165.9"),
            ("agy", "1.5.31"),
        ] {
            assert_eq!(fixture.launch(id, Some(old), None), BEFORE, "{id}");
            assert_eq!(fixture.launch(id, None, None), BEFORE, "{id}");
        }
        fixture.plugin.store(false, AtomicOrdering::Relaxed);
        for (id, version) in NEW {
            assert_eq!(fixture.launch(id, Some(version), None), BEFORE, "{id}");
        }
        // 沒帶說明就不寫檔。
        assert!(!fixture.guides().exists());
    }

    #[test]
    fn team_members_go_without_while_leaders_follow_the_switch() {
        let fixture = Fixture::new();
        for (id, version) in NEW {
            let member = fixture.launch(id, Some(version), Some("member"));
            assert_eq!(member, BEFORE, "{id}");
            for role in ["leader", "acting_leader"] {
                let leader = fixture.launch(id, Some(version), Some(role));
                assert_eq!(leader.len(), 4, "{id} {role}");
            }
        }
    }

    #[test]
    fn an_occupied_setting_or_an_unwritable_folder_leaves_the_session_as_it_was() {
        let fixture = Fixture::new();
        let codex = fixture.directory.path().join("codex");
        std::fs::create_dir_all(&codex).unwrap();
        std::fs::write(codex.join("config.toml"), "developer_instructions = 'x'\n").unwrap();
        assert_eq!(fixture.launch("codex", Some("0.179.0"), None), BEFORE);
        // 其他 CLI 不受影響。
        assert_eq!(fixture.launch("claude", Some("2.1.354"), None).len(), 4);
        // 資料目錄無法寫入說明檔時：參數不變，會話照常開。
        #[cfg(unix)]
        {
            std::fs::remove_dir_all(fixture.directory.path().join("data")).unwrap();
            assert_eq!(fixture.launch("claude", Some("2.1.354"), None), BEFORE);
        }
        #[cfg(windows)]
        {
            use std::os::windows::fs::OpenOptionsExt;
            let guides = fixture.directory.path().join("data").join("agent-guides");
            std::fs::remove_dir_all(&guides).unwrap();
            let _locked = std::fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .share_mode(0)
                .open(&guides)
                .unwrap();
            assert_eq!(fixture.launch("claude", Some("2.1.354"), None), BEFORE);
        }
    }

    #[test]
    fn a_missing_cli_can_be_switched_off_but_not_on() {
        let fixture = Fixture::new();
        let rows = fixture.manager.ui_card_agents().unwrap();
        let ids: Vec<_> = rows.iter().map(|row| row.id.as_str()).collect();
        assert_eq!(ids, ["claude", "codex", "agy"]);
        assert!(rows
            .iter()
            .all(|row| row.enabled && row.problem.as_deref() == Some("未安装")));
        let rows = fixture.manager.set_ui_cards("agy", false).unwrap();
        let on: Vec<_> = rows
            .iter()
            .filter(|row| row.enabled)
            .map(|row| &row.id)
            .collect();
        assert_eq!(on, ["claude", "codex"]);
        let error = fixture.manager.set_ui_cards("agy", true).unwrap_err();
        assert_eq!(error.to_string(), "无法开启：未安装");
        for id in ["shell", "nope"] {
            assert!(fixture.manager.set_ui_cards(id, false).is_err());
        }
    }
}
