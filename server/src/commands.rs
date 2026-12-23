//! 斜線指令清單：讀取專案與使用者的自訂指令、技能，以及 Codex 提示詞，供輸入框補全。
//! 只讀檔案開頭解析簡化的前言（`--- key: value ---`），不執行任何內容。

use crate::{native::Native, transcript::keep_head};
use serde::Serialize;
use std::{
    collections::HashSet,
    fs::{self, File},
    io::Read,
    path::{Path, PathBuf},
};

const LIMIT: usize = 500;
const DESCRIPTION: usize = 160;
/// 每個檔案只讀開頭；前言與第一行說明都在這裡。
const READ: u64 = 16 * 1024;
/// 走訪檔案數與深度上限，避免異常目錄拖慢請求。
const FILES: usize = 2_000;
const DEPTH: usize = 6;

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Command {
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub insert_text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub argument_hint: Option<String>,
    pub source: &'static str,
}

/// Markdown 指令檔中用得到的欄位。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Markdown {
    pub name: Option<String>,
    pub description: Option<String>,
    pub argument_hint: Option<String>,
    pub hidden: bool,
    /// 內文第一個非空行（去掉標題的 `#`），前言沒有說明時使用。
    pub first_line: Option<String>,
}

/// 依 CLI 列出可用的自訂斜線指令；同名時專案 > 使用者 > 技能。
pub fn list(native: &Native, project: &Path, agent: &str) -> Vec<Command> {
    let mut found = Vec::new();
    let mut budget = FILES;
    // 放在哪裡照 CLI（harness/ 的 Cli）；終端與其他 CLI 沒有 Tap-Code 讀得懂的自訂命令。
    if let Some(cli) = crate::harness::cli::of(agent) {
        cli.commands(native, project, &mut found, &mut budget);
    }
    let mut seen = HashSet::new();
    found.retain(|command| seen.insert(command.name.clone()));
    found.sort_by(|a, b| a.name.cmp(&b.name));
    found.truncate(LIMIT);
    found
}

pub(crate) fn commands(
    root: &Path,
    source: &'static str,
    found: &mut Vec<Command>,
    budget: &mut usize,
) {
    command_files(root, None, source, None, found, budget);
}

/// 同一套 Markdown 讀取；外掛指令以前綴與名稱區分，不與使用者指令混在一起。
pub(crate) fn plugin_commands(
    installation: &Path,
    root: &Path,
    namespace: &str,
    found: &mut Vec<Command>,
    budget: &mut usize,
) {
    let Ok(installation) = installation.canonicalize() else {
        return;
    };
    command_files(
        root,
        Some(namespace),
        "plugin",
        Some(&installation),
        found,
        budget,
    );
}

fn command_files(
    root: &Path,
    namespace: Option<&str>,
    source: &'static str,
    installation: Option<&Path>,
    found: &mut Vec<Command>,
    budget: &mut usize,
) {
    let mut files = Vec::new();
    if root.is_file() {
        if *budget == 0 || root.extension().is_none_or(|extension| extension != "md") {
            return;
        }
        *budget -= 1;
        files.push((root.to_path_buf(), String::new()));
    } else {
        walk(root, "", 0, &mut files, budget, installation);
    }
    for (path, directory) in files {
        let Some(stem) = stem(&path) else {
            continue;
        };
        let Some(path) = scoped_path(&path, installation) else {
            continue;
        };
        let markdown = read_markdown(&path);
        if markdown.hidden {
            continue;
        }
        // 子目錄不改變指令名稱，只在沒有說明時標示來源目錄。
        let description = markdown.description.or_else(|| {
            if directory.is_empty() {
                return markdown.first_line;
            }
            Some(match markdown.first_line {
                Some(line) => format!("({directory}) {line}"),
                None => format!("({directory})"),
            })
        });
        found.push(Command {
            name: match namespace {
                Some(namespace) => format!("/{namespace}:{stem}"),
                None => format!("/{stem}"),
            },
            description: description.map(|text| keep_head(&text, DESCRIPTION)),
            insert_text: None,
            argument_hint: markdown.argument_hint,
            source,
        });
    }
}

