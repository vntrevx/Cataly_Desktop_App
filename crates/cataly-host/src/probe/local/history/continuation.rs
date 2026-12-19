//! Native resumption is narrower than read-only transcript import. Admit only
//! the linear, tool-free local format; never synthesize or prune OMP state.
use super::super::journal;
#[cfg(target_os = "linux")]
use super::super::{Activation, Resumed};
use super::{MAX_LINE, MAX_TOTAL, MAX_TURNS, reminder_workspace};
#[cfg(target_os = "linux")]
use super::{bad, retain, storage};
#[cfg(target_os = "linux")]
use cataly_protocol::valid_provider_endpoint;
use cataly_protocol::{Fault, MAX_TEXT, review_digest, valid_entry_id};
use serde::de::{self, Deserialize, MapAccess, Visitor};
use serde_json::value::RawValue;
use std::fmt;
#[cfg(target_os = "linux")]
use std::{
    fs, io,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
};

#[cfg(target_os = "linux")]
pub(in crate::probe::local) struct Continuation {
    pub id: String,
    pub messages: Vec<String>,
    pub reminders: Vec<String>,
    conversation: String,
    pub(in crate::probe::local) target: [u8; 32],
    pub(in crate::probe::local) source: journal::Source,
    model: String,
    ids: Vec<[u8; 8]>,
}

#[cfg(target_os = "linux")]
impl Continuation {
    /// A plan whose durable tip is `00000007`, as after one archived turn.
    #[cfg(test)]
    pub fn for_test() -> Self {
        Self {
            id: String::new(),
            reminders: Vec::new(),
            conversation: String::new(),
            messages: Vec::new(),
            model: String::new(),
            ids: vec![*b"00000007"],
            target: [0; 32],
            source: journal::Source {
                session: String::new(),
                receipt: [0; 32],
            },
        }
    }

    pub fn load(records: &Path, session: &str, port: u16, model: &str) -> Result<Self, Fault> {
        let proof = journal::proof(records, session)?;
        if !valid_provider_endpoint(port, model)
            || proof.target != journal::target_digest(port, model)
        {
            return Err(Fault::Denied);
        }
        if proof.turns.len() >= MAX_TURNS {
            return Err(Fault::TooLarge);
        }
        let (path, digest) = archive(records, &proof)?;
        let bytes = read(&path, &digest)?;
        let mut messages = Vec::with_capacity(2 * proof.turns.len());
        let mut reminders = Vec::with_capacity(proof.turns.len());
        let (conversation, ids) = parse(&bytes, &proof, Some(model), |pair, reminder| {
            messages.extend(pair);
            reminders.push(reminder);
        })?;
        Ok(Self {
            id: proof.id,
            messages,
            reminders,
            conversation: conversation.to_owned(),
            target: proof.target,
            source: proof.source,
            model: model.to_owned(),
            ids,
        })
    }

