import 'core_models.dart';

double _toDouble(dynamic v, [double fallback = 0.0]) {
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v) ?? fallback;
  return fallback;
}

double? _toNullableDouble(dynamic v) {
  if (v == null) return null;
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v);
  return null;
}

int _toInt(dynamic v, [int fallback = 0]) {
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v) ?? fallback;
  return fallback;
}

int? _toNullableInt(dynamic v) {
  if (v == null) return null;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v);
  return null;
}

List<String> _toStringList(dynamic v) {
  if (v is List) return v.map((e) => '$e').toList();
  return const [];
}

List<double> _toDoubleList(dynamic v) {
  if (v is List) return v.map((e) => _toDouble(e)).toList();
  return const [];
}

List<int> _toIntList(dynamic v) {
  if (v is List) return v.map((e) => _toInt(e)).toList();
  return const [];
}

Map<String, dynamic> _asMap(dynamic v) {
  if (v is Map<String, dynamic>) return v;
  if (v is Map) return Map<String, dynamic>.from(v);
  return const {};
}

class ResolvedTerm {
  const ResolvedTerm({
    required this.original,
    required this.canonical,
    required this.displayName,
    required this.role,
    required this.side,
    required this.weight,
    required this.enabled,
    this.sourcePath = const [],
    this.nodeIndex = 0,
    this.fromSnippetId,
    this.fromSnippetName,
  });

  final String original;
  final String canonical;
  final String displayName;
  final String role;
  final String side;
  final double weight;
  final bool enabled;
  final List<String> sourcePath;
  final int nodeIndex;
  final String? fromSnippetId;
  final String? fromSnippetName;

  factory ResolvedTerm.fromJson(Map<String, dynamic> j) => ResolvedTerm(
    original: j['original'] as String? ?? '',
    canonical: j['canonical'] as String? ?? '',
    displayName: j['display_name'] as String? ?? '',
    role: j['role'] as String? ?? 'unknown',
    side: j['side'] as String? ?? 'positive',
    weight: _toDouble(j['weight'], 1.0),
    enabled: j['enabled'] as bool? ?? true,
    sourcePath: _toStringList(j['source_path']),
    nodeIndex: _toInt(j['node_index']),
    fromSnippetId: j['from_snippet_id'] as String?,
    fromSnippetName: j['from_snippet_name'] as String?,
  );
}

class ResolvedPrompt {
  const ResolvedPrompt({
    this.terms = const [],
    this.dependencies = const [],
    this.missingSnippets = const [],
    this.cyclicSnippets = const [],
    this.depthTruncated = false,
    this.contentHash = '',
    this.artistCount = 0,
    this.totalArtistWeight = 0.0,
    this.effectiveArtistCount = 0.0,
    this.roleCounts = const {},
  });

  final List<ResolvedTerm> terms;
  final List<String> dependencies;
  final List<String> missingSnippets;
  final List<String> cyclicSnippets;
  final bool depthTruncated;
  final String contentHash;
  final int artistCount;
  final double totalArtistWeight;
  final double effectiveArtistCount;
  final Map<String, int> roleCounts;

  factory ResolvedPrompt.fromJson(Map<String, dynamic> j) {
    final rawCounts = _asMap(j['role_counts']);
    return ResolvedPrompt(
      terms: ((j['terms'] as List?) ?? const [])
          .map((e) => ResolvedTerm.fromJson(_asMap(e)))
          .toList(),
      dependencies: _toStringList(j['dependencies']),
      missingSnippets: _toStringList(j['missing_snippets']),
      cyclicSnippets: _toStringList(j['cyclic_snippets']),
      depthTruncated: j['depth_truncated'] as bool? ?? false,
      contentHash: j['content_hash'] as String? ?? '',
      artistCount: _toInt(j['artist_count']),
      totalArtistWeight: _toDouble(j['total_artist_weight']),
      effectiveArtistCount: _toDouble(j['effective_artist_count']),
      roleCounts: {
        for (final entry in rawCounts.entries)
          entry.key: _toInt(entry.value),
      },
    );
  }
}

class LintDiagnostic {
  const LintDiagnostic({
    required this.code,
    required this.severity,
    required this.title,
    required this.message,
    this.affectedTerms = const [],
    this.autoFixable = false,
  });

  final String code;
  final String severity; // error | warning | info
  final String title;
  final String message;
  final List<String> affectedTerms;
  final bool autoFixable;

  factory LintDiagnostic.fromJson(Map<String, dynamic> j) => LintDiagnostic(
    code: j['code'] as String? ?? '',
    severity: j['severity'] as String? ?? 'info',
    title: j['title'] as String? ?? '',
    message: j['message'] as String? ?? '',
    affectedTerms: _toStringList(j['affected_terms']),
    autoFixable: j['auto_fixable'] as bool? ?? false,
  );
}

