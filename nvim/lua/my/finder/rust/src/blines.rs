use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

use fff_search::simd_string_utils::memmem;
use frizbee::{Config as FrizbeeConfig, Matcher as FrizbeeMatcher, Pattern as FrizbeePattern};

const MAX_CACHED_SESSIONS: usize = 8;
pub const DEFAULT_QUERY_LIMIT: usize = 500;
pub const DEFAULT_EMPTY_LIMIT: usize = 5000;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BlinesMode {
    Plain,
    Fuzzy,
}

pub fn parse_mode(mode: Option<&str>) -> BlinesMode {
    match mode {
        Some("fuzzy") => BlinesMode::Fuzzy,
        _ => BlinesMode::Plain,
    }
}

struct BlinesSession {
    id: u64,
    buf_id: i64,
    changedtick: i64,
    lines: Vec<Box<str>>,
    last_used: AtomicU64,
}

struct BlinesManager {
    next_id: u64,
    use_clock: u64,
    sessions: HashMap<u64, Arc<BlinesSession>>,
}

impl BlinesManager {
    fn new() -> Self {
        Self {
            next_id: 0,
            use_clock: 0,
            sessions: HashMap::with_capacity(MAX_CACHED_SESSIONS),
        }
    }
}

static MANAGER: OnceLock<Mutex<BlinesManager>> = OnceLock::new();

fn manager() -> &'static Mutex<BlinesManager> {
    MANAGER.get_or_init(|| Mutex::new(BlinesManager::new()))
}

pub struct BlinesOpenOut {
    pub session_id: u64,
    pub total_lines: usize,
    pub cached: bool,
}

pub struct BlinesItemOut {
    pub lnum: usize,
    pub col: usize,
    pub text: Box<str>,
    pub score: u16,
    pub match_ranges: Vec<(u32, u32)>,
}

pub struct BlinesSearchOut {
    pub exists: bool,
    pub items: Vec<BlinesItemOut>,
    pub total_matched: usize,
    pub total_items: usize,
    pub has_more: bool,
    pub nearest_idx: usize,
}

pub fn check_cache(buf_id: i64, changedtick: i64) -> Result<Option<BlinesOpenOut>, String> {
    if changedtick <= 0 {
        return Ok(None);
    }
    let mut mgr = manager()
        .lock()
        .map_err(|_| "BlinesManager mutex poisoned".to_string())?;
    mgr.use_clock += 1;
    let now_use = mgr.use_clock;

    if let Some(session) = mgr
        .sessions
        .values()
        .find(|s| s.buf_id == buf_id && s.changedtick == changedtick)
        .cloned()
    {
        session.last_used.store(now_use, Ordering::Relaxed);
        return Ok(Some(BlinesOpenOut {
            session_id: session.id,
            total_lines: session.lines.len(),
            cached: true,
        }));
    }

    Ok(None)
}

pub fn open_session(
    buf_id: i64,
    changedtick: i64,
    raw_lines: Vec<String>,
) -> Result<BlinesOpenOut, String> {
    let lines: Vec<Box<str>> = raw_lines
        .into_iter()
        .map(|s| s.strip_suffix('\r').unwrap_or(&s).into())
        .collect();
    let total_lines = lines.len();

    let mut mgr = manager()
        .lock()
        .map_err(|_| "BlinesManager mutex poisoned".to_string())?;
    mgr.use_clock += 1;
    let now_use = mgr.use_clock;

    mgr.sessions.retain(|_, s| s.buf_id != buf_id);

    while mgr.sessions.len() >= MAX_CACHED_SESSIONS {
        let evict_id = mgr
            .sessions
            .iter()
            .min_by_key(|(_, s)| s.last_used.load(Ordering::Relaxed))
            .map(|(id, _)| *id);
        match evict_id {
            Some(id) => {
                mgr.sessions.remove(&id);
            }
            None => break,
        }
    }

    mgr.next_id += 1;
    let id = mgr.next_id;
    let session = Arc::new(BlinesSession {
        id,
        buf_id,
        changedtick,
        lines,
        last_used: AtomicU64::new(now_use),
    });
    mgr.sessions.insert(id, session);

    Ok(BlinesOpenOut {
        session_id: id,
        total_lines,
        cached: false,
    })
}

fn get_session(session_id: u64) -> Result<Option<Arc<BlinesSession>>, String> {
    let mut mgr = manager()
        .lock()
        .map_err(|_| "BlinesManager mutex poisoned".to_string())?;
    let Some(session) = mgr.sessions.get(&session_id).cloned() else {
        return Ok(None);
    };
    mgr.use_clock += 1;
    let now_use = mgr.use_clock;
    session.last_used.store(now_use, Ordering::Relaxed);
    Ok(Some(session))
}

