use serde::de::DeserializeOwned;
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashSet};
use std::path::PathBuf;
use styleloom_core::alchemy::{blend_preview, diff_recipes, BlendPreviewResult, BlendRequest};
use styleloom_core::db::VaultDb;
use styleloom_core::invoke_json_str;
use styleloom_core::lint::{lint_recipe, DiagnosticSeverity};
use styleloom_core::models::{
    CoreError, PromptNode, PromptSnippet, PromptSyntax, RecipeFilter, StyleRecipe, TargetSyntax,
};
use styleloom_core::prompt_ast::{parse_raw_to_nodes, render_for_copy};
use styleloom_core::semantic::{
    collect_vault_known_artists, resolve_nodes, resolve_recipe_side, PromptSide::*, TokenRole,
};
use styleloom_core::sweep::{sweep_preview, SweepMode, SweepPreviewResult};

struct Vault(PathBuf);

impl Vault {
    fn new() -> Self {
        Self(std::env::temp_dir().join(format!("styleloom_alchemy_{}", uuid::Uuid::new_v4())))
    }

    fn open(&self) -> VaultDb {
        VaultDb::open(&self.0).unwrap()
    }

    fn invoke(&self, mut request: Value) -> Value {
        request["vault_dir"] = json!(self.0);
        let response: Value = serde_json::from_str(&invoke_json_str(&request.to_string())).unwrap();
        assert_eq!(response["ok"], true, "{response}");
        response["data"].clone()
    }
}

