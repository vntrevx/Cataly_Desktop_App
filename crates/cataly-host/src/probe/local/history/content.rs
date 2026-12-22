use std::fmt;

use cataly_protocol::{Fault, PieceKind};
use serde::de::{self, Deserializer, SeqAccess, Visitor};
use serde_json::value::RawValue;

use super::{Message, Part, object};

// OMP 19.7.1 session-persistence.ts detects truncation per string, not per message.
const NOTICE: &str = "\n\n[Session persistence truncated large content]";

enum Field<'a> {
    Text(&'a RawValue),
    Gap(PieceKind),
}

pub(super) fn decode(
    raw: &RawValue,
    mut emit: impl FnMut(PieceKind, String) -> Result<(), Fault>,
) -> Result<(), Fault> {
    let message = object::<Message>(raw.get()).map_err(|_| Fault::Protocol)?;
    let role = match message.role {
        "user" => PieceKind::User,
        "assistant" => PieceKind::Assistant,
        "toolResult" => return emit(PieceKind::Tool, String::new()),
        _ => return emit(PieceKind::Unknown, String::new()),
    };
    let content = message.content.ok_or(Fault::Protocol)?;
    let mut emitted = false;
    let mut piece = |field: Field<'_>| {
        match field {
            Field::Text(raw) => {
                let mut text: String =
                    serde_json::from_str(raw.get()).map_err(|_| Fault::Protocol)?;
                if text.contains('\0') {
                    return Err(Fault::NotText);
                }
                let truncated = text.ends_with(NOTICE);
                if truncated {
                    text.truncate(text.len() - NOTICE.len());
                }
                if !text.is_empty() {
                    emit(role, text)?;
                    emitted = true;
                }
                if !truncated {
                    return Ok(());
                }
                emit(PieceKind::Truncated, String::new())?;
            }
            Field::Gap(kind) => emit(kind, String::new())?,
        }
        emitted = true;
        Ok(())
    };
    if role == PieceKind::User && content.get().starts_with('"') {
        piece(Field::Text(content))?;
    } else {
        parts(content, Fault::Protocol, |raw| {
            let part = object::<Part>(raw.get()).map_err(|_| Fault::Protocol)?;
            piece(match part.kind {
                "text" => Field::Text(part.text.ok_or(Fault::Protocol)?),
                "thinking" | "redacted_thinking" => Field::Gap(PieceKind::Thinking),
                "toolCall" | "toolResult" => Field::Gap(PieceKind::Tool),
                "image" | "audio" => Field::Gap(PieceKind::Media),
                _ => Field::Gap(PieceKind::Unknown),
            })
        })?;
    }
    if emitted { Ok(()) } else { Err(Fault::NotText) }
}

// Stream one raw part at a time. Callers can enforce a count limit before
// decoding an object, and their first rejection survives serde's error boundary.
pub(super) fn parts<E>(
    content: &RawValue,
    protocol: E,
    visit: impl FnMut(&RawValue) -> Result<(), E>,
) -> Result<(), E> {
    let mut parts = Parts {
        visit,
        failure: protocol,
    };
    serde_json::Deserializer::from_str(content.get())
        .deserialize_seq(&mut parts)
        .map_err(|_| parts.failure)
}

struct Parts<F, E> {
    visit: F,
    failure: E,
}

