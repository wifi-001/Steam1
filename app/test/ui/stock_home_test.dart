import 'package:ava/l10n/app_localizations.dart';
import 'package:ava/src/app/providers.dart';
import 'package:ava/src/app/theme.dart';
import 'package:ava/src/core/models/confirmation.dart';
import 'package:ava/src/core/models/session_data.dart';
import 'package:ava/src/core/models/steam_guard_account.dart';
import 'package:ava/src/core/models/steam_item.dart';
import 'package:ava/src/core/protocol/confirmations_client.dart';
import 'package:ava/src/core/protocol/inventory_client.dart';
import 'package:ava/src/services/auto_login.dart';
import 'package:ava/src/services/steam_api_client.dart';
import 'package:ava/src/ui/login_screen.dart';
import 'package:ava/src/ui/market/market_screen.dart';
import 'package:ava/src/ui/stock_home.dart';
import 'package:ava/src/ui/welcome_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _Offline extends AutoLogin {
  _Offline() : super(SteamApiClient());
  @override
  Future<AutoLoginOutcome> ensureSession(SteamGuardAccount account) async =>
      AutoLoginOutcome.ok;
}

class _Inventory extends InventoryClient {
  _Inventory() : super(SteamApiClient());
  final requests = <int>[];
  @override
  Future<InventoryOverview> overview(SteamGuardAccount account) async {
    requests.add(account.steamId);
    return const InventoryOverview([], WalletInfo.fallback);
  }
}

class _Confirmations extends ConfirmationsClient {
  _Confirmations() : super(SteamApiClient());
  @override
  Future<List<Confirmation>> fetch(SteamGuardAccount account) async => [
    for (final code in [2, 3, 6])
      Confirmation.fromJson({
        'id': '$code',
        'type': code,
        'headline': '项目 $code',
        'summary': ['测试价格'],
      }),
  ];
}

class _Plain extends SkinSpecController {
  @override
  build() => null;
}

Widget _app(Widget child, _Inventory inventory) => ProviderScope(
  overrides: [
    inventoryClientProvider.overrideWithValue(inventory),
    autoLoginProvider.overrideWithValue(_Offline()),
    confirmationsClientProvider.overrideWithValue(_Confirmations()),
    skinSpecProvider.overrideWith(_Plain.new),
  ],
  child: MaterialApp(
    theme: buildAvaTheme(AvaThemeVariant.light),
    locale: const Locale('zh'),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: child,
  ),
);

SteamGuardAccount _account(int n) => SteamGuardAccount(
  accountName: '测试$n',
  session: SessionData(steamId: n, accessToken: 'fixture'),
  identitySecret: n == 1 ? 'fixture' : null,
);

void main() {
  testWidgets('未登录入口分离：可以直接登录，不需要输入 ID 或绑定令牌', (tester) async {
    await tester.pumpWidget(_app(const WelcomeScreen(), _Inventory()));
    await tester.pump();
    expect(find.text('导入已有令牌'), findsOneWidget);
    await tester.tap(find.text('登录 Steam'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(LoginScreen), findsOneWidget);
    expect(find.byType(TextField), findsNWidgets(2));
    expect(find.textContaining('SteamID'), findsNothing);
    expect(find.byType(Checkbox), findsNothing);
  });

  testWidgets('五栏导航：首次打开请求当前账号，切换后只请求新账号', (tester) async {
    final inventory = _Inventory();
    await tester.pumpWidget(
      _app(StockHome(accounts: [_account(1), _account(2)]), inventory),
    );
    await tester.pumpAndSettle();
    expect(find.byType(MarketScreen), findsOneWidget);
    expect(inventory.requests, [1]);
    final nav = tester.widget<BottomNavigationBar>(
      find.byType(BottomNavigationBar),
    );
    expect(nav.items.map((e) => e.label), ['库存', '在售', '报价', '确认', '账号']);
    await tester.tap(find.text('账号'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('测试2'));
    await tester.pumpAndSettle();
    expect(inventory.requests, [1, 2]);
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(find.textContaining('没有确认令牌'), findsOneWidget);
    expect(find.byType(Checkbox), findsNothing);
  });

  testWidgets('勾选后才有批量栏；只复核选中项目，排除账号安全请求', (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      _app(StockHome(accounts: [_account(1)]), _Inventory()),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(find.byType(Checkbox), findsNWidgets(2));
    expect(find.text('项目 6'), findsNothing);
    expect(find.text('批量确认'), findsNothing);
    await tester.tap(find.byType(Checkbox).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('批量确认'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.textContaining('项目 2'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.textContaining('项目 3'),
      ),
      findsNothing,
    );
    await tester.tap(find.text('返回'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(Checkbox).last);
    await tester.pumpAndSettle();
    expect(find.text('全选 2'), findsOneWidget);
    await tester.tap(find.byTooltip('刷新'));
    await tester.pumpAndSettle();
    expect(find.text('批量确认'), findsNothing);
  });
}
