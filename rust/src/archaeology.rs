use crate::alchemy::{diff_terms, ParamDiffEntry, TermDiffEntry};
use crate::db::VaultDb;
use crate::inspector::inspect_media_or_json;
use crate::models::{CoreResult, InspectedStage, InspectionResult, PromptNode};
use crate::prompt_ast::parse_raw_to_nodes;
use crate::semantic::{self, PromptSide, ResolvedPrompt};
use crate::visual::{extract_visual_dna_from_bytes, visual_delta, VisualDelta, VisualDna};
use serde::Serialize;
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::fs;
use std::path::PathBuf;

const MAX_VISITED_ENTRIES: usize = 5000;
const MAX_CONTROL_PAIRS: usize = 200;
const MAX_CHANGED_TERMS: usize = 24;
const MAX_PAIR_CHARS: usize = 256;

#[derive(Debug, Serialize)]
pub struct ArchaeologyItem {
    pub file_path: String,
    pub source_kind: String,
    pub suggested_schema_id: Option<String>,
    pub model: Option<String>,
    pub stages: Vec<InspectedStage>,
    pub artists: Vec<String>,
    pub artist_weights: BTreeMap<String, f64>,
    pub artist_fingerprint: String,
    pub visual: Option<VisualDna>,
}

#[derive(Debug, Serialize)]
pub struct ArtistCluster {
    pub artist_fingerprint: String,
    pub artists: Vec<String>,
    pub count: usize,
    pub item_indices: Vec<usize>,
}

#[derive(Debug, Serialize)]
pub struct ModelCluster {
    pub model: String,
    pub count: usize,
    pub item_indices: Vec<usize>,
}

#[derive(Debug, Serialize)]
pub struct ControlPair {
    pub index_a: usize,
    pub index_b: usize,
    pub stage_index: usize,
    pub kind: &'static str,
    pub artist_overlap: f64,
    pub diff_summary: String,
    pub changed_terms: Vec<TermDiffEntry>,
    pub param_diffs: Vec<ParamDiffEntry>,
    pub visual_delta: Option<VisualDelta>,
}

#[derive(Debug, Serialize)]
pub struct ArchaeologyReport {
    pub scanned_files: usize,
    pub parsed_files: usize,
    pub skipped_files: usize,
    pub items: Vec<ArchaeologyItem>,
    pub clusters: Vec<ArtistCluster>,
    pub model_clusters: Vec<ModelCluster>,
    pub control_pairs: Vec<ControlPair>,
    pub truncated_pairs: bool,
}

fn collect_files(paths: &[String], limit: usize) -> Vec<PathBuf> {
    let mut files = Vec::new();
    let mut roots = paths.iter();
    let mut pending = Vec::new();
    let mut seen = HashSet::new();
    let mut visited = 0;
    while files.len() < limit {
        let path = if let Some(path) = pending.pop() {
            path
        } else {
            if visited == MAX_VISITED_ENTRIES {
                break;
            }
            let Some(root) = roots.next() else { break };
            visited += 1;
            PathBuf::from(root)
        };
        let metadata = fs::symlink_metadata(&path);
        if metadata.as_ref().is_ok_and(|m| m.is_dir()) {
            if let Ok(entries) = fs::read_dir(&path) {
                let mut children = Vec::new();
                for entry in entries.take(MAX_VISITED_ENTRIES - visited) {
                    visited += 1;
                    if let Ok(entry) = entry {
                        children.push(entry.path());
                    }
                }
                children.sort();
                pending.extend(children.into_iter().rev());
            }
        } else if metadata.is_err() || metadata.is_ok_and(|m| m.is_file()) {
            let ext = path
                .extension()
                .and_then(|e| e.to_str())
                .unwrap_or_default()
                .to_ascii_lowercase();
            if matches!(ext.as_str(), "png" | "jpg" | "jpeg" | "webp" | "json")
                && seen.insert(fs::canonicalize(&path).unwrap_or_else(|_| path.clone()))
            {
                files.push(path);
            }
        }
    }
    files
}

struct ParsedFile {
    path: String,
    inspection: InspectionResult,
    nodes: Vec<(Vec<PromptNode>, Vec<PromptNode>)>,
    visual: Option<VisualDna>,
}