impl Drop for Vault {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn decode<T: DeserializeOwned>(value: Value) -> T {
    serde_json::from_str(&value.to_string()).unwrap()
}

fn recipe(id: &str, positive: &str, negative: &str) -> StyleRecipe {
    decode(
        json!({"id":id, "title":format!("卡片{id}"), "schema_id":"nai_v5",
        "positive_raw":positive, "negative_raw":negative}),
    )
}

fn snippet(db: &VaultDb, id: &str, raw: &str) -> PromptSnippet {
    db.save_snippet(decode(
        json!({"id":id, "name":format!("积木{id}"), "raw_text":raw}),
    ))
    .unwrap()
}

fn parse(raw: &str) -> Vec<PromptNode> {
    parse_raw_to_nodes(raw, &|_| None).unwrap()
}

fn near(a: f64, b: f64) {
    assert!((a - b).abs() < 1e-9, "{a} != {b}");
}

#[test]
fn h16_deleted_fallback_resolves_named_inner_for_copy_ungroup_index_and_export() {
    let vault = Vault::new();
    let db = vault.open();
    db.save_snippet(decode(
        json!({"id":"inner-id","name":"Inner","raw_text":"@Ink"}),
    ))
    .unwrap();
    snippet(&db, "outer", "[[preset:Inner]]");
    let card = db
        .save_recipe(recipe("card", "[[preset:Outer|outer|w=1.2]]", ""))
        .unwrap();
    db.delete_snippet("outer").unwrap();
    let resolved = resolve_recipe_side(&db, &card, Positive, &HashSet::new()).unwrap();
    assert_eq!(resolved.dependencies, ["outer", "inner-id"]);
    assert_eq!(resolved.terms[0].original, "@Ink");
    let sql = rusqlite::Connection::open(vault.0.join("styleloom.db")).unwrap();
    assert_eq!(sql.query_row("SELECT effective_weight FROM recipe_artists WHERE recipe_id='card' AND artist_key='ink'", [], |r| r.get::<_, f64>(0)).unwrap(), 1.2);
    let expected = "1.2::artist:Ink::";
    assert_eq!(
        db.render_recipe_prompt("card", "positive", TargetSyntax::AsIs)
            .unwrap(),
        expected
    );
    let copy = vault.invoke(json!({"op":"render_copy_nodes","nodes":card.positive_nodes,
        "model_syntax":"nai_colon","target_syntax":"as_is"}));
    assert_eq!(copy["text"], expected);
    let ungrouped: Vec<PromptNode> = decode(vault.invoke(json!({"op":"ungroup_snippet_node",
        "nodes":card.positive_nodes,"node_id":card.positive_nodes[0].id()})));
    assert!(matches!(ungrouped.as_slice(), [PromptNode::SnippetRef {
        snippet_id, fallback_name, fallback_raw, weight: 1.2, enabled: true, ..
    }] if snippet_id == "inner-id" && fallback_name == "Inner" && fallback_raw == "@Ink"));
    let path = vault.0.join("selected.slpack");
    let report = styleloom_core::sync::export_slpack(&db, Some(vec![card.id]), &path).unwrap();
    assert_eq!(report.pushed_snippets, 1);
    let target = Vault::new();
    let dst = target.open();
    styleloom_core::sync::import_slpack(&dst, &path).unwrap();
    assert!(dst.get_snippet("outer").unwrap().is_none());
    assert!(dst.get_snippet("inner-id").unwrap().is_some());
    assert_eq!(
        dst.render_recipe_prompt("card", "positive", TargetSyntax::AsIs)
            .unwrap(),
        expected
    );
}

#[test]
fn nested_weights_cycles_fallback_muting_and_hhi_match_copy() {
    let vault = Vault::new();
    let db = vault.open();
    snippet(&db, "a", "[[preset:B|b|w=1.13]]");
    snippet(&db, "b", "(artist:Blue_Sky:2), [[preset:A|a]]");
    snippet(&db, "lost", "@moon");
    let mut card = db.save_recipe(recipe("base",
        "[[preset:A|a|w=1.13]], /*off: [[preset:A|a]] */, (@blue_sky:0.44), [[preset:Old|lost]], (@zero:0), (@minus:-1)", "@moon")).unwrap();
    db.delete_snippet("lost").unwrap();
    let known = collect_vault_known_artists(&db).unwrap();
    let pos = resolve_recipe_side(&db, &card, Positive, &known).unwrap();
    assert_eq!(pos.dependencies, ["a", "b", "lost"]);
    assert_eq!(pos.cyclic_snippets, ["a", "b"]);
    assert_eq!(pos.missing_snippets, ["lost"]);
    assert!(!pos.depth_truncated);
    assert_eq!(pos.terms[0].source_path, ["a", "b"]);
    assert_eq!(pos.terms[0].from_snippet_name.as_deref(), Some("积木b"));
    assert_eq!(pos.terms[0].canonical, "blue sky");
    assert_eq!(pos.terms[0].weight, 2.56);
    assert!(!pos.terms[1].enabled);
    assert_eq!(pos.terms[3].original, "@moon");
    assert_eq!(pos.artist_count, 2);
    assert_eq!(pos.total_artist_weight, 4.0);
    near(pos.effective_artist_count, 1.6);
    let copy = render_for_copy(
        &card.positive_nodes,
        PromptSyntax::NaiColon,
        TargetSyntax::AsIs,
        &|id| db.resolve_snippet_nodes(id),
        &|q| db.lookup_snippet_meta(q),
    )
    .unwrap();
    assert_eq!(copy, "2.56::artist:Blue_Sky::, 0.44::artist:blue_sky::, artist:moon, 0::artist:zero::, -1::artist:minus::");
    let neg = resolve_recipe_side(&db, &card, Negative, &known).unwrap();
    assert_eq!(
        (
            neg.artist_count,
            neg.total_artist_weight,
            neg.effective_artist_count
        ),
        (0, 0.0, 0.0)
    );
    card.positive_nodes.reverse();
    assert_ne!(
        pos.content_hash,
        resolve_recipe_side(&db, &card, Positive, &known)
            .unwrap()
            .content_hash
    );
}

#[test]
fn depth_is_path_local_and_only_semantics_affect_hash() {
    let vault = Vault::new();
    let db = vault.open();
    snippet(&db, "5", "@deep");
    for i in (1..=4).rev() {
        snippet(
            &db,
            &i.to_string(),
            &format!("@a{i}, [[preset:child|{}]]", i + 1),
        );
    }
    let known = collect_vault_known_artists(&db).unwrap();
    let resolved = resolve_nodes(
        &db,
        &parse("[[preset:first|1]], [[preset:last|5]]"),
        Positive,
        &known,
    )
    .unwrap();
    assert!(resolved.depth_truncated);
    assert_eq!(resolved.dependencies, ["1", "2", "3", "4", "5"]);
    assert_eq!(resolved.artist_count, 5);
    let equivalent = parse("@A1, @a2, @a3, artist:a4, @deep");
    assert_eq!(resolved.content_hash.len(), 64);
    assert_eq!(
        resolved.content_hash,
        resolve_nodes(&db, &equivalent, Positive, &known)
            .unwrap()
            .content_hash
    );
    assert_ne!(
        resolved.content_hash,
        resolve_nodes(&db, &equivalent, Negative, &known)
            .unwrap()
            .content_hash
    );
    for changed in [
        "@a1, @a2, @a3, @a4, /*off: @deep */",
        "@a1, @a2, @a3, @a4, (@deep:1.01)",
    ] {
        assert_ne!(
            resolved.content_hash,
            resolve_nodes(&db, &parse(changed), Positive, &known)
                .unwrap()
                .content_hash
        );
    }
}

#[test]
fn roles_and_vault_artists_exclude_deleted_entries() {
    use TokenRole::*;
    let vault = Vault::new();
    let db = vault.open();
    snippet(&db, "s", "@Ink_Sky");
    snippet(&db, "old", "artist:gone");
    db.delete_snippet("old").unwrap();
    db.save_recipe(recipe("live", "artist:A", "@B")).unwrap();
    db.save_recipe(recipe("deleted", "@retired", "")).unwrap();
    db.delete_recipe("deleted").unwrap();
    let known = collect_vault_known_artists(&db).unwrap();
    assert_eq!(
        known,
        HashSet::from(["ink sky".to_owned(), "a".to_owned(), "b".to_owned()])
    );
    let raw = "Ink  Sky, best_quality, very aesthetic, rim light, watercolor, portrait, monochrome, <lora:abc:0.8>, retired, 1girl, 1boy, solo, 2girls, multiple girls, chibi, couple, scenery, no humans";
    let pos = resolve_nodes(&db, &parse(raw), Positive, &known).unwrap();
    let roles: Vec<_> = pos.terms.iter().map(|t| t.role).collect();
    assert_eq!(
        roles[..9],
        [
            Artist,
            Quality,
            Aesthetic,
            Lighting,
            Medium,
            Composition,
            Color,
            Lora,
            Unknown
        ]
    );
    assert_eq!(pos.role_counts["subject"], 9);
    assert_ne!(
        pos.content_hash,
        resolve_nodes(&db, &parse(raw), Positive, &HashSet::new())
            .unwrap()
            .content_hash
    );
}

#[test]
fn lint_covers_diagnostics_and_only_mutes_safe_top_level_tokens() {
    let vault = Vault::new();
    let db = vault.open();
    let s = snippet(
        &db,
        "loop",
        "artist:one, best quality, [[preset:loop|loop]]",
    );
    let mut draft = recipe("draft",
        "(@one:0.5), (artist:one:3), (@two:0.5), masterpiece, solo, solo, monochrome, full_color, (dim:0), (fog:1.01), [[preset:loop|loop]], [[preset:历史|missing]]",
        "solo, /*off: @one */");
    draft.schema_id = "nai_v3".into();
    draft.params.insert("steps".into(), json!(50));
    draft.params.insert("quality_toggle".into(), json!(true));
    let report = lint_recipe(&db, &draft).unwrap();
    let diagnostics: BTreeMap<_, _> = report
        .diagnostics
        .iter()
        .map(|d| (d.code.as_str(), d))
        .collect();
    for code in [
        "duplicate_artist",
        "duplicate_term",
        "weight_dominance",
        "quality_overlap",
        "cross_side_overlap",
        "opposed_terms",
        "unsupported_weight",
        "quantization_loss",
        "snippet_cycle",
        "snippet_fallback",
        "parameter_range",
    ] {
        assert!(diagnostics.contains_key(code), "{code}");
    }
    assert_eq!(report.dominant_artist.as_deref(), Some("one"));
    near(report.dominant_share, 0.9);
    assert_eq!(
        diagnostics["duplicate_artist"].message,
        "检测到画师「one」重复出现 3 次（含积木展开），可能导致画风过拟合或偏科。"
    );
    assert_eq!(
        diagnostics["snippet_fallback"].message,
        "积木「历史」已删除或不存在，当前正使用历史备用文本展开。"
    );
    assert_eq!(
        diagnostics["quantization_loss"].message,
        "词条「fog」目标权重 1.01 转为括号后实际约为 1.05（误差 4.0%）。"
    );
    assert_eq!(
        diagnostics["unsupported_weight"].severity,
        DiagnosticSeverity::Error
    );
    assert!(diagnostics["duplicate_artist"].auto_fixable);
    assert!(diagnostics["quality_overlap"].auto_fixable);
    let fixed = report.suggested_fixed_positive_nodes.unwrap();
    assert!(!fixed[0].is_enabled());
    assert!(fixed[1].is_enabled());
    assert!(!fixed[3].is_enabled());
    assert!(fixed[4].is_enabled() && fixed[5].is_enabled());
    assert!(matches!(
        &fixed[10],
        PromptNode::SnippetRef { enabled: true, .. }
    ));
    assert_eq!(db.get_snippet("loop").unwrap().unwrap(), s);
    draft.positive_nodes = fixed;
    let second = lint_recipe(&db, &draft).unwrap();
    assert!(second.suggested_fixed_positive_nodes.is_none());
    assert!(second.diagnostics.iter().all(|d| !d.auto_fixable));
}

#[test]
fn lint_checks_all_opposed_pairs_and_respects_toggle_and_syntax() {
    let vault = Vault::new();
    let db = vault.open();
    let mut draft = recipe("draft", "masterpiece, (dim:-1), (fog:1.01), monochrome, full color, greyscale, colorful, flat color, impasto, thick outlines, lineless, dark theme, bright, minimalism, intricate details, chibi, realistic", "");
    draft.params.insert("quality_toggle".into(), json!(false));
    let report = lint_recipe(&db, &draft).unwrap();
    assert_eq!(report.diagnostics.len(), 7);
    assert!(report.diagnostics.iter().all(|d| d.code == "opposed_terms"));
    assert!(report.suggested_fixed_positive_nodes.is_none());
    assert!(report.dominant_artist.is_none());
    let low_quality = recipe("draft", "lowres, worst quality, (best quality:-1)", "");
    assert!(lint_recipe(&db, &low_quality)
        .unwrap()
        .suggested_fixed_positive_nodes
        .is_none());
}

fn weights(result: &BlendPreviewResult) -> BTreeMap<&str, f64> {
    result
        .artist_contributions
        .iter()
        .map(|a| (a.canonical.as_str(), a.final_weight))
        .collect()
}

#[test]
fn blend_normalizes_within_each_card_then_mixes_and_transplants_layers() {
    let vault = Vault::new();
    let db = vault.open();
    let mut a = recipe(
        "a",
        "1girl, soft lighting, (@ink:3), @sky",
        "lowres, (@bad:0.5)",
    );
    a.params.insert("steps".into(), json!(27));
    a.params.insert("noise_schedule".into(), json!("karras"));
    db.save_recipe(a).unwrap();
    snippet(&db, "extra", "@moon, /*off: @unused */");
    db.save_recipe(recipe("b", "@ink, [[preset:extra|extra]], 1boy", ""))
        .unwrap();
    db.save_recipe(recipe("c", "(rim light:1.25), solo, @excluded", ""))
        .unwrap();
    let mut spec: BlendRequest = decode(json!({
        "base_recipe_id":"a", "target_schema_id":"comfy_anima_base",
        "sources":[{"recipe_id":"a","ratio":2},{"recipe_id":"b","ratio":2}],
        "layer_overrides":[{"role":"lighting","sources":[{"recipe_id":"c","ratio":1}]}]
    }));
    let mix = blend_preview(&db, &spec).unwrap();
    assert_eq!(mix.parent_revisions.len(), 3);
    assert_eq!(mix.params["steps"], 27);
    assert_eq!(mix.params["scheduler"], "karras");
    assert_eq!(mix.total_artist_weight, 3.0);
    // Shares are 5/8, 2/8, 1/8. The tied half cent goes to the first canonical key.
    assert_eq!(
        weights(&mix),
        BTreeMap::from([("ink", 1.88), ("moon", 0.75), ("sky", 0.37)])
    );
    near(mix.artist_contributions.iter().map(|a| a.share).sum(), 1.0);
    assert_eq!(
        mix.artist_contributions[0].source_weights,
        [("a".into(), 3.0), ("b".into(), 1.0)]
    );
    assert!(mix.rendered_positive.contains("1girl, (rim light:1.25)"));
    assert!(mix.rendered_positive.contains("(@ink:1.88)"));
    assert!(!mix.rendered_positive.contains("soft lighting"));
    assert!(!mix.rendered_positive.contains("1boy"));
    assert_eq!(mix.rendered_negative, "lowres, (@bad:0.5)");
    spec.artist_budget = Some(4.0);
    spec.locked_terms = vec!["artist:Sky".into()];
    let mix = blend_preview(&db, &spec).unwrap();
    // Free targets 2.5 and 1.0 shift by a common tau = 0.25, not proportional scaling.
    assert_eq!(
        weights(&mix),
        BTreeMap::from([("ink", 2.25), ("moon", 0.75), ("sky", 1.0)])
    );
    spec.max_weight = Some(1.7);
    spec.min_weight = Some(0.2);
    let mix = blend_preview(&db, &spec).unwrap();
    assert_eq!(
        weights(&mix),
        BTreeMap::from([("ink", 1.7), ("moon", 1.3), ("sky", 1.0)])
    );
    near(
        mix.effective_artist_count,
        16.0 / (1.7 * 1.7 + 1.3 * 1.3 + 1.0),
    );
    assert!(mix.warnings.is_empty());
    spec.sources[0].ratio = f64::MAX;
    spec.sources[1].ratio = f64::MAX;
    assert_eq!(weights(&blend_preview(&db, &spec).unwrap()), weights(&mix));
}

#[test]
fn artist_layer_override_preserves_locks_absent_from_the_donor() {
    let vault = Vault::new();
    let db = vault.open();
    db.save_recipe(recipe("base", "1girl, (@fixed:0.5), @old", ""))
        .unwrap();
    db.save_recipe(recipe("layer", "watercolor, @ignored", ""))
        .unwrap();
    db.save_recipe(recipe("artists", "@alpha, @beta, solo", ""))
        .unwrap();
    let spec = decode(json!({
        "base_recipe_id":"base", "preserve_non_artist_from_base":false,
        "sources":[{"recipe_id":"layer","ratio":1}],
        "locked_terms":["1girl","fixed"],
        "layer_overrides":[{"role":"artist","sources":[{"recipe_id":"artists","ratio":1}]}]
    }));
    let mix = blend_preview(&db, &spec).unwrap();
    assert_eq!(
        weights(&mix),
        BTreeMap::from([("alpha", 0.75), ("beta", 0.75), ("fixed", 0.5)])
    );
    assert_eq!(
        mix.rendered_positive,
        "1girl, watercolor, 0.75::artist:alpha::, 0.75::artist:beta::, 0.5::artist:fixed::"
    );
    assert!(mix.warnings.is_empty());
}

#[test]
fn projection_bounds_rounding_and_infeasible_budgets() {
    let vault = Vault::new();
    let db = vault.open();
    db.save_recipe(recipe("base", "portrait, @x, @y, @z", ""))
        .unwrap();
    db.save_recipe(recipe("other", "solo", "")).unwrap();
    let mut spec: BlendRequest = decode(json!({
        "base_recipe_id":"base", "sources":[{"recipe_id":"base","ratio":1}],
        "artist_budget":1.0, "min_weight":0.101, "max_weight":0.879
    }));
    let mix = blend_preview(&db, &spec).unwrap();
    assert_eq!(
        weights(&mix),
        BTreeMap::from([("x", 0.34), ("y", 0.33), ("z", 0.33)])
    );
    for cents in [33, 34, 101, 175, 259, 260, 261] {
        spec.artist_budget = Some(cents as f64 / 100.0);
        let mix = blend_preview(&db, &spec).unwrap();
        assert_eq!(mix.total_artist_weight, spec.artist_budget.unwrap());
        assert!(mix
            .artist_contributions
            .iter()
            .all(|a| (0.11..=0.87).contains(&a.final_weight)));
        assert!(mix.warnings.is_empty());
    }
    spec.artist_budget = Some(99.0);
    let mix = blend_preview(&db, &spec).unwrap();
    assert_eq!(mix.total_artist_weight, 2.61);
    assert!(!mix.warnings.is_empty());
    spec.artist_budget = Some(0.2);
    spec.locked_terms = vec!["@x".into()];
    let mix = blend_preview(&db, &spec).unwrap();
    assert_eq!(weights(&mix), BTreeMap::from([("x", 1.0)]));
    assert!(mix.warnings.iter().any(|w| w.contains("锁定")));
    spec.base_recipe_id = "other".into();
    spec.sources.clear();
    let empty = blend_preview(&db, &spec).unwrap();
    assert!(!empty.warnings.is_empty());
    assert_eq!(empty.total_artist_weight, 0.0);
    assert_eq!(empty.rendered_positive, "solo");
}

#[test]
fn diff_matches_repeated_terms_and_computes_weighted_jaccard() {
    let vault = Vault::new();
    let db = vault.open();
    snippet(&db, "s", "@ink, @sky");
    let mut a = recipe(
        "a",
        "[[preset:s|s]], (@ink:0.5), portrait, solo",
        "lowres, blur",
    );
    a.params.insert("steps".into(), json!(28));
    db.save_recipe(a).unwrap();
    let mut b = recipe(
        "b",
        "portrait, (artist:Ink:2), @moon, /*off: solo */",
        "(lowres:1.2)",
    );
    b.schema_id = "nai_v3".into();
    b.params.insert("steps".into(), json!(27));
    b.params.insert("extra".into(), json!(true));
    db.save_recipe(b).unwrap();
    let diff = diff_recipes(&db, "a", "b").unwrap();
    assert!(!diff.same_schema);
    near(diff.artist_jaccard, 1.5 / 4.0);
    let entries = &diff.positive_diffs;
    assert_eq!(entries[0].status, "weight_changed");
    assert_eq!(entries[0].original_b.as_deref(), Some("artist:Ink"));
    assert_eq!(entries[0].delta, Some(1.0));
    assert_eq!((entries[0].index_a, entries[0].index_b), (Some(0), Some(1)));
    assert_eq!(
        (&entries[2].canonical[..], &entries[2].status[..]),
        ("ink", "removed")
    );
    assert_eq!(entries[3].status, "unchanged");
    assert_eq!(entries[4].status, "removed");
    assert_eq!(entries[5].status, "added");
    assert_eq!(diff.negative_diffs[0].side, Negative);
    assert_eq!(diff.negative_diffs[0].delta, Some(0.2));
    assert_eq!(diff.negative_diffs[1].status, "removed");
    assert_eq!(diff.param_diffs[0].key, "extra");
    assert_eq!(diff.param_diffs[0].value_a, None);
    assert_eq!(diff.param_diffs[1].label, "步数 (Steps)");
    assert_eq!(diff.param_diffs[1].value_b, Some(json!(27)));
    assert_eq!(diff_recipes(&db, "a", "a").unwrap().artist_jaccard, 1.0);
}

fn sweep(db: &VaultDb, mode: Value, max: Option<usize>) -> SweepPreviewResult {
    sweep_preview(
        db,
        "base",
        &decode::<SweepMode>(mode),
        Some(TargetSyntax::AnimaAt),
        max,
    )
    .unwrap()
}

#[test]
fn ablation_and_ladders_operate_on_nested_artists_and_grid_changes_params_only() {
    let vault = Vault::new();
    let db = vault.open();
    snippet(&db, "s", "@a, solo, @b");
    db.save_recipe(recipe(
        "base",
        "[[preset:s|s]], @c, (@a:0.25)",
        "(@bad:0.5)",
    ))
    .unwrap();
    let direct = sweep(&db, json!({"kind":"ablation"}), None);
    assert_eq!(direct.total_variants, 3);
    assert_eq!(direct.variants[0].rendered_positive, "solo, @b, @c");
    assert_eq!(
        direct.variants[0].changed_artists,
        [("a".into(), Some(1.25), None)]
    );
    let preserve = sweep(
        &db,
        json!({"kind":"ablation","preserve_budget":true,"target_artists":["artist:A"]}),
        None,
    );
    assert_eq!(preserve.total_variants, 1);
    let variant = &preserve.variants[0];
    assert_eq!(variant.rendered_positive, "solo, (@b:1.63), (@c:1.62)");
    assert_eq!(variant.rendered_negative, "(@bad:0.5)");
    assert_eq!(variant.changed_artists.len(), 3);
    let ladder = sweep(
        &db,
        json!({"kind":"weight_ladder","canonical_term":"@B","weights":[0.0,0.5,1.0]}),
        Some(2),
    );
    assert_eq!(ladder.variants.len(), 2);
    assert_eq!(
        ladder.variants[1].changed_artists,
        [("b".into(), Some(1.0), Some(0.5))]
    );
    assert!(ladder.variants[1].rendered_positive.contains("(@b:0.5)"));
    assert_ne!(
        ladder.variants[0].variant_hash,
        ladder.variants[1].variant_hash
    );
    let grid = sweep(
        &db,
        json!({"kind":"param_grid", "param_key":"steps","values":[18,28]}),
        None,
    );
    assert_eq!(grid.variants[0].params["steps"], 18);
    assert_eq!(grid.variants[1].params["steps"], 28);
    assert_eq!(
        grid.variants[0].positive_nodes,
        grid.variants[1].positive_nodes
    );
    assert!(grid.variants[0].changed_artists.is_empty());
    assert_ne!(grid.variants[0].variant_hash, grid.variants[1].variant_hash);
}

#[test]
fn blind_box_is_reproducible_with_reordered_aliases_and_fresh_node_ids() {
    let vault = Vault::new();
    let db = vault.open();
    let card = recipe("base", "1girl, (@fixed:1.25), @old", "lowres");
    db.save_recipe(card.clone()).unwrap();
    let mut mode = json!({"kind":"blind_box", "pool":["A","@B","artist:b","fixed","a","c","D"],
        "draw_count":2, "min_weight":0.4, "max_weight":1.4, "locked_artists":["artist:Fixed"],
        "seed":"雪|42", "variant_count":5});
    let first = sweep(&db, mode.clone(), None);
    // Fixed v1 vector, including a multibyte seed and two different slot indices.
    assert_eq!(
        first.base_revision,
        "e85f5ea8dfc71df664eb45adc827b2ef037d1b2eb3437f69ea3c63d89c8d0d85"
    );
    assert_eq!(
        first.variants[0].rendered_positive,
        "1girl, (@fixed:1.25), (@a:1.22), (@c:1.25)"
    );
    db.save_recipe(card).unwrap();
    mode["pool"] = json!(["d", "b", "c", "a"]);
    let again = sweep(&db, mode.clone(), None);
    assert_eq!(json!(&first), json!(&again));
    assert_eq!(first.total_variants, 5);
    for variant in &first.variants {
        assert!(variant
            .rendered_positive
            .starts_with("1girl, (@fixed:1.25), "));
        assert_eq!(variant.changed_artists.len(), 3);
        assert_eq!(variant.positive_nodes.len(), 4);
        let draws: Vec<_> = variant
            .changed_artists
            .iter()
            .filter_map(|(_, _, after)| *after)
            .collect();
        assert_eq!(draws.len(), 2);
        assert!(draws.iter().all(|w| (0.4..=1.4).contains(w)));
        assert_eq!(variant.variant_hash.len(), 64);
    }
    mode["seed"] = json!("雪|43");
    let changed = sweep(&db, mode, None);
    assert_ne!(
        first.variants[0].variant_hash,
        changed.variants[0].variant_hash
    );
}

#[test]
fn vault_pool_and_extreme_counts_are_bounded_before_generation() {
    let vault = Vault::new();
    let db = vault.open();
    db.save_recipe(recipe("base", "@fixed", "")).unwrap();
    snippet(&db, "live", "@a, @b");
    snippet(&db, "deleted", "@ignored");
    db.delete_snippet("deleted").unwrap();
    let mut mode = json!({"kind":"blind_box", "draw_count":usize::MAX, "locked_artists":["fixed"],
        "min_weight":0.7, "max_weight":0.7, "variant_count":usize::MAX, "seed":"x"});
    let normal = sweep(&db, mode.clone(), None);
    assert_eq!(normal.total_variants, 48);
    assert!(!normal.warnings.is_empty());
    for v in &normal.variants {
        assert_eq!(
            v.changed_artists,
            [("a".into(), None, Some(0.7)), ("b".into(), None, Some(0.7))]
        );
    }
    assert_eq!(
        sweep(&db, mode.clone(), Some(usize::MAX)).total_variants,
        128
    );
    assert_eq!(sweep(&db, mode.clone(), Some(0)).total_variants, 0);
    mode["min_weight"] = json!(2.0);
    let invalid = sweep(&db, mode, None);
    assert!(invalid.variants.is_empty() && !invalid.warnings.is_empty());
}

#[test]
fn all_json_operations_round_trip_without_persisting_previews() {
    let vault = Vault::new();
    let db = vault.open();
    snippet(&db, "source", "@a, rim light");
    let a = db
        .save_recipe(recipe(
            "a",
            "[[preset:source|source]], @b, artist:B",
            "blur",
        ))
        .unwrap();
    db.save_recipe(recipe("b", "artist:C, portrait", "lowres"))
        .unwrap();
    let recipes = db.list_recipes(&RecipeFilter::default(), true).unwrap();
    let snippets = db.list_snippets(None, None, true).unwrap();
    let analysis = vault.invoke(json!({"op":"analyze_prompt","nodes":a.positive_nodes, "schema_id":"nai_v5","side":"positive"}));
    assert_eq!(analysis["artist_count"], 2);
    assert_eq!(analysis["terms"][1]["role"], "lighting");
    let lint = vault.invoke(json!({"op":"lint_recipe","recipe":a}));
    assert_eq!(lint["positive_summary"], analysis);
    assert_eq!(lint["suggested_fixed_positive_nodes"][2]["enabled"], false);
    let blend = vault.invoke(json!({"op":"blend_preview","spec":{
        "base_recipe_id":"a","sources":[{"recipe_id":"b","ratio":1}]}}));
    assert_eq!(blend["rendered_positive"], "rim light, artist:C");
    assert_eq!(blend["rendered_negative"], "blur");
    let diff = vault.invoke(json!({"op":"diff_recipes","recipe_a_id":"a","recipe_b_id":"b"}));
    assert_eq!(diff["artist_jaccard"], 0.0);
    assert_eq!(diff["negative_diffs"][0]["side"], "negative");
    let sweep = vault.invoke(json!({"op":"sweep_preview","base_recipe_id":"a","mode":{
        "kind":"weight_ladder","canonical_term":"a","weights":[0.5,1.5]}}));
    assert_eq!(sweep["total_variants"], 2);
    assert_eq!(sweep["base_revision"], blend["parent_revisions"][0][1]);
    assert_eq!(
        sweep["variants"][0]["rendered_positive"],
        "0.5::artist:a::, rim light, artist:b, artist:B"
    );
    assert_eq!(
        recipes,
        db.list_recipes(&RecipeFilter::default(), true).unwrap()
    );
    assert_eq!(snippets, db.list_snippets(None, None, true).unwrap());
}

#[test]
fn b2_invalid_projection_inputs_and_overflowing_weights_are_rejected() {
    let vault = Vault::new();
    let db = vault.open();
    db.save_recipe(recipe("base", "@x", "")).unwrap();
    let request: BlendRequest = decode(json!({
        "base_recipe_id":"base","sources":[{"recipe_id":"base","ratio":1}],
        "layer_overrides":[{"role":"artist","sources":[{"recipe_id":"base","ratio":1}]}]
    }));
    let reject = |spec: &BlendRequest| {
        assert!(
            matches!(blend_preview(&db, spec), Err(CoreError::InvalidInput(_))),
            "{spec:?}"
        )
    };
    for bad in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY, -1.0] {
        let mut spec = request.clone();
        spec.sources[0].ratio = bad;
        reject(&spec);
        let mut spec = request.clone();
        spec.layer_overrides[0].sources[0].ratio = bad;
        reject(&spec);
    }
    for bad in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY, -0.001, 1e307] {
        let mut spec = request.clone();
        spec.min_weight = Some(bad);
        reject(&spec);
        let mut spec = request.clone();
        spec.max_weight = Some(bad);
        reject(&spec);
        let mut spec = request.clone();
        spec.artist_budget = Some(bad);
        reject(&spec);
        let mut card = recipe("bad", "", "");
        card.positive_nodes = vec![PromptNode::Token {
            id: "n".into(),
            text: "@x".into(),
            weight: bad,
            enabled: true,
        }];
        if bad != -0.001 {
            assert!(matches!(
                db.save_recipe(card.clone()),
                Err(CoreError::InvalidInput(_))
            ));
            assert!(matches!(
                db.upsert_recipe_raw(&card),
                Err(CoreError::InvalidInput(_))
            ));
            assert!(matches!(
                resolve_nodes(&db, &card.positive_nodes, Positive, &HashSet::new()),
                Err(CoreError::InvalidInput(_))
            ));
        }
    }
    for (lo, hi) in [(1.0, 0.9), (0.111, 0.119)] {
        let mut spec = request.clone();
        spec.min_weight = Some(lo);
        spec.max_weight = Some(hi);
        reject(&spec);
    }
    for raw in [
        "1e307::@x::",
        "(@x:1e307)",
        "[[preset:x|x|w=1e307]]",
        "1e10::(@x:1e10)::",
    ] {
        assert!(
            matches!(
                parse_raw_to_nodes(raw, &|_| None),
                Err(CoreError::InvalidInput(_))
            ),
            "{raw}"
        );
    }
    snippet(&db, "heavy", "(@x:1e10)");
    let refs = parse("[[preset:heavy|heavy|w=1e10]]");
    assert!(matches!(
        resolve_nodes(&db, &refs, Positive, &HashSet::new()),
        Err(CoreError::InvalidInput(_))
    ));
    assert!(matches!(
        render_for_copy(
            &refs,
            PromptSyntax::NaiColon,
            TargetSyntax::AsIs,
            &|id| db.resolve_snippet_nodes(id),
            &|q| db.lookup_snippet_meta(q)
        ),
        Err(CoreError::InvalidInput(_))
    ));
    assert!(matches!(
        styleloom_core::prompt_ast::ungroup_snippet_node(
            &refs,
            refs[0].id(),
            &|id| db.resolve_snippet_nodes(id),
            &|q| db.lookup_snippet_meta(q)
        ),
        Err(CoreError::InvalidInput(_))
    ));
    assert!(db.get_recipe("bad").unwrap().is_none());
}

