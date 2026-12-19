//! Stateless, bounded pagination of UTF-8 text files on whole-line boundaries.

use std::fs::File;
use std::os::unix::fs::FileExt;

use cataly_protocol::{Fault, MAX_TEXT};

const MAX: u64 = MAX_TEXT as u64;
const LINE: usize = 4096;
const STRIDE: u64 = MAX - LINE as u64 - 2;

/// Bytes compared per read against an unchanged-size baseline.
const CHUNK: usize = 32 * 1024;

/// `p` is a boundary if it follows LF, or follows a CR that is not part of CRLF.
fn is_boundary(b: &[u8], p: usize) -> bool {
    b[p - 1] == b'\n' || (b[p - 1] == b'\r' && b[p] != b'\n')
}

/// Validates whole lines; returns page end (relative), stopping at the first
/// boundary `>= stop` when given, otherwise consuming through EOF.
pub(super) fn scan(b: &[u8], stop: Option<usize>) -> Result<usize, Fault> {
    let (mut i, mut line) = (0, 0);
    while i < b.len() {
        match b[i] {
            0 => return Err(Fault::NotText),
            c @ (b'\r' | b'\n') => {
                if i - line > LINE {
                    return Err(Fault::TooLarge);
                }
                i += 1;
                if c == b'\r' {
                    match b.get(i) {
                        Some(b'\n') => i += 1,
                        None if stop.is_some() => return Err(Fault::TooLarge),
                        _ => {}
                    }
                }
                line = i;
                if stop.is_some_and(|s| i >= s) {
                    return Ok(i);
                }
            }
            _ => i += 1,
        }
    }
    if stop.is_some() || b.len() - line > LINE {
        return Err(Fault::TooLarge);
    }
    Ok(b.len())
}

fn last_page(total: u64) -> u64 {
    total.saturating_sub(MAX).div_ceil(STRIDE)
}

/// Absolute start of page `index <= last`: the first boundary at or after
/// `index * STRIDE`, found in a bounded head peek.
fn start(file: &File, index: u64) -> Result<u64, Fault> {
    if index == 0 {
        return Ok(0);
    }
    let nominal = index * STRIDE;
    // Page index-1 was not last, so total - nominal > LINE + 2: the head
    // peek [nominal-1, nominal+LINE+2] lies entirely inside the file.
    let mut head = [0; LINE + 3];
    file.read_exact_at(&mut head, nominal - 1)
        .map_err(|_| Fault::Changed)?;
    let p = (1..head.len())
        .find(|&p| is_boundary(&head, p))
        .ok_or(Fault::TooLarge)?;
    Ok(nominal - 1 + p as u64)
}

/// Returns `(absolute offset, text)` of page `index`.
pub(super) fn read(file: &File, total: u64, index: u64) -> Result<(u64, String), Fault> {
    let last = last_page(total);
    if index > last {
        return Err(Fault::InvalidPath);
    }
    body(file, total, last, index, start(file, index)?)
}

/// Returns `(index, absolute offset, text)` of the canonical page holding
/// byte `at`, reading at most two head peeks and that one page.
pub(super) fn seek(file: &File, total: u64, at: u64) -> Result<(u64, u64, String), Fault> {
    if at >= total {
        return Err(Fault::InvalidPath);
    }
    // Page k starts within LINE + 2 bytes after k * STRIDE < (k+1) * STRIDE,
    // so `at` lies on page k = at / STRIDE (the last page absorbs the tail)
    // unless it precedes that start, which puts it on page k - 1. Never start
    // at a boundary near `at`: the suffix of an overlong line is not a page.
    let last = last_page(total);
    let mut index = (at / STRIDE).min(last);
    let mut first = start(file, index)?;
    if at < first {
        index -= 1;
        first = start(file, index)?;
    }
    body(file, total, last, index, first).map(|(offset, text)| (index, offset, text))
}

/// Returns the whole file as validated lines, rejecting `total > limit`
/// before allocating.
pub(super) fn whole(file: &File, total: u64, limit: usize) -> Result<String, Fault> {
    if total > limit as u64 {
        return Err(Fault::TooLarge);
    }
    lines(file, 0, total, None)
}