    pub fn preview(&self, message: &str) -> Result<String, Fault> {
        check_text(message)?;
        #[derive(serde::Serialize)]
        struct Preview<'a> {
            session: &'a str,
            messages: Messages<'a>,
        }
        // Alternating roles over the borrowed history and the new message.
        struct Messages<'a>(&'a [String], &'a str);
        impl serde::Serialize for Messages<'_> {
            fn serialize<S: serde::Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
                #[derive(serde::Serialize)]
                struct Message<'a> {
                    role: &'a str,
                    content: &'a str,
                }
                let Self(history, next) = *self;
                s.collect_seq(
                    history
                        .iter()
                        .map(String::as_str)
                        .chain([next])
                        .enumerate()
                        .map(|(i, content)| Message {
                            role: if i % 2 == 0 { "user" } else { "assistant" },
                            content,
                        }),
                )
            }
        }
        crate::payload::json(&Preview {
            session: &self.source.session,
            messages: Messages(&self.messages, message),
        })
    }

    /// The original durable tip: the final normal exit OMP must extend.
    pub fn tip(&self) -> Result<&str, Fault> {
        let id = self.ids.last().ok_or(Fault::Protocol)?;
        std::str::from_utf8(id).map_err(|_| Fault::Protocol)
    }

    /// Checks the single entry a live get_entries reported since [`tip`]
    /// under the archive's own entry rules: a session_activation, a fresh
    /// child of the tip and OMP's leaf. Its runtime label is opaque.
    ///
    /// [`tip`]: Self::tip
    pub fn activation(&self, entry: &RawValue, leaf: &str) -> Result<Activation, Fault> {
        let mut cursor = self.suffix("");
        cursor.activation(super::object(entry.get()).map_err(|_| Fault::Protocol)?)?;
        let id = *cursor.ids.first().ok_or(Fault::Protocol)?;
        require(leaf.as_bytes() == id)?;
        Ok(Activation {
            id,
            version: cursor.runtime.ok_or(Fault::Protocol)?.to_owned(),
        })
    }

    /// A cursor continuing after the validated original, whose IDs it reuses.
    fn suffix<'a>(&'a self, rest: &'a str) -> Cursor<'a> {
        Cursor {
            rest,
            previous: &self.ids,
            runtime: None,
            ids: Vec::with_capacity(6),
        }
    }

    /// Re-derive the receipt chain and locate the original it certifies.
    /// Any other chain head is a change, not a storage failure.
    fn source(&self, records: &Path) -> Result<(PathBuf, [u8; 32]), Fault> {
        let proof = journal::proof(records, &self.source.session)?;
        if proof.source != self.source {
            return Err(Fault::Changed);
        }
        archive(records, &proof)
    }

    pub fn verify(&self, records: &Path) -> Result<(), Fault> {
        let (path, digest) = self.source(records)?;
        if !storage::matches(&path, MAX_TOTAL, &digest).map_err(|_| Fault::Storage)? {
            return Err(Fault::Changed);
        }
        Ok(())
    }

    fn name(&self) -> String {
        format!("cataly_{}.jsonl", self.id)
    }

    pub fn stage(&self, records: &Path, home: &Path) -> Result<(), Fault> {
        let (path, digest) = self.source(records)?;
        let bytes = read(&path, &digest)?;
        let dir = home.join("history");
        let handle = crate::project::open_local_dir(dir.to_str().ok_or(Fault::InvalidPath)?)
            .map_err(|_| Fault::Storage)?;
        let pinned = crate::project::proc_path(&handle);
        let copy = || -> io::Result<()> {
            if fs::read_dir(&pinned)?.next().is_some() {
                return Err(bad());
            }
            fs::set_permissions(&pinned, fs::Permissions::from_mode(0o700))?;
            let name = self.name();
            let file = storage::create(&dir.join(&name), &bytes)?;
            let mut entries = fs::read_dir(&pinned)?;
            if entries.next().ok_or_else(bad)??.file_name() != name.as_str()
                || entries.next().is_some()
            {
                return Err(bad());
            }
            file.check()
        };
        copy().map_err(|_| Fault::Storage)
    }

    pub fn save(
        &self,
        home: &Path,
        records: &Path,
        session: &str,
        bundle: [u8; 32],
        answer: &str,
        resumed: &Resumed<'_>,
    ) -> io::Result<[u8; 32]> {
        if !cataly_core::valid_session(session)
            || session == self.id
            || session == self.source.session
        {
            return Err(bad());
        }
        retain(home, records, session, Some(&self.name()), |bytes| {
            let (path, digest) = self.source(records).map_err(|_| bad())?;
            // Compared in place with the locked original and its receipt.
            let (suffix, full) = storage::verified_suffix(&path, bytes, &digest)?;
            // Require one new activation, matching pair and normal exit.
            // Reuse the ID index of the byte-identical, already validated prefix.
            let mut cursor = self.suffix(std::str::from_utf8(suffix).map_err(|_| bad())?);
            let pair = cursor
                .pair(
                    Some(&self.conversation),
                    &self.model,
                    bundle,
                    HeadProof::Relay(resumed.system),
                )
                .map_err(|_| bad())?;
            // The suffix opens with the activation the preflight observed;
            // the cursor already held every later entry to its runtime label.
            let activation = resumed.activation;
            if cursor.ids.first() != Some(&activation.id)
                || cursor.runtime != Some(activation.version.as_str())
                || pair.texts[1] != answer
                || !cursor.rest.is_empty()
                || reminder_workspace(&pair.reminder) != home.join("workspace").to_str()
            {
                return Err(bad());
            }
            Ok(full)
        })
    }
}