#[test]
fn h3_param_grid_preserves_live_references_and_hashes_expanded_terms() {
    let vault = Vault::new();
    let db = vault.open();
    snippet(&db, "s", "@Blue");
    let mut base = db
        .save_recipe(recipe("base", "[[preset:s|s|w=1.2]]", ""))
        .unwrap();
    let mode = json!({"kind":"param_grid","param_key":"steps","values":[24]});
    let grid = sweep(&db, mode.clone(), None);
    let v = &grid.variants[0];
    assert_eq!(v.positive_nodes, base.positive_nodes);
    assert!(
        matches!(&v.positive_nodes[0],PromptNode::SnippetRef { snippet_id, .. } if snippet_id=="s")
    );
    assert_eq!(v.rendered_positive, "(@Blue:1.2)");
    base.id = "child".into();
    base.params = v.params.clone();
    base.positive_nodes = v.positive_nodes.clone();
    let child = db
        .save_derived_recipe(
            base,
            "sweep",
            vec![decode(
                json!({"recipe_id":"base","revision":grid.base_revision}),
            )],
            None,
        )
        .unwrap();
    assert_eq!(child.event.child_revision, v.variant_hash);
    snippet(&db, "s", "@Green");
    assert_eq!(
        db.render_recipe_prompt("child", "positive", TargetSyntax::AnimaAt)
            .unwrap(),
        "(@Green:1.2)"
    );
    assert_ne!(
        sweep(&db, mode, None).variants[0].variant_hash,
        v.variant_hash
    );
}

