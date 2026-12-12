import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../models/core_models.dart';
import '../../models/lab_models.dart';
import '../../state/app_controller.dart';
import '../../theme/app_theme.dart';
import '../widgets/copy_helpers.dart';

class LoomSweepTab extends StatefulWidget {
  const LoomSweepTab({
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
  State<LoomSweepTab> createState() => _LoomSweepTabState();
}

class _SweepSnapshot {
  const _SweepSnapshot({
    required this.result,
    required this.baseRecipe,
    required this.modeIndex,
  });

  final SweepPreviewResult result;
  final StyleRecipe baseRecipe;
  final int modeIndex;
}

class _LoomSweepTabState extends State<LoomSweepTab> {
  String? _baseId;
  int _modeIndex = 0; // 0: 消融, 1: 权重阶梯, 2: 参数扫描, 3: 画师盲盒

  // Ablation
  bool _preserveBudget = false;

  // Weight Ladder
  List<ResolvedTerm> _baseTerms = const [];
  String? _ladderTerm;
  final TextEditingController _ladderWeightsCtrl = TextEditingController(
    text: '0.6, 0.8, 1.0, 1.2, 1.4',
  );

  // Param Grid
  String _paramKey = 'cfg';
  String? _lastSchemaId;
  final TextEditingController _paramValuesCtrl = TextEditingController(
    text: '4.5, 5.5, 6.5, 7.5',
  );

  // Blind Box
  final TextEditingController _seedCtrl = TextEditingController(
    text: 'styleloom-2026',
  );
  int _drawCount = 2;
  int _variantCount = 4;
  double _minWeight = 0.7;
  double _maxWeight = 1.25;
  final Set<String> _lockedArtists = {};

  _SweepSnapshot? _resultSnapshot;
  bool _loading = false;
  String? _error;
  int _reqSeq = 0;
  int _baseLoadSeq = 0;

  SweepPreviewResult? get _result => _resultSnapshot?.result;

  @override
  void initState() {
    super.initState();
    _syncBase();
    _ensureValidParamKey();
    _loadBaseTermsAndRun();
  }

  @override
  void didUpdateWidget(covariant LoomSweepTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    final prev = _baseId;
    final prevSchemaId = _find(prev)?.schemaId;
    _syncBase();
    final curSchemaId = _find(_baseId)?.schemaId;
    if (prev != _baseId || prevSchemaId != curSchemaId) {
      _ensureValidParamKey();
    }
    if (prev != _baseId ||
        prevSchemaId != curSchemaId ||
        oldWidget.recipes.length != widget.recipes.length) {
      _loadBaseTermsAndRun();
    }
  }

  @override
  void dispose() {
    _ladderWeightsCtrl.dispose();
    _paramValuesCtrl.dispose();
    _seedCtrl.dispose();
    super.dispose();
  }

  void _syncBase() {
    final ids = widget.recipes.map((r) => r.id).toSet();
    final ctrlA = widget.controller.loomSourceAId;
    if (ctrlA != null && ids.contains(ctrlA)) {
      _baseId = ctrlA;
    } else if (_baseId == null || !ids.contains(_baseId)) {
      _baseId = widget.recipes.isNotEmpty ? widget.recipes.first.id : null;
    }
  }

  StyleRecipe? _find(String? id) {
    if (id == null) return null;
    for (final r in widget.recipes) {
      if (r.id == id) return r;
    }
    return null;
  }

  List<ParamFieldDef> _sweepableFields(PlatformSchema? schema) {
    if (schema == null) return const [];
    return schema.fields
        .where((f) => f.fieldType != ParamFieldType.loraList)
        .toList();
  }

  String _formatSweepDouble(double v) {
    if ((v - v.roundToDouble()).abs() < 0.001) return v.round().toString();
    return v.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '');
  }

  String _defaultValuesForField(ParamFieldDef field) {
    switch (field.fieldType) {
      case ParamFieldType.toggle:
        return 'true, false';
      case ParamFieldType.select:
        if (field.options.isNotEmpty) {
          return field.options.take(4).join(', ');
        }
        final def = field.defaultValue?.toString() ?? '';
        return def;
      case ParamFieldType.resolution:
        if (field.resolutionPresets.isNotEmpty) {
          return field.resolutionPresets.take(3).join(', ');
        }
        final def = field.defaultValue?.toString() ?? '';
        return def.isNotEmpty ? def : '832x1216, 1024x1024, 1216x832';
      case ParamFieldType.stepper:
        final min = (field.min ?? 1).round();
        final max = (field.max ?? (min + 20)).round();
        final base = (field.defaultValue is num)
            ? (field.defaultValue as num).round()
            : ((min + max) ~/ 2);
        final step = math.max(1, ((max - min) / 6).round());
        final vals = <int>{
          (base - step).clamp(min, max),
          base.clamp(min, max),
          (base + step).clamp(min, max),
        }.toList()..sort();
        return vals.join(', ');
      case ParamFieldType.slider:
        final min = field.min ?? 0.0;
        final max = (field.max ?? (min + 10.0)) < min
            ? min
            : (field.max ?? (min + 10.0));
        final base = (field.defaultValue is num)
            ? (field.defaultValue as num).toDouble()
            : ((min + max) / 2);
        final step = (field.step != null && field.step! > 0)
            ? field.step!
            : ((max - min) > 0 ? (max - min) / 10.0 : 0.1);
        final span = math.max(step, (max - min) / 6.0);
        final vals = <double>[
          (base - span).clamp(min, max),
          base.clamp(min, max),
          (base + span).clamp(min, max),
        ];
        final formatted = <String>{
          for (final v in vals) _formatSweepDouble(v),
        }.toList();
        return formatted.join(', ');
      case ParamFieldType.text:
        return field.defaultValue?.toString() ?? '';
      case ParamFieldType.loraList:
        return '';
    }
  }

  void _ensureValidParamKey({bool resetValues = false}) {
    final base = _find(_baseId);
    final schema =
        base != null ? widget.controller.schemaById(base.schemaId) : null;
    final schemaChanged = schema != null && schema.id != _lastSchemaId;
    final fields = _sweepableFields(schema);
    if (schema == null) {
      if (_paramKey != 'cfg' && _paramKey != 'steps') {
        _paramKey = 'cfg';
        _paramValuesCtrl.text = '4.5, 5.5, 6.5, 7.5';
      }
      return;
    }
    _lastSchemaId = schema.id;
    if (fields.isEmpty) {
      _paramKey = '';
      _paramValuesCtrl.text = '';
      return;
    }
    ParamFieldDef? current;
    for (final f in fields) {
      if (f.key == _paramKey) {
        current = f;
        break;
      }
    }
    if (current == null) {
      final first = fields.first;
      _paramKey = first.key;
      _paramValuesCtrl.text = _defaultValuesForField(first);
    } else if (resetValues || schemaChanged) {
      _paramValuesCtrl.text = _defaultValuesForField(current);
    }
  }

  void _invalidatePreview() {
    _reqSeq++;
    _resultSnapshot = null;
    _loading = false;
    _error = null;
  }

  Future<void> _loadBaseTermsAndRun() async {
    final seq = ++_baseLoadSeq;
    final baseId = _baseId;
    final base = _find(baseId);
    _ensureValidParamKey();
    _invalidatePreview();
    if (base == null) {
      if (mounted) {
        setState(() {
          _baseTerms = const [];
          _ladderTerm = null;
          _resultSnapshot = null;
          _loading = false;
          _error = null;
        });
      }
      return;
    }
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final nodes = base.positiveNodes.isNotEmpty
          ? base.positiveNodes
          : (base.positiveRaw.trim().isNotEmpty
              ? await widget.controller.client.parseRawToNodes(base.positiveRaw)
              : const <PromptNode>[]);
      if (!mounted || seq != _baseLoadSeq || baseId != _baseId) return;
      final resolved = await widget.controller.client.analyzePrompt(
        nodes: nodes,
        schemaId: base.schemaId,
      );
      if (!mounted || seq != _baseLoadSeq || baseId != _baseId) return;
      final seen = <String>{};
      final unique = <ResolvedTerm>[];
      for (final t in resolved.terms) {
        if (t.enabled && seen.add(t.canonical)) {
          unique.add(t);
        }
      }
      final artists = unique.where((t) => t.role == 'artist').toList();
      setState(() {
        _baseTerms = unique;
        if (_ladderTerm == null || !seen.contains(_ladderTerm)) {
          _ladderTerm = artists.isNotEmpty
              ? artists.first.canonical
              : (unique.isNotEmpty ? unique.first.canonical : null);
        }
        _lockedArtists.removeWhere((k) => !artists.any((a) => a.canonical == k));
      });
    } catch (e) {
      if (!mounted || seq != _baseLoadSeq || baseId != _baseId) return;
      setState(() {
        _loading = false;
        _resultSnapshot = null;
        _error = '分析基底卡片失败：$e';
      });
      return;
    }
    if (!mounted || seq != _baseLoadSeq || baseId != _baseId) return;
    await _runSweep();
  }