/// 遞迴列出 `*.md`（跟隨符號連結），依名稱排序以保持穩定順序。
fn walk(
    directory: &Path,
    prefix: &str,
    depth: usize,
    files: &mut Vec<(PathBuf, String)>,
    budget: &mut usize,
    installation: Option<&Path>,
) {
    if depth > DEPTH {
        return;
    }
    for path in sorted_entries(directory) {
        if *budget == 0 {
            return;
        }
        let Some(name) = path.file_name().and_then(|name| name.to_str()) else {
            continue;
        };
        if name.starts_with('.') {
            continue;
        }
        *budget -= 1;
        let Some(resolved) = scoped_path(&path, installation) else {
            continue;
        };
        let Ok(metadata) = fs::metadata(&resolved) else {
            continue;
        };
        if metadata.is_dir() {
            let nested = if prefix.is_empty() {
                name.to_string()
            } else {
                format!("{prefix}/{name}")
            };
            walk(&resolved, &nested, depth + 1, files, budget, installation);
        } else if metadata.is_file() && path.extension().is_some_and(|extension| extension == "md")
        {
            files.push((path, prefix.to_string()));
        }
    }
}

/// 技能：`<root>/<name>/SKILL.md`，技能目錄可以是符號連結。
pub(crate) fn skills(root: &Path, found: &mut Vec<Command>, budget: &mut usize) {
    filtered_skills(root, "/", found, budget, |_| false);
}

pub(crate) fn plugin_skills(
    installation: &Path,
    root: &Path,
    prefix: &str,
    found: &mut Vec<Command>,
    budget: &mut usize,
    disabled: impl Fn(&Path) -> bool,
) {
    let Ok(installation) = installation.canonicalize() else {
        return;
    };
    scan_skills(root, prefix, Some(&installation), found, budget, disabled);
}

pub(crate) fn filtered_skills(
    root: &Path,
    prefix: &str,
    found: &mut Vec<Command>,
    budget: &mut usize,
    disabled: impl Fn(&Path) -> bool,
) {
    scan_skills(root, prefix, None, found, budget, disabled);
}

fn scan_skills(
    root: &Path,
    prefix: &str,
    installation: Option<&Path>,
    found: &mut Vec<Command>,
    budget: &mut usize,
    disabled: impl Fn(&Path) -> bool,
) {
    for path in sorted_entries(root) {
        if *budget == 0 {
            return;
        }
        *budget -= 1;
        let Some(directory) = path.file_name().and_then(|name| name.to_str()) else {
            continue;
        };
        let Some(file) = scoped_path(&path.join("SKILL.md"), installation) else {
            continue;
        };
        if directory.starts_with('.')
            || !fs::metadata(&path).is_ok_and(|metadata| metadata.is_dir())
            || !file.is_file()
            || disabled(&file)
        {
            continue;
        }
        let markdown = read_markdown(&file);
        if markdown.hidden {
            continue;
        }
        let name = markdown
            .name
            .as_deref()
            .map(str::trim)
            .filter(|name| !name.is_empty())
            .unwrap_or(directory)
            .to_string();
        if !valid_command_name(&name) {
            continue;
        }
        found.push(Command {
            name: format!("{prefix}{name}"),
            insert_text: None,
            description: markdown
                .description
                .or(markdown.first_line)
                .map(|text| keep_head(&text, DESCRIPTION)),
            argument_hint: markdown.argument_hint,
            source: if installation.is_some() {
                "plugin"
            } else {
                "skill"
            },
        });
    }
}

/// Codex 自訂提示詞：`$CODEX_HOME/prompts/*.md`，以 `/prompts:<名稱>` 呼叫。
pub(crate) fn prompts(root: &Path, found: &mut Vec<Command>, budget: &mut usize) {
    for path in sorted_entries(root) {
        if *budget == 0 {
            return;
        }
        let Some(stem) = stem(&path) else {
            continue;
        };
        if stem.starts_with('.')
            || path.extension().is_none_or(|extension| extension != "md")
            || !fs::metadata(&path).is_ok_and(|metadata| metadata.is_file())
        {
            continue;
        }
        *budget -= 1;
        let markdown = read_markdown(&path);
        found.push(Command {
            name: format!("/prompts:{stem}"),
            insert_text: None,
            description: markdown
                .description
                .or(markdown.first_line)
                .map(|text| keep_head(&text, DESCRIPTION)),
            argument_hint: markdown.argument_hint,
            source: "prompt",
        });
    }
}