#[test]
fn h3_raw_param_grid_keeps_live_snippet_nodes_for_every_variant() {
    let vault = Vault::new();
    let db = vault.open();
    snippet(&db, "s", "@Blue");
    db.upsert_recipe_raw(&recipe("base", "solo, [[preset:s|s|w=1.2]]", ""))
        .unwrap();
    let result = sweep(
        &db,
        json!({"kind":"param_grid","param_key":"steps","values":[20,30]}),
        None,
    );
    let v = &result.variants[0];
    assert_eq!(v.positive_nodes, result.variants[1].positive_nodes);
    assert!(
        matches!(v.positive_nodes.as_slice(), [PromptNode::Token { .. },
        PromptNode::SnippetRef { snippet_id, fallback_raw, weight: 1.2, .. }]
        if snippet_id == "s" && fallback_raw == "@Blue")
    );
    assert_eq!(v.rendered_positive, "solo, (@Blue:1.2)");
    assert!(db
        .get_recipe("base")
        .unwrap()
        .unwrap()
        .positive_nodes
        .is_empty());
    let mut child = recipe("child", "", "");
    child.positive_nodes = v.positive_nodes.clone();
    child.params = v.params.clone();
    let saved = db
        .save_derived_recipe(
            child,
            "sweep",
            vec![decode(
                json!({"recipe_id":"base","revision":result.base_revision}),
            )],
            None,
        )
        .unwrap();
    assert_eq!(saved.event.child_revision, v.variant_hash);
    snippet(&db, "s", "@Green");
    assert_eq!(
        db.render_recipe_prompt("child", "positive", TargetSyntax::AnimaAt)
            .unwrap(),
        "solo, (@Green:1.2)"
    );
}

