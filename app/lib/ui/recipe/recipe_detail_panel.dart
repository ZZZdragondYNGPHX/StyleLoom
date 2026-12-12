import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

import '../../models/core_models.dart';
import '../../models/lab_models.dart';
import '../../state/app_controller.dart';
import '../../theme/app_theme.dart';
import '../widgets/copy_helpers.dart';
import '../widgets/curtain_compare_stage.dart';
import '../widgets/prompt_capsule_editor.dart';
import '../widgets/visual_dna_widgets.dart';
import 'dynamic_schema_form.dart';

class RecipeDetailPanel extends StatefulWidget {
  const RecipeDetailPanel({
    super.key,
    required this.controller,
    required this.recipe,
    required this.onClose,
    this.isSpreadModal = false,
    this.onRegisterCloseGuard,
  });

  final AppController controller;
  final StyleRecipe recipe;
  final VoidCallback onClose;
  final bool isSpreadModal;
  final void Function(Future<bool> Function()? guard)? onRegisterCloseGuard;

  @override
  State<RecipeDetailPanel> createState() => _RecipeDetailPanelState();
}

class _RecipeDetailPanelState extends State<RecipeDetailPanel> {
  late TextEditingController _titleCtrl;
  late TextEditingController _sourceCtrl;
  late TextEditingController _notesCtrl;
  final TextEditingController _tagCtrl = TextEditingController();

  late String _schemaId;
  late List<PromptNode> _posNodes;
  late String _posRaw;
  late List<PromptNode> _negNodes;
  late String _negRaw;
  late Map<String, dynamic> _params;
  late List<String> _tags;
  late List<RecipeImageRef> _images;
  late bool _favorite;
  late int _rating;

  int _activeImageIdx = 0;
  int _activeTab = 0; // 0: 咒语编织, 1: 底模参数, 2: 溯源手记
  bool _abCompareMode = false;
  int _abLeftIdx = 0;
  int _abRightIdx = 1;
  double _curtainFraction = 0.5;
  bool _saving = false;

  // 2.0 实时体检、视觉 DNA 与血缘谱系
  LintReport? _lintReport;
  int _lintReportVersion = -1;
  bool _lintExpanded = false;
  int _lintRequest = 0;
  int _draftVersion = 0;
  bool _isDirty = false;
  bool _loadingRecipe = false;
  int _editorRevision = 0;
  VisualDna? _visualDna;
  RecipeLineageReport? _lineage;
  int _metaReq = 0;

  @override
  void initState() {
    super.initState();
    _titleCtrl = TextEditingController()..addListener(_onTextFieldEdited);
    _sourceCtrl = TextEditingController()..addListener(_onTextFieldEdited);
    _notesCtrl = TextEditingController()..addListener(_onTextFieldEdited);
    _loadFromRecipe(widget.recipe);
    widget.onRegisterCloseGuard?.call(
      () async => widget.recipe.id.isEmpty ? true : await _confirmLeaveIfDirty(),
    );
  }

  void _onTextFieldEdited() {
    if (_loadingRecipe) return;
    _draftVersion++;
    _isDirty = true;
  }

