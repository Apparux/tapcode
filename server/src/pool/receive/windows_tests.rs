use super::*;
use std::io::Write;

const WORKER: &str = "TAP_TEST_RECEIVE_WORKER";

#[test]
fn windows_pool_accepts_the_object_directory_git_passes_to_the_hook() {
    let objects = Path::new(r"\\?\C:\Data\pool\shadow.git\objects");
    for passed in [
        "C:/Data/pool/shadow.git/./objects",
        r"c:\data\pool\shadow.git\objects",
    ] {
        assert!(same_dir(Path::new(passed), objects), "{passed}");
    }
    for other in [
        "C:/Data/pool/other.git/./objects",
        "C:/Data/pool/shadow.git/../objects",
    ] {
        assert!(!same_dir(Path::new(other), objects), "{other}");
    }
}

/// 接收監督程序啟動的 Git 要接上監督程序自己的標準輸入輸出；拿到別的主控台時會一直等不到推送的內容。
#[test]
fn windows_pool_receive_passes_its_streams_to_git() {
    let mut worker = Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "pool::receive::windows_tests::worker"])
        .env(WORKER, "1")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    worker.stdin.take().unwrap().write_all(b"hello\n").unwrap();
    let until = Instant::now() + Duration::from_secs(20);
    while worker.try_wait().unwrap().is_none() {
        if Instant::now() > until {
            worker.kill().unwrap();
            panic!("Git 沒有讀到標準輸入");
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let out = worker.wait_with_output().unwrap();
    let text = String::from_utf8_lossy(&out.stdout);
    assert!(
        text.contains("ce013625030ba8dba906f756967f9e9ca394464a"),
        "{text}"
    );
}

#[test]
fn worker() {
    if std::env::var_os(WORKER).is_none() {
        return;
    }
    let home = tempfile::tempdir().unwrap();
    let job = crate::system::job::Job::anonymous().unwrap();
    job.set_limits(true).unwrap();
    let mut git = shadow::isolated_git_cmd(None, home.path());
    git.args(["hash-object", "--stdin"]);
    assert_eq!(spawn_and_wait_in_job(&git, &job).unwrap(), 0);
}