impl<'de, F, E> Visitor<'de> for &mut Parts<F, E>
where
    F: FnMut(&'de RawValue) -> Result<(), E>,
{
    type Value = ();
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("content array")
    }
    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<(), A::Error> {
        while let Some(raw) = seq.next_element::<&RawValue>()? {
            (self.visit)(raw).map_err(|fault| {
                self.failure = fault;
                de::Error::custom("content rejected")
            })?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn run(json: &str) -> Result<Vec<(PieceKind, String)>, Fault> {
        let raw: &RawValue = serde_json::from_str(json).expect("raw json");
        let mut out = Vec::new();
        decode(raw, |kind, text| {
            out.push((kind, text));
            Ok(())
        })?;
        Ok(out)
    }

    fn ok(json: &str) -> Vec<(PieceKind, String)> {
        match run(json) {
            Ok(pieces) => pieces,
            Err(_) => panic!("rejected: {json}"),
        }
    }

    fn piece(kind: PieceKind, text: &str) -> (PieceKind, String) {
        (kind, text.to_owned())
    }

    fn fail_at(json: &str, at: usize, fault: Fault) -> Result<(), Fault> {
        let raw: &RawValue = serde_json::from_str(json).expect("raw json");
        let (mut calls, mut fault) = (0, Some(fault));
        decode(raw, |_, _| {
            calls += 1;
            assert!(calls <= at, "emit called after failure");
            if calls == at {
                Err(fault.take().expect("single failure"))
            } else {
                Ok(())
            }
        })
    }

    #[test]
    fn notice_splits_per_field() {
        let user = ok(
            r#"{"role":"user","content":"hi\n\n[Session persistence truncated large content]"}"#,
        );
        assert!(
            user == [
                piece(PieceKind::User, "hi"),
                piece(PieceKind::Truncated, "")
            ]
        );

        let assistant = ok(r#"{"role":"assistant","content":[
            {"type":"text","text":"a\n\n[Session persistence truncated large content]"},
            {"type":"text","text":"\n\n[Session persistence truncated large content]"},
            {"type":"text","text":"b"}]}"#);
        assert!(
            assistant
                == [
                    piece(PieceKind::Assistant, "a"),
                    piece(PieceKind::Truncated, ""),
                    piece(PieceKind::Truncated, ""),
                    piece(PieceKind::Assistant, "b"),
                ]
        );
    }

    #[test]
    fn notice_split_between_parts_is_not_truncation() {
        let got = ok(r#"{"role":"assistant","content":[
            {"type":"text","text":"a\n\n[Session persistence"},
            {"type":"text","text":" truncated large content]"},
            {"type":"text","text":"\n\n[Session persistence truncated large content]x"}]}"#);
        assert_eq!(
            got,
            [
                piece(PieceKind::Assistant, "a\n\n[Session persistence"),
                piece(PieceKind::Assistant, " truncated large content]"),
                piece(
                    PieceKind::Assistant,
                    "\n\n[Session persistence truncated large content]x"
                ),
            ]
        );
    }

    #[test]
    fn hidden_fields_stay_hidden() {
        let got = ok(r#"{"role":"assistant","content":[
            {"type":"thinking","thinking":"CANARY","text":"CANARY"},
            {"type":"redacted_thinking","data":"CANARY"},
            {"type":"toolCall","arguments":{"x":"CANARY"}},
            {"text":{"nested":"CANARY"},"type":"image","data":"CANARY"},
            {"type":"audio","data":"CANARY"},
            {"type":"toolResult","content":"CANARY"},
            {"type":"mystery","text":"CANARY"},
            {"type":"text","text":"ok","signature":"CANARY"}]}"#);
        assert_eq!(
            got,
            [
                piece(PieceKind::Thinking, ""),
                piece(PieceKind::Thinking, ""),
                piece(PieceKind::Tool, ""),
                piece(PieceKind::Media, ""),
                piece(PieceKind::Media, ""),
                piece(PieceKind::Tool, ""),
                piece(PieceKind::Unknown, ""),
                piece(PieceKind::Assistant, "ok"),
            ]
        );
        let tool = ok(r#"{"role":"toolResult","content":[{"type":"text","text":"CANARY"}]}"#);
        assert!(tool == [piece(PieceKind::Tool, "")]);
        let other = ok(r#"{"role":"system","content":"CANARY"}"#);
        assert!(other == [piece(PieceKind::Unknown, "")]);
    }

    #[test]
    fn malformed_is_rejected() {
        for json in [
            r#"["user","x"]"#,
            r#"{"role":"assistant","content":"x"}"#,
            r#"{"role":"assistant"}"#,
            r#"{"role":"assistant","content":null}"#,
            r#"{"role":"user","content":7}"#,
            r#"{"role":"user","content":{"type":"text","text":"x"}}"#,
            r#"{"role":"user","content":[["text","x"]]}"#,
            r#"{"role":"user","content":["x"]}"#,
            r#"{"role":"user","content":[{"type":"text"}]}"#,
            r#"{"role":"user","content":[{"type":"text","text":7}]}"#,
            r#"{"role":"user","content":[{"text":"x"}]}"#,
            r#"{"role":"user","content":[{"type":1,"text":"x"}]}"#,
            r#"{"role":"user","content":[{"type":"text","type":"text","text":"x"}]}"#,
            r#"{"role":"user","content":[{"type":"text","text":"x","text":"y"}]}"#,
            r#"{"role":"assistant","content":[{"type":"text","text":"a"},{"type":"text"}]}"#,
        ] {
            assert!(matches!(run(json), Err(Fault::Protocol)), "{json}");
        }
        for json in [
            r#"{"role":"user","content":""}"#,
            r#"{"role":"assistant","content":[]}"#,
            r#"{"role":"assistant","content":[{"type":"text","text":""}]}"#,
            r#"{"role":"user","content":"a\u0000b"}"#,
            r#"{"role":"assistant","content":[{"type":"text","text":"a\u0000"}]}"#,
        ] {
            assert!(matches!(run(json), Err(Fault::NotText)), "{json}");
        }
    }

    #[test]
    fn emit_errors_propagate() {
        let mixed = r#"{"role":"assistant","content":[
            {"type":"text","text":"a"},{"type":"thinking","thinking":"x"},{"type":"text","text":"b"}]}"#;
        assert!(matches!(
            fail_at(mixed, 1, Fault::TooLarge),
            Err(Fault::TooLarge)
        ));
        assert!(matches!(
            fail_at(mixed, 2, Fault::Unsupported),
            Err(Fault::Unsupported)
        ));
        assert!(matches!(
            fail_at(mixed, 3, Fault::TooLarge),
            Err(Fault::TooLarge)
        ));
        let user =
            r#"{"role":"user","content":"a\n\n[Session persistence truncated large content]"}"#;
        assert!(matches!(
            fail_at(user, 1, Fault::TooLarge),
            Err(Fault::TooLarge)
        ));
        assert!(matches!(
            fail_at(user, 2, Fault::Unsupported),
            Err(Fault::Unsupported)
        ));
        assert!(matches!(
            fail_at(r#"{"role":"custom"}"#, 1, Fault::Unsupported),
            Err(Fault::Unsupported)
        ));
    }
}