fn parse_file(db: &VaultDb, path: PathBuf, known: &mut HashSet<String>) -> Option<ParsedFile> {
    let bytes = fs::read(&path).ok()?;
    let path = path.to_string_lossy().into_owned();
    let mut inspection = inspect_media_or_json(&bytes, &path).ok()?;
    if !inspection
        .stages
        .iter()
        .any(|s| !s.positive_prompt.trim().is_empty())
    {
        return None;
    }
    let visual = if path.to_ascii_lowercase().ends_with(".json") {
        None
    } else {
        Some(extract_visual_dna_from_bytes(&bytes).ok()?)
    };
    inspection.raw_metadata = String::new();
    let parse = |raw: &str| parse_raw_to_nodes(raw, &|q| db.lookup_snippet_meta(q)).ok();
    let mut nodes = vec![];
    for stage in &mut inspection.stages {
        if stage.size.is_none() {
            stage.size = inspection
                .width
                .zip(inspection.height)
                .map(|(w, h)| format!("{w}x{h}"));
        }
        nodes.push((
            parse(&stage.positive_prompt)?,
            parse(&stage.negative_prompt)?,
        ));
    }
    for (positive, negative) in &nodes {
        semantic::collect_explicit(positive, known);
        semantic::collect_explicit(negative, known);
    }
    Some(ParsedFile {
        path,
        inspection,
        nodes,
        visual,
    })
}

struct Stage {
    positive: ResolvedPrompt,
    negative: ResolvedPrompt,
    params: BTreeMap<String, Value>,
}

fn stage_params(stage: &InspectedStage) -> BTreeMap<String, Value> {
    let mut params = BTreeMap::from([
        ("seed".into(), json!(stage.seed)),
        ("sampler".into(), json!(stage.sampler)),
        ("scheduler".into(), json!(stage.scheduler)),
        ("steps".into(), json!(stage.steps)),
        ("cfg".into(), json!(stage.cfg)),
        ("size".into(), json!(stage.size)),
        ("shift".into(), json!(stage.shift)),
        ("loras".into(), json!(stage.loras)),
    ]);
    for (key, value) in &stage.extra_fields {
        // Source is already represented by the NovelAI model. Preserve
        // repeated fields (e.g. several ComfyUI system prompts) in order.
        if key != "Source" {
            let values = params
                .entry(format!("extra.{key}"))
                .or_insert_with(|| json!([]));
            if let Value::Array(values) = values {
                values.push(Value::String(value.clone()));
            }
        }
    }
    params
}

fn resolve_file(
    db: &VaultDb,
    file: ParsedFile,
    known: &HashSet<String>,
) -> CoreResult<(ArchaeologyItem, Vec<Stage>)> {
    let mut stages = vec![];
    for ((positive, negative), stage) in file.nodes.iter().zip(&file.inspection.stages) {
        stages.push(Stage {
            positive: semantic::resolve_nodes(db, positive, PromptSide::Positive, known)?,
            negative: semantic::resolve_nodes(db, negative, PromptSide::Negative, known)?,
            params: stage_params(stage),
        });
    }
    let mut artist_weights = BTreeMap::new();
    for stage in &stages {
        for (key, weight) in semantic::artist_weights(&stage.positive.terms)? {
            *artist_weights.entry(key).or_default() += weight;
        }
    }
    let artists: Vec<_> = artist_weights.keys().cloned().collect();
    let item = ArchaeologyItem {
        file_path: file.path,
        source_kind: file.inspection.source_kind,
        suggested_schema_id: file.inspection.suggested_schema_id,
        model: file.inspection.stages.iter().find_map(|s| s.model.clone()),
        stages: file.inspection.stages,
        artist_fingerprint: artists.join(" + "),
        artists,
        artist_weights,
        visual: file.visual,
    };
    Ok((item, stages))
}

fn model_key(item: &ArchaeologyItem) -> Option<String> {
    item.model
        .as_deref()
        .filter(|s| !s.trim().is_empty())
        .or(item.suggested_schema_id.as_deref())
        .map(|s| s.trim().to_lowercase())
}

fn pair_text(text: &str) -> String {
    let mut display: String = text.chars().take(MAX_PAIR_CHARS).collect();
    if display.len() < text.len() {
        display.pop();
        display.push('…');
    }
    display
}