#[test]
fn h4_blind_box_reclassifies_bare_names_on_both_sides_before_saving() {
    let vault = Vault::new();
    let db = vault.open();
    snippet(&db, "s", "(New_Painter:1.4), portrait");
    let mut base = db
        .save_recipe(recipe("base", "[[preset:s|s]], @old", "new painter"))
        .unwrap();
    let result = sweep(
        &db,
        json!({"kind":"blind_box","pool":["@New_Painter"],"draw_count":1,"min_weight":0.7,"max_weight":0.7,"seed":"x","variant_count":1}),
        None,
    );
    let v = &result.variants[0];
    assert_eq!(
        v.changed_artists,
        [
            ("new painter".into(), None, Some(0.7)),
            ("old".into(), Some(1.0), None)
        ]
    );
    base.id = "child".into();
    base.positive_nodes = v.positive_nodes.clone();
    let child = db
        .save_derived_recipe(
            base,
            "sweep",
            vec![decode(
                json!({"recipe_id":"base","revision":result.base_revision}),
            )],
            None,
        )
        .unwrap();
    assert_eq!(child.event.child_revision, v.variant_hash);
    let sql = rusqlite::Connection::open(vault.0.join("styleloom.db")).unwrap();
    assert_eq!(sql.query_row("SELECT effective_weight FROM recipe_artists WHERE recipe_id='child' AND artist_key='new painter'",[],|row|row.get::<_,f64>(0)).unwrap(),0.7);
}