/// The archive a proof certifies and the digest of its latest receipt.
#[cfg(target_os = "linux")]
fn archive(records: &Path, proof: &journal::Proof) -> Result<(PathBuf, [u8; 32]), Fault> {
    let digest = proof.turns.last().ok_or(Fault::Protocol)?.digest;
    Ok((
        records.join(format!("{}.jsonl", proof.source.session)),
        digest,
    ))
}

#[cfg(target_os = "linux")]
fn read(path: &Path, digest: &[u8; 32]) -> Result<Vec<u8>, Fault> {
    let bytes = storage::read(path, MAX_TOTAL).map_err(|_| Fault::Storage)?;
    if review_digest(&bytes) != *digest {
        return Err(Fault::Changed);
    }
    Ok(bytes)
}

pub(in crate::probe::local) fn continued_answer(
    bytes: &[u8],
    proof: &journal::Proof,
) -> Result<String, Fault> {
    if review_digest(bytes) != proof.turns.last().ok_or(Fault::Protocol)?.digest {
        return Err(Fault::Changed);
    }
    // Recovery certifies every pair but needs only the final visible answer.
    let mut last = None;
    parse(bytes, proof, None, |[_, answer], _| last = Some(answer))?;
    last.ok_or(Fault::Protocol)
}

// Consume an exact object schema, including nested custom data and telemetry.
// Raw values keep large escaped strings opaque until their field is allowed.
// Unlike Value, reject duplicates; unlike derived structs, reject arrays.
type Property<'a> = (&'a str, &'a RawValue);
struct Fields<'a>([Option<Property<'a>>; 16]);

impl<'a> Deserialize<'a> for Fields<'a> {
    fn deserialize<D: de::Deserializer<'a>>(d: D) -> Result<Self, D::Error> {
        struct Object;
        impl<'a> Visitor<'a> for Object {
            type Value = Fields<'a>;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("bounded OMP object")
            }
            fn visit_map<M: MapAccess<'a>>(self, mut map: M) -> Result<Self::Value, M::Error> {
                let mut fields = [None; 16];
                let mut slots = fields.iter_mut();
                while let Some(field) = map.next_entry::<&str, &RawValue>()? {
                    let slot = slots
                        .next()
                        .ok_or_else(|| de::Error::custom("too many OMP fields"))?;
                    *slot = Some(field);
                }
                Ok(Fields(fields))
            }
        }
        d.deserialize_map(Object)
    }
}

impl<'a> Fields<'a> {
    fn remove(&mut self, key: &str) -> Option<&'a RawValue> {
        self.0
            .iter_mut()
            .find(|slot| slot.is_some_and(|(name, _)| name == key))?
            .take()
            .map(|(_, value)| value)
    }

    fn take<T: Deserialize<'a>>(&mut self, key: &str) -> Result<T, Fault> {
        let raw = self.remove(key).ok_or(Fault::Protocol)?;
        serde_json::from_str(raw.get()).map_err(|_| Fault::Protocol)
    }

    fn expect(&mut self, key: &str, value: &str) -> Result<(), Fault> {
        require(self.take::<&str>(key)? == value)
    }

    fn finish(self) -> Result<(), Fault> {
        // Each allowed key is consumed once; duplicates also leave extras.
        require(self.0.iter().all(Option::is_none))
    }
}

fn require(valid: bool) -> Result<(), Fault> {
    valid.then_some(()).ok_or(Fault::Protocol)
}

/// OMP's runtime label is opaque: compared for equality, never ordered or
/// parsed. Borrowing it as `&str` already rejects any JSON escape.
fn runtime_label(version: &str) -> bool {
    (1..=64).contains(&version.len())
        && version
            .bytes()
            .all(|b| b.is_ascii_graphic() && b != b'"' && b != b'\\')
}

