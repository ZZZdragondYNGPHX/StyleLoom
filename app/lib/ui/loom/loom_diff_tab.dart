import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../../models/core_models.dart';
import '../../models/lab_models.dart';
import '../../state/app_controller.dart';
import '../../theme/app_theme.dart';
import '../widgets/copy_helpers.dart';
import '../widgets/curtain_compare_stage.dart';

class LoomDiffTab extends StatefulWidget {
  const LoomDiffTab({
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
  State<LoomDiffTab> createState() => _LoomDiffTabState();
}

class _DiffSnapshot {
  const _DiffSnapshot({
    required this.diff,
    required this.cardA,
    required this.cardB,
    required this.baseNodesA,
    required this.resolvedA,
  });

  final RecipeDiffResult diff;
  final StyleRecipe cardA;
  final StyleRecipe cardB;
  final List<PromptNode> baseNodesA;
  final ResolvedPrompt? resolvedA;
}

class _LoomDiffTabState extends State<LoomDiffTab> {
  String? _recipeAId;
  String? _recipeBId;
  _DiffSnapshot? _diffSnapshot;
  bool _loading = false;
  String? _error;
  double _curtainFraction = 0.5;
  int _reqSeq = 0;

  /// 用户勾选希望从 B 织入 A 的正面差异项（key: `${status}:${canonical}:${indexA}:${indexB}`）
  final Set<String> _pickedChanges = {};

  RecipeDiffResult? get _diff => _diffSnapshot?.diff;

  @override
  void initState() {
    super.initState();
    _syncIds();
    _runDiff();
  }

  @override
  void didUpdateWidget(covariant LoomDiffTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldA = _recipeAId;
    final oldB = _recipeBId;
    _syncIds();
    if (oldA != _recipeAId ||
        oldB != _recipeBId ||
        oldWidget.recipes.length != widget.recipes.length) {
      _runDiff();
    }
  }

  void _syncIds() {
    final ids = widget.recipes.map((r) => r.id).toSet();
    final ctrlA = widget.controller.loomSourceAId;
    final ctrlB = widget.controller.loomSourceBId;

    if (ctrlA != null && ids.contains(ctrlA)) {
      _recipeAId = ctrlA;
    } else if (_recipeAId == null || !ids.contains(_recipeAId)) {
      _recipeAId = widget.recipes.isNotEmpty ? widget.recipes.first.id : null;
    }

    if (ctrlB != null && ids.contains(ctrlB) && ctrlB != _recipeAId) {
      _recipeBId = ctrlB;
    } else if (_recipeBId == null ||
        !ids.contains(_recipeBId) ||
        _recipeBId == _recipeAId) {
      final others = widget.recipes.where((r) => r.id != _recipeAId).toList();
      _recipeBId = others.isNotEmpty ? others.first.id : _recipeAId;
    }
  }

  StyleRecipe? _find(String? id) {
    if (id == null) return null;
    for (final r in widget.recipes) {
      if (r.id == id) return r;
    }
    return null;
  }

  String _diffKey(TermDiffEntry e) =>
      '${e.status}:${e.canonical}:${e.indexA}:${e.indexB}';

  int? _topLevelTokenIndexFor(TermDiffEntry entry, _DiffSnapshot snap) {
    final idxA = entry.indexA;
    final resolved = snap.resolvedA;
    if (idxA == null || resolved == null || idxA < 0 || idxA >= resolved.terms.length) {
      return null;
    }
    final term = resolved.terms[idxA];
    if (term.sourcePath.isNotEmpty || term.fromSnippetId != null) {
      return null;
    }
    final nodeIdx = term.nodeIndex;
    if (nodeIdx >= 0 &&
        nodeIdx < snap.baseNodesA.length &&
        snap.baseNodesA[nodeIdx] is TokenNode) {
      return nodeIdx;
    }
    return null;
  }

  bool _isSnippetSourcedTerm(TermDiffEntry entry, _DiffSnapshot snap) {
    final idxA = entry.indexA;
    final resolved = snap.resolvedA;
    if (idxA != null &&
        resolved != null &&
        idxA >= 0 &&
        idxA < resolved.terms.length) {
      final term = resolved.terms[idxA];
      return term.sourcePath.isNotEmpty || term.fromSnippetId != null;
    }
    return false;
  }

  Future<void> _runDiff() async {
    final req = ++_reqSeq;
    final cardA = _find(_recipeAId);
    final cardB = _find(_recipeBId);
    if (cardA == null || cardB == null) {
      if (mounted) {
        setState(() {
          _diffSnapshot = null;
          _pickedChanges.clear();
          _loading = false;
          _error = null;
        });
      }
      return;
    }
    setState(() {
      _diffSnapshot = null;
      _loading = true;
      _error = null;
      _pickedChanges.clear();
    });
    try {
      final baseNodesA = cardA.positiveNodes.isNotEmpty
          ? List<PromptNode>.of(cardA.positiveNodes)
          : (cardA.positiveRaw.trim().isNotEmpty
              ? await widget.controller.client.parseRawToNodes(cardA.positiveRaw)
              : const <PromptNode>[]);
      if (!mounted || req != _reqSeq) return;
      final res = await widget.controller.client.diffRecipes(
        recipeAId: cardA.id,
        recipeBId: cardB.id,
      );
      if (!mounted || req != _reqSeq) return;
      ResolvedPrompt? resolvedA;
      try {
        resolvedA = await widget.controller.client.analyzePrompt(
          nodes: baseNodesA,
          schemaId: cardA.schemaId,
          side: 'positive',
        );
      } catch (_) {
        resolvedA = null;
      }
      if (!mounted || req != _reqSeq) return;
      setState(() {
        _diffSnapshot = _DiffSnapshot(
          diff: res,
          cardA: cardA,
          cardB: cardB,
          baseNodesA: baseNodesA,
          resolvedA: resolvedA,
        );
      });
    } catch (e) {
      if (!mounted || req != _reqSeq) return;
      setState(() {
        _diffSnapshot = null;
        _error = e.toString();
      });
    } finally {
      if (mounted && req == _reqSeq) setState(() => _loading = false);
    }
  }

  Future<void> _weavePickedAndSave() async {
    final snap = _diffSnapshot;
    if (snap == null || _loading || _error != null) return;
    final diff = snap.diff;
    final cardA = snap.cardA;
    final cardB = snap.cardB;
    if (_pickedChanges.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请先勾选至少一项 B 卡新增或调权词条')),
      );
      return;
    }

    final nextNodes = List<PromptNode>.of(snap.baseNodesA);
    var addedSeq = 0;
    var appliedCount = 0;

    for (final entry in diff.positiveDiffs) {
      if (!_pickedChanges.contains(_diffKey(entry))) continue;
      if (entry.status == 'added' && entry.originalB != null) {
        nextNodes.add(
          TokenNode(
            id: 'weave_${DateTime.now().microsecondsSinceEpoch}_${addedSeq++}',
            text: entry.originalB!,
            weight: entry.weightB ?? 1.0,
          ),
        );
        appliedCount++;
      } else if (entry.status == 'weight_changed' && entry.weightB != null) {
        final nodeIdx = _topLevelTokenIndexFor(entry, snap);
        if (nodeIdx != null &&
            nodeIdx >= 0 &&
            nodeIdx < nextNodes.length &&
            nextNodes[nodeIdx] is TokenNode) {
          final target = nextNodes[nodeIdx] as TokenNode;
          nextNodes[nodeIdx] = target.copyWithState(weight: entry.weightB);
          appliedCount++;
        }
      }
    }

    if (appliedCount == 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('所选差异均来自嵌套积木，请先在详情页打散积木后再调权')),
      );
      return;
    }

