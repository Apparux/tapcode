//! 回退（`/rewind`）留下的分叉與每一輪的開頭，照紀錄一行一行掃出來；哪一行算什麼由各 CLI 的紀錄外掛
//! 判斷（`Harness::rounds_line`，例如 `harness/claude/rewinds.rs`；這裡收的 `rules` 就是它），這裡只管
//! 記下來、存起來。
//!
//! Claude Code 回退對話之後，下一則提問接在被回退那則提問的父訊息底下，被丟掉的那段仍留在紀錄檔裡；
//! CLI 只顯示最新的那一支（從最後一則訊息沿 `parentUuid` 往回走）。紀錄檔只會往後寫，
//! 所以同一個父訊息底下出現第二則提問時，從第一則提問到這一則之前的內容都是丟掉的分支（[`Lines::branch`]）。
//!
//! 同一趟也記下每一輪（你的提問）的開頭在哪裡（[`Lines::round`]）：對話右側的跳轉點照這個畫出整段對話
//! 有多長，包括還沒讀進來的部分。沒有回退的 CLI（Codex）只記每一輪的開頭。
//!
//! 每個檔案從頭掃一次，之後只掃新增的部分；結果依路徑快取。掃描結果也存到資料目錄
//! （`set_index_dir`），服務重新啟動後從上次掃到的地方接著掃，不必再從頭讀幾百 MB 的紀錄。

use crate::transcript::{for_each_line_from, LINE_LIMIT};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    fs::File,
    io::{self, BufReader, Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    sync::{Arc, Mutex, OnceLock},
    time::{Duration, SystemTime},
};

/// 存檔的格式：記的東西變了就加一，舊的存檔不用、從頭重掃一次。
const INDEX_VERSION: u32 = 3;
/// 新掃了這麼多才把掃描結果存一次（重新啟動後最多重掃這麼多）。
const SAVE_EVERY: u64 = 1024 * 1024;
/// 比對檔案有沒有被換掉、改寫：掃到的位置之前最後這麼多位元組。
const TAIL_PRINT: u64 = 4096;
/// 這麼久沒更新的掃描結果（紀錄多半已經刪了）在啟動時清掉。
const INDEX_KEEP: Duration = Duration::from_secs(30 * 86_400);

static INDEX_DIR: OnceLock<PathBuf> = OnceLock::new();

/// 掃描結果存在哪個資料夾（服務啟動時設定一次）；順便清掉很久沒更新的。
pub fn set_index_dir(dir: PathBuf) {
    if std::fs::create_dir_all(&dir).is_err() {
        return;
    }
    for entry in std::fs::read_dir(&dir).into_iter().flatten().flatten() {
        let stale = entry
            .metadata()
            .and_then(|meta| meta.modified())
            .ok()
            .and_then(|modified| SystemTime::now().duration_since(modified).ok())
            .is_some_and(|age| age > INDEX_KEEP);
        if stale {
            let _ = std::fs::remove_file(entry.path());
        }
    }
    let _ = INDEX_DIR.set(dir);
}

#[derive(Default)]
struct Scan {
    /// 已經看過資料目錄裡存的掃描結果（每個檔案只在第一次讀時看）。
    loaded: bool,
    /// 存到資料目錄時掃到哪裡。
    saved: u64,
    /// 檔案的 inode：換成另一個檔案就從頭掃。
    inode: u64,
    /// 掃到哪裡（最後一個完整行之後）。
    end: u64,
    lines: Lines,
}

/// 一行紀錄怎麼算（各 CLI 的外掛給，見 `Harness::rounds_line`）：記到 `Lines`。
pub type Rules<'a> = dyn Fn(&mut Lines, u64, &[u8]) + 'a;