/// Like `whole`, but `None` when the file is byte-equal to `same`, itself
/// validated whole lines. An equal-size file is compared chunk by chunk on
/// the stack and allocated only at its first difference: the equal prefix
/// comes from `same`, the rest is read once, and all of it is validated.
pub(super) fn whole_if_changed(
    file: &File,
    total: u64,
    limit: usize,
    same: &[u8],
) -> Result<Option<String>, Fault> {
    if total != same.len() as u64 {
        return whole(file, total, limit).map(Some);
    }
    let mut scratch = [0; CHUNK];
    let Some(at) = first_changed_chunk(file, same, &mut scratch)? else {
        return Ok(None);
    };
    let end = (at + CHUNK).min(same.len());
    let mut buf = Vec::with_capacity(same.len());
    buf.extend_from_slice(&same[..at]);
    buf.extend_from_slice(&scratch[..end - at]);
    buf.resize(same.len(), 0);
    file.read_exact_at(&mut buf[end..], end as u64)
        .map_err(|_| Fault::Changed)?;
    validated(buf, None).map(Some)
}

// Callers pin the file and check its length and identity before and after
// the read. Verification needs no new string, even for a late mismatch.
pub(crate) fn verify_bytes(file: &File, expected: &[u8]) -> Result<(), Fault> {
    match first_changed_chunk(file, expected, &mut [0; CHUNK])? {
        Some(_) => Err(Fault::Changed),
        None => Ok(()),
    }
}

// Keep the first differing block in scratch for callers capturing a new version.
fn first_changed_chunk(
    file: &File,
    expected: &[u8],
    scratch: &mut [u8; CHUNK],
) -> Result<Option<usize>, Fault> {
    for (i, part) in expected.chunks(CHUNK).enumerate() {
        let at = i * CHUNK;
        let read = &mut scratch[..part.len()];
        file.read_exact_at(read, at as u64)
            .map_err(|_| Fault::Changed)?;
        if read != part {
            return Ok(Some(at));
        }
    }
    Ok(None)
}

/// Reads and validates page `index` from its resolved `start`.
fn body(
    file: &File,
    total: u64,
    last: u64,
    index: u64,
    start: u64,
) -> Result<(u64, String), Fault> {
    let nominal = index * STRIDE;
    let is_last = index == last;
    let cap = if is_last {
        total
    } else {
        (nominal + STRIDE + LINE as u64 + 2).min(total)
    };
    // A page buffer holds at most MAX_TEXT bytes.
    lines(
        file,
        start,
        cap,
        (!is_last).then(|| (nominal + STRIDE - start) as usize),
    )
    .map(|text| (start, text))
}

/// Reads `[start, end)` and keeps its UTF-8 whole lines through the first
/// boundary at or after relative `stop`, or through EOF.
fn lines(file: &File, start: u64, end: u64, stop: Option<usize>) -> Result<String, Fault> {
    let mut buf = vec![0; (end - start) as usize];
    file.read_exact_at(&mut buf, start)
        .map_err(|_| Fault::Changed)?;
    validated(buf, stop)
}

/// Keeps the UTF-8 whole lines of `buf` through the first boundary at or
/// after relative `stop`, or through its end.
fn validated(mut buf: Vec<u8>, stop: Option<usize>) -> Result<String, Fault> {
    let end = scan(&buf, stop)?;
    buf.truncate(end);
    String::from_utf8(buf).map_err(|_| Fault::NotText)
}

#[cfg(test)]
mod tests {
    use super::*;
    use cataly_protocol::MAX_COMPARE_FILE;
    use std::io::Write;

    fn file(bytes: &[u8]) -> File {
        let mut f = tempfile::tempfile().unwrap();
        f.write_all(bytes).unwrap();
        f
    }