fn pair_value(value: &Value) -> Value {
    match value {
        Value::String(s) => Value::String(pair_text(s)),
        Value::Array(_) | Value::Object(_) => {
            let json = value.to_string();
            if json.chars().nth(MAX_PAIR_CHARS).is_some() {
                return Value::String(pair_text(&json));
            }
            value.clone()
        }
        _ => value.clone(),
    }
}

fn pair(
    items: &[ArchaeologyItem],
    resolved: &[Vec<Stage>],
    i: usize,
    j: usize,
) -> CoreResult<Option<ControlPair>> {
    let (a, b) = (&items[i], &items[j]);
    if a.stages.len() != b.stages.len() {
        return Ok(None);
    }
    // Only one stage may vary. A changed downstream sampler is a confounder.
    let mut changed = None;
    for (k, (sa, sb)) in resolved[i].iter().zip(&resolved[j]).enumerate() {
        if a.stages[k].model.as_deref().map(str::to_lowercase)
            != b.stages[k].model.as_deref().map(str::to_lowercase)
        {
            return Ok(None);
        }
        if sa.positive.content_hash != sb.positive.content_hash
            || sa.negative.content_hash != sb.negative.content_hash
            || sa.params != sb.params
        {
            if changed.is_some() {
                return Ok(None);
            }
            changed = Some(k);
        }
    }
    let Some(k) = changed else { return Ok(None) };
    let (sa, sb) = (&resolved[i][k], &resolved[j][k]);
    let keys: BTreeSet<_> = sa.params.keys().chain(sb.params.keys()).collect();
    let param_diffs: Vec<_> = keys
        .into_iter()
        .filter_map(|key| {
            let va = sa.params.get(key).filter(|v| !v.is_null());
            let vb = sb.params.get(key).filter(|v| !v.is_null());
            (va != vb).then(|| ParamDiffEntry {
                key: pair_text(key),
                label: pair_text(key.strip_prefix("extra.").unwrap_or(key)),
                value_a: va.map(pair_value),
                value_b: vb.map(pair_value),
            })
        })
        .take(3)
        .collect();
    if param_diffs.len() > 2 {
        return Ok(None);
    }
    let overlap = semantic::weighted_jaccard(&a.artist_weights, &b.artist_weights)?.score();
    let strict = param_diffs.is_empty();
    if strict {
        let stage = &a.stages[k];
        let present = |s: &Option<String>| s.as_ref().is_some_and(|v| !v.trim().is_empty());
        if !present(&stage.seed)
            || !present(&stage.sampler)
            || !present(&stage.size)
            || stage.steps.is_none()
            || stage.cfg.is_none()
            || sa.negative.content_hash != sb.negative.content_hash
        {
            return Ok(None);
        }
    } else if !(0.5..1.0).contains(&overlap) {
        return Ok(None);
    }
    let mut terms = diff_terms(&sa.positive, &sb.positive)?;
    if strict {
        // Insertions can shift indices, but may not reorder the retained terms.
        let matched = terms.iter().filter_map(|t| t.index_a.and(t.index_b));
        if !matched.is_sorted() {
            return Ok(None);
        }
    } else {
        terms.extend(diff_terms(&sa.negative, &sb.negative)?);
    }
    terms.retain(|t| t.status != "unchanged");
    if strict && !(1..=3).contains(&terms.len()) {
        return Ok(None);
    }
    let changed_count = terms.len();
    terms.truncate(MAX_CHANGED_TERMS);
    terms.shrink_to_fit();
    // Compare full terms first. Keep only bounded display copies in each pair.
    for term in &mut terms {
        term.canonical = pair_text(&term.canonical);
        term.display_name = pair_text(&term.display_name);
        term.original_a = term.original_a.as_deref().map(pair_text);
        term.original_b = term.original_b.as_deref().map(pair_text);
    }
    let mut summary: Vec<_> = terms
        .iter()
        .map(|t| {
            let name = &t.display_name;
            match (t.weight_a, t.weight_b) {
                (Some(a), Some(b)) => format!("{name} {a} → {b}"),
                (Some(a), _) => format!("移除 {name} ({a})"),
                (_, Some(b)) => format!("新增 {name} ({b})"),
                _ => unreachable!(),
            }
        })
        .collect();
    if changed_count > MAX_CHANGED_TERMS {
        summary.push(format!(
            "另有 {} 项词条变化",
            changed_count - MAX_CHANGED_TERMS
        ));
    }
    for diff in &param_diffs {
        let display = |v: &Option<Value>| match v {
            None => "未设置".into(),
            Some(Value::String(s)) => s.clone(),
            Some(v) => v.to_string(),
        };
        summary.push(format!(
            "{} {} → {}",
            diff.label,
            display(&diff.value_a),
            display(&diff.value_b)
        ));
    }
    Ok(Some(ControlPair {
        index_a: i,
        index_b: j,
        stage_index: k,
        kind: if strict { "strict" } else { "reference" },
        artist_overlap: overlap,
        diff_summary: pair_text(&summary.join("，")),
        changed_terms: terms,
        param_diffs,
        visual_delta: a
            .visual
            .as_ref()
            .zip(b.visual.as_ref())
            .map(|(x, y)| visual_delta(x, y)),
    }))
}

