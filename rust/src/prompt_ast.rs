use crate::models::{CoreError, CoreResult, PromptNode, PromptSyntax, TargetSyntax};
use std::collections::HashSet;
use uuid::Uuid;

fn new_id() -> String {
    Uuid::new_v4().to_string()
}

pub(crate) const MAX_RESOLVED_TERMS: usize = 8192;
const MAX_FALLBACK_BYTES: usize = 2 * 1024 * 1024;

#[derive(Default)]
pub(crate) struct ExpansionBudget {
    terms: usize,
    references: usize,
}

impl ExpansionBudget {
    pub fn visit(&mut self, node: &PromptNode) -> CoreResult<()> {
        // A tree of empty or cyclic references must also have bounded cost.
        let count = match node {
            PromptNode::Token { .. } => &mut self.terms,
            PromptNode::SnippetRef { .. } => &mut self.references,
        };
        *count += 1;
        if *count > MAX_RESOLVED_TERMS {
            return Err(CoreError::InvalidInput(format!(
                "提示词展开超过 {MAX_RESOLVED_TERMS} 个词条或引用"
            )));
        }
        Ok(())
    }
}

// Leave one bit of precision for rounding to the nearest hundredth.
pub(crate) fn scaled_weight(weight: f64) -> CoreResult<f64> {
    let scaled = weight * 100.0;
    if !scaled.is_finite() || scaled.abs() > (1_u64 << 52) as f64 {
        return Err(CoreError::InvalidInput(
            "权重必须是可按百分位表示的有限数值".into(),
        ));
    }
    Ok(scaled)
}

pub(crate) fn weight_hundredths(weight: f64) -> CoreResult<i64> {
    Ok(scaled_weight(weight)?.round() as i64)
}

pub(crate) fn round_weight(weight: f64) -> CoreResult<f64> {
    Ok(weight_hundredths(weight)? as f64 / 100.0)
}

pub(crate) fn validate_weights(nodes: &[PromptNode]) -> CoreResult<()> {
    for node in nodes {
        let (PromptNode::Token { weight, .. } | PromptNode::SnippetRef { weight, .. }) = node;
        scaled_weight(*weight)?;
    }
    Ok(())
}

pub fn format_weight(w: f64) -> CoreResult<String> {
    let rounded = round_weight(w)?;
    let s = format!("{rounded:.2}");
    let trimmed = s.trim_end_matches('0').trim_end_matches('.');
    Ok(trimmed.to_string())
}

fn split_top_level_commas(input: &str) -> Vec<String> {
    let mut parts = Vec::new();
    let mut buf = String::new();
    let mut paren_depth: i32 = 0;
    let mut brace_depth: i32 = 0;
    let mut bracket_depth: i32 = 0;
    let mut in_colons = false;
    let mut in_muted_comment = false;

    let chars: Vec<char> = input.chars().collect();
    let mut i = 0;
    while i < chars.len() {
        let ch = chars[i];
        let next = chars.get(i + 1).copied();

        if ch == '\\' {
            buf.push(ch);
            if let Some(next) = next {
                buf.push(next);
                i += 1;
            }
            i += 1;
            continue;
        }

        if !in_muted_comment && ch == '/' && next == Some('*') {
            in_muted_comment = true;
            buf.push_str("/*");
            i += 2;
            continue;
        }
        if in_muted_comment && ch == '*' && next == Some('/') {
            in_muted_comment = false;
            buf.push_str("*/");
            i += 2;
            continue;
        }
        if in_muted_comment {
            buf.push(ch);
            i += 1;
            continue;
        }

        if ch == ':' && next == Some(':') {
            in_colons = !in_colons;
            buf.push_str("::");
            i += 2;
            continue;
        }

        match ch {
            '(' => paren_depth += 1,
            ')' => paren_depth = (paren_depth - 1).max(0),
            '{' => brace_depth += 1,
            '}' => brace_depth = (brace_depth - 1).max(0),
            '[' => bracket_depth += 1,
            ']' => bracket_depth = (bracket_depth - 1).max(0),
            ',' | '\n' | '，'
                if paren_depth == 0 && brace_depth == 0 && bracket_depth == 0 && !in_colons =>
            {
                let item = buf.trim().to_string();
                if !item.is_empty() {
                    parts.push(item);
                }
                buf.clear();
                i += 1;
                continue;
            }
            _ => {}
        }

        buf.push(ch);
        i += 1;
    }

    let tail = buf.trim().to_string();
    if !tail.is_empty() {
        parts.push(tail);
    }
    parts
}

