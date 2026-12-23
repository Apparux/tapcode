//! Antigravity 的本機零聯網模型記憶表：從 `settings.json`、內建／公開 `model-manifest.json`、
//! 真實會話被動採集與使用者自訂模型收集完整標籤，供啟動與重連換強度（`labelled`）使用。
//! 不啟動無頭 `agy models` 子程序也不連接官方接口。

use crate::models::{Effort, Model};
use serde_json::Value;
use std::{
    path::Path,
    sync::{Mutex, OnceLock},
};

/// agy 模型標籤尾端可能攜帶的思考強度檔位（由低至高排列）。
pub(super) const LABEL_EFFORTS: [(&str, &str); 6] = [
    ("minimal", "Minimal"),
    ("low", "Low"),
    ("medium", "Medium"),
    ("high", "High"),
    ("xhigh", "XHigh"),
    ("max", "Max"),
];

pub(super) fn cased_effort(effort: &str) -> Option<&'static str> {
    LABEL_EFFORTS
        .iter()
        .find(|(id, _)| effort.eq_ignore_ascii_case(id))
        .map(|(_, cased)| *cased)
}

/// 拆解標籤結尾的強度：傳回模型家族名稱與小寫強度 ID；不帶強度後綴時傳回 `None`。
pub(super) fn label_effort(label: &str) -> Option<(&str, &'static str)> {
    let (family, effort) = label.trim().strip_suffix(')')?.rsplit_once(" (")?;
    let family = family.trim();
    if family.is_empty() {
        return None;
    }
    LABEL_EFFORTS
        .iter()
        .find(|(id, _)| effort.eq_ignore_ascii_case(id))
        .map(|(id, _)| (family, *id))
}

/// 判斷是否為人類可讀的顯示標籤（含空白或大寫字母），用以區分後端小寫連字號代號（slug）。
pub(super) fn is_display_label(label: &str) -> bool {
    let trimmed = label.trim();
    !trimmed.is_empty()
        && (trimmed.contains(' ') || trimmed.bytes().any(|b| b.is_ascii_uppercase()))
}

/// 正規化雲端與不同版本間的家族名稱差異（例如 `Gemini Carbon` ↔ `Gemini 4 Carbon`）。
fn canonical_family_key(family: &str) -> String {
    let normalized = family
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_ascii_lowercase();
    if let Some(rest) = normalized.strip_prefix("gemini 4 ") {
        format!("gemini {rest}")
    } else {
        normalized
    }
}

static KNOWN: OnceLock<Mutex<Vec<String>>> = OnceLock::new();