/// 逐行掃出來的結果（存到資料目錄的就是這些）。外掛照紀錄的一行呼叫 `branch`、`round`，
/// 自己要記的狀態（例如「最後看到的是工作」）放在 `flags`。
#[derive(Default, Serialize, Deserialize)]
pub struct Lines {
    /// 父訊息 → 它底下第一則提問的行首。
    first: HashMap<String, u64>,
    /// 丟掉的範圍：[第一則提問的行首, 重問那一行的行首)，依起點排序、互不重疊。
    ranges: Vec<(u64, u64)>,
    /// 每一輪的開頭（你的提問那一行的行首），依序；工作中插入的話、斜杠命令不算。
    rounds: Vec<u64>,
    /// 外掛自己記著的幾個旗標（跟著掃描結果一起存）。
    pub flags: u8,
}

impl Lines {
    /// 一則提問接在 `parent` 後面：`parent` 底下已經有過第一則提問時，從那一則到這裡是回退丟掉的
    /// 分支，記下來並傳回 true；不然記下這是 `parent` 底下的第一則。
    pub fn branch(&mut self, parent: String, offset: u64) -> bool {
        match self.first.get(&parent) {
            Some(&start) => {
                add(&mut self.ranges, start, offset);
                true
            }
            None => {
                self.first.insert(parent, offset);
                false
            }
        }
    }

    /// 這一行是一輪的開頭。
    pub fn round(&mut self, offset: u64) {
        self.rounds.push(offset);
    }
}

/// 每個檔案一把鎖：第一次掃大檔案時不會擋住其他會話的讀取。
static SCANS: OnceLock<Mutex<HashMap<PathBuf, Arc<Mutex<Scan>>>>> = OnceLock::new();

fn scan_of(path: &Path) -> Arc<Mutex<Scan>> {
    SCANS
        .get_or_init(Default::default)
        .lock()
        .unwrap()
        .entry(path.to_path_buf())
        .or_default()
        .clone()
}

/// 清除解析快取：捨棄這些紀錄的掃描結果（記憶體中的與已存檔的）與共用頁快取，下次從頭掃描。傳回刪除的存檔數。
pub fn forget(paths: &[PathBuf]) -> usize {
    crate::transcript::clear_shared_cache();
    if let Some(scans) = SCANS.get() {
        let mut scans = scans.lock().unwrap();
        for path in paths {
            scans.remove(path);
        }
    }
    let Some(index) = INDEX_DIR.get() else {
        return 0;
    };
    paths
        .iter()
        .filter(|path| std::fs::remove_file(index_file(index, path)).is_ok())
        .count()
}

/// 掃新增的部分，傳回回退丟掉的範圍（位元組，左閉右開，依起點排序、互不重疊；沒有回退的 CLI 是空的）。
pub fn scan(path: &Path, rules: &Rules<'_>) -> io::Result<Vec<(u64, u64)>> {
    scan_in(path, INDEX_DIR.get().map(PathBuf::as_path), rules)
}

/// `offset` 之前每一輪的開頭（丟掉的分支裡的不算），依序；先 `scan` 過才準。
pub fn round_starts(path: &Path, offset: u64, abandoned: &[(u64, u64)]) -> Vec<u64> {
    let scan = scan_of(path);
    let scan = scan.lock().unwrap();
    let rounds = &scan.lines.rounds;
    rounds[..rounds.partition_point(|&at| at < offset)]
        .iter()
        .copied()
        .filter(|&at| {
            !abandoned
                .iter()
                .any(|&(start, end)| start <= at && at < end)
        })
        .collect()
}

/// `offset` 之前最後一輪的開頭（丟掉的分支裡的不算）；先 `scan` 過才準。
pub fn last_round_start(path: &Path, offset: u64, abandoned: &[(u64, u64)]) -> Option<u64> {
    let scan = scan_of(path);
    let scan = scan.lock().unwrap();
    let rounds = &scan.lines.rounds;
    rounds[..rounds.partition_point(|&at| at < offset)]
        .iter()
        .rev()
        .copied()
        .find(|&at| {
            !abandoned
                .iter()
                .any(|&(start, end)| start <= at && at < end)
        })
}

/// `offset` 之前有幾輪（丟掉的分支裡的不算）；先 `scan` 過才準。
pub fn rounds_before(path: &Path, offset: u64, abandoned: &[(u64, u64)]) -> u64 {
    let scan = scan_of(path);
    let scan = scan.lock().unwrap();
    let rounds = &scan.lines.rounds;
    rounds[..rounds.partition_point(|&at| at < offset)]
        .iter()
        .filter(|&&at| {
            !abandoned
                .iter()
                .any(|&(start, end)| start <= at && at < end)
        })
        .count() as u64
}

