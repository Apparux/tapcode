//! 發給 CLI 的自動發送內容標頭常數（集中管理，不帶產品名或團隊名），以及供舊紀錄回退與繁簡轉換保護用的新舊標頭清單。
//! 標頭只面向 AI，前端新消息改由 `message_origin` 的 `origin` 與 `sections` 拆段。
//! 推播頻道（`channels.rs`）與設定頁說明不屬於發給 CLI 的內容，不在本模組範圍內。

pub(crate) const NOTICE: &str = "【团队通知】";
pub(crate) const BRIEFING: &str = "【团队说明】";
pub(crate) const RULES: &str = "【团队规则】";
pub(crate) const RULES_UPDATED: &str = "【团队规则已更新】";
pub(crate) const ROLE: &str = "【角色说明】";
pub(crate) const ROLE_UPDATED: &str = "【角色说明已更新】";
pub(crate) const VERIFY: &str = "【验证结果】";
pub(crate) const WATCHDOG: &str = "【团队看守】";
pub(crate) const RESOURCE: &str = "【资源提醒】";
pub(crate) const CONTINUED: &str = "【附加内容（续）】";
pub(crate) const PRIVATE_REVIEW: &str = "【私人工作评价】";
pub(crate) const HANDOFF_PREFIX: &str = "[团队交接包 | ";
pub(crate) const AUTO_SENT_NOTE: &str = "（自动发送，不是用户的消息）";

/// 舊版帶產品名的標頭前綴（供繁簡保護、歷史對話解析與來源回填相容）。
pub(crate) const LEGACY_TAP_PREFIX: &str = "【Tap-Code ";
pub(crate) const LEGACY_VERIFY: &str = "【Tap-Code 验证结果】";

/// 全部新版無產品名標頭（較長前綴在前，便於前綴比對與繁簡保護遮罩）。
pub(crate) const ALL_PLAIN: &[&str] = &[
    RULES_UPDATED,
    ROLE_UPDATED,
    PRIVATE_REVIEW,
    CONTINUED,
    NOTICE,
    BRIEFING,
    RULES,
    ROLE,
    VERIFY,
    WATCHDOG,
    RESOURCE,
];

/// 全部新版無產品名標頭的繁體字形，供無 `origin` 的歷史紀錄回退辨識。
pub(crate) const ALL_PLAIN_TC: &[&str] = &[
    "【團隊規則已更新】",
    "【角色說明已更新】",
    "【私人工作評價】",
    "【附加內容（續）】",
    "【團隊通知】",
    "【團隊說明】",
    "【團隊規則】",
    "【角色說明】",
    "【驗證結果】",
    "【團隊看守】",
    "【資源提醒】",
];

/// 判斷文字是否以任一新版自動標頭（簡體或繁體）或舊版 `【Tap-Code ` 標頭開頭。
pub(crate) fn starts_with_auto_head(text: &str) -> bool {
    text.starts_with(LEGACY_TAP_PREFIX)
        || ALL_PLAIN.iter().any(|h| text.starts_with(h))
        || ALL_PLAIN_TC.iter().any(|h| text.starts_with(h))
}

/// 判斷文字是否以新版或舊版直接驗證結果標頭開頭（簡體或繁體）。
pub(crate) fn starts_with_verify_head(text: &str) -> bool {
    text.starts_with(VERIFY)
        || text.starts_with("【驗證結果】")
        || text.starts_with(LEGACY_VERIFY)
        || text.starts_with("【Tap-Code 驗證結果】")
}