    /// Bytes of `b` seek to the sequential page holding them: the first,
    /// middle and final byte of each page, and every byte near a page start
    /// or a nominal seam (including the clamped tail past the last seam).
    fn seeks_match(b: &[u8], ps: &[(u64, String)]) {
        let f = file(b);
        let total = b.len() as u64;
        let mut ats = Vec::new();
        let near = |p: u64| p.saturating_sub(3)..(p + 4).min(total);
        for (o, t) in ps {
            let len = t.len() as u64;
            ats.extend([o + len / 2, o + len - 1]);
            ats.extend(near(*o));
        }
        for k in 1..=total / STRIDE {
            ats.extend(near(k * STRIDE));
        }
        for at in ats {
            let i = ps.partition_point(|(o, _)| *o <= at) - 1;
            let (index, offset, text) = seek(&f, total, at).unwrap();
            assert_eq!((index, offset), (i as u64, ps[i].0), "byte {at}");
            assert_eq!(text, ps[i].1, "byte {at}");
        }
        for at in [total, total + 1, u64::MAX] {
            assert!(matches!(seek(&f, total, at), Err(Fault::InvalidPath)));
        }
    }

    /// Appends whole lines of Hangul with CRLF, LF and lone CR endings so that
    /// `b` ends with LF exactly at `end`.
    fn lines_to(b: &mut Vec<u8>, end: usize) {
        let mut n = 0;
        while end - b.len() > 2100 {
            n += 1;
            b.extend("가".repeat(n * 37 % 600 + 1).as_bytes());
            b.extend(["\r\n", "\n", "\r"][n % 3].as_bytes());
        }
        b.resize(end - 1, b'a');
        b.push(b'\n');
    }

    /// Page 1 starts after CRLF split by its seam; a 3000 B Hangul line has a
    /// character straddling page 2's seam; the last page is wider than STRIDE.
    fn seams() -> Vec<u8> {
        let mut b = Vec::new();
        lines_to(&mut b, STRIDE as usize - 1);
        b.extend(b"\r\n");
        lines_to(&mut b, 2 * STRIDE as usize - 1000);
        b.extend("가".repeat(1000).as_bytes());
        b.extend(b"\r\n");
        lines_to(&mut b, MAX_TEXT + 2 * STRIDE as usize);
        b
    }

    #[test]
    fn seek_matches_sequential_pages_at_every_seam() {
        let b = seams();
        let ps = pages(&b).unwrap();
        assert_eq!(ps.len(), 3);
        assert_eq!(ps[1].0, STRIDE + 1);
        assert!(ps[2].0 < 2 * STRIDE + 3000 && ps[2].1.len() as u64 > STRIDE);
        seeks_match(&b, &ps);
        let small = "가\r\n".repeat(10);
        seeks_match(small.as_bytes(), &pages(small.as_bytes()).unwrap());
        assert!(matches!(seek(&file(b""), 0, 0), Err(Fault::InvalidPath)));
    }

    #[test]
    fn seek_reaches_valid_pages_around_a_bad_one() {
        let mut b = seams();
        let good = pages(&b).unwrap();
        b[(STRIDE + STRIDE / 2) as usize] = 0;
        let f = file(&b);
        let total = b.len() as u64;
        for (i, (o, t)) in good.iter().enumerate() {
            let len = t.len() as u64;
            for at in [*o, o + len / 2, o + len - 1] {
                let got = seek(&f, total, at);
                if i == 1 {
                    assert!(matches!(got, Err(Fault::NotText)));
                } else {
                    assert_eq!(got.unwrap(), (i as u64, *o, t.clone()));
                }
            }
        }
    }

    #[test]
    fn seek_never_starts_inside_an_overlong_line() {
        // A 5000 B line ends 100 B after page 1's seam: page 0 is invalid,
        // but no byte of it may yield a page starting at a nearer boundary.
        let mut b = Vec::new();
        lines_to(&mut b, STRIDE as usize - 4900);
        b.resize(STRIDE as usize + 100, b'x');
        b.push(b'\n');
        lines_to(&mut b, MAX_TEXT + STRIDE as usize);
        let f = file(&b);
        let total = b.len() as u64;
        for at in [0, STRIDE - 10, STRIDE, STRIDE + 50, STRIDE + 100] {
            assert!(matches!(seek(&f, total, at), Err(Fault::TooLarge)), "{at}");
        }
        let page = read(&f, total, 1).unwrap();
        assert_eq!(page.0, STRIDE + 101);
        for at in [STRIDE + 101, total - 1] {
            assert_eq!(seek(&f, total, at).unwrap(), (1, page.0, page.1.clone()));
        }
    }

