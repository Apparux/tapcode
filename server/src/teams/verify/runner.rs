use super::*;
use std::{
    collections::VecDeque,
    fs::File,
    io::{Read, Seek, SeekFrom, Write},
    process::{Child, Stdio},
    sync::mpsc,
    thread,
};

const LOG_LIMIT: usize = 20 * 1024 * 1024;
const OMIT: &[u8] = b"\n[... output omitted ...]\n";

struct Log {
    file: File,
    head: usize,
    tail: VecDeque<u8>,
    total: usize,
    limit: usize,
    compact: bool,
}
impl Log {
    fn new(path: &FsPath, limit: usize) -> Result<Self> {
        Ok(Self {
            file: File::create(path)?,
            head: limit / 2,
            tail: VecDeque::new(),
            total: 0,
            limit,
            compact: false,
        })
    }
    fn append(&mut self, bytes: &[u8]) -> Result<()> {
        let tail_size = self.limit - self.head - OMIT.len();
        let keep = bytes.len().min(tail_size);
        let drop = (self.tail.len() + keep).saturating_sub(tail_size);
        self.tail.drain(..drop);
        self.tail.extend(&bytes[bytes.len() - keep..]);
        if !self.compact {
            let room = self.limit - self.total;
            self.file.write_all(&bytes[..bytes.len().min(room)])?;
            if bytes.len() > room {
                self.compact = true;
                self.flush()?;
            }
        }
        self.total = self.total.saturating_add(bytes.len());
        Ok(())
    }
    fn flush(&mut self) -> Result<()> {
        if self.compact {
            self.file.seek(SeekFrom::Start(self.head as u64))?;
            self.file.write_all(OMIT)?;
            let (a, b) = self.tail.as_slices();
            self.file.write_all(a)?;
            self.file.write_all(b)?;
        }
        self.file.flush()?;
        Ok(())
    }
}

pub(super) fn read_log(path: &FsPath, tail: Option<usize>) -> Result<String> {
    let mut file = File::open(path)?;
    let mut bytes = Vec::new();
    let Some(lines) = tail else {
        file.take(LOG_LIMIT as u64).read_to_end(&mut bytes)?;
        return Ok(String::from_utf8_lossy(&bytes).into_owned());
    };
    if lines == 0 {
        return Ok(String::new());
    }
    let lines = lines.min(10000);
    let mut pos = file.metadata()?.len().min(LOG_LIMIT as u64);
    let mut chunks = Vec::new();
    let mut found = 0;
    while pos > 0 && found <= lines {
        let n = pos.min(16384);
        pos -= n;
        file.seek(SeekFrom::Start(pos))?;
        let mut chunk = vec![0; n as usize];
        file.read_exact(&mut chunk)?;
        found += chunk.iter().filter(|&&b| b == b'\n').count();
        chunks.push(chunk);
    }
    for chunk in chunks.into_iter().rev() {
        bytes.extend(chunk);
    }
    let text = String::from_utf8_lossy(&bytes);
    let mut selected = text.lines().rev().take(lines).collect::<Vec<_>>();
    selected.reverse();
    Ok(selected.join("\n"))
}

/// 驗證命令自己一整組（`detach_group` 開的；Unix 是程序群組，Windows 是一開好就放進去的 Job，見
/// `system::process::Group`）：結束時連它開的子程序一起結束。
struct Group(Child, crate::system::process::Group);
impl Group {
    fn new(child: Child) -> Self {
        let group = crate::system::process::Group::of(&child);
        Self(child, group)
    }
    fn kill(&self) {
        self.1.kill();
    }
}
impl Drop for Group {
    fn drop(&mut self) {
        self.kill();
        let _ = self.0.wait();
    }
}

