import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../bridge/core_client.dart';
import '../models/core_models.dart';
import '../models/lab_models.dart';

class AppController extends ChangeNotifier {
  AppController({required this.client});

  final StyleLoomClient client;

  bool initialized = false;
  bool loading = false;
  String? errorMessage;
  int _recipeRequest = 0;
  int _openRecipeRequest = 0;
  Future<void> _preferenceWrite = Future.value();
  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  List<PlatformSchema> schemas = [];
  List<PromptSnippet> snippets = [];
  List<StyleRecipe> recipes = [];
  final samplingOptions = <String, List<String>>{};

  // Navigation & Drawer
  int activeNavIndex = 0; // 0:画册 1:积木 2:透镜 3:底模 4:云匣 5:织机
  StyleRecipe? selectedRecipe;
  bool creatingNewRecipe = false;
  String? inspectorPendingPath;
  Uint8List? inspectorPendingBytes;
  String? inspectorPendingName;

  // Loom Lab independent context
  String? loomSourceAId;
  String? loomSourceBId;
  bool loomSourceBExplicitlyCleared = false;
  int loomTabIndex = 0; // 0:炼金 1:对照 2:消融与盲盒 3:画师图谱 4:原图考古
  List<String>? pendingArchaeologyPaths;

  // Waterfall Visual Search & Discovery state
  String? activeMoodFilter; // warm | cool | muted | bright | dark
  String? activeColorHex;
  String? activeVisualMode; // mood_filter | similar_style | inverse_artist
  List<VisualSearchHit>? visualSearchHits;
  String? visualSearchLabel;
  bool visualSearchLoading = false;
  int _visualSearchRequest = 0;
  int get visualSearchVersion => _visualSearchRequest;

  // Waterfall Filters & Grid Density
  String searchQuery = '';
  String? filterPlatform;
  String? filterSchemaId;
  String? filterTag;
  bool favoriteOnly = false;
  bool isNightMode = false;
  int desktopColumns = 4;
  int mobileColumns = 2;

  // WebDAV persisted config
  WebDavConfig webDavConfig = WebDavConfig.koofrDefault();

  Future<void> initialize() async {
    loading = true;
    errorMessage = null;
    notifyListeners();
    try {
      schemas = await client.initVault();
      snippets = await client.listSnippets();
      recipes = await _fetchFilteredRecipes();

      final options = await client.getSetting('sampling_options');
      if (options is Map) {
        for (final group in ['sampler', 'scheduler']) {
          final names = options[group];
          if (names is List) {
            samplingOptions[group] = names.whereType<String>().toList();
          }
        }
      }

      final savedDav = await client.getSetting('webdav_config');
      if (savedDav is Map) {
        webDavConfig = WebDavConfig.fromJson(
          Map<String, dynamic>.from(savedDav),
        );
      }
      final savedCols = await client.getSetting('grid_columns');
      if (savedCols is Map) {
        desktopColumns = ((savedCols['desktop'] as num?)?.toInt() ?? 4).clamp(
          2,
          6,
        );
        mobileColumns = ((savedCols['mobile'] as num?)?.toInt() ?? 2).clamp(
          1,
          4,
        );
      }
      final savedNight = await client.getSetting('editorial_night_mode');
      if (savedNight is bool) {
        isNightMode = savedNight;
      }
      initialized = true;
    } catch (e) {
      errorMessage = e.toString();
    } finally {
      loading = false;
      notifyListeners();
    }
  }

  PlatformSchema? schemaById(String id) {
    for (final s in schemas) {
      if (s.id == id) return s;
    }
    return null;
  }

  StyleRecipe? recipeById(String id) {
    for (final r in recipes) {
      if (r.id == id) return r;
    }
    return null;
  }

  bool get isVisualSearchActive => visualSearchHits != null;

  VisualSearchHit? visualHitForRecipe(String recipeId) {
    final hits = visualSearchHits;
    if (hits == null) return null;
    for (final h in hits) {
      if (h.recipeId == recipeId) return h;
    }
    return null;
  }

  List<String> get allPlatforms {
    final set = <String>{};
    for (final s in schemas) {
      set.add(s.platform);
    }
    return set.toList();
  }

  List<String> get allRecipeTags {
    final set = <String>{};
    for (final r in recipes) {
      set.addAll(r.tags);
    }
    return set.toList()..sort();
  }

