use tap_code_server::replay::Journal;

#[test]
fn raw_bytes_and_sequence_survive_reopen() {
    let directory = tempfile::tempdir().unwrap();
    let mut journal = Journal::open(directory.path(), 64, 256).unwrap();
    journal.append(b"\xff\x00\x1b[31m").unwrap();
    journal.append("新加坡\r\n".as_bytes()).unwrap();
    drop(journal);
    let journal = Journal::open(directory.path(), 64, 256).unwrap();
    let batch = journal.after(0);
    assert!(!batch.gap);
    assert_eq!(batch.frames[0].sequence, 1);
    assert_eq!(batch.frames[0].data, b"\xff\x00\x1b[31m");
    assert_eq!(batch.frames[1].sequence, 2);
    assert_eq!(batch.frames[1].data, "新加坡\r\n".as_bytes());
}

#[test]
fn bounded_retention_reports_gap_without_reusing_sequences() {
    let directory = tempfile::tempdir().unwrap();
    let mut journal = Journal::open(directory.path(), 32, 80).unwrap();
    for _ in 0..10 {
        journal.append(b"abcdefgh").unwrap();
    }
    assert!(journal.disk_bytes() <= 80);
    let batch = journal.after(0);
    assert!(batch.gap);
    assert_eq!(batch.latest, 10);
    assert_eq!(batch.frames.last().unwrap().sequence, 10);
    drop(journal);
    let mut journal = Journal::open(directory.path(), 32, 80).unwrap();
    assert_eq!(journal.append(b"next").unwrap().sequence, 11);
}

#[test]
fn disk_failure_does_not_allow_unbounded_memory_growth() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().join("journal");
    let mut journal = Journal::open(&root, 32, 80).unwrap();
    std::fs::remove_dir(&root).unwrap();
    for _ in 0..20 {
        assert!(journal.append(b"abcdefgh").is_err());
    }
    assert!(
        journal.after(0).frames.len() <= 4,
        "磁盘故障后内存回放也必须有界"
    );
}

#[test]
fn tail_keeps_only_the_latest_frames() {
    let directory = tempfile::tempdir().unwrap();
    let mut journal = Journal::open(directory.path(), 1024, 4096).unwrap();
    for index in 0..10u8 {
        let mut frame = vec![b'a' + index; 9];
        frame.push(b'\n');
        journal.append(&frame).unwrap();
    }
    // 25 位元組放得下最後兩框（20），第三框就超過了。
    let batch = journal.tail(25, 1000);
    assert!(!batch.gap);
    assert_eq!(batch.latest, 10);
    let sequences = batch
        .frames
        .iter()
        .map(|frame| frame.sequence)
        .collect::<Vec<_>>();
    assert_eq!(sequences, [9, 10]);
    assert_eq!(batch.first, 9);
    // 行數也算：每框一行，只要 3 行就只給最後三框。
    assert_eq!(journal.tail(1 << 20, 3).frames.len(), 3);
    // 太小也至少給最後一框；夠大就全部。
    assert_eq!(journal.tail(1, 1000).frames.len(), 1);
    assert_eq!(journal.tail(1 << 20, 1000).frames.len(), 10);
    let empty = Journal::open(&directory.path().join("empty"), 1024, 4096).unwrap();
    assert!(empty.tail(100, 100).frames.is_empty());
}