fn parse_preset_marker(inner: &str) -> Option<(String, String, f64)> {
    // Format: [[preset:name|id]] or [[preset:name|id|w=1.15]] or [[preset:name]]
    let trimmed = inner.trim();
    if !(trimmed.starts_with("[[preset:") && trimmed.ends_with("]]")) {
        return None;
    }
    let body = &trimmed["[[preset:".len()..trimmed.len() - 2];
    let mut segs = body.split('|');
    let name = segs.next()?.trim().to_string();
    let snippet_id = segs
        .next()
        .map(|s| s.trim().to_string())
        .unwrap_or_default();
    let mut weight = 1.0_f64;
    if let Some(w_part) = segs.next() {
        if let Some(val) = w_part.trim().strip_prefix("w=") {
            if let Some(parsed) = val.parse::<f64>().ok() {
                weight = parsed;
            }
        }
    }
    Some((name, snippet_id, weight))
}

#[derive(Default)]
struct ParseOutput {
    nodes: Vec<PromptNode>,
    fallback_bytes: usize,
}

fn parse_single_segment<F>(
    raw_seg: &str,
    enabled: bool,
    lookup_snippet: &F,
    out: &mut ParseOutput,
    depth: usize,
) -> CoreResult<()>
where
    F: Fn(&str) -> Option<(String, String, String)>,
{
    let s = raw_seg.trim();
    if s.is_empty() {
        return Ok(());
    }

    if depth >= 64 {
        out.nodes.push(PromptNode::Token {
            id: new_id(),
            text: s.to_string(),
            weight: 1.0,
            enabled,
        });
        return Ok(());
    }

    if let Some(rest) = s.strip_prefix("/*off:") {
        if let Some(inner) = rest.strip_suffix("*/") {
            parse_single_segment(inner.trim(), false, lookup_snippet, out, depth + 1)?;
            return Ok(());
        }
    }

    if let Some((name, sid, weight)) = parse_preset_marker(s) {
        scaled_weight(weight)?;
        let resolved = if !sid.is_empty() {
            lookup_snippet(&sid).or_else(|| lookup_snippet(&name))
        } else {
            lookup_snippet(&name)
        };
        let (final_id, final_name, final_raw) = match resolved {
            Some((id, rname, rraw)) => (id, rname, rraw),
            None => (sid, name, String::new()),
        };
        // All nested groups share the budget, including muted references.
        if final_raw.len() > MAX_FALLBACK_BYTES - out.fallback_bytes {
            return Err(CoreError::InvalidInput(
                "提示词中的积木回退文本总量超过 2 MiB".into(),
            ));
        }
        out.fallback_bytes += final_raw.len();
        out.nodes.push(PromptNode::SnippetRef {
            id: new_id(),
            snippet_id: final_id,
            fallback_name: final_name,
            fallback_raw: final_raw,
            weight,
            enabled,
        });
        return Ok(());
    }

    // Check NovelAI :: syntax: e.g. `1.25::tag1, tag2::` or `{{tag::`
    if s.contains("::") {
        if let Some(colon_idx) = s.find("::") {
            let prefix = s[..colon_idx].trim();
            let rest = &s[colon_idx + 2..];
            let body = rest.strip_suffix("::").unwrap_or(rest).trim();

            if let Ok(w) = prefix.parse::<f64>() {
                parse_weighted_body(body, w, enabled, lookup_snippet, out, depth)?;
                return Ok(());
            } else if !prefix.is_empty()
                && (prefix.chars().all(|c| c == '{') || prefix.chars().all(|c| c == '['))
            {
                let count = prefix.chars().count() as i32;
                let w = if prefix.starts_with('{') {
                    1.05_f64.powi(count)
                } else {
                    1.05_f64.powi(-count)
                };
                parse_weighted_body(body, w, enabled, lookup_snippet, out, depth)?;
                return Ok(());
            }
        }
    }

    // Check curly braces `{...}`
    if s.starts_with('{') && s.ends_with('}') {
        let mut open = 0usize;
        let mut close = 0usize;
        for ch in s.chars() {
            if ch == '{' {
                open += 1;
            } else {
                break;
            }
        }
        for ch in s.chars().rev() {
            if ch == '}' {
                close += 1;
            } else {
                break;
            }
        }
        let wrapping = open.min(close);
        if wrapping > 0 && s.len() > wrapping * 2 {
            let inner = s[wrapping..s.len() - wrapping].trim();
            let w = round_weight(1.05_f64.powi(wrapping as i32))?;
            parse_weighted_body(inner, w, enabled, lookup_snippet, out, depth)?;
            return Ok(());
        }
    }

    // Check square brackets `[...]` (avoid matching [[preset:...]])
    if s.starts_with('[') && s.ends_with(']') && !s.starts_with("[[preset:") {
        let mut open = 0usize;
        let mut close = 0usize;
        for ch in s.chars() {
            if ch == '[' {
                open += 1;
            } else {
                break;
            }
        }
        for ch in s.chars().rev() {
            if ch == ']' {
                close += 1;
            } else {
                break;
            }
        }
        let wrapping = open.min(close);
        if wrapping > 0 && s.len() > wrapping * 2 {
            let inner = s[wrapping..s.len() - wrapping].trim();
            let artist_tags = inner.split(',').all(|part| {
                part.split_once(':').is_some_and(|(prefix, name)| {
                    prefix.trim().eq_ignore_ascii_case("artist")
                        && !name.trim().is_empty()
                        && !name.contains(':')
                })
            });
            let scheduling = !artist_tags
                && inner.rsplit_once(':').is_some_and(|(head, last)| {
                    head.contains(':') || last.trim().parse::<f64>().is_ok()
                });
            if !inner.contains('|') && !scheduling {
                let w = round_weight(1.05_f64.powi(-(wrapping as i32)))?;
                parse_weighted_body(inner, w, enabled, lookup_snippet, out, depth)?;
                return Ok(());
            }
        }
    }

    // Check SD/ComfyUI parentheses `(...)` or `(tag:1.2)`
    if s.starts_with('(') && s.ends_with(')') {
        let mut open = 0usize;
        let mut close = 0usize;
        for ch in s.chars() {
            if ch == '(' {
                open += 1;
            } else {
                break;
            }
        }
        for ch in s.chars().rev() {
            if ch == ')' {
                close += 1;
            } else {
                break;
            }
        }
        let wrapping = open.min(close);
        if wrapping > 0 && s.len() > wrapping * 2 {
            let inner = s[wrapping..s.len() - wrapping].trim();
            if let Some(colon) = inner.rfind(':') {
                let maybe_num = inner[colon + 1..].trim();
                if let Ok(w) = maybe_num.parse::<f64>() {
                    let base = inner[..colon].trim();
                    let factor = 1.1_f64.powi((wrapping - 1) as i32);
                    let final_w = round_weight(w * factor)?;
                    parse_weighted_body(base, final_w, enabled, lookup_snippet, out, depth)?;
                    return Ok(());
                }
            }
            let w = round_weight(1.1_f64.powi(wrapping as i32))?;
            parse_weighted_body(inner, w, enabled, lookup_snippet, out, depth)?;
            return Ok(());
        }
    }

    out.nodes.push(PromptNode::Token {
        id: new_id(),
        text: s.to_string(),
        weight: 1.0,
        enabled,
    });
    Ok(())
}

