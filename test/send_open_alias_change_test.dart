// An OpenAlias name can answer with another address than it did a moment ago.
// The form builds some payments early, to know their fee, and Confirm Send
// must never show one address over a payment built for another.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';

import 'package:spice_wallet/l10n/app_localizations.dart';
import 'package:spice_wallet/l10n/shared_strings.dart';
import 'package:spice_wallet/models/fiat_rate_model.dart';
import 'package:spice_wallet/screens/send.dart';
import 'package:spice_wallet/theme/palette.dart';
import 'package:spice_wallet/widgets/ui/ui.dart'
    show
        BrandButton,
        BrandColors,
        ConfirmSendView,
        SendAmountCard,
        SendToCard,
        WalletUiLocalizations;

const _name = 'alice.example.com';
const _first = 'addr1';
const _second = 'addr2';

/// A wallet with only what Send and the confirm sheet read. It builds a payment
/// to know its fee: Bitcoin for every one, Monero ([estimates]) for Max.
class _Wallet extends ChangeNotifier implements CryptoWallet {
  _Wallet(this.coinSymbol, {required this.estimates});

  final bool estimates;

  /// What the name answers, one lookup after the other; the last one stays.
  List<String> answers = [_first];
  int lookups = 0;

  /// The address each payment was built for, in order.
  final List<String> built = [];
  bool failsToBuild = false;

  /// What went out: the address on the sheet, and the one the payment pays.
  final List<({String shown, String paid})> sent = [];

  @override
  final String coinSymbol;
  @override
  String get blockchainName => coinSymbol;
  @override
  String get assetName => coinSymbol;
  @override
  String get iconAsset => '';
  @override
  int get decimals => 8;
  @override
  int get baseUnitDecimals => 8;
  @override
  String get feeCoinSymbol => coinSymbol;
  @override
  int get feeDecimals => 8;
  @override
  int get feeBaseUnitDecimals => 8;
  @override
  bool get feeIsForeign => false;
  @override
  bool get isTestnet => false;
  @override
  String get aliasAsset => coinSymbol.toLowerCase();
  @override
  String get connectionAddress => '';
  @override
  BigInt? get unlockedBalanceBaseUnits => BigInt.from(1000000000);
  @override
  double? get unlockedBalance => 10;

  @override
  bool isAddressValid(String address) => address.startsWith('addr');

  @override
  Future<ResolvedAlias?> resolveAlias(String alias) async {
    lookups++;
    return ResolvedAlias(address: answers.length > 1 ? answers.removeAt(0) : answers.single);
  }

  @override
  Future<BigInt?> estimateFee(
    String destinationAddress,
    BigInt amountBaseUnits, {
    int priority = 0,
  }) async => estimates ? BigInt.from(1000) : null;

  @override
  Future<PendingTransaction> createTx(
    String destinationAddress,
    BigInt amountBaseUnits,
    bool isSweepAll, {
    int priority = 0,
  }) async {
    if (failsToBuild) throw const TxBuildFailure(TxBuildProblem.other);
    built.add(destinationAddress);
    return _Tx(destinationAddress, amountBaseUnits);
  }

