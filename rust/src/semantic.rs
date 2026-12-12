use crate::db::VaultDb;
use crate::media::sha256_hex;
use crate::models::{CoreError, CoreResult, PromptNode, RecipeFilter, StyleRecipe};
use crate::prompt_ast::{parse_raw_to_nodes, round_weight, weight_hundredths, ExpansionBudget};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::borrow::Cow;
use std::collections::{BTreeMap, HashSet};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TokenRole {
    Artist,
    Quality,
    Aesthetic,
    Lighting,
    Medium,
    Composition,
    Color,
    Lora,
    Subject,
    Unknown,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PromptSide {
    Positive,
    Negative,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ResolvedTerm {
    pub original: String,
    pub canonical: String,
    pub display_name: String,
    pub role: TokenRole,
    pub side: PromptSide,
    pub weight: f64,
    pub enabled: bool,
    /// Snippet IDs, from the outermost reference to the immediate parent.
    pub source_path: Vec<String>,
    pub node_index: usize,
    pub from_snippet_id: Option<String>,
    pub from_snippet_name: Option<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct ResolvedPrompt {
    pub terms: Vec<ResolvedTerm>,
    pub dependencies: Vec<String>,
    pub missing_snippets: Vec<String>,
    pub cyclic_snippets: Vec<String>,
    pub depth_truncated: bool,
    pub content_hash: String,
    pub artist_count: usize,
    pub total_artist_weight: f64,
    pub effective_artist_count: f64,
    pub role_counts: BTreeMap<String, usize>,
}

pub(crate) fn explicit_artist(text: &str) -> Option<&str> {
    let text = text.trim();
    text.strip_prefix('@')
        .or_else(|| {
            text.split_once(':')
                .filter(|(prefix, _)| prefix.trim().eq_ignore_ascii_case("artist"))
                .map(|(_, name)| name)
        })
        .map(str::trim)
        .filter(|name| !name.is_empty())
}

pub(crate) fn canonical(text: &str) -> String {
    explicit_artist(text)
        .unwrap_or(text)
        .replace('_', " ")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase()
}

const NON_BOOST_QUALITY: &[&str] = &["low quality", "worst quality", "lowres", "normal quality"];

fn role(key: &str, artist: bool) -> TokenRole {
    use TokenRole::*;
    if artist {
        return Artist;
    }
    if key.starts_with("<lora:") && key.ends_with('>') {
        return Lora;
    }
    match key {
        "masterpiece" | "best quality" | "high quality" | "great quality" | "amazing quality"
        | "very high quality" | "absurdres" | "highres" | "ultra detailed" | "4k" | "8k" => Quality,
        _ if NON_BOOST_QUALITY.contains(&key) => Quality,
        "aesthetic" | "very aesthetic" | "highly aesthetic" | "absurdly aesthetic"
        | "beautiful" | "anime" | "anime style" | "realistic" | "photorealistic"
        | "semi-realistic" | "minimalism" | "intricate details" | "detailed" | "dreamy"
        | "dark theme" | "thick outlines" | "lineless" | "vintage" => Aesthetic,
        "lighting"
        | "soft lighting"
        | "natural lighting"
        | "dramatic lighting"
        | "backlight"
        | "backlighting"
        | "rim light"
        | "rim lighting"
        | "volumetric lighting"
        | "sunlight"
        | "cinematic lighting"
        | "ambient light"
        | "bright"
        | "golden hour"
        | "glow"
        | "soft light"
        | "neon lights"
        | "god rays" => Lighting,
        "watercolor"
        | "watercolor (medium)"
        | "oil painting"
        | "acrylic paint (medium)"
        | "digital art"
        | "digital painting"
        | "digital illustration"
        | "illustration"
        | "traditional media"
        | "sketch"
        | "pencil sketch"
        | "lineart"
        | "line art"
        | "ink"
        | "impasto"
        | "pixel art"
        | "3d"
        | "photo"
        | "cel shading" => Medium,
        "portrait" | "upper body" | "lower body" | "full body" | "close-up" | "close up"
        | "wide shot" | "cowboy shot" | "from above" | "from below" | "from side" | "profile"
        | "looking at viewer" | "dynamic angle" | "dutch angle" | "depth of field"
        | "simple background" | "centered" | "symmetry" | "rule of thirds" => Composition,
        "monochrome" | "full color" | "greyscale" | "grayscale" | "colorful" | "flat color"
        | "pastel colors" | "pastel color" | "pastel" | "vibrant colors" | "muted colors"
        | "warm colors" | "cool colors" | "limited palette" | "sepia" | "high contrast"
        | "black and white" | "saturated" | "desaturated" => Color,
        "1girl" | "1boy" | "solo" | "2girls" | "2boys" | "3girls" | "3boys" | "multiple girls"
        | "multiple boys" | "chibi" | "couple" | "scenery" | "no humans" | "girl" | "boy"
        | "woman" | "man" | "cat" | "dog" | "landscape" | "solo focus" => Subject,
        _ => Unknown,
    }
}

impl ResolvedTerm {
    pub(crate) fn is_quality_boost(&self) -> bool {
        self.enabled
            && self.role == TokenRole::Quality
            && self.weight > 0.0
            && !NON_BOOST_QUALITY.contains(&self.canonical.as_str())
    }

    pub(crate) fn is_active_artist(&self) -> bool {
        self.side == PromptSide::Positive
            && self.enabled
            && self.role == TokenRole::Artist
            && self.weight > 0.0
    }

    pub(crate) fn artist(name: &str, weight: f64) -> Self {
        Self {
            original: format!("artist:{name}"),
            canonical: canonical(name),
            display_name: name.to_owned(),
            role: TokenRole::Artist,
            side: PromptSide::Positive,
            weight,
            enabled: true,
            source_path: vec![],
            node_index: 0,
            from_snippet_id: None,
            from_snippet_name: None,
        }
    }
}

pub(crate) fn preview_nodes(terms: &[ResolvedTerm]) -> Vec<PromptNode> {
    terms
        .iter()
        .enumerate()
        .map(|(i, t)| PromptNode::Token {
            id: format!("preview-{i}"),
            text: t.original.clone(),
            weight: t.weight,
            enabled: t.enabled,
        })
        .collect()
}

pub(crate) fn artist_weights(terms: &[ResolvedTerm]) -> CoreResult<BTreeMap<String, f64>> {
    let mut weights = BTreeMap::<String, i128>::new();
    for t in terms.iter().filter(|t| t.is_active_artist()) {
        *weights.entry(t.canonical.clone()).or_default() +=
            i128::from(weight_hundredths(t.weight)?);
    }
    weights
        .into_iter()
        .map(|(key, cents)| Ok((key, round_weight(cents as f64 / 100.0)?)))
        .collect()
}

pub(crate) struct ArtistOverlap {
    pub intersection: i128,
    pub union: i128,
}

impl ArtistOverlap {
    pub fn score(&self) -> f64 {
        if self.union == 0 {
            1.0
        } else {
            self.intersection as f64 / self.union as f64
        }
    }
}

pub(crate) fn weighted_jaccard(
    a: &BTreeMap<String, f64>,
    b: &BTreeMap<String, f64>,
) -> CoreResult<ArtistOverlap> {
    let (mut intersection, mut union) = (0, 0);
    for (key, &weight) in a {
        let weight = weight_hundredths(weight)?;
        let other = weight_hundredths(b.get(key).copied().unwrap_or_default())?;
        intersection += i128::from(weight.min(other));
        union += i128::from(weight.max(other));
    }
    for (key, &weight) in b {
        if !a.contains_key(key) {
            union += i128::from(weight_hundredths(weight)?);
        }
    }
    Ok(ArtistOverlap {
        intersection,
        union,
    })
}

pub(crate) fn concentration(weights: &BTreeMap<String, f64>) -> CoreResult<(f64, f64)> {
    let total = round_weight(weights.values().sum())?;
    if total <= 0.0 {
        return Ok((0.0, 0.0));
    }
    let hhi = weights.values().map(|w| (w / total).powi(2)).sum::<f64>();
    Ok((total, 1.0 / hhi))
}

pub(crate) fn collect_explicit(nodes: &[PromptNode], known: &mut HashSet<String>) {
    for node in nodes {
        if let PromptNode::Token { text, .. } = node {
            if explicit_artist(text).is_some() {
                known.insert(canonical(text));
            }
        }
    }
}

pub fn collect_vault_known_artists(db: &VaultDb) -> CoreResult<HashSet<String>> {
    known_artists_except(db, None)
}

pub(crate) fn known_artists_except(
    db: &VaultDb,
    except: Option<&str>,
) -> CoreResult<HashSet<String>> {
    let mut known = HashSet::new();
    for recipe in db.list_recipes(&RecipeFilter::default(), false)? {
        if Some(recipe.id.as_str()) == except {
            continue;
        }
        for side in [PromptSide::Positive, PromptSide::Negative] {
            collect_explicit(&recipe_nodes(db, &recipe, side)?, &mut known);
        }
    }
    for snippet in db.list_snippets(None, None, false)? {
        if snippet.nodes.is_empty() {
            collect_explicit(
                &parse_raw_to_nodes(&snippet.raw_text, &|_| None)?,
                &mut known,
            );
        } else {
            collect_explicit(&snippet.nodes, &mut known);
        }
    }
    Ok(known)
}

pub(crate) fn recipe_nodes<'a>(
    db: &VaultDb,
    recipe: &'a StyleRecipe,
    side: PromptSide,
) -> CoreResult<Cow<'a, [PromptNode]>> {
    let (nodes, raw) = match side {
        PromptSide::Positive => (&recipe.positive_nodes, &recipe.positive_raw),
        PromptSide::Negative => (&recipe.negative_nodes, &recipe.negative_raw),
    };
    if nodes.is_empty() && !raw.is_empty() {
        Ok(Cow::Owned(parse_raw_to_nodes(raw, &|q| {
            db.lookup_snippet_meta(q)
        })?))
    } else {
        Ok(Cow::Borrowed(nodes))
    }
}

fn push_unique(list: &mut Vec<String>, id: &str) {
    if !list.iter().any(|v| v == id) {
        list.push(id.to_owned());
    }
}

struct Resolver<'a> {
    db: &'a VaultDb,
    side: PromptSide,
    known: &'a HashSet<String>,
    path: Vec<String>,
    missing_names: &'a mut BTreeMap<String, String>,
    result: ResolvedPrompt,
    budget: ExpansionBudget,
}

