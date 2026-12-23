//! 內建記憶體保護模組。
//!
//! - [`policy`]：純單調時鐘（Linux `CLOCK_BOOTTIME`）觸發狀態機、水位與壓力判斷、限速與跨重啟狀態匯出／還原。
//! - [`protocol`]：後端與 `tap-code-server guard` 之間的有界版本化 Unix socketpair 控制通道協定（含分段全量同步與半框容忍）。
//! - [`store`]：私有資料目錄（`0700`）、單例排他鎖（`guard.lock`）、64 槽定長未確認事件檔（`events.dat`）與狀態檔。
//! - [`daemon`]：`tap-code-server guard` 守護程序監測迴圈與步驟②（`targets.rs`）解耦的 `TargetBackend` 介面。
//! - [`supervisor`]：後端側守護程序監督器（啟動、分段同步、事件 ACK、指數退避重啟、優雅關閉不碰 holder）。
//! - [`sync`]：會話根清單與監督器的生命週期同步（啟動全量同步、增刪替換差量同步、guard 重啟重同步，經 `spawn_blocking` 執行不持 Store 鎖）。
//! - [`targets`]：步驟②歸屬驗證、排除保護、RSS 排序與 pidfd 分階段結束實作。
//!
//! ## 控制通道與後端回應緩慢原則
//!
//! 同步完成且控制通道仍處於連線狀態時，若後端僅回應緩慢（例如主機高壓抖動時後端卡在資料庫、鎖或配置器），
//! `guard` 不要求後端續約，仍依最後一次同步的配置與已核驗根清單繼續動作，並於送出每次訊號前重新核對目標身分與最新水位；
//! 只有在同步未完成、控制通道中斷（EOF／錯誤）、版本漏序、設定關閉、收到 `Shutdown` 或父程序退出時，`guard` 才立即停止發送訊號。

pub mod api;
pub mod daemon;
pub mod incidents;
pub mod policy;
pub mod protocol;
pub mod store;
pub mod supervisor;
pub mod sync;
pub mod targets;

use crate::system::{self, MemoryGuardRead, MemoryPressure, UnavailableReason};
use std::time::Duration;

/// 向系統層取得一次帶指定時間戳的唯讀樣本；macOS 與其他平台回傳 `MemoryGuardRead::Unsupported`。
pub fn read_system_sample(at: Duration) -> MemoryGuardRead<policy::Sample> {
    if !system::memory_guard_supported() {
        return MemoryGuardRead::Unsupported;
    }
    let memory = system::memory_watermark().ok();
    let pressure: Option<MemoryPressure> = system::memory_pressure().ok();
    MemoryGuardRead::Ok(policy::Sample {
        at,
        memory,
        pressure,
    })
}

/// 以 Linux `CLOCK_BOOTTIME` 作為時間基準取得一次唯讀樣本；非 Linux 回傳 `Unsupported`。
pub fn read_system_sample_now() -> MemoryGuardRead<policy::Sample> {
    if !system::memory_guard_supported() {
        return MemoryGuardRead::Unsupported;
    }
    let Some(at) = system::boottime() else {
        return MemoryGuardRead::Unavailable(UnavailableReason::Invalid);
    };
    read_system_sample(at)
}

/// 取得本次開機識別碼（Linux `/proc/sys/kernel/random/boot_id`），供跨重啟還原狀態時比對。
pub fn current_boot_id() -> Option<String> {
    system::boot_id()
}
