use crate::db::VaultDb;
use crate::models::{CoreError, CoreResult, StyleRecipe};
use crate::semantic::{canonical, collect_vault_known_artists, ResolvedRecipe};
use rusqlite::params;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashSet};
use uuid::Uuid;

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct RecipeRefSummary {
    pub recipe_id: String,
    pub title: String,
    pub schema_id: String,
    pub deleted: bool,
}

fn recipe_ref(row: &rusqlite::Row<'_>) -> rusqlite::Result<RecipeRefSummary> {
    Ok(RecipeRefSummary {
        recipe_id: row.get(0)?,
        title: row.get(1)?,
        schema_id: row.get(2)?,
        deleted: row.get(3)?,
    })
}

#[derive(Debug, Serialize)]
pub struct SnippetImpactReport {
    pub snippet_id: String,
    pub affected_count: usize,
    pub recipes: Vec<RecipeRefSummary>,
}

pub fn snippet_impact(db: &VaultDb, snippet_id: &str) -> CoreResult<SnippetImpactReport> {
    db.ensure_recipe_indexes()?;
    let mut stmt = db.conn.prepare(
        "SELECT r.id, r.title, r.schema_id, r.deleted FROM recipe_dependencies d
         JOIN recipes r ON d.recipe_id=r.id WHERE d.snippet_id=?1 AND NOT r.deleted
         ORDER BY r.updated_at DESC, r.id",
    )?;
    let recipes = stmt
        .query_map([snippet_id], recipe_ref)?
        .collect::<Result<Vec<_>, _>>()?;
    Ok(SnippetImpactReport {
        snippet_id: snippet_id.into(),
        affected_count: recipes.len(),
        recipes,
    })
}

#[derive(Debug, Serialize)]
pub struct ArtistNodeSummary {
    pub artist_key: String,
    pub display_name: String,
    pub recipe_count: usize,
    pub avg_weight: f64,
    pub min_weight: f64,
    pub max_weight: f64,
    pub top_partners: Vec<String>,
    pub recipe_ids: Vec<String>,
}

#[derive(Debug, Serialize)]
pub struct ArtistPartnerEdge {
    pub artist_key: String,
    pub display_name: String,
    pub co_count: usize,
    pub lift: f64,
    pub score: f64,
    pub avg_weight: f64,
    pub recipe_ids: Vec<String>,
}

#[derive(Debug, Serialize)]
pub struct ArtistDetailReport {
    pub artist: ArtistNodeSummary,
    pub recipes: Vec<RecipeRefSummary>,
    pub partners: Vec<ArtistPartnerEdge>,
}

#[derive(Default)]
struct Artist {
    display_name: String,
    weights: BTreeMap<String, f64>,
}

#[derive(Default)]
struct ArtistGraph {
    recipes: BTreeMap<String, RecipeRefSummary>,
    artists: BTreeMap<String, Artist>,
    by_recipe: BTreeMap<String, Vec<String>>,
}

