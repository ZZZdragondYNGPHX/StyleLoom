import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

import '../../models/core_models.dart';
import '../../models/lab_models.dart';
import '../../state/app_controller.dart';
import '../../theme/app_theme.dart';
import '../widgets/copy_helpers.dart';
import '../widgets/visual_dna_widgets.dart';

class LoomArchaeologyTab extends StatefulWidget {
  const LoomArchaeologyTab({
    super.key,
    required this.controller,
    required this.isDesktop,
    required this.onRecipesChanged,
  });

  final AppController controller;
  final bool isDesktop;
  final VoidCallback onRecipesChanged;

  @override
  State<LoomArchaeologyTab> createState() => _LoomArchaeologyTabState();
}

class _LoomArchaeologyTabState extends State<LoomArchaeologyTab> {
  ArchaeologyReport? _report;
  int? _selectedPairIndex;
  bool _loading = false;
  String? _error;
  int _reqSeq = 0;

  @override
  void initState() {
    super.initState();
    _consumePending();
  }

  @override
  void didUpdateWidget(covariant LoomArchaeologyTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    _consumePending();
  }

  void _consumePending() {
    final paths = widget.controller.consumePendingArchaeologyPaths();
    if (paths != null && paths.isNotEmpty) {
      _runScan(paths);
    }
  }

  Future<void> _pickFiles() async {
    const group = XTypeGroup(
      label: '原图或 ComfyUI JSON',
      extensions: ['png', 'jpg', 'jpeg', 'webp', 'json'],
    );
    final files = await openFiles(acceptedTypeGroups: [group]);
    if (!mounted || files.isEmpty) return;
    final paths = files.map((f) => f.path).where((p) => p.isNotEmpty).toList();
    if (paths.isEmpty) return;
    await _runScan(paths);
  }

  Future<void> _pickDirectory() async {
    final dir = await getDirectoryPath(confirmButtonText: '扫描该出图目录');
    if (!mounted || dir == null || dir.isEmpty) return;
    await _runScan([dir]);
  }

