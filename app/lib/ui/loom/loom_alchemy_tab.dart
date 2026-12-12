import 'package:material_ui/material_ui.dart';

import '../../models/core_models.dart';
import '../../models/lab_models.dart';
import '../../state/app_controller.dart';
import '../../theme/app_theme.dart';
import '../widgets/copy_helpers.dart';

class LoomAlchemyTab extends StatefulWidget {
  const LoomAlchemyTab({
    super.key,
    required this.controller,
    required this.recipes,
    required this.isDesktop,
    required this.onRecipesChanged,
  });

  final AppController controller;
  final List<StyleRecipe> recipes;
  final bool isDesktop;
  final VoidCallback onRecipesChanged;

  @override
  State<LoomAlchemyTab> createState() => _LoomAlchemyTabState();
}

class _BlendPreviewSnapshot {
  const _BlendPreviewSnapshot({
    required this.result,
    required this.baseRecipe,
    required this.sourceBRecipe,
    required this.specs,
    required this.ratioA,
  });

  final BlendPreviewResult result;
  final StyleRecipe baseRecipe;
  final StyleRecipe? sourceBRecipe;
  final List<BlendSourceSpec> specs;
  final double ratioA;
}

class _LoomAlchemyTabState extends State<LoomAlchemyTab> {
  String? _sourceAId;
  String? _sourceBId;
  String? _sourceCId;
  bool _enableC = false;
  bool _initialized = false;
  String? _lastCtrlA;
  String? _lastCtrlB;

  double _ratioA = 0.6;
  double _ratioC = 0.2;

  bool _preserveNonArtist = true;
  bool _transplantLighting = false;
  bool _transplantColor = false;
  bool _transplantMedium = false;

  bool _manualBudget = false;
  double _artistBudget = 2.0;

  String? _targetSchemaId;
  final Set<String> _lockedArtists = {};
  List<ResolvedTerm> _baseArtistTerms = const [];

  _BlendPreviewSnapshot? _previewSnapshot;
  bool _loading = false;
  String? _error;
  int _reqSeq = 0;

  BlendPreviewResult? get _preview => _previewSnapshot?.result;

  @override
  void initState() {
    super.initState();
    _syncSelectionFromController();
    _loadBaseArtistsAndPreview();
  }

  @override
  void didUpdateWidget(covariant LoomAlchemyTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    final prevA = _sourceAId;
    final prevB = _sourceBId;
    final prevC = _sourceCId;
    _syncSelectionFromController();
    if (prevA != _sourceAId ||
        prevB != _sourceBId ||
        prevC != _sourceCId ||
        oldWidget.recipes.length != widget.recipes.length) {
      _loadBaseArtistsAndPreview();
    }
  }

  void _syncSelectionFromController() {
    final ids = widget.recipes.map((r) => r.id).toSet();
    final ctrlA = widget.controller.loomSourceAId;
    final ctrlB = widget.controller.loomSourceBId;

    if (ctrlA != null &&
        ids.contains(ctrlA) &&
        (!_initialized || ctrlA != _lastCtrlA)) {
      _sourceAId = ctrlA;
    } else if (_sourceAId == null || !ids.contains(_sourceAId)) {
      _sourceAId = widget.recipes.isNotEmpty ? widget.recipes.first.id : null;
    }

    if (ctrlB != null &&
        ids.contains(ctrlB) &&
        ctrlB != _sourceAId &&
        (!_initialized || ctrlB != _lastCtrlB)) {
      _sourceBId = ctrlB;
    } else if (!_initialized && !widget.controller.loomSourceBExplicitlyCleared) {
      final other = widget.recipes.where((r) => r.id != _sourceAId).toList();
      _sourceBId = other.isNotEmpty ? other.first.id : null;
    } else if (_sourceBId != null &&
        (!ids.contains(_sourceBId) || _sourceBId == _sourceAId)) {
      _sourceBId = null;
    }

    if (_sourceCId != null &&
        (!ids.contains(_sourceCId) ||
            _sourceCId == _sourceAId ||
            _sourceCId == _sourceBId)) {
      _sourceCId = null;
      _enableC = false;
    }

    if (widget.recipes.isNotEmpty) {
      _initialized = true;
    }
    _lastCtrlA = ctrlA;
    _lastCtrlB = ctrlB;

    final base = _findRecipe(_sourceAId);
    _targetSchemaId ??= base?.schemaId;
    if (_targetSchemaId != null &&
        !widget.controller.schemas.any((s) => s.id == _targetSchemaId)) {
      _targetSchemaId = base?.schemaId;
    }
  }