  @override
  void didUpdateWidget(covariant RecipeDetailPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.recipe, widget.recipe)) {
      _loadFromRecipe(widget.recipe);
    }
  }

  void _loadFromRecipe(StyleRecipe r) {
    _loadingRecipe = true;
    try {
      _titleCtrl.text = r.title;
      _sourceCtrl.text = r.sourceUrl;
      _notesCtrl.text = r.notes;
      _schemaId = r.schemaId;
      _posNodes = List.of(r.positiveNodes);
      _posRaw = r.positiveRaw;
      _negNodes = List.of(r.negativeNodes);
      _negRaw = r.negativeRaw;
      _params =
          widget.controller
              .schemaById(_schemaId)
              ?.recipeParams(r.params, fillDefaults: false) ??
          Map.of(r.params);
      _tags = List.of(r.tags);
      _images = List.of(r.images);
      _favorite = r.favorite;
      _rating = r.rating;
      _activeImageIdx = 0;
      _abCompareMode = false;
      _abLeftIdx = 0;
      _abRightIdx = _images.length > 1 ? 1 : 0;
      _curtainFraction = 0.5;
      _draftVersion++;
      _isDirty = false;
      _lintReport = null;
      _lintReportVersion = -1;
      _lintExpanded = false;
      _visualDna = null;
      _lineage = null;
    } finally {
      _loadingRecipe = false;
    }
    _refreshLint();
    _refreshVisualAndLineage(r.id);
  }

  StyleRecipe _buildDraftRecipe() => StyleRecipe(
    id: widget.recipe.id,
    title: _titleCtrl.text.trim().isEmpty
        ? '未命名画师串'
        : _titleCtrl.text.trim(),
    schemaId: _schemaId,
    positiveNodes: _posNodes,
    positiveRaw: _posRaw,
    negativeNodes: _negNodes,
    negativeRaw: _negRaw,
    params: _params,
    tags: _tags,
    sourceUrl: _sourceCtrl.text.trim(),
    notes: _notesCtrl.text.trim(),
    rating: _rating,
    favorite: _favorite,
    images: _images,
    createdAt: widget.recipe.createdAt,
  );

  Future<void> _refreshLint() async {
    final req = ++_lintRequest;
    final version = _draftVersion;
    if (mounted && _lintReport != null && _lintReportVersion != version) {
      setState(() {
        _lintReport = null;
        _lintReportVersion = -1;
      });
    }
    final hasContent = widget.recipe.id.isNotEmpty ||
        _posNodes.isNotEmpty ||
        _posRaw.trim().isNotEmpty ||
        _negNodes.isNotEmpty ||
        _negRaw.trim().isNotEmpty;
    if (!hasContent) {
      if (mounted && _lintReport != null) {
        setState(() {
          _lintReport = null;
          _lintReportVersion = -1;
        });
      }
      return;
    }
    try {
      final report =
          await widget.controller.client.lintRecipe(_buildDraftRecipe());
      if (!mounted || req != _lintRequest || version != _draftVersion) return;
      setState(() {
        _lintReport = report;
        _lintReportVersion = version;
      });
    } catch (_) {
      // Silently ignore in offline/mock test clients
    }
  }

  Future<void> _refreshVisualAndLineage(String recipeId) async {
    if (recipeId.isEmpty) return;
    final req = ++_metaReq;
    try {
      final dna =
          await widget.controller.client.getRecipeVisualFeatures(recipeId);
      final lin = await widget.controller.client.getRecipeLineage(recipeId);
      if (!mounted || req != _metaReq) return;
      setState(() {
        _visualDna = dna;
        _lineage = lin;
      });
    } catch (_) {
      // Silently ignore when cover absent or mock client
    }
  }

  Future<void> _applyAutoFix() async {
    final fixed = _lintReport?.suggestedFixedPositiveNodes;
    if (fixed == null || _lintReportVersion != _draftVersion) return;
    final version = _draftVersion;
    final fixedNodes = List<PromptNode>.of(fixed);
    final syntax =
        widget.controller.schemaById(_schemaId)?.defaultSyntax ??
            PromptSyntax.sdParens;
    final nextRaw =
        await widget.controller.client.nodesToRaw(fixedNodes, syntax);
    if (!mounted || _draftVersion != version) return;
    setState(() {
      _posNodes = fixedNodes;
      _posRaw = nextRaw;
      _lintReport = null;
      _lintReportVersion = -1;
      _draftVersion++;
      _editorRevision++;
      _isDirty = true;
    });
    await _refreshLint();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已应用安全体检修复（已停用重复/重叠词条）')),
    );
  }

  Future<void> _handleClose() async {
    if (!await _confirmLeaveIfDirty()) return;
    if (!mounted) return;
    widget.onClose();
  }

  Future<bool> _confirmLeaveIfDirty() async {
    if (!_isDirty) return true;
    final c = EditorialColors.of(context);
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: c.surface,
        title: const Text('有未保存的更改'),
        content: const Text('当前画师串存在未保存的编辑，前往其他页面前是否先保存？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'cancel'),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'discard'),
            child: const Text('放弃更改'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, 'save'),
            child: const Text('保存并前往'),
          ),
        ],
      ),
    );
    if (!mounted) return false;
    if (choice == 'save') {
      final saved = await _save();
      return saved && mounted;
    }
    return choice == 'discard';
  }

  @override
  void dispose() {
    widget.onRegisterCloseGuard?.call(null);
    _titleCtrl.dispose();
    _sourceCtrl.dispose();
    _notesCtrl.dispose();
    _tagCtrl.dispose();
    super.dispose();
  }

  void _switchSchema(String newSchemaId) {
    final schema = widget.controller.schemaById(newSchemaId);
    if (schema == null) return;
    final nextParams = schema.recipeParams(_params, keepUnknown: false);
    setState(() {
      _schemaId = newSchemaId;
      _params = nextParams;
      _draftVersion++;
      _isDirty = true;
    });
    _refreshLint();
  }

  Future<void> _pickAndAddImages() async {
    const group = XTypeGroup(
      label: '预览图',
      extensions: ['png', 'jpg', 'jpeg', 'webp'],
    );
    final files = await openFiles(acceptedTypeGroups: [group]);
    if (files.isEmpty) return;
    final added = <RecipeImageRef>[];
    for (final f in files) {
      final bytes = await f.readAsBytes();
      final asset = await widget.controller.client.importImageBytes(bytes);
      added.add(asset.toRecipeRef());
    }
    if (mounted) {
      setState(() {
        _images.addAll(added);
        _draftVersion++;
        _isDirty = true;
        if (_images.isNotEmpty) {
          _activeImageIdx = _images.length - 1;
          if (_images.length >= 2 && _abRightIdx == 0) {
            _abRightIdx = 1;
          }
        }
      });
    }
  }

  Future<bool> _save() async {
    if (_saving) return false;
    setState(() => _saving = true);
    try {
      final recipe = StyleRecipe(
        id: widget.recipe.id,
        title: _titleCtrl.text.trim().isEmpty
            ? '未命名画师串'
            : _titleCtrl.text.trim(),
        schemaId: _schemaId,
        positiveNodes: _posNodes,
        positiveRaw: _posRaw,
        negativeNodes: _negNodes,
        negativeRaw: _negRaw,
        params: _params,
        tags: _tags,
        sourceUrl: _sourceCtrl.text.trim(),
        notes: _notesCtrl.text.trim(),
        rating: _rating,
        favorite: _favorite,
        images: _images,
        createdAt: widget.recipe.createdAt,
      );
      await widget.controller.saveRecipe(recipe);
      if (mounted) {
        _isDirty = false;
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('已保存画师串预设')));
      }
      return true;
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('保存失败：$e')));
      }
      return false;
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _cloneToOtherModel() async {
    if (widget.recipe.id.isEmpty) {
      await _save();
    }
    if (!mounted) return;
    final c = EditorialColors.of(context);
    final schemas = widget.controller.schemas;
    final target = await showDialog<PlatformSchema>(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: c.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(22),
          side: BorderSide(color: c.hairline),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420, maxHeight: 460),
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '克隆为另一模型的独立卡片',
                  style: StyleLoomTheme.serifStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                    color: c.ink,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '选择目标底模并自动转写词条权重语法',
                  style: TextStyle(fontSize: 12, color: c.muted),
                ),
                const SizedBox(height: 12),
                Expanded(
                  child: ListView.separated(
                    itemCount: schemas.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 6),
                    itemBuilder: (_, idx) {
                      final s = schemas[idx];
                      return InkWell(
                        borderRadius: BorderRadius.circular(12),
                        onTap: () => Navigator.pop(ctx, s),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 10,
                          ),
                          decoration: BoxDecoration(
                            color: c.trough,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      s.modelName,
                                      style: TextStyle(
                                        fontWeight: FontWeight.w600,
                                        color: c.ink,
                                      ),
                                    ),
                                    Text(
                                      '${s.platform} · ${s.defaultSyntax.label}',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        color: c.muted,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              Icon(
                                Icons.arrow_forward_rounded,
                                size: 16,
                                color: c.accent,
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (target == null) return;
    if (widget.recipe.id.isNotEmpty && !await _confirmLeaveIfDirty()) return;
    if (!mounted) return;
    final curId = widget.controller.selectedRecipe?.id ?? widget.recipe.id;
    if (curId.isEmpty) return;
    await widget.controller.cloneRecipeToSchema(curId, target.id);
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已克隆为 ${target.modelName} 对比卡')),
      );
    }
  }

  Future<void> _confirmDelete() async {
    if (widget.recipe.id.isEmpty) {
      widget.onClose();
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除画师串卡片？'),
        content: Text('确定删除「${_titleCtrl.text}」？此操作可从最近备份恢复。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await widget.controller.deleteRecipe(widget.recipe.id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = EditorialColors.of(context);
    final schema = widget.controller.schemaById(_schemaId);
    final syntax = schema?.defaultSyntax ?? PromptSyntax.sdParens;

    return LayoutBuilder(
      builder: (context, constraints) {
        final useSideBySide =
            widget.isSpreadModal && constraints.maxWidth >= 780;
        if (useSideBySide) {
          return Material(
            color: c.surface,
            borderRadius: BorderRadius.circular(24),
            clipBehavior: Clip.antiAlias,
            child: Container(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(24),
                boxShadow: c.modalShadow,
                border: Border.all(color: c.hairline),
              ),
              clipBehavior: Clip.antiAlias,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    flex: 104,
                    child: _buildMuseumStage(context, schema, isCompact: false),
                  ),
                  Expanded(
                    flex: 100,
                    child: _buildRightWorkbench(context, schema, syntax),
                  ),
                ],
              ),
            ),
          );
        }

        // 移动端或窄窗体：纵向流式画册抽屉
        return Material(
          color: c.surface,
          child: Column(
            children: [
              _buildWorkbenchHeader(context, schema),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.only(bottom: 24),
                  children: [
                    SizedBox(
                      height: 310,
                      child: _buildMuseumStage(
                        context,
                        schema,
                        isCompact: true,
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                      child: _buildTabStrip(context),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
                      child: _buildActiveTabContent(context, schema, syntax),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildMuseumStage(
    BuildContext context,
    PlatformSchema? schema, {
    required bool isCompact,
  }) {
    final c = EditorialColors.of(context);
    final activeIdx = _images.isEmpty
        ? 0
        : _activeImageIdx.clamp(0, _images.length - 1);
    final activeImg = _images.isNotEmpty ? _images[activeIdx] : null;
    final leftIdx = _images.isEmpty ? 0 : _abLeftIdx.clamp(0, _images.length - 1);
    final rightIdx = _images.isEmpty
        ? 0
        : _abRightIdx.clamp(0, _images.length - 1);

    return Container(
      color: c.museumBg,
      padding: EdgeInsets.fromLTRB(
        isCompact ? 14 : 20,
        isCompact ? 12 : 18,
        isCompact ? 14 : 20,
        isCompact ? 12 : 16,
      ),
      child: Column(
        children: [
          // 舞台顶栏
          Row(
            children: [
              Expanded(
                child: Text(
                  activeImg == null
                      ? (schema?.modelName ?? '视觉画框舞台')
                      : '${activeImg.width}×${activeImg.height} · ${activeIdx + 1}/${_images.length}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: StyleLoomTheme.monoStyle(
                    fontSize: 12,
                    color: const Color(0xFFF3EFE7).withValues(alpha: 0.78),
                  ),
                ),
              ),
              if (_images.length >= 2)
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(999),
                    onTap: () =>
                        setState(() => _abCompareMode = !_abCompareMode),
                    child: Container(
                      height: 30,
                      padding: const EdgeInsets.symmetric(horizontal: 11),
                      decoration: BoxDecoration(
                        color: _abCompareMode
                            ? c.accent
                            : Colors.white.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            Icons.compare_rounded,
                            size: 14,
                            color: Color(0xFFFFFEFA),
                          ),
                          const SizedBox(width: 5),
                          Text(
                            _abCompareMode ? '退出拉帘' : 'A/B 拉帘对比',
                            style: const TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: Color(0xFFFFFEFA),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              InkWell(
                borderRadius: BorderRadius.circular(999),
                onTap: () => runActionWithFeedback(context, _pickAndAddImages),
                child: Container(
                  height: 30,
                  padding: const EdgeInsets.symmetric(horizontal: 11),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.add_photo_alternate_rounded,
                        size: 14,
                        color: Color(0xFFFFFEFA),
                      ),
                      SizedBox(width: 5),
                      Text(
                        '添图',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w500,
                          color: Color(0xFFFFFEFA),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (activeImg != null) ...[
                if (activeIdx != 0)
                  Padding(
                    padding: const EdgeInsets.only(left: 6),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(999),
                      onTap: () {
                        setState(() {
                          final item = _images.removeAt(activeIdx);
                          _images.insert(0, item);
                          _activeImageIdx = 0;
                          _draftVersion++;
                          _isDirty = true;
                        });
                      },
                      child: Container(
                        height: 30,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(999),
                        ),
                        alignment: Alignment.center,
                        child: const Text(
                          '设为封面',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: Color(0xFFFFFEFA),
                          ),
                        ),
                      ),
                    ),
                  ),
                const SizedBox(width: 4),
                IconButton(
                  tooltip: '移除当前图片',
                  visualDensity: VisualDensity.compact,
                  onPressed: () {
                    setState(() {
                      _images.removeAt(activeIdx);
                      _activeImageIdx = 0;
                      _abCompareMode = false;
                      _draftVersion++;
                      _isDirty = true;
                    });
                  },
                  icon: Icon(
                    Icons.delete_outline_rounded,
                    size: 17,
                    color: const Color(0xFFF3EFE7).withValues(alpha: 0.72),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 12),

          // 中央高清展台 / A-B 拉帘对比器
          Expanded(
            child: activeImg == null
                ? Center(
                    child: InkWell(
                      borderRadius: BorderRadius.circular(18),
                      onTap: () =>
                          runActionWithFeedback(context, _pickAndAddImages),
                      child: Container(
                        width: 260,
                        padding: const EdgeInsets.all(24),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(
                            color: Colors.white.withValues(alpha: 0.16),
                          ),
                          color: Colors.white.withValues(alpha: 0.04),
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.add_photo_alternate_outlined,
                              size: 36,
                              color: c.accent,
                            ),
                            const SizedBox(height: 10),
                            const Text(
                              '点击添加出图样张',
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                                color: Color(0xFFF3EFE7),
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              '添加 2 张以上即可体验左右拖动 A/B 拉帘对比',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 11.5,
                                color: const Color(
                                  0xFFF3EFE7,
                                ).withValues(alpha: 0.58),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  )
                : (_abCompareMode && _images.length >= 2)
                ? CurtainCompareStage(
                    leftFile: File(
                      widget.controller.client.resolveVaultPath(
                        _images[leftIdx].blobRelPath,
                      ),
                    ),
                    rightFile: File(
                      widget.controller.client.resolveVaultPath(
                        _images[rightIdx].blobRelPath,
                      ),
                    ),
                    leftLabel: 'A · 图 ${leftIdx + 1}',
                    rightLabel: 'B · 图 ${rightIdx + 1}',
                    fraction: _curtainFraction,
                    onFractionChanged: (v) =>
                        setState(() => _curtainFraction = v),
                  )
                : Center(
                    child: GestureDetector(
                      onTap: () {
                        showDialog<void>(
                          context: context,
                          builder: (_) => Dialog(
                            backgroundColor: c.museumBg,
                            child: InteractiveViewer(
                              child: Image.file(
                                File(
                                  widget.controller.client.resolveVaultPath(
                                    activeImg.blobRelPath,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(14),
                        child: Image.file(
                          File(
                            widget.controller.client.resolveVaultPath(
                              activeImg.blobRelPath,
                            ),
                          ),
                          fit: BoxFit.contain,
                        ),
                      ),
                    ),
                  ),
          ),

          // A/B 拉帘变体选择器
          if (_abCompareMode && _images.length >= 2)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  _StageVariantDropdown(
                    prefix: '左图 A',
                    value: leftIdx,
                    count: _images.length,
                    onChanged: (v) => setState(() => _abLeftIdx = v),
                  ),
                  const SizedBox(width: 10),
                  const Icon(
                    Icons.compare_arrows_rounded,
                    size: 16,
                    color: Color(0x99F3EFE7),
                  ),
                  const SizedBox(width: 10),
                  _StageVariantDropdown(
                    prefix: '右图 B',
                    value: rightIdx,
                    count: _images.length,
                    onChanged: (v) => setState(() => _abRightIdx = v),
                  ),
                ],
              ),
            ),

          // 底部胶片缩略切换条
          if (_images.length > 1)
            Container(
              height: 52,
              margin: const EdgeInsets.only(top: 12),
              padding: const EdgeInsets.only(top: 10),
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(color: Colors.white.withValues(alpha: 0.10)),
                ),
              ),
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: _images.length,
                separatorBuilder: (_, _) => const SizedBox(width: 8),
                itemBuilder: (_, idx) {
                  final img = _images[idx];
                  final active = idx == activeIdx;
                  return InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: () => setState(() {
                      _activeImageIdx = idx;
                      _abCompareMode = false;
                    }),
                    child: Container(
                      padding: const EdgeInsets.fromLTRB(4, 4, 10, 4),
                      decoration: BoxDecoration(
                        color: active
                            ? Colors.white.withValues(alpha: 0.16)
                            : Colors.white.withValues(alpha: 0.06),
                        borderRadius: BorderRadius.circular(10),
                        border: active
                            ? Border.all(color: c.accent, width: 1.5)
                            : null,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          ClipRRect(
                            borderRadius: BorderRadius.circular(6),
                            child: SizedBox(
                              width: 32,
                              height: 32,
                              child: Image.file(
                                File(
                                  widget.controller.client.resolveVaultPath(
                                    img.thumbRelPath,
                                  ),
                                ),
                                fit: BoxFit.cover,
                              ),
                            ),
                          ),
                          const SizedBox(width: 7),
                          Text(
                            idx == 0 ? '封面' : '图 ${idx + 1}',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: active
                                  ? const Color(0xFFFFFEFA)
                                  : const Color(0xBFF3EFE7),
                              fontWeight: active
                                  ? FontWeight.w600
                                  : FontWeight.w400,
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildRightWorkbench(
    BuildContext context,
    PlatformSchema? schema,
    PromptSyntax syntax,
  ) {
    return Column(
      children: [
        _buildWorkbenchHeader(context, schema),
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 10, 24, 0),
          child: _buildTabStrip(context),
        ),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(24, 18, 24, 28),
            children: [_buildActiveTabContent(context, schema, syntax)],
          ),
        ),
      ],
    );
  }

  Widget _buildWorkbenchHeader(BuildContext context, PlatformSchema? schema) {
    final c = EditorialColors.of(context);
    final isNew = widget.recipe.id.isEmpty;

    return Container(
      padding: EdgeInsets.fromLTRB(
        widget.isSpreadModal ? 22 : 16,
        16,
        14,
        12,
      ),
      decoration: BoxDecoration(
        color: c.surface,
        border: Border(bottom: BorderSide(color: c.hairline)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  isNew ? '新建画师串预设' : '画师串预设详情',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: StyleLoomTheme.serifStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                    color: c.ink,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '${schema?.displayLabel ?? _schemaId}${_titleCtrl.text.trim().isEmpty ? "" : " · ${_titleCtrl.text.trim()}"}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: c.muted),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: _favorite ? '取消收藏' : '收藏',
            visualDensity: VisualDensity.compact,
            icon: Icon(
              _favorite ? Icons.star_rounded : Icons.star_border_rounded,
              color: _favorite ? c.accent : c.muted,
            ),
            onPressed: () => setState(() {
              _favorite = !_favorite;
              _draftVersion++;
              _isDirty = true;
            }),
          ),
          if (!isNew)
            IconButton(
              tooltip: '克隆到其他模型',
              visualDensity: VisualDensity.compact,
              icon: Icon(Icons.copy_all_rounded, size: 19, color: c.muted),
              onPressed: () =>
                  runActionWithFeedback(context, _cloneToOtherModel),
            ),
          IconButton(
            tooltip: '删除',
            visualDensity: VisualDensity.compact,
            icon: Icon(Icons.delete_outline_rounded, size: 19, color: c.muted),
            onPressed: () => runActionWithFeedback(context, _confirmDelete),
          ),
          const SizedBox(width: 4),
          FilledButton.icon(
            onPressed: _saving ? null : _save,
            icon: const Icon(Icons.check_rounded, size: 16),
            label: Text(_saving ? '保存中…' : '保存'),
          ),
          const SizedBox(width: 4),
          IconButton(
            tooltip: '关闭面板',
            visualDensity: VisualDensity.compact,
            icon: Icon(Icons.close_rounded, color: c.muted),
            onPressed: _handleClose,
          ),
        ],
      ),
    );
  }

  Widget _buildTabStrip(BuildContext context) {
    final c = EditorialColors.of(context);
    const tabs = [
      (0, '01', '咒语编织'),
      (1, '02', '底模参数'),
      (2, '03', '溯源手记'),
    ];
    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: c.hairline)),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: tabs.map((t) {
            final active = _activeTab == t.$1;
            return Padding(
              padding: const EdgeInsets.only(right: 22),
              child: InkWell(
                onTap: () => setState(() => _activeTab = t.$1),
                child: Container(
                  padding: const EdgeInsets.only(bottom: 10, top: 4),
                  decoration: BoxDecoration(
                    border: Border(
                      bottom: BorderSide(
                        color: active ? c.accent : Colors.transparent,
                        width: 2,
                      ),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        t.$2,
                        style: StyleLoomTheme.serifStyle(
                          fontSize: 11,
                          color: active ? c.accent : c.muted,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        t.$3,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight:
                              active ? FontWeight.w700 : FontWeight.w500,
                          color: active ? c.ink : c.muted,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          }).toList(),
        ),
      ),
    );
  }

  Widget _buildActiveTabContent(
    BuildContext context,
    PlatformSchema? schema,
    PromptSyntax syntax,
  ) {
    final c = EditorialColors.of(context);
    switch (_activeTab) {
      case 0:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: _titleCtrl,
              decoration: const InputDecoration(
                labelText: '画师串预设名称',
                hintText: '例如：厚涂冷光赛博串 / Ask 混搭风',
              ),
            ),
            if (_lintReport != null) ...[
              const SizedBox(height: 12),
              _LintHealthBar(
                report: _lintReport!,
                expanded: _lintExpanded,
                onToggle: () => setState(() => _lintExpanded = !_lintExpanded),
                onAutoFix: _lintReport!.suggestedFixedPositiveNodes == null
                    ? null
                    : () => runActionWithFeedback(context, _applyAutoFix),
              ),
            ],
            const SizedBox(height: 16),
            PromptCapsuleEditor(
              key: ValueKey(
                '${widget.recipe.id}_${widget.recipe.updatedAt}_positive_$_editorRevision',
              ),
              label: '正面提示词',
              client: widget.controller.client,
              nodes: _posNodes,
              rawText: _posRaw,
              modelSyntax: syntax,
              availableSnippets: widget.controller.snippets,
              onChanged: (nodes, raw) {
                setState(() {
                  _posNodes = nodes;
                  _posRaw = raw;
                  _draftVersion++;
                  _isDirty = true;
                });
                _refreshLint();
              },
            ),
            const SizedBox(height: 18),
            PromptCapsuleEditor(
              key: ValueKey(
                '${widget.recipe.id}_${widget.recipe.updatedAt}_negative',
              ),
              label: '负面提示词',
              client: widget.controller.client,
              nodes: _negNodes,
              rawText: _negRaw,
              modelSyntax: syntax,
              availableSnippets: widget.controller.snippets,
              onChanged: (nodes, raw) {
                setState(() {
                  _negNodes = nodes;
                  _negRaw = raw;
                  _draftVersion++;
                  _isDirty = true;
                });
                _refreshLint();
              },
            ),
          ],
        );
      case 1:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: c.trough,
                borderRadius: BorderRadius.circular(14),
              ),
              child: DropdownButtonFormField<String>(
                key: ValueKey(_schemaId),
                initialValue: _schemaId,
                isExpanded: true,
                decoration: InputDecoration(
                  filled: true,
                  fillColor: c.surface,
                  labelText: '生图平台与底模（决定参数控件）',
                ),
                items: [
                  if (!widget.controller.schemas.any((s) => s.id == _schemaId))
                    DropdownMenuItem(
                      value: _schemaId,
                      child: Text('模板不可用：$_schemaId'),
                    ),
                  ...widget.controller.schemas.map(
                    (s) => DropdownMenuItem(
                      value: s.id,
                      child: Text(
                        '${s.platform} · ${s.modelName}',
                        style: const TextStyle(fontSize: 13),
                      ),
                    ),
                  ),
                ],
                onChanged: (v) {
                  if (v != null) _switchSchema(v);
                },
              ),
            ),
            const SizedBox(height: 14),
            if (schema != null)
              DynamicSchemaForm(
                key: ValueKey((widget.recipe.id, widget.recipe.updatedAt, _schemaId)),
                schema: schema,
                values: _params,
                samplingOptions: widget.controller.samplingOptions,
                onAddSamplingOption: widget.controller.rememberSamplingOption,
                onChanged: (next) {
                  setState(() {
                    _params = next;
                    _draftVersion++;
                    _isDirty = true;
                  });
                  _refreshLint();
                },
              ),
          ],
        );
      default:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: c.trough,
                borderRadius: BorderRadius.circular(14),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '画风标签',
                    style: StyleLoomTheme.serifStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: c.ink,
                    ),
                  ),
                  const SizedBox(height: 10),
                  if (_tags.isNotEmpty) ...[
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: _tags
                          .map(
                            (t) => InputChip(
                              backgroundColor: c.surface,
                              label: Text('#$t'),
                              onDeleted: () => setState(() {
                                _tags.remove(t);
                                _draftVersion++;
                                _isDirty = true;
                              }),
                            ),
                          )
                          .toList(),
                    ),
                    const SizedBox(height: 10),
                  ],
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _tagCtrl,
                          decoration: InputDecoration(
                            filled: true,
                            fillColor: c.surface,
                            hintText: '添加画风标签（如 厚涂、赛璐璐、平涂）…',
                          ),
                          onSubmitted: (v) {
                            final clean = v.trim();
                            if (clean.isNotEmpty && !_tags.contains(clean)) {
                              setState(() {
                                _tags.add(clean);
                                _draftVersion++;
                                _isDirty = true;
                              });
                            }
                            _tagCtrl.clear();
                          },
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton.tonal(
                        onPressed: () {
                          final clean = _tagCtrl.text.trim();
                          if (clean.isNotEmpty && !_tags.contains(clean)) {
                            setState(() {
                              _tags.add(clean);
                              _draftVersion++;
                              _isDirty = true;
                            });
                          }
                          _tagCtrl.clear();
                        },
                        child: const Text('添加'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            TextField(
              controller: _sourceCtrl,
              decoration: const InputDecoration(labelText: '来源链接 / 贴主'),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _notesCtrl,
              maxLines: 4,
              minLines: 3,
              decoration: const InputDecoration(labelText: '调参手记'),
            ),
            if (widget.recipe.id.isNotEmpty) ...[
              const SizedBox(height: 16),
              _VisualDnaCard(
                dna: _visualDna,
                onFindInverse: _visualDna == null
                    ? null
                    : () async {
                        if (!await _confirmLeaveIfDirty() || !mounted) return;
                        final target =
                            widget.controller.selectedRecipe ?? widget.recipe;
                        await widget.controller.runInverseArtistSearch(target);
                      },
                onSendToLoom: () async {
                  if (!await _confirmLeaveIfDirty() || !mounted) return;
                  widget.controller
                      .openLoomWithRecipe(widget.recipe.id, tab: 2);
                },
              ),
              const SizedBox(height: 14),
              _RecipeLineageCard(
                lineage: _lineage,
                onOpenRecipe: (id) async {
                  if (!await _confirmLeaveIfDirty() || !mounted) return;
                  await widget.controller.openRecipeById(id);
                },
              ),
              const SizedBox(height: 14),
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: c.accentSoft,
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '跨底模并排实验',
                            style: TextStyle(
                              fontWeight: FontWeight.w700,
                              color: c.accent,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '克隆当前画师串到其他底模并自动转写权重语法',
                            style: TextStyle(fontSize: 12, color: c.muted),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),
                    FilledButton.icon(
                      onPressed: () =>
                          runActionWithFeedback(context, _cloneToOtherModel),
                      icon: const Icon(Icons.copy_all_rounded, size: 15),
                      label: const Text('克隆转写'),
                    ),
                  ],
                ),
              ),
            ],
          ],
        );
    }
  }
}

class _StageVariantDropdown extends StatelessWidget {
  const _StageVariantDropdown({
    required this.prefix,
    required this.value,
    required this.count,
    required this.onChanged,
  });

  final String prefix;
  final int value;
  final int count;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(999),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<int>(
          value: value,
          isDense: true,
          dropdownColor: const Color(0xFF1F1C19),
          style: const TextStyle(fontSize: 12, color: Color(0xFFFFFEFA)),
          items: List.generate(
            count,
            (i) => DropdownMenuItem(
              value: i,
              child: Text('$prefix · ${i == 0 ? "封面" : "图 ${i + 1}"}'),
            ),
          ),
          onChanged: (v) {
            if (v != null) onChanged(v);
          },
        ),
      ),
    );
  }
}

class _LintHealthBar extends StatelessWidget {
  const _LintHealthBar({
    required this.report,
    required this.expanded,
    required this.onToggle,
    this.onAutoFix,
  });

  final LintReport report;
  final bool expanded;
  final VoidCallback onToggle;
  final VoidCallback? onAutoFix;

  @override
  Widget build(BuildContext context) {
    final c = EditorialColors.of(context);
    final issueCount = report.diagnostics.length;
    final clean = issueCount == 0;
    final bg = clean
        ? c.celadonSoft
        : (report.hasErrors ? c.accentSoft : c.warnSoft);
    final fg = clean ? c.celadon : (report.hasErrors ? c.accent : c.warn);

    final summary = clean
        ? '${report.artistCount} 位画师 · 有效集中度 ${report.effectiveArtistCount.toStringAsFixed(2)} · 体检通过'
        : '${report.artistCount} 位画师 · 有效集中度 ${report.effectiveArtistCount.toStringAsFixed(2)} · 发现 $issueCount 项提醒';

    return Container(
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: onToggle,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              child: Row(
                children: [
                  Icon(
                    clean
                        ? Icons.verified_outlined
                        : Icons.health_and_safety_outlined,
                    size: 16,
                    color: fg,
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      summary,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: fg,
                      ),
                    ),
                  ),
                  if (onAutoFix != null && !expanded)
                    Padding(
                      padding: const EdgeInsets.only(right: 4),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(999),
                        onTap: onAutoFix,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: c.surface,
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            '一键安全修复',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              color: c.accent,
                            ),
                          ),
                        ),
                      ),
                    ),
                  Icon(
                    expanded
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 17,
                    color: fg,
                  ),
                ],
              ),
            ),
          ),
          if (expanded) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (clean)
                    Text(
                      '画师权重分布均衡，无重复、冲突或内置质量词重叠问题。',
                      style: TextStyle(fontSize: 12, color: c.muted),
                    )
                  else
                    ...report.diagnostics.map((d) {
                      final dColor = d.severity == 'error'
                          ? c.accent
                          : (d.severity == 'warning' ? c.warn : c.celadon);
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 7),
                        child: Container(
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: c.surface,
                            borderRadius: BorderRadius.circular(11),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Icon(
                                    d.severity == 'error'
                                        ? Icons.error_outline_rounded
                                        : Icons.warning_amber_rounded,
                                    size: 14,
                                    color: dColor,
                                  ),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      d.title,
                                      style: TextStyle(
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w700,
                                        color: dColor,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 4),
                              Text(
                                d.message,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: c.ink,
                                  height: 1.4,
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    }),
                  if (onAutoFix != null) ...[
                    const SizedBox(height: 4),
                    Align(
                      alignment: Alignment.centerRight,
                      child: FilledButton.icon(
                        onPressed: onAutoFix,
                        icon: const Icon(Icons.auto_fix_high_rounded, size: 15),
                        label: const Text('一键安全修复'),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _VisualDnaCard extends StatelessWidget {
  const _VisualDnaCard({
    required this.dna,
    required this.onFindInverse,
    required this.onSendToLoom,
  });

  final VisualDna? dna;
  final VoidCallback? onFindInverse;
  final VoidCallback onSendToLoom;

  @override
  Widget build(BuildContext context) {
    final c = EditorialColors.of(context);
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: c.trough,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '视觉画风 DNA',
            style: StyleLoomTheme.serifStyle(
              fontSize: 14.5,
              fontWeight: FontWeight.w700,
              color: c.ink,
            ),
          ),
          const SizedBox(height: 8),
          if (dna == null)
            Text(
              '添加封面样张并保存后，将自动提取 5 色主色谱与 6 维视觉雷达。',
              style: TextStyle(fontSize: 12, color: c.muted),
            )
          else ...[
            PaletteStripBar(
              palette: dna!.palette,
              height: 12,
              showLabels: true,
            ),
            const SizedBox(height: 12),
            Center(
              child: VisualDnaRadarChart(radar: dna!.radar, size: 184),
            ),
          ],
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (onFindInverse != null)
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(backgroundColor: c.surface),
                  onPressed: onFindInverse,
                  icon: const Icon(Icons.shuffle_rounded, size: 15),
                  label: const Text('找平替画师串'),
                ),
              FilledButton.tonalIcon(
                onPressed: onSendToLoom,
                icon: const Icon(Icons.science_rounded, size: 15),
                label: const Text('送入织机拆解'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _RecipeLineageCard extends StatelessWidget {
  const _RecipeLineageCard({
    required this.lineage,
    required this.onOpenRecipe,
  });

  final RecipeLineageReport? lineage;
  final ValueChanged<String> onOpenRecipe;

  String _opLabel(String op) => switch (op) {
    'blend' => '画风炼金',
    'ablation' => '消融实验',
    'sweep' => '参数扫描',
    'archaeology' => '原图考古',
    'manual_fork' => '对照织入',
    _ => op,
  };

  @override
  Widget build(BuildContext context) {
    final c = EditorialColors.of(context);
    final report = lineage;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: c.trough,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '血缘溯源',
            style: StyleLoomTheme.serifStyle(
              fontSize: 14.5,
              fontWeight: FontWeight.w700,
              color: c.ink,
            ),
          ),
          const SizedBox(height: 8),
          if (report == null || report.isEmpty)
            Text(
              '当前卡片暂无派生父卡或子卡记录；通过「织机」炼金、消融或对照织入保存的新卡将自动记录血缘。',
              style: TextStyle(fontSize: 12, color: c.muted, height: 1.4),
            )
          else ...[
            if (report.parents.isNotEmpty) ...[
              Text(
                '派生自（父卡）',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: c.muted,
                ),
              ),
              const SizedBox(height: 6),
              ...report.parents.map((link) => _buildLinkTile(context, c, link)),
            ],
            if (report.children.isNotEmpty) ...[
              if (report.parents.isNotEmpty) const SizedBox(height: 8),
              Text(
                '派生出（子卡）',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: c.muted,
                ),
              ),
              const SizedBox(height: 6),
              ...report.children
                  .map((link) => _buildLinkTile(context, c, link)),
            ],
          ],
        ],
      ),
    );
  }

  Widget _buildLinkTile(
    BuildContext context,
    EditorialColors c,
    LineageLink link,
  ) {
    final ratioStr = link.ratio == null
        ? ''
        : ' · ${(link.ratio! * 100).round()}%';
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: link.deleted ? null : () => onOpenRecipe(link.recipeId),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: c.surface,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: c.celadonSoft,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  '${_opLabel(link.operation)}$ratioStr',
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: c.celadon,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  link.title.isEmpty ? '未命名画师串' : link.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: link.deleted ? c.muted : c.ink,
                  ),
                ),
              ),
              if (!link.deleted)
                Icon(Icons.chevron_right_rounded, size: 16, color: c.muted),
            ],
          ),
        ),
      ),
    );
  }
}