class LintReport {
  const LintReport({
    this.diagnostics = const [],
    this.artistCount = 0,
    this.totalArtistWeight = 0.0,
    this.effectiveArtistCount = 0.0,
    this.dominantArtist,
    this.dominantShare = 0.0,
    this.positiveSummary = const ResolvedPrompt(),
    this.negativeSummary = const ResolvedPrompt(),
    this.suggestedFixedPositiveNodes,
  });

  final List<LintDiagnostic> diagnostics;
  final int artistCount;
  final double totalArtistWeight;
  final double effectiveArtistCount;
  final String? dominantArtist;
  final double dominantShare;
  final ResolvedPrompt positiveSummary;
  final ResolvedPrompt negativeSummary;
  final List<PromptNode>? suggestedFixedPositiveNodes;

  bool get hasErrors => diagnostics.any((d) => d.severity == 'error');
  bool get hasWarnings => diagnostics.any((d) => d.severity == 'warning');

  factory LintReport.fromJson(Map<String, dynamic> j) {
    final fixed = j['suggested_fixed_positive_nodes'];
    return LintReport(
      diagnostics: ((j['diagnostics'] as List?) ?? const [])
          .map((e) => LintDiagnostic.fromJson(_asMap(e)))
          .toList(),
      artistCount: _toInt(j['artist_count']),
      totalArtistWeight: _toDouble(j['total_artist_weight']),
      effectiveArtistCount: _toDouble(j['effective_artist_count']),
      dominantArtist: j['dominant_artist'] as String?,
      dominantShare: _toDouble(j['dominant_share']),
      positiveSummary: ResolvedPrompt.fromJson(_asMap(j['positive_summary'])),
      negativeSummary: ResolvedPrompt.fromJson(_asMap(j['negative_summary'])),
      suggestedFixedPositiveNodes: fixed is List
          ? fixed.map((e) => PromptNode.fromJson(_asMap(e))).toList()
          : null,
    );
  }
}

class BlendSourceSpec {
  const BlendSourceSpec({
    required this.recipeId,
    required this.ratio,
  });

  final String recipeId;
  final double ratio;

  Map<String, dynamic> toJson() => {
    'recipe_id': recipeId,
    'ratio': ratio,
  };

  factory BlendSourceSpec.fromJson(Map<String, dynamic> j) => BlendSourceSpec(
    recipeId: j['recipe_id'] as String? ?? '',
    ratio: _toDouble(j['ratio']),
  );
}

class BlendLayerOverride {
  const BlendLayerOverride({
    required this.role,
    required this.sources,
  });

  final String role; // lighting | color | medium | artist | ...
  final List<BlendSourceSpec> sources;

  Map<String, dynamic> toJson() => {
    'role': role,
    'sources': sources.map((s) => s.toJson()).toList(),
  };

  factory BlendLayerOverride.fromJson(Map<String, dynamic> j) =>
      BlendLayerOverride(
        role: j['role'] as String? ?? 'unknown',
        sources: ((j['sources'] as List?) ?? const [])
            .map((e) => BlendSourceSpec.fromJson(_asMap(e)))
            .toList(),
      );
}

class BlendRequest {
  const BlendRequest({
    required this.baseRecipeId,
    required this.sources,
    this.targetSchemaId,
    this.layerOverrides = const [],
    this.artistBudget,
    this.lockedTerms = const [],
    this.minWeight,
    this.maxWeight,
    this.preserveNonArtistFromBase = true,
  });

  final String baseRecipeId;
  final List<BlendSourceSpec> sources;
  final String? targetSchemaId;
  final List<BlendLayerOverride> layerOverrides;
  final double? artistBudget;
  final List<String> lockedTerms;
  final double? minWeight;
  final double? maxWeight;
  final bool preserveNonArtistFromBase;

  Map<String, dynamic> toJson() => {
    'base_recipe_id': baseRecipeId,
    'sources': sources.map((s) => s.toJson()).toList(),
    if (targetSchemaId != null) 'target_schema_id': targetSchemaId,
    'layer_overrides': layerOverrides.map((l) => l.toJson()).toList(),
    if (artistBudget != null) 'artist_budget': artistBudget,
    'locked_terms': lockedTerms,
    if (minWeight != null) 'min_weight': minWeight,
    if (maxWeight != null) 'max_weight': maxWeight,
    'preserve_non_artist_from_base': preserveNonArtistFromBase,
  };
}

class ArtistBlendBreakdown {
  const ArtistBlendBreakdown({
    required this.canonical,
    required this.displayName,
    required this.finalWeight,
    required this.share,
    this.sourceWeights = const [],
  });