fn scan_in(path: &Path, index: Option<&Path>, rules: &Rules<'_>) -> io::Result<Vec<(u64, u64)>> {
    let mut file = File::open(path)?;
    let metadata = file.metadata()?;
    // 檔案的識別（inode）：紀錄被換成另一個檔案時從頭重掃。讀不到識別的系統是 0，只照長度判斷。
    let inode = crate::system::access::file_id(&metadata).unwrap_or(0);
    let scan = scan_of(path);
    let mut scan = scan.lock().unwrap();
    let mut resumed = false;
    if !scan.loaded {
        scan.loaded = true;
        let saved = index.and_then(|index| load(index, path, &mut file, inode, metadata.len()));
        if let Some(saved) = saved {
            *scan = saved;
            resumed = true;
        }
    }
    if scan.inode != inode || metadata.len() < scan.end {
        *scan = Scan {
            loaded: true,
            inode,
            ..Scan::default()
        };
    }
    if metadata.len() > scan.end {
        let started = std::time::Instant::now();
        let from = scan.end;
        file.seek(SeekFrom::Start(from))?;
        let reader = BufReader::with_capacity(256 * 1024, file.take(metadata.len() - from));
        let lines = &mut scan.lines;
        let end = for_each_line_from(reader, LINE_LIMIT, from, |offset, line| {
            rules(lines, offset, line);
            true
        })?;
        scan.end = end;
        // 長紀錄的掃描（第一次從頭掃、或重新啟動後接著存的結果掃）記進效能指標。
        if resumed || end - from >= 256 * 1024 {
            let spent = started.elapsed().as_secs_f64() * 1000.0;
            crate::metrics::metrics().scan(end - from, spent, resumed);
        }
        if let Some(index) = index.filter(|_| end.saturating_sub(scan.saved) >= SAVE_EVERY) {
            if save(index, path, &scan).is_ok() {
                scan.saved = end;
            }
        }
    } else if resumed {
        crate::metrics::metrics().scan(0, 0.0, true);
    }
    Ok(scan.lines.ranges.clone())
}

/// 存到資料目錄的掃描結果。
#[derive(Serialize)]
struct SavedRef<'a> {
    version: u32,
    inode: u64,
    end: u64,
    tail: &'a str,
    lines: &'a Lines,
}

#[derive(Deserialize)]
struct Saved {
    /// 舊的存檔沒有這一欄、或格式不同：不用，從頭重掃一次。
    version: u32,
    inode: u64,
    end: u64,
    /// `end` 之前最後 4 KB 的 SHA-256：檔案被換掉或改寫過就不用。
    tail: String,
    lines: Lines,
}

/// 這份紀錄的掃描結果存在哪個檔案（依路徑的 SHA-256 命名）。
fn index_file(index: &Path, path: &Path) -> PathBuf {
    // Unix 上是路徑原本的位元組（跟以前存的檔名一樣）。
    let digest = Sha256::digest(path.as_os_str().as_encoded_bytes());
    let name: String = digest[..16]
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    index.join(format!("{name}.json"))
}

/// `end` 之前最後一段的 SHA-256。
fn tail_print(file: &mut File, end: u64) -> io::Result<String> {
    let start = end.saturating_sub(TAIL_PRINT);
    file.seek(SeekFrom::Start(start))?;
    let mut bytes = vec![0u8; (end - start) as usize];
    file.read_exact(&mut bytes)?;
    Ok(Sha256::digest(&bytes)
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect())
}

fn save(index: &Path, path: &Path, scan: &Scan) -> io::Result<()> {
    let tail = tail_print(&mut File::open(path)?, scan.end)?;
    let bytes = serde_json::to_vec(&SavedRef {
        version: INDEX_VERSION,
        inode: scan.inode,
        end: scan.end,
        tail: &tail,
        lines: &scan.lines,
    })?;
    let target = index_file(index, path);
    let temporary = target.with_extension(format!("json.{}", std::process::id()));
    std::fs::write(&temporary, bytes)?;
    std::fs::rename(&temporary, &target)
}