    fn pages(b: &[u8]) -> Result<Vec<(u64, String)>, Fault> {
        let f = file(b);
        let mut out = Vec::new();
        for i in 0u64.. {
            match read(&f, b.len() as u64, i) {
                Ok(p) => out.push(p),
                Err(Fault::InvalidPath) if i > 0 => return Ok(out),
                Err(e) => return Err(e),
            }
        }
        unreachable!()
    }

    #[test]
    fn empty_and_single_page() {
        assert_eq!(pages(b"").unwrap(), [(0, String::new())]);
        assert!(matches!(read(&file(b"x"), 1, 1), Err(Fault::InvalidPath)));
        let s = "a\r\nb\rc\n\té  \r";
        assert_eq!(pages(s.as_bytes()).unwrap(), [(0, s.to_owned())]);
    }

    #[test]
    fn whole_checks_limit_before_reading_and_validates_every_line() {
        let s = "가\r\nb\rc\n".repeat(MAX_TEXT / 4) + "끝";
        let total = s.len() as u64;
        assert!(total > MAX);
        let f = file(s.as_bytes());
        assert_eq!(whole(&f, total, s.len()).unwrap(), s);
        // A short (truncated) file cannot satisfy a larger stated size.
        assert!(matches!(
            whole(&f, total + 1, s.len() + 1),
            Err(Fault::Changed)
        ));
        assert!(matches!(
            whole(&f, total, s.len() - 1),
            Err(Fault::TooLarge)
        ));
        let mut b = s.clone().into_bytes();
        let last = b.len() - 1;
        b[last] = 0;
        assert!(matches!(
            whole(&file(&b), total, b.len()),
            Err(Fault::NotText)
        ));
        let mut long = s.into_bytes();
        long.extend([b'x'; LINE + 1]);
        let n = long.len();
        assert!(matches!(
            whole(&file(&long), n as u64, n),
            Err(Fault::TooLarge)
        ));
    }

    /// `whole_if_changed` of `now` (at its own size) against `base`.
    fn changed(base: &[u8], now: &[u8]) -> Result<Option<String>, Fault> {
        whole_if_changed(&file(now), now.len() as u64, MAX_COMPARE_FILE, base)
    }

    #[test]
    fn equal_size_files_compare_without_text_at_every_seam() {
        for n in [0, 1, CHUNK - 1, CHUNK, CHUNK + 1, MAX_COMPARE_FILE] {
            let mut b = Vec::new();
            if n > 0 {
                lines_to(&mut b, n);
            }
            assert_eq!(b.len(), n);
            assert_eq!(changed(&b, &b), Ok(None), "{n}");
            assert_eq!(verify_bytes(&file(&b), &b), Ok(()), "{n}");
        }
        // ASCII lines ending in a short final chunk; each edit stays valid.
        let b = ("a".repeat(63) + "\n")
            .repeat(3 * CHUNK / 64 + 5)
            .into_bytes();
        let n = b.len();
        for at in [
            vec![0],
            vec![CHUNK - 1],
            vec![CHUNK],
            vec![CHUNK - 1, CHUNK],
            vec![2 * CHUNK],
            vec![3 * CHUNK],
            vec![n - 1],
            vec![0, n - 1],
        ] {
            let mut now = b.clone();
            for &p in &at {
                now[p] ^= 0x20;
            }
            let text = String::from_utf8(now.clone()).unwrap();
            assert_eq!(changed(&b, &now), Ok(Some(text)), "{at:?}");
            assert_eq!(verify_bytes(&file(&now), &b), Err(Fault::Changed), "{at:?}");
        }
        // Other sizes take the bounded whole read.
        let mut longer = b.clone();
        longer.push(b'z');
        let text = String::from_utf8(longer.clone()).unwrap();
        assert_eq!(changed(&b, &longer), Ok(Some(text)));
        let f = file(&longer);
        let over = whole_if_changed(&f, n as u64 + 1, n, &b);
        assert_eq!(over, Err(Fault::TooLarge));
        // A file shorter than its stated equal size cannot match.
        let short = whole_if_changed(&file(&b[..n - 1]), n as u64, n, &b);
        assert_eq!(short, Err(Fault::Changed));
        assert_eq!(verify_bytes(&file(&b[..n - 1]), &b), Err(Fault::Changed));
    }

