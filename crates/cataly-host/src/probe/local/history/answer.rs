//! Final answers use the same text grammar in a live RPC and a saved review.
use std::fmt;

use cataly_protocol::{MAX_BLOCKS, MAX_TEXT};
use serde::Deserialize;
use serde::de::{self, Deserializer, Visitor};
use serde_json::value::RawValue;

use self::Error::{Cancellation, Exit, Oversize, Protocol};
use super::{Part, content, object};

#[derive(Debug, PartialEq, Eq)]
pub(in crate::probe::local) enum Error {
    Protocol,
    Oversize,
    Cancellation,
    Exit,
}

pub(in crate::probe::local) enum Source {
    Archive,
    #[cfg(any(target_os = "linux", feature = "macos-local"))]
    Rpc {
        chat: bool,
    },
}

#[derive(Deserialize)]
struct Assistant<'a> {
    #[serde(rename = "stopReason")]
    stop_reason: &'a str,
    #[serde(borrow)]
    content: &'a RawValue,
}

pub(in crate::probe::local) fn read_text(
    message: &RawValue,
    source: Source,
) -> Result<String, Error> {
    let a: Assistant = object(message.get()).map_err(|_| Protocol)?;
    if !a.content.get().starts_with('[') {
        return Err(Protocol);
    }
    let (rpc, chat) = match source {
        Source::Archive => (false, false),
        #[cfg(any(target_os = "linux", feature = "macos-local"))]
        Source::Rpc { chat } => (true, chat),
    };
    match a.stop_reason {
        "stop" => {}
        "length" if rpc => return Err(Oversize),
        "aborted" => return Err(Cancellation),
        "error" => return Err(Exit),
        _ => return Err(Protocol),
    }
    // Unlike excerpts, preserve every text byte and reject unknown parts.
    // The RPC count limit must not invalidate previously saved reviews.
    let mut text = String::new();
    let mut count = 0;
    content::parts(a.content, Protocol, |raw| {
        if rpc && count == MAX_BLOCKS {
            return Err(Oversize);
        }
        count += 1;
        let part = object::<Part>(raw.get()).map_err(|_| Protocol)?;
        match part.kind {
            "text" => serde_json::Deserializer::from_str(part.text.ok_or(Protocol)?.get())
                .deserialize_str(Append(&mut text))
                .map_err(|_| Protocol)?,
            "thinking" if !chat => {
                if let Some(raw) = part.text {
                    validate_hidden_text(raw)?;
                }
                Ok(())
            }
            _ => Err(Protocol),
        }
    })?;
    if text.trim().is_empty() || text.contains('\0') {
        return Err(Protocol);
    }
    Ok(text)
}

struct Append<'a>(&'a mut String);

impl<'de> Visitor<'de> for Append<'_> {
    type Value = Result<(), Error>;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("answer text")
    }

    fn visit_str<E: de::Error>(self, value: &str) -> Result<Self::Value, E> {
        if value.len() > MAX_TEXT - self.0.len() {
            return Ok(Err(Oversize));
        }
        self.0.push_str(value);
        Ok(Ok(()))
    }
}

// Keep the old Option<String> validation without decoding private text into
// a scratch buffer. RawValue checks escape syntax, but not surrogate pairing.
pub(in crate::probe::local) fn validate_hidden_text(raw: &RawValue) -> Result<(), Error> {
    let mut rest = raw.get().strip_prefix('"').ok_or(Protocol)?;
    let mut high = false;
    while let Some((literal, escape)) = rest.split_once('\\') {
        let unit = if let Some(hex) = escape.strip_prefix('u') {
            rest = &hex[4..];
            u16::from_str_radix(&hex[..4], 16).map_err(|_| Protocol)?
        } else {
            rest = &escape[1..];
            0
        };
        if high != (0xdc00..=0xdfff).contains(&unit) || high && !literal.is_empty() {
            return Err(Protocol);
        }
        high = (0xd800..=0xdbff).contains(&unit);
    }
    if high { Err(Protocol) } else { Ok(()) }
}