  Future<void> _runScan(List<String> paths) async {
    final req = ++_reqSeq;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final res = await widget.controller.client.archaeologyScan(
        paths: paths,
        maxFiles: 200,
      );
      if (!mounted || req != _reqSeq) return;
      setState(() {
        _report = res;
        _selectedPairIndex = res.controlPairs.isNotEmpty ? 0 : null;
      });
    } catch (e) {
      if (!mounted || req != _reqSeq) return;
      setState(() => _error = e.toString());
    } finally {
      if (mounted && req == _reqSeq) setState(() => _loading = false);
    }
  }

  Future<void> _importItemAsRecipe(
    ArchaeologyItem item, {
    int stageIndex = 0,
  }) async {
    final safeStageIdx =
        item.stages.isEmpty ? -1 : stageIndex.clamp(0, item.stages.length - 1);
    final stage = safeStageIdx >= 0 ? item.stages[safeStageIdx] : null;
    final schemaId = item.suggestedSchemaId ?? 'nai_v5';
    final schema = widget.controller.schemaById(schemaId);
    final params = <String, dynamic>{};
    if (stage != null) {
      if (stage.steps != null) params['steps'] = stage.steps;
      if (stage.cfg != null) params['cfg'] = stage.cfg;
      if (stage.sampler != null && stage.sampler!.trim().isNotEmpty) {
        params['sampler'] = stage.sampler!.trim();
      }
      if (stage.scheduler != null && stage.scheduler!.trim().isNotEmpty) {
        final schedVal = stage.scheduler!.trim();
        final hasNoiseSchedule =
            schema?.fields.any((f) => f.key == 'noise_schedule') ?? false;
        final hasScheduler =
            schema?.fields.any((f) => f.key == 'scheduler') ?? false;
        if (hasNoiseSchedule && !hasScheduler) {
          params['noise_schedule'] = schedVal;
        } else {
          params['scheduler'] = schedVal;
        }
      }
      if (stage.shift != null) params['shift'] = stage.shift;
      if (stage.size != null && stage.size!.trim().isNotEmpty) {
        params['resolution'] = stage.size!.trim();
      }
      if (stage.loras.isNotEmpty) {
        String loraKey = 'loras';
        if (schema != null) {
          for (final f in schema.fields) {
            if (f.fieldType == ParamFieldType.loraList) {
              loraKey = f.key;
              break;
            }
          }
        }
        params[loraKey] = stage.loras
            .map(
              (l) => <String, dynamic>{
                'name': l.name,
                'weight': l.weight,
              },
            )
            .toList();
      }
    }

    final images = <RecipeImageRef>[];
    if (!item.filePath.toLowerCase().endsWith('.json') &&
        File(item.filePath).existsSync()) {
      final asset = await widget.controller.client.importImageFile(item.filePath);
      images.add(asset.toRecipeRef());
    }

    final posRaw = stage?.positivePrompt ?? '';
    final negRaw = stage?.negativePrompt ?? '';
    final posNodes = posRaw.trim().isNotEmpty
        ? await widget.controller.client.parseRawToNodes(posRaw)
        : const <PromptNode>[];
    final negNodes = negRaw.trim().isNotEmpty
        ? await widget.controller.client.parseRawToNodes(negRaw)
        : const <PromptNode>[];

    final noteLines = <String>[
      '从批量原图考古导入：${item.fileName}',
      if (stage != null && stage.stageName.trim().isNotEmpty)
        '阶段：${stage.stageName.trim()} (#${safeStageIdx + 1})',
      if (stage?.model != null && stage!.model!.trim().isNotEmpty)
        '模型：${stage.model!.trim()}',
      if (stage?.seed != null && stage!.seed!.trim().isNotEmpty)
        'Seed：${stage.seed!.trim()}',
      if (stage != null && stage.extraFields.isNotEmpty)
        ...stage.extraFields.map((e) => '${e.$1}：${e.$2}'),
    ];
    final notes = noteLines.join('\n');

    final cleanTitle = item.fileName.replaceAll(RegExp(r'\.[^.]+$'), '');
    final derived = await widget.controller.saveDerivedRecipe(
      recipe: StyleRecipe(
        id: '',
        title: cleanTitle.isEmpty ? '原图考古导入' : cleanTitle,
        schemaId: schema?.id ?? 'nai_v5',
        positiveNodes: posNodes,
        positiveRaw: posRaw,
        negativeNodes: negNodes,
        negativeRaw: negRaw,
        params: schema?.recipeParams(params) ?? params,
        tags: const ['原图考古'],
        notes: notes,
        images: images,
      ),
      operation: 'archaeology',
      parents: const [],
      note: '原图考古自动导入：${item.fileName}',
    );
    widget.onRecipesChanged();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('已导入为画册卡片「${derived.recipe.title}」'),
        action: SnackBarAction(
          label: '打开详情',
          onPressed: () => widget.controller.openRecipeById(derived.recipe.id),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = EditorialColors.of(context);
    final report = _report;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 顶部扫描动作栏
        Container(
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            color: c.surface,
            borderRadius: BorderRadius.circular(18),
            boxShadow: c.cardShadow,
          ),
          child: Wrap(
            spacing: 12,
            runSpacing: 10,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 620),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '批量原图考古 · Batch Archaeology',
                      style: StyleLoomTheme.serifStyle(
                        fontSize: 16.5,
                        fontWeight: FontWeight.w700,
                        color: c.ink,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '批量解析历史出图目录或拖入多张原图，自动聚类高频画师组合并挖掘单变量对照实验对。',
                      style: TextStyle(fontSize: 12.5, color: c.muted),
                    ),
                  ],
                ),
              ),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    onPressed: _loading
                        ? null
                        : () => runActionWithFeedback(context, _pickFiles),
                    icon: const Icon(Icons.photo_library_rounded, size: 15),
                    label: const Text('选择多张原图'),
                  ),
                  FilledButton.icon(
                    onPressed: _loading
                        ? null
                        : () => runActionWithFeedback(context, _pickDirectory),
                    icon: const Icon(Icons.folder_open_rounded, size: 15),
                    label: const Text('选择历史出图目录'),
                  ),
                ],
              ),
            ],
          ),
        ),

        if (_loading)
          Padding(
            padding: const EdgeInsets.all(28),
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

        if (!_loading && report == null && _error == null) ...[
          const SizedBox(height: 16),
          Container(
            padding: const EdgeInsets.all(28),
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: BorderRadius.circular(20),
              boxShadow: c.cardShadow,
            ),
            child: Column(
              children: [
                Container(
                  width: 52,
                  height: 52,
                  decoration: BoxDecoration(
                    color: c.celadonSoft,
                    shape: BoxShape.circle,
                  ),
                  alignment: Alignment.center,
                  child: Icon(
                    Icons.history_edu_rounded,
                    size: 26,
                    color: c.celadon,
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  '拖入 2 张及以上原图，或点击上方选择目录开始考古',
                  textAlign: TextAlign.center,
                  style: StyleLoomTheme.serifStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: c.ink,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  '支持 PNG / WebP / ComfyUI JSON，纯本地解析不上传云端、不自动写入收藏库。',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12.5, color: c.muted),
                ),
              ],
            ),
          ),
        ],

        if (report != null) ...[
          const SizedBox(height: 16),
          // 扫描汇总指标
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              _StatChip('已扫描文件', '${report.scannedFiles}'),
              _StatChip('成功解析', '${report.parsedFiles}', celadon: true),
              _StatChip('跳过无元数据', '${report.skippedFiles}'),
              _StatChip(
                '可对照实验对',
                '${report.controlPairs.length}${report.truncatedPairs ? '+' : ''}',
                accent: true,
              ),
            ],
          ),

          // 高频画师组合聚类
          if (report.clusters.isNotEmpty) ...[
            const SizedBox(height: 16),
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: c.surface,
                borderRadius: BorderRadius.circular(18),
                boxShadow: c.cardShadow,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '高频画师组合聚类（${report.clusters.length}）',
                    style: StyleLoomTheme.serifStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: c.ink,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: report.clusters.take(12).map((cl) {
                      return Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 11,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: c.trough,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(
                              child: Text(
                                cl.artistFingerprint,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: c.ink,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 1,
                              ),
                              decoration: BoxDecoration(
                                color: c.accentSoft,
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                '${cl.count}',
                                style: StyleLoomTheme.monoStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w700,
                                  color: c.accent,
                                ),
                              ),
                            ),
                          ],
                        ),
                      );
                    }).toList(),
                  ),
                ],
              ),
            ),
          ],

          // 自动发现的可对照实验样本对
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
                Text(
                  '自动发现的可对照实验样本对（${report.controlPairs.length}${report.truncatedPairs ? '+' : ''}）',
                  style: StyleLoomTheme.serifStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: c.ink,
                  ),
                ),
                if (report.truncatedPairs) ...[
                  const SizedBox(height: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: c.warnSoft,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      '候选实验样本对数量已达上限，当前仅展示前 ${report.controlPairs.length} 组高优先对照对；可缩小目录范围以查看其余样本。',
                      style: TextStyle(fontSize: 12, color: c.warn),
                    ),
                  ),
                ],
                const SizedBox(height: 10),
                if (report.controlPairs.isEmpty)
                  Text(
                    '当前批次未发现高度相似的可对照实验对，可选择同一时期的多次调参出图再次扫描。',
                    style: TextStyle(fontSize: 12.5, color: c.muted),
                  )
                else ...[
                  ...List.generate(report.controlPairs.length, (idx) {
                    final pair = report.controlPairs[idx];
                    final itemA = report.items[pair.indexA];
                    final itemB = report.items[pair.indexB];
                    final selected = _selectedPairIndex == idx;
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(14),
                        onTap: () => setState(() => _selectedPairIndex = idx),
                        child: Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: selected ? c.accentSoft : c.trough,
                            borderRadius: BorderRadius.circular(14),
                            border: selected
                                ? Border.all(
                                    color: c.accent.withValues(alpha: 0.45),
                                  )
                                : null,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Wrap(
                                spacing: 8,
                                runSpacing: 6,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 2.5,
                                    ),
                                    decoration: BoxDecoration(
                                      color: pair.isStrict
                                          ? c.celadonSoft
                                          : c.warnSoft,
                                      borderRadius: BorderRadius.circular(999),
                                    ),
                                    child: Text(
                                      pair.isStrict ? '严格单变量对照' : '参考对照',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w700,
                                        color: pair.isStrict
                                            ? c.celadon
                                            : c.warn,
                                      ),
                                    ),
                                  ),
                                  Text(
                                    '画师重合 ${(pair.artistOverlap * 100).toStringAsFixed(0)}%',
                                    style: StyleLoomTheme.monoStyle(
                                      fontSize: 11,
                                      color: c.muted,
                                    ),
                                  ),
                                  Text(
                                    '${itemA.fileName}  ↔  ${itemB.fileName}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w600,
                                      color: c.ink,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 5),
                              Text(
                                pair.diffSummary,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: c.muted,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                  }),

                  // 选中样本对深度对照详情
                  if (_selectedPairIndex != null &&
                      _selectedPairIndex! < report.controlPairs.length) ...[
                    const Divider(height: 24),
                    _buildPairDetail(
                      context,
                      c,
                      report,
                      report.controlPairs[_selectedPairIndex!],
                    ),
                  ],
                ],
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildPairDetail(
    BuildContext context,
    EditorialColors c,
    ArchaeologyReport report,
    ControlPair pair,
  ) {
    final itemA = report.items[pair.indexA];
    final itemB = report.items[pair.indexB];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '样本对详情对照',
          style: StyleLoomTheme.serifStyle(
            fontSize: 15,
            fontWeight: FontWeight.w700,
            color: c.ink,
          ),
        ),
        const SizedBox(height: 10),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: _ArchaeologyThumbCard(
                label: '样本 A',
                item: itemA,
                onImport: () => runActionWithFeedback(
                  context,
                  () => _importItemAsRecipe(itemA, stageIndex: pair.stageIndex),
                ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: _ArchaeologyThumbCard(
                label: '样本 B',
                item: itemB,
                onImport: () => runActionWithFeedback(
                  context,
                  () => _importItemAsRecipe(itemB, stageIndex: pair.stageIndex),
                ),
              ),
            ),
          ],
        ),
        if (pair.changedTerms.isNotEmpty || pair.paramDiffs.isNotEmpty) ...[
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: c.trough,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '精确变量差异',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: c.ink,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  pair.diffSummary,
                  style: StyleLoomTheme.monoStyle(
                    fontSize: 12,
                    height: 1.45,
                    color: c.ink,
                  ),
                ),
              ],
            ),
          ),
        ],
        if (pair.visualDelta != null) ...[
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: c.trough,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '6 维视觉变化 ΔDNA（A → B）',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: c.ink,
                  ),
                ),
                const SizedBox(height: 8),
                VisualDeltaBars(delta: pair.visualDelta!),
              ],
            ),
          ),
        ],
      ],
    );
  }
}