fn check_text(text: &str) -> Result<(), Fault> {
    if text.len() > MAX_TEXT {
        return Err(Fault::TooLarge);
    }
    require(!text.trim().is_empty() && !text.contains('\0'))
}

struct Cursor<'a> {
    rest: &'a str,
    previous: &'a [[u8; 8]],
    runtime: Option<&'a str>,
    ids: Vec<[u8; 8]>,
}

/// A reopened head is already covered by its receipt and prefix chain.
/// A new head has no receipt yet and must match the actual relayed text.
enum HeadProof {
    Receipt,
    #[cfg(target_os = "linux")]
    Relay(Option<[u8; 32]>),
}

struct Pair<'a> {
    texts: [String; 2],
    reminder: String,
    turn: &'a str,
}

impl<'a> Cursor<'a> {
    fn object(&mut self) -> Result<Fields<'a>, Fault> {
        let (line, rest) = self.rest.split_once('\n').ok_or(Fault::Protocol)?;
        self.rest = rest;
        require(line.len() <= MAX_LINE && line.ends_with('}'))?;
        super::object(line).map_err(|_| Fault::Protocol)
    }

    fn line(&mut self, kind: &str) -> Result<Fields<'a>, Fault> {
        let mut entry = self.object()?;
        entry.expect("type", kind)?;
        Ok(entry)
    }

    fn entry(&mut self, kind: &str) -> Result<Fields<'a>, Fault> {
        let entry = self.line(kind)?;
        self.link(entry)
    }

    /// Every tree entry, archived or reported live, is a fresh child of the
    /// current tip and keeps the runtime label of its activation.
    fn link(&mut self, mut entry: Fields<'a>) -> Result<Fields<'a>, Fault> {
        let id: &str = entry.take("id")?;
        let parent: Option<&str> = entry.take("parentId")?;
        let last = self.ids.last().or_else(|| self.previous.last());
        require(valid_entry_id(id) && parent.map(str::as_bytes) == last.map(|id| id.as_slice()))?;
        let id = id.as_bytes().try_into().map_err(|_| Fault::Protocol)?;
        require(!self.previous.contains(&id) && !self.ids.contains(&id))?;
        self.ids.push(id);
        entry.take::<&str>("timestamp")?;
        let mut runtime: Fields = entry.take("runtime")?;
        let version: &str = runtime.take("version")?;
        require(runtime_label(version) && *self.runtime.get_or_insert(version) == version)?;
        runtime.finish()?;
        Ok(entry)
    }

    fn activation(&mut self, mut entry: Fields<'a>) -> Result<(), Fault> {
        entry.expect("type", "custom")?;
        let mut activation = self.link(entry)?;
        activation.expect("customType", "session_activation")?;
        activation.finish()
    }

    fn custom(&mut self, kind: &str) -> Result<Fields<'a>, Fault> {
        let entry = self.entry("custom")?;
        Self::data(entry, kind)
    }

    fn data(mut entry: Fields<'a>, kind: &str) -> Result<Fields<'a>, Fault> {
        entry.expect("customType", kind)?;
        let data = entry.take("data")?;
        entry.finish()?;
        Ok(data)
    }

    fn setup(&mut self, id: &str) -> Result<(&'a str, &'a str), Fault> {
        let mut title = self.line("title")?;
        require(title.take::<u64>("v")? == 1)?;
        title.expect("title", "")?;
        title.take::<&str>("updatedAt")?;
        require(title.take::<&str>("pad")?.bytes().all(|b| b == b' '))?;
        title.finish()?;
        let mut session = self.line("session")?;
        require(session.take::<u64>("version")? == 3)?;
        session.expect("id", id)?;
        session.take::<&str>("timestamp")?;
        let cwd: &str = session.take("cwd")?;
        session.finish()?;
        let mut change = self.entry("model_change")?;
        let model = change
            .take::<&str>("model")?
            .strip_prefix("cataly-local/")
            .ok_or(Fault::Denied)?;
        require(!change.take::<bool>("resolvedModelIsFallback")?)?;
        change.finish()?;
        let mut thinking = self.entry("thinking_level_change")?;
        thinking.take::<()>("thinkingLevel")?;
        thinking.take::<()>("configured")?;
        thinking.finish()?;
        Ok((cwd, model))
    }

    fn head(&self, mut head: Fields<'a>, model: &str, proof: HeadProof) -> Result<(), Fault> {
        head.expect("version", self.runtime.ok_or(Fault::Protocol)?)?;
        let key = format!("cataly-local\0{model}\0");
        require(head.take::<String>("modelKey")? == key)?;
        let [system, context]: [String; 2] = head.take("systemPrompt")?;
        check_text(&system)?;
        check_text(&context)?;
        require(
            system.starts_with("You are omp's trusted coding assistant.")
                && context.starts_with("<project-context>"),
        )?;
        head.take::<Fields>("parameterHashes")?.finish()?;
        let mut wire: Fields = head.take("wire")?;
        head.finish()?;
        require(wire.take::<String>("modelKey")? == key)?;
        wire.take::<[(); 0]>("tools")?;
        wire.take::<[(); 0]>("standby")?;
        wire.expect("dialect", "glm")?;
        require(!wire.take::<bool>("intentTracing")? && !wire.take::<bool>("pruned")?)?;
        wire.finish()?;
        match proof {
            HeadProof::Receipt => Ok(()),
            #[cfg(target_os = "linux")]
            HeadProof::Relay(expected) => {
                let expected = expected.ok_or(Fault::Protocol)?;
                let mut prompt = cataly_protocol::ReviewDigest::default();
                prompt.extend(system.as_bytes());
                prompt.extend(b"\n\n");
                require(prompt.extend(context.as_bytes()) == expected)
            }
        }
    }

    fn message(mut entry: Fields<'a>, role: &str) -> Result<(Fields<'a>, String, u64), Fault> {
        let mut message: Fields = entry.take("message")?;
        entry.finish()?;
        message.expect("role", role)?;
        let timestamp = message.take("timestamp")?;
        let [mut part]: [Fields; 1] = message.take("content")?;
        part.expect("type", "text")?;
        let text: String = part.take("text")?;
        check_text(&text)?;
        part.finish()?;
        Ok((message, text, timestamp))
    }

    fn pair(
        &mut self,
        conversation: Option<&str>,
        model: &str,
        bundle: [u8; 32],
        proof: HeadProof,
    ) -> Result<Pair<'a>, Fault> {
        // A verified archive can outlive an OMP upgrade. Only a new
        // activation after a complete exit may select a different runtime.
        if conversation.is_some() {
            self.runtime = None;
        }
        let entry = self.object()?;
        self.activation(entry)?;
        let mut data = self.custom("date-cwd-reminder")?;
        let turn: &str = data.take("turn")?;
        data.expect("conversation", conversation.unwrap_or(turn))?;
        data.expect("placement", "prefix")?;
        if conversation.is_none() {
            let first: &str = data.take("firstTurn")?;
            require(first.len() == 16 && first.bytes().all(|b| b.is_ascii_hexdigit()))?;
        }
        let reminder: String = data.take("reminder")?;
        data.finish()?;
        let cwd = reminder_workspace(&reminder).ok_or(Fault::Protocol)?;
        require(
            crate::project::valid_abs(cwd)
                && cwd.starts_with("/tmp/")
                && cwd.ends_with("/workspace")
                && cwd
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"/._-".contains(&b)),
        )?;
        // The first pair records exactly one head here. A later pair may
        // record at most one more in the same place, e.g. after OMP
        // regenerated its system prompt; every head passes the same checks.
        let mut next = self.object()?;
        let mut kind: &str = next.take("type")?;
        if conversation.is_none() || kind == "custom" {
            require(kind == "custom")?;
            let entry = self.link(next)?;
            self.head(Self::data(entry, "committed-head")?, model, proof)?;
            next = self.object()?;
            kind = next.take("type")?;
        }
        require(kind == "message")?;
        let entry = self.link(next)?;
        let (mut user, question, timestamp) = Self::message(entry, "user")?;
        require(turn == format!("user:{timestamp}:user"))?;
        user.expect("attribution", "user")?;
        user.finish()?;
        require(review_digest(question.as_bytes()) == bundle)?;
        let entry = self.entry("message")?;
        let (mut assistant, answer, _) = Self::message(entry, "assistant")?;
        assistant.expect("api", "openai-completions")?;
        assistant.expect("provider", "cataly-local")?;
        assistant.expect("model", model)?;
        assistant.expect("stopReason", "stop")?;
        telemetry(assistant)?;
        let mut exit = self.custom("session_exit")?;
        exit.expect("reason", "dispose")?;
        exit.expect("kind", "normal")?;
        exit.take::<&str>("recordedAt")?;
        exit.finish()?;
        Ok(Pair {
            texts: [question, answer],
            reminder,
            turn,
        })
    }
}

