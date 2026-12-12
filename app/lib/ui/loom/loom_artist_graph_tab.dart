import 'package:material_ui/material_ui.dart';

import '../../models/lab_models.dart';
import '../../state/app_controller.dart';
import '../../theme/app_theme.dart';

class LoomArtistGraphTab extends StatefulWidget {
  const LoomArtistGraphTab({
    super.key,
    required this.controller,
    required this.isDesktop,
  });

  final AppController controller;
  final bool isDesktop;

  @override
  State<LoomArtistGraphTab> createState() => _LoomArtistGraphTabState();
}

class _LoomArtistGraphTabState extends State<LoomArtistGraphTab> {
  final TextEditingController _queryCtrl = TextEditingController();
  String? _platform;
  String? _schemaId;

  List<ArtistNodeSummary> _artists = const [];
  ArtistDetailReport? _selectedDetail;
  String? _selectedKey;
  bool _loading = false;
  bool _detailLoading = false;
  String? _error;
  int _listReq = 0;
  int _detailReq = 0;

  @override
  void initState() {
    super.initState();
    _loadGraph();
  }

  @override
  void dispose() {
    _queryCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadGraph() async {
    final req = ++_listReq;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await widget.controller.client.listArtistGraph(
        platform: _platform,
        schemaId: _schemaId,
        query: _queryCtrl.text.trim().isEmpty ? null : _queryCtrl.text.trim(),
        limit: 120,
      );
      if (!mounted || req != _listReq) return;
      setState(() {
        _artists = list;
        if (list.isEmpty) {
          _selectedKey = null;
          _selectedDetail = null;
        } else if (_selectedKey == null ||
            !list.any((a) => a.artistKey == _selectedKey)) {
          _selectedKey = list.first.artistKey;
        }
      });
      if (_selectedKey != null) {
        await _loadDetail(_selectedKey!);
      }
    } catch (e) {
      if (!mounted || req != _listReq) return;
      setState(() => _error = e.toString());
    } finally {
      if (mounted && req == _listReq) setState(() => _loading = false);
    }
  }

