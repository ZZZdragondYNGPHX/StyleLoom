import 'package:material_ui/material_ui.dart';

import '../../models/core_models.dart';
import '../../state/app_controller.dart';
import '../../theme/app_theme.dart';
import 'loom_alchemy_tab.dart';
import 'loom_archaeology_tab.dart';
import 'loom_artist_graph_tab.dart';
import 'loom_diff_tab.dart';
import 'loom_sweep_tab.dart';

class LoomLabPage extends StatefulWidget {
  const LoomLabPage({
    super.key,
    required this.controller,
    required this.isDesktop,
  });

  final AppController controller;
  final bool isDesktop;

  @override
  State<LoomLabPage> createState() => _LoomLabPageState();
}

class _LoomLabPageState extends State<LoomLabPage> {
  static const _tabs = [
    (0, Icons.auto_fix_high_rounded, '画风炼金'),
    (1, Icons.compare_rounded, '双卡对照'),
    (2, Icons.science_rounded, '消融与盲盒'),
    (3, Icons.hub_rounded, '画师图谱'),
    (4, Icons.history_edu_rounded, '原图考古'),
  ];

  List<StyleRecipe> _allRecipes = const [];
  int _lastControllerCount = -1;

  @override
  void initState() {
    super.initState();
    _allRecipes = List.of(widget.controller.recipes);
    _lastControllerCount = widget.controller.recipes.length;
    _refreshAllRecipes();
  }

  @override
  void didUpdateWidget(covariant LoomLabPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.controller.recipes.length != _lastControllerCount) {
      _lastControllerCount = widget.controller.recipes.length;
      _refreshAllRecipes();
    }
  }

  Future<void> _refreshAllRecipes() async {
    try {
      final list = await widget.controller.client.listRecipes();
      if (!mounted) return;
      setState(() => _allRecipes = list);
    } catch (_) {
      if (!mounted) return;
      setState(() => _allRecipes = List.of(widget.controller.recipes));
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = EditorialColors.of(context);
    final ctrl = widget.controller;
    final activeTab = ctrl.loomTabIndex;
    final recipes = _allRecipes.isNotEmpty ? _allRecipes : ctrl.recipes;

    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1480),
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: widget.isDesktop ? 28 : 14),
          child: Column(
            children: [
              // 统一编辑风页眉 + 紧凑 5 项分段胶囊切换
              Container(
                width: double.infinity,
                padding: EdgeInsets.only(
                  top: widget.isDesktop ? 10 : 14,
                  bottom: 14,
                ),
                decoration: BoxDecoration(
                  border: Border(bottom: BorderSide(color: c.hairline)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 16,
                      runSpacing: 10,
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.end,
                      children: [
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '画风织机实验室 · StyleLoom Lab',
                              style: StyleLoomTheme.serifStyle(
                                fontSize: widget.isDesktop ? 25 : 20,
                                fontWeight: FontWeight.w700,
                                color: c.ink,
                              ),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              '画风炼金混合、跨卡拉帘对照、消融阶梯实验、画师共现图谱与批量原图考古。',
                              style: TextStyle(fontSize: 12.5, color: c.muted),
                            ),
                          ],
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Container(
                        padding: const EdgeInsets.all(4),
                        decoration: BoxDecoration(
                          color: c.trough,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: _tabs.map((t) {
                            final selected = activeTab == t.$1;
                            return InkWell(
                              borderRadius: BorderRadius.circular(999),
                              onTap: () => ctrl.setLoomTabIndex(t.$1),
                              child: AnimatedContainer(
                                duration: const Duration(milliseconds: 160),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 13,
                                  vertical: 7,
                                ),
                                decoration: BoxDecoration(
                                  color: selected
                                      ? c.surface
                                      : Colors.transparent,
                                  borderRadius: BorderRadius.circular(999),
                                  boxShadow: selected ? c.cardShadow : null,
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      t.$2,
                                      size: 14.5,
                                      color: selected ? c.accent : c.muted,
                                    ),
                                    const SizedBox(width: 6),
                                    Text(
                                      t.$3,
                                      style: TextStyle(
                                        fontSize: 12.5,
                                        fontWeight: selected
                                            ? FontWeight.w700
                                            : FontWeight.w500,
                                        color: selected ? c.ink : c.muted,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            );
                          }).toList(),
                        ),
                      ),
                    ),
                  ],
                ),
              ),

              Expanded(
                child: ListView(
                  padding: EdgeInsets.only(
                    top: 18,
                    bottom: widget.isDesktop ? 44 : 96,
                  ),
                  children: [
                    switch (activeTab) {
                      0 => LoomAlchemyTab(
                          controller: ctrl,
                          recipes: recipes,
                          isDesktop: widget.isDesktop,
                          onRecipesChanged: _refreshAllRecipes,
                        ),
                      1 => LoomDiffTab(
                          controller: ctrl,
                          recipes: recipes,
                          isDesktop: widget.isDesktop,
                          onRecipesChanged: _refreshAllRecipes,
                        ),
                      2 => LoomSweepTab(
                          controller: ctrl,
                          recipes: recipes,
                          isDesktop: widget.isDesktop,
                          onRecipesChanged: _refreshAllRecipes,
                        ),
                      3 => LoomArtistGraphTab(
                          controller: ctrl,
                          isDesktop: widget.isDesktop,
                        ),
                      _ => LoomArchaeologyTab(
                          controller: ctrl,
                          isDesktop: widget.isDesktop,
                          onRecipesChanged: _refreshAllRecipes,
                        ),
                    },
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