  void _invalidatePreview() {
    _reqSeq++;
    _previewSnapshot = null;
    _error = null;
  }

  StyleRecipe? _findRecipe(String? id) {
    if (id == null) return null;
    for (final r in widget.recipes) {
      if (r.id == id) return r;
    }
    return null;
  }

  Future<void> _loadBaseArtistsAndPreview() async {
    final base = _findRecipe(_sourceAId);
    if (base == null) {
      _reqSeq++;
      if (mounted) {
        setState(() {
          _baseArtistTerms = const [];
          _previewSnapshot = null;
          _loading = false;
          _error = null;
        });
      }
      return;
    }
    await Future.wait([
      _loadBaseArtists(base),
      _runBlendPreview(),
    ]);
  }

  Future<void> _loadBaseArtists(StyleRecipe base) async {
    try {
      final nodes = base.positiveNodes.isNotEmpty
          ? base.positiveNodes
          : (base.positiveRaw.trim().isNotEmpty
              ? await widget.controller.client.parseRawToNodes(base.positiveRaw)
              : const <PromptNode>[]);
      final resolved = await widget.controller.client.analyzePrompt(
        nodes: nodes,
        schemaId: base.schemaId,
        side: 'positive',
      );
      if (!mounted || _sourceAId != base.id) return;
      final artists = <String, ResolvedTerm>{};
      for (final t in resolved.terms) {
        if (t.role == 'artist' && t.enabled && t.weight > 0) {
          artists.putIfAbsent(t.canonical, () => t);
        }
      }
      setState(() {
        _baseArtistTerms = artists.values.toList();
        _lockedArtists.removeWhere((k) => !artists.containsKey(k));
        if (!_manualBudget && resolved.totalArtistWeight > 0) {
          _artistBudget = resolved.totalArtistWeight.clamp(0.5, 6.0);
        }
      });
    } catch (_) {
      // Ignore analysis failure; blend preview still runs independently
    }
  }

  List<BlendSourceSpec> _buildSourceSpecs() {
    final aId = _sourceAId;
    if (aId == null) return const [];
    final bId = _sourceBId;
    final cId = _enableC ? _sourceCId : null;

    if (bId == null && cId == null) {
      return [BlendSourceSpec(recipeId: aId, ratio: 1.0)];
    }
    if (cId != null && bId != null) {
      final rem = (1.0 - _ratioC).clamp(0.05, 0.95);
      final rA = rem * _ratioA;
      final rB = rem * (1.0 - _ratioA);
      return [
        BlendSourceSpec(recipeId: aId, ratio: rA),
        BlendSourceSpec(recipeId: bId, ratio: rB),
        BlendSourceSpec(recipeId: cId, ratio: _ratioC),
      ];
    }
    if (cId != null) {
      return [
        BlendSourceSpec(recipeId: aId, ratio: (1.0 - _ratioC).clamp(0.05, 0.95)),
        BlendSourceSpec(recipeId: cId, ratio: _ratioC),
      ];
    }
    return [
      BlendSourceSpec(recipeId: aId, ratio: _ratioA),
      BlendSourceSpec(recipeId: bId!, ratio: (1.0 - _ratioA).clamp(0.0, 1.0)),
    ];
  }