  Future<void> _loadDetail(String artistKey) async {
    final req = ++_detailReq;
    setState(() {
      _selectedKey = artistKey;
      _detailLoading = true;
    });
    try {
      final detail = await widget.controller.client.artistNeighbors(
        artistKey: artistKey,
        platform: _platform,
        schemaId: _schemaId,
        limit: 30,
      );
      if (!mounted || req != _detailReq) return;
      setState(() => _selectedDetail = detail);
    } catch (_) {
      if (!mounted || req != _detailReq) return;
      setState(() => _selectedDetail = null);
    } finally {
      if (mounted && req == _detailReq) setState(() => _detailLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = EditorialColors.of(context);
    final platforms = widget.controller.allPlatforms;
    final subSchemas = _platform == null
        ? const []
        : widget.controller.schemas
            .where((s) => s.platform == _platform)
            .toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 搜索与平台/底模筛选条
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
              Wrap(
                spacing: 10,
                runSpacing: 10,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  SizedBox(
                    width: widget.isDesktop ? 280 : double.infinity,
                    child: TextField(
                      controller: _queryCtrl,
                      decoration: InputDecoration(
                        prefixIcon: const Icon(Icons.search_rounded, size: 17),
                        hintText: '搜索画师名（含积木展开）…',
                        suffixIcon: _queryCtrl.text.isNotEmpty
                            ? IconButton(
                                icon: const Icon(Icons.clear_rounded, size: 16),
                                onPressed: () {
                                  _queryCtrl.clear();
                                  _loadGraph();
                                },
                              )
                            : null,
                      ),
                      onChanged: (_) => _loadGraph(),
                    ),
                  ),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        _GraphFilterPill(
                          label: '全平台',
                          selected: _platform == null,
                          onTap: () {
                            setState(() {
                              _platform = null;
                              _schemaId = null;
                            });
                            _loadGraph();
                          },
                        ),
                        ...platforms.map(
                          (p) => _GraphFilterPill(
                            label: p,
                            selected: _platform == p,
                            onTap: () {
                              setState(() {
                                _platform = p;
                                _schemaId = null;
                              });
                              _loadGraph();
                            },
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              if (subSchemas.length > 1) ...[
                const SizedBox(height: 8),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      _GraphFilterPill(
                        label: '$_platform · 全部底模',
                        selected: _schemaId == null,
                        onTap: () {
                          setState(() => _schemaId = null);
                          _loadGraph();
                        },
                      ),
                      ...subSchemas.map(
                        (s) => _GraphFilterPill(
                          label: s.modelName,
                          selected: _schemaId == s.id,
                          onTap: () {
                            setState(() => _schemaId = s.id);
                            _loadGraph();
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 16),

        if (_loading && _artists.isEmpty)
          Padding(
            padding: const EdgeInsets.all(28),
            child: Center(child: CircularProgressIndicator(color: c.accent)),
          )
        else if (_error != null)
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: c.accentSoft,
              borderRadius: BorderRadius.circular(14),
            ),
            child: Text(_error!, style: TextStyle(color: c.accent)),
          )
        else if (_artists.isEmpty)
          Container(
            padding: const EdgeInsets.all(28),
            decoration: BoxDecoration(
              color: c.surface,
              borderRadius: BorderRadius.circular(20),
              boxShadow: c.cardShadow,
            ),
            child: Column(
              children: [
                Icon(Icons.hub_outlined, size: 34, color: c.muted),
                const SizedBox(height: 10),
                Text(
                  '尚未索引到画师词条',
                  style: StyleLoomTheme.serifStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: c.ink,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  '在画师串中使用 artist:xxx 或 @xxx 写法后，这里会自动统计全库画师频次、权重分布与黄金搭档。',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12.5, color: c.muted, height: 1.5),
                ),
              ],
            ),
          )
        else if (widget.isDesktop)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(flex: 11, child: _buildArtistList(context, c)),
              const SizedBox(width: 18),
              Expanded(flex: 12, child: _buildDetailPane(context, c)),
            ],
          )
        else
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildArtistList(context, c),
              const SizedBox(height: 16),
              _buildDetailPane(context, c),
            ],
          ),
      ],
    );
  }

  Widget _buildArtistList(BuildContext context, EditorialColors c) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(18),
        boxShadow: c.cardShadow,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '本地画师排行（共 ${_artists.length} 位）',
            style: StyleLoomTheme.serifStyle(
              fontSize: 15.5,
              fontWeight: FontWeight.w700,
              color: c.ink,
            ),
          ),
          const SizedBox(height: 12),
          ..._artists.map((a) {
            final selected = a.artistKey == _selectedKey;
            return Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: InkWell(
                borderRadius: BorderRadius.circular(14),
                onTap: () => _loadDetail(a.artistKey),
                child: Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: selected ? c.accentSoft : c.trough,
                    borderRadius: BorderRadius.circular(14),
                    border: selected
                        ? Border.all(color: c.accent.withValues(alpha: 0.45))
                        : null,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              a.displayName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w700,
                                color: selected ? c.accent : c.ink,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: c.surface,
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Text(
                              '${a.recipeCount} 张卡',
                              style: StyleLoomTheme.monoStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: c.ink,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 5),
                      Text(
                        '均权 ${a.avgWeight.toStringAsFixed(2)}  ·  区间 [${a.minWeight.toStringAsFixed(2)} ~ ${a.maxWeight.toStringAsFixed(2)}]',
                        style: StyleLoomTheme.monoStyle(
                          fontSize: 11,
                          color: c.muted,
                        ),
                      ),
                      if (a.topPartners.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          children: a.topPartners
                              .map(
                                (p) => Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 7,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: c.celadonSoft,
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                  child: Text(
                                    '搭档 · $p',
                                    style: TextStyle(
                                      fontSize: 10.5,
                                      color: c.celadon,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              )
                              .toList(),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            );
          }),
        ],
      ),
    );
  }

  Widget _buildDetailPane(BuildContext context, EditorialColors c) {
    final detail = _selectedDetail;
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(18),
        boxShadow: c.cardShadow,
      ),
      child: _detailLoading
          ? Padding(
              padding: const EdgeInsets.all(24),
              child: Center(child: CircularProgressIndicator(color: c.accent)),
            )
          : detail == null
              ? Text(
                  '点击左侧任意画师，查看黄金搭档与关联画师串卡片。',
                  style: TextStyle(fontSize: 13, color: c.muted),
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                detail.artist.displayName,
                                style: StyleLoomTheme.serifStyle(
                                  fontSize: 19,
                                  fontWeight: FontWeight.w700,
                                  color: c.ink,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '出现 ${detail.artist.recipeCount} 次 · 均权 ${detail.artist.avgWeight.toStringAsFixed(2)} · 范围 ${detail.artist.minWeight.toStringAsFixed(2)}~${detail.artist.maxWeight.toStringAsFixed(2)}',
                                style: StyleLoomTheme.monoStyle(
                                  fontSize: 11.5,
                                  color: c.muted,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const Divider(height: 22),
                    Text(
                      '贝叶斯 Lift 黄金搭档（${detail.partners.length}）',
                      style: StyleLoomTheme.serifStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                        color: c.ink,
                      ),
                    ),
                    const SizedBox(height: 8),
                    if (detail.partners.isEmpty)
                      Text(
                        '该画师目前尚未与其他画师共现。',
                        style: TextStyle(fontSize: 12.5, color: c.muted),
                      )
                    else
                      ...detail.partners.map((p) {
                        return Padding(
                          padding: const EdgeInsets.only(bottom: 7),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(12),
                            onTap: () => _loadDetail(p.artistKey),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 9,
                              ),
                              decoration: BoxDecoration(
                                color: c.trough,
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          p.displayName,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 13,
                                            fontWeight: FontWeight.w600,
                                            color: c.ink,
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          '共现 ${p.coCount} · 均权 ${p.avgWeight.toStringAsFixed(2)}',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: StyleLoomTheme.monoStyle(
                                            fontSize: 11,
                                            color: c.muted,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 2,
                                    ),
                                    decoration: BoxDecoration(
                                      color: c.celadonSoft,
                                      borderRadius: BorderRadius.circular(999),
                                    ),
                                    child: Text(
                                      'Lift ${p.lift.toStringAsFixed(2)}×',
                                      style: StyleLoomTheme.monoStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w700,
                                        color: c.celadon,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      }),
                    const Divider(height: 22),
                    Text(
                      '包含该画师的画册卡片（${detail.recipes.length}）',
                      style: StyleLoomTheme.serifStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                        color: c.ink,
                      ),
                    ),
                    const SizedBox(height: 8),
                    ...detail.recipes.map((r) {
                      final schemaLabel = widget.controller
                              .schemaById(r.schemaId)
                              ?.modelName ??
                          r.schemaId;
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 7),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 9,
                          ),
                          decoration: BoxDecoration(
                            color: c.trough,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: InkWell(
                                  onTap: () => widget.controller
                                      .openRecipeById(r.recipeId),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        r.title.isEmpty ? '未命名画师串' : r.title,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.w600,
                                          color: c.ink,
                                        ),
                                      ),
                                      Text(
                                        schemaLabel,
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: c.muted,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              TextButton(
                                onPressed: () => widget.controller
                                    .addRecipeToLoom(r.recipeId),
                                child: const Text('加入织机'),
                              ),
                              IconButton(
                                tooltip: '查看详情',
                                visualDensity: VisualDensity.compact,
                                onPressed: () => widget.controller
                                    .openRecipeById(r.recipeId),
                                icon: Icon(
                                  Icons.open_in_new_rounded,
                                  size: 16,
                                  color: c.muted,
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    }),
                  ],
                ),
    );
  }
}

class _GraphFilterPill extends StatelessWidget {
  const _GraphFilterPill({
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
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
          decoration: BoxDecoration(
            color: selected ? c.accent : c.trough,
            borderRadius: BorderRadius.circular(999),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              color: selected ? const Color(0xFFFFFEFA) : c.ink,
            ),
          ),
        ),
      ),
    );
  }
}
