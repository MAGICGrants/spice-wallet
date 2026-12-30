// The Total on Confirm Send is exactly what leaves the wallet. A token's fee is
// paid in another coin, so the two are added up only in the display currency.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:wallet_domain/wallet_domain.dart';

import 'package:spice_wallet/l10n/app_localizations.dart';
import 'package:spice_wallet/models/fiat_rate_model.dart';
import 'package:spice_wallet/screens/confirm_send.dart';
import 'package:spice_wallet/widgets/ui/ui.dart' show WalletUiLocalizations;

class _Wallet extends ChangeNotifier implements CryptoWallet {
  _Wallet(this.coinSymbol, this.baseUnitDecimals, {String? feeCoin})
    : feeCoinSymbol = feeCoin ?? coinSymbol;

  @override
  final String coinSymbol;
  @override
  final int baseUnitDecimals;
  @override
  final String feeCoinSymbol;
  @override
  bool get feeIsForeign => feeCoinSymbol != coinSymbol;
  @override
  int get feeBaseUnitDecimals => baseUnitDecimals;
  @override
  String get iconAsset => '';
  @override
  bool get isTestnet => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Tx implements PendingTransaction {
  _Tx(String amount, String fee)
    : amountBaseUnits = BigInt.parse(amount),
      feeBaseUnits = BigInt.parse(fee);

  @override
  final BigInt amountBaseUnits;
  @override
  final BigInt feeBaseUnits;
}

class _Prices extends FiatRateModel {
  _Prices(this.prices);

  final Map<String, double> prices;

  @override
  double? rateFor(String coinSymbol, {bool? walletActive}) => prices[coinSymbol];
}

void main() {
  Future<void> open(WidgetTester tester, _Wallet wallet, _Tx tx, Map<String, double> rates) async {
    await tester.binding.setSurfaceSize(const Size(1400, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<WalletManager>.value(value: WalletManager(coins: () => [wallet])),
          ChangeNotifierProvider<FiatRateModel>(create: (_) => _Prices(rates)),
        ],
        child: MaterialApp(
          localizationsDelegates: const [
            ...AppLocalizations.localizationsDelegates,
            WalletUiLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => showConfirmSendSheet(
                context,
                ConfirmSendScreenArgs(
                  coinSymbol: wallet.coinSymbol,
                  tx: tx,
                  destinationAddress: 'address',
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  testWidgets('one coin: every digit of the amount and the fee together', (tester) async {
    await open(tester, _Wallet('BTC', 8), _Tx('12345678', '1431'), const {'BTC': 100000});
    expect(find.text('Total'), findsOneWidget);
    expect(find.text('0.12347109 BTC'), findsOneWidget);
    expect(find.text(r'$12,347.11'), findsOneWidget);
    expect(find.text('Send 0.12345678 BTC'), findsOneWidget);
  });

  testWidgets('in fiat it is the sum of the two lines above it', (tester) async {
    // 130.345 and 0.016: the exact sum would round to 130.36.
    await open(tester, _Wallet('XMR', 12), _Tx('250000000000', '30720000'), const {'XMR': 521.38});
    for (final line in [r'$130.35', r'$0.02', r'$130.37']) {
      expect(find.text(line), findsOneWidget, reason: line);
    }
  });

  testWidgets('without prices the total is in the coin alone', (tester) async {
    await open(tester, _Wallet('BTC', 8), _Tx('12345678', '1431'), const {});
    expect(find.text('0.12347109 BTC'), findsOneWidget);
    expect(find.textContaining(r'$'), findsNothing);
  });

  group("a token's total", () {
    final dai = _Wallet('DAI', 18, feeCoin: 'ETH');
    // 25 DAI, and a fee of 0.001 ETH.
    final tx = _Tx('25${'0' * 18}', '1${'0' * 15}');

    testWidgets('is only in the display currency', (tester) async {
      await open(tester, dai, tx, const {'DAI': 1, 'ETH': 2500});
      expect(find.text('Total'), findsOneWidget);
      expect(find.text(r'$27.50'), findsOneWidget);
      // The amount row and the button; never a sum of two coins.
      expect(find.text('25 DAI'), findsOneWidget);
      expect(find.text('25.001 DAI'), findsNothing);
    });

    for (final rates in const [
      {'DAI': 1.0},
      {'ETH': 2500.0},
      <String, double>{},
    ]) {
      testWidgets(
        'is not shown with prices for ${rates.isEmpty ? 'neither' : 'only ${rates.keys.single}'}',
        (tester) async {
          await open(tester, dai, tx, rates);
          expect(find.text('Total'), findsNothing);
        },
      );
    }
  });
}