  final String canonical;
  final String displayName;
  final double finalWeight;
  final double share;
  final List<(String, double)> sourceWeights;

  factory ArtistBlendBreakdown.fromJson(Map<String, dynamic> j) {
    final rawPairs = (j['source_weights'] as List?) ?? const [];
    final pairs = <(String, double)>[];
    for (final item in rawPairs) {
      if (item is List && item.length >= 2) {
        pairs.add(('${item[0]}', _toDouble(item[1])));
      }
    }
    return ArtistBlendBreakdown(
      canonical: j['canonical'] as String? ?? '',
      displayName: j['display_name'] as String? ?? '',
      finalWeight: _toDouble(j['final_weight']),
      share: _toDouble(j['share']),
      sourceWeights: pairs,
    );
  }
}

class BlendPreviewResult {
  const BlendPreviewResult({
    this.positiveNodes = const [],
    this.positiveRaw = '',
    this.negativeNodes = const [],
    this.negativeRaw = '',
    this.targetSchemaId = '',
    this.params = const {},
    this.renderedPositive = '',
    this.renderedNegative = '',
    this.totalArtistWeight = 0.0,
    this.effectiveArtistCount = 0.0,
    this.artistContributions = const [],
    this.parentRevisions = const [],
    this.warnings = const [],
  });

  final List<PromptNode> positiveNodes;
  final String positiveRaw;
  final List<PromptNode> negativeNodes;
  final String negativeRaw;
  final String targetSchemaId;
  final Map<String, dynamic> params;
  final String renderedPositive;
  final String renderedNegative;
  final double totalArtistWeight;
  final double effectiveArtistCount;
  final List<ArtistBlendBreakdown> artistContributions;
  final List<(String, String)> parentRevisions;
  final List<String> warnings;

  factory BlendPreviewResult.fromJson(Map<String, dynamic> j) {
    final rawRevs = (j['parent_revisions'] as List?) ?? const [];
    final revs = <(String, String)>[];
    for (final item in rawRevs) {
      if (item is List && item.length >= 2) {
        revs.add(('${item[0]}', '${item[1]}'));
      }
    }
    return BlendPreviewResult(
      positiveNodes: ((j['positive_nodes'] as List?) ?? const [])
          .map((e) => PromptNode.fromJson(_asMap(e)))
          .toList(),
      positiveRaw: j['positive_raw'] as String? ?? '',
      negativeNodes: ((j['negative_nodes'] as List?) ?? const [])
          .map((e) => PromptNode.fromJson(_asMap(e)))
          .toList(),
      negativeRaw: j['negative_raw'] as String? ?? '',
      targetSchemaId: j['target_schema_id'] as String? ?? '',
      params: _asMap(j['params']),
      renderedPositive: j['rendered_positive'] as String? ?? '',
      renderedNegative: j['rendered_negative'] as String? ?? '',
      totalArtistWeight: _toDouble(j['total_artist_weight']),
      effectiveArtistCount: _toDouble(j['effective_artist_count']),
      artistContributions: ((j['artist_contributions'] as List?) ?? const [])
          .map((e) => ArtistBlendBreakdown.fromJson(_asMap(e)))
          .toList(),
      parentRevisions: revs,
      warnings: _toStringList(j['warnings']),
    );
  }
}

class TermDiffEntry {
  const TermDiffEntry({
    required this.canonical,
    required this.displayName,
    required this.role,
    required this.side,
    required this.status,
    this.weightA,
    this.weightB,
    this.delta,
    this.indexA,
    this.indexB,
    this.originalA,
    this.originalB,
  });

  final String canonical;
  final String displayName;
  final String role;
  final String side;
  final String status; // added | removed | weight_changed | unchanged
  final double? weightA;
  final double? weightB;
  final double? delta;
  final int? indexA;
  final int? indexB;
  final String? originalA;
  final String? originalB;

  factory TermDiffEntry.fromJson(Map<String, dynamic> j) => TermDiffEntry(
    canonical: j['canonical'] as String? ?? '',
    displayName: j['display_name'] as String? ?? '',
    role: j['role'] as String? ?? 'unknown',
    side: j['side'] as String? ?? 'positive',
    status: j['status'] as String? ?? 'unchanged',
    weightA: _toNullableDouble(j['weight_a']),
    weightB: _toNullableDouble(j['weight_b']),
    delta: _toNullableDouble(j['delta']),
    indexA: _toNullableInt(j['index_a']),
    indexB: _toNullableInt(j['index_b']),
    originalA: j['original_a'] as String?,
    originalB: j['original_b'] as String?,
  );
}

