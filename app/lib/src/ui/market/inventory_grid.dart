import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/responsive.dart';
import '../../app/theme.dart';
import '../../core/models/steam_item.dart';

// 一次选择仅对应当前账号的一份库存快照。单个 assetId 的 amount 即使大于
// 1，也不能复制为多个可提交的 ID；这里只拆分有独立 ID 的物品。
typedef _Asset = (int, String, String);

_Asset _identity(InventoryItem i) => (i.appid, i.contextId, i.assetId);

Object _kind(InventoryItem i) => (
  i.appid,
  i.contextId,
  i.classId,
  i.instanceId,
  i.marketHashName,
  i.marketable,
  i.tradable,
  i.publisherFeePct,
);

class InventorySelection {
  final _picked = <_Asset>{};
  final _cuts = <_Asset, int>{};
  int _sequence = 0;
  bool merged = false;

  int get count => _picked.length;
  bool contains(InventoryItem item) => _picked.contains(_identity(item));

  void toggleMerge() {
    merged = !merged;
    _cuts.clear();
  }

  void toggle(List<InventoryItem> group) {
    final ids = group.map(_identity);
    if (group.every(contains)) {
      _picked.removeAll(ids);
    } else {
      _picked.addAll(ids);
    }
  }

  void split(List<InventoryItem> group, int quantity) {
    if (!merged || quantity < 1 || quantity >= group.length) {
      throw ArgumentError.value(quantity, 'quantity');
    }
    final cut = ++_sequence;
    for (final (index, item) in group.indexed) {
      final key = _identity(item);
      if (index < quantity) {
        _cuts[key] = cut;
        _picked.add(key);
      } else {
        _picked.remove(key);
      }
    }
  }

  List<List<InventoryItem>> groups(
    Iterable<InventoryItem> items, {
    bool forSale = false,
  }) {
    final groups = <Object, List<InventoryItem>>{};
    final seen = <_Asset>{};
    for (final item in items) {
      final id = _identity(item);
      if (!seen.add(id)) continue;
      if (forSale && (!contains(item) || !item.marketable)) continue;
      final Object key = merged || forSale ? (_kind(item), _cuts[id] ?? 0) : id;
      (groups[key] ??= []).add(item);
    }
    return groups.values.toList();
  }
}

class InventoryGrid extends StatefulWidget {
  final List<InventoryItem> items;
  final ScrollController controller;
  final bool loading;
  final bool hasMore;
  final VoidCallback loadMore;
  final Future<void> Function(InventoryItem item, List<String> assetIds) onSell;
  final Future<MarketPrice?> Function(InventoryItem item)? priceOf;

  const InventoryGrid({
    super.key,
    required this.items,
    required this.controller,
    required this.loading,
    required this.hasMore,
    required this.loadMore,
    required this.onSell,
    this.priceOf,
  });

  @override
  State<InventoryGrid> createState() => _InventoryGridState();
}

enum _Filter { all, marketable, tradable, unmarketable }

enum _Order { inventory, priceLow, priceHigh, count, name }

// 仅用于同一钱包下的参考价排序，不会把推断的金额用于定价或上架。
// 末尾一至两位视为小数；三位分组支持不同地区的千分位和空格。
int? inventorySortPrice(String? value) {
  if (value == null) return null;
  final match = RegExp(
    r'''^[^0-9+\-]*([0-9][0-9\s\u00a0\u202f.,'’]*)(?:[^0-9+\-]*)$''',
  ).firstMatch(value);
  if (match == null) return null;
  var number = match[1]!.trim();
  final fraction = RegExp(r'[.,]([0-9]{1,2})$').firstMatch(number);
  if (fraction != null) number = number.substring(0, fraction.start);
  if (!RegExp(
    r'''^(?:[0-9]+|[0-9]{1,3}(?:[.,\s\u00a0\u202f'’][0-9]{3})+)$''',
  ).hasMatch(number)) {
    return null;
  }
  final whole = number.replaceAll(RegExp('[^0-9]'), '');
  return int.tryParse(whole + (fraction?[1] ?? '').padRight(2, '0'));
}

class _InventoryGridState extends State<InventoryGrid> {
  final _selection = InventorySelection();
  final _search = TextEditingController();
  final _prices = <(int, String), ({String text, int? sort})>{};
  static const _filterNames = ['全部', '可出售', '可交易', '不可出售'];
  static const _orderNames = ['默认', '价格 ↑', '价格 ↓', '数量 ↓', '名称'];
  _Filter _filter = _Filter.all;
  _Order _order = _Order.inventory;
  String _query = '';
  bool _selling = false;
  bool _querying = false;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _change(VoidCallback change) {
    setState(change);
    if (widget.controller.hasClients) widget.controller.jumpTo(0);
  }