  Future<void> _runBlendPreview() async {
    final req = ++_reqSeq;
    final baseId = _sourceAId;
    final baseRecipe = _findRecipe(baseId);
    if (baseId == null || baseRecipe == null) {
      if (mounted) {
        setState(() {
          _previewSnapshot = null;
          _loading = false;
          _error = null;
        });
      }
      return;
    }
    final bRecipe = _findRecipe(_sourceBId);
    final specs = _buildSourceSpecs();
    final ratioA = _ratioA;

    setState(() {
      _previewSnapshot = null;
      _loading = true;
      _error = null;
    });

    final overrides = <BlendLayerOverride>[];
    if (_sourceBId != null) {
      if (_transplantLighting) {
        overrides.add(
          BlendLayerOverride(
            role: 'lighting',
            sources: [BlendSourceSpec(recipeId: _sourceBId!, ratio: 1.0)],
          ),
        );
      }
      if (_transplantColor) {
        overrides.add(
          BlendLayerOverride(
            role: 'color',
            sources: [BlendSourceSpec(recipeId: _sourceBId!, ratio: 1.0)],
          ),
        );
      }
      if (_transplantMedium) {
        overrides.add(
          BlendLayerOverride(
            role: 'medium',
            sources: [BlendSourceSpec(recipeId: _sourceBId!, ratio: 1.0)],
          ),
        );
      }
    }

    final spec = BlendRequest(
      baseRecipeId: baseId,
      sources: specs,
      targetSchemaId: _targetSchemaId,
      layerOverrides: overrides,
      artistBudget: _manualBudget ? _artistBudget : null,
      lockedTerms: _lockedArtists.toList(),
      preserveNonArtistFromBase: _preserveNonArtist,
    );

    try {
      final res = await widget.controller.client.blendPreview(spec);
      if (!mounted || req != _reqSeq) return;
      setState(() {
        _previewSnapshot = _BlendPreviewSnapshot(
          result: res,
          baseRecipe: baseRecipe,
          sourceBRecipe: bRecipe,
          specs: List.of(specs),
          ratioA: ratioA,
        );
        _error = null;
      });
    } catch (e) {
      if (!mounted || req != _reqSeq) return;
      setState(() {
        _previewSnapshot = null;
        _error = e.toString();
      });
    } finally {
      if (mounted && req == _reqSeq) {
        setState(() => _loading = false);
      }
    }
  }

