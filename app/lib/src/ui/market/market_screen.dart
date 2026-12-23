import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../app/providers.dart';
import '../../app/responsive.dart';
import '../../app/theme.dart';
import '../../core/models/steam_guard_account.dart';
import '../../core/models/steam_item.dart';
import '../../core/protocol/inventory_client.dart';
import '../../services/auto_login.dart';
import '../../services/steam_api_client.dart' show CommunityAuthException;
import '../pending/session_retry.dart';
import 'inventory_grid.dart';
import 'sell_sheet.dart';
import '../error_text.dart';

/// Inventory browser + market listings for one account.
class MarketScreen extends ConsumerStatefulWidget {
  final SteamGuardAccount account;
  final bool? listings;
  final VoidCallback? onConfirmations;
  const MarketScreen({
    super.key,
    required this.account,
    this.listings,
    this.onConfirmations,
  });

  @override
  ConsumerState<MarketScreen> createState() => _MarketScreenState();
}

class _MarketScreenState extends ConsumerState<MarketScreen>
    with SingleTickerProviderStateMixin, SessionRetryState {
  late final TabController _tabs = TabController(length: 2, vsync: this);

  InventoryOverview? _overview;
  String? _error;
  bool _needsLogin = false; // session expired → offer sign-in, not retry
  String? _itemsError;
  InventoryGame? _game;

  // Bumped after a successful listing so the listings tab reloads itself.
  int _listingsReload = 0;

  final _items = <InventoryItem>[];
  final _assetIds = <String>{};
  bool _loadingOverview = false;
  DateTime? _refreshed;
  final _scroll = ScrollController();
  String? _lastAssetId;
  bool _moreItems = false;
  bool _loadingItems = false;
  // Bumped on game switch / refresh so an in-flight page can't append stale
  // items to the freshly cleared grid.
  int _loadGen = 0;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    if (widget.listings != true) _loadOverview();
  }

  @override
  void didUpdateWidget(MarketScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.listings == true &&
        widget.listings == false &&
        _overview == null &&
        _error == null) {
      _loadOverview();
    }
  }

  void refresh() {
    if (widget.listings == true) {
      setState(() => _listingsReload++);
    } else if (_game == null || _error != null) {
      _loadOverview();
    } else {
      _selectGame(_game!);
    }
  }

  @override
  void dispose() {
    if (widget.listings == null) _tabs.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _loadOverview() async {
    if (_loadingOverview) return;
    _loadingOverview = true;
    setState(() {
      _error = null;
      _needsLogin = false;
    });
    try {
      // Make sure the session is fresh before hitting the community
      // endpoints. A refresh failure (expired login, no stored password,
      // needs an interactive email code, ...) must not fall through to an
      // inventory fetch that would just come back empty and be mistaken for
      // "no items".
      final outcome = await ref
          .read(autoLoginProvider)
          .ensureSession(widget.account);
      if (!mounted) return;
      if (outcome != AutoLoginOutcome.ok) {
        // The session can't be refreshed silently (expired, no stored password,
        // or a code-only import that was never signed in) — offer sign-in, not
        // a pointless retry.
        if (mounted) {
          setState(() {
            _error = AppLocalizations.of(context).sessionExpired;
            _needsLogin = true;
          });
        }
        return;
      }
      final ov = await ref
          .read(inventoryClientProvider)
          .overview(widget.account);
      if (!mounted) return;
      setState(() => _overview = ov);
      if (ov.games.isNotEmpty) {
        _selectGame(
          ov.games.firstWhere(
            (g) => g.appid == (_game?.appid ?? 730),
            orElse: () => ov.games.first,
          ),
        );
      }
    } on CommunityAuthException {
      // The session died between the ensureSession pre-check and the fetch —
      // same routing as the pre-check failure: sign-in, not a raw exception.
      if (mounted) {
        setState(() {
          _error = AppLocalizations.of(context).sessionExpired;
          _needsLogin = true;
        });
      }
    } catch (e) {
      if (mounted) {
        final l = AppLocalizations.of(context);
        setState(() => _error = describeError(l, e));
      }
    } finally {
      _loadingOverview = false;
    }
  }

  Future<void> _selectGame(InventoryGame g) async {
    setState(() {
      _game = g;
      _items.clear();
      _assetIds.clear();
      _refreshed = null;
      _lastAssetId = null;
      _moreItems = false;
      _itemsError = null;
      _loadGen++; // discard any in-flight page
      _loadingItems = false;
    });
    await _loadItems();
  }

  Future<void> _loadItems() async {
    if (_loadingItems || _game == null) return;
    final gen = _loadGen;
    setState(() {
      _loadingItems = true;
      _itemsError = null;
    });
    try {
      final page = await ref
          .read(inventoryClientProvider)
          .items(
            widget.account,
            _game!.appid,
            _game!.contextId,
            startAssetId: _lastAssetId,
          );
      if (!mounted || gen != _loadGen) return; // stale page — drop it
      setState(() {
        for (final it in page.items) {
          if (it.assetId.isNotEmpty && _assetIds.add(it.assetId)) {
            _items.add(it);
          }
        }
        _moreItems =
            page.more &&
            page.lastAssetId != null &&
            page.lastAssetId != _lastAssetId;
        _lastAssetId = page.lastAssetId;
        _refreshed = DateTime.now();
      });
    } on CommunityAuthException {
      // Session died mid-browse: route to the overview's sign-in affordance
      // instead of echoing a raw exception into the items pane.
      if (mounted && gen == _loadGen) {
        setState(() {
          _error = AppLocalizations.of(context).sessionExpired;
          _needsLogin = true;
        });
      }
    } catch (e) {
      // Keep already-loaded items; surface the error only when there is
      // nothing to show (the scroll listener retries pagination naturally).
      if (mounted && gen == _loadGen) {
        final l = AppLocalizations.of(context);
        setState(() => _itemsError = describeError(l, e));
      }
    } finally {
      if (mounted && gen == _loadGen) setState(() => _loadingItems = false);
    }
  }

  void _onScroll() {
    if (_scroll.hasClients &&
        _itemsError == null &&
        _moreItems &&
        !_loadingItems &&
        _scroll.position.pixels > _scroll.position.maxScrollExtent - 600) {
      _loadItems();
    }
  }

  Future<void> _openSell(InventoryItem item, List<String> assetIds) async {
    final ov = _overview;
    if (ov == null || assetIds.isEmpty || !item.marketable) return;
    if (identical(ov.wallet, WalletInfo.fallback) || ov.wallet.currency <= 0) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('未获取到钱包币种与手续费，请重新加载库存后再上架')));
      return;
    }
    var needsConfirmation = false;
    final listed = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => SellSheet(
        account: widget.account,
        item: item,
        assetIds: List.of(assetIds),
        initialQuantity: assetIds.length,
        onNeedsConfirmation: () => needsConfirmation = true,
        wallet: ov.wallet,
      ),
    );
    if (listed == true && mounted) {
      // A listing was created — tell the listings tab to reload itself.
      setState(() => _listingsReload++);
      if (_game != null) _selectGame(_game!);
      if (needsConfirmation && widget.onConfirmations != null) {
        final go = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('上架已提交，等待确认'),
            content: Text(
              '请在确认页或 Steam 手机应用核对「${item.name}」的价格和数量。出售期间物品无法使用或交易。',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('稍后处理'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('前往确认'),
              ),
            ],
          ),
        );
        if (mounted && go == true) widget.onConfirmations!();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    if (widget.listings != null) {
      return Column(
        children: [
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              onPressed: refresh,
              icon: const Icon(Icons.refresh, size: 17),
              label: Text(
                widget.listings!
                    ? '刷新在售'
                    : _refreshed == null
                    ? '刷新库存'
                    : '上次刷新：${_refreshed.toString().substring(0, 19)}',
              ),
            ),
          ),
          Expanded(
            child: IndexedStack(
              index: widget.listings! ? 1 : 0,
              children: [
                _inventoryTab(l),
                if (widget.listings!)
                  _MyListingsTab(
                    account: widget.account,
                    reload: _listingsReload,
                  )
                else
                  const SizedBox.shrink(),
              ],
            ),
          ),
        ],
      );
    }
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.account.accountName ?? l.actionMarket),
        actions: [
          // Visible refresh so desktop/mouse users aren't stuck without
          // pull-to-refresh.
          IconButton(
            tooltip: l.commonRefresh,
            icon: const Icon(Icons.refresh),
            onPressed: () {
              // Reload the current game's items (keeps the selection) or the
              // whole overview when nothing is loaded yet.
              final g = _game;
              if (g == null) {
                _loadOverview();
              } else {
                _selectGame(g);
              }
              setState(() => _listingsReload++);
            },
          ),
        ],
        bottom: TabBar(
          controller: _tabs,
          tabs: [
            Tab(text: l.marketTabInventory),
            Tab(text: l.marketTabListings),
          ],
        ),
      ),
      body: TabBarView(
        controller: _tabs,
        children: [
          _inventoryTab(l),
          _MyListingsTab(account: widget.account, reload: _listingsReload),
        ],
      ),
    );
  }

  Widget _inventoryTab(AppLocalizations l) {
    if (_error != null) {
      return _Centered(
        text: _error!,
        // A successful sign-in refreshes the session (and, for a code-only
        // import, fills in the real SteamID) before the reload.
        action: _needsLogin
            ? FilledButton(
                onPressed: () => signInThen(widget.account, _loadOverview),
                child: Text(l.loginButton),
              )
            : TextButton(onPressed: _loadOverview, child: Text(l.commonRetry)),
      );
    }
    final ov = _overview;
    if (ov == null) {
      return const Center(child: CircularProgressIndicator());
    }
    return Column(
      children: [
        _gamePicker(ov.games),
        Expanded(child: _itemGrid(l)),
      ],
    );
  }

  Widget _gamePicker(List<InventoryGame> games) {
    final t = Theme.of(context).extension<AvaTokens>()!;
    return SizedBox(
      height: context.r(64),
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: context.rInsets(h: 12, v: 10),
        itemCount: games.length,
        separatorBuilder: (_, _) => SizedBox(width: context.r(8)),
        itemBuilder: (context, i) {
          final g = games[i];
          final selected =
              _game?.appid == g.appid && _game?.contextId == g.contextId;
          return InkWell(
            onTap: () => _selectGame(g),
            borderRadius: BorderRadius.circular(t.radiusSm),
            child: Container(
              padding: context.rInsets(h: 10, v: 6),
              decoration: BoxDecoration(
                color: selected ? t.panel2 : Colors.transparent,
                borderRadius: BorderRadius.circular(t.radiusSm),
                border: Border.all(
                  color: selected ? t.accent : t.line,
                  width: t.borderWidth,
                ),
              ),
              child: Row(
                children: [
                  if (g.iconUrl.isNotEmpty)
                    ClipRRect(
                      borderRadius: BorderRadius.circular(t.radiusSm),
                      child: Image.network(
                        g.iconUrl,
                        width: context.r(28),
                        height: context.r(28),
                        cacheWidth: context.rCache(28),
                        fit: BoxFit.cover,
                        errorBuilder: (_, _, _) => const SizedBox.shrink(),
                      ),
                    ),
                  SizedBox(width: context.r(8)),
                  Text(
                    '${g.name}  ',
                    style: TextStyle(
                      color: selected ? t.text : t.muted,
                      fontSize: context.r(13),
                    ),
                  ),
                  Text(
                    '${g.itemCount}',
                    style: TextStyle(color: t.accent, fontSize: context.r(12)),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _itemGrid(AppLocalizations l) {
    if (_items.isEmpty) {
      if (_loadingItems) {
        return const Center(child: CircularProgressIndicator());
      }
      if (_itemsError != null) {
        return _Centered(
          text: '${l.commonError}: $_itemsError',
          action: TextButton(onPressed: _loadItems, child: Text(l.commonRetry)),
        );
      }
      return _Centered(text: l.marketNoItems);
    }
    return InventoryGrid(
      key: ValueKey(_loadGen),
      items: _items,
      controller: _scroll,
      loading: _loadingItems,
      hasMore: _moreItems,
      loadMore: _loadItems,
      onSell: _openSell,
      priceOf: (item) => ref
          .read(marketClientProvider)
          .priceOverview(
            item.appid,
            item.marketHashName,
            _overview!.wallet.currency,
          ),
    );
  }
}

class _MyListingsTab extends ConsumerStatefulWidget {
  final SteamGuardAccount account;

  /// Bumped by the parent (new listing created / appbar refresh) to reload.
  final int reload;
  const _MyListingsTab({required this.account, this.reload = 0});

  @override
  ConsumerState<_MyListingsTab> createState() => _MyListingsTabState();
}

class _MyListingsTabState extends ConsumerState<_MyListingsTab> {
  late Future<List<MarketListing>> _future;

  @override
  void initState() {
    super.initState();
    _future = _load();
  }

  @override
  void didUpdateWidget(_MyListingsTab old) {
    super.didUpdateWidget(old);
    if (old.reload != widget.reload) _refresh();
  }

  Future<List<MarketListing>> _load() =>
      ref.read(marketClientProvider).myListings(widget.account);

  void _refresh() => setState(() => _future = _load());

  /// Wraps empty/error states in a scrollable RefreshIndicator so they can
  /// still be pulled to refresh (list content gets its own indicator below).
  Widget _refreshable(Widget child) => RefreshIndicator(
    onRefresh: () async => _refresh(),
    child: LayoutBuilder(
      builder: (context, c) => ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        children: [SizedBox(height: c.maxHeight, child: child)],
      ),
    ),
  );

  Future<void> _cancel(MarketListing l) async {
    final proceed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('确认撤单？'),
        content: Text(l.name),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('返回'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('撤单'),
          ),
        ],
      ),
    );
    if (!mounted || proceed != true) return;
    bool ok;
    try {
      ok = await ref
          .read(marketClientProvider)
          .cancel(widget.account, l.listingId);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('撤单结果未知，请刷新在售核对')));
      }
      return;
    }
    if (!mounted) return;
    final loc = AppLocalizations.of(context);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(ok ? loc.marketCancelled : loc.commonError)),
    );
    if (ok) _refresh();
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final t = Theme.of(context).extension<AvaTokens>()!;
    return FutureBuilder<List<MarketListing>>(
      future: _future,
      builder: (context, snap) {
        if (snap.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snap.hasError) {
          // A stale session reads as "session expired", not a raw exception;
          // re-auth lives on the overview, so retry is still the action here.
          return _refreshable(
            _Centered(
              text: snap.error is CommunityAuthException
                  ? l.sessionExpired
                  : '${l.commonError}: ${snap.error}',
              action: TextButton(
                onPressed: _refresh,
                child: Text(l.commonRetry),
              ),
            ),
          );
        }
        final listings = snap.data ?? const <MarketListing>[];
        if (listings.isEmpty) {
          return _refreshable(_Centered(text: l.marketNoListings));
        }
        return RefreshIndicator(
          onRefresh: () async => _refresh(),
          child: ListView.separated(
            padding: context.rSafeInsets(all: 12),
            itemCount: listings.length,
            separatorBuilder: (_, _) =>
                Divider(color: t.line, height: context.r(1)),
            itemBuilder: (context, i) {
              final lst = listings[i];
              return ListTile(
                leading: lst.iconUrl.isEmpty
                    ? null
                    : Image.network(
                        lst.iconUrl,
                        width: context.r(40),
                        cacheWidth: context.rCache(40),
                      ),
                title: Text(
                  lst.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  '${l.marketBuyerPays}: ${_money(lst.buyerPrice)}',
                  style: TextStyle(color: t.accent),
                ),
                trailing: IconButton(
                  tooltip: l.marketCancel,
                  icon: Icon(Icons.close, color: t.bad),
                  onPressed: () => _cancel(lst),
                ),
              );
            },
          ),
        );
      },
    );
  }

  String _money(int minor) => (minor / 100).toStringAsFixed(2);
}

class _Centered extends StatelessWidget {
  final String text;
  final Widget? action;
  const _Centered({required this.text, this.action});
  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: context.rInsets(all: 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(text, textAlign: TextAlign.center),
          if (action != null) ...[const SizedBox(height: 12), action!],
        ],
      ),
    ),
  );
}