  (Map<String, dynamic>?, String?) _buildModePayload(StyleRecipe base) {
    switch (_modeIndex) {
      case 0:
        return (
          {
            'kind': 'ablation',
            'preserve_budget': _preserveBudget,
            'target_artists': const <String>[],
          },
          null,
        );
      case 1:
        if (_ladderTerm == null || _ladderTerm!.isEmpty) {
          return (null, '请选择要进行权重阶梯实验的目标词条。');
        }
        final weights = _ladderWeightsCtrl.text
            .split(RegExp(r'[,，\s]+'))
            .map((s) => double.tryParse(s.trim()))
            .whereType<double>()
            .where((v) => v.isFinite)
            .toList();
        if (weights.isEmpty) {
          return (null, '请输入至少一个有效的阶梯权重数值（逗号分隔）。');
        }
        return (
          {
            'kind': 'weight_ladder',
            'canonical_term': _ladderTerm!,
            'weights': weights,
          },
          null,
        );
      case 2:
        final schema = widget.controller.schemaById(base.schemaId);
        final fields = _sweepableFields(schema);
        ParamFieldDef? fieldDef;
        for (final f in fields) {
          if (f.key == _paramKey) {
            fieldDef = f;
            break;
          }
        }
        if (schema != null && fieldDef == null) {
          return (null, '当前底模不存在可扫描参数「$_paramKey」，请重新选择参数键。');
        }
        final rawTokens = _paramValuesCtrl.text
            .split(RegExp(r'[,，]+'))
            .map((s) => s.trim())
            .where((s) => s.isNotEmpty)
            .toList();
        if (rawTokens.isEmpty) {
          return (null, '请输入至少一个扫描参数档位（逗号分隔）。');
        }
        final parsedVals = <dynamic>[];
        for (final tok in rawTokens) {
          if (fieldDef == null) {
            parsedVals.add(num.tryParse(tok) ?? tok);
            continue;
          }
          switch (fieldDef.fieldType) {
            case ParamFieldType.toggle:
              final low = tok.toLowerCase();
              if (low == 'true' || low == '1' || low == 'yes' || low == 'on') {
                parsedVals.add(true);
              } else if (low == 'false' ||
                  low == '0' ||
                  low == 'no' ||
                  low == 'off') {
                parsedVals.add(false);
              } else {
                return (null, '开关参数「${fieldDef.label}」仅接受 true / false（无效值：$tok）。');
              }
            case ParamFieldType.stepper:
              final iv = int.tryParse(tok);
              if (iv == null) {
                return (null, '整数参数「${fieldDef.label}」仅接受整数（无效值：$tok）。');
              }
              parsedVals.add(iv);
            case ParamFieldType.slider:
              final dv = double.tryParse(tok);
              if (dv == null || !dv.isFinite) {
                return (null, '数值参数「${fieldDef.label}」仅接受数字（无效值：$tok）。');
              }
              parsedVals.add(dv);
            case ParamFieldType.select:
            case ParamFieldType.resolution:
            case ParamFieldType.text:
              parsedVals.add(tok);
            case ParamFieldType.loraList:
              return (null, 'LoRA 列表不支持直接标量参数扫描。');
          }
        }
        return (
          {
            'kind': 'param_grid',
            'param_key': _paramKey,
            'values': parsedVals,
          },
          null,
        );
      default:
        return (
          {
            'kind': 'blind_box',
            'pool': const <String>[],
            'draw_count': _drawCount,
            'min_weight': _minWeight,
            'max_weight': _maxWeight,
            'locked_artists': _lockedArtists.toList(),
            'seed': _seedCtrl.text.trim().isEmpty
                ? 'styleloom'
                : _seedCtrl.text.trim(),
            'variant_count': _variantCount,
          },
          null,
        );
    }
  }

