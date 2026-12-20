use cataly_protocol::{MAX_RELAY_BODY, Reply, TokenUsage};
use serde_json::{Value, json};
use std::io::{Read, Write};
use std::net::TcpStream;
use std::time::{Duration, Instant};

pub(super) const MODEL: &str = "synthetic";

pub(super) fn remaining(deadline: Instant) -> Duration {
    let time = deadline.saturating_duration_since(Instant::now());
    assert!(!time.is_zero(), "loopback or turn deadline expired");
    time
}

pub(super) struct Post {
    buffer: Vec<u8>,
    head: usize,
    pub(super) json: Value,
}

impl Post {
    pub(super) fn body(&self) -> &[u8] {
        &self.buffer[self.head..]
    }
}

pub(super) fn read_post(stream: &mut TcpStream, deadline: Instant) -> Post {
    let mut buffer = vec![0; 16 * 1024];
    let mut filled = 0;
    let (head, length) = loop {
        stream.set_read_timeout(Some(remaining(deadline))).unwrap();
        let size = stream.read(&mut buffer[filled..]).unwrap();
        assert_ne!(size, 0, "missing, truncated or oversized HTTP header");
        filled += size;
        let mut headers = [httparse::EMPTY_HEADER; 32];
        let mut request = httparse::Request::new(&mut headers);
        let status = request
            .parse(&buffer[..filled])
            .expect("invalid HTTP header");
        if let httparse::Status::Complete(head) = status {
            assert_eq!(request.method, Some("POST"));
            assert_eq!(request.path, Some("/v1/chat/completions"));
            let mut length = None;
            for header in request.headers {
                assert!(!header.name.eq_ignore_ascii_case("authorization"));
                if header.name.eq_ignore_ascii_case("content-length") {
                    assert!(length.is_none());
                    let value = std::str::from_utf8(header.value).unwrap();
                    length = Some(value.parse::<usize>().unwrap());
                }
            }
            break (head, length.expect("missing Content-Length"));
        }
    };
    assert!((1..=MAX_RELAY_BODY).contains(&length) && filled <= head + length);
    buffer.resize(head + length, 0);
    while filled < buffer.len() {
        stream.set_read_timeout(Some(remaining(deadline))).unwrap();
        let size = stream.read(&mut buffer[filled..]).unwrap();
        assert_ne!(size, 0, "truncated POST body");
        filled += size;
    }
    let json: Value = serde_json::from_slice(&buffer[head..]).unwrap();
    assert_eq!(json["model"], MODEL, "unexpected provider model");
    assert_eq!(json["stream"], true, "expected streaming");
    assert_eq!(json["stream_options"]["include_usage"], true);
    Post { buffer, head, json }
}

pub(super) enum Sse {
    Fixed(String),
    Chunked { events: String, split: usize },
}

impl Sse {
    pub(super) fn chat(id: &str, text: &str) -> Self {
        Self::completion(id, json!({"role": "assistant", "content": text}), "stop")
    }

    pub(super) fn completion(id: &str, delta: Value, finish: &str) -> Self {
        let content = delta_chunk(id, delta, None);
        let stop = delta_chunk(id, json!({}), Some(finish));
        Self::Fixed(format!(
            "data: {content}\n\ndata: {stop}\n\ndata: [DONE]\n\n"
        ))
    }

    pub(super) fn chunked_chat(id: &str, text: &str) -> Self {
        let hangul = text.chars().next().unwrap();
        assert!(('가'..='힣').contains(&hangul));
        let (first, rest) = text.split_at(hangul.len_utf8());
        let role = delta_chunk(id, json!({"role": "assistant"}), None);
        let first = delta_chunk(id, json!({"content": first}), None);
        let rest = delta_chunk(id, json!({"content": rest}), None);
        let stop = delta_chunk(id, json!({}), Some("stop"));
        let mut usage = completion_chunk(id, json!([]));
        usage["usage"] = json!({"prompt_tokens": 13, "completion_tokens": 7, "total_tokens": 20});
        let events = format!(
            ": heartbeat\r\n\r\ndata: {role}\r\n\r\ndata: {first}\r\n\r\ndata: {rest}\r\n\r\ndata: {stop}\r\n\r\ndata: {usage}\r\n\r\ndata: [DONE]\r\n\r\n"
        );
        // End the first HTTP chunk after the first byte of the Hangul syllable.
        // This boundary is on the wire even if both chunks arrive in one read.
        let split = events.find(hangul).unwrap() + 1;
        Self::Chunked { events, split }
    }

    pub(super) fn write_to(&self, stream: &mut TcpStream, deadline: Instant) {
        match self {
            Self::Fixed(events) => write_fixed(stream, deadline, events.len(), events),
            Self::Chunked { events, split } => {
                stream.set_write_timeout(Some(remaining(deadline))).unwrap();
                stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n").unwrap();
                let (first, rest) = events.as_bytes().split_at(*split);
                for chunk in [first, rest] {
                    stream.set_write_timeout(Some(remaining(deadline))).unwrap();
                    write!(stream, "{:x}\r\n", chunk.len()).unwrap();
                    stream.write_all(chunk).unwrap();
                    stream.write_all(b"\r\n").unwrap();
                }
                stream.set_write_timeout(Some(remaining(deadline))).unwrap();
                stream.write_all(b"0\r\n\r\n").unwrap();
            }
        }
    }

    #[cfg(target_os = "linux")]
    pub(super) fn write_first_event(&self, stream: &mut TcpStream, deadline: Instant) {
        let Self::Fixed(events) = self else {
            panic!("the partial response fixture requires Content-Length");
        };
        let first = events.split_once("\n\n").unwrap().0.len() + 2;
        write_fixed(stream, deadline, events.len(), &events[..first]);
    }

    #[cfg(target_os = "linux")]
    pub(super) fn write_remaining_events(&self, stream: &mut TcpStream, deadline: Instant) {
        let Self::Fixed(events) = self else {
            panic!("the partial response fixture requires Content-Length");
        };
        let (_, rest) = events.split_once("\n\n").unwrap();
        stream.set_write_timeout(Some(remaining(deadline))).unwrap();
        stream.write_all(rest.as_bytes()).unwrap();
    }

    pub(super) fn assert_usage(&self, reported: Reply, posted: u64) {
        let Reply::TurnUsage {
            attempted_body_bytes,
            tokens,
            ..
        } = reported
        else {
            panic!("missing turn usage: {reported:?}");
        };
        assert_eq!(attempted_body_bytes, Some(posted));
        if matches!(self, Self::Chunked { .. }) {
            assert_eq!(
                tokens,
                Some(TokenUsage {
                    input: 13,
                    output: 7,
                    cache_read: 0,
                    cache_write: 0,
                })
            );
        }
    }
}

fn delta_chunk(id: &str, delta: Value, finish: Option<&str>) -> Value {
    completion_chunk(
        id,
        json!([{"index": 0, "delta": delta, "finish_reason": finish}]),
    )
}

fn completion_chunk(id: &str, choices: Value) -> Value {
    json!({
        "id": id, "object": "chat.completion.chunk", "created": 1,
        "model": MODEL, "choices": choices,
    })
}

fn write_fixed(stream: &mut TcpStream, deadline: Instant, length: usize, initial: &str) {
    stream.set_write_timeout(Some(remaining(deadline))).unwrap();
    write!(
        stream,
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {length}\r\nConnection: close\r\n\r\n{initial}"
    )
    .unwrap();
}