  bool _matches(InventoryItem item) {
    if (_filter == _Filter.marketable && !item.marketable) return false;
    if (_filter == _Filter.unmarketable && item.marketable) return false;
    if (_filter == _Filter.tradable && !item.tradable) return false;
    return _query.isEmpty ||
        item.name.toLowerCase().contains(_query) ||
        item.marketHashName.toLowerCase().contains(_query) ||
        item.assetId.contains(_query);
  }

  void _notice(String text) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _split(List<InventoryItem> group) async {
    final n = await showDialog<int>(
      context: context,
      builder: (_) => _SplitDialog(name: group.first.name, count: group.length),
    );
    if (n == null || !mounted) return;
    setState(() => _selection.split(group, n));
  }

  // 仅在明确点击查询时访问市场，不在滚动/重绘时批量请求。
  Future<void> _quote(InventoryItem item) async {
    final getPrice = widget.priceOf;
    if (_querying || getPrice == null) return;
    setState(() => _querying = true);
    try {
      final result = await getPrice(item);
      if (!mounted) return;
      final text = result?.lowest ?? result?.median;
      if (text == null || text.isEmpty) {
        _notice('暂时没有市场参考价');
      } else {
        _prices[(item.appid, item.marketHashName)] = (
          text: text,
          sort: inventorySortPrice(text),
        );
      }
    } catch (_) {
      if (mounted) _notice('查询失败，请稍后重试');
    } finally {
      if (mounted) setState(() => _querying = false);
    }
  }