/// 上次存的掃描結果：同一個檔案（inode 相同）、沒有變短、掃到的地方之前沒被改過才用。
fn load(index: &Path, path: &Path, file: &mut File, inode: u64, len: u64) -> Option<Scan> {
    let bytes = std::fs::read(index_file(index, path)).ok()?;
    let saved: Saved = serde_json::from_slice(&bytes).ok()?;
    if saved.version != INDEX_VERSION
        || saved.inode != inode
        || saved.end > len
        || tail_print(file, saved.end).ok()? != saved.tail
    {
        return None;
    }
    Some(Scan {
        loaded: true,
        saved: saved.end,
        inode,
        end: saved.end,
        lines: saved.lines,
    })
}

/// 加入一段範圍並和重疊的合併（再次回退到更早的地方會蓋過之前的範圍）。
fn add(ranges: &mut Vec<(u64, u64)>, start: u64, end: u64) {
    let (mut start, mut end) = (start, end);
    ranges.retain(|&(from, to)| {
        if from <= end && start <= to {
            start = start.min(from);
            end = end.max(to);
            false
        } else {
            true
        }
    });
    let at = ranges.partition_point(|&(from, _)| from < start);
    ranges.insert(at, (start, end));
}

#[cfg(test)]
mod tests {
    use super::*;
    use memchr::memmem;
    use serde_json::{json, Value};
    use std::fs;

    fn claude() -> impl Fn(&mut Lines, u64, &[u8]) {
        crate::harness::claude::rewinds::line
    }

    fn codex() -> impl Fn(&mut Lines, u64, &[u8]) {
        crate::harness::codex::rounds_line
    }

    fn prompt(uuid: &str, parent: Option<&str>, text: &str) -> String {
        format!(
            "{}\n",
            json!({"type":"user","uuid":uuid,"parentUuid":parent,"message":{"role":"user","content":text}})
        )
    }

    fn reply(uuid: &str, parent: &str) -> String {
        format!(
            "{}\n",
            json!({"type":"assistant","uuid":uuid,"parentUuid":parent,"message":{"role":"assistant","content":[{"type":"text","text":"ok"}]}})
        )
    }