fn parse_weighted_body<F>(
    body: &str,
    multiplier: f64,
    enabled: bool,
    lookup: &F,
    out: &mut ParseOutput,
    depth: usize,
) -> CoreResult<()>
where
    F: Fn(&str) -> Option<(String, String, String)>,
{
    scaled_weight(multiplier)?;
    let start = out.nodes.len();
    for segment in split_top_level_commas(body) {
        parse_single_segment(&segment, enabled, lookup, out, depth + 1)?;
    }
    for node in &mut out.nodes[start..] {
        match node {
            PromptNode::Token { weight, .. } | PromptNode::SnippetRef { weight, .. } => {
                *weight = round_weight(*weight * multiplier)?;
            }
        }
    }
    Ok(())
}

/// Parses a raw prompt string into `PromptNode`s (`Token` and `SnippetRef`).
/// `lookup_snippet` resolves either a snippet id or snippet name to `(id, name, raw_text)`.
pub fn parse_raw_to_nodes<F>(raw: &str, lookup_snippet: &F) -> CoreResult<Vec<PromptNode>>
where
    F: Fn(&str) -> Option<(String, String, String)>,
{
    let mut out = ParseOutput::default();
    for seg in split_top_level_commas(raw) {
        parse_single_segment(&seg, true, lookup_snippet, &mut out, 0)?;
    }
    Ok(out.nodes)
}

