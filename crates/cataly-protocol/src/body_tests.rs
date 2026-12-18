use super::*;
use std::io::IoSlice;
use std::os::unix::net::UnixStream;
use std::time::Instant;

// A stream may accept a prefix that ends inside *any* of the three slices.
struct Short {
    bytes: Vec<u8>,
    first: usize,
    interrupt: bool,
}

impl Write for Short {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.write_vectored(&[IoSlice::new(buf)])
    }

    fn write_vectored(&mut self, parts: &[IoSlice<'_>]) -> io::Result<usize> {
        if !self.bytes.is_empty() && self.interrupt {
            self.interrupt = false;
            return Err(ErrorKind::Interrupted.into());
        }
        let start = self.bytes.len();
        let mut left = if start == 0 { self.first } else { 97 };
        for part in parts {
            let n = part.len().min(left);
            self.bytes.extend_from_slice(&part[..n]);
            left -= n;
            if left == 0 {
                break;
            }
        }
        Ok(self.bytes.len() - start)
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

fn preview(text: &str) -> Reply {
    Reply::Preview {
        path: "note.txt".into(),
        offset: 0,
        total: text.len() as u64,
        cursor: 7,
        text: text.into(),
    }
}

#[test]
fn short_writes_resume_inside_each_header_and_raw_utf8_without_repeating_bytes() {
    let sample = "\t한글\r\n".repeat(MAX_TEXT / 9);
    for raw in ["", "x", "\t한글\r\n", &sample] {
        let mut expected = Vec::new();
        send(&mut expected, 7, preview(raw), MAX_REPLY).unwrap();
        let header = expected.len();
        write_block(&mut expected, raw.as_bytes(), MAX_TEXT).unwrap();
        for first in [
            1,
            3,
            4,
            header - 1,
            header,
            header + 1,
            header + 3,
            header + 4,
            header + 6,
        ] {
            let mut stream = Short {
                bytes: Vec::new(),
                first,
                interrupt: true,
            };
            respond(&mut stream, 7, preview(raw)).unwrap();
            assert_eq!(stream.bytes, expected, "first={first}");
        }
    }
}

#[test]
fn oversized_or_expired_bodies_never_leave_a_dangling_header() {
    let mut output = Vec::new();
    let oversized = preview(&"x".repeat(MAX_TEXT + 1));
    assert_eq!(
        respond(&mut output, 7, oversized).unwrap_err().kind(),
        ErrorKind::InvalidData
    );
    assert!(output.is_empty());

    let (sender, mut receiver) = UnixStream::pair().unwrap();
    let mut expired = Deadline::new(&sender, Instant::now());
    assert_eq!(
        respond(&mut expired, 7, preview("not sent"))
            .unwrap_err()
            .kind(),
        ErrorKind::TimedOut
    );
    drop(sender);
    assert_eq!(receiver.read(&mut [0]).unwrap(), 0);
}

#[test]
fn closed_stream_is_not_a_successful_text_reply() {
    let mut stream = Short {
        bytes: Vec::new(),
        first: 0,
        interrupt: false,
    };
    assert_eq!(
        respond(&mut stream, 7, preview("short"))
            .unwrap_err()
            .kind(),
        ErrorKind::WriteZero
    );
    let (mut stream, peer) = UnixStream::pair().unwrap();
    drop(peer);
    assert!(matches!(
        respond(&mut stream, 7, preview("lost")).unwrap_err().kind(),
        ErrorKind::BrokenPipe | ErrorKind::ConnectionReset
    ));
}