fn execute(
    snapshot: &FsPath,
    path: &FsPath,
    seconds: u64,
    command: &str,
    header: &str,
    parent_gone: &mpsc::Receiver<()>,
) -> Result<i32> {
    let mut log = Log::new(path, LOG_LIMIT)?;
    log.append(header.as_bytes())?;
    let mut proc = Command::new("sh");
    proc.args(["-c", command])
        .current_dir(snapshot)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    crate::system::process::detach_group(&mut proc);
    crate::agents::apply_default_child_env_std(&mut proc, &[]);
    let mut process = Group::new(proc.spawn()?);
    let (sender, output) = mpsc::sync_channel(16);
    fn drain(mut pipe: impl Read + Send + 'static, tx: mpsc::SyncSender<Vec<u8>>) {
        thread::spawn(move || {
            let mut buf = [0; 16384];
            while let Ok(n) = pipe.read(&mut buf) {
                if n == 0 || tx.send(buf[..n].to_vec()).is_err() {
                    break;
                }
            }
        });
    }
    drain(process.0.stdout.take().unwrap(), sender.clone());
    drain(process.0.stderr.take().unwrap(), sender);
    let start = Instant::now();
    let mut last = Instant::now();
    let mut exit = None;
    let mut eof = false;
    loop {
        let message = if parent_gone.try_recv().is_ok() {
            Some(("后端已中断", 125))
        } else if start.elapsed() >= Duration::from_secs(seconds) {
            Some(("验证超时", 124))
        } else {
            None
        };
        if let Some((reason, code)) = message {
            log.append(format!("\n{reason}\n").as_bytes())?;
            log.flush()?;
            return Ok(code);
        }
        if exit.is_none() {
            if let Some(status) = process.0.try_wait()? {
                exit = Some(status.code().unwrap_or(1));
                process.kill();
            }
        }
        if eof {
            if let Some(code) = exit {
                log.flush()?;
                return Ok(code);
            }
            thread::sleep(Duration::from_millis(50));
        } else {
            match output.recv_timeout(Duration::from_millis(50)) {
                Ok(bytes) => log.append(&bytes)?,
                Err(mpsc::RecvTimeoutError::Disconnected) => eof = true,
                Err(_) => {}
            }
        }
        if last.elapsed() >= Duration::from_secs(1) {
            log.flush()?;
            last = Instant::now();
        }
    }
}

/// 後端獨佔 stdin 的寫入端；即使後端遭 SIGKILL，守護程序也會收到 EOF 並結束命令群組。
pub fn worker(snapshot: &FsPath, log: &FsPath, seconds: u64) -> Result<()> {
    use std::io::BufRead;
    let mut input = std::io::BufReader::new(std::io::stdin());
    let mut line = String::new();
    input.read_line(&mut line)?;
    let (command, header): (String, String) = serde_json::from_str(&line)?;
    let (tx, rx) = mpsc::channel();
    thread::spawn(move || {
        let _ = std::io::copy(&mut input, &mut std::io::sink());
        let _ = tx.send(());
    });
    let code = execute(snapshot, log, seconds, &command, &header, &rx)?;
    std::process::exit(code)
}

pub(super) fn run(state: &AppState, job: &Job) -> Result<(String, Option<i32>)> {
    let shutdown = state.shutdown.subscribe();
    let mut child = Command::new(std::env::current_exe()?)
        .arg("verify-worker")
        .arg(&job.snapshot)
        .arg(&job.log_path)
        .arg((job.timeout_minutes * 60).to_string())
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()?;
    let mut input = child.stdin.take().unwrap();
    if let Err(e) = writeln!(
        input,
        "{}",
        serde_json::to_string(&(&job.command, job.log_header()))?
    ) {
        drop(input);
        let _ = child.wait();
        return Err(e.into());
    }
    loop {
        if *shutdown.borrow() {
            drop(input);
            let _ = child.wait();
            return Ok(("interrupted".into(), None));
        }
        if let Some(status) = child.try_wait()? {
            return Ok((
                if status.success() { "passed" } else { "failed" }.into(),
                status.code(),
            ));
        }
        thread::sleep(Duration::from_millis(100));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn bounded_output_keeps_head_and_tail() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("log");
        let mut log = Log::new(&path, 100).unwrap();
        log.append(&[b'a'; 70]).unwrap();
        log.append(&[b'b'; 80]).unwrap();
        log.flush().unwrap();
        let bytes = fs::read(path).unwrap();
        assert_eq!(bytes.len(), 100);
        assert!(bytes.starts_with(&[b'a'; 50]));
        assert!(bytes.ends_with(&[b'b'; 20]));
    }
    // 驗證命令經 sh -c 執行（Windows 沒有）。
    #[cfg(unix)]
    #[test]
    fn timeout_ends_the_command_group() {
        let dir = tempfile::tempdir().unwrap();
        let (_tx, rx) = mpsc::channel();
        let path = dir.path().join("log");
        assert_eq!(
            execute(
                dir.path(),
                &path,
                1,
                "sleep 30 & echo $! > pid; wait",
                "",
                &rx
            )
            .unwrap(),
            124
        );
        assert!(read_log(&path, Some(1)).unwrap().contains("超时"));
    }
}