fn transform_token_text(text: &str, syntax: PromptSyntax) -> String {
    let t = text.trim();
    match syntax {
        PromptSyntax::AnimaAt => {
            if let Some(artist) = t.strip_prefix("artist:") {
                let clean = artist.trim().replace(' ', "_");
                format!("@{clean}")
            } else {
                t.to_string()
            }
        }
        PromptSyntax::MossSpace => {
            let stripped = t
                .strip_prefix("artist:")
                .or_else(|| t.strip_prefix('@'))
                .unwrap_or(t);
            stripped.replace('_', " ").trim().to_string()
        }
        PromptSyntax::NaiColon | PromptSyntax::NaiBraces | PromptSyntax::SdParens => {
            if let Some(artist) = t.strip_prefix('@') {
                if !artist.is_empty() && !artist.contains(' ') {
                    return format!("artist:{artist}");
                }
            }
            t.to_string()
        }
    }
}

pub(crate) fn nai_brace_steps(weight: f64) -> usize {
    if (weight - 1.0).abs() < 0.005 {
        return 0;
    }
    ((weight.max(0.1).ln() / 1.05_f64.ln()).abs().round() as usize).clamp(1, 128)
}

pub fn format_token(text: &str, weight: f64, syntax: PromptSyntax) -> CoreResult<String> {
    scaled_weight(weight)?;
    let base = transform_token_text(text, syntax);
    if base.is_empty() {
        return Ok(String::new());
    }
    if (weight - 1.0).abs() < 0.005 {
        return Ok(base);
    }

    Ok(match syntax {
        PromptSyntax::NaiColon => {
            format!("{}::{}::", format_weight(weight)?, base)
        }
        PromptSyntax::NaiBraces => {
            let steps = nai_brace_steps(weight);
            if weight > 1.0 {
                format!("{}{}{}", "{".repeat(steps), base, "}".repeat(steps))
            } else {
                format!("{}{}{}", "[".repeat(steps), base, "]".repeat(steps))
            }
        }
        PromptSyntax::SdParens | PromptSyntax::AnimaAt | PromptSyntax::MossSpace => {
            format!("({}:{})", base, format_weight(weight)?)
        }
    })
}

pub fn nodes_to_editable_raw(nodes: &[PromptNode], syntax: PromptSyntax) -> CoreResult<String> {
    let mut parts = Vec::with_capacity(nodes.len());
    for node in nodes {
        match node {
            PromptNode::Token {
                text,
                weight,
                enabled,
                ..
            } => {
                let formatted = format_token(text, *weight, syntax)?;
                if formatted.is_empty() {
                    continue;
                }
                if *enabled {
                    parts.push(formatted);
                } else {
                    parts.push(format!("/*off: {formatted} */"));
                }
            }
            PromptNode::SnippetRef {
                snippet_id,
                fallback_name,
                weight,
                enabled,
                ..
            } => {
                let marker = if (*weight - 1.0).abs() < 0.005 {
                    format!("[[preset:{fallback_name}|{snippet_id}]]")
                } else {
                    format!(
                        "[[preset:{fallback_name}|{snippet_id}|w={}]]",
                        format_weight(*weight)?
                    )
                };
                if *enabled {
                    parts.push(marker);
                } else {
                    parts.push(format!("/*off: {marker} */"));
                }
            }
        }
    }
    Ok(parts.join(", "))
}

fn snippet_children(
    snippet_id: &str,
    fallback_raw: &str,
    resolve_snippet: &impl Fn(&str) -> Option<(Vec<PromptNode>, String)>,
    lookup_meta: &impl Fn(&str) -> Option<(String, String, String)>,
) -> CoreResult<Vec<PromptNode>> {
    match resolve_snippet(snippet_id) {
        Some((nodes, _)) if !nodes.is_empty() => Ok(nodes),
        Some((_, raw)) => parse_raw_to_nodes(&raw, lookup_meta),
        None => parse_raw_to_nodes(fallback_raw, lookup_meta),
    }
}