#[test]
fn h4_blind_box_counts_retained_fallback_artists_before_hashing_both_sides() {
    let vault = Vault::new();
    let db = vault.open();
    snippet(&db, "old", "@Fog, @Dropped");
    let mut child = db
        .save_recipe(recipe(
            "base",
            "[[preset:old|old]], (fog:1.4), dropped, new",
            "fog, dropped, new",
        ))
        .unwrap();
    db.delete_snippet("old").unwrap();
    assert!(collect_vault_known_artists(&db).unwrap().is_empty());
    let result = sweep(
        &db,
        json!({"kind":"blind_box","pool":["new"],"draw_count":1,"locked_artists":["FOG"],
            "min_weight":0.7,"max_weight":0.7,"seed":"x","variant_count":1}),
        None,
    );
    let v = &result.variants[0];
    assert_eq!(
        v.changed_artists,
        [
            ("dropped".into(), Some(1.0), None),
            ("fog".into(), Some(1.0), Some(2.4)),
            ("new".into(), None, Some(0.7)),
        ]
    );
    assert_eq!(v.rendered_positive, "@Fog, (fog:1.4), dropped, (@new:0.7)");
    child.id = "child".into();
    child.positive_nodes = v.positive_nodes.clone();
    let saved = db
        .save_derived_recipe(
            child,
            "sweep",
            vec![decode(
                json!({"recipe_id":"base","revision":result.base_revision}),
            )],
            None,
        )
        .unwrap();
    assert_eq!(saved.event.child_revision, v.variant_hash);
    let sql = rusqlite::Connection::open(vault.0.join("styleloom.db")).unwrap();
    assert_eq!(sql.query_row("SELECT effective_weight FROM recipe_artists WHERE recipe_id='child' AND artist_key='fog'",[],|row|row.get::<_,f64>(0)).unwrap(),2.4);
}

