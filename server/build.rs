use flate2::{write::GzEncoder, Compression};
use std::{
    env,
    fs::{self, File},
    io::Write,
    path::PathBuf,
};

fn main() {
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR"));
    let src = manifest_dir.join("../app/assets/zhtw/zhtw.json");
    println!("cargo:rerun-if-changed={}", src.display());
    println!("cargo:rerun-if-changed=build.rs");
    windows_main_stack();

    let raw = fs::read(&src).unwrap_or_else(|err| {
        panic!(
            "读取语言转换字典失败（{}）：{err}；请确认仓库中的 app/assets/zhtw/zhtw.json 存在",
            src.display()
        )
    });
    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR"));
    let out_path = out_dir.join("zhtw.json.gz");
    let file = File::create(&out_path).expect("创建压缩字典输出文件失败");
    let mut encoder = GzEncoder::new(file, Compression::default());
    encoder.write_all(&raw).expect("写入压缩字典失败");
    encoder.finish().expect("完成压缩字典失败");
}

/// Windows 主執行緒的堆疊大小寫在執行檔的 PE 標頭裡，MSVC 連結器預設只有 1 MB；debug 版 main 的堆疊框
/// 連同它等著的大型 future 一進 main 就超過，連 `--version` 都溢位（Linux、macOS 的主執行緒預設 8 MB）。
/// 這裡照 Linux、macOS 給 8 MB（debug 版實測 2 MB 已夠，其餘留給之後變大的程式）：只是保留位址空間，
/// 用到才配置。
/// `-bins` 讓這個套件的每個執行檔（含之後在 src/bin/ 新增的）都套用；build.rs 在建置機上執行，要照
/// CARGO_CFG_* 判斷目標平台。只對 MSVC 連結器生效，Linux、macOS 的連結參數與執行檔不變。
fn windows_main_stack() {
    const STACK_BYTES: u64 = 8 * 1024 * 1024;
    let target_os = env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    let target_env = env::var("CARGO_CFG_TARGET_ENV").unwrap_or_default();
    if target_os == "windows" && target_env == "msvc" {
        println!("cargo:rustc-link-arg-bins=/STACK:{STACK_BYTES}");
    }
}