struct PlainToken {
    raw: String,
    lower: Vec<u8>,
    case_insensitive: bool,
}

fn parse_plain_tokens(query: &str) -> Vec<PlainToken> {
    let mut tokens = Vec::new();
    let mut buf = String::new();
    let mut chars = query.chars().peekable();

    while let Some(c) = chars.next() {
        if c == '\\' {
            match chars.peek().copied() {
                Some(' ') => {
                    buf.push(' ');
                    chars.next();
                }
                Some('\\') => {
                    buf.push('\\');
                    chars.next();
                }
                Some(next) => {
                    buf.push('\\');
                    buf.push(next);
                    chars.next();
                }
                None => {
                    buf.push('\\');
                }
            }
        } else if c.is_ascii_whitespace() {
            if !buf.is_empty() {
                tokens.push(build_plain_token(std::mem::take(&mut buf)));
            }
        } else {
            buf.push(c);
        }
    }

    if !buf.is_empty() {
        tokens.push(build_plain_token(buf));
    }

    tokens
}

fn build_plain_token(raw: String) -> PlainToken {
    let case_insensitive = !raw.bytes().any(|b| b.is_ascii_uppercase());
    let lower = raw.as_bytes().to_ascii_lowercase();
    PlainToken {
        raw,
        lower,
        case_insensitive,
    }
}

#[inline]
fn token_matches_line(tok: &PlainToken, line: &str) -> bool {
    if tok.case_insensitive {
        memmem::find(line.as_bytes(), &tok.lower).is_some()
    } else {
        line.contains(&tok.raw)
    }
}

fn merge_ranges(ranges: &mut Vec<(u32, u32)>) {
    if ranges.len() <= 1 {
        return;
    }
    ranges.sort_unstable_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
    let mut write = 0usize;
    for read in 1..ranges.len() {
        let next = ranges[read];
        if next.0 <= ranges[write].1 {
            ranges[write].1 = ranges[write].1.max(next.1);
        } else {
            write += 1;
            ranges[write] = next;
        }
    }
    ranges.truncate(write + 1);
}

fn collect_plain_ranges(tokens: &[PlainToken], line: &str) -> Vec<(u32, u32)> {
    let mut ranges = Vec::new();
    let bytes = line.as_bytes();

    for tok in tokens {
        if tok.case_insensitive {
            let needle = &tok.lower;
            let nlen = needle.len();
            let mut off = 0usize;
            while off + nlen <= bytes.len() {
                let Some(pos) = memmem::find(&bytes[off..], needle) else {
                    break;
                };
                let s = off + pos;
                let e = s + nlen;
                ranges.push((s as u32, e as u32));
                off = s + 1;
            }
        } else {
            let nlen = tok.raw.len();
            let mut off = 0usize;
            while off + nlen <= line.len() {
                let Some(pos) = line[off..].find(&tok.raw) else {
                    break;
                };
                let s = off + pos;
                let e = s + nlen;
                ranges.push((s as u32, e as u32));
                let step = line[s..].chars().next().map_or(1, char::len_utf8);
                off = s + step;
            }
        }
    }

    merge_ranges(&mut ranges);
    ranges
}

fn indices_to_ranges(line: &str, indices: &[u32]) -> Vec<(u32, u32)> {
    let len = line.len();
    let mut ranges = Vec::with_capacity(indices.len());

    for &idx in indices {
        let mut s = idx as usize;
        if s >= len {
            continue;
        }
        while s > 0 && !line.is_char_boundary(s) {
            s -= 1;
        }
        let ch_len = line[s..].chars().next().map_or(1, char::len_utf8);
        ranges.push((s as u32, (s + ch_len) as u32));
    }

    merge_ranges(&mut ranges);
    ranges
}

