//! 寫依賴與接上步驟時的成環檢查：看記下的依賴，也看「工作範圍」隱含的等待。
//!
//! 邊的方向是 before → after（after 要等 before）。除了記下的依賴，另有兩種隱含的邊：
//! - 返工任務 → 原任務：原任務的工作範圍包含從它返工出來的任務，所以原任務要等返工做完。
//! - 任務、步驟 → 所屬需求：需求的完成、通過與合入包含它的任務與步驟。
//!
//! 接到任務的步驟與那個任務是同一件工作，合成一個節點。整張圖先建一次鄰接表，每次查詢是線性的。

use super::*;
use crate::teams::dashboard::TeamBatch;

/// 圖上的一條邊是怎麼來的。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Hop {
    /// 記下的依賴。
    Dependency,
    /// 返工任務 → 原任務。
    Rework,
    /// 任務、步驟 → 所屬需求。
    Member,
}

/// 一條路徑：經過的節點（含兩端）與每一段的來由（比節點少一個）。
pub(super) struct Path {
    pub nodes: Vec<String>,
    pub hops: Vec<Hop>,
}

/// 照任務 ID、編號（不分大小寫）或編號裡的數字找任務，與 [`find_task`] 相同（重複時取先寫入的）。
struct TaskIndex<'a> {
    tasks: &'a [TaskHead],
    by_id: HashMap<&'a str, usize>,
    by_code: HashMap<String, usize>,
    by_number: HashMap<u64, usize>,
}

impl<'a> TaskIndex<'a> {
    fn new(tasks: &'a [TaskHead]) -> Self {
        let mut index = Self {
            tasks,
            by_id: HashMap::new(),
            by_code: HashMap::new(),
            by_number: HashMap::new(),
        };
        for (i, task) in tasks.iter().enumerate() {
            index.by_id.entry(task.id.as_str()).or_insert(i);
            index
                .by_code
                .entry(task.code.to_ascii_uppercase())
                .or_insert(i);
            if let Some(num) = parse_prefixed_number(&task.code, 'T') {
                index.by_number.entry(num).or_insert(i);
            }
        }
        index
    }

    fn find(&self, hint: &str) -> Option<usize> {
        let hint = hint.trim();
        if hint.is_empty() {
            return None;
        }
        self.by_id
            .get(hint)
            .or_else(|| self.by_code.get(&hint.to_ascii_uppercase()))
            .or_else(|| parse_prefixed_number(hint, 'T').and_then(|num| self.by_number.get(&num)))
            .copied()
    }
}

fn filled(value: &Option<String>) -> Option<&str> {
    value.as_deref().map(str::trim).filter(|s| !s.is_empty())
}

/// 任務在圖上的鍵（存下來的引用 `task:<編號>` 轉成大寫）。
pub(super) fn task_key(code: &str) -> String {
    format!("TASK:{}", code.trim().to_ascii_uppercase())
}

fn requirement_key(id: &str) -> String {
    format!("REQUIREMENT:{}", id.trim().to_ascii_uppercase())
}

fn step_key(id: &str) -> String {
    format!("STEP:{}", id.trim().to_ascii_uppercase())
}

/// 依賴與工作範圍合成的圖。
pub(super) struct PlanGraph {
    edges: HashMap<String, Vec<(String, Hop)>>,
    /// 接到任務的步驟：步驟的鍵 → 任務的鍵。
    linked: HashMap<String, String>,
    /// 鍵 → 寫在訊息裡的引用。
    names: HashMap<String, String>,
    /// 任務的鍵 → 所屬需求的鍵，給 [`Self::add_task`] 沿用返工來源的需求。
    task_requirement: HashMap<String, String>,
}

