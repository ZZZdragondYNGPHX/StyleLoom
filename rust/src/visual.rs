//! Visual DNA is computed from the saved thumbnail, or the original if absent.
//! External queries and archaeology use the same extractor without importing assets.
use crate::db::VaultDb;
use crate::models::{CoreError, CoreResult};
use crate::semantic::weighted_jaccard;
use base64::{engine::general_purpose::STANDARD, Engine};
use image::imageops::{resize, FilterType};
use image::{GrayImage, Luma};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap};
use std::sync::OnceLock;

pub const ALGORITHM_VERSION: u32 = 1;

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct PaletteColor {
    pub hex: String,
    pub l: f64,
    pub a: f64,
    pub b: f64,
    pub share: f64,
}

/// Normalized to [0, 1], except warmth, the projection onto 55° in [-1, 1].
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct VisualRadar {
    pub lightness: f64,
    pub contrast: f64,
    pub chroma: f64,
    pub warmth: f64,
    pub edge_density: f64,
    pub texture_energy: f64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct VisualDna {
    pub algorithm_version: u32,
    pub palette: Vec<PaletteColor>,
    pub radar: VisualRadar,
    /// Twelve 30° sectors followed by the achromatic bin (C < 0.03).
    pub hue_histogram: [f64; 13],
    pub lightness_histogram: [f64; 10],
    pub chroma_histogram: [f64; 10],
    pub dhash: String,
    pub phash: String,
    pub low_confidence_hash: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct VisualDelta {
    pub delta_lightness: f64,
    pub delta_contrast: f64,
    pub delta_chroma: f64,
    pub delta_warmth: f64,
    pub delta_edge_density: f64,
    pub delta_texture_energy: f64,
}

pub fn visual_delta(a: &VisualDna, b: &VisualDna) -> VisualDelta {
    let (a, b) = (&a.radar, &b.radar);
    VisualDelta {
        delta_lightness: b.lightness - a.lightness,
        delta_contrast: b.contrast - a.contrast,
        delta_chroma: b.chroma - a.chroma,
        delta_warmth: b.warmth - a.warmth,
        delta_edge_density: b.edge_density - a.edge_density,
        delta_texture_energy: b.texture_energy - a.texture_energy,
    }
}

type Lab = [f64; 3];

fn linear_lut() -> &'static [f64; 256] {
    static LUT: OnceLock<[f64; 256]> = OnceLock::new();
    LUT.get_or_init(|| {
        std::array::from_fn(|i| {
            let x = i as f64 / 255.0;
            if x <= 0.04045 {
                x / 12.92
            } else {
                ((x + 0.055) / 1.055).powf(2.4)
            }
        })
    })
}

// CSS Color 4 D65, with the linear sRGB → XYZ → LMS matrices multiplied out.
fn oklab([r, g, b]: [f64; 3]) -> Lab {
    let l = (0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b).cbrt();
    let m = (0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b).cbrt();
    let s = (0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b).cbrt();
    [
        0.210454268309314 * l + 0.793617774702305 * m - 0.004072043011619 * s,
        1.977998532431168 * l - 2.428592242048580 * m + 0.450593709617411 * s,
        0.025904042465548 * l + 0.782771712457530 * m - 0.808675754923077 * s,
    ]
}

fn srgb_hex([l, a, b]: Lab) -> String {
    let l1 = (l + 0.3963377774 * a + 0.2158037573 * b).powi(3);
    let m1 = (l - 0.1055613458 * a - 0.0638541728 * b).powi(3);
    let s1 = (l - 0.0894841775 * a - 1.2914855480 * b).powi(3);
    let channel = |v: f64| {
        let x = if v <= 0.0031308 {
            12.92 * v
        } else {
            1.055 * v.powf(1.0 / 2.4) - 0.055
        };
        (x.clamp(0.0, 1.0) * 255.0).round() as u8
    };
    let r = channel(4.0767416621 * l1 - 3.3077115913 * m1 + 0.2309699292 * s1);
    let g = channel(-1.2684380046 * l1 + 2.6097574011 * m1 - 0.3413193965 * s1);
    let b = channel(-0.0041960863 * l1 - 0.7034186147 * m1 + 1.7076147010 * s1);
    format!("#{r:02X}{g:02X}{b:02X}")
}

fn dist_sq(a: Lab, b: Lab) -> f64 {
    (a[0] - b[0]).powi(2) + (a[1] - b[1]).powi(2) + (a[2] - b[2]).powi(2)
}

#[derive(Default, Clone, Copy)]
struct WeightedColor {
    sum: [f64; 3],
    weight: f64,
}

impl WeightedColor {
    fn add(&mut self, channels: [f64; 3], weight: f64) {
        for (sum, v) in self.sum.iter_mut().zip(channels) {
            *sum += v * weight;
        }
        self.weight += weight;
    }
    fn mean(&self) -> [f64; 3] {
        self.sum.map(|c| c / self.weight)
    }
}

fn palette(buckets: Vec<WeightedColor>, total: f64) -> Vec<PaletteColor> {
    let points: Vec<_> = buckets.iter().map(|p| (p.mean(), p.weight)).collect();
    let mut centers = vec![];
    while centers.len() < 5 {
        let (score, color) = points
            .iter()
            .map(|&(lab, w)| {
                let nearest = centers
                    .iter()
                    .map(|&c| dist_sq(c, lab))
                    .reduce(f64::min)
                    .unwrap_or(1.0);
                (w * nearest, lab)
            })
            .max_by(|a, b| a.0.total_cmp(&b.0))
            .unwrap();
        if score <= 0.0 {
            break;
        }
        centers.push(color);
    }
    let mut groups = Vec::new();
    for _ in 0..8 {
        groups = vec![WeightedColor::default(); centers.len()];
        for &(lab, w) in &points {
            let (index, _) = centers
                .iter()
                .enumerate()
                .min_by(|(_, a), (_, b)| dist_sq(lab, **a).total_cmp(&dist_sq(lab, **b)))
                .unwrap();
            groups[index].add(lab, w);
        }
        groups.retain(|p| p.weight > 0.0);
        centers = groups.iter().map(WeightedColor::mean).collect();
    }
    // Re-test the merged center, since its new position may be close to a third.
    while let Some((i, j)) = (0..groups.len()).find_map(|i| {
        (i + 1..groups.len())
            .find(|&j| dist_sq(groups[i].mean(), groups[j].mean()) < 0.06 * 0.06)
            .map(|j| (i, j))
    }) {
        let other = groups.remove(j);
        groups[i].add(other.mean(), other.weight);
    }
    groups.sort_by(|a, b| b.weight.total_cmp(&a.weight));
    groups
        .iter()
        .map(|p| {
            let [l, a, b] = p.mean();
            PaletteColor {
                hex: srgb_hex([l, a, b]),
                l,
                a,
                b,
                share: p.weight / total,
            }
        })
        .collect()
}

// Integrate each output pixel's full footprint in premultiplied linear RGB.
// No hidden RGB from transparent pixels can bleed into a visible pixel.
fn sample(image: &image::RgbaImage) -> (usize, usize, Vec<WeightedColor>) {
    let (w, h) = image.dimensions();
    let scale = 96.0 / w.max(h) as f64;
    let width = (w as f64 * scale).round().max(1.0) as usize;
    let height = (h as f64 * scale).round().max(1.0) as usize;
    let lut = linear_lut();
    let mut pixels = Vec::with_capacity(width * height);
    let span = |index: usize, src: u32, dst: usize| {
        let start = index as u64 * src as u64;
        let end = start + src as u64;
        let dst = dst as u64;
        (start / dst..end.div_ceil(dst)).map(move |i| {
            let overlap = end.min((i + 1) * dst) - start.max(i * dst);
            (i as u32, overlap as f64 / src as f64)
        })
    };
    for y in 0..height {
        for x in 0..width {
            let mut pixel = WeightedColor::default();
            for (sy, dy) in span(y, h, height) {
                for (sx, dx) in span(x, w, width) {
                    let [r, g, b, a] = image.get_pixel(sx, sy).0;
                    pixel.add(
                        [r, g, b].map(|v| lut[v as usize]),
                        dx * dy * a as f64 / 255.0,
                    );
                }
            }
            pixels.push(pixel);
        }
    }
    (width, height, pixels)
}

fn structure(width: usize, height: usize, pixels: &[(f64, f64)], total: f64) -> (f64, f64) {
    let mut edges = 0.0;
    let mut residual = 0.0;
    for (i, &(l, alpha)) in pixels.iter().enumerate() {
        if alpha == 0.0 {
            continue;
        }
        let (x, y) = (i % width, i / width);
        let neighbor = |dx, dy| {
            let nx = x.saturating_add_signed(dx).min(width - 1);
            let ny = y.saturating_add_signed(dy).min(height - 1);
            let (value, opacity) = pixels[ny * width + nx];
            (value - l) * opacity
        };
        let [nw, n, ne, w, e, sw, s, se] = [
            (-1, -1),
            (0, -1),
            (1, -1),
            (-1, 0),
            (1, 0),
            (-1, 1),
            (0, 1),
            (1, 1),
        ]
        .map(|(dx, dy)| neighbor(dx, dy));
        let gx = ne + 2.0 * e + se - nw - 2.0 * w - sw;
        let gy = sw + 2.0 * s + se - nw - 2.0 * n - ne;
        if gx.hypot(gy) / 4.0 > 0.12 {
            edges += alpha;
        }
        residual += alpha * ((nw + n + ne + w + e + sw + s + se) / 8.0).powi(2);
    }
    (
        (edges / total).clamp(0.0, 1.0),
        (residual / total).sqrt().clamp(0.0, 1.0),
    )
}

fn hashes(gray: &GrayImage) -> (String, String) {
    let small = resize(gray, 9, 8, FilterType::Triangle);
    let mut dhash = 0_u64;
    for row in small.rows() {
        let mut prev = None;
        for p in row {
            if let Some(v) = prev {
                dhash = (dhash << 1) | u64::from(v > p[0]);
            }
            prev = Some(p[0]);
        }
    }
    // Orthonormal DCT-II, retaining only the first eight frequencies per axis.
    static BASIS: OnceLock<[[f64; 32]; 8]> = OnceLock::new();
    let basis = BASIS.get_or_init(|| {
        std::array::from_fn(|k| {
            let norm = if k == 0 { 1.0 / 32_f64.sqrt() } else { 0.25 };
            std::array::from_fn(|x| {
                norm * (std::f64::consts::PI * (x as f64 + 0.5) * k as f64 / 32.0).cos()
            })
        })
    });
    let image = resize(gray, 32, 32, FilterType::Triangle);
    let mut rows = [[0.0; 8]; 32];
    for (row, pixels) in rows.iter_mut().zip(image.as_raw().chunks_exact(32)) {
        for (out, kernel) in row.iter_mut().zip(basis) {
            *out = pixels.iter().zip(kernel).map(|(&v, c)| v as f64 * c).sum();
        }
    }
    let mut dct = [0.0; 64];
    for (out, kernel) in dct.chunks_exact_mut(8).zip(basis) {
        for (k, v) in out.iter_mut().enumerate() {
            let coeff: f64 = rows.iter().zip(kernel).map(|(r, c)| r[k] * c).sum();
            *v = if coeff.abs() < 1e-9 { 0.0 } else { coeff };
        }
    }
    let mut sorted = dct;
    sorted.sort_by(f64::total_cmp);
    let median = (sorted[31] + sorted[32]) * 0.5;
    let phash = dct
        .iter()
        .fold(0_u64, |bits, &v| (bits << 1) | u64::from(v > median));
    (format!("{dhash:016x}"), format!("{phash:016x}"))
}

pub fn extract_visual_dna_from_bytes(bytes: &[u8]) -> CoreResult<VisualDna> {
    let image = image::load_from_memory(bytes)
        .map_err(|e| CoreError::Parse(format!("图片解码失败：{e}")))?
        .into_rgba8();
    let (width, height, samples) = sample(&image);
    let total: f64 = samples.iter().map(|p| p.weight).sum();
    if total == 0.0 {
        return Err(CoreError::InvalidInput("全透明图片没有可提取的颜色".into()));
    }
    let mut buckets = BTreeMap::<[i32; 3], WeightedColor>::new();
    let mut pixels = Vec::with_capacity(samples.len());
    let mut hue_histogram = [0.0; 13];
    let mut lightness_histogram = [0.0; 10];
    let mut chroma_histogram = [0.0; 10];
    let (mut lightness, mut chroma, mut projection, mut colorful) = (0.0, 0.0, 0.0, 0.0);
    let (sin, cos) = 55_f64.to_radians().sin_cos();
    for p in samples {
        let w = p.weight;
        if w == 0.0 {
            pixels.push((0.0, 0.0));
            continue;
        }
        let lab @ [l, a, b] = oklab(p.mean());
        let c = a.hypot(b);
        let hue = if c < 0.03 {
            12
        } else {
            projection += (a * cos + b * sin) * w;
            colorful += c * w;
            (b.atan2(a).to_degrees().rem_euclid(360.0) / 30.0) as usize % 12
        };
        hue_histogram[hue] += w;
        lightness_histogram[((l * 10.0) as usize).min(9)] += w;
        chroma_histogram[((c * 40.0) as usize).min(9)] += w;
        lightness += l * w;
        chroma += c * w;
        pixels.push((l, w));
        buckets
            .entry(lab.map(|v| (v * 32.0).round() as i32))
            .or_default()
            .add(lab, w);
    }
    let lightness = (lightness / total).clamp(0.0, 1.0);
    let variance = pixels
        .iter()
        .map(|(l, w)| w * (l - lightness).powi(2))
        .sum::<f64>()
        / total;
    let (edge_density, texture_energy) = structure(width, height, &pixels, total);
    let gray = GrayImage::from_fn(width as u32, height as u32, |x, y| {
        let (l, w) = pixels[y as usize * width + x as usize];
        Luma([((lightness + w * (l - lightness)) * 255.0).round() as u8])
    });
    let (dhash, phash) = hashes(&gray);
    pixels.sort_by(|a, b| a.0.total_cmp(&b.0));
    let percentile = |q: f64| {
        let mut cumulative = 0.0;
        for &(l, w) in &pixels {
            cumulative += w;
            if cumulative >= q * total {
                return l;
            }
        }
        lightness
    };
    Ok(VisualDna {
        algorithm_version: ALGORITHM_VERSION,
        palette: palette(buckets.into_values().collect(), total),
        radar: VisualRadar {
            lightness,
            contrast: (percentile(0.9) - percentile(0.1)).clamp(0.0, 1.0),
            chroma: (chroma / total / 0.25).clamp(0.0, 1.0),
            warmth: if colorful > 0.0 {
                (projection / colorful).clamp(-1.0, 1.0)
            } else {
                0.0
            },
            edge_density,
            texture_energy,
        },
        hue_histogram: hue_histogram.map(|v| v / total),
        lightness_histogram: lightness_histogram.map(|v| v / total),
        chroma_histogram: chroma_histogram.map(|v| v / total),
        dhash,
        phash,
        low_confidence_hash: variance < 0.0001,
    })
}

impl PaletteColor {
    fn lab(&self) -> Lab {
        [self.l, self.a, self.b]
    }
}

// Greedy transport over at most 25 edges. Each unit of palette mass is spent once.
fn palette_distance(a: &[PaletteColor], b: &[PaletteColor]) -> f64 {
    let mut edges = Vec::with_capacity(a.len() * b.len());
    for (i, x) in a.iter().enumerate() {
        for (j, y) in b.iter().enumerate() {
            edges.push((dist_sq(x.lab(), y.lab()).sqrt(), i, j));
        }
    }
    edges.sort_by(|a, b| a.0.total_cmp(&b.0));
    let mut left: Vec<_> = a.iter().map(|p| p.share).collect();
    let mut right: Vec<_> = b.iter().map(|p| p.share).collect();
    let mut cost = 0.0;
    for (distance, i, j) in edges {
        let mass = left[i].min(right[j]);
        left[i] -= mass;
        right[j] -= mass;
        cost += distance * mass;
    }
    cost
}

fn style_score(a: &VisualDna, b: &VisualDna) -> f64 {
    let d = visual_delta(a, b);
    let distance = 0.55 * palette_distance(&a.palette, &b.palette)
        + 0.10 * d.delta_lightness.abs()
        + 0.08 * d.delta_contrast.abs()
        + 0.07 * d.delta_chroma.abs()
        + 0.04 * d.delta_warmth.abs()
        + 0.06 * d.delta_edge_density.abs()
        + 0.06 * d.delta_texture_energy.abs();
    (-3.0 * distance).exp()
}

fn duplicate_score(a: &VisualDna, b: &VisualDna) -> (f64, String) {
    if a.low_confidence_hash || b.low_confidence_hash {
        return (
            style_score(a, b).powi(3),
            "低方差图片，按色谱和结构比对".into(),
        );
    }
    let bits = |s: &str| u64::from_str_radix(s, 16).unwrap_or_default();
    let distance = (bits(&a.dhash) ^ bits(&b.dhash)).count_ones()
        + (bits(&a.phash) ^ bits(&b.phash)).count_ones();
    let score = 0.94 * (1.0 - distance as f64 / 128.0) + 0.06 * style_score(a, b);
    (score, format!("双哈希汉明距离 {distance}/128"))
}

struct MoodFilter<'a> {
    mood: Option<&'a str>,
    target: Option<Lab>,
}

