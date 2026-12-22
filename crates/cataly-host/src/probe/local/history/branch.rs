use std::collections::HashMap;

use cataly_protocol::{
    BLOCK_PAGE, BranchTip, Coverage, Fault, MAX_BRANCH_NODES, PieceKind, Reply, valid_entry_id,
    valid_transcript_session,
};
use serde_json::value::RawValue;

use super::{
    Block, Entry, Excerpts, Identity, MAX_SOURCE, Piece, Proof, Source, Transcript, content,
    entries,
};

const MAX_BYTES: usize = cataly_protocol::MAX_DOCUMENT as usize;
const MAX_BLOCKS: usize = cataly_protocol::MAX_BLOCKS as usize;

struct Tip {
    leaf: [u8; 8],
    depth: u32,
    messages: u32,
}

pub(crate) struct Catalog {
    session: String,
    digest: [u8; 32],
    tips: Box<[Tip]>,
}

impl Catalog {
    pub fn digest(&self) -> [u8; 32] {
        self.digest
    }

    /// Heap bytes this catalog owns. Both buffers are exact-length.
    pub fn heap_bytes(&self) -> usize {
        self.session.capacity() + std::mem::size_of_val(&*self.tips)
    }

    /// Vouches for one of these tips. Each root or fork adds a tip that no
    /// later record can remove, so exactly one tip means a linear chain.
    pub fn tip(&self, leaf: &str) -> Option<Proof<'_>> {
        let tip = self.tips.iter().find(|tip| tip.leaf == leaf.as_bytes())?;
        Some(Proof {
            digest: &self.digest,
            leaf: &tip.leaf,
            unique: self.tips.len() == 1,
        })
    }

    pub fn page(&self, catalog: u64, first: u32) -> Result<Reply, Fault> {
        let page = self.tips.get(first as usize..).ok_or(Fault::InvalidPath)?;
        Ok(Reply::Branches {
            catalog,
            session: self.session.clone(),
            digest: self.digest,
            first,
            total: self.tips.len() as u32,
            entries: page
                .iter()
                .take(BLOCK_PAGE)
                .map(|tip| BranchTip {
                    leaf: String::from_utf8(tip.leaf.to_vec()).expect("validated ASCII id"),
                    depth: tip.depth,
                    messages: tip.messages,
                })
                .collect(),
        })
    }
}

fn records(
    bytes: &[u8],
) -> Result<
    (
        &str,
        impl DoubleEndedIterator<Item = Result<Entry<'_>, Fault>>,
    ),
    Fault,
> {
    let (session, records) = entries(bytes, MAX_SOURCE).map_err(|_| Fault::Protocol)?;
    if !valid_transcript_session(session) {
        return Err(Fault::Protocol);
    }
    Ok((
        session,
        records.map(|record| record.map_err(|_| Fault::Protocol)),
    ))
}

// Keep payloads dense and in file order. Only an eight-byte ID and a slot
// occupy each hash bucket, even while a large index is growing.
struct Topology<'a, T> {
    session: &'a str,
    slots: HashMap<[u8; 8], usize>,
    nodes: Vec<T>,
}

impl<T> Topology<'_, T> {
    fn get(&self, id: &str) -> Option<&T> {
        self.nodes.get(*self.slots.get(id.as_bytes())?)
    }
}

// Each parent must already exist, ruling out cycles and dangling links even
// on siblings. Catalogs update the parent's tip flag as children arrive.
fn topology<'a, T>(
    bytes: &'a [u8],
    mut visit: impl FnMut(Entry<'a>, Option<&mut T>) -> T,
) -> Result<Topology<'a, T>, Fault> {
    let (session, records) = records(bytes)?;
    let mut slots = HashMap::<[u8; 8], usize>::new();
    let mut nodes = Vec::new();
    for record in records {
        if nodes.len() == MAX_BRANCH_NODES {
            return Err(Fault::TooLarge);
        }
        let entry = record?;
        let id = entry.id;
        if !valid_entry_id(id) {
            return Err(Fault::Protocol);
        }
        let parent = match entry.parent {
            Some(parent) => {
                let slot = *slots.get(parent.as_bytes()).ok_or(Fault::Protocol)?;
                Some(&mut nodes[slot])
            }
            None => None,
        };
        let node = visit(entry, parent);
        let key = id.as_bytes().try_into().expect("validated id length");
        if slots.insert(key, nodes.len()).is_some() {
            return Err(Fault::Protocol);
        }
        nodes.push(node);
    }
    if nodes.is_empty() {
        return Err(Fault::Missing);
    }
    Ok(Topology {
        session,
        slots,
        nodes,
    })
}

