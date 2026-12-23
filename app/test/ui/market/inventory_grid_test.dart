import 'package:ava/src/app/theme.dart';
import 'package:ava/src/core/models/steam_item.dart';
import 'package:ava/src/ui/market/inventory_grid.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

InventoryItem _item(
  int id, {
  String kind = '甲',
  bool sale = true,
  int amount = 1,
}) => InventoryItem(
  appid: 730,
  contextId: '2',
  assetId: '$id',
  classId: kind,
  instanceId: '0',
  amount: amount,
  marketHashName: kind,
  name: '$kind箱子',
  type: '',
  iconUrl: '',
  marketable: sale,
  tradable: true,
);

Future<void> _view(
  WidgetTester tester,
  List<InventoryItem> items,
  List<List<String>> submitted, {
  bool hasMore = false,
  VoidCallback? loadMore,
  Future<MarketPrice?> Function(InventoryItem item)? priceOf,
}) async {
  final controller = ScrollController();
  addTearDown(controller.dispose);
  tester.view.physicalSize = const Size(320, 650);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAvaTheme(AvaThemeVariant.light),
      home: Scaffold(
        body: InventoryGrid(
          items: items,
          controller: controller,
          hasMore: hasMore,
          loading: false,
          loadMore: loadMore ?? () {},
          priceOf: priceOf ?? (_) async => const MarketPrice(lowest: '¥2.69'),
          onSell: (_, ids) async {
            submitted.add(ids);
          },
        ),
      ),
    ),
  );
}

