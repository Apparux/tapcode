//! 本機的名稱與圖示（設定的「服务器」最上面「本机」那一頁）：頁面的會話欄底部寫它；其他伺服器連過來時拿它當
//! 預設的名稱與圖示（見 servers.rs 的 finish、refresh_info）。存在設定表的 `identity`，`/info` 一起回。

use crate::{http::ApiError, AppState};
use axum::{extract::State, Json};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::sync::Arc;

/// 可以選的圖示（頁面照名稱畫，見 web/src/serverIcons.ts）。
pub const ICONS: [&str; 8] = [
    "server",
    "laptop",
    "monitor",
    "cloud",
    "hard-drive",
    "cpu",
    "box",
    "house",
];

/// 名稱最多幾個字（跟連上的伺服器的名稱一樣）。
const NAME_LIMIT: usize = 40;

const KEY: &str = "identity";

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Identity {
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub icon: Option<String>,
}

/// 名稱去掉頭尾空白、不能有換行，空的是不設；圖示只能是 ICONS 裡的。
pub fn clean_name(name: &str) -> Result<Option<String>, &'static str> {
    let name: String = name.trim().chars().take(NAME_LIMIT).collect();
    if name.chars().any(char::is_control) {
        return Err("名称不能包含换行");
    }
    Ok((!name.is_empty()).then_some(name))
}

pub fn clean_icon(icon: &str) -> Result<String, &'static str> {
    if ICONS.contains(&icon) {
        Ok(icon.to_string())
    } else {
        Err("图示无效")
    }
}

pub fn load(state: &AppState) -> Identity {
    state
        .store
        .setting(KEY)
        .ok()
        .flatten()
        .and_then(|text| serde_json::from_str(&text).ok())
        .unwrap_or_default()
}

/// 這台是什麼系統、什麼架構（`/info` 的 system；連上的伺服器的一頁寫「系统」）。
pub fn system() -> Value {
    json!({"os": std::env::consts::OS, "arch": std::env::consts::ARCH})
}

/// `PUT /system/identity`：`{"name": "…" | null, "icon": "…" | null}`，沒給的不動，null 是改回預設。
pub async fn update(
    State(state): State<Arc<AppState>>,
    Json(body): Json<Value>,
) -> Result<Json<Identity>, ApiError> {
    let mut identity = load(&state);
    let mut touched = false;
    if let Some(name) = body.get("name") {
        identity.name = match name.as_str() {
            Some(name) => clean_name(name).map_err(ApiError::bad)?,
            None if name.is_null() => None,
            None => return Err(ApiError::bad("名称格式有误")),
        };
        touched = true;
    }
    if let Some(icon) = body.get("icon") {
        identity.icon = match icon.as_str() {
            Some(icon) => Some(clean_icon(icon).map_err(ApiError::bad)?),
            None if icon.is_null() => None,
            None => return Err(ApiError::bad("图示无效")),
        };
        touched = true;
    }
    if !touched {
        return Err(ApiError::bad("请输入名称或选择图示"));
    }
    let text = serde_json::to_string(&identity).map_err(ApiError::bad)?;
    let value = (identity != Identity::default()).then_some(text);
    state
        .store
        .set_setting(KEY, value.as_deref())
        .map_err(ApiError::bad)?;
    Ok(Json(identity))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_name_is_trimmed_and_may_be_cleared() {
        assert_eq!(clean_name("  Mac  ").unwrap(), Some("Mac".to_string()));
        assert_eq!(clean_name("   ").unwrap(), None);
        assert_eq!(clean_name("a\nb"), Err("名称不能包含换行"));
        assert_eq!(
            clean_name(&"长".repeat(60))
                .unwrap()
                .unwrap()
                .chars()
                .count(),
            40
        );
    }

    #[test]
    fn only_the_known_icons() {
        assert_eq!(clean_icon("laptop").unwrap(), "laptop");
        assert!(clean_icon("rocket").is_err());
    }
}