#[test]
fn lint_replaces_the_edited_cards_artist_declarations_with_the_draft() {
    let vault = Vault::new();
    let db = vault.open();
    db.save_recipe(recipe("base", "@Former", "")).unwrap();
    let draft = recipe("base", "Former, Next", "artist:Next");
    let before = lint_recipe(&db, &draft).unwrap();
    assert_eq!(before.artist_count, 1);
    assert_eq!(before.dominant_artist.as_deref(), Some("next"));
    let saved = db.save_recipe(draft).unwrap();
    assert_eq!(
        before.positive_summary.content_hash,
        lint_recipe(&db, &saved)
            .unwrap()
            .positive_summary
            .content_hash
    );
}

#[test]
fn h9_fallback_byte_budget_stops_nested_and_muted_lookups_before_expansion() {
    use std::cell::Cell;
    let raw = "画".repeat(43_690) + "ab"; // 128 KiB
    let marker = "[[preset:large|large]]";
    let boundary = vec![marker; 16].join(", ");
    let calls = Cell::new(0);
    let lookup = |_: &str| {
        calls.set(calls.get() + 1);
        assert!(
            calls.get() <= 17,
            "lookups continued past the fallback budget"
        );
        Some(("large".into(), "large".into(), raw.clone()))
    };
    assert_eq!(parse_raw_to_nodes(&boundary, &lookup).unwrap().len(), 16);
    calls.set(0);
    let overflow = format!(
        "{boundary}, /*off: ({marker}:1.2) */, {}",
        vec![marker; 8175].join(", ")
    );
    assert!(matches!(parse_raw_to_nodes(&overflow, &lookup),
        Err(CoreError::InvalidInput(message)) if message.contains("2 MiB")));
    assert_eq!(calls.get(), 17);

    let vault = Vault::new();
    let db = vault.open();
    snippet(&db, "large", &raw);
    let oversized = recipe("raw", &format!("{boundary}, {marker}"), "");
    let deleted = parse_raw_to_nodes("[[preset:deleted|deleted]]", &|_| {
        Some((
            "deleted".into(),
            "deleted".into(),
            oversized.positive_raw.clone(),
        ))
    })
    .unwrap();
    assert!(
        matches!(resolve_nodes(&db, &deleted, Positive, &HashSet::new()),
        Err(CoreError::InvalidInput(message)) if message.contains("2 MiB"))
    );
    assert!(
        matches!(resolve_recipe_side(&db, &oversized, Positive, &HashSet::new()),
        Err(CoreError::InvalidInput(message)) if message.contains("2 MiB"))
    );
    assert!(matches!(
        db.save_recipe(oversized),
        Err(CoreError::InvalidInput(_))
    ));
    assert!(db.get_recipe("raw").unwrap().is_none());
}

