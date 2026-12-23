//! Axum 不提供執行時路由清冊。以 `tests/data/nearby-routes.md` 的 method/path 作獨立測試資料，掃描註冊式與合併點。
use std::collections::BTreeSet;
type Routes = BTreeSet<(String, String)>;
fn routes(code: &str) -> Routes {
    let mut all = Routes::new();
    for tail in code.split(".route(").skip(1) {
        let tail = tail.trim_start();
        assert!(tail.starts_with('"'), "動態註冊需人工分類");
        let (path, expr) = tail[1..].split_once('"').unwrap();
        let mut depth = 1;
        let end = expr
            .char_indices()
            .find_map(|(i, c)| {
                match c {
                    '(' => depth += 1,
                    ')' => depth -= 1,
                    _ => {}
                }
                (depth == 0).then_some(i)
            })
            .unwrap();
        let calls = expr[..end].split(|c: char| !c.is_ascii_alphabetic() && c != '(');
        let mut count = 0;
        for call in calls {
            let op = call.split('(').next().unwrap_or("");
            if ["get", "post", "put", "delete", "patch", "any"].contains(&op)
                && call.starts_with(&format!("{op}("))
            {
                assert!(all.insert((path.into(), op.to_ascii_uppercase())));
                count += 1;
            }
        }
        assert!(count > 0, "{path} 的方法未分類");
    }
    all
}
fn fixture(allow_only: bool) -> Routes {
    let mut out = Routes::new();
    for l in include_str!("../data/nearby-routes.md")
        .lines()
        .filter(|l| l.starts_with("| 允許 |") || (!allow_only && l.starts_with("| 拒絕 |")))
    {
        for item in l.split('|').nth(3).unwrap().split('；') {
            let (path, methods) = item
                .trim()
                .trim_start_matches('`')
                .split_once("` [")
                .unwrap();
            for op in methods.trim_end_matches(']').split('/') {
                out.insert((path.into(), op.into()));
            }
        }
    }
    out
}
#[test]
fn nearby_source_and_allowed_methods_match_reviewed_inventory() {
    let http = include_str!("../../src/http.rs")
        .split("fn build(")
        .nth(1)
        .unwrap()
        .split("let origin_state")
        .next()
        .unwrap();
    let mut all = routes(http);
    let mut merges = http.matches(".merge(").count();
    for s in [
        include_str!("../../src/discovery/admin.rs"),
        include_str!("../../src/teams.rs"),
        include_str!("../../src/teams/leader_leave.rs"),
        include_str!("../../src/sessions/directory.rs"),
        include_str!("../../src/agents/file_edit.rs"),
        include_str!("../../src/accounts/http.rs"),
        include_str!("../../src/git/routes.rs"),
        include_str!("../../src/worktree_api.rs"),
        include_str!("../../src/preview.rs"),
        include_str!("../../src/pool/http.rs"),
    ] {
        let function = s
            .split_once("fn router")
            .or_else(|| s.split_once("fn routes"))
            .unwrap()
            .1
            .split("\n}")
            .next()
            .unwrap();
        let body = if function.contains(".route(SETTINGS,") {
            let path = s
                .split_once("const SETTINGS: &str = ")
                .unwrap()
                .1
                .split_once(';')
                .unwrap()
                .0;
            function.replace(".route(SETTINGS,", &format!(".route({path},"))
        } else {
            function.to_owned()
        };
        all.extend(routes(&body));
        merges += function.matches(".merge(").count();
    }
    assert_eq!(merges, 10, "新增合併路由須納入清冊");
    for (op, path) in [("GET", "impact"), ("POST", "stop"), ("POST", "uninstall")] {
        let route = (format!("/system/service/{path}"), op.to_string());
        assert!(all.contains(&route));
        assert!(!fixture(true).contains(&route));
    }
    assert!(!fixture(true).contains(&("/sessions/{id}/context-window".into(), "PUT".into())));
    let switch_route = ("/pool/replicas/{id}/switch".into(), "POST".into());
    assert!(all.contains(&switch_route));
    assert!(!fixture(true).contains(&switch_route));
    let remote_switch_route = (
        "/pool/remote/{server_id}/replicas/{replica_id}/switch".into(),
        "POST".into(),
    );
    assert!(all.contains(&remote_switch_route));
    assert!(!fixture(true).contains(&remote_switch_route));
    assert_eq!(all, fixture(false));
    assert_eq!(
        routes(include_str!("../../src/http/nearby.rs")),
        fixture(true)
    );
}