impl ArtistGraph {
    fn load(db: &VaultDb, platform: Option<&str>, schema_id: Option<&str>) -> CoreResult<Self> {
        db.ensure_recipe_indexes()?;
        // Keep cards with zero artists in the denominator of Lift.
        let mut stmt = db.conn.prepare(
            "SELECT r.id,r.title,r.schema_id,r.deleted,a.artist_key,a.display_name,a.effective_weight
             FROM recipes r LEFT JOIN schemas s ON r.schema_id=s.id
             LEFT JOIN recipe_artists a ON a.recipe_id=r.id WHERE NOT r.deleted
             AND (?1 IS NULL OR s.platform=?1) AND (?2 IS NULL OR r.schema_id=?2)
             ORDER BY r.id,a.artist_key")?;
        let mut rows = stmt.query(params![
            platform.filter(|v| !v.is_empty()),
            schema_id.filter(|v| !v.is_empty())
        ])?;
        let mut graph = Self::default();
        while let Some(row) = rows.next()? {
            let recipe = recipe_ref(row)?;
            let id = recipe.recipe_id.clone();
            graph.recipes.entry(id.clone()).or_insert(recipe);
            if let Some(key) = row.get::<_, Option<String>>(4)? {
                let artist = graph.artists.entry(key.clone()).or_default();
                if artist.display_name.is_empty() {
                    artist.display_name = row.get(5)?;
                }
                artist.weights.insert(id.clone(), row.get(6)?);
                graph.by_recipe.entry(id).or_default().push(key);
            }
        }
        Ok(graph)
    }

    fn summarize(&self, key: &str) -> (ArtistNodeSummary, Vec<ArtistPartnerEdge>) {
        let artist = &self.artists[key];
        let weights = &artist.weights;
        let mut pairs: BTreeMap<&str, Vec<String>> = BTreeMap::new();
        for id in weights.keys() {
            for partner in &self.by_recipe[id] {
                if partner != key {
                    pairs.entry(partner).or_default().push(id.clone());
                }
            }
        }
        let mut partners: Vec<_> = pairs
            .into_iter()
            .map(|(key, ids)| {
                let other = &self.artists[key];
                let co = ids.len() as f64;
                let lift = self.recipes.len() as f64 * co
                    / (weights.len() as f64 * other.weights.len() as f64);
                ArtistPartnerEdge {
                    artist_key: key.into(),
                    display_name: other.display_name.clone(),
                    co_count: ids.len(),
                    lift,
                    score: co / (co + 5.0) * lift.log2(),
                    avg_weight: ids.iter().map(|id| other.weights[id]).sum::<f64>() / co,
                    recipe_ids: ids,
                }
            })
            .collect();
        partners.sort_by(|a, b| {
            b.score
                .total_cmp(&a.score)
                .then_with(|| b.co_count.cmp(&a.co_count))
                .then_with(|| a.artist_key.cmp(&b.artist_key))
        });
        let node = ArtistNodeSummary {
            artist_key: key.into(),
            display_name: artist.display_name.clone(),
            recipe_count: weights.len(),
            avg_weight: weights.values().sum::<f64>() / weights.len() as f64,
            min_weight: weights.values().copied().fold(f64::INFINITY, f64::min),
            max_weight: weights.values().copied().fold(0.0, f64::max),
            top_partners: partners
                .iter()
                .take(3)
                .map(|p| p.display_name.clone())
                .collect(),
            recipe_ids: weights.keys().cloned().collect(),
        };
        (node, partners)
    }
}

pub fn list_artist_graph(
    db: &VaultDb,
    platform: Option<&str>,
    schema_id: Option<&str>,
    query: Option<&str>,
    limit: Option<usize>,
) -> CoreResult<Vec<ArtistNodeSummary>> {
    let graph = ArtistGraph::load(db, platform, schema_id)?;
    let query = canonical(query.unwrap_or_default());
    let mut nodes: Vec<_> = graph
        .artists
        .iter()
        .filter(|(key, _)| key.contains(&query))
        .collect();
    nodes.sort_by(|(ka, a), (kb, b)| {
        b.weights
            .len()
            .cmp(&a.weights.len())
            .then_with(|| ka.cmp(kb))
    });
    Ok(nodes
        .into_iter()
        .take(limit.unwrap_or(100))
        .map(|(key, _)| graph.summarize(key).0)
        .collect())
}

pub fn artist_neighbors(
    db: &VaultDb,
    artist_key: &str,
    platform: Option<&str>,
    schema_id: Option<&str>,
    limit: Option<usize>,
) -> CoreResult<ArtistDetailReport> {
    let graph = ArtistGraph::load(db, platform, schema_id)?;
    let key = canonical(artist_key);
    if !graph.artists.contains_key(&key) {
        return Err(CoreError::NotFound(format!("画师 {artist_key}")));
    }
    let (artist, mut partners) = graph.summarize(&key);
    partners.truncate(limit.unwrap_or(50));
    let recipes = artist
        .recipe_ids
        .iter()
        .map(|id| graph.recipes[id].clone())
        .collect();
    Ok(ArtistDetailReport {
        artist,
        recipes,
        partners,
    })
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct DerivationParent {
    pub recipe_id: String,
    #[serde(default)]
    pub revision: Option<String>,
    #[serde(default)]
    pub ratio: Option<f64>,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct DerivationEvent {
    pub event_id: String,
    pub child_id: String,
    pub child_revision: String,
    pub operation: String,
    pub parents: Vec<DerivationParent>,
    pub note: Option<String>,
    pub created_at: i64,
}

#[derive(Debug, Serialize)]
pub struct DerivedRecipe {
    pub recipe: StyleRecipe,
    pub event: DerivationEvent,
}

#[derive(Debug, Serialize)]
pub struct LineageLink {
    #[serde(flatten)]
    pub recipe: RecipeRefSummary,
    pub revision: String,
    pub ratio: Option<f64>,
    pub event_id: String,
    pub operation: String,
    pub note: Option<String>,
    pub created_at: i64,
}

#[derive(Debug, Serialize)]
pub struct RecipeLineageReport {
    pub recipe_id: String,
    pub parents: Vec<LineageLink>,
    pub children: Vec<LineageLink>,
}

// Called within the same immediate transaction as the card insert. Requiring a
// fresh child ID and existing parents makes cycles impossible by construction.
pub(crate) fn insert_derived(
    db: &VaultDb,
    recipe: StyleRecipe,
    operation: &str,
    mut parents: Vec<DerivationParent>,
    note: Option<String>,
) -> CoreResult<DerivedRecipe> {
    if recipe.deleted || db.get_recipe(&recipe.id)?.is_some() {
        return Err(CoreError::InvalidInput(
            "派生卡片必须使用新的 ID 且处于活跃状态".into(),
        ));
    }
    if parents.is_empty() && operation != "archaeology" {
        return Err(CoreError::InvalidInput("请指定父卡片".into()));
    }
    let known = collect_vault_known_artists(db)?;
    let mut seen = HashSet::new();
    for parent in &mut parents {
        if !seen.insert(parent.recipe_id.clone()) {
            return Err(CoreError::InvalidInput("不能重复引用同一父卡片".into()));
        }
        let current = ResolvedRecipe::load(db, &parent.recipe_id, &known)?;
        if parent
            .revision
            .as_ref()
            .is_some_and(|v| v != &current.revision)
        {
            return Err(CoreError::InvalidInput(format!(
                "父卡片 {} 已发生变化，请重新预览",
                parent.recipe_id
            )));
        }
        parent.revision = Some(current.revision);
    }
    db.write_recipe(&recipe)?;
    let child = ResolvedRecipe::load(db, &recipe.id, &collect_vault_known_artists(db)?)?;
    let event = DerivationEvent {
        event_id: Uuid::new_v4().to_string(),
        child_id: recipe.id.clone(),
        child_revision: child.revision,
        operation: operation.into(),
        parents,
        note,
        created_at: recipe.updated_at,
    };
    db.conn.execute(
        "INSERT INTO derivation_events(event_id,child_id,child_revision,operation,parents_json,note,created_at)
         VALUES (?1,?2,?3,?4,?5,?6,?7)",
        params![event.event_id,event.child_id,event.child_revision,event.operation,
            serde_json::to_string(&event.parents)?,event.note,event.created_at])?;
    Ok(DerivedRecipe { recipe, event })
}

pub fn get_recipe_lineage(db: &VaultDb, id: &str) -> CoreResult<RecipeLineageReport> {
    let mut report = RecipeLineageReport {
        recipe_id: id.into(),
        parents: vec![],
        children: vec![],
    };
    let mut stmt = db.conn.prepare(
        "SELECT r.id,r.title,r.schema_id,r.deleted,e.event_id,e.operation,e.note,e.created_at,
                e.child_id,e.child_revision,p.value ->> 'revision',p.value ->> 'ratio'
         FROM derivation_events e JOIN json_each(e.parents_json) p
         JOIN recipes r ON r.id=CASE WHEN e.child_id=?1 THEN p.value ->> 'recipe_id' ELSE e.child_id END
         WHERE e.child_id=?1 OR p.value ->> 'recipe_id'=?1 ORDER BY e.created_at,e.event_id,p.key")?;
    let mut rows = stmt.query([id])?;
    while let Some(row) = rows.next()? {
        let is_parent = row.get::<_, String>(8)? == id;
        let link = LineageLink {
            recipe: recipe_ref(row)?,
            event_id: row.get(4)?,
            operation: row.get(5)?,
            note: row.get(6)?,
            created_at: row.get(7)?,
            revision: row.get(if is_parent { 10 } else { 9 })?,
            ratio: row.get(11)?,
        };
        if is_parent {
            report.parents.push(link);
        } else {
            report.children.push(link);
        }
    }
    Ok(report)
}
