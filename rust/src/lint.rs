use crate::db::VaultDb;
use crate::models::{CoreResult, PromptNode, PromptSyntax, StyleRecipe};
use crate::prompt_ast::nai_brace_steps;
use crate::semantic::{
    artist_weights, collect_explicit, known_artists_except, recipe_nodes, resolve_with_names,
    PromptSide, ResolvedPrompt, ResolvedTerm, TokenRole,
};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DiagnosticSeverity {
    Error,
    Warning,
    Info,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LintDiagnostic {
    pub code: String,
    pub severity: DiagnosticSeverity,
    pub title: String,
    pub message: String,
    pub affected_terms: Vec<String>,
    pub auto_fixable: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LintReport {
    pub diagnostics: Vec<LintDiagnostic>,
    pub artist_count: usize,
    pub total_artist_weight: f64,
    pub effective_artist_count: f64,
    pub dominant_artist: Option<String>,
    pub dominant_share: f64,
    pub positive_summary: ResolvedPrompt,
    pub negative_summary: ResolvedPrompt,
    pub suggested_fixed_positive_nodes: Option<Vec<PromptNode>>,
}

fn diagnostic(
    code: &str,
    severity: DiagnosticSeverity,
    title: &str,
    message: String,
    affected: &[&str],
    auto_fixable: bool,
) -> LintDiagnostic {
    LintDiagnostic {
        code: code.into(),
        severity,
        title: title.into(),
        message,
        affected_terms: affected.iter().map(|s| s.to_string()).collect(),
        auto_fixable,
    }
}

const OPPOSED: &[(&str, &str)] = &[
    ("monochrome", "full color"),
    ("greyscale", "colorful"),
    ("flat color", "impasto"),
    ("thick outlines", "lineless"),
    ("dark theme", "bright"),
    ("minimalism", "intricate details"),
    ("chibi", "realistic"),
];

fn groups(prompt: &ResolvedPrompt) -> BTreeMap<&str, Vec<&ResolvedTerm>> {
    let mut groups = BTreeMap::new();
    for t in prompt.terms.iter().filter(|t| t.enabled) {
        groups
            .entry(t.canonical.as_str())
            .or_insert_with(Vec::new)
            .push(t);
    }
    groups
}

fn check_braces(term: &ResolvedTerm) -> Option<LintDiagnostic> {
    let w = term.weight;
    let name = &term.display_name;
    if w <= 0.0 {
        let syntax = PromptSyntax::NaiBraces.as_str();
        return Some(diagnostic("unsupported_weight", DiagnosticSeverity::Error, "目标语法无法表达该权重",
            format!("词条「{name}」权重为 {w:.2}，但 {syntax} 语法不支持零权重或负权重，复制时会丢失反向语义。"),
            &[&term.canonical], false));
    }
    let steps = nai_brace_steps(w) as i32;
    let actual = 1.05_f64.powi(if w > 1.0 { steps } else { -steps });
    let err_pct = 100.0 * (w - actual).abs() / w;
    (err_pct > 3.5).then(|| diagnostic("quantization_loss", DiagnosticSeverity::Info, "括号权重离散误差",
        format!("词条「{name}」目标权重 {w:.2} 转为括号后实际约为 {actual:.2}（误差 {err_pct:.1}%）。"),
        &[&term.canonical], false))
}

pub fn lint_recipe(db: &VaultDb, recipe: &StyleRecipe) -> CoreResult<LintReport> {
    use DiagnosticSeverity::*;
    use PromptSide::*;
    let schema = db.get_schema(&recipe.schema_id)?;
    let syntax = schema
        .as_ref()
        .map_or(PromptSyntax::SdParens, |s| s.default_syntax);
    let fields = schema.as_ref().map_or(&[][..], |s| s.fields.as_slice());
    let quality_toggle = recipe
        .params
        .get("quality_toggle")
        .or_else(|| {
            fields
                .iter()
                .find(|f| f.key == "quality_toggle")
                .map(|f| &f.default_value)
        })
        .and_then(|v| v.as_bool())
        .unwrap_or(false);

    let positive = recipe_nodes(db, recipe, Positive)?;
    let negative = recipe_nodes(db, recipe, Negative)?;
    let mut known = known_artists_except(db, Some(&recipe.id))?;
    collect_explicit(&positive, &mut known);
    collect_explicit(&negative, &mut known);
    let mut missing = BTreeMap::new();
    let pos = resolve_with_names(db, &positive, Positive, &known, &mut missing)?;
    let neg = resolve_with_names(db, &negative, Negative, &known, &mut missing)?;
    let pos_groups = groups(&pos);
    let neg_groups = groups(&neg);
    let mut mute = BTreeSet::new();
    let mut diagnostics = Vec::new();

    for side in [&pos_groups, &neg_groups] {
        for (&key, group) in side.iter().filter(|(_, group)| group.len() > 1) {
            let count = group.len();
            let name = &group[0].display_name;
            if group[0].role == TokenRole::Artist {
                let mut top: Vec<_> = group
                    .iter()
                    .filter(|t| t.is_active_artist() && t.source_path.is_empty())
                    .collect();
                top.sort_by(|a, b| b.weight.total_cmp(&a.weight));
                mute.extend(top.iter().skip(1).map(|t| t.node_index));
                diagnostics.push(diagnostic("duplicate_artist", Warning, "画师词重复",
                    format!("检测到画师「{name}」重复出现 {count} 次（含积木展开），可能导致画风过拟合或偏科。"),
                    &[key], top.len() > 1));
            } else {
                diagnostics.push(diagnostic(
                    "duplicate_term",
                    Info,
                    "词条重复",
                    format!("词条「{name}」在当前提示词中重复出现 {count} 次。"),
                    &[key],
                    false,
                ));
            }
        }
        for &(a, b) in OPPOSED {
            if side.contains_key(a) && side.contains_key(b) {
                diagnostics.push(diagnostic(
                    "opposed_terms",
                    Warning,
                    "互斥风格词冲突",
                    format!("同时启用了互斥词条「{a}」与「{b}」，容易导致画面风格摇摆。"),
                    &[a, b],
                    false,
                ));
            }
        }
    }

    let weights = artist_weights(&pos.terms)?;
    let dominant = weights.iter().max_by(|a, b| a.1.total_cmp(b.1));
    let dominant_artist = dominant.map(|(key, _)| key.clone());
    let dominant_share = dominant.map_or(0.0, |(_, w)| w / pos.total_artist_weight);
    let n = pos.artist_count;
    let neff = pos.effective_artist_count;
    if let Some(key) = &dominant_artist {
        if n > 1 && (dominant_share >= 0.60 || neff < n as f64 * 0.65) {
            let artist = &pos_groups[key.as_str()][0].display_name;
            let pct = dominant_share * 100.0;
            diagnostics.push(diagnostic("weight_dominance", Warning, "单一画师权重过强",
                format!("名义上有 {n} 位画师，但权重实际集中在约 {neff:.2} 位上；「{artist}」占比达 {pct:.0}%，容易吞没其余画师风格。"),
                &[key], false));
        }
    }
    if quality_toggle {
        let quality: Vec<_> = pos.terms.iter().filter(|t| t.is_quality_boost()).collect();
        if !quality.is_empty() {
            let previous = mute.len();
            mute.extend(
                quality
                    .iter()
                    .filter(|t| t.source_path.is_empty())
                    .map(|t| t.node_index),
            );
            let keys: Vec<_> = quality
                .iter()
                .map(|t| t.canonical.as_str())
                .collect::<BTreeSet<_>>()
                .into_iter()
                .collect();
            let terms = keys.join("、");
            diagnostics.push(diagnostic("quality_overlap", Warning, "内置质量词重叠",
                format!("当前底模已开启内置 Quality Tags，正文中仍包含 {terms}，可能过度锐化或压缩构图自由度。"),
                &keys, mute.len() > previous));
        }
    }
    for (&key, group) in &pos_groups {
        if neg_groups.contains_key(key) {
            let term = &group[0].display_name;
            diagnostics.push(diagnostic(
                "cross_side_overlap",
                Warning,
                "正负提示词冲突",
                format!("词条「{term}」同时出现在正面与负面提示词中，语义互相抵消。"),
                &[key],
                false,
            ));
        }
    }
    if syntax == PromptSyntax::NaiBraces {
        diagnostics.extend(
            pos.terms
                .iter()
                .chain(&neg.terms)
                .filter(|t| t.enabled)
                .filter_map(check_braces),
        );
    }
    let cycles: Vec<_> = pos
        .cyclic_snippets
        .iter()
        .chain(&neg.cyclic_snippets)
        .map(String::as_str)
        .collect::<BTreeSet<_>>()
        .into_iter()
        .collect();
    if !cycles.is_empty() {
        let ids = cycles.join("、");
        diagnostics.push(diagnostic(
            "snippet_cycle",
            Error,
            "积木循环引用",
            format!("检测到积木存在循环引用（{ids}），展开时已自动截断。"),
            &cycles,
            false,
        ));
    }
    for (id, name) in &missing {
        let name = if name.is_empty() { id } else { name };
        diagnostics.push(diagnostic(
            "snippet_fallback",
            Warning,
            "引用了已失效积木",
            format!("积木「{name}」已删除或不存在，当前正使用历史备用文本展开。"),
            &[id],
            false,
        ));
    }
    for field in fields {
        let Some(val) = recipe.params.get(&field.key).and_then(|v| v.as_f64()) else {
            continue;
        };
        if let (Some(rmin), Some(rmax)) = (field.recommended_min, field.recommended_max) {
            if val < rmin || val > rmax {
                let label = &field.label;
                diagnostics.push(diagnostic(
                    "parameter_range",
                    Info,
                    "底模参数超出推荐区间",
                    format!("参数「{label}」当前值 {val} 超出推荐区间 [{rmin}, {rmax}]。"),
                    &[&field.key],
                    false,
                ));
            }
        }
    }
    let suggested_fixed_positive_nodes = (!mute.is_empty()).then(|| {
        let mut nodes = positive.into_owned();
        for i in mute {
            if let PromptNode::Token { enabled, .. } = &mut nodes[i] {
                *enabled = false;
            }
        }
        nodes
    });
    Ok(LintReport {
        diagnostics,
        artist_count: n,
        total_artist_weight: pos.total_artist_weight,
        effective_artist_count: neff,
        dominant_artist,
        dominant_share,
        positive_summary: pos,
        negative_summary: neg,
        suggested_fixed_positive_nodes,
    })
}