fn search_empty_slice(
    lines: &[Box<str>],
    empty_limit: usize,
    origin_lnum: usize,
    origin_col: usize,
) -> BlinesSearchOut {
    let total_lines = lines.len();
    if total_lines == 0 {
        return BlinesSearchOut {
            exists: true,
            items: Vec::new(),
            total_matched: 0,
            total_items: 0,
            has_more: false,
            nearest_idx: 0,
        };
    }

    let origin = origin_lnum.clamp(1, total_lines);
    let origin_0 = origin - 1;
    let cap = empty_limit.max(1);
    let (start, end) = if total_lines <= cap {
        (0, total_lines)
    } else {
        let s = origin_0.saturating_sub(cap / 2).min(total_lines - cap);
        (s, s + cap)
    };

    let mut items = Vec::with_capacity(end - start);
    for (offset, text) in lines[start..end].iter().enumerate() {
        let lnum = start + offset + 1;
        let col = if lnum == origin {
            origin_col.min(text.len())
        } else {
            0
        };
        items.push(BlinesItemOut {
            lnum,
            col,
            text: text.clone(),
            score: 0,
            match_ranges: Vec::new(),
        });
    }

    BlinesSearchOut {
        exists: true,
        items,
        total_matched: total_lines,
        total_items: total_lines,
        has_more: start > 0 || end < total_lines,
        nearest_idx: origin - start,
    }
}

fn search_plain_slice(
    lines: &[Box<str>],
    tokens: &[PlainToken],
    limit: usize,
    origin_lnum: usize,
) -> BlinesSearchOut {
    let total_items = lines.len();
    if tokens.is_empty() || total_items == 0 {
        return BlinesSearchOut {
            exists: true,
            items: Vec::new(),
            total_matched: 0,
            total_items,
            has_more: false,
            nearest_idx: 0,
        };
    }

    let mut check_order: Vec<usize> = (0..tokens.len()).collect();
    check_order.sort_by(|&a, &b| tokens[b].lower.len().cmp(&tokens[a].lower.len()));

    let mut matched = Vec::new();
    for (idx, line_box) in lines.iter().enumerate() {
        let line = line_box.as_ref();
        if !check_order
            .iter()
            .all(|&ti| token_matches_line(&tokens[ti], line))
        {
            continue;
        }
        let match_ranges = collect_plain_ranges(tokens, line);
        let col = match_ranges.first().map(|r| r.0 as usize).unwrap_or(0);
        matched.push(BlinesItemOut {
            lnum: idx + 1,
            col,
            text: line_box.clone(),
            score: 0,
            match_ranges,
        });
    }

    let total_matched = matched.len();
    if matched.is_empty() {
        return BlinesSearchOut {
            exists: true,
            items: Vec::new(),
            total_matched: 0,
            total_items,
            has_more: false,
            nearest_idx: 0,
        };
    }

    let origin = origin_lnum.max(1);
    let pos = matched.partition_point(|m| m.lnum < origin);
    let nearest_global = if pos < total_matched {
        pos
    } else {
        total_matched - 1
    };

    let cap = limit.max(1);
    if total_matched <= cap {
        return BlinesSearchOut {
            exists: true,
            items: matched,
            total_matched,
            total_items,
            has_more: false,
            nearest_idx: nearest_global + 1,
        };
    }

    let win_start = nearest_global
        .saturating_sub(cap / 2)
        .min(total_matched - cap);
    let win_end = win_start + cap;
    let items: Vec<BlinesItemOut> = matched.drain(win_start..win_end).collect();
    let nearest_idx = nearest_global - win_start + 1;

    BlinesSearchOut {
        exists: true,
        items,
        total_matched,
        total_items,
        has_more: true,
        nearest_idx,
    }
}

fn search_fuzzy_slice(
    lines: &[Box<str>],
    query: &str,
    limit: usize,
    origin_lnum: usize,
) -> BlinesSearchOut {
    let total_items = lines.len();
    let patterns: Vec<FrizbeePattern> = FrizbeePattern::parse_query(query.trim())
        .into_iter()
        .map(|p| {
            let max_typos = (p.needle.len() / 4) as u16;
            p.max_typos(Some(max_typos))
        })
        .collect();

    if patterns.is_empty() || total_items == 0 {
        return BlinesSearchOut {
            exists: true,
            items: Vec::new(),
            total_matched: 0,
            total_items,
            has_more: false,
            nearest_idx: 0,
        };
    }

    let cfg = FrizbeeConfig::default();
    let mut matcher = FrizbeeMatcher::from_patterns(&patterns, &cfg);
    let mut matches = matcher.match_list_parallel(lines, 0);
    let total_matched = matches.len();
    let origin = origin_lnum.max(1);

    matches.sort_unstable_by(|a, b| {
        b.score
            .cmp(&a.score)
            .then_with(|| {
                (a.index as usize + 1)
                    .abs_diff(origin)
                    .cmp(&(b.index as usize + 1).abs_diff(origin))
            })
            .then_with(|| a.index.cmp(&b.index))
    });

    let cap = limit.max(1);
    let mut items = Vec::with_capacity(cap.min(total_matched));
    for m in matches.into_iter().take(cap) {
        let idx_0 = m.index as usize;
        let Some(line_box) = lines.get(idx_0) else {
            continue;
        };
        let line = line_box.as_ref();
        let mut indices = matcher
            .match_one_indices(line, m.index)
            .map(|mi| mi.indices)
            .unwrap_or_default();
        indices.sort_unstable();
        indices.dedup();
        let match_ranges = indices_to_ranges(line, &indices);
        let col = match_ranges.first().map(|r| r.0 as usize).unwrap_or(0);

        items.push(BlinesItemOut {
            lnum: idx_0 + 1,
            col,
            text: line_box.clone(),
            score: m.score,
            match_ranges,
        });
    }

    let has_more = total_matched > items.len();
    let nearest_idx = if items.is_empty() { 0 } else { 1 };

    BlinesSearchOut {
        exists: true,
        items,
        total_matched,
        total_items,
        has_more,
        nearest_idx,
    }
}