    fn result(uuid: &str, parent: &str) -> String {
        format!(
            "{}\n",
            json!({"type":"user","uuid":uuid,"parentUuid":parent,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t","content":"x"}]}})
        )
    }

    /// 寫入各行，傳回每一行的行首位置。
    fn write(path: &Path, lines: &[String]) -> Vec<u64> {
        let mut offsets = Vec::new();
        let mut total = 0;
        for line in lines {
            offsets.push(total);
            total += line.len() as u64;
        }
        fs::write(path, lines.concat()).unwrap();
        offsets
    }

    #[test]
    fn a_second_prompt_under_the_same_parent_abandons_the_first_branch() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("a.jsonl");
        let mut lines = vec![
            prompt("a", None, "first"),
            reply("b", "a"),
            prompt("c", Some("b"), "second"),
            reply("d", "c"),
        ];
        let offsets = write(&path, &lines);
        assert!(scan(&path, &claude()).unwrap().is_empty());

        // 回退到「second」之前再問：新提問接在 b 底下。只掃新增的部分也找得到。
        lines.push(prompt("e", Some("b"), "again"));
        lines.push(reply("f", "e"));
        let offsets_after = write(&path, &lines);
        assert_eq!(&offsets_after[..4], &offsets[..]);
        assert_eq!(
            scan(&path, &claude()).unwrap(),
            [(offsets[2], offsets_after[4])]
        );

        // 再回退到 e 之前：範圍往前延伸並合併；沒有父訊息的提問不算回退。
        lines.push(prompt("g", Some("b"), "third try"));
        lines.push(prompt("h", None, "synthetic"));
        let offsets = write(&path, &lines);
        assert_eq!(scan(&path, &claude()).unwrap(), [(offsets[2], offsets[6])]);
    }

    #[test]
    fn the_scan_is_saved_and_picked_up_after_a_restart() {
        let directory = tempfile::tempdir().unwrap();
        let index = directory.path().join("index");
        fs::create_dir_all(&index).unwrap();
        let path = directory.path().join("long.jsonl");
        let mut lines = vec![
            prompt("a", None, "first"),
            reply("b", "a"),
            prompt("c", Some("b"), "second"),
        ];
        // 超過 SAVE_EVERY 才會存。
        let filler = "x".repeat(2000);
        for number in 0..600 {
            lines.push(format!(
                "{}\n",
                json!({"type":"assistant","uuid":format!("r{number}"),"parentUuid":"c","message":{"role":"assistant","content":[{"type":"text","text":filler}]}})
            ));
        }
        lines.push(prompt("e", Some("b"), "again"));
        lines.push(reply("f", "e"));
        let offsets = write(&path, &lines);
        let expected = vec![(offsets[2], offsets[603])];
        assert_eq!(scan_in(&path, Some(&index), &claude()).unwrap(), expected);
        assert!(index_file(&index, &path).is_file());

        // 重新啟動：記憶體裡的沒了。把很前面的「second」改成不是提問（長度不變）：
        // 用存著的結果就不會從頭重掃，丟掉的範圍照舊。
        let forget = || SCANS.get().unwrap().lock().unwrap().remove(&path);
        forget();
        let mut bytes = fs::read(&path).unwrap();
        let at = offsets[2] as usize;
        let line = &mut bytes[at..offsets[3] as usize];
        let found = memmem::find(line, br#""type":"user""#).unwrap();
        line[found..found + 13].copy_from_slice(br#""type":"usex""#);
        fs::write(&path, &bytes).unwrap();
        assert_eq!(scan_in(&path, Some(&index), &claude()).unwrap(), expected);
        // 每一輪的開頭也照存著的：「second」仍算一輪（從頭重掃就不算了）。
        assert_eq!(rounds_before(&path, offsets[3], &[]), 2);

        // 掃到的位置之前最後一段被改過：存的結果不能用，從頭重掃（看得到前面的改動）。
        forget();
        let end = bytes.len() - 3;
        bytes[end] = b'#';
        fs::write(&path, &bytes).unwrap();
        assert!(scan_in(&path, Some(&index), &claude()).unwrap().is_empty());
    }

    #[test]
    fn rounds_skip_inserted_messages_commands_and_abandoned_prompts() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("rounds.jsonl");
        let tool = |uuid: &str, parent: &str| {
            format!(
                "{}\n",
                json!({"type":"assistant","uuid":uuid,"parentUuid":parent,"message":{"role":"assistant","content":[{"type":"tool_use","id":"t","name":"Bash","input":{}}]}})
            )
        };
        let lines = vec![
            prompt("a", None, "first"),
            tool("b", "a"),
            result("c", "b"),
            // 工作中插入的話：前面最後是工具結果。
            prompt("d", Some("c"), "also check the tests"),
            reply("e", "d"),
            prompt(
                "f",
                Some("e"),
                "<command-name>/model</command-name>\n<command-message>model</command-message>",
            ),
            prompt("g", Some("f"), "<system-reminder>x</system-reminder>second"),
            reply("h", "g"),
            // 之後被回退丟掉；丟掉的那段最後在呼叫工具，重問的那則仍是一輪。
            prompt("i", Some("h"), "third"),
            tool("j", "i"),
            prompt("k", Some("h"), "third again"),
            reply("l", "k"),
            prompt("m", Some("l"), "[Request interrupted by user]"),
            prompt("n", Some("m"), "fourth"),
        ];
        let offsets = write(&path, &lines);
        let abandoned = scan_in(&path, None, &claude()).unwrap();
        assert_eq!(abandoned, [(offsets[8], offsets[10])]);
        let before = |line: usize| rounds_before(&path, offsets[line], &abandoned);
        assert_eq!(before(3), 1);
        assert_eq!(before(6), 1);
        assert_eq!(before(8), 2);
        assert_eq!(before(10), 2);
        assert_eq!(before(13), 3);
        assert_eq!(rounds_before(&path, u64::MAX, &abandoned), 4);
        // 跳轉點的大綱：照每一輪的開頭只讀那幾行，丟掉的分支不算。
        let outline = |before: u64, limit: usize| {
            crate::transcript::outline(
                &path,
                &claude(),
                &mut crate::harness::claude::parse::Parser::new(None),
                before,
                limit,
            )
            .unwrap()
            .into_iter()
            .map(|prompt| (prompt.offset, prompt.text))
            .collect::<Vec<_>>()
        };
        assert_eq!(
            outline(u64::MAX, 2),
            [
                (offsets[10], "third again".to_string()),
                (offsets[13], "fourth".to_string())
            ]
        );
        assert_eq!(
            outline(offsets[13], 10)
                .into_iter()
                .map(|(_, text)| text)
                .collect::<Vec<_>>(),
            ["first", "second", "third again"]
        );
        // 讀不出字的那一輪也占一列（空的），後面的不錯開。
        struct Unreadable(u64, crate::harness::claude::parse::Parser);
        impl crate::transcript::LineParser for Unreadable {
            fn parse_line(&mut self, raw: &[u8], out: &mut Vec<crate::transcript::Event>) {
                self.1.parse_line(raw, out);
            }
            fn parse_line_at(
                &mut self,
                offset: u64,
                raw: &[u8],
                out: &mut Vec<crate::transcript::Event>,
            ) {
                if offset != self.0 {
                    self.1.parse_line_at(offset, raw, out);
                }
            }
        }
        let prompts = crate::transcript::outline(
            &path,
            &claude(),
            &mut Unreadable(offsets[6], crate::harness::claude::parse::Parser::new(None)),
            u64::MAX,
            10,
        )
        .unwrap();
        assert_eq!(
            prompts
                .iter()
                .map(|prompt| (prompt.offset, prompt.text.as_str()))
                .collect::<Vec<_>>(),
            [
                (offsets[0], "first"),
                (offsets[6], ""),
                (offsets[10], "third again"),
                (offsets[13], "fourth")
            ]
        );
    }

    #[test]
    fn codex_rounds_start_at_the_first_message_of_each_turn() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("rollout.jsonl");
        let event = |payload: Value| {
            format!(
                "{}\n",
                json!({"timestamp":"2026-10-20T00:00:00.000Z","type":"event_msg","payload":payload})
            )
        };
        let lines = vec![
            event(
                json!({"type":"user_message","message":"<environment_context>\n</environment_context>"}),
            ),
            event(json!({"type":"task_started"})),
            event(json!({"type":"user_message","message":"修复登录"})),
            // 同一則訊息的另一條紀錄、工作中插入的話：都不是新的一輪。
            event(
                json!({"type":"item_completed","item":{"type":"UserMessage","id":"u1","content":[{"type":"text","text":"修复登录"}]}}),
            ),
            event(json!({"type":"user_message","message":"先别改样式"})),
            event(json!({"type":"task_complete"})),
            event(json!({"type":"task_started"})),
            event(
                json!({"type":"item_completed","item":{"type":"UserMessage","id":"u2","content":[{"type":"text","text":"看这张图"},{"type":"local_image","path":"/tmp/a.png"}]}}),
            ),
            event(json!({"type":"turn_aborted","reason":"interrupted"})),
            event(json!({"type":"user_message","message":"再跑一次测试"})),
        ];
        let offsets = write(&path, &lines);
        assert!(scan_in(&path, None, &codex()).unwrap().is_empty());
        let before = |line: usize| rounds_before(&path, offsets[line], &[]);
        assert_eq!(before(4), 1);
        assert_eq!(before(7), 1);
        assert_eq!(before(9), 2);
        assert_eq!(rounds_before(&path, u64::MAX, &[]), 3);
    }

    /// 手動量長紀錄的冷啟動（不在平常的測試裡跑）：
    /// `TAP_REWIND_BENCH=<紀錄檔> cargo test --release rewind_cold_start -- --ignored --nocapture`
    #[test]
    #[ignore]
    fn rewind_cold_start() {
        let Ok(path) = std::env::var("TAP_REWIND_BENCH") else {
            return;
        };
        let path = PathBuf::from(path);
        let format: &Rules<'_> = if path.to_string_lossy().contains("/.codex/") {
            &crate::harness::codex::rounds_line
        } else {
            &crate::harness::claude::rewinds::line
        };
        let index = tempfile::tempdir().unwrap();
        let started = std::time::Instant::now();
        let first = scan_in(&path, Some(index.path()), format).unwrap();
        let scratch = started.elapsed();
        let rounds = rounds_before(&path, u64::MAX, &first);
        SCANS.get().unwrap().lock().unwrap().remove(&path);
        let started = std::time::Instant::now();
        let second = scan_in(&path, Some(index.path()), format).unwrap();
        let resumed = started.elapsed();
        assert_eq!(first, second);
        assert_eq!(rounds_before(&path, u64::MAX, &second), rounds);
        let size = fs::metadata(&path).unwrap().len() as f64 / 1e6;
        println!(
            "{size:.0} MB：从头扫 {scratch:?}，接着存的结果 {resumed:?}，丢掉的范围 {}，{rounds} 轮",
            first.len()
        );
    }