impl Resolver<'_> {
    fn visit(
        &mut self,
        nodes: &[PromptNode],
        parent_weight: f64,
        parent_enabled: bool,
        parent_name: Option<&str>,
    ) -> CoreResult<()> {
        if self.path.len() > 4 {
            self.result.depth_truncated = true;
            return Ok(());
        }
        for (node_index, node) in nodes.iter().enumerate() {
            self.budget.visit(node)?;
            let (PromptNode::Token { weight, .. } | PromptNode::SnippetRef { weight, .. }) = node;
            let effective = round_weight(parent_weight * weight)?;
            let enabled = parent_enabled && node.is_enabled();
            match node {
                PromptNode::Token { text, .. } => {
                    let key = canonical(text);
                    if key.is_empty() {
                        continue;
                    }
                    let artist = explicit_artist(text);
                    self.result.terms.push(ResolvedTerm {
                        original: text.clone(),
                        role: role(&key, artist.is_some() || self.known.contains(&key)),
                        canonical: key,
                        display_name: artist.unwrap_or(text.trim()).to_owned(),
                        side: self.side,
                        weight: effective,
                        enabled,
                        source_path: self.path.clone(),
                        node_index,
                        from_snippet_id: self.path.last().cloned(),
                        from_snippet_name: parent_name.map(str::to_owned),
                    });
                }
                PromptNode::SnippetRef {
                    snippet_id,
                    fallback_name,
                    fallback_raw,
                    ..
                } => {
                    if !snippet_id.is_empty() {
                        push_unique(&mut self.result.dependencies, snippet_id);
                        if let Some(start) = self.path.iter().position(|id| id == snippet_id) {
                            for id in &self.path[start..] {
                                push_unique(&mut self.result.cyclic_snippets, id);
                            }
                            continue;
                        }
                    }
                    let snippet = self.db.get_snippet(snippet_id)?.filter(|s| !s.deleted);
                    let (name, mut children, raw) = if let Some(s) = snippet {
                        (s.name, s.nodes, s.raw_text)
                    } else {
                        let key = if snippet_id.is_empty() {
                            fallback_name
                        } else {
                            snippet_id
                        };
                        push_unique(&mut self.result.missing_snippets, key);
                        self.missing_names
                            .insert(key.clone(), fallback_name.clone());
                        (fallback_name.clone(), vec![], fallback_raw.clone())
                    };
                    if children.is_empty() && !raw.trim().is_empty() {
                        children = parse_raw_to_nodes(&raw, &|q| self.db.lookup_snippet_meta(q))?;
                    }
                    if !children.is_empty() {
                        self.path.push(snippet_id.clone());
                        self.visit(&children, effective, enabled, Some(&name))?;
                        self.path.pop();
                    }
                }
            }
        }
        Ok(())
    }
}