  Future<List<StyleRecipe>> _fetchFilteredRecipes() {
    return client.listRecipes(
      query: searchQuery.trim().isEmpty ? null : searchQuery.trim(),
      platform: filterPlatform,
      schemaId: filterSchemaId,
      tag: filterTag,
      favoriteOnly: favoriteOnly,
    );
  }

  Future<void> refreshAll() async {
    schemas = await client.listSchemas();
    snippets = await client.listSnippets();
    await refreshRecipes();
    final selectedId = selectedRecipe?.id;
    if (selectedId != null && selectedId.isNotEmpty) {
      try {
        final refreshed = await client.getRecipe(selectedId);
        if (selectedRecipe?.id == selectedId) {
          selectedRecipe = refreshed.deleted ? null : refreshed;
        }
      } catch (_) {
        if (selectedRecipe?.id == selectedId) selectedRecipe = null;
      }
    }
    notifyListeners();
  }

  Future<void> refreshRecipes() async {
    final request = ++_recipeRequest;
    try {
      final result = await _fetchFilteredRecipes();
      if (request != _recipeRequest || _disposed) return;
      recipes = result;
      errorMessage = null;
    } catch (e) {
      if (request != _recipeRequest || _disposed) return;
      errorMessage = '加载画师串失败：$e';
    }
    notifyListeners();
  }

  void setNavIndex(int idx) {
    _openRecipeRequest++;
    activeNavIndex = idx;
    notifyListeners();
  }

  void setLoomTabIndex(int idx) {
    loomTabIndex = idx.clamp(0, 4);
    notifyListeners();
  }

  void setLoomSources({String? sourceAId, String? sourceBId}) {
    if (sourceAId != null) loomSourceAId = sourceAId.isEmpty ? null : sourceAId;
    if (sourceBId != null) {
      loomSourceBId = sourceBId.isEmpty ? null : sourceBId;
      loomSourceBExplicitlyCleared = sourceBId.isEmpty;
    }
    notifyListeners();
  }

  void openLoomWithRecipe(String recipeId, {int tab = 0}) {
    _openRecipeRequest++;
    if (recipeId.isNotEmpty) {
      loomSourceAId = recipeId;
      if (loomSourceBId == recipeId) {
        loomSourceBId = null;
      }
    }
    loomTabIndex = tab.clamp(0, 4);
    selectedRecipe = null;
    creatingNewRecipe = false;
    activeNavIndex = 5;
    notifyListeners();
  }

  void addRecipeToLoom(String recipeId) {
    if (recipeId.isEmpty) return;
    _openRecipeRequest++;
    if (loomSourceAId == null || loomSourceAId == recipeId) {
      loomSourceAId = recipeId;
    } else {
      loomSourceBId = recipeId;
      loomSourceBExplicitlyCleared = false;
    }
    selectedRecipe = null;
    creatingNewRecipe = false;
    loomTabIndex = 0;
    activeNavIndex = 5;
    notifyListeners();
  }

  void openArchaeologyWithPaths(List<String> paths) {
    if (paths.isEmpty) return;
    _openRecipeRequest++;
    pendingArchaeologyPaths = List.of(paths);
    selectedRecipe = null;
    creatingNewRecipe = false;
    loomTabIndex = 4;
    activeNavIndex = 5;
    notifyListeners();
  }

  List<String>? consumePendingArchaeologyPaths() {
    final paths = pendingArchaeologyPaths;
    pendingArchaeologyPaths = null;
    return paths;
  }

  Future<void> openRecipeById(String recipeId) async {
    if (recipeId.isEmpty) return;
    final req = ++_openRecipeRequest;
    StyleRecipe? target = recipeById(recipeId);
    if (target == null) {
      try {
        final fetched = await client.getRecipe(recipeId);
        if (!fetched.deleted) {
          target = fetched;
        }
      } catch (_) {
        target = null;
      }
    }
    if (req != _openRecipeRequest || target == null || _disposed) return;
    activeNavIndex = 0;
    creatingNewRecipe = false;
    selectedRecipe = target;
    notifyListeners();
  }

  void clearVisualSearch() {
    _visualSearchRequest++;
    activeMoodFilter = null;
    activeColorHex = null;
    activeVisualMode = null;
    visualSearchHits = null;
    visualSearchLabel = null;
    visualSearchLoading = false;
    notifyListeners();
  }