class ParamDiffEntry {
  const ParamDiffEntry({
    required this.key,
    required this.label,
    this.valueA,
    this.valueB,
  });

  final String key;
  final String label;
  final dynamic valueA;
  final dynamic valueB;

  factory ParamDiffEntry.fromJson(Map<String, dynamic> j) => ParamDiffEntry(
    key: j['key'] as String? ?? '',
    label: j['label'] as String? ?? '',
    valueA: j['value_a'],
    valueB: j['value_b'],
  );
}

class RecipeDiffResult {
  const RecipeDiffResult({
    required this.recipeAId,
    required this.recipeBId,
    required this.recipeATitle,
    required this.recipeBTitle,
    this.positiveDiffs = const [],
    this.negativeDiffs = const [],
    this.paramDiffs = const [],
    this.artistJaccard = 0.0,
    this.sameSchema = true,
    this.summary = '',
  });

  final String recipeAId;
  final String recipeBId;
  final String recipeATitle;
  final String recipeBTitle;
  final List<TermDiffEntry> positiveDiffs;
  final List<TermDiffEntry> negativeDiffs;
  final List<ParamDiffEntry> paramDiffs;
  final double artistJaccard;
  final bool sameSchema;
  final String summary;

  factory RecipeDiffResult.fromJson(Map<String, dynamic> j) => RecipeDiffResult(
    recipeAId: j['recipe_a_id'] as String? ?? '',
    recipeBId: j['recipe_b_id'] as String? ?? '',
    recipeATitle: j['recipe_a_title'] as String? ?? '',
    recipeBTitle: j['recipe_b_title'] as String? ?? '',
    positiveDiffs: ((j['positive_diffs'] as List?) ?? const [])
        .map((e) => TermDiffEntry.fromJson(_asMap(e)))
        .toList(),
    negativeDiffs: ((j['negative_diffs'] as List?) ?? const [])
        .map((e) => TermDiffEntry.fromJson(_asMap(e)))
        .toList(),
    paramDiffs: ((j['param_diffs'] as List?) ?? const [])
        .map((e) => ParamDiffEntry.fromJson(_asMap(e)))
        .toList(),
    artistJaccard: _toDouble(j['artist_jaccard']),
    sameSchema: j['same_schema'] as bool? ?? true,
    summary: j['summary'] as String? ?? '',
  );
}

class SweepVariant {
  const SweepVariant({
    required this.index,
    required this.label,
    required this.changeSummary,
    required this.variantHash,
    this.positiveNodes = const [],
    this.renderedPositive = '',
    this.renderedNegative = '',
    this.params = const {},
    this.changedArtists = const [],
  });

  final int index;
  final String label;
  final String changeSummary;
  final String variantHash;
  final List<PromptNode> positiveNodes;
  final String renderedPositive;
  final String renderedNegative;
  final Map<String, dynamic> params;
  final List<(String, double?, double?)> changedArtists;

  factory SweepVariant.fromJson(Map<String, dynamic> j) {
    final rawChanged = (j['changed_artists'] as List?) ?? const [];
    final changed = <(String, double?, double?)>[];
    for (final item in rawChanged) {
      if (item is List && item.length >= 3) {
        changed.add((
          '${item[0]}',
          _toNullableDouble(item[1]),
          _toNullableDouble(item[2]),
        ));
      }
    }
    return SweepVariant(
      index: _toInt(j['index']),
      label: j['label'] as String? ?? '',
      changeSummary: j['change_summary'] as String? ?? '',
      variantHash: j['variant_hash'] as String? ?? '',
      positiveNodes: ((j['positive_nodes'] as List?) ?? const [])
          .map((e) => PromptNode.fromJson(_asMap(e)))
          .toList(),
      renderedPositive: j['rendered_positive'] as String? ?? '',
      renderedNegative: j['rendered_negative'] as String? ?? '',
      params: _asMap(j['params']),
      changedArtists: changed,
    );
  }
}

class SweepPreviewResult {
  const SweepPreviewResult({
    required this.baseRecipeId,
    required this.baseRevision,
    required this.totalVariants,
    this.variants = const [],
    this.warnings = const [],
  });

  final String baseRecipeId;
  final String baseRevision;
  final int totalVariants;
  final List<SweepVariant> variants;
  final List<String> warnings;

  factory SweepPreviewResult.fromJson(Map<String, dynamic> j) =>
      SweepPreviewResult(
        baseRecipeId: j['base_recipe_id'] as String? ?? '',
        baseRevision: j['base_revision'] as String? ?? '',
        totalVariants: _toInt(j['total_variants']),
        variants: ((j['variants'] as List?) ?? const [])
            .map((e) => SweepVariant.fromJson(_asMap(e)))
            .toList(),
        warnings: _toStringList(j['warnings']),
      );
}