#[test]
fn h9_expansion_budget_rolls_back_edits_and_rebuilds_including_muted_branches() {
    let vault = Vault::new();
    let db = vault.open();
    let leaf = snippet(&db, "leaf", &vec!["@ink"; 128].join(", "));
    let refs = vec!["[[preset:leaf|leaf]]"; 64].join(", ");
    let saved = db.save_recipe(recipe("base", &refs, "")).unwrap();
    let sql = rusqlite::Connection::open(vault.0.join("styleloom.db")).unwrap();
    let indexed = || {
        sql.query_row("SELECT effective_weight FROM recipe_artists WHERE recipe_id='base' AND artist_key='ink'",[],|r|r.get::<_,f64>(0)).unwrap()
    };
    assert_eq!(indexed(), 8192.0);
    let mut changed = leaf.clone();
    changed.nodes.clear();
    changed.raw_text.push_str(", @extra");
    assert!(matches!(
        db.save_snippet(changed),
        Err(CoreError::InvalidInput(_))
    ));
    assert_eq!(db.get_snippet("leaf").unwrap().unwrap(), leaf);
    assert_eq!(indexed(), 8192.0);
    let overflow = format!("{refs}, /*off: [[preset:leaf|leaf]] */");
    let oversized: PromptSnippet =
        decode(json!({"id":"unused","name":"unused","raw_text":overflow}));
    assert!(matches!(
        db.save_snippet(oversized),
        Err(CoreError::InvalidInput(_))
    ));
    assert!(db.get_snippet("unused").unwrap().is_none());
    assert!(matches!(
        db.save_recipe(recipe("base", &overflow, "")),
        Err(CoreError::InvalidInput(_))
    ));
    assert_eq!(db.get_recipe("base").unwrap().unwrap(), saved);
    assert!(matches!(
        resolve_nodes(&db, &parse(&overflow), Positive, &HashSet::new()),
        Err(CoreError::InvalidInput(_))
    ));
    sql.execute(
        "UPDATE recipes SET positive_nodes_json='[]',positive_raw=?1 WHERE id='base'",
        [overflow],
    )
    .unwrap();
    assert!(matches!(
        db.rebuild_derived_indexes(),
        Err(CoreError::InvalidInput(_))
    ));
    assert_eq!(indexed(), 8192.0);
}