impl PlanGraph {
    /// 建圖：只算還沒移除的依賴。`unlink` 是要當成還沒接任務的步驟（檢查改接時用）。
    pub(super) fn build(
        tasks: &[TaskHead],
        steps: &[StepRow],
        batches: &[TeamBatch],
        deps: &[DependencyRow],
        unlink: Option<&str>,
    ) -> Self {
        let mut graph = Self {
            edges: HashMap::new(),
            linked: HashMap::new(),
            names: HashMap::new(),
            task_requirement: HashMap::new(),
        };
        let index = TaskIndex::new(tasks);
        let batch_requirement: HashMap<&str, &str> = batches
            .iter()
            .filter_map(|batch| Some((batch.id.as_str(), filled(&batch.requirement_id)?)))
            .collect();
        // 任務自己的需求；沒有時用它所在批次的需求。
        let direct = |task: &TaskHead| -> Option<String> {
            filled(&task.requirement_id)
                .or_else(|| {
                    filled(&task.batch_id).and_then(|bid| batch_requirement.get(bid).copied())
                })
                .map(str::to_string)
        };
        for (i, task) in tasks.iter().enumerate() {
            let key = task_key(&task.code);
            graph
                .names
                .insert(key.clone(), format!("task:{}", task.code));
            let parent = filled(&task.rework_of)
                .and_then(|hint| index.find(hint))
                .filter(|&p| p != i);
            if let Some(p) = parent {
                graph.edge(&key, &task_key(&tasks[p].code), Hop::Rework);
            }
            // 返工任務兩者都沒有時，用返工鏈最前面那個任務的。
            let requirement = direct(task).or_else(|| {
                let mut root = parent?;
                let mut seen = HashSet::from([i, root]);
                while let Some(up) = filled(&tasks[root].rework_of).and_then(|h| index.find(h)) {
                    if !seen.insert(up) {
                        break;
                    }
                    root = up;
                }
                direct(&tasks[root])
            });
            if let Some(rid) = requirement {
                let rkey = graph.requirement(&rid);
                graph.edge(&key, &rkey, Hop::Member);
                graph.task_requirement.insert(key, rkey);
            }
        }
        for step in steps {
            let key = step_key(&step.id);
            graph.names.insert(key.clone(), format!("step:{}", step.id));
            let skip = unlink.is_some_and(|id| id.eq_ignore_ascii_case(&step.id));
            if let Some(task) = filled(&step.task_code)
                .filter(|_| !skip)
                .and_then(|code| index.find(code))
            {
                graph
                    .linked
                    .insert(key.clone(), task_key(&index.tasks[task].code));
            }
            let rkey = graph.requirement(&step.requirement_id);
            let unit = graph.unit_of_key(&key);
            graph.edge(&unit, &rkey, Hop::Member);
        }
        for dep in deps.iter().filter(|dep| dep.removed_at.is_none()) {
            for stored in [&dep.before_ref, &dep.after_ref] {
                graph
                    .names
                    .entry(ref_key(stored))
                    .or_insert_with(|| stored.trim().to_string());
            }
            let before = graph.unit(&dep.before_ref);
            let after = graph.unit(&dep.after_ref);
            graph.edge(&before, &after, Hop::Dependency);
        }
        graph
    }

    fn requirement(&mut self, id: &str) -> String {
        let key = requirement_key(id);
        self.names
            .entry(key.clone())
            .or_insert_with(|| format!("requirement:{}", id.trim()));
        key
    }

    fn edge(&mut self, from: &str, to: &str, hop: Hop) {
        self.edges
            .entry(from.to_string())
            .or_default()
            .push((to.to_string(), hop));
    }

    /// 還沒寫進資料表的新任務（派工時接上步驟用）：`key` 是它的鍵，`rework_of` 是返工來源的編號，
    /// `requirement` 是它的需求（沒有時沿用返工來源的）。
    pub(super) fn add_task(
        &mut self,
        key: &str,
        name: &str,
        rework_of: Option<&str>,
        requirement: Option<&str>,
    ) {
        self.names.insert(key.to_string(), name.to_string());
        let parent = rework_of.map(task_key);
        if let Some(parent) = &parent {
            self.edge(key, parent, Hop::Rework);
        }
        let rkey = match requirement {
            Some(rid) => Some(self.requirement(rid)),
            None => parent.and_then(|p| self.task_requirement.get(&p).cloned()),
        };
        if let Some(rkey) = rkey {
            self.edge(key, &rkey, Hop::Member);
        }
    }

    fn unit_of_key(&self, key: &str) -> String {
        self.linked
            .get(key)
            .cloned()
            .unwrap_or_else(|| key.to_string())
    }

    /// 存下來的引用在圖上的節點：接到任務的步驟換成那個任務。
    pub(super) fn unit(&self, stored: &str) -> String {
        self.unit_of_key(&ref_key(stored))
    }

    /// 寫在命令訊息裡的名稱（引用的寫法，`task:T01`）。
    pub(super) fn name(&self, key: &str) -> String {
        self.names
            .get(key)
            .cloned()
            .unwrap_or_else(|| key.to_ascii_lowercase())
    }

