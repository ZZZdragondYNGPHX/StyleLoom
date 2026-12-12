use base64::{engine::general_purpose::STANDARD, Engine};
use rusqlite::Connection;
use serde_json::{json, Value};
use std::{fs, path::PathBuf};
use styleloom_core::db::VaultDb;
use styleloom_core::invoke_json_str;
use styleloom_core::models::{PromptSnippet, StyleRecipe};
use styleloom_core::visual::{extract_visual_dna_from_bytes, VisualDna};

struct Vault(PathBuf);

impl Vault {
    fn new() -> Self {
        let path = std::env::temp_dir().join(format!("styleloom_visual_{}", uuid::Uuid::new_v4()));
        VaultDb::open(&path).unwrap();
        Self(path)
    }
    fn sql(&self) -> Connection {
        Connection::open(self.0.join("styleloom.db")).unwrap()
    }
    fn response(&self, mut req: Value) -> Value {
        req["vault_dir"] = json!(self.0);
        serde_json::from_str(&invoke_json_str(&req.to_string())).unwrap()
    }
    fn invoke(&self, req: Value) -> Value {
        let mut resp = self.response(req);
        assert_eq!(resp["ok"], true, "{resp}");
        resp["data"].take()
    }
    fn asset(&self, data: &[u8]) -> Value {
        self.invoke(json!({"op":"import_image_base64","data_b64":STANDARD.encode(data)}))
    }
    fn card(&self, id: &str, raw: &str, images: &[Value]) -> Value {
        self.invoke(json!({"op":"save_recipe","recipe":{
            "id":id,"title":id,"schema_id":"nai_v5","positive_raw":raw,"images":images
        }}))
    }
    fn snippet(&self, id: &str, raw: &str) {
        self.invoke(json!({"op":"save_snippet","snippet":{"id":id,"name":id,"raw_text":raw}}));
    }
    fn blobs(&self) -> usize {
        fs::read_dir(self.0.join("blobs"))
            .unwrap()
            .map(|d| fs::read_dir(d.unwrap().path()).unwrap().count())
            .sum()
    }
}