pub(crate) fn sorted_entries(directory: &Path) -> Vec<PathBuf> {
    let mut paths = fs::read_dir(directory)
        .map(|entries| {
            entries
                .flatten()
                .take(FILES)
                .map(|entry| entry.path())
                .collect::<Vec<_>>()
        })
        .unwrap_or_default();
    paths.sort();
    paths
}

fn stem(path: &Path) -> Option<&str> {
    path.file_stem()
        .and_then(|stem| stem.to_str())
        .filter(|stem| !stem.is_empty())
}

fn read_markdown(path: &Path) -> Markdown {
    let mut buffer = Vec::new();
    match File::open(path).and_then(|file| file.take(READ).read_to_end(&mut buffer)) {
        Ok(_) => parse_markdown(&String::from_utf8_lossy(&buffer)),
        Err(_) => Markdown::default(),
    }
}

/// 設定與安裝清單可能很大；超過上限的檔案不解析。
pub(crate) fn read_config(path: &Path) -> Option<String> {
    read_text(path, 1024 * 1024)
}

pub(crate) fn read_json(path: &Path) -> Option<serde_json::Value> {
    serde_json::from_str(&read_config(path)?).ok()
}

fn read_text(path: &Path, max: u64) -> Option<String> {
    if !path.is_file() {
        return None;
    }
    let mut content = Vec::new();
    let read = File::open(path)
        .ok()?
        .take(max + 1)
        .read_to_end(&mut content)
        .ok()?;
    if read as u64 > max {
        return None;
    }
    String::from_utf8(content).ok()
}

pub(crate) fn valid_command_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 120
        && !matches!(name, "." | "..")
        && name
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.'))
}

/// Manifest 可以用相對路徑指定資源，不能藉此讀取外掛目錄之外的檔案。
pub(crate) fn plugin_resource(installation: &Path, relative: &str) -> Option<PathBuf> {
    let root = installation.canonicalize().ok()?;
    let relative = Path::new(relative);
    if !relative.components().all(|part| {
        matches!(
            part,
            std::path::Component::Normal(_) | std::path::Component::CurDir
        )
    }) {
        return None;
    }
    scoped_path(&root.join(relative), Some(&root))
}

/// 插件內的符號連結也只能指向該安裝目錄；一般技能保留共享資料夾連結。
fn scoped_path(path: &Path, installation: Option<&Path>) -> Option<PathBuf> {
    let Some(root) = installation else {
        return Some(path.to_path_buf());
    };
    let resolved = path.canonicalize().ok()?;
    resolved.starts_with(root).then_some(resolved)
}

/// 解析檔首的簡化前言：只認單行 `key: value`（可加引號）與 `|`、`>` 區塊；
/// 其餘 YAML 語法略過。沒有正確結束的前言視為一般內文。
pub fn parse_markdown(text: &str) -> Markdown {
    let text = text.strip_prefix('\u{feff}').unwrap_or(text);
    let mut markdown = Markdown::default();
    let mut body = text;
    if let Some((front, rest)) = split_frontmatter(text) {
        body = rest;
        for (key, value) in fields(front) {
            let value = Some(value).filter(|value| !value.is_empty());
            match key.as_str() {
                "name" => markdown.name = value,
                "description" => markdown.description = value,
                "argument-hint" | "argument_hint" => markdown.argument_hint = value,
                "user-invocable" => markdown.hidden = value.as_deref() == Some("false"),
                _ => {}
            }
        }
    }
    // 分隔線（`---`）不是說明。
    markdown.first_line = body
        .lines()
        .map(|line| line.trim().trim_start_matches('#').trim())
        .find(|line| !line.is_empty() && !line.chars().all(|character| character == '-'))
        .map(String::from);
    markdown
}