impl<'a> MoodFilter<'a> {
    fn new(mood: Option<&'a str>, hex: Option<&str>) -> CoreResult<Self> {
        if !matches!(
            mood,
            None | Some("warm" | "cool" | "muted" | "bright" | "dark")
        ) {
            return Err(CoreError::InvalidInput("未知氛围".into()));
        }
        let target = if let Some(hex) = hex {
            let mut rgb = [0; 3];
            hex::decode_to_slice(hex.strip_prefix('#').unwrap_or(hex), &mut rgb)
                .map_err(|_| CoreError::InvalidInput("目标色应为 #RRGGBB".into()))?;
            Some(oklab(rgb.map(|v| linear_lut()[v as usize])))
        } else {
            None
        };
        if mood.is_none() && target.is_none() {
            return Err(CoreError::InvalidInput("请选择氛围或目标色".into()));
        }
        Ok(Self { mood, target })
    }

    fn score(&self, dna: &VisualDna) -> Option<(f64, String)> {
        let r = &dna.radar;
        let (score, reason) = match self.mood {
            Some("warm") if r.warmth > 0.0 => (r.warmth, "暖色"),
            Some("cool") if r.warmth < 0.0 => (-r.warmth, "冷色"),
            Some("muted") if r.chroma < 0.35 => (1.0 - r.chroma, "低饱和"),
            Some("bright") if r.lightness >= 0.65 => (r.lightness, "明亮"),
            Some("dark") if r.lightness <= 0.45 => (1.0 - r.lightness, "深暗"),
            None => (1.0, "色板"),
            _ => return None,
        };
        if let Some(target) = self.target {
            let dist = dna
                .palette
                .iter()
                .map(|p| dist_sq(target, p.lab()))
                .reduce(f64::min)?
                .sqrt();
            if dist > 0.15 {
                return None;
            }
            Some((
                (1.0 - dist / 0.15) * (0.8 + 0.2 * score),
                format!("{reason}，目标色差 ΔE OK {dist:.4}"),
            ))
        } else {
            Some((score, format!("符合{reason}氛围")))
        }
    }
}