pub(super) fn catalog(source: Source<'_>) -> Result<Catalog, Fault> {
    // Preserve file order and share prefix counts across forks. A parent
    // stops being a tip but later children can still inherit its counts.
    let Topology { session, nodes, .. } =
        topology(&source.bytes, |entry, parent: Option<&mut (Tip, bool)>| {
            let mut tip = Tip {
                leaf: entry.id.as_bytes().try_into().expect("validated id length"),
                depth: 1,
                messages: u32::from(entry.kind == "message"),
            };
            if let Some((base, is_tip)) = parent {
                *is_tip = false;
                tip.depth += base.depth;
                tip.messages += base.messages;
            }
            (tip, true)
        })?;
    Ok(Catalog {
        session: session.to_owned(),
        digest: source.digest,
        tips: nodes
            .into_iter()
            .filter_map(|(tip, is_tip)| is_tip.then_some(tip))
            .collect(),
    })
}

fn selected<T>(
    source: Source<'_>,
    append: impl FnMut(&str, Option<&RawValue>, &mut Vec<T>) -> Result<(), Fault>,
) -> Result<(Identity, Vec<T>), Fault> {
    let (session, leaf, unique_tip, items) = match (source.leaf, source.catalogued) {
        // The catalog of these exact bytes already validated every node and
        // vouched for this tip, so stream from the end without any index.
        (Some(leaf), Some(unique)) => {
            let (session, records) = records(&source.bytes)?;
            (session, leaf, unique, walk(leaf, records.rev(), append)?)
        }
        _ => {
            // Use the validation index itself for parent lookups. Only the
            // selected chain is visited again; no second copy in file order.
            let mut last = None;
            let mut linear = true;
            let index = topology(&source.bytes, |entry, _| {
                linear &= entry.parent == last;
                last = Some(entry.id);
                (entry.kind, entry.parent, entry.message)
            })?;
            // An explicit cursor may select an interior node, even on a linear chain.
            let leaf = source
                .leaf
                .or(last.filter(|_| linear))
                .ok_or(Fault::Protocol)?;
            let lookup = |id| {
                let &(kind, parent, message) = index.get(id)?;
                Some(Entry {
                    kind,
                    id,
                    parent,
                    message,
                })
            };
            let path = std::iter::successors(lookup(leaf), |entry| lookup(entry.parent?));
            let items = walk(leaf, path.map(Ok), append)?;
            (index.session, leaf, linear && Some(leaf) == last, items)
        }
    };
    let identity = Identity {
        session: session.to_owned(),
        leaf: leaf.to_owned(),
        digest: source.digest,
        unique_tip,
    };
    Ok((identity, items))
}

// Records arrive newest first. Parents precede children, so the selected
// path appears in order and the walk stops at its root. Only selected
// messages reach the decoder. None denotes an unrecognized entry kind; even
// a message-shaped payload on such an entry stays opaque.
fn walk<'a, T>(
    leaf: &'a str,
    mut records: impl Iterator<Item = Result<Entry<'a>, Fault>>,
    mut append: impl FnMut(&str, Option<&RawValue>, &mut Vec<T>) -> Result<(), Fault>,
) -> Result<Vec<T>, Fault> {
    let mut cursor = Some(leaf);
    let mut items = Vec::new();
    while let Some(id) = cursor {
        let entry = records.next().ok_or(Fault::Missing)??;
        if entry.id != id {
            continue;
        }
        cursor = entry.parent;
        let message = match entry.kind {
            "model_change" | "thinking_level_change" | "custom" | "session_info" | "label" => {
                if entry.message.is_some() {
                    return Err(Fault::Unsupported);
                }
                continue;
            }
            "message" => Some(entry.message.ok_or(Fault::Unsupported)?),
            _ => None,
        };
        // Walk leaf to root without collecting a second path. Reverse each
        // message's output now so the final reversal preserves part order.
        let start = items.len();
        append(id, message, &mut items)?;
        items[start..].reverse();
    }
    if items.is_empty() {
        return Err(Fault::NotText);
    }
    items.reverse();
    Ok(items)
}

