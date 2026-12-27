//! 執行內核與用戶端的雙向版本相容宣告。
//!
//! 判定一律以單調遞增的整數兼容等級為準，避免跨私有倉／公開倉比較各自獨立的 `pre-aa.bb.cc` 序號；
//! 只有真實發生破壞性接口變更或新增強制依賴時才手動遞增，一般修復與次要能力改以 `capabilities` 協商。

use serde_json::{json, Value};

/// 本執行內核目前提供的接口兼容等級。
/// - 2：能提供只有 `.br` 的網頁版（見 [`PACKED_WEB_LEVEL`]）。
pub const CORE_API_LEVEL: u32 = 2;

/// 大檔只存 `.br` 的網頁版包需要的等級：更早的執行內核在瀏覽器不接受 br 時（以 http 開啟區域網路位址）找不到原檔。
/// 只寫在網頁版包上，與原生用戶端的下限（`app/lib/logic/compat.dart` 的 `ownMinCoreLevel`）無關；打包
/// （`scripts/web-bundle.mjs`）與發佈資訊（`scripts/release-number.sh`）都讀這一行。
pub const PACKED_WEB_LEVEL: u32 = 2;

/// 本執行內核要求的最低用戶端接口兼容等級；低於此值的用戶端無法正常操作業務會話（仍保留更新逃生通道）。
pub const MIN_CLIENT_LEVEL: u32 = 1;

/// 對應 [`MIN_CLIENT_LEVEL`] 的人類可讀最低用戶端版本提示（供介面文案顯示，不參與大小比較）。
pub const MIN_CLIENT_VERSION: &str = "0.1";

/// 供 `GET /api/v1/info` 與 `/system/update/summary` 返回的相容資訊。
pub fn info_json(channel: Option<&str>) -> Value {
    let mut map = serde_json::Map::new();
    map.insert("coreApiLevel".into(), json!(CORE_API_LEVEL));
    map.insert("minClientLevel".into(), json!(MIN_CLIENT_LEVEL));
    map.insert("minClientVersion".into(), json!(MIN_CLIENT_VERSION));
    if let Some(channel) = channel.map(str::trim).filter(|value| !value.is_empty()) {
        map.insert("channel".into(), json!(channel));
    }
    Value::Object(map)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn info_json_includes_levels_version_and_optional_channel() {
        let with_channel = info_json(Some("dev"));
        assert_eq!(with_channel["coreApiLevel"], CORE_API_LEVEL);
        assert_eq!(with_channel["minClientLevel"], MIN_CLIENT_LEVEL);
        assert_eq!(with_channel["minClientVersion"], MIN_CLIENT_VERSION);
        assert_eq!(with_channel["channel"], "dev");

        let without_channel = info_json(None);
        assert!(without_channel.get("channel").is_none());
    }
}
