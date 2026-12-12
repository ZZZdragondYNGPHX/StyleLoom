import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:styleloom_app/bridge/core_client.dart';
import 'package:styleloom_app/main.dart';
import 'package:styleloom_app/models/core_models.dart';
import 'package:styleloom_app/state/app_controller.dart';
import 'package:styleloom_app/ui/recipe/recipe_detail_panel.dart';
import 'package:styleloom_app/ui/widgets/visual_dna_widgets.dart';

/// Generates a minimal valid 16x16 RGB PNG with a gradient for real Visual DNA extraction.
Uint8List _makeTestPng({
  required int rBase,
  required int gBase,
  required int bBase,
}) {
  const width = 16;
  const height = 16;

  int crc32(List<int> data) {
    var crc = 0xFFFFFFFF;
    for (final byte in data) {
      crc ^= byte;
      for (var i = 0; i < 8; i++) {
        crc = (crc & 1) != 0 ? (crc >>> 1) ^ 0xEDB88320 : (crc >>> 1);
      }
    }
    return crc ^ 0xFFFFFFFF;
  }

  List<int> u32(int v) => [
    (v >> 24) & 0xFF,
    (v >> 16) & 0xFF,
    (v >> 8) & 0xFF,
    v & 0xFF,
  ];

  List<int> chunk(String type, List<int> payload) {
    final typeBytes = type.codeUnits;
    final body = [...typeBytes, ...payload];
    return [...u32(payload.length), ...body, ...u32(crc32(body))];
  }

  final ihdr = [
    ...u32(width),
    ...u32(height),
    8, // bit depth
    2, // color type RGB
    0, // compression
    0, // filter
    0, // interlace
  ];

  final raw = <int>[];
  for (var y = 0; y < height; y++) {
    raw.add(0); // filter type 0
    for (var x = 0; x < width; x++) {
      raw.add((rBase + x * 4).clamp(0, 255));
      raw.add((gBase + y * 3).clamp(0, 255));
      raw.add((bBase + ((x + y) * 2)).clamp(0, 255));
    }
  }
  final idat = zlib.encode(raw);

  return Uint8List.fromList([
    137, 80, 78, 71, 13, 10, 26, 10, // PNG signature
    ...chunk('IHDR', ihdr),
    ...chunk('IDAT', idat),
    ...chunk('IEND', const []),
  ]);
}

StyleLoomClient _createTestClient(Directory tmpVault) {
  final libPath =
      File('../rust/target/release/libstyleloom_core.so').absolute.path;
  return StyleLoomClient(vaultDir: tmpVault.path, libraryPath: libPath);
}

