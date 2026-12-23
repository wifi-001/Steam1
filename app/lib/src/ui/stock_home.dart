import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/models/steam_guard_account.dart';
import 'import_helper.dart';
import 'login_screen.dart';
import 'market/market_screen.dart';
import 'pending/confirmations_tab.dart';
import 'pending/trade_offers_tab.dart';

/// 由启动门禁在解锁后创建。只保留当前账号的页面和选择状态。
class StockHome extends ConsumerStatefulWidget {
  final List<SteamGuardAccount> accounts;
  const StockHome({super.key, required this.accounts});

  @override
  ConsumerState<StockHome> createState() => _StockHomeState();
}

class _StockHomeState extends ConsumerState<StockHome> {
  int? _selected;
  int _tab = 0;
  int _generation = 0;
  final _confirmations = GlobalKey<ConfirmationsTabState>();
  final _offers = GlobalKey<TradeOffersTabState>();

  SteamGuardAccount get _active =>
      widget.accounts.where((a) => a.steamId == _selected).firstOrNull ??
      widget.accounts.first;

  String _name(SteamGuardAccount a) {
    for (final text in [a.personaName, a.accountName]) {
      if (text != null && text.trim().isNotEmpty) return text;
    }
    return 'Steam 账号 ${widget.accounts.indexOf(a) + 1}';
  }

  void _switch(int id) {
    ScaffoldMessenger.of(context).clearSnackBars();
    setState(() {
      _selected = id;
      _generation++;
      _tab = 0;
    });
  }

  Future<void> _login([SteamGuardAccount? target]) async {
    final result = await Navigator.of(context).push<int>(
      MaterialPageRoute(
        builder: (_) => LoginScreen(
          reason: target == null || target.steamId <= 0
              ? LoginReason.add
              : LoginReason.refresh,
          account: target != null && target.steamId > 0 ? target : null,
        ),
      ),
    );
    if (mounted && result != null) _switch(result);
  }

  void _go(int index) {
    if (!mounted) return;
    if (index == _tab) {
      if (index == 2) _offers.currentState?.refresh();
      if (index == 3) _confirmations.currentState?.refresh();
      return;
    }
    setState(() => _tab = index);
  }

  Widget _accounts(SteamGuardAccount current) => ListView(
    padding: const EdgeInsets.all(16),
    children: [
      const Text(
        '我的账号',
        style: TextStyle(fontWeight: FontWeight.bold, fontSize: 20),
      ),
      const SizedBox(height: 12),
      for (final a in widget.accounts)
        Card(
          child: ListTile(
            selected: current.steamId == a.steamId,
            leading: const CircleAvatar(child: Icon(Icons.person_outline)),
            title: Text(_name(a), overflow: TextOverflow.ellipsis),
            subtitle: Text(
              '${a.session.hasTokens ? '已保存登录' : '需要登录'} · ${(a.identitySecret ?? '').isNotEmpty ? '已导入令牌' : '无确认令牌'}',
            ),
            trailing: current.steamId == a.steamId
                ? const Icon(Icons.check_circle_outline)
                : const Icon(Icons.chevron_right),
            onTap: () => _switch(a.steamId),
          ),
        ),
      const SizedBox(height: 16),
      FilledButton.icon(
        onPressed: () => _login(),
        icon: const Icon(Icons.person_add_alt),
        label: const Text('登录其他 Steam 账号'),
      ),
      OutlinedButton.icon(
        onPressed: () => importMaFileFlow(context, ref),
        icon: const Icon(Icons.file_open_outlined),
        label: const Text('导入已有令牌'),
      ),
      TextButton(
        onPressed: () => _login(current),
        child: const Text('重新登录当前账号'),
      ),
    ],
  );

  Widget _page(SteamGuardAccount a) {
    if (_tab == 4) return _accounts(a);
    if (!a.session.hasTokens || a.steamId <= 0) {
      return Center(
        child: FilledButton(
          onPressed: () => _login(a),
          child: const Text('登录 Steam 后查看'),
        ),
      );
    }
    if (_tab == 3 && (a.identitySecret ?? '').isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.verified_user_outlined, size: 52),
              const SizedBox(height: 16),
              const Text('当前账号还没有确认令牌。你也可以直接在 Steam 手机应用中核对并确认。'),
              const SizedBox(height: 12),
              OutlinedButton(
                onPressed: () => importMaFileFlow(context, ref),
                child: const Text('导入已有令牌'),
              ),
            ],
          ),
        ),
      );
    }
    if (_tab == 3) {
      return ConfirmationsTab(
        key: _confirmations,
        account: a,
        selectable: true,
      );
    }
    if (_tab == 2) {
      return TradeOffersTab(
        key: _offers,
        account: a,
        onGoToConfirmations: () => _go(3),
      );
    }
    return MarketScreen(
      account: a,
      listings: _tab == 1,
      onConfirmations: () => _go(3),
    );
  }

  @override
  Widget build(BuildContext context) {
    final a = _active;
    return Scaffold(
      backgroundColor: Colors.white,
      appBar: AppBar(
        title: Text(_name(a), overflow: TextOverflow.ellipsis),
        centerTitle: false,
        actions: [
          if (_tab == 2 || _tab == 3)
            IconButton(
              icon: const Icon(Icons.refresh),
              tooltip: '刷新',
              onPressed: () => _go(_tab),
            ),
          PopupMenuButton<int>(
            tooltip: '切换账号',
            icon: const Icon(Icons.menu),
            onSelected: _switch,
            itemBuilder: (_) => [
              for (final item in widget.accounts)
                CheckedPopupMenuItem(
                  value: item.steamId,
                  checked: a.steamId == item.steamId,
                  child: Text(_name(item)),
                ),
            ],
          ),
        ],
      ),
      body: KeyedSubtree(
        key: ValueKey((a.steamId, _generation)),
        child: _page(a),
      ),
      bottomNavigationBar: BottomNavigationBar(
        type: BottomNavigationBarType.fixed,
        currentIndex: _tab,
        onTap: _go,
        selectedItemColor: const Color(0xff50357c),
        unselectedItemColor: const Color(0xff797682),
        backgroundColor: Colors.white,
        selectedFontSize: 12,
        unselectedFontSize: 12,
        items: const [
          BottomNavigationBarItem(
            icon: Icon(Icons.inventory_2_outlined),
            label: '库存',
          ),
          BottomNavigationBarItem(
            icon: Icon(Icons.storefront_outlined),
            label: '在售',
          ),
          BottomNavigationBarItem(
            icon: Icon(Icons.swap_horiz_rounded),
            label: '报价',
          ),
          BottomNavigationBarItem(icon: Icon(Icons.task_alt), label: '确认'),
          BottomNavigationBarItem(
            icon: Icon(Icons.person_outline),
            label: '账号',
          ),
        ],
      ),
    );
  }
}