pub(crate) fn content_hash(side: PromptSide, terms: &[ResolvedTerm]) -> String {
    let items: Vec<_> = terms
        .iter()
        .map(|t| (&t.canonical, t.role, t.weight, t.enabled))
        .collect();
    sha256_hex(&serde_json::to_vec(&(side, items)).expect("serializable semantic primitives"))
}

pub(crate) fn resolve_with_names(
    db: &VaultDb,
    nodes: &[PromptNode],
    side: PromptSide,
    known: &HashSet<String>,
    missing_names: &mut BTreeMap<String, String>,
) -> CoreResult<ResolvedPrompt> {
    let mut resolver = Resolver {
        db,
        side,
        known,
        path: vec![],
        missing_names,
        result: ResolvedPrompt::default(),
        budget: ExpansionBudget::default(),
    };
    resolver.visit(nodes, 1.0, true, None)?;
    let mut result = resolver.result;
    result.content_hash = content_hash(side, &result.terms);
    for term in result.terms.iter().filter(|t| t.enabled) {
        let key = format!("{:?}", term.role).to_ascii_lowercase();
        *result.role_counts.entry(key).or_default() += 1;
    }
    let weights = artist_weights(&result.terms)?;
    result.artist_count = weights.len();
    (result.total_artist_weight, result.effective_artist_count) = concentration(&weights)?;
    Ok(result)
}