  @override
  Future<void> commitTx(PendingTransaction tx, String destinationAddress) async =>
      sent.add((shown: destinationAddress, paid: (tx as _Tx).paid));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Tx implements PendingTransaction {
  _Tx(this.paid, this.amountBaseUnits);

  final String paid;
  @override
  final BigInt amountBaseUnits;
  @override
  BigInt get feeBaseUnits => BigInt.from(1000);
}

void main() {
  late Directory tmp;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('send_open_alias_change');
    SharedPreferencesService.store = MemoryPreferenceStore();
    WalletSecrets.store = MemorySecretStore();
    WalletAppConfig.install(WalletAppConfig.spice, directories: FixedDirectories(tmp));
    WalletLog.sink = MemoryLogSink();
    BrandColors.install(spicePalette);
    await OpenAliasMode.clearnet.save();
  });

  tearDown(() {
    WalletAppConfig.resetForTesting();
    SharedPreferencesService.resetForTesting();
    WalletSecrets.resetForTesting();
    WalletLog.resetForTesting();
    tmp.deleteSync(recursive: true);
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  AppLocalizations l10n(WidgetTester tester) =>
      AppLocalizations.of(tester.element(find.byType(SendScreen)))!;

  Finder inTo(Finder finder) => find.descendant(of: find.byType(SendToCard), matching: finder);

  Future<void> openForm(WidgetTester tester, _Wallet wallet) async {
    final previousOnError = FlutterError.onError;
    FlutterError.onError = (details) {
      // The test font is wider than the app's.
      if (!details.exceptionAsString().contains('overflowed')) previousOnError?.call(details);
    };
    addTearDown(() => FlutterError.onError = previousOnError);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async => call.method == 'Clipboard.getData' ? {'text': _name} : null,
    );
    await tester.binding.setSurfaceSize(const Size(1400, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<WalletManager>.value(value: WalletManager(coins: () => [wallet])),
          ChangeNotifierProvider<ContactModel>.value(
            value: ContactModel(read: () async => [], write: (_) async {}),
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
              name: '/send',
              arguments: SendScreenArgs(coinSymbol: wallet.coinSymbol, destinationAddress: ''),
            ),
            builder: (_) => const SendScreen(),
          ),
        ),
      ),
    );
    await settle(tester);
  }

  Future<void> pasteName(WidgetTester tester) async {
    await tester.tap(inTo(find.text(l10n(tester).shared.sendPasteButton)));
    await settle(tester);
    expect(inTo(find.text(_name)), findsOneWidget);
  }

  Future<void> clearTo(WidgetTester tester) async {
    await tester.tap(inTo(find.byIcon(Icons.close)));
    await settle(tester);
  }

  Future<void> enterAmount(WidgetTester tester, String? amount) async {
    if (amount == null) {
      await tester.tap(find.text(l10n(tester).shared.sendMaxButton));
    } else {
      await tester.enterText(
        find.descendant(of: find.byType(SendAmountCard), matching: find.byType(TextField)),
        amount,
      );
    }
    await settle(tester);
  }

  Future<void> review(WidgetTester tester) async {
    await tester.tap(find.widgetWithText(BrandButton, l10n(tester).shared.sendSendButton));
    await settle(tester);
    expect(find.byType(ConfirmSendView), findsOneWidget);
  }

  /// The sheet's own button, whatever amount is on it.
  Future<void> confirm(WidgetTester tester) async {
    final buttons = find.descendant(
      of: find.byType(ConfirmSendView),
      matching: find.byType(BrandButton),
    );
    final send = tester
        .widgetList<BrandButton>(buttons)
        .singleWhere((b) => b.label != l10n(tester).shared.cancel);
    send.onPressed!();
    await settle(tester);
  }

  Future<void> closeForm(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  }

  final onDesktop = Platform.isLinux || Platform.isMacOS || Platform.isWindows;

  for (final (what, symbol, estimates, amount) in [
    ('a Bitcoin payment', 'BTC', false, '1'),
    ('a Bitcoin Max', 'BTC', false, null),
    ('a Monero payment', 'XMR', true, '1'),
    ('a Monero Max', 'XMR', true, null),
  ]) {
    testWidgets('$what goes to the address on the sheet, when the name has moved', (tester) async {
      final wallet = _Wallet(symbol, estimates: estimates)..answers = [_first, _second];
      await openForm(tester, wallet);
      await pasteName(tester);
      await enterAmount(tester, amount);

      await clearTo(tester);
      await pasteName(tester);
      expect(wallet.lookups, 2);
      await review(tester);
      await confirm(tester);
      expect(wallet.sent, [(shown: _second, paid: _second)]);
      await closeForm(tester);
    }, skip: !onDesktop);
  }

  testWidgets('a name that has not moved is not built for twice', (tester) async {
    final wallet = _Wallet('BTC', estimates: false);
    await openForm(tester, wallet);
    await pasteName(tester);
    await enterAmount(tester, '1');
    expect(wallet.built, [_first, _first, _first], reason: 'one for each priority');
    await review(tester);
    await confirm(tester);
    expect(wallet.built, hasLength(3), reason: 'one of those is what goes out');
    expect(wallet.sent, [(shown: _first, paid: _first)]);
    await closeForm(tester);
  }, skip: !onDesktop);

  testWidgets('a fee that could not be found is asked for again', (tester) async {
    final wallet = _Wallet('BTC', estimates: false)..failsToBuild = true;
    await openForm(tester, wallet);
    await pasteName(tester);
    await enterAmount(tester, '1');
    expect(wallet.built, isEmpty);

    wallet.failsToBuild = false;
    await clearTo(tester);
    await pasteName(tester);
    expect(wallet.built, isNotEmpty);
    await closeForm(tester);
  }, skip: !onDesktop);
}