fn expand_nodes_recursive<F>(
    nodes: &[PromptNode],
    parent_weight: f64,
    target: PromptSyntax,
    resolve_snippet: &F,
    lookup_meta: &impl Fn(&str) -> Option<(String, String, String)>,
    visited: &mut HashSet<String>,
    depth: usize,
    budget: &mut ExpansionBudget,
    out: &mut Vec<String>,
) -> CoreResult<()>
where
    F: Fn(&str) -> Option<(Vec<PromptNode>, String)>,
{
    if depth > 4 {
        return Ok(());
    }
    for node in nodes {
        budget.visit(node)?;
        if !node.is_enabled() {
            continue;
        }
        match node {
            PromptNode::Token { text, weight, .. } => {
                let formatted = format_token(text, round_weight(weight * parent_weight)?, target)?;
                if !formatted.is_empty() {
                    out.push(formatted);
                }
            }
            PromptNode::SnippetRef {
                snippet_id,
                fallback_raw,
                weight,
                ..
            } => {
                let eff_w = round_weight(weight * parent_weight)?;
                if !snippet_id.is_empty() && !visited.insert(snippet_id.clone()) {
                    continue;
                }
                let children =
                    snippet_children(snippet_id, fallback_raw, resolve_snippet, lookup_meta)?;
                expand_nodes_recursive(
                    &children,
                    eff_w,
                    target,
                    resolve_snippet,
                    lookup_meta,
                    visited,
                    depth + 1,
                    budget,
                    out,
                )?;
                visited.remove(snippet_id);
            }
        }
    }
    Ok(())
}

/// Renders nodes for clipboard copy (expanding active SnippetRefs, skipping muted items,
/// and converting every token to the requested TargetSyntax).
pub fn render_for_copy<F>(
    nodes: &[PromptNode],
    model_syntax: PromptSyntax,
    target: TargetSyntax,
    resolve_snippet: &F,
    lookup_meta: &impl Fn(&str) -> Option<(String, String, String)>,
) -> CoreResult<String>
where
    F: Fn(&str) -> Option<(Vec<PromptNode>, String)>,
{
    let effective_syntax = target.resolve(model_syntax);
    let mut visited = HashSet::new();
    let mut out = Vec::new();
    expand_nodes_recursive(
        nodes,
        1.0,
        effective_syntax,
        resolve_snippet,
        lookup_meta,
        &mut visited,
        0,
        &mut ExpansionBudget::default(),
        &mut out,
    )?;
    Ok(out.join(", "))
}

/// Implements Plan B ("一键打散"): explodes a `SnippetRef` capsule in place into standalone `Token` nodes.
pub fn ungroup_snippet_node<F>(
    nodes: &[PromptNode],
    node_id: &str,
    resolve_snippet: &F,
    lookup_meta: &impl Fn(&str) -> Option<(String, String, String)>,
) -> CoreResult<Vec<PromptNode>>
where
    F: Fn(&str) -> Option<(Vec<PromptNode>, String)>,
{
    validate_weights(nodes)?;
    let mut result = Vec::with_capacity(nodes.len() + 4);
    for node in nodes {
        match node {
            PromptNode::SnippetRef {
                id,
                snippet_id,
                fallback_raw,
                weight: ref_weight,
                enabled: ref_enabled,
                ..
            } if id == node_id => {
                let source_nodes =
                    snippet_children(snippet_id, fallback_raw, resolve_snippet, lookup_meta)?;
                for child in source_nodes {
                    match child {
                        PromptNode::Token {
                            text,
                            weight,
                            enabled,
                            ..
                        } => {
                            result.push(PromptNode::Token {
                                id: new_id(),
                                text,
                                weight: round_weight(weight * ref_weight)?,
                                enabled: *ref_enabled && enabled,
                            });
                        }
                        PromptNode::SnippetRef {
                            snippet_id: cid,
                            fallback_name,
                            fallback_raw: craw,
                            weight,
                            enabled,
                            ..
                        } => {
                            result.push(PromptNode::SnippetRef {
                                id: new_id(),
                                snippet_id: cid,
                                fallback_name,
                                fallback_raw: craw,
                                weight: round_weight(weight * ref_weight)?,
                                enabled: *ref_enabled && enabled,
                            });
                        }
                    }
                }
            }
            other => result.push(other.clone()),
        }
    }
    Ok(result)
}
