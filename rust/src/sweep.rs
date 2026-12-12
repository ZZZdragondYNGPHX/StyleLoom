use crate::alchemy::project_weights;
use crate::db::VaultDb;
use crate::models::{CoreResult, PromptNode, PromptSyntax, TargetSyntax};
use crate::prompt_ast::{format_weight, round_weight, scaled_weight};
use crate::semantic::{
    artist_weights, canonical, collect_vault_known_artists, content_hash, explicit_artist,
    preview_nodes, recipe_nodes, resolve_recipe_side, revision, PromptSide, ResolvedRecipe,
    ResolvedTerm,
};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum SweepMode {
    Ablation {
        #[serde(default)]
        preserve_budget: bool,
        #[serde(default)]
        target_artists: Vec<String>,
    },
    WeightLadder {
        canonical_term: String,
        weights: Vec<f64>,
    },
    ParamGrid {
        param_key: String,
        values: Vec<Value>,
    },
    BlindBox {
        #[serde(default)]
        pool: Vec<String>,
        draw_count: usize,
        min_weight: f64,
        max_weight: f64,
        #[serde(default)]
        locked_artists: Vec<String>,
        seed: String,
        variant_count: usize,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SweepVariant {
    pub index: usize,
    pub label: String,
    pub change_summary: String,
    pub variant_hash: String,
    pub positive_nodes: Vec<PromptNode>,
    pub rendered_positive: String,
    pub rendered_negative: String,
    pub params: Map<String, Value>,
    pub changed_artists: Vec<(String, Option<f64>, Option<f64>)>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SweepPreviewResult {
    pub base_recipe_id: String,
    pub base_revision: String,
    pub total_variants: usize,
    pub variants: Vec<SweepVariant>,
    pub warnings: Vec<String>,
}

// Every field, including numeric fields, has a u64 big-endian byte length.
// All four u64 words of each SHA-256 block feed the same slot's stream.
struct SlotStream {
    prefix: Sha256,
    counter: u64,
    block: [u8; 32],
    offset: usize,
}

fn append_field(hash: &mut Sha256, bytes: &[u8]) {
    hash.update((bytes.len() as u64).to_be_bytes());
    hash.update(bytes);
}

impl SlotStream {
    fn new(seed: &str, revision: &str, variant: usize, slot: usize) -> Self {
        let mut prefix = Sha256::new();
        append_field(&mut prefix, b"styleloom-blind-box-v1");
        append_field(&mut prefix, seed.as_bytes());
        append_field(&mut prefix, revision.as_bytes());
        append_field(&mut prefix, &(variant as u64).to_be_bytes());
        append_field(&mut prefix, &(slot as u64).to_be_bytes());
        Self {
            prefix,
            counter: 0,
            block: [0; 32],
            offset: 32,
        }
    }

    fn below(&mut self, bound: u64) -> u64 {
        // Drop exactly 2^64 mod bound values before taking the remainder.
        let threshold = bound.wrapping_neg() % bound;
        loop {
            if self.offset == self.block.len() {
                let mut hash = self.prefix.clone();
                append_field(&mut hash, &self.counter.to_be_bytes());
                self.block.copy_from_slice(&hash.finalize());
                self.offset = 0;
                self.counter = self.counter.wrapping_add(1);
            }
            let mut bytes = [0; 8];
            bytes.copy_from_slice(&self.block[self.offset..self.offset + 8]);
            self.offset += 8;
            let value = u64::from_be_bytes(bytes);
            if value >= threshold {
                return value % bound;
            }
        }
    }
}

fn variant_limit(requested: usize, cap: usize, warnings: &mut Vec<String>) -> usize {
    if requested > cap {
        warnings.push(format!(
            "请求生成 {requested} 个变体，已按上限截取前 {cap} 个。"
        ));
    }
    requested.min(cap)
}

fn ablate(
    base: &ResolvedRecipe,
    key: &str,
    preserve: bool,
    warnings: &mut Vec<String>,
) -> CoreResult<Vec<ResolvedTerm>> {
    let mut terms: Vec<_> = base
        .positive
        .terms
        .iter()
        .filter(|t| !(t.is_active_artist() && t.canonical == key))
        .cloned()
        .collect();
    if preserve {
        let total = base.positive.total_artist_weight;
        let remaining: f64 = terms
            .iter()
            .filter(|t| t.is_active_artist())
            .map(|t| t.weight)
            .sum();
        if remaining == 0.0 {
            warnings.push("移除最后一位画师后无法保持原预算。".into());
        } else {
            let mut scaled: BTreeMap<_, _> = terms
                .iter()
                .enumerate()
                .filter(|(_, t)| t.is_active_artist())
                .map(|(i, t)| (i, total * (t.weight / remaining)))
                .collect();
            project_weights(&mut scaled, total, 0.0, None, warnings)?;
            for (i, weight) in scaled {
                terms[i].weight = weight;
            }
        }
    }
    Ok(terms)
}

pub fn sweep_preview(
    db: &VaultDb,
    base_recipe_id: &str,
    mode: &SweepMode,
    target_syntax: Option<TargetSyntax>,
    max_variants: Option<usize>,
) -> CoreResult<SweepPreviewResult> {
    let cap = max_variants.unwrap_or(48).min(128);
    let known = collect_vault_known_artists(db)?;
    let base = ResolvedRecipe::load(db, base_recipe_id, &known)?;
    let syntax = db
        .get_schema(&base.recipe.schema_id)?
        .map_or(PromptSyntax::SdParens, |s| s.default_syntax);
    let target = target_syntax.unwrap_or(TargetSyntax::AsIs);
    let rendered_negative =
        db.render_copy_nodes(&preview_nodes(&base.negative.terms), syntax, target)?;
    let original = artist_weights(&base.positive.terms)?;
    let grid_nodes = match mode {
        SweepMode::ParamGrid { .. } => Some(recipe_nodes(db, &base.recipe, PromptSide::Positive)?),
        _ => None,
    };
    let mut warnings = vec![];
    let mut variants = vec![];
    let mut emit = |label: String,
                    change_summary: String,
                    terms: &[ResolvedTerm],
                    negative_hash: &str,
                    params: &Map<String, Value>|
     -> CoreResult<()> {
        let weights = artist_weights(terms)?;
        let keys: BTreeSet<_> = original.keys().chain(weights.keys()).collect();
        let changed_artists = keys
            .into_iter()
            .filter_map(|key| {
                let before = original.get(key).copied();
                let after = weights.get(key).copied();
                (before != after).then(|| (key.clone(), before, after))
            })
            .collect();
        let hash = content_hash(PromptSide::Positive, terms);
        let variant_hash = revision(&base.recipe.schema_id, &hash, negative_hash, params)?;
        let expanded = preview_nodes(terms);
        let rendered_positive = db.render_copy_nodes(&expanded, syntax, target)?;
        let positive_nodes = if let Some(nodes) = &grid_nodes {
            nodes.to_vec()
        } else {
            expanded
        };
        variants.push(SweepVariant {
            index: variants.len(),
            label,
            change_summary,
            variant_hash,
            rendered_positive,
            rendered_negative: rendered_negative.clone(),
            positive_nodes,
            params: params.clone(),
            changed_artists,
        });
        Ok(())
    };

    match mode {
        SweepMode::Ablation {
            preserve_budget,
            target_artists,
        } => {
            let targets: BTreeSet<_> = target_artists.iter().map(|key| canonical(key)).collect();
            let keys: Vec<_> = original
                .keys()
                .filter(|key| targets.is_empty() || targets.contains(*key))
                .collect();
            if keys.is_empty() {
                warnings.push("基线中没有可消融的目标画师。".into());
            }
            let count = variant_limit(keys.len(), cap, &mut warnings);
            for key in keys.into_iter().take(count) {
                let terms = ablate(&base, key, *preserve_budget, &mut warnings)?;
                let summary = if *preserve_budget && original.len() > 1 {
                    format!("移除「{key}」，将权重按比例分配给其余画师。")
                } else {
                    format!("移除「{key}」，其余权重不变。")
                };
                emit(
                    format!("移除 {key}"),
                    summary,
                    &terms,
                    &base.negative.content_hash,
                    &base.recipe.params,
                )?;
            }
        }
        SweepMode::WeightLadder {
            canonical_term,
            weights,
        } => {
            let key = canonical(canonical_term);
            let mut terms = base.positive.terms.clone();
            let indices: Vec<_> = terms
                .iter()
                .enumerate()
                .filter_map(|(i, t)| (t.enabled && t.canonical == key).then_some(i))
                .collect();
            if indices.is_empty() {
                warnings.push(format!("基线中没有启用的词条「{key}」。"));
            } else {
                let count = variant_limit(weights.len(), cap, &mut warnings);
                for &weight in weights.iter().take(count) {
                    let weight = round_weight(weight)?;
                    for &i in &indices {
                        terms[i].weight = weight;
                    }
                    let value = format_weight(weight)?;
                    emit(
                        format!("{key} × {value}"),
                        format!("将「{key}」的权重设为 {value}。"),
                        &terms,
                        &base.negative.content_hash,
                        &base.recipe.params,
                    )?;
                }
            }
        }
        SweepMode::ParamGrid { param_key, values } => {
            let mut params = base.recipe.params.clone();
            let count = variant_limit(values.len(), cap, &mut warnings);
            for value in values.iter().take(count) {
                params.insert(param_key.clone(), value.clone());
                emit(
                    format!("{param_key} = {value}"),
                    format!("将参数「{param_key}」设为 {value}。"),
                    &base.positive.terms,
                    &base.negative.content_hash,
                    &params,
                )?;
            }
        }
        SweepMode::BlindBox {
            pool,
            draw_count,
            min_weight,
            max_weight,
            locked_artists,
            seed,
            variant_count,
        } => {
            let locked: BTreeSet<_> = locked_artists
                .iter()
                .map(|s| canonical(s))
                .filter(|key| original.contains_key(key))
                .collect();
            let candidates: BTreeSet<_> = if pool.is_empty() {
                known.iter().cloned().collect()
            } else {
                pool.iter().map(|s| canonical(s)).collect()
            };
            let candidates: Vec<_> = candidates
                .into_iter()
                .filter(|s| !s.is_empty() && !locked.contains(s))
                .collect();
            let draws = (*draw_count).min(candidates.len());
            if draws < *draw_count {
                warnings.push(format!(
                    "候选池中仅有 {draws} 位可抽取的互异画师，已缩减抽取数量。"
                ));
            }
            let lo = (scaled_weight(*min_weight)? - 1e-9).ceil();
            let hi = (scaled_weight(*max_weight)? + 1e-9).floor();
            let count = variant_limit(*variant_count, cap, &mut warnings);
            if *min_weight < 0.0 || lo > hi {
                warnings.push("盲盒权重区间无效，请提供可按 0.01 表示的非负权重区间。".into());
            } else if draws == 0 {
                warnings.push("没有可抽取的画师，未生成盲盒。".into());
            } else {
                let width = hi as u64 - lo as u64 + 1;
                let retained =
                    |t: &ResolvedTerm| !t.is_active_artist() || locked.contains(&t.canonical);
                // Saving flattens the retained terms, exposing declarations from deleted snippets.
                let mut retained_known = known;
                retained_known.extend(
                    base.positive
                        .terms
                        .iter()
                        .filter(|t| retained(t) && explicit_artist(&t.original).is_some())
                        .map(|t| t.canonical.clone()),
                );
                for index in 0..count {
                    let mut drawn = Vec::new();
                    let mut variant_known = retained_known.clone();
                    let mut available: Vec<_> = candidates.iter().collect();
                    let mut names = vec![];
                    for slot in 0..draws {
                        let mut stream = SlotStream::new(seed, &base.revision, index, slot);
                        let j = stream.below(available.len() as u64) as usize;
                        let key = available.swap_remove(j);
                        let weight = (lo as u64 + stream.below(width)) as f64 / 100.0;
                        variant_known.insert(key.clone());
                        drawn.push(ResolvedTerm::artist(key, weight));
                        names.push(key.as_str());
                    }
                    let positive = resolve_recipe_side(
                        db,
                        &base.recipe,
                        PromptSide::Positive,
                        &variant_known,
                    )?;
                    let negative = resolve_recipe_side(
                        db,
                        &base.recipe,
                        PromptSide::Negative,
                        &variant_known,
                    )?;
                    let mut terms = positive.terms;
                    terms.retain(retained);
                    terms.extend(drawn);
                    emit(
                        format!("盲盒 {}", index + 1),
                        format!("抽取画师「{}」。", names.join("、")),
                        &terms,
                        &negative.content_hash,
                        &base.recipe.params,
                    )?;
                }
            }
        }
    }
    Ok(SweepPreviewResult {
        base_recipe_id: base.recipe.id,
        base_revision: base.revision,
        total_variants: variants.len(),
        variants,
        warnings,
    })
}