  Future<void> runMoodSearch({String? mood, String? targetHex}) async {
    final nextMood = mood;
    final nextHex = targetHex;
    if (nextMood == null && nextHex == null) {
      clearVisualSearch();
      return;
    }
    final req = ++_visualSearchRequest;
    _openRecipeRequest++;
    activeMoodFilter = nextMood;
    activeColorHex = nextHex;
    activeVisualMode = 'mood_filter';
    visualSearchLoading = true;
    final moodName = switch (nextMood) {
      'warm' => '暖色',
      'cool' => '冷色',
      'muted' => '低饱和',
      'bright' => '明亮',
      'dark' => '深暗',
      _ => null,
    };
    final parts = <String>[
      if (moodName != null) '氛围：$moodName',
      if (nextHex != null) '色板：$nextHex',
    ];
    visualSearchLabel = '色调筛选（${parts.join(' · ')}）';
    selectedRecipe = null;
    creatingNewRecipe = false;
    activeNavIndex = 0;
    notifyListeners();
    try {
      final hits = await client.visualSearch(
        mode: 'mood_filter',
        mood: nextMood,
        targetHex: nextHex,
        platform: filterPlatform,
        schemaId: filterSchemaId,
        limit: 80,
      );
      if (req != _visualSearchRequest || _disposed) return;
      visualSearchHits = hits;
      errorMessage = null;
    } catch (e) {
      if (req != _visualSearchRequest || _disposed) return;
      visualSearchHits = const [];
      errorMessage = '视觉筛选失败：$e';
    } finally {
      if (req == _visualSearchRequest && !_disposed) {
        visualSearchLoading = false;
        notifyListeners();
      }
    }
  }

  Future<void> runSimilarVisualSearchById(String recipeId) async {
    final req = ++_visualSearchRequest;
    StyleRecipe? source = recipeById(recipeId);
    if (source == null) {
      final fetched = await client.getRecipe(recipeId);
      if (req != _visualSearchRequest || _disposed || fetched.deleted) return;
      source = fetched;
    }
    if (req != _visualSearchRequest || _disposed) return;
    await _runVisualSearchForSource(source, mode: 'similar_style', req: req);
  }

  Future<void> runSimilarVisualSearch(StyleRecipe source) async {
    final req = ++_visualSearchRequest;
    await _runVisualSearchForSource(source, mode: 'similar_style', req: req);
  }

  Future<void> runInverseArtistSearchById(String recipeId) async {
    final req = ++_visualSearchRequest;
    StyleRecipe? source = recipeById(recipeId);
    if (source == null) {
      final fetched = await client.getRecipe(recipeId);
      if (req != _visualSearchRequest || _disposed || fetched.deleted) return;
      source = fetched;
    }
    if (req != _visualSearchRequest || _disposed) return;
    await _runVisualSearchForSource(source, mode: 'inverse_artist', req: req);
  }

  Future<void> runInverseArtistSearch(StyleRecipe source) async {
    final req = ++_visualSearchRequest;
    await _runVisualSearchForSource(source, mode: 'inverse_artist', req: req);
  }

  Future<void> _runVisualSearchForSource(
    StyleRecipe source, {
    required String mode,
    required int req,
  }) async {
    _openRecipeRequest++;
    activeMoodFilter = null;
    activeColorHex = null;
    activeVisualMode = mode;
    visualSearchLoading = true;
    final title = source.title.isEmpty ? '未命名卡片' : source.title;
    visualSearchLabel = mode == 'inverse_artist'
        ? '平替画师串：「$title」（视觉相近 · 画师不同）'
        : '相近画风：「$title」';
    selectedRecipe = null;
    creatingNewRecipe = false;
    activeNavIndex = 0;
    notifyListeners();
    try {
      final hits = await client.visualSearch(
        mode: mode,
        sourceRecipeId: source.id,
        platform: filterPlatform,
        schemaId: filterSchemaId,
        limit: 50,
      );
      if (req != _visualSearchRequest || _disposed) return;
      visualSearchHits = hits;
      errorMessage = null;
    } catch (e) {
      if (req != _visualSearchRequest || _disposed) return;
      visualSearchHits = const [];
      errorMessage =
          mode == 'inverse_artist' ? '平替画师串检索失败：$e' : '相近画风检索失败：$e';
    } finally {
      if (req == _visualSearchRequest && !_disposed) {
        visualSearchLoading = false;
        notifyListeners();
      }
    }
  }