    /// 寫在訊息裡的名稱：命令寫引用（`task:T01`）；頁面照介面文字寫「任务 T01」「步骤 S1」「需求 R1」。
    pub(super) fn label(&self, key: &str, caller: Caller) -> String {
        match caller {
            Caller::Command => self.name(key),
            Caller::Page => page_label(&self.name(key)),
        }
    }

    /// 存下來的引用寫在訊息裡的樣子：接到任務的步驟註明接到哪個任務。
    pub(super) fn display(&self, stored: &str) -> String {
        let key = ref_key(stored);
        match self.linked.get(&key) {
            Some(task) => format!("{}（接到 {}）", stored.trim(), self.name(task)),
            None => stored.trim().to_string(),
        }
    }

    /// 從 `from` 沿邊走到 `to` 的最短路徑；走不到時是 `None`。`from` 與 `to` 相同時要走至少一步才算。
    pub(super) fn path(&self, from: &str, to: &str) -> Option<Path> {
        self.path_to_any(from, &HashSet::from([to]))
    }

    /// 從 `from` 沿邊走到 `targets` 裡任一個的最短路徑（至少走一步）；一次走完整張圖，與邊數成正比。
    pub(super) fn path_to_any(&self, from: &str, targets: &HashSet<&str>) -> Option<Path> {
        let mut parent: HashMap<&str, (&str, Hop)> = HashMap::new();
        let mut queue = std::collections::VecDeque::from([from]);
        let mut seen: HashSet<&str> = HashSet::from([from]);
        while let Some(cur) = queue.pop_front() {
            for (next, hop) in self.edges.get(cur).into_iter().flatten() {
                let next = next.as_str();
                if targets.contains(next) {
                    let mut nodes = vec![next.to_string()];
                    let mut hops = vec![*hop];
                    let mut at = cur;
                    while at != from {
                        let (prev, hop) = parent[at];
                        nodes.push(at.to_string());
                        hops.push(hop);
                        at = prev;
                    }
                    nodes.push(from.to_string());
                    nodes.reverse();
                    hops.reverse();
                    return Some(Path { nodes, hops });
                }
                if seen.insert(next) {
                    parent.insert(next, (cur, *hop));
                    queue.push_back(next);
                }
            }
        }
        None
    }

    /// 路徑上隱含的那幾段的說明（命令：「task:T03 是 task:T01 的返工」「task:T02 属于 requirement:R1」；
    /// 頁面：「任务 T03 是任务 T01 的返工」「任务 T02 属于需求 R1」）。
    pub(super) fn notes(&self, path: &Path, caller: Caller) -> Vec<String> {
        path.hops
            .iter()
            .enumerate()
            .filter_map(|(i, hop)| {
                let from = self.label(&path.nodes[i], caller);
                let to = self.label(&path.nodes[i + 1], caller);
                match hop {
                    Hop::Dependency => None,
                    Hop::Rework => Some(spaced(&[&from, "是", &to, "的返工"])),
                    Hop::Member => Some(spaced(&[&from, "属于", &to])),
                }
            })
            .collect()
    }

    /// 圖上全部的邊（起點, 終點）。
    fn edge_pairs(&self) -> HashSet<(&str, &str)> {
        self.edges
            .iter()
            .flat_map(|(from, list)| list.iter().map(move |(to, _)| (from.as_str(), to.as_str())))
            .collect()
    }
}

/// 引用換成介面文字的寫法：`task:T01` → 「任务 T01」，`step:S1` → 「步骤 S1」，`requirement:R1` → 「需求 R1」；
/// 其餘（「新任务」）照舊。
fn page_label(name: &str) -> String {
    let word = |prefix: &str| -> Option<&str> {
        match prefix.to_ascii_lowercase().as_str() {
            "task" => Some("任务"),
            "step" => Some("步骤"),
            "requirement" => Some("需求"),
            _ => None,
        }
    };
    match name.split_once(':') {
        Some((prefix, id)) => match word(prefix) {
            Some(word) => format!("{word} {}", id.trim()),
            None => name.to_string(),
        },
        None => name.to_string(),
    }
}