fn rank_pairs(a: &ControlPair, b: &ControlPair) -> std::cmp::Ordering {
    (a.kind != "strict")
        .cmp(&(b.kind != "strict"))
        .then_with(|| b.artist_overlap.total_cmp(&a.artist_overlap))
        .then_with(|| a.param_diffs.len().cmp(&b.param_diffs.len()))
        .then_with(|| a.changed_terms.len().cmp(&b.changed_terms.len()))
        .then_with(|| (a.index_a, a.index_b).cmp(&(b.index_a, b.index_b)))
}

pub fn scan(
    db: &VaultDb,
    paths: &[String],
    max_files: Option<usize>,
) -> CoreResult<ArchaeologyReport> {
    let files = collect_files(paths, max_files.unwrap_or(200).min(500));
    let scanned_files = files.len();
    let mut known = semantic::collect_vault_known_artists(db)?;
    // Two passes let an explicit name in a later file disambiguate earlier bare names.
    let parsed: Vec<_> = files
        .into_iter()
        .filter_map(|p| parse_file(db, p, &mut known))
        .collect();
    let mut items = Vec::new();
    let mut resolved = Vec::new();
    for file in parsed {
        let (item, stages) = resolve_file(db, file, &known)?;
        items.push(item);
        resolved.push(stages);
    }
    let mut combinations: BTreeMap<Vec<String>, Vec<usize>> = BTreeMap::new();
    let mut models: BTreeMap<String, Vec<usize>> = BTreeMap::new();
    for (i, item) in items.iter().enumerate() {
        if !item.artists.is_empty() {
            combinations
                .entry(item.artists.clone())
                .or_default()
                .push(i);
        }
        if let Some(key) = model_key(item) {
            models.entry(key).or_default().push(i);
        }
    }
    let mut clusters: Vec<_> = combinations
        .into_iter()
        .map(|(artists, ids)| ArtistCluster {
            artist_fingerprint: items[ids[0]].artist_fingerprint.clone(),
            artists,
            count: ids.len(),
            item_indices: ids,
        })
        .collect();
    clusters.sort_by_key(|c| std::cmp::Reverse(c.count));
    let mut model_clusters = vec![];
    let mut control_pairs = Vec::with_capacity(MAX_CONTROL_PAIRS);
    let mut truncated_pairs = false;
    for (model, ids) in models {
        for (pos, &i) in ids.iter().enumerate() {
            for &j in &ids[pos + 1..] {
                if let Some(p) = pair(&items, &resolved, i, j)? {
                    let pos = control_pairs.partition_point(|other| rank_pairs(other, &p).is_le());
                    if control_pairs.len() == MAX_CONTROL_PAIRS {
                        truncated_pairs = true;
                        if pos == MAX_CONTROL_PAIRS {
                            continue;
                        }
                        control_pairs.pop();
                    }
                    control_pairs.insert(pos, p);
                }
            }
        }
        model_clusters.push(ModelCluster {
            model,
            count: ids.len(),
            item_indices: ids,
        });
    }
    model_clusters.sort_by_key(|c| std::cmp::Reverse(c.count));
    Ok(ArchaeologyReport {
        scanned_files,
        parsed_files: items.len(),
        skipped_files: scanned_files - items.len(),
        items,
        clusters,
        model_clusters,
        control_pairs,
        truncated_pairs,
    })
}
