//! One encoding bound for human-reviewed JSON, including escaped text.
use cataly_protocol::{Fault, MAX_TEXT};
use serde::Serialize;
use std::io::{self, Write};

#[derive(Default)]
struct Bounded(Vec<u8>);

impl Write for Bounded {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        let len = self.0.len();
        if bytes.len() > MAX_TEXT - len {
            return Err(io::ErrorKind::FileTooLarge.into());
        }
        let needed = len + bytes.len();
        if needed > self.0.capacity() {
            // Grow geometrically, but never request space beyond the wire limit.
            let capacity = needed.max(256).next_power_of_two().min(MAX_TEXT);
            self.0.reserve_exact(capacity - len);
        }
        self.0.extend_from_slice(bytes);
        Ok(bytes.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

pub(crate) fn json(doc: &impl Serialize) -> Result<String, Fault> {
    let mut sink = Bounded::default();
    serde_json::to_writer(&mut sink, doc).map_err(|_| Fault::TooLarge)?;
    String::from_utf8(sink.0).map_err(|_| Fault::Protocol)
}
