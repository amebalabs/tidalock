// Optional reverse-stream timings in the Mac trace format. Disk I/O never
// runs on the capture or input thread. No names, pixels or input records.
use std::{
    io::Write,
    path::{Path, PathBuf},
    sync::mpsc::{SyncSender, sync_channel},
    thread,
    time::Instant,
};

#[derive(Clone)]
pub struct Trace {
    sender: SyncSender<Sample>,
}
struct Sample {
    stage: &'static str,
    time: Instant,
    bytes: usize,
    since: Option<Instant>,
    frame: u64,
}

impl Trace {
    pub fn start() -> Option<Self> {
        let dir = PathBuf::from(std::env::var_os("TIDALOCK_TRACE_DIR")?);
        if !dir.is_absolute() {
            return None;
        }
        match Self::open(&dir) {
            Ok(trace) => Some(trace),
            Err(e) => {
                eprintln!("Frame tracing disabled: {e}");
                None
            }
        }
    }

    fn open(dir: &Path) -> std::io::Result<Self> {
        let (mut file, _) = tempfile::Builder::new()
            .prefix("frames-linux-")
            .suffix(".csv")
            .tempfile_in(dir)?
            .keep()?;
        writeln!(file, "uptime_s,stage,bytes,elapsed_s,sequence")?;
        let (sender, rx) = sync_channel::<Sample>(512);
        let start = Instant::now();
        thread::Builder::new()
            .name("frame-trace".into())
            .spawn(move || {
                for sample in rx {
                    let time = (sample.time - start).as_secs_f64();
                    let elapsed = sample
                        .since
                        .map(|s| (sample.time - s).as_secs_f64().to_string())
                        .unwrap_or_default();
                    if writeln!(
                        file,
                        "{time},{},{},{elapsed},{}",
                        sample.stage, sample.bytes, sample.frame
                    )
                    .is_err()
                    {
                        break;
                    }
                }
            })?;
        Ok(Self { sender })
    }

    pub fn mark(&self, stage: &'static str, frame: u64, bytes: usize, since: Option<Instant>) {
        let time = Instant::now();
        let _ = self.sender.try_send(Sample {
            stage,
            time,
            bytes,
            since,
            frame,
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, os::unix::fs::PermissionsExt, time::Duration};

    #[test]
    fn private_trace_preserves_frame_identity_across_threads() {
        let dir = tempfile::tempdir().unwrap();
        let trace = Trace::open(dir.path()).unwrap();
        let ack = trace.clone();
        trace.mark("Encode", 7, 812, Some(Instant::now()));
        drop(trace);
        ack.mark("Decode ACK", 7, 0, None);
        drop(ack);
        let file = fs::read_dir(dir.path())
            .unwrap()
            .next()
            .unwrap()
            .unwrap()
            .path();
        assert_eq!(fs::metadata(&file).unwrap().permissions().mode() & 0o077, 0);
        for _ in 0..100 {
            let data = fs::read_to_string(&file).unwrap();
            if data.ends_with(",Decode ACK,0,,7\n") {
                assert!(data.starts_with("uptime_s,stage,bytes,elapsed_s,sequence\n"));
                assert!(data.lines().nth(1).unwrap().contains(",Encode,812,"));
                return;
            }
            thread::sleep(Duration::from_millis(10));
        }
        panic!("missing trace records");
    }
}