pub fn search_lines_slice(
    lines: &[Box<str>],
    query: &str,
    mode: BlinesMode,
    limit: usize,
    empty_limit: usize,
    origin_lnum: usize,
    origin_col: usize,
) -> BlinesSearchOut {
    if query.trim().is_empty() {
        return search_empty_slice(lines, empty_limit, origin_lnum, origin_col);
    }

    match mode {
        BlinesMode::Plain => {
            let tokens = parse_plain_tokens(query);
            if tokens.is_empty() {
                search_empty_slice(lines, empty_limit, origin_lnum, origin_col)
            } else {
                search_plain_slice(lines, &tokens, limit, origin_lnum)
            }
        }
        BlinesMode::Fuzzy => search_fuzzy_slice(lines, query, limit, origin_lnum),
    }
}

pub fn search_session(
    session_id: u64,
    query: &str,
    mode: BlinesMode,
    limit: usize,
    empty_limit: usize,
    origin_lnum: usize,
    origin_col: usize,
) -> Result<BlinesSearchOut, String> {
    let Some(session) = get_session(session_id)? else {
        return Ok(BlinesSearchOut {
            exists: false,
            items: Vec::new(),
            total_matched: 0,
            total_items: 0,
            has_more: false,
            nearest_idx: 0,
        });
    };

    Ok(search_lines_slice(
        &session.lines,
        query,
        mode,
        limit,
        empty_limit,
        origin_lnum,
        origin_col,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn box_lines(items: &[&str]) -> Vec<Box<str>> {
        items.iter().map(|s| Box::<str>::from(*s)).collect()
    }

    #[test]
    fn blines_session_cache_hit_invalidation_and_lru_eviction() {
        let base_buf = 900_000i64;
        let first = open_session(base_buf, 10, vec!["alpha\r".into(), "beta".into()])
            .expect("open first");
        assert!(!first.cached);
        assert_eq!(first.total_lines, 2);

        let hit = check_cache(base_buf, 10)
            .expect("check cache hit")
            .expect("expected cached session");
        assert!(hit.cached);
        assert_eq!(hit.session_id, first.session_id);
        assert_eq!(hit.total_lines, 2);

        let cr_check = search_session(first.session_id, "", BlinesMode::Plain, 50, 50, 1, 0)
            .expect("search cr check");
        assert_eq!(cr_check.items[0].text.as_ref(), "alpha");

        // Changedtick bump misses cache and replaces old session for same buf_id
        assert!(check_cache(base_buf, 11).expect("miss").is_none());
        let replaced =
            open_session(base_buf, 11, vec!["gamma".into()]).expect("replace session");
        assert_ne!(replaced.session_id, first.session_id);
        let old_search =
            search_session(first.session_id, "", BlinesMode::Plain, 50, 50, 1, 0)
                .expect("old search");
        assert!(!old_search.exists);

        // Touch `replaced` later so other newly opened sessions evict oldest, not `replaced`
        for i in 1..=MAX_CACHED_SESSIONS {
            let _ = check_cache(base_buf, 11);
            let _ = open_session(base_buf + i as i64, 1, vec!["x".into()]).expect("fill");
        }
        assert!(
            check_cache(base_buf + 1, 1)
                .expect("evicted oldest")
                .is_none(),
            "oldest unused buffer should have been evicted"
        );
    }

    #[test]
    fn blines_empty_query_windows_around_origin_line() {
        let owned: Vec<String> = (1..=30).map(|i| format!("line_{i}")).collect();
        let borrowed: Vec<&str> = owned.iter().map(|s| s.as_str()).collect();
        let lines = box_lines(&borrowed);

        let out = search_lines_slice(&lines, "   ", BlinesMode::Plain, 20, 10, 20, 3);
        assert!(out.exists);
        assert!(out.has_more);
        assert_eq!(out.total_items, 30);
        assert_eq!(out.items.len(), 10);
        // origin_0 = 19 -> start = 19 - 5 = 14 -> lnum starts at 15, origin lnum 20 is at idx 6
        assert_eq!(out.items[0].lnum, 15);
        assert_eq!(out.nearest_idx, 6);
        assert_eq!(out.items[out.nearest_idx - 1].lnum, 20);
        assert_eq!(out.items[out.nearest_idx - 1].col, 3);
        assert_eq!(out.items[0].col, 0);
    }

    #[test]
    fn blines_plain_smart_case_escaped_space_utf8_and_swiper_nearest() {
        let lines = box_lines(&[
            "  local Target = 'UPPER_CASE'",
            "  local alpha target = 'lower'",
            "  local 日本語 alpha target_two = 'both'",
            "  local Target_mixed = true",
        ]);

        // Lowercase token is case-insensitive; uppercase token is case-sensitive
        let upper = search_lines_slice(&lines, "Target", BlinesMode::Plain, 50, 50, 1, 0);
        let lnums_upper: Vec<usize> = upper.items.iter().map(|it| it.lnum).collect();
        assert_eq!(lnums_upper, vec![1, 4]);

        // Multi-token AND order preserved + Swiper picks first match >= origin_lnum (2 -> line 2, 3 -> line 3)
        let multi = search_lines_slice(&lines, "alpha target", BlinesMode::Plain, 50, 50, 3, 0);
        assert_eq!(multi.items.len(), 2);
        assert_eq!(multi.items[0].lnum, 2);
        assert_eq!(multi.items[1].lnum, 3);
        assert_eq!(multi.nearest_idx, 2);

        // Escaped space keeps space inside single token
        let escaped = search_lines_slice(&lines, "日本語\\ alpha", BlinesMode::Plain, 50, 50, 1, 0);
        assert_eq!(escaped.items.len(), 1);
        assert_eq!(escaped.items[0].lnum, 3);
        assert_eq!(escaped.items[0].col, 8);
        assert_eq!(escaped.items[0].match_ranges, vec![(8, 23)]);

        // When all matches are above origin_lnum, wrap to closest preceding match
        let wrapped = search_lines_slice(&lines, "Target", BlinesMode::Plain, 50, 50, 99, 0);
        assert_eq!(wrapped.nearest_idx, 2);
        assert_eq!(wrapped.items[wrapped.nearest_idx - 1].lnum, 4);

        // Limit window centers around nearest_global when matched > limit
        let many: Vec<String> = (1..=40).map(|i| format!("match_item_{i}")).collect();
        let many_ref: Vec<&str> = many.iter().map(|s| s.as_str()).collect();
        let many_box = box_lines(&many_ref);
        let windowed =
            search_lines_slice(&many_box, "match_item", BlinesMode::Plain, 6, 50, 25, 0);
        assert!(windowed.has_more);
        assert_eq!(windowed.total_matched, 40);
        assert_eq!(windowed.items.len(), 6);
        assert_eq!(windowed.items[windowed.nearest_idx - 1].lnum, 25);
    }

    #[test]
    fn blines_fuzzy_typo_proximity_tiebreak_and_utf8_ranges() {
        let lines = box_lines(&[
            "  local config_loader = 1",
            "  local 日本語_picker_target = 2",
            "  local config_loader = 3",
        ]);

        // Typo-tolerant + UTF-8 full-char ranges
        let jp = search_lines_slice(&lines, "piker", BlinesMode::Fuzzy, 50, 50, 1, 0);
        assert!(!jp.items.is_empty());
        assert_eq!(jp.items[0].lnum, 2);
        assert_eq!(jp.nearest_idx, 1);
        for &(s, e) in &jp.items[0].match_ranges {
            assert!(jp.items[0].text.is_char_boundary(s as usize));
            assert!(jp.items[0].text.is_char_boundary(e as usize));
        }

        // Identical score breaks ties by distance to origin_lnum
        let tied = search_lines_slice(&lines, "config_loader", BlinesMode::Fuzzy, 50, 50, 3, 0);
        assert_eq!(tied.items[0].lnum, 3);
    }
}