void main() {
  test('价格排序兼容小数点、逗号、空格、千分位及货币符号', () {
    for (final value in [
      '¥ 1,234.56',
      '1.234,56 €',
      '1\u202f234,56 руб.',
      "CHF 1'234.56",
    ]) {
      expect(inventorySortPrice(value), 123456, reason: value);
    }
    expect(inventorySortPrice('¥2.7'), 270);
    expect(inventorySortPrice('₩ 12,345'), 1234500);
    expect(inventorySortPrice('1.250 ₫'), 125000);
    expect(inventorySortPrice('无报价'), isNull);
    expect(inventorySortPrice('¥12-¥18'), isNull);
    expect(inventorySortPrice(null), isNull);
  });

  testWidgets('按已查市场价升降序，未查价物品始终置后', (tester) async {
    await _view(
      tester,
      [_item(1), _item(2, kind: '乙'), _item(3, kind: '丙')],
      [],
      priceOf: (item) async =>
          MarketPrice(lowest: item.assetId == '2' ? '¥ 20.00' : '¥ 3.00'),
    );
    for (final idx in [1, 2]) {
      await tester.tap(find.byTooltip('查询市场价').at(idx));
      await tester.pumpAndSettle();
    }
    for (final order in ['价格 ↑', '价格 ↓']) {
      await tester.tap(find.byTooltip('排序'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(order));
      await tester.pumpAndSettle();
      final a = tester.getTopLeft(find.text('甲箱子'));
      final b = tester.getTopLeft(find.text('乙箱子'));
      final c = tester.getTopLeft(find.text('丙箱子'));
      expect(a.dy, greaterThan(b.dy));
      expect(b.dx > c.dx, order == '价格 ↑');
    }
  });

  test('合并不丢失真实 ID，重复页不重计，拆 26 件与余下 10 件不相交', () {
    final selection = InventorySelection();
    final items = [for (int i = 1; i <= 36; i++) _item(i), _item(1)];
    expect(selection.groups(items), hasLength(36));
    selection.toggleMerge();
    final group = selection.groups(items).single;
    expect(group, hasLength(36));
    selection.toggle(group);
    for (final n in [-1, 0, 36, 37]) {
      expect(() => selection.split(group, n), throwsArgumentError);
    }
    selection.split(group, 26);
    final separated = selection.groups(items);
    expect(separated.map((row) => row.length), [26, 10]);
    expect(separated.first.every(selection.contains), isTrue);
    expect(separated.last.any(selection.contains), isFalse);
    expect(selection.count, 26);
    final selected = selection.groups(items, forSale: true).single;
    expect(
      selected.map((i) => i.assetId),
      group.take(26).map((i) => i.assetId),
    );
    selection.toggleMerge();
    expect(selection.groups(items), hasLength(36));
    selection.toggleMerge();
    expect(selection.groups(items).single, hasLength(36));
    expect(selection.count, 26);
  });

  test('不同类别与交易状态不合并；单资产数量不能复制成虚构资产', () {
    final selection = InventorySelection()..toggleMerge();
    final items = [
      _item(1, amount: 16),
      _item(2, kind: '乙'),
      _item(3, sale: false),
    ];
    expect(selection.groups(items), hasLength(3));
    selection.toggle(items);
    expect(
      selection
          .groups(items, forSale: true)
          .expand((g) => g)
          .map((i) => i.assetId),
      ['1', '2'],
    );
  });

  testWidgets('双列卡片整条黑栏可拆分，选择不挤动网格，只向上架回调传拆出的 ID', (tester) async {
    final calls = <List<String>>[];
    await _view(tester, [_item(1), _item(2), _item(3), _item(4)], calls);
    final first = find.text('甲箱子').first;
    final before = tester.getTopLeft(first);
    expect(tester.getTopLeft(find.text('甲箱子').at(1)).dy, before.dy);
    await tester.tap(first);
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(first), before);
    expect(find.text('已选1'), findsOneWidget);
    await tester.tap(find.text('合并饰品'));
    await tester.pumpAndSettle();
    final strip = find.byKey(const ValueKey('split-1'));
    final rect = tester.getRect(strip);
    expect(rect.width, greaterThan(130));
    for (final distance in [4.0, rect.width - 4.0]) {
      await tester.tapAt(rect.centerLeft + Offset(distance, 0));
      await tester.pumpAndSettle();
      expect(find.text('拆分数量'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.text('已选1'), findsOneWidget);
    }
    await tester.tap(strip);
    await tester.pumpAndSettle();
    final field = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(TextField),
    );
    await tester.enterText(field, '4');
    await tester.pumpAndSettle();
    expect(find.text('请输入 1 到 3 的整数'), findsOneWidget);
    await tester.enterText(field, '2');
    await tester.pumpAndSettle();
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(find.text('已选2'), findsOneWidget);
    expect(find.text('可出售 2 件'), findsNWidgets(2));
    await tester.tap(find.text('上架'));
    await tester.pumpAndSettle();
    expect(calls, [
      ['1', '2'],
    ]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('筛选不偷偷带入隐藏选择，混合品种需要再次选定定价组', (tester) async {
    final calls = <List<String>>[];
    await _view(tester, [_item(1), _item(2, kind: '乙')], calls);
    await tester.tap(find.text('全选'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '甲');
    await tester.pumpAndSettle();
    await tester.tap(find.text('上架'));
    await tester.pumpAndSettle();
    expect(calls, isEmpty);
    expect(find.textContaining('筛选隐藏'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('清除搜索'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('上架'));
    await tester.pumpAndSettle();
    expect(find.text('选择本次上架的饰品'), findsOneWidget);
    await tester.tap(find.text('首件 ID：2'));
    await tester.pumpAndSettle();
    expect(calls, [
      ['2'],
    ]);
  });

  testWidgets('查询价格不选中卡片；合并后内容不满一屏也能主动翻页', (tester) async {
    int loads = 0;
    await _view(
      tester,
      [_item(1), _item(2)],
      [],
      hasMore: true,
      loadMore: () {
        loads++;
      },
    );
    await tester.tap(find.byTooltip('查询市场价').first);
    await tester.pumpAndSettle();
    expect(find.text('¥2.69'), findsNWidgets(2));
    expect(find.textContaining('已选'), findsNothing);
    await tester.tap(find.text('合并饰品'));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('加载更多'));
    expect(loads, 1);
  });
}
