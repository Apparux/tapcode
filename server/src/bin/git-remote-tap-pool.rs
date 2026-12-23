//! Windows 的 git remote helper `git-remote-tap-pool.exe`：Git for Windows 照
//! `tap-pool://` 網址在 PATH 上找它，參數是遠端名稱與網址，退出碼與框架跟 Unix 的 `tap-code-server pool-helper`
//! 相同。資料目錄由自己的絕對執行檔路徑算（`<資料目錄>\bin\git-remote-tap-pool.exe`），不從網址、環境或命令列取；
//! 本機端點照資料目錄的 `pool.sock` 標記檔找，網址裡沒有管道名稱與憑據。不經 `cmd.exe`、`.cmd` 或 `.bat`。
//!
//! 其他平台不用這個執行檔（Unix 是資料目錄裡呼叫 `tap-code-server pool-helper` 的包裝腳本），在那裡執行時只印
//! 原因並以 128 退出。

fn main() {
    let mut args = std::env::args_os().skip(1);
    let (Some(remote), Some(url), None) = (args.next(), args.next(), args.next()) else {
        eprintln!("tap-pool: 用法：git-remote-tap-pool <远端名称> <网址>");
        std::process::exit(128);
    };
    let (Some(remote), Some(url)) = (remote.to_str(), url.to_str()) else {
        eprintln!("tap-pool: 网址格式有误");
        std::process::exit(128);
    };
    std::process::exit(run(remote, url));
}

#[cfg(windows)]
fn run(remote: &str, url: &str) -> i32 {
    let exe = match std::env::current_exe() {
        Ok(exe) => exe,
        Err(error) => {
            eprintln!("tap-pool: 无法确定 helper 的位置：{error}");
            return 128;
        }
    };
    tap_code_server::pool::helper::run_native(&exe, remote, url)
}

#[cfg(not(windows))]
fn run(_remote: &str, _url: &str) -> i32 {
    eprintln!("tap-pool: 此平台请使用执行内核生成的 git-remote-tap-pool");
    128
}