fn telemetry(mut message: Fields<'_>) -> Result<(), Fault> {
    if let Some(raw) = message.remove("responseId") {
        let id: &str = serde_json::from_str(raw.get()).map_err(|_| Fault::Protocol)?;
        require(id.len() <= 256 && !id.chars().any(char::is_control))?;
    }
    message.take::<f64>("duration")?;
    message.take::<f64>("ttft")?;
    message.take::<u64>("completedAt")?;
    let mut usage: Fields = message.take("usage")?;
    let mut cost: Fields = usage.take("cost")?;
    for key in ["input", "output", "cacheRead", "cacheWrite"] {
        usage.take::<u64>(key)?;
        require(cost.take::<f64>(key)? == 0.0)?;
    }
    usage.take::<u64>("totalTokens")?;
    usage.finish()?;
    require(cost.take::<f64>("total")? == 0.0)?;
    cost.finish()?;
    let mut context: Fields = message.take("contextSnapshot")?;
    context.take::<u64>("promptTokens")?;
    context.take::<u64>("nonMessageTokens")?;
    require(
        context.take::<u64>("toolSchemaTokens")? == 0
            && context.take::<u64>("compactionEpoch")? == 0,
    )?;
    context.finish()?;
    message.finish()
}

fn parse<'a>(
    bytes: &'a [u8],
    proof: &journal::Proof,
    expected_model: Option<&str>,
    mut retain_pair: impl FnMut([String; 2], String),
) -> Result<(&'a str, Vec<[u8; 8]>), Fault> {
    let count = proof.turns.len();
    if count > MAX_TURNS || bytes.len() > MAX_TOTAL {
        return Err(Fault::TooLarge);
    }
    let mut cursor = Cursor {
        rest: std::str::from_utf8(bytes).map_err(|_| Fault::Protocol)?,
        previous: &[],
        runtime: None,
        // Two setup entries, then up to six entries including a refreshed head.
        ids: Vec::with_capacity(2 + 6 * count),
    };
    let (workspace, model) = cursor.setup(&proof.id)?;
    if expected_model.is_some_and(|expected| expected != model) {
        return Err(Fault::Denied);
    }
    let mut conversation = None;
    let mut prefix = cataly_protocol::ReviewDigest::default();
    let mut offset = 0;
    for (index, turn) in proof.turns.iter().enumerate() {
        // Reopening relies on the receipt chain, not relay evidence: any
        // later head was bound to its relayed prompt before retention.
        let pair = cursor.pair(conversation, model, turn.bundle, HeadProof::Receipt)?;
        if index == 0 {
            require(reminder_workspace(&pair.reminder) == Some(workspace))?;
            conversation = Some(pair.turn);
        }
        retain_pair(pair.texts, pair.reminder);
        // The active file's hash was checked before parsing it. Every earlier
        // receipt must certify the exact prefix ending at its own normal exit.
        if index + 1 < count {
            let end = bytes.len() - cursor.rest.len();
            if prefix.extend(&bytes[offset..end]) != turn.digest {
                return Err(Fault::Changed);
            }
            offset = end;
        }
    }
    require(cursor.rest.is_empty())?;
    Ok((conversation.ok_or(Fault::Protocol)?, cursor.ids))
}