    #[test]
    fn parallel_tool_results_and_meta_lines_are_not_rewinds() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("b.jsonl");
        let lines = vec![
            prompt("a", None, "run both"),
            reply("b1", "a"),
            reply("b2", "b1"),
            // 平行工具呼叫：兩個結果各自接在自己的呼叫底下，也可能接在同一個訊息底下。
            result("r1", "b2"),
            result("r2", "b2"),
            format!(
                "{}\n",
                json!({"type":"user","uuid":"m","parentUuid":"r2","isMeta":true,"message":{"content":"caveat"}})
            ),
            format!(
                "{}\n",
                json!({"type":"user","uuid":"s","parentUuid":"r2","isCompactSummary":true,"message":{"content":"summary"}})
            ),
            prompt("p", Some("r2"), "next"),
        ];
        write(&path, &lines);
        assert!(scan(&path, &claude()).unwrap().is_empty());
    }

    #[test]
    fn a_replaced_file_is_scanned_from_the_start() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("c.jsonl");
        let lines = vec![
            prompt("a", None, "one"),
            reply("b", "a"),
            prompt("c", Some("b"), "two"),
            prompt("d", Some("b"), "three"),
        ];
        let offsets = write(&path, &lines);
        assert_eq!(scan(&path, &claude()).unwrap(), [(offsets[2], offsets[3])]);
        // 換成另一個（較短的）檔案：舊的掃描結果作廢。
        fs::remove_file(&path).unwrap();
        write(&path, &lines[..2]);
        assert!(scan(&path, &claude()).unwrap().is_empty());
    }

    #[test]
    fn has_prompt_ignores_meta_and_tool_lines() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("d.jsonl");
        write(
            &path,
            &[
                format!(
                    "{}\n",
                    json!({"type":"permission-mode","permissionMode":"default"})
                ),
                format!(
                    "{}\n",
                    json!({"type":"user","uuid":"m","isMeta":true,"message":{"content":"caveat"}})
                ),
                result("r", "x"),
            ],
        );
        assert!(!crate::harness::claude::rewinds::has_prompt(&path).unwrap());
        let mut lines = vec![prompt("a", None, "hello")];
        lines.push(reply("b", "a"));
        write(&path, &lines);
        assert!(crate::harness::claude::rewinds::has_prompt(&path).unwrap());
    }

    #[test]
    fn ranges_merge_when_they_overlap() {
        let mut ranges = vec![(10, 20), (40, 50)];
        add(&mut ranges, 60, 70);
        add(&mut ranges, 15, 45);
        assert_eq!(ranges, [(10, 50), (60, 70)]);
        add(&mut ranges, 0, 5);
        assert_eq!(ranges, [(0, 5), (10, 50), (60, 70)]);
    }
}