    final syntax =
        widget.controller.schemaById(cardA.schemaId)?.defaultSyntax ??
            PromptSyntax.sdParens;
    final nextRaw = await widget.controller.client.nodesToRaw(nextNodes, syntax);

    final parents = <DerivationParent>[
      DerivationParent(recipeId: cardA.id),
      if (cardB.id != cardA.id) DerivationParent(recipeId: cardB.id),
    ];

    final derived = await widget.controller.saveDerivedRecipe(
      recipe: StyleRecipe(
        id: '',
        title: '${cardA.title} · 织入 ${cardB.title} 差异',
        schemaId: cardA.schemaId,
        positiveNodes: nextNodes,
        positiveRaw: nextRaw,
        negativeNodes: cardA.negativeNodes,
        negativeRaw: cardA.negativeRaw,
        params: cardA.params,
        tags: [...cardA.tags, if (!cardA.tags.contains('对照织入')) '对照织入'],
        notes: '从「${cardB.title}」织入 $appliedCount 项词条差异。',
      ),
      operation: 'manual_fork',
      parents: parents,
      note: '双卡对照勾选织入 $appliedCount 项差异',
    );
    widget.onRecipesChanged();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('已生成派生卡「${derived.recipe.title}」'),
        action: SnackBarAction(
          label: '查看详情',
          onPressed: () => widget.controller.openRecipeById(derived.recipe.id),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = EditorialColors.of(context);
    if (widget.recipes.length < 2) {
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
              Icon(Icons.compare_rounded, size: 32, color: c.accent),
              const SizedBox(height: 10),
              Text(
                '至少需要 2 张画师串卡片以进行双卡对照',
                textAlign: TextAlign.center,
                style: StyleLoomTheme.serifStyle(
                  fontSize: 16.5,
                  fontWeight: FontWeight.w700,
                  color: c.ink,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                '可在画册中新增或从炼金另存一张派生卡，即可开启 A/B 拉帘与词元 Diff。',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12.5, color: c.muted),
              ),
            ],
          ),
        ),
      );
    }

    final cardA = _find(_recipeAId);
    final cardB = _find(_recipeBId);
    final fileA = (cardA != null && cardA.images.isNotEmpty)
        ? File(
            widget.controller.client.resolveVaultPath(
              cardA.images.first.blobRelPath,
            ),
          )
        : null;
    final fileB = (cardB != null && cardB.images.isNotEmpty)
        ? File(
            widget.controller.client.resolveVaultPath(
              cardB.images.first.blobRelPath,
            ),
          )
        : null;
    final canCurtain =
        fileA != null && fileB != null && fileA.existsSync() && fileB.existsSync();

    final diff = _diff;
    final added = diff?.positiveDiffs.where((e) => e.status == 'added').toList() ??
        const <TermDiffEntry>[];
    final removed =
        diff?.positiveDiffs.where((e) => e.status == 'removed').toList() ??
            const <TermDiffEntry>[];
    final weightChanged = diff?.positiveDiffs
            .where((e) => e.status == 'weight_changed')
            .toList() ??
        const <TermDiffEntry>[];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 卡片 A / B 选择栏
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: c.surface,
            borderRadius: BorderRadius.circular(18),
            boxShadow: c.cardShadow,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              LayoutBuilder(
                builder: (_, box) {
                  final wide = box.maxWidth >= 600;
                  final dropA = _buildCardPicker(
                    label: '基准卡 A',
                    value: _recipeAId,
                    onChanged: (v) {
                      setState(() => _recipeAId = v);
                      widget.controller.setLoomSources(sourceAId: v ?? '');
                      _runDiff();
                    },
                  );
                  final dropB = _buildCardPicker(
                    label: '对照卡 B',
                    value: _recipeBId,
                    onChanged: (v) {
                      setState(() => _recipeBId = v);
                      widget.controller.setLoomSources(sourceBId: v ?? '');
                      _runDiff();
                    },
                  );
                  final swapBtn = IconButton(
                    tooltip: '互换 A / B',
                    onPressed: () {
                      setState(() {
                        final tmp = _recipeAId;
                        _recipeAId = _recipeBId;
                        _recipeBId = tmp;
                      });
                      widget.controller.setLoomSources(
                        sourceAId: _recipeAId ?? '',
                        sourceBId: _recipeBId ?? '',
                      );
                      _runDiff();
                    },
                    icon: Icon(Icons.swap_horiz_rounded, color: c.accent),
                  );
                  if (wide) {
                    return Row(
                      children: [
                        Expanded(child: dropA),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 6),
                          child: swapBtn,
                        ),
                        Expanded(child: dropB),
                      ],
                    );
                  }
                  return Column(
                    children: [
                      dropA,
                      const SizedBox(height: 8),
                      dropB,
                    ],
                  );
                },
              ),
              if (diff != null) ...[
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: c.trough,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Wrap(
                    spacing: 12,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: c.celadonSoft,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          '画师加权相似度 ${(diff.artistJaccard * 100).toStringAsFixed(1)}%',
                          style: StyleLoomTheme.monoStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: c.celadon,
                          ),
                        ),
                      ),
                      if (!diff.sameSchema)
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 9,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: c.warnSoft,
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            '跨底模对照',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: c.warn,
                            ),
                          ),
                        ),
                      Text(
                        diff.summary,
                        style: TextStyle(fontSize: 12.5, color: c.ink),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),

        if (_loading)
          Padding(
            padding: const EdgeInsets.all(24),
            child: Center(child: CircularProgressIndicator(color: c.accent)),
          ),

        if (_error != null) ...[
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: c.accentSoft,
              borderRadius: BorderRadius.circular(14),
            ),
            child: Text(_error!, style: TextStyle(color: c.accent)),
          ),
        ],

        // 跨卡 A/B 拉帘视觉对比
        if (canCurtain) ...[
          const SizedBox(height: 16),
          Container(
            height: widget.isDesktop ? 360 : 260,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: c.museumBg,
              borderRadius: BorderRadius.circular(18),
              boxShadow: c.cardShadow,
            ),
            child: CurtainCompareStage(
              leftFile: fileA,
              rightFile: fileB,
              leftLabel: 'A · ${cardA!.title}',
              rightLabel: 'B · ${cardB!.title}',
              fraction: _curtainFraction,
              onFractionChanged: (v) => setState(() => _curtainFraction = v),
            ),
          ),
        ],

        if (diff != null) ...[
          const SizedBox(height: 16),
          Container(
            padding: const EdgeInsets.all(18),
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: BorderRadius.circular(18),
              boxShadow: c.cardShadow,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Wrap(
                  spacing: 12,
                  runSpacing: 8,
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      '结构化词元与参数 Diff',
                      style: StyleLoomTheme.serifStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: c.ink,
                      ),
                    ),
                    if (added.isNotEmpty || weightChanged.isNotEmpty)
                      FilledButton.icon(
                        onPressed: (_loading ||
                                _error != null ||
                                _diffSnapshot == null ||
                                _pickedChanges.isEmpty)
                            ? null
                            : () => runActionWithFeedback(
                                context,
                                _weavePickedAndSave,
                              ),
                        icon: const Icon(Icons.merge_type_rounded, size: 16),
                        label: Text(
                          _pickedChanges.isEmpty
                              ? '勾选差异后织入新卡'
                              : '织入 ${_pickedChanges.length} 项差异存为新卡',
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 14),
                if (weightChanged.isNotEmpty)
                  _buildTermGroup(
                    context,
                    title: '权重变化（${weightChanged.length}）',
                    color: c.accent,
                    bg: c.accentSoft,
                    entries: weightChanged,
                    pickable: true,
                  ),
                if (added.isNotEmpty)
                  _buildTermGroup(
                    context,
                    title: 'B 卡新增词条（${added.length}）',
                    color: c.celadon,
                    bg: c.celadonSoft,
                    entries: added,
                    pickable: true,
                  ),
                if (removed.isNotEmpty)
                  _buildTermGroup(
                    context,
                    title: '仅 A 卡拥有 / 移除词条（${removed.length}）',
                    color: c.muted,
                    bg: c.trough,
                    entries: removed,
                    pickable: false,
                  ),
                if (diff.paramDiffs.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Text(
                    '底模参数差异（${diff.paramDiffs.length}）',
                    style: StyleLoomTheme.serifStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: c.ink,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: diff.paramDiffs.map((p) {
                      return Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 11,
                          vertical: 7,
                        ),
                        decoration: BoxDecoration(
                          color: c.trough,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          '${p.label}：${p.valueA ?? '—'} → ${p.valueB ?? '—'}',
                          style: StyleLoomTheme.monoStyle(
                            fontSize: 12,
                            color: c.ink,
                          ),
                        ),
                      );
                    }).toList(),
                  ),
                ],
                if (weightChanged.isEmpty &&
                    added.isEmpty &&
                    removed.isEmpty &&
                    diff.paramDiffs.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    child: Text(
                      '两张卡片的正面词条与底模参数完全一致。',
                      style: TextStyle(fontSize: 13, color: c.muted),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildCardPicker({
    required String label,
    required String? value,
    required ValueChanged<String?> onChanged,
  }) {
    final valid = value != null && widget.recipes.any((r) => r.id == value)
        ? value
        : (widget.recipes.isNotEmpty ? widget.recipes.first.id : null);
    return DropdownButtonFormField<String>(
      key: ValueKey('diff_${label}_$valid'),
      initialValue: valid,
      isExpanded: true,
      decoration: InputDecoration(labelText: label),
      items: widget.recipes
          .map(
            (r) => DropdownMenuItem(
              value: r.id,
              child: Text(
                r.title.isEmpty ? '未命名画师串' : r.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12.5),
              ),
            ),
          )
          .toList(),
      onChanged: onChanged,
    );
  }

  Widget _buildTermGroup(
    BuildContext context, {
    required String title,
    required Color color,
    required Color bg,
    required List<TermDiffEntry> entries,
    required bool pickable,
  }) {
    final c = EditorialColors.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w700,
              color: color,
            ),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: entries.map((e) {
              final snap = _diffSnapshot;
              final isWeightChange = e.status == 'weight_changed';
              final canPickWeight = !isWeightChange ||
                  (snap != null && _topLevelTokenIndexFor(e, snap) != null);
              final isFromSnippet = isWeightChange &&
                  snap != null &&
                  (_isSnippetSourcedTerm(e, snap) || !canPickWeight);
              final effectivePickable = pickable && canPickWeight;
              final key = _diffKey(e);
              final picked = effectivePickable && _pickedChanges.contains(key);
              final weightText = switch (e.status) {
                'weight_changed' =>
                  '${e.weightA?.toStringAsFixed(2) ?? '-'} → ${e.weightB?.toStringAsFixed(2) ?? '-'}',
                'added' => '+${e.weightB?.toStringAsFixed(2) ?? '1.00'}',
                'removed' => '-${e.weightA?.toStringAsFixed(2) ?? '1.00'}',
                _ => '',
              };
              final pill = Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: picked
                      ? c.accent
                      : (isFromSnippet ? c.trough : bg),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: picked
                        ? c.accent
                        : (isFromSnippet
                            ? c.hairline
                            : color.withValues(alpha: 0.25)),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (pickable) ...[
                      Icon(
                        isFromSnippet
                            ? Icons.extension_off_outlined
                            : (picked
                                ? Icons.check_box_rounded
                                : Icons.check_box_outline_blank_rounded),
                        size: 14,
                        color: picked
                            ? const Color(0xFFFFFEFA)
                            : (isFromSnippet ? c.muted : color),
                      ),
                      const SizedBox(width: 5),
                    ],
                    Text(
                      e.displayName,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: picked
                            ? const Color(0xFFFFFEFA)
                            : (isFromSnippet ? c.muted : c.ink),
                      ),
                    ),
                    if (weightText.isNotEmpty) ...[
                      const SizedBox(width: 6),
                      Text(
                        weightText,
                        style: StyleLoomTheme.monoStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: picked
                              ? const Color(0xFFFFFEFA)
                              : (isFromSnippet ? c.muted : color),
                        ),
                      ),
                    ],
                    if (isFromSnippet) ...[
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 1.5,
                        ),
                        decoration: BoxDecoration(
                          color: c.warnSoft,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          '来自积木，需先打散',
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            color: c.warn,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              );
              if (!effectivePickable) return pill;
              return InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: () {
                  setState(() {
                    if (picked) {
                      _pickedChanges.remove(key);
                    } else {
                      _pickedChanges.add(key);
                    }
                  });
                },
                child: pill,
              );
            }).toList(),
          ),
        ],
      ),
    );
  }
}