  Future<void> _runSweep() async {
    final req = ++_reqSeq;
    final baseId = _baseId;
    final baseRecipe = _find(baseId);
    if (baseId == null || baseRecipe == null) {
      if (mounted) {
        setState(() {
          _resultSnapshot = null;
          _loading = false;
          _error = null;
        });
      }
      return;
    }
    final (mode, validationError) = _buildModePayload(baseRecipe);
    if (mode == null) {
      if (mounted) {
        setState(() {
          _resultSnapshot = null;
          _loading = false;
          _error = validationError ?? '请先完善当前实验模式的参数配置。';
        });
      }
      return;
    }

    final modeIndex = _modeIndex;
    setState(() {
      _resultSnapshot = null;
      _loading = true;
      _error = null;
    });
    try {
      final res = await widget.controller.client.sweepPreview(
        baseRecipeId: baseId,
        mode: mode,
      );
      if (!mounted || req != _reqSeq) return;
      setState(() {
        _resultSnapshot = _SweepSnapshot(
          result: res,
          baseRecipe: baseRecipe,
          modeIndex: modeIndex,
        );
        _error = null;
      });
    } catch (e) {
      if (!mounted || req != _reqSeq) return;
      setState(() {
        _resultSnapshot = null;
        _error = e.toString();
      });
    } finally {
      if (mounted && req == _reqSeq) setState(() => _loading = false);
    }
  }