#[derive(Debug, Serialize)]
pub struct VisualSearchHit {
    pub recipe_id: String,
    pub recipe_title: String,
    pub schema_id: String,
    pub matched_sha256: String,
    pub thumb_rel_path: String,
    pub visual_score: f64,
    pub artist_overlap: f64,
    pub palette: Vec<PaletteColor>,
    pub reason: String,
}

pub struct VisualQuery<'a> {
    pub mode: &'a str,
    pub source_recipe_id: Option<&'a str>,
    pub source_sha256: Option<&'a str>,
    pub file_path: Option<&'a str>,
    pub data_b64: Option<&'a str>,
    pub mood: Option<&'a str>,
    pub target_hex: Option<&'a str>,
    pub platform: Option<&'a str>,
    pub schema_id: Option<&'a str>,
    pub limit: Option<usize>,
}

pub fn visual_search(db: &VaultDb, q: VisualQuery<'_>) -> CoreResult<Vec<VisualSearchHit>> {
    let mood = match q.mode {
        "mood_filter" => Some(MoodFilter::new(q.mood, q.target_hex)?),
        "similar_style" | "inverse_artist" | "near_duplicate" => None,
        _ => return Err(CoreError::InvalidInput("未知视觉检索模式".into())),
    };
    let source = if mood.is_some() {
        None
    } else if let Some(path) = q.file_path {
        Some(extract_visual_dna_from_bytes(&std::fs::read(path)?)?)
    } else if let Some(data) = q.data_b64 {
        let bytes = STANDARD
            .decode(data.trim())
            .map_err(|e| CoreError::InvalidInput(format!("Invalid base64: {e}")))?;
        Some(extract_visual_dna_from_bytes(&bytes)?)
    } else if let Some(sha) = q.source_sha256 {
        Some(db.get_visual_features(sha)?)
    } else if let Some(id) = q.source_recipe_id {
        Some(
            db.get_recipe_visual_features(id)?
                .ok_or_else(|| CoreError::NotFound("源卡片没有封面".into()))?,
        )
    } else {
        return Err(CoreError::InvalidInput("请提供用于检索的图片或卡片".into()));
    };
    db.ensure_recipe_indexes()?;
    let mut artist_stmt = db
        .conn
        .prepare("SELECT artist_key, effective_weight FROM recipe_artists WHERE recipe_id=?1")?;
    let mut weights = |id: &str| -> CoreResult<BTreeMap<String, f64>> {
        let rows = artist_stmt.query_map([id], |r| Ok((r.get(0)?, r.get(1)?)))?;
        Ok(rows.collect::<Result<_, _>>()?)
    };
    let artists = q
        .source_recipe_id
        .map(&mut weights)
        .transpose()?
        .unwrap_or_default();
    if q.mode == "inverse_artist" && artists.is_empty() {
        return Err(CoreError::InvalidInput(
            "反向检索需要有画师信息的源卡片".into(),
        ));
    }
    let mut stmt = db.conn.prepare(
        "SELECT r.id, r.title, r.schema_id, i.sha256, a.thumb_rel_path
         FROM recipe_images i JOIN recipes r ON r.id=i.recipe_id
         JOIN image_assets a ON i.sha256=a.sha256 LEFT JOIN schemas s ON r.schema_id=s.id
         WHERE NOT r.deleted AND (?1 IS NULL OR s.platform=?1) AND (?2 IS NULL OR r.schema_id=?2)
         AND (?3 IS NULL OR r.id<>?3) ORDER BY r.id,i.sha256",
    )?;
    let candidates = stmt
        .query_map(
            rusqlite::params![
                q.platform.filter(|s| !s.is_empty()),
                q.schema_id.filter(|s| !s.is_empty()),
                q.source_recipe_id
            ],
            |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, String>(3)?,
                    r.get::<_, String>(4)?,
                ))
            },
        )?
        .collect::<Result<Vec<_>, _>>()?;
    let mut best: HashMap<String, VisualSearchHit> = HashMap::new();
    let mut features = HashMap::new();
    for (id, title, schema_id, sha, thumb) in candidates {
        let overlap = if artists.is_empty() {
            0.0
        } else {
            let other = weights(&id)?;
            if q.mode == "inverse_artist" && other.is_empty() {
                continue;
            }
            let overlap = weighted_jaccard(&artists, &other)?;
            if q.mode == "inverse_artist" && overlap.intersection * 100 > overlap.union * 35 {
                continue;
            }
            overlap.score()
        };
        let feature = match features.entry(sha.clone()) {
            std::collections::hash_map::Entry::Occupied(e) => e.into_mut(),
            std::collections::hash_map::Entry::Vacant(e) => {
                e.insert(db.available_visual_features(&sha)?)
            }
        };
        let Some(dna) = feature else {
            continue;
        };
        let (score, reason) = match (&source, &mood) {
            (_, Some(filter)) => match filter.score(dna) {
                Some(hit) => hit,
                None => continue,
            },
            (Some(src), _) if q.mode == "near_duplicate" => duplicate_score(src, dna),
            (Some(src), _) if q.mode == "inverse_artist" => (
                style_score(src, dna) * (1.0 - 0.3 * overlap),
                format!("画风相近，画师重合度 {:.1}%", overlap * 100.0),
            ),
            (Some(src), _) => (
                style_score(src, dna),
                "按主色谱、明暗、冷暖与纹理匹配".into(),
            ),
            _ => unreachable!(),
        };
        if best.get(&id).is_some_and(|hit| hit.visual_score >= score) {
            continue;
        }
        best.insert(
            id.clone(),
            VisualSearchHit {
                recipe_id: id,
                recipe_title: title,
                schema_id,
                matched_sha256: sha,
                thumb_rel_path: thumb,
                visual_score: score.clamp(0.0, 1.0),
                artist_overlap: overlap,
                palette: dna.palette.clone(),
                reason,
            },
        );
    }
    let mut hits: Vec<_> = best.into_values().collect();
    hits.sort_by(|a, b| {
        b.visual_score
            .total_cmp(&a.visual_score)
            .then_with(|| a.recipe_id.cmp(&b.recipe_id))
    });
    hits.truncate(q.limit.unwrap_or(50));
    Ok(hits)
}