class PaletteColor {
  const PaletteColor({
    required this.hex,
    required this.l,
    required this.a,
    required this.b,
    required this.share,
  });

  final String hex;
  final double l;
  final double a;
  final double b;
  final double share;

  factory PaletteColor.fromJson(Map<String, dynamic> j) => PaletteColor(
    hex: j['hex'] as String? ?? '#808080',
    l: _toDouble(j['l']),
    a: _toDouble(j['a']),
    b: _toDouble(j['b']),
    share: _toDouble(j['share']),
  );
}

class VisualRadar {
  const VisualRadar({
    this.lightness = 0.0,
    this.contrast = 0.0,
    this.chroma = 0.0,
    this.warmth = 0.0,
    this.edgeDensity = 0.0,
    this.textureEnergy = 0.0,
  });

  final double lightness;
  final double contrast;
  final double chroma;
  final double warmth; // [-1, 1]
  final double edgeDensity;
  final double textureEnergy;

  factory VisualRadar.fromJson(Map<String, dynamic> j) => VisualRadar(
    lightness: _toDouble(j['lightness']),
    contrast: _toDouble(j['contrast']),
    chroma: _toDouble(j['chroma']),
    warmth: _toDouble(j['warmth']),
    edgeDensity: _toDouble(j['edge_density']),
    textureEnergy: _toDouble(j['texture_energy']),
  );
}

class VisualDna {
  const VisualDna({
    this.algorithmVersion = 1,
    this.palette = const [],
    this.radar = const VisualRadar(),
    this.hueHistogram = const [],
    this.lightnessHistogram = const [],
    this.chromaHistogram = const [],
    this.dhash = '',
    this.phash = '',
    this.lowConfidenceHash = false,
  });

  final int algorithmVersion;
  final List<PaletteColor> palette;
  final VisualRadar radar;
  final List<double> hueHistogram;
  final List<double> lightnessHistogram;
  final List<double> chromaHistogram;
  final String dhash;
  final String phash;
  final bool lowConfidenceHash;

  factory VisualDna.fromJson(Map<String, dynamic> j) => VisualDna(
    algorithmVersion: _toInt(j['algorithm_version'], 1),
    palette: ((j['palette'] as List?) ?? const [])
        .map((e) => PaletteColor.fromJson(_asMap(e)))
        .toList(),
    radar: VisualRadar.fromJson(_asMap(j['radar'])),
    hueHistogram: _toDoubleList(j['hue_histogram']),
    lightnessHistogram: _toDoubleList(j['lightness_histogram']),
    chromaHistogram: _toDoubleList(j['chroma_histogram']),
    dhash: j['dhash'] as String? ?? '',
    phash: j['phash'] as String? ?? '',
    lowConfidenceHash: j['low_confidence_hash'] as bool? ?? false,
  );
}

class VisualDelta {
  const VisualDelta({
    this.deltaLightness = 0.0,
    this.deltaContrast = 0.0,
    this.deltaChroma = 0.0,
    this.deltaWarmth = 0.0,
    this.deltaEdgeDensity = 0.0,
    this.deltaTextureEnergy = 0.0,
  });

  final double deltaLightness;
  final double deltaContrast;
  final double deltaChroma;
  final double deltaWarmth;
  final double deltaEdgeDensity;
  final double deltaTextureEnergy;

  factory VisualDelta.fromJson(Map<String, dynamic> j) => VisualDelta(
    deltaLightness: _toDouble(j['delta_lightness']),
    deltaContrast: _toDouble(j['delta_contrast']),
    deltaChroma: _toDouble(j['delta_chroma']),
    deltaWarmth: _toDouble(j['delta_warmth']),
    deltaEdgeDensity: _toDouble(j['delta_edge_density']),
    deltaTextureEnergy: _toDouble(j['delta_texture_energy']),
  );
}

class VisualSearchHit {
  const VisualSearchHit({
    required this.recipeId,
    required this.recipeTitle,
    required this.schemaId,
    required this.matchedSha256,
    required this.thumbRelPath,
    required this.visualScore,
    required this.artistOverlap,
    this.palette = const [],
    this.reason = '',
  });

  final String recipeId;
  final String recipeTitle;
  final String schemaId;
  final String matchedSha256;
  final String thumbRelPath;
  final double visualScore;
  final double artistOverlap;
  final List<PaletteColor> palette;
  final String reason;