/// Waits in real time for background Isolate.run FFI calls until spinners disappear or a condition holds.
Future<void> _settleFfi(
  WidgetTester tester, {
  Finder? waitFor,
  int maxAttempts = 40,
}) async {
  for (var i = 0; i < maxAttempts; i++) {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 32));
    final loading = find.byType(CircularProgressIndicator).evaluate().isNotEmpty;
    final foundTarget =
        waitFor == null || waitFor.evaluate().isNotEmpty;
    if (!loading && foundTarget && i >= 1) {
      break;
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
  }
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'All 6 navigation tabs and Loom Lab sub-tabs switch with zero overflow on desktop 1280x800 and narrow mobile 360x780',
    (WidgetTester tester) async {
      final tmpVault = Directory.systemTemp.createTempSync(
        'styleloom_loom_nav_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() {
        if (tmpVault.existsSync()) tmpVault.deleteSync(recursive: true);
      });

      final controller = AppController(client: _createTestClient(tmpVault));
      await tester.runAsync(() async {
        await controller.initialize();
        await controller.saveRecipe(
          StyleRecipe(
            id: '',
            title: '暖光水彩基线卡',
            schemaId: 'nai_v5',
            positiveRaw: 'artist:ask, artist:wlop, 1girl, soft lighting',
          ),
        );
        await controller.saveRecipe(
          StyleRecipe(
            id: '',
            title: '冷调厚涂对照卡',
            schemaId: 'nai_v5',
            positiveRaw: 'artist:wlop, artist:ciloranko, 1girl, rim lighting',
          ),
        );
        controller.closeRecipeDrawer();
      });

      // Desktop 1280x800: switch all 6 nav tabs
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(StyleLoomApp(controller: controller));
      await _settleFfi(tester);

      for (final tab in ['积木', '透镜', '底模', '云匣', '织机', '画册']) {
        await tester.tap(find.text(tab));
        await _settleFfi(tester);
      }

      // Narrow mobile 360x780: switch all 6 nav tabs + all 5 Loom Lab sub-tabs
      tester.view.physicalSize = const Size(360, 780);
      await _settleFfi(tester);

      for (final tab in ['积木', '透镜', '底模', '云匣', '织机']) {
        await tester.tap(find.text(tab));
        await _settleFfi(tester);
      }
      expect(find.text('画风织机实验室 · StyleLoom Lab'), findsOneWidget);

      for (final subTab in ['双卡对照', '消融与盲盒', '画师图谱', '原图考古', '画风炼金']) {
        await tester.ensureVisible(find.text(subTab));
        await tester.pumpAndSettle();
        await tester.tap(find.text(subTab));
        await _settleFfi(tester);
      }
    },
  );

  testWidgets(
    'Detail panel renders real-time lint health bar with auto-fix, Visual DNA radar & palette, and lineage section',
    (WidgetTester tester) async {
      final tmpVault = Directory.systemTemp.createTempSync(
        'styleloom_loom_detail_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() {
        if (tmpVault.existsSync()) tmpVault.deleteSync(recursive: true);
      });

      final client = _createTestClient(tmpVault);
      final controller = AppController(client: client);

      await tester.runAsync(() async {
        await controller.initialize();
        final imgAsset = await client.importImageBytes(
          _makeTestPng(rBase: 190, gBase: 85, bBase: 48),
        );
        final recipe = await controller.saveRecipe(
          StyleRecipe(
            id: '',
            title: '体检与DNA测试卡',
            schemaId: 'nai_v5',
            positiveNodes: const [
              TokenNode(id: 'n1', text: 'artist:ask', weight: 1.2),
              TokenNode(id: 'n2', text: 'artist:ask', weight: 0.9),
              TokenNode(id: 'n3', text: 'masterpiece', weight: 1.0),
              TokenNode(id: 'n4', text: '1girl', weight: 1.0),
            ],
            positiveRaw: '1.2::artist:ask::, 0.9::artist:ask::, masterpiece, 1girl',
            params: const {'quality_toggle': true},
            images: [imgAsset.toRecipeRef()],
          ),
        );
        controller.selectRecipe(recipe);
      });

      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(StyleLoomApp(controller: controller));
      // Open RawDialogRoute via postFrameCallback and wait for lint FFI
      await _settleFfi(tester, waitFor: find.text('一键安全修复'));

      // Verify lint health bar detects duplicate artist + quality overlap and offers one-click safe fix
      expect(find.text('画师串预设详情'), findsOneWidget);
      expect(find.textContaining('发现'), findsWidgets);
      expect(find.text('一键安全修复'), findsOneWidget);

      // Trigger one-click safe fix
      await tester.tap(find.text('一键安全修复'));
      await _settleFfi(tester, waitFor: find.textContaining('体检通过'));

      // After safe auto-fix, lint passes cleanly
      expect(find.textContaining('体检通过'), findsOneWidget);

      // Switch to 溯源手记 and verify Visual DNA radar, palette strip, and lineage card render
      await tester.tap(find.text('溯源手记'));
      await _settleFfi(tester, waitFor: find.byType(VisualDnaRadarChart));

      expect(find.text('视觉画风 DNA'), findsOneWidget);
      expect(find.byType(PaletteStripBar), findsOneWidget);
      expect(find.byType(VisualDnaRadarChart), findsOneWidget);
      expect(find.text('血缘溯源'), findsOneWidget);
    },
  );

  testWidgets(
    'Loom Lab end-to-end: Alchemy preview -> save derived card -> Diff -> Ablation -> Artist Graph -> Lineage',
    (WidgetTester tester) async {
      final tmpVault = Directory.systemTemp.createTempSync(
        'styleloom_loom_e2e_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() {
        if (tmpVault.existsSync()) tmpVault.deleteSync(recursive: true);
      });

      final client = _createTestClient(tmpVault);
      final controller = AppController(client: client);
      late String cardAId;
      late String cardBId;

      await tester.runAsync(() async {
        await controller.initialize();
        final sn = await controller.saveSnippet(
          PromptSnippet(
            id: 'sn_style',
            name: '画质基座',
            rawText: '1girl, solo',
          ),
        );
        final cardA = await controller.saveRecipe(
          StyleRecipe(
            id: '',
            title: '暖阳厚涂A',
            schemaId: 'nai_v5',
            positiveNodes: [
              const TokenNode(id: 'a1', text: 'artist:ask', weight: 1.2),
              const TokenNode(id: 'a2', text: 'artist:wlop', weight: 0.8),
              SnippetRefNode(
                id: 'a3',
                snippetId: sn.id,
                fallbackName: sn.name,
                fallbackRaw: sn.rawText,
              ),
            ],
            positiveRaw: '1.2::artist:ask::, 0.8::artist:wlop::, [[画质基座]]',
          ),
        );
        final cardB = await controller.saveRecipe(
          StyleRecipe(
            id: '',
            title: '清冷赛璐璐B',
            schemaId: 'nai_v5',
            positiveNodes: const [
              TokenNode(id: 'b1', text: 'artist:wlop', weight: 1.1),
              TokenNode(id: 'b2', text: 'artist:ciloranko', weight: 1.0),
              TokenNode(id: 'b3', text: 'rim lighting', weight: 1.0),
            ],
            positiveRaw: '1.1::artist:wlop::, artist:ciloranko, rim lighting',
          ),
        );
        cardAId = cardA.id;
        cardBId = cardB.id;
        controller.setLoomSources(sourceAId: cardAId, sourceBId: cardBId);
        controller.closeRecipeDrawer();
      });

      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(StyleLoomApp(controller: controller));
      await _settleFfi(tester);

      // Verify snippet impact badge in 积木 page
      await tester.tap(find.text('积木'));
      await _settleFfi(tester, waitFor: find.text('被 1 张卡片引用'));
      expect(find.text('被 1 张卡片引用'), findsOneWidget);

      // 1. Open 织机 -> 画风炼金 and verify live blend preview
      await tester.tap(find.text('织机'));
      await _settleFfi(tester, waitFor: find.text('画师贡献度占比'));

      expect(find.text('实时炼金预览'), findsOneWidget);
      expect(find.text('画师贡献度占比'), findsOneWidget);
      expect(find.text('另存为派生新卡'), findsOneWidget);

      // 2. Save derived recipe from Alchemy
      await tester.tap(find.text('另存为派生新卡'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存派生卡'));
      await _settleFfi(tester, waitFor: find.textContaining('已保存派生卡'));
      expect(controller.recipes.length, 3);

      // 3. Switch to 双卡对照 and verify AST diff & Jaccard similarity
      await tester.tap(find.text('双卡对照'));
      await _settleFfi(tester, waitFor: find.textContaining('画师加权相似度'));
      expect(find.textContaining('画师加权相似度'), findsWidgets);
      expect(find.text('结构化词元与参数 Diff'), findsOneWidget);

      // 4. Switch to 消融与盲盒 and verify leave-one-out ablation variants
      await tester.tap(find.text('消融与盲盒'));
      await _settleFfi(tester, waitFor: find.textContaining('移除'));
      expect(find.textContaining('实验变体清单'), findsOneWidget);
      expect(find.textContaining('移除'), findsWidgets);

      // 5. Switch to 画师图谱 and verify artists & Bayesian Lift golden partners
      await tester.tap(find.text('画师图谱'));
      await _settleFfi(tester, waitFor: find.textContaining('Lift '));
      expect(find.textContaining('本地画师排行'), findsOneWidget);
      expect(find.textContaining('贝叶斯 Lift 黄金搭档'), findsOneWidget);
      expect(find.textContaining('Lift '), findsWidgets);

      // 6. Verify derived card lineage in detail panel -> 溯源手记
      final derived = controller.recipes.firstWhere(
        (r) => r.id != cardAId && r.id != cardBId,
      );
      await tester.runAsync(() => controller.openRecipeById(derived.id));
      await _settleFfi(tester, waitFor: find.text('画师串预设详情'));

      expect(find.text('画师串预设详情'), findsOneWidget);
      await tester.tap(find.text('溯源手记'));
      await _settleFfi(tester, waitFor: find.text('派生自（父卡）'));
      expect(find.text('血缘溯源'), findsOneWidget);
      expect(find.text('派生自（父卡）'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(RecipeDetailPanel),
          matching: find.text('暖阳厚涂A'),
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'B1: favoriting an unfavorited visual-search hit under favoriteOnly preserves full recipe data',
    (WidgetTester tester) async {
      final tmpVault = Directory.systemTemp.createTempSync(
        'styleloom_b1_fav_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() {
        if (tmpVault.existsSync()) tmpVault.deleteSync(recursive: true);
      });

      final client = _createTestClient(tmpVault);
      final controller = AppController(client: client);
      late StyleRecipe warmUnfav;
      late ImageAsset warmImg;

      await tester.runAsync(() async {
        await controller.initialize();
        warmImg = await client.importImageBytes(
          _makeTestPng(rBase: 225, gBase: 95, bBase: 35),
        );
        final coolImg = await client.importImageBytes(
          _makeTestPng(rBase: 35, gBase: 90, bBase: 215),
        );
        warmUnfav = await controller.saveRecipe(
          StyleRecipe(
            id: '',
            title: '暖色未收藏目标卡',
            schemaId: 'nai_v5',
            positiveNodes: const [
              TokenNode(id: 'w1', text: 'artist:ask', weight: 1.15),
              TokenNode(id: 'w2', text: 'warm sunset', weight: 1.0),
            ],
            positiveRaw: '1.15::artist:ask::, warm sunset',
            negativeNodes: const [
              TokenNode(id: 'wn1', text: 'lowres', weight: 1.0),
            ],
            negativeRaw: 'lowres',
            params: const {'cfg': 6.2, 'steps': 30, 'sampler': 'DPM++ 2M'},
            tags: const ['暖光', '厚涂'],
            notes: '完整参数与提示词不可丢失',
            favorite: false,
            images: [warmImg.toRecipeRef()],
          ),
        );
        await controller.saveRecipe(
          StyleRecipe(
            id: '',
            title: '冷色已收藏对照卡',
            schemaId: 'nai_v5',
            positiveRaw: 'artist:wlop, blue moon',
            favorite: true,
            images: [coolImg.toRecipeRef()],
          ),
        );
        controller.closeRecipeDrawer();
        // Turn on favoriteOnly so warmUnfav is NOT in controller.recipes
        await controller.updateFilters(favorite: true);
        expect(controller.recipeById(warmUnfav.id), isNull);
        // Run visual search that hits the unfavorited warm card
        await controller.runMoodSearch(mood: 'warm');
      });

      expect(
        controller.visualSearchHits?.any((h) => h.recipeId == warmUnfav.id),
        isTrue,
      );

      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(StyleLoomApp(controller: controller));
      await _settleFfi(tester, waitFor: find.text('暖色未收藏目标卡'));

      // Tap the star icon on the visual search hit card
      final starBtn = find.byIcon(Icons.star_border_rounded).last;
      await tester.tap(starBtn);
      await _settleFfi(tester);

      // Re-read full recipe directly from Rust DB to verify zero data loss
      late StyleRecipe persisted;
      await tester.runAsync(() async {
        persisted = await client.getRecipe(warmUnfav.id);
      });
      expect(persisted.favorite, isTrue);
      expect(persisted.title, '暖色未收藏目标卡');
      expect(persisted.positiveRaw, '1.15::artist:ask::, warm sunset');
      expect(persisted.positiveNodes.length, 2);
      expect(persisted.negativeRaw, 'lowres');
      expect(persisted.params['cfg'], 6.2);
      expect(persisted.params['steps'], 30);
      expect(persisted.notes, '完整参数与提示词不可丢失');
      expect(persisted.images.length, 1);
      expect(persisted.images.first.sha256, warmImg.sha256);
      expect(persisted.images.first.blobRelPath, warmImg.blobRelPath);
      expect(persisted.images.first.thumbRelPath, warmImg.thumbRelPath);
    },
  );

  testWidgets(
    'H3: mobile 8-action quick menu opens on narrow 360x780 viewport with zero overflow',
    (WidgetTester tester) async {
      final tmpVault = Directory.systemTemp.createTempSync(
        'styleloom_h3_menu_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() {
        if (tmpVault.existsSync()) tmpVault.deleteSync(recursive: true);
      });

      final controller = AppController(client: _createTestClient(tmpVault));
      await tester.runAsync(() async {
        await controller.initialize();
        await controller.saveRecipe(
          StyleRecipe(
            id: '',
            title: '窄屏快捷菜单测试卡',
            schemaId: 'nai_v5',
            positiveRaw: 'artist:ask, 1girl',
          ),
        );
        controller.closeRecipeDrawer();
      });

      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(StyleLoomApp(controller: controller));
      await _settleFfi(tester, waitFor: find.text('窄屏快捷菜单测试卡'));

      await tester.longPress(find.text('窄屏快捷菜单测试卡'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('复制正面提示词'), findsOneWidget);
      expect(find.text('加入织机实验室'), findsOneWidget);
      expect(find.text('找相近画风'), findsOneWidget);
      expect(find.text('加入收藏'), findsOneWidget);
    },
  );

  testWidgets(
    'H4: detail panel one-click auto-fix updates positiveNodes and positiveRaw synchronously and persists consistently',
    (WidgetTester tester) async {
      final tmpVault = Directory.systemTemp.createTempSync(
        'styleloom_h4_autofix_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() {
        if (tmpVault.existsSync()) tmpVault.deleteSync(recursive: true);
      });

      final client = _createTestClient(tmpVault);
      final controller = AppController(client: client);
      late StyleRecipe initial;

      await tester.runAsync(() async {
        await controller.initialize();
        initial = await controller.saveRecipe(
          StyleRecipe(
            id: '',
            title: '安全修复一致性卡',
            schemaId: 'nai_v5',
            positiveNodes: const [
              TokenNode(id: 'n1', text: 'artist:ask', weight: 1.2),
              TokenNode(id: 'n2', text: 'artist:ask', weight: 0.9),
              TokenNode(id: 'n3', text: 'masterpiece', weight: 1.0),
              TokenNode(id: 'n4', text: '1girl', weight: 1.0),
            ],
            positiveRaw: '1.2::artist:ask::, 0.9::artist:ask::, masterpiece, 1girl',
            params: const {'quality_toggle': true},
          ),
        );
        controller.selectRecipe(initial);
      });

      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(StyleLoomApp(controller: controller));
      await _settleFfi(tester, waitFor: find.text('一键安全修复'));

      await tester.tap(find.text('一键安全修复'));
      await _settleFfi(tester, waitFor: find.textContaining('体检通过'));

      // Save immediately after auto-fix
      await tester.tap(find.text('保存'));
      await _settleFfi(tester, waitFor: find.text('已保存画师串预设'));

      late StyleRecipe persisted;
      late String expectedRaw;
      await tester.runAsync(() async {
        persisted = await client.getRecipe(initial.id);
        expectedRaw = await client.nodesToRaw(
          persisted.positiveNodes,
          PromptSyntax.naiColon,
        );
      });

      final enabledTexts = persisted.positiveNodes
          .whereType<TokenNode>()
          .where((n) => n.enabled)
          .map((n) => n.text)
          .toList();
      expect(enabledTexts.where((t) => t == 'artist:ask').length, 1);
      expect(enabledTexts.contains('masterpiece'), isFalse);
      expect(persisted.positiveRaw, expectedRaw);
    },
  );

  testWidgets(
    'H7: Alchemy tab preserves "不混入" (null B) across rebuilds without auto-refilling',
    (WidgetTester tester) async {
      final tmpVault = Directory.systemTemp.createTempSync(
        'styleloom_h7_alchemy_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() {
        if (tmpVault.existsSync()) tmpVault.deleteSync(recursive: true);
      });

      final controller = AppController(client: _createTestClient(tmpVault));
      await tester.runAsync(() async {
        await controller.initialize();
        await controller.saveRecipe(
          StyleRecipe(
            id: '',
            title: '炼金底稿A',
            schemaId: 'nai_v5',
            positiveRaw: 'artist:ask, 1girl',
          ),
        );
        await controller.saveRecipe(
          StyleRecipe(
            id: '',
            title: '炼金参考B',
            schemaId: 'nai_v5',
            positiveRaw: 'artist:wlop, 1girl',
          ),
        );
        controller.closeRecipeDrawer();
        controller.setNavIndex(5);
        controller.setLoomTabIndex(0);
      });

      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(StyleLoomApp(controller: controller));
      await _settleFfi(tester, waitFor: find.text('A / B 混合比例'));

      // Initially B is auto-filled so A / B ratio slider is visible
      expect(find.text('A / B 混合比例'), findsOneWidget);

      // Select "不混入（仅对底稿调权）" in reference B dropdown
      final bDropdown = find.byWidgetPredicate(
        (w) =>
            w is InputDecorator &&
            w.decoration.labelText == '参考卡 B（混合画风来源）',
      );
      await tester.tap(bDropdown);
      await tester.pumpAndSettle();
      await tester.tap(find.text('不混入（仅对底稿调权）').last);
      await _settleFfi(tester);

      // Trigger another rebuild via controller update to verify didUpdateWidget does NOT refill B
      await tester.runAsync(() => controller.toggleNightMode());
      await _settleFfi(tester);

      expect(controller.loomSourceBId, isNull);
      expect(find.text('不混入（仅对底稿调权）'), findsOneWidget);
      expect(find.text('A / B 混合比例'), findsNothing);
    },
  );

  testWidgets(
    'H11: Sweep param grid switches across schemas (nai_v5 -> comfy_anima_base) without Dropdown assertion error',
    (WidgetTester tester) async {
      final tmpVault = Directory.systemTemp.createTempSync(
        'styleloom_h11_sweep_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() {
        if (tmpVault.existsSync()) tmpVault.deleteSync(recursive: true);
      });

      final controller = AppController(client: _createTestClient(tmpVault));
      await tester.runAsync(() async {
        await controller.initialize();
        final naiCard = await controller.saveRecipe(
          StyleRecipe(
            id: '',
            title: 'NAI_V5基底卡',
            schemaId: 'nai_v5',
            positiveRaw: 'artist:ask, 1girl',
          ),
        );
        await controller.saveRecipe(
          StyleRecipe(
            id: '',
            title: 'Comfy_Anima基底卡',
            schemaId: 'comfy_anima_base',
            positiveRaw: '@ask, 1girl',
          ),
        );
        controller.setLoomSources(sourceAId: naiCard.id);
        controller.closeRecipeDrawer();
        controller.setNavIndex(5);
        controller.setLoomTabIndex(2);
      });

      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(StyleLoomApp(controller: controller));
      await _settleFfi(tester, waitFor: find.text('底模参数扫描'));

      // Switch to 底模参数扫描 mode
      await tester.tap(find.text('底模参数扫描'));
      await _settleFfi(tester, waitFor: find.text('扫描参数键'));

      // Select a nai_v5-only parameter key (noise_schedule)
      final paramDropdown = find.byWidgetPredicate(
        (w) => w is InputDecorator && w.decoration.labelText == '扫描参数键',
      );
      await tester.tap(paramDropdown);
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('(noise_schedule)').last);
      await _settleFfi(tester);

      // Now switch base recipe from nai_v5 -> comfy_anima_base (which has no noise_schedule)
      final baseDropdown = find.byWidgetPredicate(
        (w) => w is InputDecorator && w.decoration.labelText == '实验基底卡片',
      );
      await tester.tap(baseDropdown);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Comfy_Anima基底卡').last);
      await _settleFfi(tester);

      // Zero Dropdown assertion error, and loras is excluded from param options
      expect(tester.takeException(), isNull);
      await tester.tap(paramDropdown);
      await tester.pumpAndSettle();
      expect(find.textContaining('(loras)'), findsNothing);
      expect(find.textContaining('(scheduler)'), findsWidgets);
    },
  );
}