  Future<void> runExternalImageVisualSearch({
    String? filePath,
    Uint8List? bytes,
    String? label,
  }) async {
    final req = ++_visualSearchRequest;
    _openRecipeRequest++;
    activeMoodFilter = null;
    activeColorHex = null;
    activeVisualMode = 'similar_style';
    visualSearchLoading = true;
    visualSearchLabel = '以图搜画风：${label ?? '外部参考图'}';
    selectedRecipe = null;
    creatingNewRecipe = false;
    activeNavIndex = 0;
    notifyListeners();
    try {
      final hits = await client.visualSearch(
        mode: 'similar_style',
        filePath: filePath,
        dataB64: bytes != null ? base64Encode(bytes) : null,
        platform: filterPlatform,
        schemaId: filterSchemaId,
        limit: 50,
      );
      if (req != _visualSearchRequest || _disposed) return;
      visualSearchHits = hits;
      errorMessage = null;
    } catch (e) {
      if (req != _visualSearchRequest || _disposed) return;
      visualSearchHits = const [];
      errorMessage = '以图搜画风失败：$e';
    } finally {
      if (req == _visualSearchRequest && !_disposed) {
        visualSearchLoading = false;
        notifyListeners();
      }
    }
  }

  Future<DerivedRecipeResult> saveDerivedRecipe({
    required StyleRecipe recipe,
    required String operation,
    required List<DerivationParent> parents,
    String? note,
  }) async {
    final derived = await client.saveDerivedRecipe(
      recipe: recipe,
      operation: operation,
      parents: parents,
      note: note,
    );
    await refreshRecipes();
    notifyListeners();
    return derived;
  }

  void openNewRecipeDraft({
    String schemaId = 'nai_v5',
    String positive = '',
    String negative = '',
    Map<String, dynamic>? initialParams,
    List<RecipeImageRef> images = const [],
    String title = '',
  }) {
    _openRecipeRequest++;
    final schema =
        schemaById(schemaId) ?? (schemas.isNotEmpty ? schemas.first : null);
    final source = initialParams ?? <String, dynamic>{};
    final mergedParams =
        schema?.recipeParams(source) ?? Map<String, dynamic>.of(source);
    creatingNewRecipe = true;
    selectedRecipe = StyleRecipe(
      id: '',
      title: title,
      schemaId: schema?.id ?? schemaId,
      positiveRaw: positive,
      negativeRaw: negative,
      params: mergedParams,
      images: images,
    );
    activeNavIndex = 0;
    notifyListeners();
  }

  void selectRecipe(StyleRecipe? recipe) {
    _openRecipeRequest++;
    creatingNewRecipe = false;
    selectedRecipe = recipe;
    notifyListeners();
  }

  void closeRecipeDrawer() {
    _openRecipeRequest++;
    creatingNewRecipe = false;
    selectedRecipe = null;
    notifyListeners();
  }

  void openInspectorWithFile(String filePath) {
    _openRecipeRequest++;
    inspectorPendingPath = filePath;
    inspectorPendingBytes = null;
    inspectorPendingName = null;
    activeNavIndex = 2;
    notifyListeners();
  }

  void openInspectorWithBytes(Uint8List bytes, String filename) {
    _openRecipeRequest++;
    inspectorPendingPath = null;
    inspectorPendingBytes = bytes;
    inspectorPendingName = filename;
    activeNavIndex = 2;
    notifyListeners();
  }

  Future<void> updateFilters({
    String? query,
    String? platform,
    bool clearPlatform = false,
    String? schemaId,
    bool clearSchema = false,
    String? tag,
    bool clearTag = false,
    bool? favorite,
  }) async {
    _visualSearchRequest++;
    activeMoodFilter = null;
    activeColorHex = null;
    activeVisualMode = null;
    visualSearchHits = null;
    visualSearchLabel = null;
    visualSearchLoading = false;
    if (query != null) searchQuery = query;
    if (clearPlatform) {
      filterPlatform = null;
      filterSchemaId = null;
    } else if (platform != null) {
      filterPlatform = platform;
      filterSchemaId = null;
    }
    if (clearSchema) {
      filterSchemaId = null;
    } else if (schemaId != null) {
      filterSchemaId = schemaId;
    }
    if (clearTag) {
      filterTag = null;
    } else if (tag != null) {
      filterTag = tag;
    }
    if (favorite != null) favoriteOnly = favorite;
    notifyListeners();
    await refreshRecipes();
  }