  Future<void> _saveAsDerivedCard() async {
    final snap = _previewSnapshot;
    if (snap == null || _loading || _error != null) return;
    final preview = snap.result;
    final base = snap.baseRecipe;
    final b = snap.sourceBRecipe;
    final defaultTitle = b == null
        ? '${base.title} · 炼金调权'
        : '${base.title} × ${b.title} (${(snap.ratioA * 100).round()}/${((1 - snap.ratioA) * 100).round()})';
    final titleCtrl = TextEditingController(text: defaultTitle);
    final noteCtrl = TextEditingController(
      text: '由织机画风炼金生成，有效画师数 ${preview.effectiveArtistCount.toStringAsFixed(2)}',
    );
    final c = EditorialColors.of(context);

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: c.surface,
        title: const Text('另存为派生新卡（记录血缘）'),
        content: SizedBox(
          width: 400,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: titleCtrl,
                decoration: const InputDecoration(labelText: '新卡片名称'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: noteCtrl,
                maxLines: 2,
                decoration: const InputDecoration(labelText: '血缘手记（可选）'),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('保存派生卡'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    final artistRatioById = <String, double>{};
    for (final s in snap.specs) {
      if (s.ratio > 0) {
        artistRatioById[s.recipeId] =
            (artistRatioById[s.recipeId] ?? 0.0) + s.ratio;
      }
    }
    final artistParticipants = <String>{
      for (final ac in preview.artistContributions)
        for (final sw in ac.sourceWeights)
          if (sw.$2 > 0) sw.$1,
    };

    final parents = <DerivationParent>[];
    final seen = <String>{};
    for (final revEntry in preview.parentRevisions) {
      final pid = revEntry.$1;
      if (pid.isEmpty || !seen.add(pid)) continue;
      final specRatio = artistRatioById[pid];
      final hasArtistRatio = specRatio != null &&
          specRatio > 0 &&
          artistParticipants.contains(pid);
      parents.add(
        DerivationParent(
          recipeId: pid,
          revision: revEntry.$2,
          ratio: hasArtistRatio ? specRatio : null,
        ),
      );
    }
    if (parents.isEmpty) {
      parents.add(DerivationParent(recipeId: base.id));
    }

    final newRecipe = StyleRecipe(
      id: '',
      title: titleCtrl.text.trim().isEmpty
          ? defaultTitle
          : titleCtrl.text.trim(),
      schemaId: preview.targetSchemaId.isNotEmpty
          ? preview.targetSchemaId
          : base.schemaId,
      positiveNodes: preview.positiveNodes,
      positiveRaw: preview.positiveRaw,
      negativeNodes: preview.negativeNodes,
      negativeRaw: preview.negativeRaw,
      params: preview.params,
      tags: [...base.tags, if (!base.tags.contains('炼金派生')) '炼金派生'],
      notes: noteCtrl.text.trim(),
    );

    final saved = await widget.controller.saveDerivedRecipe(
      recipe: newRecipe,
      operation: 'blend',
      parents: parents,
      note: noteCtrl.text.trim().isEmpty ? null : noteCtrl.text.trim(),
    );
    widget.onRecipesChanged();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('已保存派生卡「${saved.recipe.title}」并记录血缘'),
        action: SnackBarAction(
          label: '打开详情',
          onPressed: () => widget.controller.openRecipeById(saved.recipe.id),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = EditorialColors.of(context);
    if (widget.recipes.isEmpty) {
      return _EmptyLoomNotice(
        icon: Icons.auto_fix_high_rounded,
        title: '画册里还没有可用于炼金的画师串',
        subtitle: '先在画册中新建或导入至少 1~2 张画师串卡片，即可在此调配混合比例与语义分层。',
        actionLabel: '新建画师串',
        onAction: () => widget.controller.openNewRecipeDraft(),
      );
    }

    final controls = _buildControlsPanel(context, c);
    final result = _buildResultPanel(context, c);

    if (widget.isDesktop) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(width: 400, child: controls),
          const SizedBox(width: 20),
          Expanded(child: result),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        controls,
        const SizedBox(height: 16),
        result,
      ],
    );
  }

  Widget _buildControlsPanel(BuildContext context, EditorialColors c) {
    final bPct = ((1.0 - _ratioA) * 100).round();
    final aPct = 100 - bPct;
    final extraCandidates = widget.recipes
        .where((r) => r.id != _sourceAId && r.id != _sourceBId)
        .toList();

    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(20),
        boxShadow: c.cardShadow,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '织机配方来源',
            style: StyleLoomTheme.serifStyle(
              fontSize: 16,
              fontWeight: FontWeight.w700,
              color: c.ink,
            ),
          ),
          const SizedBox(height: 12),
          _RecipeDropdown(
            label: '底稿卡 A（基线结构与默认参数）',
            value: _sourceAId,
            recipes: widget.recipes,
            onChanged: (id) {
              setState(() {
                _sourceAId = id;
                _lastCtrlA = id;
                if (_sourceBId == id) {
                  _sourceBId = null;
                  _lastCtrlB = null;
                }
                final r = _findRecipe(id);
                if (r != null) _targetSchemaId = r.schemaId;
                _invalidatePreview();
              });
              widget.controller.setLoomSources(
                sourceAId: id ?? '',
                sourceBId: _sourceBId == null ? '' : null,
              );
              _loadBaseArtistsAndPreview();
            },
          ),
          const SizedBox(height: 10),
          _RecipeDropdown(
            label: '参考卡 B（混合画风来源）',
            value: _sourceBId,
            recipes: widget.recipes.where((r) => r.id != _sourceAId).toList(),
            allowNone: true,
            noneLabel: '不混入（仅对底稿调权）',
            onChanged: (id) {
              setState(() {
                _sourceBId = id;
                _lastCtrlB = id;
                _invalidatePreview();
              });
              widget.controller.setLoomSources(sourceBId: id ?? '');
              _runBlendPreview();
            },
          ),
          if (extraCandidates.isNotEmpty) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                Switch(
                  value: _enableC,
                  activeTrackColor: c.accentSoft,
                  activeThumbColor: c.accent,
                  onChanged: (v) {
                    setState(() {
                      _enableC = v;
                      if (v && _sourceCId == null) {
                        _sourceCId = extraCandidates.first.id;
                      }
                      _invalidatePreview();
                    });
                    _runBlendPreview();
                  },
                ),
                const SizedBox(width: 6),
                Text(
                  '加入第 3 张调和卡 C',
                  style: TextStyle(fontSize: 12.5, color: c.ink),
                ),
              ],
            ),
            if (_enableC) ...[
              const SizedBox(height: 6),
              _RecipeDropdown(
                label: '调和卡 C',
                value: _sourceCId,
                recipes: extraCandidates,
                onChanged: (id) {
                  setState(() {
                    _sourceCId = id;
                    _invalidatePreview();
                  });
                  _runBlendPreview();
                },
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Text(
                    'C 占比',
                    style: TextStyle(fontSize: 12, color: c.muted),
                  ),
                  const Spacer(),
                  Text(
                    '${(_ratioC * 100).round()}%',
                    style: StyleLoomTheme.monoStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: c.celadon,
                    ),
                  ),
                ],
              ),
              Slider(
                value: _ratioC,
                min: 0.05,
                max: 0.60,
                divisions: 11,
                activeColor: c.celadon,
                onChanged: (v) => setState(() {
                  _ratioC = v;
                  _invalidatePreview();
                }),
                onChangeEnd: (_) => _runBlendPreview(),
              ),
            ],
          ],
          if (_sourceBId != null) ...[
            const SizedBox(height: 12),
            Row(
              children: [
                Text(
                  'A / B 混合比例',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: c.ink,
                  ),
                ),
                const Spacer(),
                Text(
                  '$aPct% A / $bPct% B',
                  style: StyleLoomTheme.monoStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: c.accent,
                  ),
                ),
              ],
            ),
            Slider(
              value: _ratioA,
              min: 0.0,
              max: 1.0,
              divisions: 20,
              activeColor: c.accent,
              onChanged: (v) => setState(() {
                _ratioA = v;
                _invalidatePreview();
              }),
              onChangeEnd: (_) => _runBlendPreview(),
            ),
          ],
          const Divider(height: 22),
          Text(
            '语义分层与移植',
            style: StyleLoomTheme.serifStyle(
              fontSize: 14.5,
              fontWeight: FontWeight.w700,
              color: c.ink,
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: Text(
                  '保留底稿的非画师词与参数',
                  style: TextStyle(fontSize: 12.5, color: c.ink),
                ),
              ),
              Switch(
                value: _preserveNonArtist,
                activeTrackColor: c.accentSoft,
                activeThumbColor: c.accent,
                onChanged: (v) {
                  setState(() {
                    _preserveNonArtist = v;
                    _invalidatePreview();
                  });
                  _runBlendPreview();
                },
              ),
            ],
          ),
          if (_sourceBId != null) ...[
            const SizedBox(height: 4),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilterChip(
                  label: const Text('从 B 移植光影层'),
                  selected: _transplantLighting,
                  onSelected: (v) {
                    setState(() {
                      _transplantLighting = v;
                      _invalidatePreview();
                    });
                    _runBlendPreview();
                  },
                ),
                FilterChip(
                  label: const Text('从 B 移植色彩层'),
                  selected: _transplantColor,
                  onSelected: (v) {
                    setState(() {
                      _transplantColor = v;
                      _invalidatePreview();
                    });
                    _runBlendPreview();
                  },
                ),
                FilterChip(
                  label: const Text('从 B 移植媒介层'),
                  selected: _transplantMedium,
                  onSelected: (v) {
                    setState(() {
                      _transplantMedium = v;
                      _invalidatePreview();
                    });
                    _runBlendPreview();
                  },
                ),
              ],
            ),
          ],
          const Divider(height: 22),
          Row(
            children: [
              Expanded(
                child: Text(
                  '画师总能量预算',
                  style: StyleLoomTheme.serifStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w700,
                    color: c.ink,
                  ),
                ),
              ),
              Text(
                _manualBudget ? _artistBudget.toStringAsFixed(2) : '自动平衡',
                style: StyleLoomTheme.monoStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: _manualBudget ? c.accent : c.celadon,
                ),
              ),
              const SizedBox(width: 6),
              Switch(
                value: _manualBudget,
                activeTrackColor: c.accentSoft,
                activeThumbColor: c.accent,
                onChanged: (v) {
                  setState(() {
                    _manualBudget = v;
                    _invalidatePreview();
                  });
                  _runBlendPreview();
                },
              ),
            ],
          ),
          if (_manualBudget)
            Slider(
              value: _artistBudget.clamp(0.5, 6.0),
              min: 0.5,
              max: 6.0,
              divisions: 55,
              activeColor: c.accent,
              onChanged: (v) => setState(() {
                _artistBudget = v;
                _invalidatePreview();
              }),
              onChangeEnd: (_) => _runBlendPreview(),
            ),
          if (_baseArtistTerms.isNotEmpty) ...[
            const SizedBox(height: 10),
            Text(
              '锁定底稿核心画师（保持原权重）',
              style: TextStyle(fontSize: 12, color: c.muted),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: _baseArtistTerms.map((t) {
                final locked = _lockedArtists.contains(t.canonical);
                return FilterChip(
                  avatar: Icon(
                    locked ? Icons.lock_rounded : Icons.lock_open_rounded,
                    size: 14,
                    color: locked ? c.accent : c.muted,
                  ),
                  label: Text('${t.displayName} (${t.weight.toStringAsFixed(2)})'),
                  selected: locked,
                  onSelected: (v) {
                    setState(() {
                      if (v) {
                        _lockedArtists.add(t.canonical);
                      } else {
                        _lockedArtists.remove(t.canonical);
                      }
                      _invalidatePreview();
                    });
                    _runBlendPreview();
                  },
                );
              }).toList(),
            ),
          ],
          const SizedBox(height: 14),
          DropdownButtonFormField<String>(
            key: ValueKey('alchemy_schema_$_targetSchemaId'),
            initialValue: _targetSchemaId,
            isExpanded: true,
            decoration: const InputDecoration(labelText: '目标渲染底模'),
            items: widget.controller.schemas
                .map(
                  (s) => DropdownMenuItem(
                    value: s.id,
                    child: Text(
                      '${s.platform} · ${s.modelName}',
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12.5),
                    ),
                  ),
                )
                .toList(),
            onChanged: (v) {
              if (v == null) return;
              setState(() {
                _targetSchemaId = v;
                _invalidatePreview();
              });
              _runBlendPreview();
            },
          ),
        ],
      ),
    );
  }

  Widget _buildResultPanel(BuildContext context, EditorialColors c) {
    final preview = _preview;
    final palette = [
      c.accent,
      c.celadon,
      c.warn,
      const Color(0xFF4A6FA5),
      const Color(0xFF8B5E83),
      const Color(0xFF5D7A4C),
    ];

    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(20),
        boxShadow: c.cardShadow,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 10,
            runSpacing: 8,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '实时炼金预览',
                    style: StyleLoomTheme.serifStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                      color: c.ink,
                    ),
                  ),
                  if (_loading) ...[
                    const SizedBox(width: 10),
                    SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: c.accent,
                      ),
                    ),
                  ],
                ],
              ),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  OutlinedButton.icon(
                    onPressed: (_loading || _error != null || preview == null)
                        ? null
                        : () => copyTextWithFeedback(
                            context,
                            preview.renderedPositive,
                            '炼金正面提示词',
                          ),
                    icon: const Icon(Icons.copy_rounded, size: 15),
                    label: const Text('复制结果'),
                  ),
                  FilledButton.icon(
                    onPressed: (_loading || _error != null || preview == null)
                        ? null
                        : () => runActionWithFeedback(
                            context,
                            _saveAsDerivedCard,
                          ),
                    icon: const Icon(Icons.account_tree_rounded, size: 15),
                    label: const Text('另存为派生新卡'),
                  ),
                ],
              ),
            ],
          ),
          if (_error != null) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: c.accentSoft,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text(
                _error!,
                style: TextStyle(fontSize: 12.5, color: c.accent),
              ),
            ),
          ],
          if (preview != null) ...[
            if (preview.warnings.isNotEmpty) ...[
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: c.warnSoft,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: preview.warnings
                      .map(
                        (w) => Text(
                          '• $w',
                          style: TextStyle(fontSize: 12, color: c.warn),
                        ),
                      )
                      .toList(),
                ),
              ),
            ],
            const SizedBox(height: 14),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                _MetricPill(
                  label: '有效画师数 Neff',
                  value: preview.effectiveArtistCount.toStringAsFixed(2),
                  accent: true,
                ),
                _MetricPill(
                  label: '画师总权重',
                  value: preview.totalArtistWeight.toStringAsFixed(2),
                ),
                _MetricPill(
                  label: '参与画师',
                  value: '${preview.artistContributions.length} 位',
                ),
              ],
            ),
            if (preview.artistContributions.isNotEmpty) ...[
              const SizedBox(height: 16),
              Text(
                '画师贡献度占比',
                style: StyleLoomTheme.serifStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: c.ink,
                ),
              ),
              const SizedBox(height: 8),
              ClipRRect(
                borderRadius: BorderRadius.circular(999),
                child: SizedBox(
                  height: 14,
                  child: Row(
                    children: [
                      for (var i = 0; i < preview.artistContributions.length; i++)
                        Expanded(
                          flex: (preview.artistContributions[i].share * 1000)
                              .round()
                              .clamp(1, 1000),
                          child: Tooltip(
                            message:
                                '${preview.artistContributions[i].displayName}: ${(preview.artistContributions[i].share * 100).toStringAsFixed(1)}%',
                            child: ColoredBox(
                              color: palette[i % palette.length],
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 10),
              ...List.generate(preview.artistContributions.length, (i) {
                final item = preview.artistContributions[i];
                final color = palette[i % palette.length];
                final srcSummary = item.sourceWeights.map((sw) {
                  final name = _findRecipe(sw.$1)?.title ?? sw.$1;
                  final short = name.length > 8 ? '${name.substring(0, 8)}…' : name;
                  return '$short:${sw.$2.toStringAsFixed(2)}';
                }).join(' · ');
                return Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 7,
                    ),
                    decoration: BoxDecoration(
                      color: c.trough,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Row(
                      children: [
                        Container(
                          width: 9,
                          height: 9,
                          decoration: BoxDecoration(
                            color: color,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                item.displayName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                  color: c.ink,
                                ),
                              ),
                              if (srcSummary.isNotEmpty)
                                Text(
                                  srcSummary,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: c.muted,
                                  ),
                                ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          '×${item.finalWeight.toStringAsFixed(2)}  (${(item.share * 100).toStringAsFixed(0)}%)',
                          style: StyleLoomTheme.monoStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: c.ink,
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              }),
            ],
            const SizedBox(height: 16),
            Text(
              '渲染后正面提示词',
              style: StyleLoomTheme.serifStyle(
                fontSize: 14,
                fontWeight: FontWeight.w700,
                color: c.ink,
              ),
            ),
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: c.trough,
                borderRadius: BorderRadius.circular(14),
              ),
              child: SelectableText(
                preview.renderedPositive.isEmpty
                    ? '（空）'
                    : preview.renderedPositive,
                style: StyleLoomTheme.monoStyle(
                  fontSize: 12.5,
                  height: 1.5,
                  color: c.ink,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _RecipeDropdown extends StatelessWidget {
  const _RecipeDropdown({
    required this.label,
    required this.value,
    required this.recipes,
    required this.onChanged,
    this.allowNone = false,
    this.noneLabel = '无',
  });

  final String label;
  final String? value;
  final List<StyleRecipe> recipes;
  final ValueChanged<String?> onChanged;
  final bool allowNone;
  final String noneLabel;

  @override
  Widget build(BuildContext context) {
    final valid = value != null && recipes.any((r) => r.id == value)
        ? value
        : (allowNone ? null : (recipes.isNotEmpty ? recipes.first.id : null));
    return DropdownButtonFormField<String?>(
      key: ValueKey('${label}_${valid}_${recipes.length}'),
      initialValue: valid,
      isExpanded: true,
      decoration: InputDecoration(labelText: label),
      items: [
        if (allowNone)
          DropdownMenuItem<String?>(
            value: null,
            child: Text(noneLabel, style: const TextStyle(fontSize: 12.5)),
          ),
        ...recipes.map(
          (r) => DropdownMenuItem<String?>(
            value: r.id,
            child: Text(
              r.title.isEmpty ? '未命名画师串 (${r.schemaId})' : r.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12.5),
            ),
          ),
        ),
      ],
      onChanged: onChanged,
    );
  }
}

class _MetricPill extends StatelessWidget {
  const _MetricPill({
    required this.label,
    required this.value,
    this.accent = false,
  });

  final String label;
  final String value;
  final bool accent;

  @override
  Widget build(BuildContext context) {
    final c = EditorialColors.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: accent ? c.accentSoft : c.trough,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(label, style: TextStyle(fontSize: 11, color: c.muted)),
          const SizedBox(height: 2),
          Text(
            value,
            style: StyleLoomTheme.monoStyle(
              fontSize: 14,
              fontWeight: FontWeight.w700,
              color: accent ? c.accent : c.ink,
            ),
          ),
        ],
      ),
    );
  }
}

class _EmptyLoomNotice extends StatelessWidget {
  const _EmptyLoomNotice({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.actionLabel,
    required this.onAction,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final String actionLabel;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) {
    final c = EditorialColors.of(context);
    return Center(
      child: Container(
        constraints: const BoxConstraints(maxWidth: 440),
        padding: const EdgeInsets.all(28),
        decoration: BoxDecoration(
          color: c.surface,
          borderRadius: BorderRadius.circular(22),
          boxShadow: c.cardShadow,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 50,
              height: 50,
              decoration: BoxDecoration(
                color: c.accentSoft,
                shape: BoxShape.circle,
              ),
              alignment: Alignment.center,
              child: Icon(icon, size: 24, color: c.accent),
            ),
            const SizedBox(height: 12),
            Text(
              title,
              textAlign: TextAlign.center,
              style: StyleLoomTheme.serifStyle(
                fontSize: 17,
                fontWeight: FontWeight.w700,
                color: c.ink,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              subtitle,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12.5, color: c.muted, height: 1.5),
            ),
            const SizedBox(height: 16),
            FilledButton(onPressed: onAction, child: Text(actionLabel)),
          ],
        ),
      ),
    );
  }
}