pub(super) fn transcript(source: Source<'_>) -> Result<Transcript, Fault> {
    let mut remaining = MAX_BYTES;
    let (identity, blocks) = selected(source, |id, message, blocks| {
        let raw = message.ok_or(Fault::Unsupported)?;
        if blocks.len() == MAX_BLOCKS {
            return Err(Fault::TooLarge);
        }
        let block = block(id, raw, remaining)?;
        remaining -= block.text.len();
        blocks.push(block);
        Ok(())
    })?;
    Ok(Transcript { identity, blocks })
}

fn block(id: &str, raw: &RawValue, remaining: usize) -> Result<Block, Fault> {
    let mut user = false;
    let mut text = String::new();
    content::decode(raw, |kind, part| {
        if !kind.visible() {
            return Err(Fault::Unsupported);
        }
        if part.len() > remaining - text.len() {
            return Err(Fault::TooLarge);
        }
        if text.is_empty() {
            user = kind == PieceKind::User;
            text = part;
        } else {
            text.push_str(&part);
        }
        Ok(())
    })?;
    // Appending parts grows by doubling. Retained text keeps no spare.
    text.shrink_to_fit();
    Ok(Block {
        id: id.to_owned(),
        user,
        text,
    })
}

pub(super) fn excerpts(source: Source<'_>) -> Result<Excerpts, Fault> {
    let mut bytes = 0;
    let mut gaps = 0;
    let mut unknown = false;
    let (identity, mut pieces) = selected(source, |id, message, pieces| {
        let id = id.as_bytes().try_into().expect("validated id length");
        let mut emit = |kind: PieceKind, mut text: String| {
            if pieces.len() == MAX_BLOCKS || text.len() > MAX_BYTES - bytes {
                return Err(Fault::TooLarge);
            }
            // Only a stripped truncation notice leaves spare capacity.
            text.shrink_to_fit();
            bytes += text.len();
            gaps += u32::from(!kind.visible());
            unknown |= kind == PieceKind::Unknown;
            pieces.push(Piece { id, kind, text });
            Ok(())
        };
        match message {
            Some(raw) => content::decode(raw, emit),
            None => emit(PieceKind::Unknown, String::new()),
        }
    })?;
    // The piece table grew by doubling; keep only what the snapshot retains.
    pieces.shrink_to_fit();
    let coverage = if unknown {
        Coverage::Unknown
    } else if gaps != 0 {
        Coverage::Partial
    } else {
        Coverage::TextOnly
    };
    Ok(Excerpts {
        identity,
        coverage,
        gaps,
        bytes: bytes as u64,
        pieces,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn source(records: &str) -> Source<'static> {
        let bytes = format!(
            "{{\"type\":\"title\",\"v\":1}}\n{{\"type\":\"session\",\"version\":3,\"id\":\"s-1\"}}\n{records}"
        )
        .into_bytes();
        Source {
            digest: cataly_protocol::review_digest(&bytes),
            bytes,
            leaf: None,
            catalogued: None,
        }
    }

    fn select<'a>(records: &str, leaf: &'a str) -> Source<'a> {
        Source {
            leaf: Some(leaf),
            ..source(records)
        }
    }

    #[derive(Clone, Copy)]
    enum Kind {
        User,
        Assistant,
        Metadata,
        Payload,
        Future,
        Malformed,
    }

    fn hex(index: usize) -> String {
        format!("{:08x}", index + 1)
    }

    /// A deterministic forest of up to six nodes: new roots, forks and chains
    /// all occur, each node carrying one of every selectable entry shape.
    fn forest(seed: u64) -> (String, Vec<(Option<usize>, Kind)>) {
        use std::fmt::Write;

        let mut state = seed.wrapping_mul(0x9e37_79b9_7f4a_7c15) | 1;
        let mut next = |bound: usize| {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            (state % bound as u64) as usize
        };
        let len = 1 + next(6);
        let mut records = String::new();
        let mut nodes = Vec::with_capacity(len);
        for index in 0..len {
            let parent = if index > 0 && next(4) != 0 {
                Some(next(index))
            } else {
                None
            };
            let kind = [
                Kind::User,
                Kind::User,
                Kind::User,
                Kind::Assistant,
                Kind::Assistant,
                Kind::Metadata,
                Kind::Future,
                Kind::Payload,
                Kind::Malformed,
            ][next(9)];
            // Off-path payloads must stay unread: secrets, metadata payloads
            // and malformed messages only fault when selected.
            let body = match kind {
                Kind::User => {
                    format!(r#""type":"message","message":{{"role":"user","content":"u{index}"}}"#)
                }
                Kind::Assistant => format!(
                    r#""type":"message","message":{{"role":"assistant","content":[{{"type":"text","text":"a{index}"}},{{"type":"text","text":"b{index}"}}]}}"#
                ),
                Kind::Metadata => r#""type":"custom""#.to_owned(),
                Kind::Payload => {
                    r#""type":"label","message":{"role":"user","content":"secret"}"#.to_owned()
                }
                Kind::Future => {
                    r#""type":"future","message":{"role":"user","content":"secret"}"#.to_owned()
                }
                Kind::Malformed => r#""type":"message","message":false"#.to_owned(),
            };
            let parent_id = parent.map_or_else(|| "null".to_owned(), |p| format!("\"{}\"", hex(p)));
            writeln!(
                records,
                r#"{{"id":"{}","parentId":{parent_id},{body}}}"#,
                hex(index)
            )
            .unwrap();
            nodes.push((parent, kind));
        }
        (records, nodes)
    }

    type Text = (String, String, bool, [u8; 32], Vec<(String, bool, String)>);
    type View = (
        String,
        bool,
        Coverage,
        u32,
        u64,
        Vec<([u8; 8], PieceKind, String)>,
    );

    fn text(result: Result<Transcript, Fault>) -> Result<Text, Fault> {
        result.map(|t| {
            let blocks = t.blocks.into_iter().map(|b| (b.id, b.user, b.text));
            let id = t.identity;
            (
                id.session,
                id.leaf,
                id.unique_tip,
                id.digest,
                blocks.collect(),
            )
        })
    }

    fn view(result: Result<Excerpts, Fault>) -> Result<View, Fault> {
        result.map(|v| {
            assert_eq!(v.identity.session, "s-1");
            let pieces = v.pieces.into_iter().map(|p| (p.id, p.kind, p.text));
            let (leaf, unique) = (v.identity.leaf, v.identity.unique_tip);
            (leaf, unique, v.coverage, v.gaps, v.bytes, pieces.collect())
        })
    }

    /// The oracle: only the root-to-leaf path exists, and the walk meets its
    /// faults leaf first.
    fn expected(
        nodes: &[(Option<usize>, Kind)],
        leaf: usize,
        unique: bool,
        digest: [u8; 32],
    ) -> (Result<Text, Fault>, Result<View, Fault>) {
        let mut path = vec![leaf];
        while let Some(parent) = nodes[*path.last().unwrap()].0 {
            path.push(parent);
        }
        let fault = |transcript: bool| {
            path.iter().find_map(|&i| match nodes[i].1 {
                Kind::Payload => Some(Fault::Unsupported),
                Kind::Malformed => Some(Fault::Protocol),
                Kind::Future if transcript => Some(Fault::Unsupported),
                _ => None,
            })
        };
        let (text_fault, view_fault) = (fault(true), fault(false));
        path.reverse();
        let (mut blocks, mut pieces, mut gaps) = (Vec::new(), Vec::new(), 0);
        for &i in &path {
            let id = hex(i);
            let raw: [u8; 8] = id.as_bytes().try_into().unwrap();
            match nodes[i].1 {
                Kind::User => {
                    blocks.push((id, true, format!("u{i}")));
                    pieces.push((raw, PieceKind::User, format!("u{i}")));
                }
                Kind::Assistant => {
                    blocks.push((id, false, format!("a{i}b{i}")));
                    pieces.push((raw, PieceKind::Assistant, format!("a{i}")));
                    pieces.push((raw, PieceKind::Assistant, format!("b{i}")));
                }
                Kind::Future => {
                    gaps += 1;
                    pieces.push((raw, PieceKind::Unknown, String::new()));
                }
                _ => {}
            }
        }
        let leaf = hex(leaf);
        let text = match text_fault {
            Some(fault) => Err(fault),
            None if blocks.is_empty() => Err(Fault::NotText),
            None => Ok(("s-1".to_owned(), leaf.clone(), unique, digest, blocks)),
        };
        let coverage = if gaps == 0 {
            Coverage::TextOnly
        } else {
            Coverage::Unknown
        };
        let bytes: u64 = pieces.iter().map(|p| p.2.len() as u64).sum();
        let view = match view_fault {
            Some(fault) => Err(fault),
            None if pieces.is_empty() => Err(Fault::NotText),
            None => Ok((leaf, unique, coverage, gaps, bytes, pieces)),
        };
        (text, view)
    }

    #[test]
    fn generated_forests_select_the_same_path_validated_or_proven() {
        let (mut linear, mut rooted, mut forked) = (0, 0, 0);
        for seed in 0..512 {
            let (records, nodes) = forest(seed);
            let digest = source(&records).digest();
            let catalog = source(&records).catalog().unwrap();
            let tips: Vec<usize> = (0..nodes.len())
                .filter(|&i| nodes.iter().all(|&(parent, _)| parent != Some(i)))
                .collect();
            let roots = nodes.iter().filter(|node| node.0.is_none()).count();
            linear += usize::from(tips.len() == 1);
            rooted += usize::from(roots > 1);
            forked += usize::from(tips.len() > roots);
            let Reply::Branches { entries, .. } = catalog.page(0, 0).unwrap() else {
                panic!("expected tips");
            };
            let listed: Vec<_> = entries.into_iter().map(|tip| tip.leaf).collect();
            assert_eq!(listed, tips.iter().map(|&i| hex(i)).collect::<Vec<_>>());
            let changed =
                format!("{records}{{\"type\":\"custom\",\"id\":\"ffffffff\",\"parentId\":null}}\n");
            let first = catalog.tip(&hex(tips[0])).unwrap();

            for index in 0..nodes.len() {
                let leaf = hex(index);
                let unique = tips == [index];
                let (want_text, want_view) = expected(&nodes, index, unique, digest);
                assert_eq!(text(select(&records, &leaf).parse()), want_text);
                assert_eq!(view(select(&records, &leaf).excerpts()), want_view);

                // Another tip's proof never vouches for this selection.
                let unproven = || select(&records, &leaf).proven(first).unwrap();
                assert_eq!(text(unproven().parse()), want_text);
                assert_eq!(view(unproven().excerpts()), want_view);

                let Some(proof) = catalog.tip(&leaf) else {
                    assert!(!tips.contains(&index));
                    continue;
                };
                assert!(matches!(
                    select(&changed, &leaf).proven(proof),
                    Err(Fault::Changed)
                ));
                let proven = || select(&records, &leaf).proven(proof).unwrap();
                assert_eq!(text(proven().parse()), want_text);
                assert_eq!(view(proven().excerpts()), want_view);
            }

            // Only a linear chain has an implicit tip, and it is the last node.
            let implicit = (
                text(source(&records).parse()),
                view(source(&records).excerpts()),
            );
            if let [tip] = tips[..] {
                assert_eq!(implicit, expected(&nodes, tip, true, digest));
            } else {
                assert_eq!(implicit, (Err(Fault::Protocol), Err(Fault::Protocol)));
            }
            let unknown = || select(&records, "ffffffff");
            assert!(catalog.tip("ffffffff").is_none());
            assert_eq!(text(unknown().parse()), Err(Fault::Missing));
            assert_eq!(view(unknown().excerpts()), Err(Fault::Missing));
        }
        assert!(linear > 0 && rooted > 0 && forked > 0);
    }

    #[test]
    fn tips_in_file_order_inherit_counts_without_decoding_siblings() {
        let records = r#"{"type":"message","id":"00000001","parentId":null,"message":{"role":"user","content":"one"}}
{"type":"message","id":"00000002","parentId":"00000001","message":false}
{"type":"custom","id":"ffffffff","parentId":"00000001"}
{"type":"unknown","id":"00000003","parentId":"00000002"}
{"type":"label","id":"00000004","parentId":null}
"#;
        let catalog = source(records).catalog().unwrap();
        assert!(catalog.tip("00000001").is_none());
        assert!(catalog.tip("00000002").is_none());
        assert!(catalog.tip("ffffffff").is_some());
        assert!(catalog.tip("FFFFFFFF").is_none());
        let Reply::Branches { entries, total, .. } = catalog.page(7, 0).unwrap() else {
            panic!("expected tips");
        };
        assert_eq!(total, 3);
        let [a, b, c] = entries.as_slice() else {
            panic!("expected three tips");
        };
        assert_eq!((a.leaf.as_str(), a.depth, a.messages), ("ffffffff", 2, 1));
        assert_eq!((b.leaf.as_str(), b.depth, b.messages), ("00000003", 3, 2));
        assert_eq!((c.leaf.as_str(), c.depth, c.messages), ("00000004", 1, 0));
        assert!(
            matches!(catalog.page(7, total), Ok(Reply::Branches { entries, .. }) if entries.is_empty())
        );
        assert!(matches!(
            catalog.page(7, total + 1),
            Err(Fault::InvalidPath)
        ));

        let mut selected = source(records);
        selected.leaf = Some("ffffffff");
        assert_eq!(selected.parse().unwrap().blocks[0].text, "one");
        let mut unsupported = source(records);
        unsupported.leaf = Some("00000003");
        assert!(matches!(unsupported.parse(), Err(Fault::Unsupported)));
    }

    #[test]
    fn rejects_forward_links_duplicates_and_invalid_ids_even_off_path() {
        for records in [
            r#"{"type":"custom","id":"00000002","parentId":"00000003"}
{"type":"custom","id":"00000003","parentId":null}
"#,
            "{\"type\":\"custom\",\"id\":\"00000001\",\"parentId\":null}\n",
            "{\"type\":\"custom\",\"id\":\"0000000A\",\"parentId\":null}\n",
            "{\"type\":\"custom\",\"id\":\"0000000\",\"parentId\":null}\n",
        ] {
            let records = format!(
                "{{\"type\":\"message\",\"id\":\"00000001\",\"parentId\":null,\"message\":{{\"role\":\"user\",\"content\":\"ok\"}}}}\n{records}"
            );
            assert!(matches!(source(&records).catalog(), Err(Fault::Protocol)));
            let mut selected = source(&records);
            selected.leaf = Some("00000001");
            assert!(matches!(selected.parse(), Err(Fault::Protocol)));
            let mut excerpts = source(&records);
            excerpts.leaf = Some("00000001");
            assert!(matches!(excerpts.excerpts(), Err(Fault::Protocol)));
        }
    }

    #[test]
    fn full_depth_counts_do_not_wrap_and_extra_nodes_fail_closed() {
        use std::fmt::Write;

        let mut records =
            String::from("{\"type\":\"message\",\"id\":\"00000000\",\"parentId\":null}\n");
        for id in 1..MAX_BRANCH_NODES {
            writeln!(
                records,
                r#"{{"type":"message","id":"{id:08x}","parentId":"{:08x}"}}"#,
                id - 1
            )
            .unwrap();
        }
        let catalog = source(&records).catalog().unwrap();
        let Reply::Branches { entries, .. } = catalog.page(1, 0).unwrap() else {
            panic!("expected tips");
        };
        let [tip] = entries.as_slice() else {
            panic!("expected a single tip");
        };
        assert_eq!(tip.depth, MAX_BRANCH_NODES as u32);
        assert_eq!(tip.messages, tip.depth);

        records.push_str("{\"type\":\"custom\",\"id\":\"ffffffff\",\"parentId\":null}\n");
        assert!(matches!(source(&records).parse(), Err(Fault::TooLarge)));
    }

    #[test]
    fn excerpts_preserve_selected_part_order_and_keep_unknown_entries_opaque() {
        let records = r#"{"type":"message","id":"00000001","parentId":null,"message":{"role":"user","content":"한"}}
{"type":"message","id":"00000002","parentId":"00000001","message":{"role":"assistant","content":[{"type":"text","text":"a"},{"type":"thinking","thinking":"secret"},{"type":"text","text":"b"}]}}
{"type":"label","id":"00000003","parentId":"00000002"}
{"type":"future","id":"00000004","parentId":"00000003","message":{"role":"user","content":"secret"}}
{"type":"message","id":"00000005","parentId":"00000001"}
"#;
        assert!(matches!(source(records).excerpts(), Err(Fault::Protocol)));
        let select = |leaf: &'static str| {
            let mut input = source(records);
            input.leaf = Some(leaf);
            input
        };
        assert!(matches!(
            select("00000002").parse(),
            Err(Fault::Unsupported)
        ));
        assert!(matches!(
            select("00000005").excerpts(),
            Err(Fault::Unsupported)
        ));
        let partial = select("00000003").excerpts().unwrap();
        assert_eq!(partial.identity.leaf, "00000003");
        assert_eq!(partial.coverage, Coverage::Partial);
        assert_eq!(partial.gaps, 1);

        let input = select("00000004");
        let digest = input.digest();
        let view = input.excerpts().unwrap();
        assert_eq!(view.identity.digest, digest);
        assert_eq!(view.identity.leaf, "00000004");
        assert_eq!(view.coverage, Coverage::Unknown);
        assert_eq!(view.gaps, 2);
        assert_eq!(view.bytes, 5);
        let [user, a, gap, b, unknown] = view.pieces.as_slice() else {
            panic!("expected selected pieces only");
        };
        assert_eq!(user.id, *b"00000001");
        assert_eq!((user.kind, user.text.as_str()), (PieceKind::User, "한"));
        for part in [a, gap, b] {
            assert_eq!(part.id, *b"00000002");
        }
        assert_eq!((a.kind, a.text.as_str()), (PieceKind::Assistant, "a"));
        assert_eq!((gap.kind, gap.text.as_str()), (PieceKind::Thinking, ""));
        assert_eq!((b.kind, b.text.as_str()), (PieceKind::Assistant, "b"));
        assert_eq!(unknown.id, *b"00000004");
        assert_eq!(
            (unknown.kind, unknown.text.as_str()),
            (PieceKind::Unknown, "")
        );
    }

    #[test]
    fn excerpt_limit_counts_individual_parts_and_gaps() {
        let mut records = String::from(
            r#"{"type":"message","id":"00000001","parentId":null,"message":{"role":"assistant","content":["#,
        );
        for _ in 1..MAX_BLOCKS {
            records.push_str(r#"{"type":"text","text":"x"},"#);
        }
        records.push_str("{\"type\":\"text\",\"text\":\"y\"}]}}\n");
        let view = source(&records).excerpts().unwrap();
        assert_eq!(view.coverage, Coverage::TextOnly);
        assert_eq!(view.pieces.len(), MAX_BLOCKS);
        assert_eq!(view.bytes, MAX_BLOCKS as u64);

        records.push_str("{\"type\":\"future\",\"id\":\"00000002\",\"parentId\":\"00000001\"}\n");
        assert!(matches!(source(&records).excerpts(), Err(Fault::TooLarge)));
    }

    #[test]
    fn excerpt_byte_limit_is_shared_across_messages_after_unescaping() {
        let mut records = String::with_capacity(MAX_BYTES + 512);
        records.push_str(
            r#"{"type":"message","id":"00000001","parentId":null,"message":{"role":"user","content":"\ud55c"}}
{"type":"message","id":"00000002","parentId":"00000001","message":{"role":"user","content":""#,
        );
        records.extend(std::iter::repeat_n('x', MAX_BYTES - "한".len()));
        records.push_str("\"}}\n");
        assert_eq!(source(&records).excerpts().unwrap().bytes, MAX_BYTES as u64);

        records.push_str(
            r#"{"type":"message","id":"00000003","parentId":"00000002","message":{"role":"user","content":"!"}}
"#,
        );
        assert!(matches!(source(&records).excerpts(), Err(Fault::TooLarge)));
    }

    #[test]
    fn all_gap_excerpts_are_distinct_from_metadata_only() {
        let records = "{\"type\":\"future\",\"id\":\"00000001\",\"parentId\":null}\n";
        let view = source(records).excerpts().unwrap();
        assert_eq!(view.coverage, Coverage::Unknown);
        assert_eq!(view.gaps, 1);
        assert_eq!(view.bytes, 0);
        assert!(matches!(source(records).parse(), Err(Fault::Unsupported)));
        let metadata = "{\"type\":\"custom\",\"id\":\"00000001\",\"parentId\":null}\n";
        assert!(matches!(source(metadata).excerpts(), Err(Fault::NotText)));
    }

    #[test]
    fn charges_decoded_utf8_across_parts_and_plain_user_text() {
        for message in [
            r#"{"role":"user","content":"\ud55c\r\n"}"#,
            r#"{"role":"assistant","content":[{"type":"text","text":"한"},{"type":"text","text":"\r\n"}]}"#,
        ] {
            let raw: &RawValue = serde_json::from_str(message).unwrap();
            assert_eq!(block("00000001", raw, 5).unwrap().text, "한\r\n");
            assert!(matches!(block("00000001", raw, 4), Err(Fault::TooLarge)));
        }
    }
}