/// 依單一顯示標籤（如 `Gemini Carbon (Medium)` 或 `Claude Opus 5.5 (Medium)`）對照清單展開該家族全部支援的強度變體。
/// 第一筆固定為輸入的 `label` 本身（補齊家族 `efforts` 與對應 `resolved` slug），其餘為同家族的兄弟檔位標籤。
pub fn expand_family_variants(label: &str, resolved_hint: Option<&str>) -> Vec<Model> {
    let label = label.trim();
    if label.is_empty() {
        return Vec::new();
    }
    let resolved_hint = resolved_hint
        .map(str::trim)
        .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case(label));
    let manifest = crate::models::manifest_models("agy", None);

    let Some((observed_family, observed_effort)) = label_effort(label) else {
        let matched = manifest.iter().find(|m| m.id.eq_ignore_ascii_case(label));
        return vec![Model {
            context_window: matched.and_then(|m| m.context_window).or(Some(1_048_576)),
            id: label.to_string(),
            name: label.to_string(),
            description: None,
            efforts: matched.map(|m| m.efforts.clone()).unwrap_or_default(),
            default_effort: matched.and_then(|m| m.default_effort.clone()),
            speeds: Vec::new(),
            default_speed: None,
            resolved: resolved_hint
                .map(str::to_owned)
                .or_else(|| matched.and_then(|m| m.resolved.clone())),
            min_cli_version: None,
            observed_at: None,
        }];
    };

    let mut matched: Vec<&Model> = manifest
        .iter()
        .filter(|m| {
            label_effort(&m.id)
                .is_some_and(|(family, _)| family.eq_ignore_ascii_case(observed_family))
        })
        .collect();
    if matched.is_empty() {
        let wanted_key = canonical_family_key(observed_family);
        matched = manifest
            .iter()
            .filter(|m| {
                label_effort(&m.id)
                    .is_some_and(|(family, _)| canonical_family_key(family) == wanted_key)
            })
            .collect();
    }

    let tier_ids: Vec<&'static str> = if matched.is_empty() {
        LABEL_EFFORTS
            .iter()
            .map(|(id, _)| *id)
            .filter(|id| matches!(*id, "low" | "medium" | "high") || *id == observed_effort)
            .collect()
    } else {
        LABEL_EFFORTS
            .iter()
            .map(|(id, _)| *id)
            .filter(|id| {
                *id == observed_effort
                    || matched.iter().any(|m| {
                        label_effort(&m.id).is_some_and(|(_, e)| e == *id)
                            || m.efforts.iter().any(|e| e.id.eq_ignore_ascii_case(id))
                    })
            })
            .collect()
    };

    let efforts: Vec<Effort> = tier_ids
        .iter()
        .map(|id| Effort {
            id: (*id).to_string(),
            description: None,
        })
        .collect();
    let context_window = matched
        .iter()
        .find_map(|m| m.context_window)
        .or(Some(1_048_576));
    let hint_prefix = resolved_hint.and_then(|hint| {
        let suffix = format!("-{observed_effort}");
        (hint.len() > suffix.len()
            && hint[hint.len() - suffix.len()..].eq_ignore_ascii_case(&suffix))
        .then(|| &hint[..hint.len() - suffix.len()])
    });

    let build_variant = |effort_id: &'static str| -> Model {
        let cased = cased_effort(effort_id).unwrap_or(effort_id);
        let variant_id = if effort_id == observed_effort {
            label.to_string()
        } else {
            format!("{observed_family} ({cased})")
        };
        let resolved = if effort_id == observed_effort && resolved_hint.is_some() {
            resolved_hint.map(str::to_owned)
        } else if let Some(prefix) = hint_prefix {
            Some(format!("{prefix}-{effort_id}"))
        } else {
            matched
                .iter()
                .find(|m| label_effort(&m.id).is_some_and(|(_, e)| e == effort_id))
                .and_then(|m| m.resolved.clone())
        };
        Model {
            context_window,
            id: variant_id.clone(),
            name: variant_id,
            description: None,
            efforts: efforts.clone(),
            default_effort: None,
            speeds: Vec::new(),
            default_speed: None,
            resolved,
            min_cli_version: None,
            observed_at: None,
        }
    };

    let mut out = Vec::with_capacity(tier_ids.len());
    out.push(build_variant(observed_effort));
    for effort_id in tier_ids {
        if effort_id != observed_effort {
            out.push(build_variant(effort_id));
        }
    }
    out
}

/// 本機零聯網模型來源：從 `settings.json` 讀取使用者目前設定的模型標籤，補齊家族強度並記住全部兄弟檔位。
pub fn local_models(settings: &Path) -> Vec<Model> {
    let Some(label) = std::fs::read(settings.join("settings.json"))
        .ok()
        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
        .and_then(|value| value["model"].as_str().map(str::trim).map(str::to_owned))
        .filter(|label| !label.is_empty())
    else {
        return Vec::new();
    };
    let mut variants = expand_family_variants(&label, None);
    if variants.is_empty() {
        return Vec::new();
    }
    remember_known(&variants);
    let mut primary = variants.remove(0);
    primary.description = Some("来自 settings.json".into());
    vec![primary]
}

fn push_unique(store: &mut Vec<String>, label: &str) -> bool {
    let label = label.trim();
    if !label.is_empty() && !store.iter().any(|existing| existing == label) {
        store.push(label.to_string());
        true
    } else {
        false
    }
}

/// 記下已持久化、本機、公開清單或真實會話觀察到的完整模型標籤（含同家族所有支援強度的標籤），
/// 讓啟動重連換強度（`labelled`）在無聯網查詢時照常生效。
pub fn remember_known(models: &[Model]) {
    let mut to_expand = Vec::new();
    {
        let mut store = KNOWN.get_or_init(|| Mutex::new(Vec::new())).lock().unwrap();
        for model in models {
            if push_unique(&mut store, &model.id) && label_effort(&model.id).is_some() {
                to_expand.push((model.id.clone(), model.resolved.clone()));
            }
        }
    }
    if !to_expand.is_empty() {
        let siblings: Vec<Model> = to_expand
            .into_iter()
            .flat_map(|(id, resolved)| expand_family_variants(&id, resolved.as_deref()))
            .collect();
        let mut store = KNOWN.get_or_init(|| Mutex::new(Vec::new())).lock().unwrap();
        for sibling in &siblings {
            push_unique(&mut store, &sibling.id);
        }
    }
}