  factory VisualSearchHit.fromJson(Map<String, dynamic> j) => VisualSearchHit(
    recipeId: j['recipe_id'] as String? ?? '',
    recipeTitle: j['recipe_title'] as String? ?? '',
    schemaId: j['schema_id'] as String? ?? '',
    matchedSha256: j['matched_sha256'] as String? ?? '',
    thumbRelPath: j['thumb_rel_path'] as String? ?? '',
    visualScore: _toDouble(j['visual_score']),
    artistOverlap: _toDouble(j['artist_overlap']),
    palette: ((j['palette'] as List?) ?? const [])
        .map((e) => PaletteColor.fromJson(_asMap(e)))
        .toList(),
    reason: j['reason'] as String? ?? '',
  );
}

class RecipeRefSummary {
  const RecipeRefSummary({
    required this.recipeId,
    required this.title,
    required this.schemaId,
    this.deleted = false,
  });

  final String recipeId;
  final String title;
  final String schemaId;
  final bool deleted;

  factory RecipeRefSummary.fromJson(Map<String, dynamic> j) => RecipeRefSummary(
    recipeId: j['recipe_id'] as String? ?? '',
    title: j['title'] as String? ?? '',
    schemaId: j['schema_id'] as String? ?? '',
    deleted: j['deleted'] as bool? ?? false,
  );
}

class SnippetImpactReport {
  const SnippetImpactReport({
    required this.snippetId,
    required this.affectedCount,
    this.recipes = const [],
  });

  final String snippetId;
  final int affectedCount;
  final List<RecipeRefSummary> recipes;

  factory SnippetImpactReport.fromJson(Map<String, dynamic> j) =>
      SnippetImpactReport(
        snippetId: j['snippet_id'] as String? ?? '',
        affectedCount: _toInt(j['affected_count']),
        recipes: ((j['recipes'] as List?) ?? const [])
            .map((e) => RecipeRefSummary.fromJson(_asMap(e)))
            .toList(),
      );
}

class ArtistNodeSummary {
  const ArtistNodeSummary({
    required this.artistKey,
    required this.displayName,
    required this.recipeCount,
    required this.avgWeight,
    required this.minWeight,
    required this.maxWeight,
    this.topPartners = const [],
    this.recipeIds = const [],
  });

  final String artistKey;
  final String displayName;
  final int recipeCount;
  final double avgWeight;
  final double minWeight;
  final double maxWeight;
  final List<String> topPartners;
  final List<String> recipeIds;

  factory ArtistNodeSummary.fromJson(Map<String, dynamic> j) =>
      ArtistNodeSummary(
        artistKey: j['artist_key'] as String? ?? '',
        displayName: j['display_name'] as String? ?? '',
        recipeCount: _toInt(j['recipe_count']),
        avgWeight: _toDouble(j['avg_weight']),
        minWeight: _toDouble(j['min_weight']),
        maxWeight: _toDouble(j['max_weight']),
        topPartners: _toStringList(j['top_partners']),
        recipeIds: _toStringList(j['recipe_ids']),
      );
}

class ArtistPartnerEdge {
  const ArtistPartnerEdge({
    required this.artistKey,
    required this.displayName,
    required this.coCount,
    required this.lift,
    required this.score,
    required this.avgWeight,
    this.recipeIds = const [],
  });

  final String artistKey;
  final String displayName;
  final int coCount;
  final double lift;
  final double score;
  final double avgWeight;
  final List<String> recipeIds;

  factory ArtistPartnerEdge.fromJson(Map<String, dynamic> j) =>
      ArtistPartnerEdge(
        artistKey: j['artist_key'] as String? ?? '',
        displayName: j['display_name'] as String? ?? '',
        coCount: _toInt(j['co_count']),
        lift: _toDouble(j['lift']),
        score: _toDouble(j['score']),
        avgWeight: _toDouble(j['avg_weight']),
        recipeIds: _toStringList(j['recipe_ids']),
      );
}

class ArtistDetailReport {
  const ArtistDetailReport({
    required this.artist,
    this.recipes = const [],
    this.partners = const [],
  });

  final ArtistNodeSummary artist;
  final List<RecipeRefSummary> recipes;
  final List<ArtistPartnerEdge> partners;

  factory ArtistDetailReport.fromJson(Map<String, dynamic> j) =>
      ArtistDetailReport(
        artist: ArtistNodeSummary.fromJson(_asMap(j['artist'])),
        recipes: ((j['recipes'] as List?) ?? const [])
            .map((e) => RecipeRefSummary.fromJson(_asMap(e)))
            .toList(),
        partners: ((j['partners'] as List?) ?? const [])
            .map((e) => ArtistPartnerEdge.fromJson(_asMap(e)))
            .toList(),
      );
}

class DerivationParent {
  const DerivationParent({
    required this.recipeId,
    this.revision,
    this.ratio,
  });