    #[test]
    fn equal_size_changes_are_validated_across_the_chunk_seam() {
        // 가 (EA B0 80) has its first two bytes before the seam.
        let mut b = Vec::new();
        lines_to(&mut b, CHUNK - 2);
        b.extend("가\n".as_bytes());
        lines_to(&mut b, 2 * CHUNK + 7);
        let mut now = b.clone();
        now[CHUNK] = 0x81; // 각
        let text = String::from_utf8(now.clone()).unwrap();
        assert!(text[CHUNK - 2..].starts_with("각\n"));
        assert_eq!(changed(&b, &now), Ok(Some(text)));
        now[CHUNK] = b'x';
        assert_eq!(changed(&b, &now), Err(Fault::NotText));
        // A 3000 B line spans the seam; dropping its LF after the seam joins
        // it with the next line, which only the copied prefix reveals.
        let mut b = Vec::new();
        lines_to(&mut b, CHUNK - 2000);
        b.resize(CHUNK + 1000, b'x');
        b.push(b'\n');
        b.resize(CHUNK + 3000, b'y');
        b.push(b'\n');
        assert!(whole(&file(&b), b.len() as u64, b.len()).is_ok());
        let mut now = b.clone();
        now[CHUNK + 1000] = b'z';
        assert_eq!(changed(&b, &now), Err(Fault::TooLarge));
    }

    #[test]
    fn rejects_and_limits() {
        assert!(matches!(pages(b"a\0b"), Err(Fault::NotText)));
        assert!(matches!(pages(b"a\xffb\n"), Err(Fault::NotText)));
        let ok = "€".repeat(1365) + "a\r\n"; // exactly 4096 bytes + CRLF
        assert_eq!(pages(ok.as_bytes()).unwrap()[0].1, ok);
        assert!(matches!(pages(&[b'x'; LINE + 1]), Err(Fault::TooLarge)));
    }

    #[test]
    fn multipage_never_splits_crlf() {
        let mut b = Vec::new();
        while b.len() < STRIDE as usize - 3000 {
            b.extend("é".repeat(500).as_bytes());
            b.extend(b"\r\n");
        }
        b.resize(STRIDE as usize - 1, b'a');
        b.extend(b"\r\n"); // CR at nominal-1, LF at nominal of page 1
        while b.len() < 3 * MAX_TEXT {
            b.extend(b"\tz \r");
            b.extend("é".repeat(700).as_bytes());
            b.push(b'\n');
        }
        let ps = pages(&b).unwrap();
        assert_eq!(ps.len(), 4);
        assert_eq!(ps[1].0, STRIDE + 1);
        let mut off = 0;
        for (o, t) in &ps {
            assert_eq!(*o, off);
            assert!(t.len() <= MAX_TEXT);
            off += t.len() as u64;
        }
        let joined: String = ps.iter().map(|p| p.1.as_str()).collect();
        assert_eq!(joined.as_bytes(), &b[..]);
    }

    #[test]
    fn crlf_seam_pages_seek_canonically() {
        let mut b = Vec::new();
        while b.len() < STRIDE as usize - 3000 {
            b.extend("é".repeat(500).as_bytes());
            b.extend(b"\r\n");
        }
        b.resize(STRIDE as usize - 1, b'a');
        b.extend(b"\r\n");
        while b.len() < 3 * MAX_TEXT {
            b.extend(b"\tz \r");
            b.extend("é".repeat(700).as_bytes());
            b.push(b'\n');
        }
        seeks_match(&b, &pages(&b).unwrap());
    }
}