/// 已知的完整模型標籤（不問 CLI）：總是合併記憶表與內建／公開清單，避免單筆 `settings.json` 覆蓋掉其餘家族。
pub fn known() -> Vec<String> {
    let mut out = KNOWN
        .get()
        .map(|store| store.lock().unwrap().clone())
        .unwrap_or_default();
    for model in crate::models::manifest_models("agy", None) {
        if !out.iter().any(|existing| existing == &model.id) {
            out.push(model.id);
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn local_models_reads_settings_and_populates_known_without_spawning_cli() {
        let dir = tempfile::tempdir().unwrap();
        assert!(local_models(dir.path()).is_empty());
        std::fs::write(
            dir.path().join("settings.json"),
            r#"{"model":"Gemini 4 Neon (High)"}"#,
        )
        .unwrap();
        let list = local_models(dir.path());
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].id, "Gemini 4 Neon (High)");
        assert_eq!(list[0].resolved.as_deref(), Some("gemini-4-neon-high"));
        assert!(list[0]
            .efforts
            .iter()
            .map(|e| e.id.as_str())
            .eq(["low", "medium", "high", "xhigh"]));

        // 即使 KNOWN 已有單一 settings.json 模型，known() 仍包含整個內建清單的所有模型與同家族檔位。
        let all_known = known();
        assert!(all_known.iter().any(|item| item == "Gemini 4 Neon (High)"));
        assert!(all_known.iter().any(|item| item == "Gemini 4 Neon (Low)"));
        assert!(all_known
            .iter()
            .any(|item| item == "Claude Opus 5.5 (High)"));
        assert!(all_known.iter().any(|item| item == "Gemini Helium (High)"));
    }

    #[test]
    fn expand_family_variants_normalizes_cloud_families_and_defaults_unlisted_models() {
        // 雲端顯示名稱省略「4」（如 Gemini Carbon (Medium)）時，能對照 Gemini 4 Carbon 補齊三檔強度與 slug。
        let carbon = expand_family_variants("Gemini Carbon (Medium)", None);
        assert_eq!(carbon.len(), 3);
        assert_eq!(carbon[0].id, "Gemini Carbon (Medium)");
        assert_eq!(
            carbon[0].resolved.as_deref(),
            Some("gemini-4-carbon-medium")
        );
        assert!(carbon[0]
            .efforts
            .iter()
            .map(|e| e.id.as_str())
            .eq(["low", "medium", "high"]));
        assert!(carbon.iter().any(|m| m.id == "Gemini Carbon (High)"
            && m.resolved.as_deref() == Some("gemini-4-carbon-high")));
        assert!(carbon.iter().any(|m| m.id == "Gemini Carbon (Low)"
            && m.resolved.as_deref() == Some("gemini-4-carbon-low")));

        // 雲端 settings.json 讀取後，KNOWN 立即記住該雲端家族所有兄弟標籤。
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(
            dir.path().join("settings.json"),
            r#"{"model":"Gemini Carbon (Medium)"}"#,
        )
        .unwrap();
        let local = local_models(dir.path());
        assert_eq!(local.len(), 1);
        assert_eq!(local[0].id, "Gemini Carbon (Medium)");
        assert_eq!(local[0].efforts.len(), 3);
        for sibling in [
            "Gemini Carbon (Low)",
            "Gemini Carbon (Medium)",
            "Gemini Carbon (High)",
        ] {
            assert!(known().iter().any(|item| item == sibling), "{sibling}");
        }

        // 未收錄的全新雲端家族預設提供 low/medium/high 並保留觀察到的額外檔位，同時依 resolved_hint 推導兄弟 slug。
        let unlisted =
            expand_family_variants("Gemini 5 Xenon (XHigh)", Some("gemini-5-xenon-xhigh"));
        assert_eq!(unlisted.len(), 4);
        assert_eq!(unlisted[0].id, "Gemini 5 Xenon (XHigh)");
        assert!(unlisted[0]
            .efforts
            .iter()
            .map(|e| e.id.as_str())
            .eq(["low", "medium", "high", "xhigh"]));
        assert!(unlisted.iter().any(|m| m.id == "Gemini 5 Xenon (Medium)"
            && m.resolved.as_deref() == Some("gemini-5-xenon-medium")));
    }
}