  Future<void> setColumns({int? desktop, int? mobile}) async {
    if (desktop != null) desktopColumns = desktop.clamp(2, 6);
    if (mobile != null) mobileColumns = mobile.clamp(1, 4);
    notifyListeners();
    await _persistPreference('grid_columns', {
      'desktop': desktopColumns,
      'mobile': mobileColumns,
    });
  }

  Future<void> toggleNightMode() async {
    isNightMode = !isNightMode;
    notifyListeners();
    await _persistPreference('editorial_night_mode', isNightMode);
  }

  Future<void> rememberSamplingOption(String group, String name) async {
    final names = samplingOptions[group] ?? const [];
    if (names.contains(name)) return;
    samplingOptions[group] = [...names, name];
    notifyListeners();
    await _persistPreference('sampling_options', Map.of(samplingOptions));
  }

  Future<void> _persistPreference(String key, Object value) {
    _preferenceWrite = _preferenceWrite.then((_) async {
      try {
        await client.setSetting(key, value);
      } catch (e) {
        errorMessage = '保存设置失败：$e';
        notifyListeners();
      }
    });
    return _preferenceWrite;
  }

  Future<StyleRecipe> saveRecipe(StyleRecipe recipe) async {
    final selection = selectedRecipe;
    final saved = await client.saveRecipe(recipe);
    if (identical(selectedRecipe, selection)) {
      creatingNewRecipe = false;
      selectedRecipe = saved;
    }
    await refreshRecipes();
    notifyListeners();
    return saved;
  }

  Future<void> deleteRecipe(String id) async {
    await client.deleteRecipe(id);
    if (selectedRecipe?.id == id) {
      selectedRecipe = null;
      creatingNewRecipe = false;
    }
    if (loomSourceAId == id) loomSourceAId = null;
    if (loomSourceBId == id) loomSourceBId = null;
    if (visualSearchHits != null) {
      visualSearchHits =
          visualSearchHits!.where((h) => h.recipeId != id).toList();
    }
    await refreshRecipes();
    notifyListeners();
  }

  Future<StyleRecipe> cloneRecipeToSchema(
    String sourceId,
    String targetSchemaId,
  ) async {
    _openRecipeRequest++;
    final cloned = await client.cloneRecipeToSchema(
      sourceId: sourceId,
      targetSchemaId: targetSchemaId,
    );
    await refreshRecipes();
    selectedRecipe = cloned;
    creatingNewRecipe = false;
    notifyListeners();
    return cloned;
  }

  Future<StyleRecipe?> toggleFavoriteById(String recipeId) async {
    if (recipeId.isEmpty) return null;
    final full = await client.getRecipe(recipeId);
    if (full.deleted || _disposed) return null;
    final updated = StyleRecipe(
      id: full.id,
      title: full.title,
      schemaId: full.schemaId,
      positiveNodes: full.positiveNodes,
      positiveRaw: full.positiveRaw,
      negativeNodes: full.negativeNodes,
      negativeRaw: full.negativeRaw,
      params: full.params,
      tags: full.tags,
      sourceUrl: full.sourceUrl,
      notes: full.notes,
      rating: full.rating,
      favorite: !full.favorite,
      images: full.images,
      createdAt: full.createdAt,
      updatedAt: full.updatedAt,
      deleted: full.deleted,
    );
    final saved = await client.saveRecipe(updated);
    if (_disposed) return saved;
    if (selectedRecipe?.id == saved.id) selectedRecipe = saved;
    await refreshRecipes();
    return saved;
  }

  Future<void> toggleFavorite(StyleRecipe recipe) async {
    await toggleFavoriteById(recipe.id);
  }

  Future<PromptSnippet> saveSnippet(PromptSnippet snippet) async {
    final saved = await client.saveSnippet(snippet);
    snippets = await client.listSnippets();
    notifyListeners();
    return saved;
  }

  Future<void> deleteSnippet(String id) async {
    await client.deleteSnippet(id);
    snippets = await client.listSnippets();
    notifyListeners();
  }

  Future<PlatformSchema> saveSchema(PlatformSchema schema) async {
    final saved = await client.upsertSchema(schema);
    schemas = await client.listSchemas();
    notifyListeners();
    return saved;
  }

  Future<void> deleteSchema(String id) async {
    await client.deleteSchema(id);
    schemas = await client.listSchemas();
    notifyListeners();
  }

  Future<void> saveWebDavConfig(WebDavConfig cfg) async {
    webDavConfig = cfg;
    await client.setSetting('webdav_config', cfg.toJson());
    notifyListeners();
  }
}