class _ArchaeologyThumbCard extends StatelessWidget {
  const _ArchaeologyThumbCard({
    required this.label,
    required this.item,
    required this.onImport,
  });

  final String label;
  final ArchaeologyItem item;
  final VoidCallback onImport;

  @override
  Widget build(BuildContext context) {
    final c = EditorialColors.of(context);
    final file = File(item.filePath);
    final isImg =
        !item.filePath.toLowerCase().endsWith('.json') && file.existsSync();
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: c.trough,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: Container(
              height: 150,
              color: c.museumBg,
              alignment: Alignment.center,
              child: isImg
                  ? Image.file(file, fit: BoxFit.contain)
                  : Icon(Icons.description_rounded, color: c.muted, size: 32),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            '$label · ${item.fileName}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w700,
              color: c.ink,
            ),
          ),
          if (item.visual != null && item.visual!.palette.isNotEmpty) ...[
            const SizedBox(height: 6),
            PaletteStripBar(palette: item.visual!.palette, height: 7),
          ],
          const SizedBox(height: 8),
          FilledButton.tonalIcon(
            onPressed: onImport,
            icon: const Icon(Icons.download_done_rounded, size: 14),
            label: Text(
              '导入$label为画册卡',
              style: const TextStyle(fontSize: 11.5),
            ),
          ),
        ],
      ),
    );
  }
}

class _StatChip extends StatelessWidget {
  const _StatChip(
    this.label,
    this.value, {
    this.accent = false,
    this.celadon = false,
  });

  final String label;
  final String value;
  final bool accent;
  final bool celadon;

  @override
  Widget build(BuildContext context) {
    final c = EditorialColors.of(context);
    final bg = accent
        ? c.accentSoft
        : (celadon ? c.celadonSoft : c.surface);
    final fg = accent ? c.accent : (celadon ? c.celadon : c.ink);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 8),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(12),
        boxShadow: (accent || celadon) ? null : c.cardShadow,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(label, style: TextStyle(fontSize: 11.5, color: c.muted)),
          const SizedBox(width: 7),
          Text(
            value,
            style: StyleLoomTheme.monoStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w700,
              color: fg,
            ),
          ),
        ],
      ),
    );
  }
}
