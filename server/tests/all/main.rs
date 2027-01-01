//! 在同一個測試執行檔排程各模組，讓不同模組的測試能共用執行緒。
#[path = "../common/mod.rs"]
mod common;

mod accounts;
mod app_site;
mod auto_mode;
mod browse_mkdir;
mod channels;
mod codex_history;
mod events_push;
mod history;
mod holder;
// 桌面網頁端租約只限本機（代理、轉發的遠端掛不上）。
mod hosted_lease;
mod memory_guard;
mod memory_guard_targets;
mod nearby_routes;
#[cfg(unix)]
mod pool;
// 遠端副本按來源分支取得、更新、切換、推送預檢與開新會話預同步。
#[cfg(unix)]
mod pool_branches;
// 分支同步的新舊版本能力判斷（直連與反向通道）。
#[cfg(unix)]
mod pool_caps;
// 核心池的 helper 與通道（Unix 才有本機端點與訊號）。
#[cfg(unix)]
mod pool_channel;
// 用訪問凭据添加的伺服器換成獨立裝置。
#[cfg(unix)]
mod pool_device;
#[cfg(unix)]
mod pool_outbound;
#[cfg(unix)]
mod pool_read;
#[cfg(unix)]
mod pool_receive;
#[cfg(unix)]
mod pool_replicas;
#[cfg(unix)]
mod pool_resolve;
// 在 A 的頁面查看、切換來源資料夾的分支。
#[cfg(unix)]
mod pool_source_git;
// 副本的一鍵更新、推送與背景檢查。
#[cfg(unix)]
mod pool_sync;
// 等待切換與放棄寫回：Windows 上由 pool_windows 執行同一份。
#[path = "../portable/pool_waiting.rs"]
mod pool_waiting;
mod preview;
mod prices;
mod remove_project;
mod replay;
mod screen_input;
mod secret_env;
mod servers;
mod service_restart;
mod shell_history;
// 送 SIGTERM 給後端（Windows 沒有訊號）。
#[cfg(unix)]
mod shutdown;
mod storage;
mod stream_control;
mod stream_sizes;
mod team_dashboard;
mod team_flow;
mod team_timeline;
mod teams;
mod transcript_rounds;
mod ui_cards;
// 「全部更新」：假的部署腳本用 flock，只在 Linux 測。
#[cfg(target_os = "linux")]
mod update_all;
mod update_releases;
mod update_status;
mod usage;
mod web_decouple;
#[cfg(unix)]
mod worktree_pr_loop;