fn split_frontmatter(text: &str) -> Option<(&str, &str)> {
    let mut lines = text.split_inclusive('\n');
    let first = lines.next()?;
    if first.trim_end() != "---" {
        return None;
    }
    let start = first.len();
    let mut offset = start;
    for line in lines {
        if line.trim_end() == "---" {
            return Some((&text[start..offset], &text[offset + line.len()..]));
        }
        offset += line.len();
    }
    None
}

fn fields(front: &str) -> Vec<(String, String)> {
    let mut fields = Vec::new();
    let mut block: Option<(String, Vec<String>)> = None;
    for line in front.lines() {
        let indented = line.starts_with(' ') || line.starts_with('\t');
        if let Some((_, parts)) = block.as_mut() {
            if indented || line.trim().is_empty() {
                if !line.trim().is_empty() {
                    parts.push(line.trim().to_string());
                }
                continue;
            }
            if let Some((key, parts)) = block.take() {
                fields.push((key, parts.join(" ")));
            }
        }
        if indented || line.trim_start().starts_with('#') {
            continue;
        }
        let Some((key, value)) = line.split_once(':') else {
            continue;
        };
        let key = key.trim().to_string();
        let value = value.trim();
        if matches!(value, "|" | ">" | "|-" | ">-" | "|+" | ">+") {
            block = Some((key, Vec::new()));
            continue;
        }
        fields.push((key, unquote(value).trim().to_string()));
    }
    if let Some((key, parts)) = block {
        fields.push((key, parts.join(" ")));
    }
    fields
}

fn unquote(value: &str) -> &str {
    for quote in ['"', '\''] {
        if value.len() >= 2 && value.starts_with(quote) && value.ends_with(quote) {
            return &value[1..value.len() - 1];
        }
    }
    value
}

#[cfg(test)]
mod tests {
    use super::*;