  Future<void> _sell() async {
    if (_selling) return;
    // 卖出回调只处理当前可见、已选可出售的真实条目；不可静默带入隐藏项。
    final visible = widget.items
        .where(_matches)
        .where(_selection.contains)
        .toList();
    if (visible.length != _selection.count) {
      _notice('有选中的饰品被筛选隐藏，请先清除搜索和筛选');
      return;
    }
    if (visible.any((i) => !i.marketable)) {
      _notice('包含不可出售的饰品，请先取消勾选');
      return;
    }
    final groups = _selection.groups(visible, forSale: true);
    if (groups.isEmpty) return;
    setState(() => _selling = true);
    try {
      final group = groups.length == 1
          ? groups.single
          : await showModalBottomSheet<List<InventoryItem>>(
              context: context,
              builder: (context) => SafeArea(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const ListTile(
                      title: Text('选择本次上架的饰品'),
                      subtitle: Text('每次为一组同款饰品定价，不会同时提交其他组。'),
                    ),
                    Flexible(
                      child: ListView.builder(
                        shrinkWrap: true,
                        itemCount: groups.length,
                        itemBuilder: (context, i) {
                          final row = groups[i];
                          return ListTile(
                            title: Text(row.first.name),
                            subtitle: Text('首件 ID：${row.first.assetId}'),
                            trailing: Text('× ${row.length}'),
                            onTap: () => Navigator.pop(context, row),
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
            );
      if (!mounted || group == null) return;
      await widget.onSell(group.first, group.map((i) => i.assetId).toList());
    } finally {
      if (mounted) setState(() => _selling = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).extension<AvaTokens>()!;
    final groups = _selection.groups(widget.items.where(_matches));
    if (_order == _Order.priceLow || _order == _Order.priceHigh) {
      final positions = {for (final (i, group) in groups.indexed) group: i};
      int? price(InventoryItem item) => item.marketable
          ? _prices[(item.appid, item.marketHashName)]?.sort
          : null;
      groups.sort((a, b) {
        final left = price(a.first);
        final right = price(b.first);
        if (left == right) return positions[a]!.compareTo(positions[b]!);
        if (left == null) return 1;
        if (right == null) return -1;
        return _order == _Order.priceLow
            ? left.compareTo(right)
            : right.compareTo(left);
      });
    } else if (_order == _Order.count) {
      groups.sort((a, b) => b.length.compareTo(a.length));
    } else if (_order == _Order.name) {
      groups.sort((a, b) => a.first.name.compareTo(b.first.name));
    }
    final visible = groups.expand((g) => g).toList();
    final picked = visible.where(_selection.contains).length;
    final bool? checked = picked == 0
        ? false
        : picked == visible.length
        ? true
        : null;
    final footer = widget.loading || widget.hasMore;
    final compact = MediaQuery.viewInsetsOf(context).bottom > 0;
    return Column(
      children: [
        Padding(
          padding: context.rInsets(h: 12, bottom: 8),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _search,
                  textInputAction: TextInputAction.search,
                  onChanged: (s) =>
                      _change(() => _query = s.trim().toLowerCase()),
                  decoration: InputDecoration(
                    hintText: '搜索饰品',
                    isDense: true,
                    filled: true,
                    fillColor: t.panel2,
                    border: OutlineInputBorder(
                      borderSide: BorderSide.none,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    suffixIcon: _search.text.isEmpty
                        ? const Icon(Icons.search)
                        : IconButton(
                            tooltip: '清除搜索',
                            onPressed: () => _change(() {
                              _search.clear();
                              _query = '';
                            }),
                            icon: const Icon(Icons.close),
                          ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              PopupMenuButton<_Order>(
                tooltip: '排序',
                initialValue: _order,
                onSelected: (v) {
                  _change(() => _order = v);
                  if ((v == _Order.priceLow || v == _Order.priceHigh) &&
                      _prices.isEmpty) {
                    _notice('点卡片右下角查价；未查价的物品排在最后');
                  }
                },
                itemBuilder: (_) => [
                  for (final v in _Order.values)
                    PopupMenuItem(value: v, child: Text(_orderNames[v.index])),
                ],
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        _orderNames[_order.index],
                        style: TextStyle(color: t.text, fontSize: 13),
                      ),
                      Icon(Icons.unfold_more, size: 18, color: t.muted),
                    ],
                  ),
                ),
              ),
              PopupMenuButton<_Filter>(
                tooltip: '筛选',
                initialValue: _filter,
                icon: Icon(
                  Icons.filter_alt_outlined,
                  color: _filter == _Filter.all ? t.muted : t.accent,
                ),
                onSelected: (v) => _change(() => _filter = v),
                itemBuilder: (_) => [
                  for (final v in _Filter.values)
                    PopupMenuItem(value: v, child: Text(_filterNames[v.index])),
                ],
              ),
            ],
          ),
        ),
        Expanded(
          child: CustomScrollView(
            controller: widget.controller,
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            slivers: [
              if (groups.isEmpty)
                const SliverToBoxAdapter(
                  child: Center(
                    child: Padding(
                      padding: EdgeInsets.all(20),
                      child: Text('没有匹配的饰品'),
                    ),
                  ),
                ),
              SliverPadding(
                padding: context.rInsets(h: 12, bottom: 10),
                sliver: SliverGrid.builder(
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 2,
                    crossAxisSpacing: context.r(10),
                    mainAxisSpacing: context.r(10),
                    mainAxisExtent:
                        context.r(132) +
                        MediaQuery.textScalerOf(context).scale(55),
                  ),
                  itemCount: groups.length,
                  itemBuilder: (_, i) {
                    final group = groups[i];
                    final item = group.first;
                    final price = _prices[(item.appid, item.marketHashName)];
                    return _InventoryCard(
                      key: ValueKey(_identity(item)),
                      item: item,
                      count: group.length,
                      selected: group.where(_selection.contains).length,
                      onTap: () => setState(() => _selection.toggle(group)),
                      onSplit: () => _split(group),
                      price: price?.text,
                      onQuote:
                          widget.priceOf != null &&
                              item.marketable &&
                              item.marketHashName.isNotEmpty &&
                              !_querying
                          ? () => _quote(item)
                          : null,
                    );
                  },
                ),
              ),
              if (footer)
                SliverToBoxAdapter(
                  child: Center(
                    child: widget.loading
                        ? const Padding(
                            padding: EdgeInsets.all(12),
                            child: CircularProgressIndicator(),
                          )
                        : TextButton(
                            onPressed: widget.loadMore,
                            child: Text('加载更多 · 已读取 ${widget.items.length} 件'),
                          ),
                  ),
                ),
            ],
          ),
        ),
        if (!compact)
          Container(
            padding: context.rInsets(h: 12, v: 6),
            decoration: BoxDecoration(
              color: t.panel,
              border: Border(top: BorderSide(color: t.line)),
            ),
            child: SafeArea(
              top: false,
              child: Row(
                children: [
                  InkWell(
                    onTap: visible.isEmpty
                        ? null
                        : () => setState(() => _selection.toggle(visible)),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Checkbox(
                          value: checked,
                          tristate: true,
                          visualDensity: VisualDensity.compact,
                          onChanged: visible.isEmpty
                              ? null
                              : (_) =>
                                    setState(() => _selection.toggle(visible)),
                        ),
                        Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              '全选',
                              style: TextStyle(fontSize: context.r(14)),
                            ),
                            if (_selection.count > 0)
                              Text(
                                '已选${_selection.count}',
                                style: TextStyle(
                                  color: t.accent,
                                  fontSize: context.r(11),
                                ),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => _change(_selection.toggleMerge),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 5),
                      ),
                      child: FittedBox(
                        child: Text(_selection.merged ? '取消合并' : '合并饰品'),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: FilledButton(
                      onPressed: _selection.count == 0 || _selling
                          ? null
                          : _sell,
                      style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 5),
                      ),
                      child: const Text('上架'),
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

class _InventoryCard extends StatelessWidget {
  final InventoryItem item;
  final int count;
  final int selected;
  final String? price;
  final VoidCallback onTap;
  final VoidCallback onSplit;
  final VoidCallback? onQuote;

  const _InventoryCard({
    super.key,
    required this.item,
    required this.count,
    required this.selected,
    required this.price,
    required this.onTap,
    required this.onSplit,
    this.onQuote,
  });

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).extension<AvaTokens>()!;
    final marked = selected > 0;
    final quote = item.marketable && item.marketHashName.isNotEmpty;
    const placeholder = Center(
      child: Icon(Icons.inventory_2_outlined, size: 38),
    );
    return Material(
      color: t.panel,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        side: BorderSide(
          width: marked ? 2 : 1,
          color: marked ? t.accent : t.line,
        ),
        borderRadius: BorderRadius.circular(10),
      ),
      child: InkWell(
        onTap: onTap,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  ColoredBox(
                    color: t.panel2,
                    child: item.iconUrl.isEmpty
                        ? placeholder
                        : Image.network(
                            item.iconUrl,
                            cacheWidth: context.rCache(180),
                            fit: BoxFit.contain,
                            errorBuilder: (_, _, _) => placeholder,
                          ),
                  ),
                  if (count > 1)
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: Material(
                        color: const Color(0xbd171320),
                        child: InkWell(
                          key: ValueKey('split-${item.assetId}'),
                          onTap: onSplit,
                          child: Semantics(
                            hint: '点按拆分数量',
                            child: SizedBox(
                              height: 36,
                              child: Center(
                                child: Text(
                                  item.marketable
                                      ? '可出售 $count 件'
                                      : '数量 $count 件',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 13,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  if (marked)
                    Positioned(
                      top: 7,
                      right: 7,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: t.accent,
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.all(4),
                          child: selected == count
                              ? Icon(Icons.check, size: 16, color: t.bg)
                              : Text(
                                  '$selected / $count',
                                  style: TextStyle(color: t.bg, fontSize: 11),
                                ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 7, 10, 0),
              child: Text(
                item.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: t.text,
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      quote
                          ? price ?? '参考价 —'
                          : item.marketable
                          ? '可出售'
                          : '不可出售',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        color: price == null ? t.muted : t.accent,
                      ),
                    ),
                  ),
                  if (quote)
                    IconButton(
                      tooltip: '查询市场价',
                      onPressed: onQuote,
                      constraints: const BoxConstraints.tightFor(
                        width: 36,
                        height: 38,
                      ),
                      padding: EdgeInsets.zero,
                      icon: const Icon(Icons.show_chart, size: 20),
                    )
                  else
                    const SizedBox(height: 38),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SplitDialog extends StatefulWidget {
  final String name;
  final int count;
  const _SplitDialog({required this.name, required this.count});

  @override
  State<_SplitDialog> createState() => _SplitDialogState();
}

class _SplitDialogState extends State<_SplitDialog> {
  int? _count;

  @override
  Widget build(BuildContext context) {
    final n = _count;
    final valid = n != null && n > 0 && n < widget.count;
    return AlertDialog(
      scrollable: true,
      title: const Text('拆分数量'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('${widget.name} × ${widget.count}'),
          const SizedBox(height: 12),
          TextField(
            autofocus: true,
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            onChanged: (s) => setState(() => _count = int.tryParse(s)),
            decoration: InputDecoration(
              hintText: '1 至 ${widget.count - 1}',
              errorText: n != null && !valid
                  ? '请输入 1 到 ${widget.count - 1} 的整数'
                  : null,
            ),
          ),
          const SizedBox(height: 10),
          Text(
            valid ? '选中 $n 件，原组保留 ${widget.count - n} 件' : '自动选中拆出部分，原组不勾选。',
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: valid ? () => Navigator.pop(context, n) : null,
          child: const Text('确定'),
        ),
      ],
    );
  }
}