/// 把幾段字接起來：英數字與中文相鄰時加一個空格，中文與中文、中文標點前後不加
/// （「任务 T03 是任务 T01 的返工」「新任务是 task:T01 的返工」）。
fn spaced(parts: &[&str]) -> String {
    let wide = |c: char| !c.is_ascii() && !"：；，。（）、「」".contains(c);
    let mut out = String::new();
    for part in parts
        .iter()
        .map(|part| part.trim())
        .filter(|part| !part.is_empty())
    {
        if let (Some(last), Some(first)) = (out.chars().last(), part.chars().next()) {
            if (last.is_ascii_alphanumeric() && wide(first))
                || (wide(last) && first.is_ascii_alphanumeric())
            {
                out.push(' ');
            }
        }
        out.push_str(part);
    }
    out
}

/// 把說明接在訊息後面：「（a；b）」，沒有時是空字串。
pub(super) fn notes_suffix(notes: &[String]) -> String {
    if notes.is_empty() {
        String::new()
    } else {
        format!("（{}）", notes.join("；"))
    }
}

/// 步驟接到任務前的檢查：接上後步驟與任務是同一件工作，兩者之間已有路徑（任一方向）就會成環或等自己。
/// `graph` 要把這個步驟當成還沒接任務（[`PlanGraph::build`] 的 `unlink`），並含有那個任務（新任務的名稱是「新任务」）。
pub(super) fn check_link(
    graph: &PlanGraph,
    step_id: &str,
    task_key: &str,
    caller: Caller,
) -> Result<()> {
    let step = step_key(step_id);
    for (from, to) in [(step.as_str(), task_key), (task_key, step.as_str())] {
        if let Some(path) = graph.path(from, to) {
            let cycle: Vec<String> = path
                .nodes
                .iter()
                .map(|key| graph.label(key, caller))
                .collect();
            let mut notes = graph.notes(&path, caller);
            let (s, t) = (graph.label(&step, caller), graph.label(task_key, caller));
            // 開頭寫「任务 T02」「新任务」，命令與頁面相同。
            let task = page_label(&graph.name(task_key));
            let head = match caller {
                Caller::Command => {
                    notes.push(spaced(&[&s, "与", &t, "会是同一件工作"]));
                    spaced(&["步骤", step_id, "接到", &task, "后会形成依赖环"])
                }
                Caller::Page => {
                    notes.push(spaced(&[&s, "与", &t, "将视为同一项工作"]));
                    spaced(&["步骤", step_id, "关联到", &task, "后将形成依赖环"])
                }
            };
            bail!("{head}：{}{}", cycle.join(" → "), notes_suffix(&notes));
        }
    }
    Ok(())
}

/// 改歸屬（任務的返工來源、需求、批次，批次的需求）前的檢查：`before` 是改之前的圖、`after` 是改了之後的。
/// 改了之後新多出來的邊（返工、所屬需求）只要與既有的路徑接成環就拒絕，列出環：新的邊 u → v，再從 v 走回 u。
/// 照終點分組，每個終點只走一次圖。`what` 寫在開頭（「改动任务 T06 的归属」）。
pub(super) fn check_reassign(
    before: &PlanGraph,
    after: &PlanGraph,
    what: &str,
    caller: Caller,
) -> Result<()> {
    let old = before.edge_pairs();
    let mut added: std::collections::BTreeMap<&str, Vec<(&str, Hop)>> = Default::default();
    for (from, list) in &after.edges {
        for (to, hop) in list {
            if !old.contains(&(from.as_str(), to.as_str())) {
                added
                    .entry(to.as_str())
                    .or_default()
                    .push((from.as_str(), *hop));
            }
        }
    }
    for (to, sources) in &added {
        let targets: HashSet<&str> = sources.iter().map(|(from, _)| *from).collect();
        let Some(back) = after.path_to_any(to, &targets) else {
            continue;
        };
        let from = back.nodes.last().cloned().unwrap_or_default();
        let hop = sources
            .iter()
            .find(|(source, _)| *source == from)
            .map_or(Hop::Dependency, |(_, hop)| *hop);
        let path = Path {
            nodes: std::iter::once(from).chain(back.nodes).collect(),
            hops: std::iter::once(hop).chain(back.hops).collect(),
        };
        let cycle: Vec<String> = path
            .nodes
            .iter()
            .map(|key| after.label(key, caller))
            .collect();
        let tail = match caller {
            Caller::Command => "后会形成依赖环",
            Caller::Page => "后将形成依赖环",
        };
        bail!(
            "{}：{}{}",
            spaced(&[what, tail]),
            cycle.join(" → "),
            notes_suffix(&after.notes(&path, caller))
        );
    }
    Ok(())
}