  Future<void> _saveVariant(SweepVariant variant) async {
    final snap = _resultSnapshot;
    if (snap == null || _loading || _error != null) return;
    final base = snap.baseRecipe;
    final result = snap.result;
    final syntax =
        widget.controller.schemaById(base.schemaId)?.defaultSyntax ??
            PromptSyntax.sdParens;
    final raw = await widget.controller.client.nodesToRaw(
      variant.positiveNodes,
      syntax,
    );
    final op = snap.modeIndex == 0 ? 'ablation' : 'sweep';
    final derived = await widget.controller.saveDerivedRecipe(
      recipe: StyleRecipe(
        id: '',
        title: '${base.title} · ${variant.label}',
        schemaId: base.schemaId,
        positiveNodes: variant.positiveNodes,
        positiveRaw: raw,
        negativeNodes: base.negativeNodes,
        negativeRaw: base.negativeRaw,
        params: variant.params,
        tags: [...base.tags, if (!base.tags.contains('消融实验')) '消融实验'],
        notes: variant.changeSummary,
      ),
      operation: op,
      parents: [
        DerivationParent(
          recipeId: base.id,
          revision: result.baseRevision,
          ratio: 1.0,
        ),
      ],
      note: variant.changeSummary,
    );
    widget.onRecipesChanged();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('已保存实验派生卡「${derived.recipe.title}」'),
        action: SnackBarAction(
          label: '打开详情',
          onPressed: () => widget.controller.openRecipeById(derived.recipe.id),
        ),
      ),
    );
  }

  Future<void> _copyAllVariants() async {
    final snap = _resultSnapshot;
    if (snap == null || _loading || _error != null || snap.result.variants.isEmpty) {
      return;
    }
    final res = snap.result;
    final buf = StringBuffer();
    for (final v in res.variants) {
      buf.writeln('=== [${v.index + 1}] ${v.label} (${v.changeSummary}) ===');
      buf.writeln(v.renderedPositive);
      buf.writeln();
    }
    await copyTextWithFeedback(context, buf.toString().trim(), '全部实验清单');
  }

  @override
  Widget build(BuildContext context) {
    final c = EditorialColors.of(context);
    if (widget.recipes.isEmpty) {
      return Center(
        child: Container(
          constraints: const BoxConstraints(maxWidth: 420),
          padding: const EdgeInsets.all(28),
          decoration: BoxDecoration(
            color: c.surface,
            borderRadius: BorderRadius.circular(22),
            boxShadow: c.cardShadow,
          ),
          child: Text(
            '请先在画册中保存至少一张画师串卡片，即可开展消融、阶梯与盲盒实验。',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13, color: c.muted, height: 1.5),
          ),
        ),
      );
    }

    final base = _find(_baseId);
    final schema = base != null ? widget.controller.schemaById(base.schemaId) : null;
    final sweepableFields = _sweepableFields(schema);
    final paramOptions = <String, String>{
      if (schema != null)
        for (final f in sweepableFields) f.key: '${f.label} (${f.key})'
      else ...{
        'cfg': '引导强度 (cfg)',
        'steps': '步数 (steps)',
      },
    };
    final validParamKey = paramOptions.containsKey(_paramKey)
        ? _paramKey
        : (paramOptions.isNotEmpty ? paramOptions.keys.first : null);
    final artistTerms = _baseTerms.where((t) => t.role == 'artist').toList();
    final canActOnResult = !_loading && _error == null && _resultSnapshot != null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 控制面板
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
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  _SweepModePill(
                    label: '一键消融',
                    selected: _modeIndex == 0,
                    onTap: () {
                      setState(() {
                        _modeIndex = 0;
                        _invalidatePreview();
                      });
                      _runSweep();
                    },
                  ),
                  _SweepModePill(
                    label: '权重阶梯',
                    selected: _modeIndex == 1,
                    onTap: () {
                      setState(() {
                        _modeIndex = 1;
                        _invalidatePreview();
                      });
                      _runSweep();
                    },
                  ),
                  _SweepModePill(
                    label: '底模参数扫描',
                    selected: _modeIndex == 2,
                    onTap: () {
                      setState(() {
                        _modeIndex = 2;
                        _ensureValidParamKey();
                        _invalidatePreview();
                      });
                      _runSweep();
                    },
                  ),
                  _SweepModePill(
                    label: '可复现画师盲盒',
                    selected: _modeIndex == 3,
                    onTap: () {
                      setState(() {
                        _modeIndex = 3;
                        _invalidatePreview();
                      });
                      _runSweep();
                    },
                  ),
                ],
              ),
              const SizedBox(height: 14),
              DropdownButtonFormField<String>(
                key: ValueKey('sweep_base_$_baseId'),
                initialValue: _baseId,
                isExpanded: true,
                decoration: const InputDecoration(labelText: '实验基底卡片'),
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
                onChanged: (v) {
                  setState(() {
                    _baseId = v;
                    _ensureValidParamKey();
                    _invalidatePreview();
                  });
                  widget.controller.setLoomSources(sourceAId: v ?? '');
                  _loadBaseTermsAndRun();
                },
              ),
              const SizedBox(height: 12),

              // 各模式专属配置
              if (_modeIndex == 0) ...[
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '能量预算保持消融（移除画师后按比例重分配权重给其余画师）',
                        style: TextStyle(fontSize: 12.5, color: c.ink),
                      ),
                    ),
                    Switch(
                      value: _preserveBudget,
                      activeTrackColor: c.accentSoft,
                      activeThumbColor: c.accent,
                      onChanged: (v) {
                        setState(() {
                          _preserveBudget = v;
                          _invalidatePreview();
                        });
                        _runSweep();
                      },
                    ),
                  ],
                ),
              ] else if (_modeIndex == 1) ...[
                if (_baseTerms.isEmpty)
                  Text(
                    '当前基底卡片暂无可用词条',
                    style: TextStyle(fontSize: 12.5, color: c.muted),
                  )
                else ...[
                  DropdownButtonFormField<String>(
                    key: ValueKey('ladder_$_ladderTerm'),
                    initialValue: _baseTerms.any((t) => t.canonical == _ladderTerm)
                        ? _ladderTerm
                        : _baseTerms.first.canonical,
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: '目标调权词条 / 画师'),
                    items: _baseTerms
                        .map(
                          (t) => DropdownMenuItem(
                            value: t.canonical,
                            child: Text(
                              '${t.displayName}（当前 ${t.weight.toStringAsFixed(2)}）',
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 12.5),
                            ),
                          ),
                        )
                        .toList(),
                    onChanged: (v) {
                      setState(() {
                        _ladderTerm = v;
                        _invalidatePreview();
                      });
                      _runSweep();
                    },
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _ladderWeightsCtrl,
                          decoration: const InputDecoration(
                            labelText: '阶梯权重（逗号分隔）',
                            hintText: '0.6, 0.8, 1.0, 1.2, 1.4',
                          ),
                          onChanged: (_) => setState(_invalidatePreview),
                          onSubmitted: (_) => _runSweep(),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton(
                        onPressed: _runSweep,
                        child: const Text('生成阶梯'),
                      ),
                    ],
                  ),
                ],
              ] else if (_modeIndex == 2) ...[
                if (paramOptions.isEmpty)
                  Text(
                    '当前底模无可扫描标量参数字段',
                    style: TextStyle(fontSize: 12.5, color: c.muted),
                  )
                else
                  Wrap(
                    spacing: 10,
                    runSpacing: 10,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      SizedBox(
                        width: 210,
                        child: DropdownButtonFormField<String>(
                          key: ValueKey('param_${base?.schemaId}_$validParamKey'),
                          initialValue: validParamKey,
                          isExpanded: true,
                          decoration: const InputDecoration(labelText: '扫描参数键'),
                          items: paramOptions.entries
                              .map(
                                (e) => DropdownMenuItem(
                                  value: e.key,
                                  child: Text(
                                    e.value,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 12.5),
                                  ),
                                ),
                              )
                              .toList(),
                          onChanged: (v) {
                            if (v == null) return;
                            setState(() {
                              _paramKey = v;
                              _ensureValidParamKey(resetValues: true);
                              if (schema == null) {
                                if (v == 'steps') {
                                  _paramValuesCtrl.text = '20, 24, 28, 32';
                                } else if (v == 'cfg') {
                                  _paramValuesCtrl.text = '4.5, 5.5, 6.5, 7.5';
                                }
                              }
                              _invalidatePreview();
                            });
                            _runSweep();
                          },
                        ),
                      ),
                      SizedBox(
                        width: 260,
                        child: TextField(
                          controller: _paramValuesCtrl,
                          decoration: const InputDecoration(
                            labelText: '参数档位（逗号分隔）',
                          ),
                          onChanged: (_) => setState(_invalidatePreview),
                          onSubmitted: (_) => _runSweep(),
                        ),
                      ),
                      FilledButton(
                        onPressed: _runSweep,
                        child: const Text('生成扫描矩阵'),
                      ),
                    ],
                  ),
              ] else ...[
                Wrap(
                  spacing: 12,
                  runSpacing: 10,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    SizedBox(
                      width: 220,
                      child: TextField(
                        controller: _seedCtrl,
                        decoration: InputDecoration(
                          labelText: '盲盒复现种子 (Seed)',
                          suffixIcon: IconButton(
                            tooltip: '随机种子',
                            icon: const Icon(Icons.casino_rounded, size: 18),
                            onPressed: () {
                              final rand = math.Random().nextInt(999999);
                              setState(() {
                                _seedCtrl.text = 'loom-$rand';
                                _invalidatePreview();
                              });
                              _runSweep();
                            },
                          ),
                        ),
                        onChanged: (_) => setState(_invalidatePreview),
                        onSubmitted: (_) => _runSweep(),
                      ),
                    ),
                    _StepperPill(
                      label: '每次抽取画师',
                      value: _drawCount,
                      min: 1,
                      max: 6,
                      onChanged: (v) {
                        setState(() {
                          _drawCount = v;
                          _invalidatePreview();
                        });
                        _runSweep();
                      },
                    ),
                    _StepperPill(
                      label: '生成套数',
                      value: _variantCount,
                      min: 1,
                      max: 12,
                      onChanged: (v) {
                        setState(() {
                          _variantCount = v;
                          _invalidatePreview();
                        });
                        _runSweep();
                      },
                    ),
                    FilledButton.icon(
                      onPressed: _runSweep,
                      icon: const Icon(Icons.auto_awesome_rounded, size: 15),
                      label: const Text('抽取盲盒'),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Text(
                      '权重区间',
                      style: TextStyle(fontSize: 12, color: c.muted),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '${_minWeight.toStringAsFixed(2)} ~ ${_maxWeight.toStringAsFixed(2)}',
                      style: StyleLoomTheme.monoStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: c.accent,
                      ),
                    ),
                    Expanded(
                      child: RangeSlider(
                        values: RangeValues(_minWeight, _maxWeight),
                        min: 0.3,
                        max: 1.8,
                        divisions: 30,
                        activeColor: c.accent,
                        onChanged: (rv) => setState(() {
                          _minWeight = (rv.start * 20).round() / 20.0;
                          _maxWeight = (rv.end * 20).round() / 20.0;
                          _invalidatePreview();
                        }),
                        onChangeEnd: (_) => _runSweep(),
                      ),
                    ),
                  ],
                ),
                if (artistTerms.isNotEmpty) ...[
                  Text(
                    '锁定基底画师（盲盒保留）',
                    style: TextStyle(fontSize: 12, color: c.muted),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: artistTerms.map((t) {
                      final locked = _lockedArtists.contains(t.canonical);
                      return FilterChip(
                        label: Text(t.displayName),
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
                          _runSweep();
                        },
                      );
                    }).toList(),
                  ),
                ],
              ],
            ],
          ),
        ),

        const SizedBox(height: 16),

        // 实验结果列表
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
                spacing: 10,
                runSpacing: 8,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    '实验变体清单（${_result?.totalVariants ?? 0} 组）',
                    style: StyleLoomTheme.serifStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: c.ink,
                    ),
                  ),
                  OutlinedButton.icon(
                    onPressed:
                        (canActOnResult && _result!.variants.isNotEmpty)
                            ? _copyAllVariants
                            : null,
                    icon: const Icon(Icons.copy_all_rounded, size: 15),
                    label: const Text('复制全部实验清单'),
                  ),
                ],
              ),
              if (_loading)
                Padding(
                  padding: const EdgeInsets.all(24),
                  child: Center(
                    child: CircularProgressIndicator(color: c.accent),
                  ),
                ),
              if (_error != null) ...[
                const SizedBox(height: 10),
                Text(_error!, style: TextStyle(fontSize: 12.5, color: c.accent)),
              ],
              if (_result != null) ...[
                if (_result!.warnings.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: c.warnSoft,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: _result!.warnings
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
                const SizedBox(height: 12),
                if (_result!.variants.isEmpty)
                  Text(
                    '当前条件未生成实验变体（请确认基底卡片包含画师词条或有效参数）。',
                    style: TextStyle(fontSize: 12.5, color: c.muted),
                  )
                else
                  ..._result!.variants.map(
                    (v) => Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: c.trough,
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Wrap(
                              spacing: 8,
                              runSpacing: 6,
                              alignment: WrapAlignment.spaceBetween,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 2,
                                      ),
                                      decoration: BoxDecoration(
                                        color: c.accentSoft,
                                        borderRadius: BorderRadius.circular(999),
                                      ),
                                      child: Text(
                                        '#${v.index + 1}',
                                        style: StyleLoomTheme.monoStyle(
                                          fontSize: 11,
                                          fontWeight: FontWeight.w700,
                                          color: c.accent,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Text(
                                      v.label,
                                      style: TextStyle(
                                        fontSize: 13.5,
                                        fontWeight: FontWeight.w700,
                                        color: c.ink,
                                      ),
                                    ),
                                  ],
                                ),
                                Wrap(
                                  spacing: 6,
                                  children: [
                                    OutlinedButton.icon(
                                      style: OutlinedButton.styleFrom(
                                        backgroundColor: c.surface,
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 10,
                                          vertical: 6,
                                        ),
                                      ),
                                      onPressed: canActOnResult
                                          ? () => copyTextWithFeedback(
                                              context,
                                              v.renderedPositive,
                                              v.label,
                                            )
                                          : null,
                                      icon: const Icon(
                                        Icons.copy_rounded,
                                        size: 13,
                                      ),
                                      label: const Text(
                                        '复制',
                                        style: TextStyle(fontSize: 11.5),
                                      ),
                                    ),
                                    FilledButton.icon(
                                      style: FilledButton.styleFrom(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 10,
                                          vertical: 6,
                                        ),
                                      ),
                                      onPressed: canActOnResult
                                          ? () => runActionWithFeedback(
                                              context,
                                              () => _saveVariant(v),
                                            )
                                          : null,
                                      icon: const Icon(
                                        Icons.save_alt_rounded,
                                        size: 13,
                                      ),
                                      label: const Text(
                                        '另存为派生卡',
                                        style: TextStyle(fontSize: 11.5),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                            const SizedBox(height: 4),
                            Text(
                              v.changeSummary,
                              style: TextStyle(fontSize: 12, color: c.muted),
                            ),
                            const SizedBox(height: 8),
                            Container(
                              padding: const EdgeInsets.all(10),
                              decoration: BoxDecoration(
                                color: c.surface,
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: SelectableText(
                                v.renderedPositive,
                                style: StyleLoomTheme.monoStyle(
                                  fontSize: 11.5,
                                  height: 1.45,
                                  color: c.ink,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _SweepModePill extends StatelessWidget {
  const _SweepModePill({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = EditorialColors.of(context);
    return InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 7),
        decoration: BoxDecoration(
          color: selected ? c.accent : c.trough,
          borderRadius: BorderRadius.circular(999),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
            color: selected ? const Color(0xFFFFFEFA) : c.ink,
          ),
        ),
      ),
    );
  }
}

class _StepperPill extends StatelessWidget {
  const _StepperPill({
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
  });

  final String label;
  final int value;
  final int min;
  final int max;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = EditorialColors.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: c.trough,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(label, style: TextStyle(fontSize: 12, color: c.muted)),
          const SizedBox(width: 6),
          InkWell(
            onTap: value > min ? () => onChanged(value - 1) : null,
            child: Icon(
              Icons.remove_circle_outline_rounded,
              size: 18,
              color: value > min ? c.ink : c.muted.withValues(alpha: 0.4),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Text(
              '$value',
              style: StyleLoomTheme.monoStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                color: c.ink,
              ),
            ),
          ),
          InkWell(
            onTap: value < max ? () => onChanged(value + 1) : null,
            child: Icon(
              Icons.add_circle_outline_rounded,
              size: 18,
              color: value < max ? c.ink : c.muted.withValues(alpha: 0.4),
            ),
          ),
        ],
      ),
    );
  }
}
