import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:m3u8_client/state/app_state.dart';
import 'package:m3u8_client/ui/main_shell.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('AppNavItemConfig merges defaults and protects settings tab', () {
    final merged = AppNavItemConfig.mergeWithDefaults([
      const AppNavItemConfig(tabIndex: 12, customTitle: '短视频', visible: true),
      const AppNavItemConfig(tabIndex: 8, customTitle: '系统配置', visible: false),
      const AppNavItemConfig(tabIndex: 11, visible: false),
      const AppNavItemConfig(tabIndex: 999, customTitle: '无效项'),
    ]);

    expect(merged.first.tabIndex, 12);
    expect(merged.first.customTitle, '短视频');
    final settings = merged.firstWhere((e) => e.tabIndex == 8);
    expect(settings.visible, isTrue);
    expect(settings.customTitle, '系统配置');
    final wechat = merged.firstWhere((e) => e.tabIndex == 11);
    expect(wechat.visible, isFalse);
    expect(merged.any((e) => e.tabIndex == 999), isFalse);
    expect(merged.length, AppNavItemConfig.defaults.length);
  });

  test('AppState saves custom titles, visibility, and resets cleanly', () async {
    final state = AppState();
    final updated = state.navItems.map((e) {
      if (e.tabIndex == 12) return e.copyWith(customTitle: '红果抖音');
      if (e.tabIndex == 7) return e.copyWith(visible: false);
      return e;
    }).toList();

    await state.saveNavItems(updated);
    expect(state.navTitleForTab(12), '红果抖音');
    expect(state.isNavTabVisible(7), isFalse);
    expect(state.hiddenNavItems.map((e) => e.tabIndex), contains(7));

    await state.resetNavItems();
    expect(state.navTitleForTab(12), 'MyDouyin 聚合');
    expect(state.isNavTabVisible(7), isTrue);
    expect(state.hiddenNavItems, isEmpty);
  });

  testWidgets('AppNavBarCustomizeDialog renames, hides, restores and saves items',
      (tester) async {
    final state = AppState();

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AppNavBarCustomizeDialog(appState: state),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Hide tab 1 (电视直播)
    final liveTile = find.byKey(const ValueKey('nav_edit_visible_1'));
    expect(liveTile, findsOneWidget);
    await tester.tap(
      find.descendant(
        of: liveTile,
        matching: find.byTooltip('移除项目'),
      ),
    );
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('nav_edit_hidden_1')),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.byKey(const ValueKey('nav_edit_hidden_1')), findsOneWidget);

    // Rename tab 0 (影视片库)
    final listScrollable = find.byType(Scrollable).first;
    await tester.drag(listScrollable, const Offset(0, 600));
    await tester.pumpAndSettle();
    final homeTile = find.byKey(const ValueKey('nav_edit_visible_0'));
    await tester.tap(
      find.descendant(
        of: homeTile,
        matching: find.byTooltip('修改标题'),
      ),
    );
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), '电影首页');
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();

    expect(find.text('电影首页'), findsOneWidget);

    // Restore tab 1 (电视直播)
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('nav_edit_hidden_1')),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    final hiddenLiveTile = find.byKey(const ValueKey('nav_edit_hidden_1'));
    await tester.tap(
      find.descendant(
        of: hiddenLiveTile,
        matching: find.text('添加'),
      ),
    );
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('nav_edit_visible_1')),
      -200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.byKey(const ValueKey('nav_edit_visible_1')), findsOneWidget);

    // Save changes
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(state.navTitleForTab(0), '电影首页');
    expect(state.isNavTabVisible(1), isTrue);
  });

  testWidgets('AppNavBarCustomizeDialog fits cleanly in phone landscape (844x390)',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(844, 390));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final state = AppState();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AppNavBarCustomizeDialog(appState: state),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('自定义导航栏'), findsOneWidget);
  });
}
