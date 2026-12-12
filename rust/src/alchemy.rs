use crate::db::VaultDb;
use crate::models::{CoreError, CoreResult, PromptNode, TargetSyntax};
use crate::prompt_ast::{nodes_to_editable_raw, round_weight, scaled_weight};
use crate::semantic::{
    artist_weights, canonical, collect_vault_known_artists, concentration, preview_nodes,
    recipe_nodes, PromptSide, ResolvedPrompt, ResolvedRecipe, ResolvedTerm, TokenRole,
};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::{BTreeMap, BTreeSet, VecDeque};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BlendSourceSpec {
    pub recipe_id: String,
    pub ratio: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BlendLayerOverride {
    pub role: TokenRole,
    pub sources: Vec<BlendSourceSpec>,
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BlendRequest {
    pub base_recipe_id: String,
    pub sources: Vec<BlendSourceSpec>,
    #[serde(default)]
    pub target_schema_id: Option<String>,
    #[serde(default)]
    pub layer_overrides: Vec<BlendLayerOverride>,
    #[serde(default)]
    pub artist_budget: Option<f64>,
    #[serde(default)]
    pub locked_terms: Vec<String>,
    #[serde(default)]
    pub min_weight: Option<f64>,
    #[serde(default)]
    pub max_weight: Option<f64>,
    #[serde(default = "default_true")]
    pub preserve_non_artist_from_base: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ArtistBlendBreakdown {
    pub canonical: String,
    pub display_name: String,
    pub final_weight: f64,
    pub share: f64,
    pub source_weights: Vec<(String, f64)>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BlendPreviewResult {
    pub positive_nodes: Vec<PromptNode>,
    pub positive_raw: String,
    pub negative_nodes: Vec<PromptNode>,
    pub negative_raw: String,
    pub target_schema_id: String,
    pub params: Map<String, Value>,
    pub rendered_positive: String,
    pub rendered_negative: String,
    pub total_artist_weight: f64,
    pub effective_artist_count: f64,
    pub artist_contributions: Vec<ArtistBlendBreakdown>,
    pub parent_revisions: Vec<(String, String)>,
    pub warnings: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TermDiffEntry {
    pub canonical: String,
    pub display_name: String,
    pub role: TokenRole,
    pub side: PromptSide,
    pub status: String,
    pub weight_a: Option<f64>,
    pub weight_b: Option<f64>,
    pub delta: Option<f64>,
    pub index_a: Option<usize>,
    pub index_b: Option<usize>,
    pub original_a: Option<String>,
    pub original_b: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ParamDiffEntry {
    pub key: String,
    pub label: String,
    pub value_a: Option<Value>,
    pub value_b: Option<Value>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RecipeDiffResult {
    pub recipe_a_id: String,
    pub recipe_b_id: String,
    pub recipe_a_title: String,
    pub recipe_b_title: String,
    pub positive_diffs: Vec<TermDiffEntry>,
    pub negative_diffs: Vec<TermDiffEntry>,
    pub param_diffs: Vec<ParamDiffEntry>,
    pub artist_jaccard: f64,
    pub same_schema: bool,
    pub summary: String,
}

// Project in hundredths. Tighten the bounds inward before rounding so a residual
// cent cannot take an artist outside the requested interval.
pub(crate) fn project_weights<K>(
    targets: &mut BTreeMap<K, f64>,
    budget: f64,
    min: f64,
    max: Option<f64>,
    warnings: &mut Vec<String>,
) -> CoreResult<()> {
    let requested = scaled_weight(budget)?.round();
    let lower = (scaled_weight(min)? - 1e-9).ceil();
    let mut upper = max
        .map(scaled_weight)
        .transpose()?
        .map_or(f64::INFINITY, |w| (w + 1e-9).floor());
    if budget < 0.0 || min < 0.0 || max.is_some_and(|w| w < min) || lower > upper {
        return Err(CoreError::InvalidInput("画师预算或权重上下限无效".into()));
    }
    if targets.is_empty() {
        if requested > 0.0 {
            warnings.push("没有可分配剩余预算的画师，已保留锁定权重。".into());
        }
        return Ok(());
    }
    let n = targets.len() as f64;
    let total = requested.clamp(lower * n, upper * n);
    if total != requested {
        warnings.push("画师预算超出权重上下限允许的范围，已采用最接近的可行预算。".into());
    }
    scaled_weight(total / 100.0)?;
    upper = upper.min(total);
    let mut left = f64::INFINITY;
    let mut right = f64::NEG_INFINITY;
    for w in targets.values_mut() {
        *w = scaled_weight(*w)?;
        left = left.min(*w - upper);
        right = right.max(*w - lower);
    }
    for _ in 0..80 {
        let tau = (left + right) / 2.0;
        let sum: f64 = targets
            .values()
            .map(|w| (w - tau).clamp(lower, upper))
            .sum();
        if sum > total {
            left = tau;
        } else {
            right = tau;
        }
    }
    let mut remaining = total;
    let mut fractions = Vec::new();
    for w in targets.values_mut() {
        let projected = (*w - right).clamp(lower, upper);
        *w = projected.floor();
        remaining -= *w;
        if *w < upper {
            // Ignore sub-nanocent noise from subtracting tau at different magnitudes.
            fractions.push(((projected.fract() * 1e9).round(), w));
        }
    }
    // Stable sort preserves canonical key order for equal remainders.
    fractions.sort_by(|a, b| b.0.total_cmp(&a.0));
    for (_, w) in fractions.into_iter().take(remaining as usize) {
        *w += 1.0;
    }
    for w in targets.values_mut() {
        *w /= 100.0;
    }
    Ok(())
}

fn ratios<'a>(
    sources: &'a [BlendSourceSpec],
    parents: &BTreeMap<String, ResolvedRecipe>,
    artists_only: bool,
    warnings: &mut Vec<String>,
) -> BTreeMap<&'a str, f64> {
    let mut ratios = BTreeMap::new();
    let mut scale = 0.0_f64;
    for s in sources.iter().filter(|s| s.ratio > 0.0) {
        if artists_only && parents[&s.recipe_id].positive.artist_count == 0 {
            warnings.push(format!(
                "卡片「{}」没有活跃的正向画师，已跳过该卡的画师层。",
                s.recipe_id
            ));
            continue;
        }
        scale = scale.max(s.ratio);
        ratios.entry(s.recipe_id.as_str()).or_insert(0.0);
    }
    // Scaling before addition also handles several finite ratios near f64::MAX.
    for s in sources.iter().filter(|s| s.ratio > 0.0) {
        if let Some(ratio) = ratios.get_mut(s.recipe_id.as_str()) {
            *ratio += s.ratio / scale;
        }
    }
    let sum: f64 = ratios.values().sum();
    for ratio in ratios.values_mut() {
        *ratio /= sum;
    }
    ratios
}

fn blend_artists(
    spec: &BlendRequest,
    parents: &BTreeMap<String, ResolvedRecipe>,
    sources: &[BlendSourceSpec],
    locks: &BTreeSet<String>,
    warnings: &mut Vec<String>,
) -> CoreResult<Vec<ArtistBlendBreakdown>> {
    let base = &parents[&spec.base_recipe_id].positive;
    let mut mix = ratios(sources, parents, true, warnings);
    if mix.is_empty() {
        warnings.push("没有可用的来源画师，已回退到基线画师层。".into());
        if base.artist_count > 0 {
            mix.insert(&spec.base_recipe_id, 1.0);
        }
    }
    let mut names = BTreeMap::new();
    let mut source_weights: BTreeMap<String, Vec<_>> = BTreeMap::new();
    let mut free = BTreeMap::<String, f64>::new();
    let mut energy = 0.0;
    for (id, lambda) in mix {
        let prompt = &parents[id].positive;
        energy += lambda * prompt.total_artist_weight;
        for t in prompt.terms.iter().filter(|t| t.is_active_artist()) {
            names.entry(&t.canonical).or_insert(&t.display_name);
        }
        for (key, w) in artist_weights(&prompt.terms)? {
            *free.entry(key.clone()).or_default() += lambda * (w / prompt.total_artist_weight);
            source_weights
                .entry(key)
                .or_default()
                .push((id.to_owned(), w));
        }
    }
    let budget = spec.artist_budget.unwrap_or(energy);
    scaled_weight(budget)?;
    if budget < 0.0 {
        return Err(CoreError::InvalidInput("画师预算不能为负数".into()));
    }
    let mut locked = artist_weights(&base.terms)?;
    locked.retain(|key, _| locks.contains(key));
    for t in base.terms.iter().filter(|t| t.is_active_artist()) {
        names.insert(&t.canonical, &t.display_name);
    }
    for key in locks {
        if !base.terms.iter().any(|t| &t.canonical == key && t.enabled) {
            warnings.push(format!("基线卡中没有启用的「{key}」，无法锁定。"));
        }
    }
    free.retain(|key, _| !locked.contains_key(key));
    for share in free.values_mut() {
        *share *= budget;
    }
    let remaining = round_weight(budget)? - round_weight(locked.values().sum())?;
    if remaining < 0.0 {
        warnings.push("锁定画师权重已超过预算，已保留锁定值并将剩余预算设为零。".into());
        free.clear();
    }
    project_weights(
        &mut free,
        remaining.max(0.0),
        spec.min_weight.unwrap_or(0.0),
        spec.max_weight,
        warnings,
    )?;
    free.extend(locked);
    free.retain(|_, w| *w > 0.0);
    let total = round_weight(free.values().sum())?;
    Ok(free
        .into_iter()
        .map(|(key, w)| ArtistBlendBreakdown {
            display_name: names[&key].clone(),
            final_weight: w,
            share: w / total,
            source_weights: source_weights.remove(&key).unwrap_or_default(),
            canonical: key,
        })
        .collect())
}

fn mix_layer(
    parents: &BTreeMap<String, ResolvedRecipe>,
    sources: &[BlendSourceSpec],
    include: impl Fn(TokenRole) -> bool,
    locks: &BTreeSet<String>,
    warnings: &mut Vec<String>,
) -> CoreResult<Vec<ResolvedTerm>> {
    let mut terms = BTreeMap::new();
    for (id, lambda) in ratios(sources, parents, false, warnings) {
        for t in &parents[id].positive.terms {
            if t.enabled && include(t.role) && !locks.contains(&t.canonical) {
                let entry = terms
                    .entry(t.canonical.as_str())
                    .or_insert_with(|| ResolvedTerm {
                        weight: 0.0,
                        ..t.clone()
                    });
                entry.weight += lambda * t.weight;
            }
        }
    }
    terms
        .into_values()
        .map(|mut t| {
            t.weight = round_weight(t.weight)?;
            Ok(t)
        })
        .collect()
}

pub fn blend_preview(db: &VaultDb, spec: &BlendRequest) -> CoreResult<BlendPreviewResult> {
    if spec
        .sources
        .iter()
        .chain(spec.layer_overrides.iter().flat_map(|l| &l.sources))
        .any(|s| !s.ratio.is_finite() || s.ratio < 0.0)
    {
        return Err(CoreError::InvalidInput("混合比例必须为非负有限数值".into()));
    }
    let known = collect_vault_known_artists(db)?;
    let mut warnings = vec![];
    let mut parents = BTreeMap::new();
    let layers: BTreeMap<_, _> = spec
        .layer_overrides
        .iter()
        .map(|layer| (layer.role, layer.sources.as_slice()))
        .collect();
    let sources = spec
        .sources
        .iter()
        .chain(layers.values().flat_map(|s| s.iter()));
    for id in std::iter::once(&spec.base_recipe_id)
        .chain(sources.filter(|s| s.ratio > 0.0).map(|s| &s.recipe_id))
    {
        if !parents.contains_key(id) {
            parents.insert(id.clone(), ResolvedRecipe::load(db, id, &known)?);
        }
    }
    let base = &parents[&spec.base_recipe_id];
    let schema_id = spec
        .target_schema_id
        .as_ref()
        .unwrap_or(&base.recipe.schema_id);
    let schema = db
        .get_schema(schema_id)?
        .filter(|s| !s.deleted)
        .ok_or_else(|| CoreError::NotFound(format!("Schema {schema_id}")))?;
    let params = if schema_id == &base.recipe.schema_id {
        base.recipe.params.clone()
    } else {
        VaultDb::params_for_schema(&base.recipe, &schema)
    };
    let locks = spec.locked_terms.iter().map(|s| canonical(s)).collect();
    let artist_sources = layers
        .get(&TokenRole::Artist)
        .copied()
        .unwrap_or(&spec.sources);
    let artist_contributions =
        blend_artists(spec, &parents, artist_sources, &locks, &mut warnings)?;
    let mut terms: Vec<_> = base
        .positive
        .terms
        .iter()
        .filter(|t| {
            if t.role == TokenRole::Artist {
                !t.is_active_artist()
            } else {
                locks.contains(&t.canonical)
                    || (spec.preserve_non_artist_from_base && !layers.contains_key(&t.role))
            }
        })
        .cloned()
        .collect();
    if !spec.preserve_non_artist_from_base {
        terms.extend(mix_layer(
            &parents,
            &spec.sources,
            |r| r != TokenRole::Artist && !layers.contains_key(&r),
            &locks,
            &mut warnings,
        )?);
    }
    for (&role, sources) in &layers {
        if role != TokenRole::Artist {
            terms.extend(mix_layer(
                &parents,
                sources,
                |r| r == role,
                &locks,
                &mut warnings,
            )?);
        }
    }
    terms.extend(
        artist_contributions
            .iter()
            .map(|a| ResolvedTerm::artist(&a.display_name, a.final_weight)),
    );
    let (total_artist_weight, effective_artist_count) = concentration(&artist_weights(&terms)?)?;
    let positive_nodes = preview_nodes(&terms);
    let negative_nodes = recipe_nodes(db, &base.recipe, PromptSide::Negative)?.into_owned();
    let syntax = schema.default_syntax;
    let parent_revisions = parents
        .iter()
        .map(|(id, p)| (id.clone(), p.revision.clone()))
        .collect();
    Ok(BlendPreviewResult {
        positive_raw: nodes_to_editable_raw(&positive_nodes, syntax)?,
        negative_raw: nodes_to_editable_raw(&negative_nodes, syntax)?,
        rendered_positive: db.render_copy_nodes(&positive_nodes, syntax, TargetSyntax::AsIs)?,
        rendered_negative: db.render_copy_nodes(
            &preview_nodes(&base.negative.terms),
            syntax,
            TargetSyntax::AsIs,
        )?,
        positive_nodes,
        negative_nodes,
        target_schema_id: schema.id,
        params,
        total_artist_weight,
        effective_artist_count,
        artist_contributions,
        parent_revisions,
        warnings,
    })
}

pub(crate) fn diff_terms(a: &ResolvedPrompt, b: &ResolvedPrompt) -> CoreResult<Vec<TermDiffEntry>> {
    // Match repeated tokens by occurrence on each side. A change in spelling or
    // a move can then be inspected without losing either original position.
    let mut positions = BTreeMap::new();
    for (i, term) in b.terms.iter().enumerate().filter(|(_, t)| t.enabled) {
        positions
            .entry(&term.canonical)
            .or_insert_with(VecDeque::new)
            .push_back(i);
    }
    let mut result = Vec::new();
    let mut matched = vec![false; b.terms.len()];
    for (i, t) in a.terms.iter().enumerate().filter(|(_, t)| t.enabled) {
        let index_b = positions
            .get_mut(&t.canonical)
            .and_then(VecDeque::pop_front);
        let other = index_b.map(|j| {
            matched[j] = true;
            &b.terms[j]
        });
        let delta = other
            .map(|u| round_weight(u.weight - t.weight))
            .transpose()?;
        let status = match delta {
            None => "removed",
            Some(0.0) => "unchanged",
            Some(_) => "weight_changed",
        };
        result.push(TermDiffEntry {
            canonical: t.canonical.clone(),
            display_name: t.display_name.clone(),
            role: t.role,
            side: t.side,
            status: status.into(),
            weight_a: Some(t.weight),
            weight_b: other.map(|u| u.weight),
            delta,
            index_a: Some(i),
            index_b,
            original_a: Some(t.original.clone()),
            original_b: other.map(|u| u.original.clone()),
        });
    }
    for (j, t) in b
        .terms
        .iter()
        .enumerate()
        .filter(|(j, t)| t.enabled && !matched[*j])
    {
        result.push(TermDiffEntry {
            canonical: t.canonical.clone(),
            display_name: t.display_name.clone(),
            role: t.role,
            side: t.side,
            status: "added".into(),
            weight_a: None,
            weight_b: Some(t.weight),
            delta: None,
            index_a: None,
            index_b: Some(j),
            original_a: None,
            original_b: Some(t.original.clone()),
        });
    }
    Ok(result)
}

pub fn diff_recipes(
    db: &VaultDb,
    recipe_a_id: &str,
    recipe_b_id: &str,
) -> CoreResult<RecipeDiffResult> {
    let known = collect_vault_known_artists(db)?;
    let a = ResolvedRecipe::load(db, recipe_a_id, &known)?;
    let b = ResolvedRecipe::load(db, recipe_b_id, &known)?;
    let positive_diffs = diff_terms(&a.positive, &b.positive)?;
    let negative_diffs = diff_terms(&a.negative, &b.negative)?;
    let weights_a = artist_weights(&a.positive.terms)?;
    let weights_b = artist_weights(&b.positive.terms)?;
    let artist_jaccard = crate::semantic::weighted_jaccard(&weights_a, &weights_b)?.score();

    let mut labels = BTreeMap::new();
    for schema_id in [&a.recipe.schema_id, &b.recipe.schema_id] {
        if let Some(schema) = db.get_schema(schema_id)? {
            for field in schema.fields {
                labels.entry(field.key).or_insert(field.label);
            }
        }
    }
    let keys: BTreeSet<_> = a
        .recipe
        .params
        .keys()
        .chain(b.recipe.params.keys())
        .collect();
    let mut param_diffs = vec![];
    for key in keys {
        let value_a = a.recipe.params.get(key);
        let value_b = b.recipe.params.get(key);
        if value_a != value_b {
            param_diffs.push(ParamDiffEntry {
                key: key.clone(),
                label: labels.get(key).unwrap_or(key).clone(),
                value_a: value_a.cloned(),
                value_b: value_b.cloned(),
            });
        }
    }
    let count = |status| {
        positive_diffs
            .iter()
            .chain(&negative_diffs)
            .filter(|t| t.status == status)
            .count()
    };
    let summary = format!(
        "新增 {} 个词条，移除 {} 个，权重变化 {} 个，参数变化 {} 项，画师加权相似度 {:.1}%。",
        count("added"),
        count("removed"),
        count("weight_changed"),
        param_diffs.len(),
        artist_jaccard * 100.0
    );
    Ok(RecipeDiffResult {
        recipe_a_id: a.recipe.id,
        recipe_b_id: b.recipe.id,
        recipe_a_title: a.recipe.title,
        recipe_b_title: b.recipe.title,
        positive_diffs,
        negative_diffs,
        param_diffs,
        artist_jaccard,
        same_schema: a.recipe.schema_id == b.recipe.schema_id,
        summary,
    })
}