pub fn resolve_nodes(
    db: &VaultDb,
    nodes: &[PromptNode],
    side: PromptSide,
    known_artists: &HashSet<String>,
) -> CoreResult<ResolvedPrompt> {
    resolve_with_names(db, nodes, side, known_artists, &mut BTreeMap::new())
}

pub fn resolve_recipe_side(
    db: &VaultDb,
    recipe: &StyleRecipe,
    side: PromptSide,
    known_artists: &HashSet<String>,
) -> CoreResult<ResolvedPrompt> {
    resolve_nodes(db, &recipe_nodes(db, recipe, side)?, side, known_artists)
}

pub(crate) fn revision(
    schema: &str,
    positive: &str,
    negative: &str,
    params: &Map<String, Value>,
) -> CoreResult<String> {
    Ok(sha256_hex(&serde_json::to_vec(&(
        schema, positive, negative, params,
    ))?))
}

pub(crate) struct ResolvedRecipe {
    pub recipe: StyleRecipe,
    pub positive: ResolvedPrompt,
    pub negative: ResolvedPrompt,
    pub revision: String,
}

impl ResolvedRecipe {
    pub fn load(db: &VaultDb, id: &str, known: &HashSet<String>) -> CoreResult<Self> {
        let recipe = db
            .get_recipe(id)?
            .filter(|r| !r.deleted)
            .ok_or_else(|| CoreError::NotFound(format!("Recipe {id}")))?;
        let positive = resolve_recipe_side(db, &recipe, PromptSide::Positive, known)?;
        let negative = resolve_recipe_side(db, &recipe, PromptSide::Negative, known)?;
        let revision = revision(
            &recipe.schema_id,
            &positive.content_hash,
            &negative.content_hash,
            &recipe.params,
        )?;
        Ok(Self {
            recipe,
            positive,
            negative,
            revision,
        })
    }
}