  final String recipeId;
  final String? revision;
  final double? ratio;

  Map<String, dynamic> toJson() => {
    'recipe_id': recipeId,
    if (revision != null) 'revision': revision,
    if (ratio != null) 'ratio': ratio,
  };

  factory DerivationParent.fromJson(Map<String, dynamic> j) => DerivationParent(
    recipeId: j['recipe_id'] as String? ?? '',
    revision: j['revision'] as String?,
    ratio: _toNullableDouble(j['ratio']),
  );
}

class DerivationEvent {
  const DerivationEvent({
    required this.eventId,
    required this.childId,
    required this.childRevision,
    required this.operation,
    this.parents = const [],
    this.note,
    this.createdAt = 0,
  });

  final String eventId;
  final String childId;
  final String childRevision;
  final String operation;
  final List<DerivationParent> parents;
  final String? note;
  final int createdAt;

  factory DerivationEvent.fromJson(Map<String, dynamic> j) => DerivationEvent(
    eventId: j['event_id'] as String? ?? '',
    childId: j['child_id'] as String? ?? '',
    childRevision: j['child_revision'] as String? ?? '',
    operation: j['operation'] as String? ?? '',
    parents: ((j['parents'] as List?) ?? const [])
        .map((e) => DerivationParent.fromJson(_asMap(e)))
        .toList(),
    note: j['note'] as String?,
    createdAt: _toInt(j['created_at']),
  );
}

class DerivedRecipeResult {
  const DerivedRecipeResult({
    required this.recipe,
    required this.event,
  });

  final StyleRecipe recipe;
  final DerivationEvent event;

  factory DerivedRecipeResult.fromJson(Map<String, dynamic> j) =>
      DerivedRecipeResult(
        recipe: StyleRecipe.fromJson(_asMap(j['recipe'])),
        event: DerivationEvent.fromJson(_asMap(j['event'])),
      );
}

class LineageLink {
  const LineageLink({
    required this.recipe,
    required this.revision,
    this.ratio,
    required this.eventId,
    required this.operation,
    this.note,
    this.createdAt = 0,
  });

  final RecipeRefSummary recipe;
  final String revision;
  final double? ratio;
  final String eventId;
  final String operation;
  final String? note;
  final int createdAt;

  String get recipeId => recipe.recipeId;
  String get title => recipe.title;
  String get schemaId => recipe.schemaId;
  bool get deleted => recipe.deleted;

  factory LineageLink.fromJson(Map<String, dynamic> j) => LineageLink(
    recipe: RecipeRefSummary.fromJson(j),
    revision: j['revision'] as String? ?? '',
    ratio: _toNullableDouble(j['ratio']),
    eventId: j['event_id'] as String? ?? '',
    operation: j['operation'] as String? ?? '',
    note: j['note'] as String?,
    createdAt: _toInt(j['created_at']),
  );
}

class RecipeLineageReport {
  const RecipeLineageReport({
    required this.recipeId,
    this.parents = const [],
    this.children = const [],
  });

  final String recipeId;
  final List<LineageLink> parents;
  final List<LineageLink> children;

  bool get isEmpty => parents.isEmpty && children.isEmpty;

  factory RecipeLineageReport.fromJson(Map<String, dynamic> j) =>
      RecipeLineageReport(
        recipeId: j['recipe_id'] as String? ?? '',
        parents: ((j['parents'] as List?) ?? const [])
            .map((e) => LineageLink.fromJson(_asMap(e)))
            .toList(),
        children: ((j['children'] as List?) ?? const [])
            .map((e) => LineageLink.fromJson(_asMap(e)))
            .toList(),
      );
}

class ArchaeologyItem {
  const ArchaeologyItem({
    required this.filePath,
    required this.sourceKind,
    this.suggestedSchemaId,
    this.model,
    this.stages = const [],
    this.artists = const [],
    this.artistWeights = const {},
    this.artistFingerprint = '',
    this.visual,
  });

  final String filePath;
  final String sourceKind;
  final String? suggestedSchemaId;
  final String? model;
  final List<InspectedStage> stages;
  final List<String> artists;
  final Map<String, double> artistWeights;
  final String artistFingerprint;
  final VisualDna? visual;

  String get fileName => filePath.split(RegExp(r'[/\\]')).last;

