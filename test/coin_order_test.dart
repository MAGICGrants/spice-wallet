// Every list has the coins in one order, by chain name with a chain's tokens
// right after it; and a coin page's View All opens History on that chain alone,
// its tokens included.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:wallet_bitcoin/screenshots.dart';
import 'package:wallet_domain/screenshots.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_ethereum/screenshots.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';

import 'package:spice_wallet/l10n/app_localizations.dart';
import 'package:spice_wallet/models/fiat_rate_model.dart';
import 'package:spice_wallet/screens/history.dart';
import 'package:spice_wallet/util/coin_assets.dart';
import 'package:spice_wallet/wallet_core_glue.dart';
import 'package:spice_wallet/widgets/ui/ui.dart' show WalletUiLocalizations;

SampleActivity _received(double fiat, {int decimals = 18}) => SampleActivity(
  decimals: decimals,
  price: 1,
  balance: '100',
  fee: '0',
  height: 1000000,
  blockTime: const Duration(minutes: 10),
  counterparty: 'someone',
  txs: [SampleTx(daysAgo: 2, at: (12, 0), incoming: true, fiat: fiat)],
);

void main() {
  late WalletManager samples;

  setUp(() async {
    SharedPreferencesService.store = MemoryPreferenceStore();
    WalletAppConfig.install(WalletAppConfig.spice);
    // Made here because a wallet's timers start with it, and a widget test may
    // leave none.
    samples = WalletManager(
      coins: () => [
        SampleBitcoinWallet(_received(11, decimals: 8)),
        SampleEthereumWallet(_received(22)),
        SampleDaiWallet(_received(33)),
      ],
    );
    for (final wallet in samples.allWallets) {
      await wallet.loadTxHistory(persistCount: false);
    }
  });
  tearDown(() {
    WalletAppConfig.resetForTesting();
    SharedPreferencesService.resetForTesting();
  });

  test('the coins are listed by chain name, each with its tokens after it', () {
    final manager = WalletManager(coins: buildCoins);
    expect([for (final w in listedCoins(manager)) w.coinSymbol], ['BTC', 'ETH', 'DAI', 'XMR']);
  });

  testWidgets("View All opens History on the coin's chain, with its tokens", (tester) async {
    await tester.binding.setSurfaceSize(const Size(1400, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<WalletManager>.value(value: samples),
          ChangeNotifierProvider<AddressLabelModel>(
            create: (_) => AddressLabelModel(read: () async => [], write: (_) async {}),
          ),
          ChangeNotifierProvider<FiatRateModel>(create: (_) => FiatRateModel()),
        ],
        child: MaterialApp(
          localizationsDelegates: const [
            ...AppLocalizations.localizationsDelegates,
            WalletUiLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          onGenerateRoute: (settings) => MaterialPageRoute(
            settings: RouteSettings(
              name: '/history',
              arguments: settings.name == '/' ? HistoryScreenArgs.chain(coinSymbol: 'ETH') : null,
            ),
            builder: (_) => const HistoryScreen(),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.textContaining('+22'), findsOneWidget);
    expect(find.textContaining('+33'), findsOneWidget);
    expect(find.textContaining('+11'), findsNothing);

    // The side menu's History is all of it, though this page has the same name.
    await tester.tap(find.text('History').first);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.textContaining('+11'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });
}
