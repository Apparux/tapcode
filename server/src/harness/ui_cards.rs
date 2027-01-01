//! 「互动式卡片」的說明：讓 CLI 知道回覆裡的 ```openui 區塊會畫成卡片（元件見 `docs/ui-cards.md`）。常駐的只有
//! [`when`] 一段（何時用、去哪裡讀），完整語法（`ui_cards/guide.md`）用到時才讀。
//!
//! 怎麼帶進去各 CLI 不同（[`super::cli::Cli::ui_cards`]），共通的是說明檔：編在執行內核裡，帶入前由 [`install`] 寫到
//! 資料目錄的 `agent-guides/ui-cards/<CLI>/`，不寫進使用者的設定資料夾。

use std::{
    collections::BTreeSet,
    fs, io,
    io::Write,
    path::{Path, PathBuf},
    sync::Mutex,
};

use crate::system::access;

/// 一種 CLI 怎麼帶說明。
pub struct UiCards {
    /// 最低版本：更舊的沒有這個做法，或會認錯目錄。
    pub since: &'static str,
    /// 設定頁那一列的說明（簡體中文）；沒有要說的是 None。
    pub note: Option<&'static str>,
    /// 說明檔：資料夾裡的相對路徑與內容。
    pub files: Vec<(&'static str, String)>,
}

/// 完整說明：語法、元件與參數順序、限制與範例。`app/test/plugins/ui_cards_guide_test.dart` 以正式的解析器核對它。
pub const GUIDE: &str = include_str!("ui_cards/guide.md");

/// 常駐的那一段；`step` 是用之前先做什麼（叫用技能，或讀哪一個檔）。措辭以真的 CLI 試過：寫得含蓄時模型會直接用
/// Markdown 表格回答，不去讀說明。
pub fn when(step: &str) -> String {
    format!(
        "The user has turned on cards in Tap-Code: an ```openui fenced block in a reply is drawn as a card. \
         When a reply compares options, reports test or build results, shows metrics over a period, or lists steps, \
         {step} and present that part as a card instead of a Markdown table. \
         Not for ordinary Q&A, code or short replies."
    )
}

/// 技能檔（Claude Code、Antigravity 都讀這個格式）：開頭的 `description` 常駐，本文叫用時才載入。
pub fn skill() -> String {
    format!(
        "---\nname: ui-cards\ndescription: >-\n  {}\n---\n\n{GUIDE}",
        when("load this skill first")
    )
}

/// 同一時間只有一個啟動在核對說明檔。
static INSTALL: Mutex<()> = Mutex::new(());

/// 核對並傳回這個 CLI 的說明資料夾（絕對路徑）。裡面只有 `files` 這幾個檔：內容不同、多出來的檔案、連結都換掉。
/// Antigravity 能寫入帶進去的資料夾，它留在那裡的東西下一個會話會當成說明讀，所以每次帶入前都核對。
pub fn install(data: &Path, cli: &str, files: &[(&str, String)]) -> io::Result<PathBuf> {
    let _guard = INSTALL.lock().unwrap_or_else(|error| error.into_inner());
    // CLI 的工作目錄跟執行內核不同：寫成絕對路徑。
    let data = crate::winpath::strip_verbatim_path(data.canonicalize()?);
    let guides = data.join("agent-guides");
    own_dir(&guides)?;
    let shelf = guides.join("ui-cards");
    own_dir(&shelf)?;
    // 上一次寫到一半留下的暫存檔。
    for item in fs::read_dir(&shelf)?.flatten() {
        if item.file_name().to_string_lossy().starts_with(TEMP) {
            remove(&item.path())?;
        }
    }
    let folder = shelf.join(cli);
    let mut dirs = BTreeSet::from([folder.clone()]);
    let mut kept = BTreeSet::new();
    for (relative, _) in files {
        let path = resolve_relative(&folder, relative);
        dirs.extend(
            path.ancestors()
                .skip(1)
                .take_while(|dir| dir.starts_with(&folder))
                .map(Path::to_path_buf),
        );
        kept.insert(path);
    }
    // 由外到內：上一層確定是自己的資料夾，才看裡面的。
    for dir in &dirs {
        own_dir(dir)?;
        for item in fs::read_dir(dir)?.flatten() {
            let path = item.path();
            if !dirs.contains(&path) && !kept.contains(&path) {
                remove(&path)?;
            }
        }
    }
    for (relative, text) in files {
        let path = resolve_relative(&folder, relative);
        if !same(&path, text) {
            write(&shelf, &path, text)?;
        }
    }
    Ok(folder)
}

const TEMP: &str = ".tmp-";

fn resolve_relative(folder: &Path, relative: &str) -> PathBuf {
    relative
        .split('/')
        .filter(|seg| !seg.is_empty())
        .fold(folder.to_path_buf(), |path, seg| path.join(seg))
}

/// 確定這裡是只給自己的一般資料夾；是連結或檔案時換掉（只移除連結本身，不動它指到的地方）。
fn own_dir(path: &Path) -> io::Result<()> {
    #[cfg(windows)]
    {
        match access::inspect_path_no_follow(path)? {
            Some((true, false, readonly)) => {
                if readonly {
                    access::clear_readonly_no_follow(path)?;
                }
            }
            Some(_) => {
                access::remove_tree_no_follow(path)?;
                access::create_private_dir(path)?;
            }
            None => {
                access::create_private_dir(path)?;
            }
        }
        access::set_mode(path, 0o700)
    }
    #[cfg(not(windows))]
    {
        match fs::symlink_metadata(path) {
            Ok(meta) if meta.is_dir() => {}
            Ok(_) => {
                fs::remove_file(path)?;
                access::create_private_dir(path)?;
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => {
                access::create_private_dir(path)?;
            }
            Err(error) => return Err(error),
        }
        access::set_mode(path, 0o700)
    }
}

fn remove(path: &Path) -> io::Result<()> {
    #[cfg(windows)]
    {
        access::remove_tree_no_follow(path)
    }
    #[cfg(not(windows))]
    {
        if fs::symlink_metadata(path)?.is_dir() {
            fs::remove_dir_all(path)
        } else {
            fs::remove_file(path)
        }
    }
}

/// 是一般檔案（不是符號連結／重解析點，也沒有別的硬連結）而且內容一樣。
fn same(path: &Path, text: &str) -> bool {
    #[cfg(windows)]
    {
        access::is_single_link_regular_file_with_bytes(path, text.as_bytes())
    }
    #[cfg(not(windows))]
    {
        let Ok(meta) = fs::symlink_metadata(path) else {
            return false;
        };
        #[cfg(unix)]
        if std::os::unix::fs::MetadataExt::nlink(&meta) != 1 {
            return false;
        }
        meta.is_file()
            && meta.len() == text.len() as u64
            && fs::read(path).is_ok_and(|bytes| bytes == text.as_bytes())
    }
}

/// 先寫暫存檔再改名：讀的人看到的是舊的或新的整份，不會是寫到一半的。
fn write(shelf: &Path, path: &Path, text: &str) -> io::Result<()> {
    #[cfg(windows)]
    {
        if let Some((is_dir, is_reparse, readonly)) = access::inspect_path_no_follow(path)? {
            if is_dir || is_reparse {
                access::remove_tree_no_follow(path)?;
            } else if readonly {
                access::clear_readonly_no_follow(path)?;
            }
        }
        let temp = shelf.join(format!("{TEMP}{}", uuid::Uuid::new_v4().simple()));
        let written = access::private_file(&temp)
            .and_then(|mut file| {
                file.write_all(text.as_bytes())?;
                file.sync_all()
            })
            .and_then(|()| access::move_replace(&temp, path));
        if written.is_err() {
            let _ = access::remove_tree_no_follow(&temp);
        }
        written
    }
    #[cfg(not(windows))]
    {
        if fs::symlink_metadata(path).is_ok_and(|meta| meta.is_dir()) {
            fs::remove_dir_all(path)?;
        }
        let temp = shelf.join(format!("{TEMP}{}", uuid::Uuid::new_v4().simple()));
        let written = access::private_file(&temp)
            .and_then(|mut file| {
                file.write_all(text.as_bytes())?;
                file.sync_all()
            })
            .and_then(|()| fs::rename(&temp, path));
        if written.is_err() {
            let _ = fs::remove_file(&temp);
        }
        written
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const FILES: [(&str, &str); 2] = [("a/b/SKILL.md", "说明"), ("top.json", "{}")];

    fn files() -> Vec<(&'static str, String)> {
        FILES.map(|(path, text)| (path, text.to_string())).to_vec()
    }

    fn link_dir(target: &Path, link: &Path) {
        #[cfg(unix)]
        std::os::unix::fs::symlink(target, link).unwrap();
        #[cfg(windows)]
        access::create_directory_junction(link, target).unwrap();
    }

    fn is_real_non_reparse_dir(path: &Path) -> bool {
        #[cfg(windows)]
        {
            access::inspect_path_no_follow(path)
                .unwrap()
                .is_some_and(|(is_dir, is_reparse, _)| is_dir && !is_reparse)
        }
        #[cfg(not(windows))]
        {
            fs::symlink_metadata(path).unwrap().is_dir()
        }
    }

    /// 資料夾底下的每個檔案與內容（相對路徑，排好順序）。
    fn tree(root: &Path) -> Vec<(String, String)> {
        let mut found = Vec::new();
        let mut stack = vec![root.to_path_buf()];
        while let Some(dir) = stack.pop() {
            for item in fs::read_dir(dir).unwrap().flatten() {
                let path = item.path();
                if is_real_non_reparse_dir(&path) {
                    stack.push(path);
                } else {
                    let name = path
                        .strip_prefix(root)
                        .unwrap()
                        .to_string_lossy()
                        .replace('\\', "/");
                    found.push((name, fs::read_to_string(&path).unwrap_or_default()));
                }
            }
        }
        found.sort();
        found
    }

    fn expected() -> Vec<(String, String)> {
        FILES
            .map(|(path, text)| (path.to_string(), text.to_string()))
            .to_vec()
    }

    #[test]
    fn installs_private_files_and_leaves_an_unchanged_copy_alone() {
        let data = tempfile::tempdir().unwrap();
        let folder = install(data.path(), "demo", &files()).unwrap();
        assert!(folder.is_absolute());
        assert!(folder.ends_with(Path::new("agent-guides").join("ui-cards").join("demo")));
        assert_eq!(tree(&folder), expected());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = |path: &Path| fs::metadata(path).unwrap().permissions().mode() & 0o777;
            for dir in [folder.clone(), folder.join("a"), folder.join("a").join("b")] {
                assert_eq!(mode(&dir), 0o700, "{}", dir.display());
            }
            assert_eq!(mode(&folder.join("top.json")), 0o600);
        }
        #[cfg(windows)]
        {
            for dir in [folder.clone(), folder.join("a"), folder.join("a").join("b")] {
                assert!(
                    access::only_current_user(&dir).unwrap(),
                    "{}",
                    dir.display()
                );
            }
            assert!(access::only_current_user(&folder.join("top.json")).unwrap());
        }
        // 沒變就不重寫（同一個檔案）。
        let handle_id =
            |p: &Path| access::file_handle_id(&fs::File::open(p).unwrap()).expect("file_handle_id");
        let id = handle_id(&folder.join("top.json"));
        assert_eq!(install(data.path(), "demo", &files()).unwrap(), folder);
        assert_eq!(handle_id(&folder.join("top.json")), id);
        // 暫存檔不留下。
        let left: Vec<_> = fs::read_dir(folder.parent().unwrap())
            .unwrap()
            .flatten()
            .map(|item| item.file_name())
            .collect();
        assert_eq!(left, ["demo"]);
    }

    #[test]
    fn restores_changed_files_and_removes_anything_extra() {
        let data = tempfile::tempdir().unwrap();
        let folder = install(data.path(), "demo", &files()).unwrap();
        let skill_path = resolve_relative(&folder, "a/b/SKILL.md");
        fs::write(&skill_path, "被改过").unwrap();
        let extra_path = folder.join("AGENTS.md");
        fs::write(&extra_path, "多出来的说明").unwrap();
        #[cfg(windows)]
        {
            for readonly_target in [&skill_path, &extra_path] {
                let mut perms = fs::metadata(readonly_target).unwrap().permissions();
                perms.set_readonly(true);
                fs::set_permissions(readonly_target, perms).unwrap();
            }
        }
        fs::create_dir_all(folder.join("a").join("other")).unwrap();
        fs::write(
            folder.join("a").join("other").join("SKILL.md"),
            "另一份技能",
        )
        .unwrap();
        fs::remove_file(folder.join("top.json")).unwrap();
        fs::create_dir(folder.join("top.json")).unwrap();
        install(data.path(), "demo", &files()).unwrap();
        assert_eq!(tree(&folder), expected());
        // 新版的說明換掉舊的，不再用的檔案一起移除。
        install(data.path(), "demo", &[("top.json", "新".into())]).unwrap();
        assert_eq!(tree(&folder), [("top.json".into(), "新".into())]);
    }

    #[test]
    fn replaces_links_without_touching_where_they_point() {
        let data = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        fs::write(outside.path().join("SKILL.md"), "说明").unwrap();
        fs::write(outside.path().join("keep.txt"), "别人的").unwrap();
        let folder = install(data.path(), "demo", &files()).unwrap();
        // 裡面的資料夾、檔案換成連結，內容一樣也算不同。
        let ab = folder.join("a").join("b");
        fs::remove_dir_all(&ab).unwrap();
        link_dir(outside.path(), &ab);
        fs::remove_file(folder.join("top.json")).unwrap();
        fs::write(outside.path().join("top.json"), "{}").unwrap();
        fs::hard_link(outside.path().join("top.json"), folder.join("top.json")).unwrap();
        install(data.path(), "demo", &files()).unwrap();
        assert_eq!(tree(&folder), expected());
        assert!(is_real_non_reparse_dir(&ab));
        // 上層整個換成連結也一樣。
        let guides = data.path().join("agent-guides");
        fs::remove_dir_all(&guides).unwrap();
        link_dir(outside.path(), &guides);
        install(data.path(), "demo", &files()).unwrap();
        assert!(is_real_non_reparse_dir(&guides));
        assert_eq!(tree(&folder), expected());
        let mut names: Vec<_> = tree(outside.path())
            .into_iter()
            .map(|(name, _)| name)
            .collect();
        names.sort();
        assert_eq!(names, ["SKILL.md", "keep.txt", "top.json"]);
    }

    #[test]
    fn reports_a_data_folder_it_cannot_write() {
        let data = tempfile::tempdir().unwrap();
        assert!(install(&data.path().join("missing"), "demo", &files()).is_err());
    }

    #[test]
    fn the_guide_stays_small_and_says_where_cards_do_not_belong() {
        // 常駐不超過 150 token、完整說明不超過 3,000 token：英文約四個字元一個 token，實測約 120 與 2,500。
        assert!(when("load this skill first").len() < 450);
        assert!(skill().len() < 6_500, "{}", skill().len());
        for text in [
            "At most one card per reply",
            "State every key conclusion in normal text as well",
            "Do not use for ordinary Q&A, code, or short replies",
        ] {
            assert!(GUIDE.contains(text), "{text}");
        }
    }
}