impl Drop for Vault {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn png(w: u32, h: u32, pixel: impl Fn(u32, u32) -> [u8; 4], chunks: &[(&str, &str)]) -> Vec<u8> {
    let mut bytes = vec![];
    let mut enc = png::Encoder::new(&mut bytes, w, h);
    enc.set_color(png::ColorType::Rgba);
    enc.set_depth(png::BitDepth::Eight);
    for (key, value) in chunks {
        enc.add_text_chunk((*key).into(), (*value).into()).unwrap();
    }
    let mut writer = enc.write_header().unwrap();
    let image = image::RgbaImage::from_fn(w, h, |x, y| image::Rgba(pixel(x, y)));
    writer.write_image_data(image.as_raw()).unwrap();
    drop(writer);
    bytes
}

fn solid(rgb: [u8; 3]) -> Vec<u8> {
    png(24, 24, |_, _| [rgb[0], rgb[1], rgb[2], 255], &[])
}
fn dna(data: &[u8]) -> VisualDna {
    extract_visual_dna_from_bytes(data).unwrap()
}
fn near(a: f64, b: f64) {
    assert!((a - b).abs() < 1e-6, "{a} != {b}");
}

#[test]
fn oklab_radar_palette_hashes_and_transparency() {
    let red = dna(&solid([255, 0, 0]));
    let blue = dna(&solid([0, 0, 255]));
    let gray = dna(&solid([128; 3]));
    let black = dna(&solid([0; 3]));
    let white = dna(&solid([255; 3]));
    let board = dna(&png(
        96,
        96,
        |x, y| {
            let v = if (x / 6 + y / 6) % 2 == 0 { 0 } else { 255 };
            [v, v, v, 255]
        },
        &[],
    ));
    assert_eq!(red.palette.len(), 1);
    assert_eq!(red.palette[0].hex, "#FF0000");
    near(red.palette[0].l, 0.62795536);
    near(red.palette[0].a, 0.22486306);
    near(red.palette[0].b, 0.12584630);
    assert!(red.radar.warmth > 0.75 && blue.radar.warmth < -0.75);
    assert_eq!(gray.radar.warmth, 0.0);
    near(gray.hue_histogram[12], 1.0);
    assert!(gray.radar.chroma < 0.001 && red.radar.chroma > 0.95);
    assert!(
        white.radar.lightness > gray.radar.lightness
            && gray.radar.lightness > black.radar.lightness
    );
    assert!(board.radar.contrast > 0.99 && gray.radar.contrast < 1e-6);
    assert!(board.radar.edge_density > 0.3 && board.radar.texture_energy > 0.1);
    assert!(red.radar.edge_density < 1e-6 && red.radar.texture_energy < 1e-6);
    assert!(!board.low_confidence_hash && red.low_confidence_hash);
    for hash in [&board.dhash, &board.phash] {
        assert_eq!(hash.len(), 16);
        assert_ne!(u64::from_str_radix(hash, 16).unwrap(), 0);
    }
    let colors = [
        [255, 0, 0, 255],
        [0, 255, 0, 255],
        [0, 0, 255, 255],
        [255, 255, 0, 255],
        [0, 0, 0, 255],
    ];
    let stripes = png(96, 24, |x, _| colors[(x / 20) as usize], &[]);
    let five = dna(&stripes);
    assert_eq!(five.palette.len(), 5);
    assert!(five.palette.windows(2).all(|p| p[0].share >= p[1].share));
    near(five.palette.iter().map(|p| p.share).sum(), 1.0);
    near(five.hue_histogram.iter().sum(), 1.0);
    near(five.lightness_histogram.iter().sum(), 1.0);
    near(five.chroma_histogram.iter().sum(), 1.0);
    assert_eq!(
        serde_json::to_string(&five).unwrap(),
        serde_json::to_string(&dna(&stripes)).unwrap()
    );
    let alpha = dna(&png(
        192,
        96,
        |x, _| match x / 64 {
            0 => [0, 255, 0, 0],
            1 => [255, 0, 0, 255],
            _ => [0, 0, 255, 128],
        },
        &[],
    ));
    assert_eq!(alpha.palette.len(), 2);
    near(alpha.palette[0].share, 255.0 / 383.0);
    assert!(extract_visual_dna_from_bytes(&png(1, 1, |_, _| [255, 255, 255, 0], &[])).is_err());
}

#[test]
fn search_all_modes_uses_best_image_and_keeps_external_queries_ephemeral() {
    let v = Vault::new();
    let red = v.asset(&solid([210, 68, 40]));
    let close = v.asset(&solid([209, 67, 40]));
    let blue = v.asset(&solid([15, 40, 200]));
    let gray = v.asset(&solid([165; 3]));
    let board = v.asset(&png(
        96,
        96,
        |x, y| {
            let g = if (x / 8 + y / 9) % 2 == 0 { 10 } else { 235 };
            [g, g, g, 255]
        },
        &[],
    ));
    v.card("base", "@A", std::slice::from_ref(&red));
    v.card("same", "artist:A", std::slice::from_ref(&red));
    v.card("alt", "@B", &[blue.clone(), close.clone()]);
    v.card("cool", "@C", std::slice::from_ref(&blue));
    v.card("gray", "@D", std::slice::from_ref(&gray));
    v.card("pattern", "@E", std::slice::from_ref(&board));
    v.card("copy", "@F", std::slice::from_ref(&board));
    v.card("no-cover", "@F", &[]);
    assert!(v
        .invoke(json!({"op":"get_recipe_visual_features","recipe_id":"no-cover"}))
        .is_null());
    let source = v.invoke(json!({"op":"get_visual_features","sha256":red["sha256"]}));
    let similar = v.invoke(
        json!({"op":"visual_search","mode":"similar_style","source_recipe_id":"base","limit":2}),
    );
    assert_eq!(similar[0]["recipe_id"], "same");
    assert_eq!(similar[1]["matched_sha256"], close["sha256"]);
    assert_eq!(similar[0]["artist_overlap"], 1.0);
    let inverse =
        v.invoke(json!({"op":"visual_search","mode":"inverse_artist","source_recipe_id":"base"}));
    assert_eq!(inverse[0]["recipe_id"], "alt");
    assert_eq!(inverse[0]["artist_overlap"], 0.0);
    assert!(inverse
        .as_array()
        .unwrap()
        .iter()
        .all(|r| r["recipe_id"] != "same"
            && r["visual_score"]
                .as_f64()
                .is_some_and(|s| (0.0..=1.0).contains(&s))));
    let duplicates = v
        .invoke(json!({"op":"visual_search","mode":"near_duplicate","source_recipe_id":"pattern"}));
    assert_eq!(duplicates[0]["recipe_id"], "copy");
    near(duplicates[0]["visual_score"].as_f64().unwrap(), 1.0);
    let target = v.invoke(json!({"op":"visual_search","mode":"mood_filter","mood":"warm","target_hex":source["palette"][0]["hex"]}));
    assert_eq!(target[0]["matched_sha256"], red["sha256"]);
    assert_eq!(target.as_array().unwrap().len(), 3);
    for (mood, asset) in [
        ("cool", &blue),
        ("muted", &gray),
        ("bright", &gray),
        ("dark", &blue),
    ] {
        let hits = v.invoke(
            json!({"op":"visual_search","mode":"mood_filter","mood":mood,"platform":"NovelAI"}),
        );
        assert!(
            hits.as_array()
                .unwrap()
                .iter()
                .any(|r| r["matched_sha256"] == asset["sha256"]),
            "{mood} {hits}"
        );
    }
    let before = v.blobs();
    let external = solid([14, 40, 202]);
    let path = v.0.join("external.png");
    fs::write(&path, &external).unwrap();
    let file = v.invoke(json!({"op":"visual_search","mode":"similar_style","file_path":path}));
    let b64 = v.invoke(
        json!({"op":"visual_search","mode":"similar_style","data_b64":STANDARD.encode(external)}),
    );
    assert_eq!(file, b64);
    assert_eq!(file[0]["matched_sha256"], blue["sha256"]);
    assert_eq!(before, v.blobs());
    assert_eq!(
        VaultDb::open(&v.0)
            .unwrap()
            .list_image_assets()
            .unwrap()
            .len(),
        before
    );
    let empty = v.invoke(json!({"op":"visual_search","mode":"similar_style","source_sha256":blue["sha256"],"schema_id":"nai_v3"}));
    assert_eq!(empty, json!([]));
}

#[test]
fn cache_rebuild_and_lazy_backfill_preserve_sync_clocks() {
    let v = Vault::new();
    let asset = v.asset(&solid([253, 61, 3]));
    let card = v.card("p", "@Painter", std::slice::from_ref(&asset));
    let sha = &asset["sha256"];
    let req = json!({"op":"get_recipe_visual_features","recipe_id":"p"});
    let a = v.invoke(req.clone());
    let thumb = v.0.join(asset["thumb_rel_path"].as_str().unwrap());
    let from_file = dna(&fs::read(&thumb).unwrap());
    assert_eq!(a["palette"][0]["hex"], from_file.palette[0].hex);
    let conn = v.sql();
    conn.execute_batch(
        "DELETE FROM recipe_images; DELETE FROM image_features; DELETE FROM recipe_artists;",
    )
    .unwrap();
    let hits = v.invoke(json!({"op":"visual_search","mode":"similar_style","source_sha256":sha}));
    assert_eq!(hits[0]["recipe_id"], "p");
    assert_eq!(
        v.invoke(json!({"op":"list_artist_graph"}))[0]["artist_key"],
        "painter"
    );
    let counts = v.invoke(json!({"op":"rebuild_derived_indexes"}));
    assert_eq!(counts, json!({"indexed_recipes":1,"indexed_images":1}));
    assert_eq!(a, v.invoke(req.clone()));
    fs::remove_file(thumb).unwrap();
    conn.execute("UPDATE image_features SET algorithm_version=0", [])
        .unwrap();
    assert_eq!(v.invoke(req)["palette"][0]["hex"], "#FD3D03");
    assert_eq!(
        card["updated_at"],
        v.invoke(json!({"op":"get_recipe","id":"p"}))["updated_at"]
    );
}

#[test]
fn lift_uses_all_cards_and_collapses_repeated_artists_across_snippets() {
    let v = Vault::new();
    v.snippet("core", "(artist:Blue_Sky:1.2), @Rare, @Common");
    v.card("one", "[[preset:core|core|w=0.5]], (@blue_sky:0.4)", &[]);
    v.card("two", "@Blue_sky, @Rare, @Common", &[]);
    v.card("three", "(@Blue_sky:1.6), @Common", &[]);
    for i in 0..6 {
        v.card(&format!("other-{i}"), "@Common", &[]);
    }
    v.card("blank", "solo", &[]);
    v.sql()
        .execute_batch(
            "DELETE FROM recipe_artists WHERE recipe_id='one' AND artist_key='blue sky';
         CREATE TRIGGER reject_empty_reindex BEFORE DELETE ON recipe_index_state
         WHEN old.recipe_id='blank' BEGIN SELECT RAISE(ABORT,'already indexed'); END;",
        )
        .unwrap();
    let list = v.invoke(json!({"op":"list_artist_graph","platform":"NovelAI","query":"blue_sky"}));
    assert_eq!(list.as_array().unwrap().len(), 1);
    assert_eq!(list[0]["recipe_count"], 3);
    assert_eq!(list[0]["top_partners"][0], "Rare");
    near(list[0]["avg_weight"].as_f64().unwrap(), 1.2);
    near(list[0]["min_weight"].as_f64().unwrap(), 1.0);
    near(list[0]["max_weight"].as_f64().unwrap(), 1.6);
    let report = v.invoke(
        json!({"op":"artist_neighbors","artist_key":"artist:BLUE_sky","schema_id":"nai_v5"}),
    );
    assert_eq!(report["recipes"].as_array().unwrap().len(), 3);
    let partners = &report["partners"];
    assert_eq!(partners[0]["artist_key"], "rare");
    assert_eq!(partners[0]["co_count"], 2);
    assert_eq!(partners[0]["recipe_ids"], json!(["one", "two"]));
    near(partners[0]["lift"].as_f64().unwrap(), 10.0 / 3.0);
    near(
        partners[0]["score"].as_f64().unwrap(),
        2.0 / 7.0 * (10.0_f64 / 3.0).log2(),
    );
    near(partners[0]["avg_weight"].as_f64().unwrap(), 0.75);
    assert_eq!(partners[1]["artist_key"], "common");
    assert_eq!(partners[1]["co_count"], 3);
    assert_eq!(
        v.invoke(json!({"op":"list_artist_graph","platform":"ComfyUI"})),
        json!([])
    );
}

#[test]
fn transitive_impact_and_artist_indexes_follow_raw_writes_deletes_and_slpack() {
    let v = Vault::new();
    v.snippet("inner", "@Red");
    v.snippet("middle", "[[preset:inner|inner|w=1.5]]");
    v.snippet("outer", "[[preset:middle|middle]]");
    let card = v.card("leaf", "[[preset:outer|outer]]", &[]);
    let db = VaultDb::open(&v.0).unwrap();
    let raw: StyleRecipe = serde_json::from_value(
        json!({"id":"negative","schema_id":"nai_v5","title":"negative",
        "negative_raw":"[[preset:middle|middle]]","updated_at":10}),
    )
    .unwrap();
    db.upsert_recipe_raw(&raw).unwrap();
    v.sql()
        .execute(
            "DELETE FROM recipe_dependencies WHERE recipe_id='leaf' AND snippet_id='inner'",
            [],
        )
        .unwrap();
    let impact = json!({"op":"snippet_impact","snippet_id":"inner"});
    assert_eq!(v.invoke(impact.clone())["affected_count"], 2);
    let graph = json!({"op":"list_artist_graph"});
    assert_eq!(v.invoke(graph.clone())[0]["avg_weight"], 1.5);
    v.snippet("inner", "(@Red:2)");
    assert_eq!(v.invoke(graph.clone())[0]["avg_weight"], 3.0);
    let inner: PromptSnippet = serde_json::from_value(
        json!({"id":"inner","name":"inner","raw_text":"@Green","updated_at":50}),
    )
    .unwrap();
    db.upsert_snippet_raw(&inner).unwrap();
    assert_eq!(v.invoke(graph.clone())[0]["artist_key"], "green");
    let dest = Vault::new();
    let pack = v.0.join("tmp.slpack");
    v.invoke(json!({"op":"export_slpack","dest_path":pack}));
    dest.invoke(json!({"op":"import_slpack","src_path":pack}));
    assert_eq!(dest.invoke(graph.clone()), v.invoke(graph.clone()));
    assert_eq!(dest.invoke(impact.clone())["affected_count"], 2);
    assert_eq!(
        db.get_recipe("leaf").unwrap().unwrap().updated_at,
        card["updated_at"]
    );
    db.delete_recipe("negative").unwrap();
    assert_eq!(v.invoke(impact.clone())["affected_count"], 1);
    db.delete_snippet("inner").unwrap();
    // Removing the live snippet leaves the captured fallback, as in prompt rendering.
    assert_eq!(v.invoke(graph.clone())[0]["artist_key"], "red");
    v.snippet("middle", "@Other");
    assert_eq!(v.invoke(impact)["affected_count"], 0);
    assert_eq!(
        db.get_recipe("leaf").unwrap().unwrap().updated_at,
        card["updated_at"]
    );
    db.delete_recipe("leaf").unwrap();
    assert_eq!(v.invoke(graph.clone()), json!([]));
    v.card("bare", "Alias", &[]);
    v.card("explicit", "@Alias", &[]);
    assert_eq!(v.invoke(graph.clone())[0]["recipe_count"], 2);
    db.delete_recipe("explicit").unwrap();
    assert_eq!(v.invoke(graph), json!([]));
}

#[test]
fn lineage_is_atomic_multi_parent_and_survives_soft_deletion() {
    let v = Vault::new();
    v.card("left", "@Blue", &[]);
    v.card("right", "@Red", &[]);
    let request = json!({"op":"save_derived_recipe","operation":"blend","parents":[
        {"recipe_id":"left","ratio":0.4},{"recipe_id":"right","ratio":0.6}],"note":"test blend",
        "recipe":{"id":"new","title":"blend","schema_id":"nai_v5","positive_raw":"@Blue, @Red"}});
    let saved = v.invoke(request.clone());
    assert_eq!(saved["event"]["child_id"], "new");
    assert_eq!(saved["event"]["child_revision"].as_str().unwrap().len(), 64);
    assert_eq!(
        saved["event"]["parents"][0]["revision"]
            .as_str()
            .unwrap()
            .len(),
        64
    );
    assert_eq!(v.response(request.clone())["ok"], false);
    let cloned = v.invoke(json!({"op":"clone_recipe_to_schema","source_id":"new","target_schema_id":"comfy_anima_base"}));
    v.invoke(json!({"op":"delete_recipe","id":"left"}));
    v.invoke(json!({"op":"rebuild_derived_indexes"}));
    let report = v.invoke(json!({"op":"get_recipe_lineage","recipe_id":"new"}));
    assert_eq!(report["parents"].as_array().unwrap().len(), 2);
    assert_eq!(report["parents"][0]["deleted"], true);
    assert_eq!(report["parents"][0]["recipe_id"], "left");
    assert_eq!(report["parents"][1]["ratio"], 0.6);
    assert_eq!(report["children"][0]["recipe_id"], cloned["id"]);
    assert_eq!(report["children"][0]["operation"], "clone_to_schema");
    let parent = v.invoke(json!({"op":"get_recipe_lineage","recipe_id":"left"}));
    assert_eq!(parent["children"][0]["recipe_id"], "new");
    let mut invalid = request;
    invalid["recipe"]["id"] = json!("rollback");
    invalid["parents"] = json!([{"recipe_id":"right","revision":"stale"}]);
    assert_eq!(v.response(invalid.clone())["ok"], false);
    invalid["parents"] = json!([{"recipe_id":"right"}]);
    v.sql().execute_batch("CREATE TRIGGER reject_event BEFORE INSERT ON derivation_events BEGIN SELECT RAISE(ABORT,'event rejected'); END;").unwrap();
    let rejected = v.response(invalid);
    assert!(rejected["error"]
        .as_str()
        .unwrap()
        .contains("event rejected"));
    let leftovers: i64 = v
        .sql()
        .query_row(
            "SELECT (SELECT count(*) FROM recipes WHERE id='rollback')
              + (SELECT count(*) FROM recipes_fts WHERE id='rollback')
              + (SELECT count(*) FROM recipe_artists WHERE recipe_id='rollback')
              + (SELECT count(*) FROM derivation_events WHERE child_id='rollback')",
            [],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(leftovers, 0);
}

#[test]
fn archaeology_discovers_strict_and_reference_pairs_without_crossing_models_or_missing_seed() {
    let v = Vault::new();
    let folder = v.0.join("samples");
    let sub = folder.join("sub");
    fs::create_dir_all(&sub).unwrap();
    let nai = |weight: f64, seed: Value, model: &str, uc: &str, g: u8| {
        let comment = json!({"prompt":format!("1girl, {weight}::artist:Ink::, @Paper"),
            "steps":28,"scale":5.5,"seed":seed,"sampler":"k_euler","noise_schedule":"karras","uc":uc}).to_string();
        png(
            32,
            32,
            |_, _| [220, g, 44, 255],
            &[("Source", model), ("Comment", &comment)],
        )
    };
    let model = "NovelAI Diffusion V5";
    let seed = json!(u64::MAX);
    fs::write(
        folder.join("a.png"),
        nai(1.0, seed.clone(), model, "blur", 10),
    )
    .unwrap();
    fs::write(
        folder.join("b.PNG"),
        nai(1.2, seed.clone(), model, "blur", 180),
    )
    .unwrap();
    fs::write(
        folder.join("c.png"),
        nai(1.1, json!(123), model, "blur", 128),
    )
    .unwrap();
    fs::write(
        folder.join("d.png"),
        nai(
            1.1,
            seed.clone(),
            "NovelAI Diffusion V5 different",
            "blur",
            10,
        ),
    )
    .unwrap();
    fs::write(folder.join("e.png"), nai(1.1, seed, model, "different", 10)).unwrap();
    fs::write(
        folder.join("f.png"),
        nai(1.0, Value::Null, model, "blur", 10),
    )
    .unwrap();
    fs::write(
        folder.join("g.png"),
        nai(1.1, Value::Null, model, "blur", 10),
    )
    .unwrap();
    for (i, weight) in [1.0, 1.2].iter().enumerate() {
        let params = format!("portrait, (artist:Leo:{weight})\nNegative prompt: blurry\nSteps: 30, Sampler: Euler, Schedule type: Karras, CFG scale: 5.5, Seed: 0, Size: 32x32, Model: checkpoint_a");
        fs::write(
            sub.join(format!("{i}.png")),
            png(
                32,
                32,
                |_, _| [20, 50, 190, 255],
                &[("parameters", &params)],
            ),
        )
        .unwrap();
    }
    fs::write(sub.join("bad.json"), "{}").unwrap();
    fs::write(sub.join("bad.jpg"), b"bad bytes").unwrap();
    fs::write(sub.join("skip.txt"), "unrelated").unwrap();
    fs::write(
        sub.join("params.json"),
        json!({"model":"other","prompt":"@Ink","steps":32}).to_string(),
    )
    .unwrap();
    let req = json!({"op":"archaeology_scan","paths":[folder,sub.join("0.png")]});
    let report = v.invoke(req.clone());
    assert_eq!(report["scanned_files"], 12);
    assert_eq!(report["parsed_files"], 10);
    assert_eq!(report["skipped_files"], 2);
    assert_eq!(report["clusters"][0]["count"], 7);
    assert_eq!(report["model_clusters"][0]["count"], 6);
    assert!(report["items"][9]["visual"].is_null());
    let pairs = report["control_pairs"].as_array().unwrap();
    let strict: Vec<_> = pairs.iter().filter(|p| p["kind"] == "strict").collect();
    assert_eq!(strict.len(), 2, "{pairs:#?}");
    assert_eq!(strict[0]["index_a"], 0);
    assert_eq!(strict[0]["index_b"], 1);
    assert_eq!(strict[0]["changed_terms"][0]["status"], "weight_changed");
    assert_eq!(strict[0]["changed_terms"][0]["canonical"], "ink");
    near(
        strict[0]["changed_terms"][0]["delta"].as_f64().unwrap(),
        0.2,
    );
    assert_eq!(strict[0]["param_diffs"], json!([]));
    assert!(
        strict[0]["visual_delta"]["delta_lightness"]
            .as_f64()
            .unwrap()
            > 0.1
    );
    assert_eq!(strict[1]["changed_terms"][0]["canonical"], "leo");
    assert!(pairs.iter().any(|p| p["kind"] == "reference"
        && p["index_a"] == 0
        && p["index_b"] == 2
        && p["param_diffs"][0]["key"] == "seed"
        && p["diff_summary"].as_str().unwrap().contains("123")));
    assert_eq!(report, v.invoke(req));
    assert_eq!(
        v.invoke(json!({"op":"archaeology_scan","paths":[folder],"max_files":2}))["scanned_files"],
        2
    );
    assert_eq!(v.blobs(), 0);
}

#[test]
fn archaeology_limits_and_ordered_comfy_conditioning() {
    let v = Vault::new();
    let missing: Vec<_> = (0..505).map(|i| v.0.join(format!("{i}.json"))).collect();
    for (limit, n) in [(None, 200), (Some(1000), 500)] {
        let report = v.invoke(json!({"op":"archaeology_scan","paths":missing,"max_files":limit}));
        assert_eq!(report["skipped_files"], n);
    }
    let graph = json!({
        "1":{"class_type":"CLIPTextEncode","inputs":{"text":"@a"}},
        "2":{"class_type":"CLIPTextEncode","inputs":{"text":"@b"}},
        "3":{"class_type":"ConditioningCombine","inputs":{"conditioning_2":["2",0],"conditioning_1":["1",0]}},
        "B":{"class_type":"KSampler","inputs":{"positive":["1",0]}},
        "A":{"class_type":"KSampler","inputs":{"positive":["3",0]}}
    });
    let file = v.0.join("workflow.json");
    fs::write(&file, graph.to_string()).unwrap();
    let req = json!({"op":"archaeology_scan","paths":[file]});
    let a = v.invoke(req.clone());
    assert_eq!(a["items"][0]["stages"][0]["positive_prompt"], "@a, @b");
    assert_eq!(a, v.invoke(req));
}

#[test]
fn inverse_artist_applies_the_weighted_threshold_to_expanded_snippets() {
    let v = Vault::new();
    let asset = v.asset(&solid([190, 80, 60]));
    let images = std::slice::from_ref(&asset);
    v.snippet("artist", "@A");
    v.card("base", "@A", images);
    v.card("edge", "[[preset:artist|artist|w=0.35]]", images);
    v.card("above", "[[preset:artist|artist|w=0.36]]", images);
    v.card("zero", "@B", images);
    let hits =
        v.invoke(json!({"op":"visual_search","mode":"inverse_artist","source_recipe_id":"base"}));
    assert_eq!(hits.as_array().unwrap().len(), 2);
    assert_eq!(hits[0]["recipe_id"], "zero");
    assert_eq!(hits[1]["recipe_id"], "edge");
    near(hits[1]["artist_overlap"].as_f64().unwrap(), 0.35);
}

#[test]
fn archaeology_counts_each_changed_parameter_and_rejects_reordered_controls() {
    let v = Vault::new();
    let sample = |id: &str, positive: &str, extra: &str| {
        let path = v.0.join(format!("{id}.png"));
        let params = format!("{positive}\nSteps: 30, Sampler: Euler, CFG scale: 5.5, Seed: 1, Size: 16x16, Model: M, {extra}");
        fs::write(
            &path,
            png(
                16,
                16,
                |_, _| [123, 12, 35, 255],
                &[("parameters", &params)],
            ),
        )
        .unwrap();
        path
    };
    let a = sample(
        "a",
        "portrait, @Rei",
        "Clip skip: 1, Eta: 0, Denoising strength: 0.5",
    );
    let b = sample(
        "b",
        "portrait, (@Rei:1.1)",
        "Eta: 0, Clip skip: 2, Denoising strength: 0.6",
    );
    let c = sample(
        "c",
        "portrait, (@Rei:1.2)",
        "Eta: 1, Clip skip: 2, Denoising strength: 0.6",
    );
    let d = sample(
        "d",
        "(@Rei:1.3), portrait",
        "Clip skip: 1, Eta: 0, Denoising strength: 0.5",
    );
    let pairs = v.invoke(json!({"op":"archaeology_scan","paths":[a,b,c,d]}));
    let pairs = pairs["control_pairs"].as_array().unwrap();
    let from_a: Vec<_> = pairs.iter().filter(|p| p["index_a"] == 0).collect();
    assert_eq!(from_a.len(), 1);
    assert_eq!(from_a[0]["index_b"], 1);
    assert_eq!(from_a[0]["kind"], "reference");
    assert_eq!(from_a[0]["param_diffs"].as_array().unwrap().len(), 2);
    assert_eq!(from_a[0]["param_diffs"][0]["label"], "Clip skip");
}

#[test]
fn h6_inverse_artist_includes_exactly_twenty_eight_of_eighty_hundredths() {
    let v = Vault::new();
    let images = [v.asset(&solid([35, 44, 55]))];
    v.card("source", "(@Ink:0.8)", &images);
    v.card("edge", "(@Ink:0.12), (@Ink:0.16)", &images);
    v.card("above", "(@Ink:0.29)", &images);
    let hits =
        v.invoke(json!({"op":"visual_search","mode":"inverse_artist","source_recipe_id":"source"}));
    assert_eq!(hits.as_array().unwrap().len(), 1);
    assert_eq!(hits[0]["recipe_id"], "edge");
    assert_eq!(hits[0]["artist_overlap"], 0.35);
    let diff =
        styleloom_core::alchemy::diff_recipes(&VaultDb::open(&v.0).unwrap(), "source", "edge")
            .unwrap();
    assert_eq!(diff.artist_jaccard, 0.35);
}

#[test]
fn unreadable_and_undecodable_candidates_do_not_abort_search_or_rebuild() {
    let v = Vault::new();
    let good = v.asset(&solid([42, 50, 55]));
    let bad_read = v.asset(&solid([50, 20, 10]));
    let bad_decode = v.asset(&solid([10, 20, 30]));
    v.card("good", "@A", std::slice::from_ref(&good));
    v.card("broken", "@B", &[bad_read.clone(), bad_decode.clone()]);
    fs::remove_file(v.0.join(bad_read["thumb_rel_path"].as_str().unwrap())).unwrap();
    let path = v.0.join(bad_read["blob_rel_path"].as_str().unwrap());
    fs::remove_file(&path).unwrap();
    fs::create_dir(&path).unwrap();
    fs::write(
        v.0.join(bad_decode["thumb_rel_path"].as_str().unwrap()),
        b"invalid image",
    )
    .unwrap();
    let counts = v.invoke(json!({"op":"rebuild_derived_indexes"}));
    assert_eq!(counts, json!({"indexed_recipes":2,"indexed_images":1}));
    let hits = v.invoke(
        json!({"op":"visual_search","mode":"similar_style","source_sha256":good["sha256"]}),
    );
    assert_eq!(hits.as_array().unwrap().len(), 1);
    assert_eq!(hits[0]["recipe_id"], "good");
}

fn comfy_sample(prompt: &str, seed: u64) -> Value {
    json!({
        "1":{"class_type":"CheckpointLoaderSimple","inputs":{"ckpt_name":"test.safetensors"}},
        "2":{"class_type":"LoraLoader","inputs":{"model":["1",0],"lora_name":"ink","strength_model":0.6,"strength_clip":0.5}},
        "3":{"class_type":"CLIPTextEncode","inputs":{"text":prompt}},
        "4":{"class_type":"EmptyLatentImage","inputs":{"width":256,"height":256}},
        "5":{"class_type":"KSamplerAdvanced","inputs":{"model":["2",0],"positive":["3",0],"latent_image":["4",0],
             "noise_seed":seed,"steps":20,"cfg":6,"sampler_name":"euler","scheduler":"normal","start_at_step":1,"end_at_step":20,"denoise":0.8}}
    })
}

#[test]
fn h17_strict_controls_compare_both_advanced_noise_flags() {
    let v = Vault::new();
    let a = v.0.join("a.json");
    let b = v.0.join("b.json");
    let req = json!({"op":"archaeology_scan","paths":[a,b]});
    let mut graph = comfy_sample("@Ink", 1);
    graph["5"]["inputs"]["add_noise"] = json!("enable");
    graph["5"]["inputs"]["return_with_leftover_noise"] = json!("disable");
    fs::write(&a, graph.to_string()).unwrap();
    graph["3"]["inputs"]["text"] = json!("(@Ink:1.1)");
    graph["6"] = json!({"class_type":"PrimitiveNode","inputs":{"value":"enable"}});
    graph["5"]["inputs"]["add_noise"] = json!(["6", 0]);
    fs::write(&b, graph.to_string()).unwrap();
    let report = v.invoke(req.clone());
    assert_eq!(report["control_pairs"][0]["kind"], "strict");
    assert_eq!(
        report["items"][0]["stages"][0]["extra_fields"],
        json!([
            ["add_noise", "enable"],
            ["denoise", "0.8"],
            ["end_at_step", "20"],
            ["lora.0.strength_clip", "0.5"],
            ["return_with_leftover_noise", "disable"],
            ["start_at_step", "1"]
        ])
    );
    for (node, field, value, expected) in [
        ("6", "value", "disable", "add_noise"),
        (
            "5",
            "return_with_leftover_noise",
            "enable",
            "return_with_leftover_noise",
        ),
    ] {
        let mut changed = graph.clone();
        changed[node]["inputs"][field] = json!(value);
        fs::write(&b, changed.to_string()).unwrap();
        let report = v.invoke(req.clone());
        let pair = &report["control_pairs"][0];
        assert_eq!(pair["kind"], "reference");
        assert_eq!(pair["param_diffs"][0]["key"], format!("extra.{expected}"));
    }
}

#[test]
fn h7_strict_controls_include_comfy_step_range_denoise_and_lora_clip_strength() {
    let v = Vault::new();
    let a = v.0.join("a.json");
    let b = v.0.join("b.json");
    let req = json!({"op":"archaeology_scan","paths":[a,b]});
    fs::write(&a, comfy_sample("@Ink", 1).to_string()).unwrap();
    for (node, field, value, expected) in [
        ("5", "denoise", json!(0.7), "denoise"),
        ("5", "start_at_step", json!(2), "start_at_step"),
        ("5", "end_at_step", json!(18), "end_at_step"),
        ("2", "strength_clip", json!(0.4), "lora.0.strength_clip"),
    ] {
        let mut sample = comfy_sample("(@Ink:1.1)", 1);
        sample[node]["inputs"][field] = value;
        fs::write(&b, sample.to_string()).unwrap();
        let report = v.invoke(req.clone());
        let pair = &report["control_pairs"][0];
        assert_eq!(pair["kind"], "reference", "{report}");
        assert_eq!(pair["param_diffs"][0]["key"], format!("extra.{expected}"));
        assert_eq!(report["truncated_pairs"], false);
    }
    fs::write(&b, comfy_sample("(@Ink:1.1)", 1).to_string()).unwrap();
    assert_eq!(v.invoke(req)["control_pairs"][0]["kind"], "strict");
}

#[test]
fn h7_clip_only_loras_follow_both_conditions_and_deduplicate_shared_loaders() {
    let v = Vault::new();
    let a = v.0.join("a.json");
    let b = v.0.join("b.json");
    let mut graph = comfy_sample("@Ink", 1);
    graph["2"]["inputs"]["clip"] = json!(["6", 1]);
    graph["6"] = json!({"class_type":"LoraLoader","inputs":{"clip":["1",1],"lora_name":"upstream","strength_clip":0.2}});
    graph["7"] = json!({"class_type":"LoraLoader","inputs":{"clip":["2",1],"lora_name":"ink","strength_clip":0.3}});
    graph["3"]["inputs"]["clip"] = json!(["7", 1]);
    graph["8"] = json!({"class_type":"LoraLoader","inputs":{"clip":["2",1],"lora_name":"negative","strength_clip":["12",0]}});
    graph["9"] = json!({"class_type":"CLIPTextEncodeLumina2","inputs":{"user_prompt":"blur","clip":["11",0]}});
    graph["10"] = json!({"class_type":"LoraLoaderModelOnly","inputs":{"model":["2",0],"lora_name":"model","strength_model":0.7}});
    graph["11"] = json!({"class_type":"CLIPSetLastLayer","inputs":{"clip":["8",1]}});
    graph["12"] = json!({"class_type":"PrimitiveNode","inputs":{"value":0.4}});
    graph["5"]["inputs"]["negative"] = json!(["9", 0]);
    graph["5"]["inputs"]["model"] = json!(["10", 0]);
    fs::write(&a, graph.to_string()).unwrap();
    let req = json!({"op":"archaeology_scan","paths":[a,b]});
    graph["3"]["inputs"]["text"] = json!("(@Ink:1.1)");
    for (node, field, index) in [
        ("6", "strength_clip", 2),
        ("7", "strength_clip", 3),
        ("12", "value", 4),
    ] {
        let mut changed = graph.clone();
        changed[node]["inputs"][field] = json!(0.9);
        fs::write(&b, changed.to_string()).unwrap();
        let report = v.invoke(req.clone());
        let stage = &report["items"][0]["stages"][0];
        assert_eq!(stage["negative_prompt"], "blur");
        assert_eq!(
            stage["loras"],
            json!([
                {"name":"ink","weight":0.6}, {"name":"model","weight":0.7},
                {"name":"upstream","weight":0.0}, {"name":"ink","weight":0.0},
                {"name":"negative","weight":0.0}
            ])
        );
        assert_eq!(
            stage["extra_fields"],
            json!([
                ["denoise", "0.8"],
                ["end_at_step", "20"],
                ["lora.0.strength_clip", "0.5"],
                ["lora.2.strength_clip", "0.2"],
                ["lora.3.strength_clip", "0.3"],
                ["lora.4.strength_clip", "0.4"],
                ["start_at_step", "1"]
            ])
        );
        let pair = &report["control_pairs"][0];
        assert_eq!(pair["kind"], "reference");
        assert_eq!(
            pair["param_diffs"][0]["key"],
            format!("extra.lora.{index}.strength_clip")
        );
    }
    fs::write(&b, graph.to_string()).unwrap();
    assert_eq!(v.invoke(req)["control_pairs"][0]["kind"], "strict");
}

#[test]
fn h8_control_pair_bounds_unicode_terms_summary_and_parameter_displays() {
    let v = Vault::new();
    let long = "雪🦊".repeat(2048);
    let mut paths = vec![];
    for (suffix, weight) in [("a", 1.0), ("b", 1.1)] {
        let path = v.0.join(format!("{suffix}.json"));
        let mut graph = comfy_sample(&format!("(@{long}:{weight}), {long}{suffix}"), 1);
        graph["5"]["inputs"]["sampler_name"] = json!(format!("{long}{suffix}"));
        graph["2"]["inputs"]["lora_name"] = json!(format!("{long}{suffix}"));
        fs::write(&path, graph.to_string()).unwrap();
        paths.push(path);
    }
    let report = v.invoke(json!({"op":"archaeology_scan","paths":paths}));
    let pair = &report["control_pairs"][0];
    assert_eq!(pair["kind"], "reference");
    let check = |v: &Value| {
        let text = v.as_str().unwrap();
        assert_eq!(text.chars().count(), 256);
        assert!(text.ends_with('…'));
    };
    check(&pair["diff_summary"]);
    let terms = pair["changed_terms"].as_array().unwrap();
    assert_eq!(terms.len(), 3);
    assert_eq!(terms[0]["status"], "weight_changed");
    for field in ["canonical", "display_name", "original_a", "original_b"] {
        check(&terms[0][field]);
    }
    assert_eq!(terms[1]["status"], "removed");
    assert_eq!(terms[2]["status"], "added");
    let params = pair["param_diffs"].as_array().unwrap();
    assert_eq!(params.len(), 2);
    for param in params {
        check(&param["value_a"]);
        check(&param["value_b"]);
    }
    assert!(pair.to_string().len() < 16 * 1024);
    assert_eq!(
        report["items"][0]["stages"][0]["sampler"],
        format!("{long}a")
    );
}

#[test]
fn h8_scanning_bounds_directory_entries_pairs_and_changed_terms_and_favors_strict() {
    let v = Vault::new();
    let skipped = v.0.join("unsupported");
    fs::create_dir(&skipped).unwrap();
    for i in 0..10 {
        fs::write(skipped.join(format!("{i}.txt")), "").unwrap();
    }
    let samples = v.0.join("samples");
    fs::create_dir(&samples).unwrap();
    for i in 0..24 {
        let mut prompt = format!("(@Ink:{:.2})", 1.0 + i as f64 / 100.0);
        for j in 0..30 {
            prompt.push_str(&format!(", item_{}_{j}", i.min(22)));
        }
        fs::write(
            samples.join(format!("{i:02}.json")),
            comfy_sample(&prompt, i.min(22)).to_string(),
        )
        .unwrap();
    }
    let mut roots = vec![skipped; 500];
    roots.push(samples.clone());
    let exhausted = v.invoke(json!({"op":"archaeology_scan","paths":roots}));
    assert_eq!(exhausted["scanned_files"], 0);
    let req = json!({"op":"archaeology_scan","paths":[samples]});
    let report = v.invoke(req);
    assert_eq!(report["parsed_files"], 24);
    assert_eq!(report["truncated_pairs"], true);
    let pairs = report["control_pairs"].as_array().unwrap();
    assert_eq!(pairs.len(), 200);
    assert_eq!(pairs[0]["kind"], "strict");
    assert_eq!(pairs[0]["index_a"], 22);
    assert_eq!(pairs[0]["index_b"], 23);
    assert_eq!(pairs[1]["changed_terms"].as_array().unwrap().len(), 24);
    assert!(pairs[1..]
        .windows(2)
        .all(|p| p[0]["artist_overlap"].as_f64() >= p[1]["artist_overlap"].as_f64()));
    assert!(pairs
        .iter()
        .all(|p| p["changed_terms"].as_array().unwrap().len() <= 24));
}