  factory ArchaeologyItem.fromJson(Map<String, dynamic> j) {
    final rawWeights = _asMap(j['artist_weights']);
    return ArchaeologyItem(
      filePath: j['file_path'] as String? ?? '',
      sourceKind: j['source_kind'] as String? ?? '',
      suggestedSchemaId: j['suggested_schema_id'] as String?,
      model: j['model'] as String?,
      stages: ((j['stages'] as List?) ?? const [])
          .map((e) => InspectedStage.fromJson(_asMap(e)))
          .toList(),
      artists: _toStringList(j['artists']),
      artistWeights: {
        for (final entry in rawWeights.entries)
          entry.key: _toDouble(entry.value),
      },
      artistFingerprint: j['artist_fingerprint'] as String? ?? '',
      visual: j['visual'] is Map
          ? VisualDna.fromJson(_asMap(j['visual']))
          : null,
    );
  }
}

class ArtistCluster {
  const ArtistCluster({
    required this.artistFingerprint,
    this.artists = const [],
    required this.count,
    this.itemIndices = const [],
  });

  final String artistFingerprint;
  final List<String> artists;
  final int count;
  final List<int> itemIndices;

  factory ArtistCluster.fromJson(Map<String, dynamic> j) => ArtistCluster(
    artistFingerprint: j['artist_fingerprint'] as String? ?? '',
    artists: _toStringList(j['artists']),
    count: _toInt(j['count']),
    itemIndices: _toIntList(j['item_indices']),
  );
}

class ModelCluster {
  const ModelCluster({
    required this.model,
    required this.count,
    this.itemIndices = const [],
  });

  final String model;
  final int count;
  final List<int> itemIndices;

  factory ModelCluster.fromJson(Map<String, dynamic> j) => ModelCluster(
    model: j['model'] as String? ?? '',
    count: _toInt(j['count']),
    itemIndices: _toIntList(j['item_indices']),
  );
}

class ControlPair {
  const ControlPair({
    required this.indexA,
    required this.indexB,
    required this.stageIndex,
    required this.kind,
    required this.artistOverlap,
    required this.diffSummary,
    this.changedTerms = const [],
    this.paramDiffs = const [],
    this.visualDelta,
  });

  final int indexA;
  final int indexB;
  final int stageIndex;
  final String kind; // strict | reference
  final double artistOverlap;
  final String diffSummary;
  final List<TermDiffEntry> changedTerms;
  final List<ParamDiffEntry> paramDiffs;
  final VisualDelta? visualDelta;

  bool get isStrict => kind == 'strict';

  factory ControlPair.fromJson(Map<String, dynamic> j) => ControlPair(
    indexA: _toInt(j['index_a']),
    indexB: _toInt(j['index_b']),
    stageIndex: _toInt(j['stage_index']),
    kind: j['kind'] as String? ?? 'reference',
    artistOverlap: _toDouble(j['artist_overlap']),
    diffSummary: j['diff_summary'] as String? ?? '',
    changedTerms: ((j['changed_terms'] as List?) ?? const [])
        .map((e) => TermDiffEntry.fromJson(_asMap(e)))
        .toList(),
    paramDiffs: ((j['param_diffs'] as List?) ?? const [])
        .map((e) => ParamDiffEntry.fromJson(_asMap(e)))
        .toList(),
    visualDelta: j['visual_delta'] is Map
        ? VisualDelta.fromJson(_asMap(j['visual_delta']))
        : null,
  );
}

class ArchaeologyReport {
  const ArchaeologyReport({
    this.scannedFiles = 0,
    this.parsedFiles = 0,
    this.skippedFiles = 0,
    this.items = const [],
    this.clusters = const [],
    this.modelClusters = const [],
    this.controlPairs = const [],
    this.truncatedPairs = false,
  });

  final int scannedFiles;
  final int parsedFiles;
  final int skippedFiles;
  final List<ArchaeologyItem> items;
  final List<ArtistCluster> clusters;
  final List<ModelCluster> modelClusters;
  final List<ControlPair> controlPairs;
  final bool truncatedPairs;

  factory ArchaeologyReport.fromJson(Map<String, dynamic> j) =>
      ArchaeologyReport(
        scannedFiles: _toInt(j['scanned_files']),
        parsedFiles: _toInt(j['parsed_files']),
        skippedFiles: _toInt(j['skipped_files']),
        items: ((j['items'] as List?) ?? const [])
            .map((e) => ArchaeologyItem.fromJson(_asMap(e)))
            .toList(),
        clusters: ((j['clusters'] as List?) ?? const [])
            .map((e) => ArtistCluster.fromJson(_asMap(e)))
            .toList(),
        modelClusters: ((j['model_clusters'] as List?) ?? const [])
            .map((e) => ModelCluster.fromJson(_asMap(e)))
            .toList(),
        controlPairs: ((j['control_pairs'] as List?) ?? const [])
            .map((e) => ControlPair.fromJson(_asMap(e)))
            .toList(),
        truncatedPairs: j['truncated_pairs'] as bool? ?? false,
      );
}