    fn write(path: PathBuf, text: &str) {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, text).unwrap();
    }

    #[test]
    fn lists_only_enabled_claude_plugins_and_preserves_command_namespaces() {
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path();
        let project = root.join("project");
        let native = Native::new(root.join("claude"), root.join("codex"));
        let plugin = root.join("tooling");
        let disabled = root.join("disabled");
        let remote = root.join("another-project");
        write(
            native.claude_dir.join("settings.json"),
            r#"{"enabledPlugins":{"tooling@test":true,"disabled@test":true,"other@test":true}}"#,
        );
        write(
            project.join(".claude/settings.local.json"),
            r#"{"enabledPlugins":{"disabled@test":false}}"#,
        );
        write(
            native.claude_dir.join("plugins/installed_plugins.json"),
            &serde_json::json!({
                "version":2,"plugins":{
                    "tooling@test":[{"scope":"user","installPath":plugin}],
                    "disabled@test":[{"scope":"user","installPath":disabled}],
                    "other@test":[{"scope":"project","projectPath":remote,"installPath":disabled}]
                }
            })
            .to_string(),
        );
        write(
            plugin.join(".claude-plugin/plugin.json"),
            r#"{"name":"tooling","commands":["./extra/scan.md","../private.md"]}"#,
        );
        write(
            plugin.join("commands/check.md"),
            "---\ndescription: Check it\n---\n",
        );
        write(plugin.join("extra/scan.md"), "Scan it");
        write(root.join("private.md"), "Private");
        write(
            plugin.join("skills/plan/SKILL.md"),
            "---\nname: plan\ndescription: Make a plan\n---\n",
        );
        write(
            plugin.join("skills/hidden/SKILL.md"),
            "---\nuser-invocable: false\n---\n",
        );
        write(disabled.join("commands/hidden.md"), "Hidden");
        #[cfg(unix)]
        {
            use std::os::unix::fs::symlink;
            let outside = root.join("outside");
            write(outside.join("read.md"), "Not a plugin command");
            write(outside.join("skill/SKILL.md"), "---\nname: outside\n---\n");
            symlink(outside.join("read.md"), plugin.join("commands/linked.md")).unwrap();
            symlink(&outside, plugin.join("commands/linked-directory")).unwrap();
            fs::create_dir_all(plugin.join("skills/linked-file")).unwrap();
            symlink(
                outside.join("skill/SKILL.md"),
                plugin.join("skills/linked-file/SKILL.md"),
            )
            .unwrap();
            symlink(
                outside.join("skill"),
                plugin.join("skills/linked-directory"),
            )
            .unwrap();
        }
        let listed = list(&native, &project, "claude");
        assert_eq!(
            listed
                .iter()
                .map(|item| (item.name.as_str(), item.source))
                .collect::<Vec<_>>(),
            vec![
                ("/tooling:check", "plugin"),
                ("/tooling:plan", "plugin"),
                ("/tooling:scan", "plugin"),
            ]
        );
    }

    #[test]
    fn lists_codex_workspace_skills_and_uses_native_plugin_mentions() {
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path();
        let user = root.join("user");
        let repo = user.join("project");
        let project = repo.join("src");
        let native = Native::new(root.join("claude"), root.join("codex"))
            .with_search(Some(user.clone()), None);
        write(repo.join(".git/HEAD"), "ref: refs/heads/main");
        write(
            repo.join(".agents/skills/build/SKILL.md"),
            "---\nname: build\ndescription: Build it\n---\n",
        );
        write(
            user.join(".agents/skills/check/SKILL.md"),
            "---\nname: check\ndescription: Check it\n---\n",
        );
        write(
            user.join(".agents/skills/off/SKILL.md"),
            "---\nname: off\n---\n",
        );
        fs::create_dir_all(&project).unwrap();
        write(
            native.codex_dir.join("config.toml"),
            r#"
[plugins."tooling@test"]
enabled = true
[plugins."inactive@test"]
enabled = false
[[skills.config]]
path = "~/.agents/skills/off/SKILL.md"
enabled = false
"#,
        );
        let plugin = native.codex_dir.join("plugins/cache/test/tooling/1.10");
        write(
            plugin.join(".codex-plugin/plugin.json"),
            r#"{"name":"tooling","skills":"./actions"}"#,
        );
        write(
            plugin.join("actions/audit/SKILL.md"),
            "---\nname: audit\n---\n",
        );
        #[cfg(unix)]
        {
            let outside = root.join("outside/SKILL.md");
            write(outside.clone(), "---\nname: outside\n---\n");
            fs::create_dir_all(plugin.join("actions/link")).unwrap();
            std::os::unix::fs::symlink(outside, plugin.join("actions/link/SKILL.md")).unwrap();
        }
        write(
            native
                .codex_dir
                .join("plugins/cache/test/tooling/1.9/.codex-plugin/plugin.json"),
            r#"{"name":"tooling"}"#,
        );
        write(
            native
                .codex_dir
                .join("plugins/cache/test/tooling/1.9/skills/obsolete/SKILL.md"),
            "obsolete",
        );
        write(
            native
                .codex_dir
                .join("plugins/cache/test/inactive/1.0/.codex-plugin/plugin.json"),
            r#"{"name":"inactive"}"#,
        );
        let listed = list(&native, &project, "codex");
        assert_eq!(
            listed
                .iter()
                .map(|item| (item.name.as_str(), item.source))
                .collect::<Vec<_>>(),
            vec![
                ("$audit", "plugin"),
                ("$build", "skill"),
                ("$check", "skill"),
                ("$tooling@test", "plugin"),
            ]
        );
        assert_eq!(
            listed.last().unwrap().insert_text.as_deref(),
            Some("[@tooling](plugin://tooling@test)")
        );
    }

    #[test]
    fn frontmatter_fields_and_body_fallback() {
        let parsed = parse_markdown(
            "---\nname: \"review-pr\"\ndescription: '審查目前的變更'\nargument-hint: [pr-number]\nallowed-tools: Bash(git diff:*)\n---\n# 標題\n內文\n",
        );
        assert_eq!(
            parsed,
            Markdown {
                name: Some("review-pr".into()),
                description: Some("審查目前的變更".into()),
                argument_hint: Some("[pr-number]".into()),
                hidden: false,
                first_line: Some("標題".into()),
            }
        );
        let folded = parse_markdown(
            "---\ndescription: >\n  Fold this\n  across lines\nmodel: opus\n---\nBody\n",
        );
        assert_eq!(
            folded.description.as_deref(),
            Some("Fold this across lines")
        );
        assert_eq!(folded.first_line.as_deref(), Some("Body"));

        let plain = parse_markdown("\u{feff}\n\n## Explain the code\n\nmore\n");
        assert_eq!(plain.description, None);
        assert_eq!(plain.first_line.as_deref(), Some("Explain the code"));

        let unclosed = parse_markdown("---\ndescription: never closed\n");
        assert_eq!(unclosed.description, None);
        assert_eq!(
            unclosed.first_line.as_deref(),
            Some("description: never closed")
        );
        assert_eq!(parse_markdown(""), Markdown::default());
    }

    #[test]
    fn commands_merge_project_user_and_skills() {
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path();
        let native = Native::new(root.join("claude"), root.join("codex"));
        let project = root.join("project");
        let write = |path: PathBuf, content: &str| {
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(path, content).unwrap();
        };
        write(
            project.join(".claude/commands/deploy.md"),
            "---\ndescription: 專案部署\nargument-hint: <env>\n---\n",
        );
        write(
            project.join(".claude/commands/frontend/component.md"),
            "Create a component\n",
        );
        write(project.join(".claude/commands/notes.txt"), "not a command");
        write(
            native.claude_dir.join("commands/deploy.md"),
            "---\ndescription: 使用者部署\n---\n",
        );
        write(
            native.claude_dir.join("commands/a/b/nested.md"),
            "---\nmodel: x\n---\n",
        );
        write(
            native.claude_dir.join("commands/long.md"),
            &"說".repeat(300),
        );
        write(
            root.join("shared/linked/SKILL.md"),
            "---\nname: linked-skill\ndescription: 從連結來的技能\n---\n",
        );
        #[cfg(unix)]
        {
            fs::create_dir_all(native.claude_dir.join("skills")).unwrap();
            std::os::unix::fs::symlink(
                root.join("shared/linked"),
                native.claude_dir.join("skills/linked"),
            )
            .unwrap();
        }
        write(
            native.claude_dir.join("skills/deploy/SKILL.md"),
            "---\ndescription: 技能部署\n---\n",
        );
        write(
            native.claude_dir.join("skills/empty/README.md"),
            "no skill file",
        );
        write(
            project.join(".claude/skills/local/SKILL.md"),
            "# Local skill\n",
        );

        let listed = list(&native, &project, "claude");
        let find = |name: &str| listed.iter().find(|command| command.name == name).cloned();
        assert_eq!(
            find("/deploy"),
            Some(Command {
                name: "/deploy".into(),
                insert_text: None,
                description: Some("專案部署".into()),
                argument_hint: Some("<env>".into()),
                source: "project",
            })
        );
        assert_eq!(
            find("/component").unwrap().description.as_deref(),
            Some("(frontend) Create a component")
        );
        assert_eq!(
            find("/nested").unwrap().description.as_deref(),
            Some("(a/b)")
        );
        assert_eq!(find("/nested").unwrap().source, "user");
        assert_eq!(
            find("/long").unwrap().description.unwrap().chars().count(),
            DESCRIPTION + 1
        );
        assert_eq!(find("/local").unwrap().source, "skill");
        assert_eq!(
            find("/local").unwrap().description.as_deref(),
            Some("Local skill")
        );
        #[cfg(unix)]
        assert_eq!(
            find("/linked-skill").unwrap().description.as_deref(),
            Some("從連結來的技能")
        );
        assert!(find("/notes").is_none() && find("/empty").is_none());
        let names = listed
            .iter()
            .map(|command| command.name.as_str())
            .collect::<Vec<_>>();
        let mut sorted = names.clone();
        sorted.sort();
        assert_eq!(names, sorted);
        assert_eq!(names.iter().filter(|name| **name == "/deploy").count(), 1);

        write(
            native.codex_dir.join("prompts/fix.md"),
            "---\ndescription: Fix it\nargument-hint: FILE=<path>\n---\n",
        );
        assert_eq!(
            list(&native, &project, "codex"),
            vec![Command {
                name: "/prompts:fix".into(),
                insert_text: None,
                description: Some("Fix it".into()),
                argument_hint: Some("FILE=<path>".into()),
                source: "prompt",
            }]
        );
        assert!(list(&native, &project, "shell").is_empty());
        assert!(list(&native, &root.join("missing"), "codex").len() == 1);
    }
}
