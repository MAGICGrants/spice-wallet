// After the server refused a payment, the send form builds the next one anew.
// The transactions it had built for the other priorities before that need not
// exclude the refused one, and the wallet would not send them. And when the
// wallet stops one because a refused payment went out after all, the user reads
// that, and has to send again.
import 'dart:io';

import 'package:flutter/material.dart';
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
    show BrandButton, BrandColors, ConfirmSendView, SendAmountCard, WalletUiLocalizations;

/// A wallet with only what Send and the confirm sheet read.
class _Wallet extends ChangeNotifier implements CryptoWallet {
  int built = 0;

  /// Which of the built ones were handed to the server, in order.
  final List<int> sent = [];
  Object? answer;

  @override
  String get coinSymbol => 'BTC';
  @override
  String get blockchainName => 'Bitcoin';
  @override
  String get assetName => blockchainName;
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
  String get aliasAsset => '';
  @override
  String get connectionAddress => '';
  @override
  BigInt? get unlockedBalanceBaseUnits => BigInt.from(1000000000);
  @override
  double? get unlockedBalance => 10;

  @override
  bool isAddressValid(String address) => address.startsWith('bc1');

  @override
  Future<BigInt?> estimateFee(
    String destinationAddress,
    BigInt amountBaseUnits, {
    int priority = 0,
  }) async => null;

  @override
  Future<PendingTransaction> createTx(
    String destinationAddress,
    BigInt amountBaseUnits,
    bool isSweepAll, {
    int priority = 0,
  }) async {
    built++;
    if (stops) throw _stop();
    return _Tx(built, amountBaseUnits);
  }

  /// Whether a refused payment went out, and the user has not read it.
  bool stops = false;

  TxBuildFailure _stop() =>
      TxBuildFailure(TxBuildProblem.refusedPaymentWentOut, onShown: () async => stops = false);

  @override
  Future<void> commitTx(PendingTransaction tx, String destinationAddress) async {
    if (stops) throw _stop();
    sent.add((tx as _Tx).number);
    if (answer case final error?) throw error;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Tx implements PendingTransaction {
  _Tx(this.number, this.amountBaseUnits);

  final int number;
  @override
  final BigInt amountBaseUnits;
  @override
  BigInt get feeBaseUnits => BigInt.from(1000);
}

void main() {
  late Directory tmp;
  late _Wallet wallet;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('send_refused');
    SharedPreferencesService.store = MemoryPreferenceStore();
    WalletSecrets.store = MemorySecretStore();
    WalletAppConfig.install(WalletAppConfig.spice, directories: FixedDirectories(tmp));
    WalletLog.sink = MemoryLogSink();
    BrandColors.install(spicePalette);
    wallet = _Wallet();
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

  Finder button(WidgetTester tester, Finder within, String Function(AppLocalizations) label) {
    final l10n = AppLocalizations.of(tester.element(find.byType(SendScreen)))!;
    return find.descendant(of: within, matching: find.widgetWithText(BrandButton, label(l10n)));
  }

  Future<void> openForm(WidgetTester tester) async {
    final previousOnError = FlutterError.onError;
    FlutterError.onError = (details) {
      // The test font is wider than the app's.
      if (!details.exceptionAsString().contains('overflowed')) previousOnError?.call(details);
    };
    addTearDown(() => FlutterError.onError = previousOnError);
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
              arguments: SendScreenArgs(coinSymbol: 'BTC', destinationAddress: 'bc1${'a' * 39}'),
            ),
            builder: (_) => const SendScreen(),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    await tester.enterText(
      find.descendant(of: find.byType(SendAmountCard), matching: find.byType(TextField)),
      '1',
    );
    await settle(tester);
  }

  /// The form's button, which opens the sheet.
  Future<void> tapReview(WidgetTester tester) async {
    await tester.tap(button(tester, find.byType(SendScreen), (l) => l.shared.sendSendButton));
    await settle(tester);
  }

  /// The sheet's button, which sends.
  Future<void> tapSend(WidgetTester tester) async {
    await tester.tap(
      button(tester, find.byType(ConfirmSendView), (l) => l.shared.confirmSendButton('1 BTC')),
    );
    await settle(tester);
  }

  Future<void> send(WidgetTester tester) async {
    await tapReview(tester);
    await tapSend(tester);
  }

  /// Reads [words] in the sheet that says why the wallet stopped, and closes it.
  Future<void> readAndClose(WidgetTester tester, String words) async {
    await settle(tester);
    expect(find.text(words), findsOneWidget);
    expect(wallet.stops, isTrue, reason: 'until it is closed');
    final close = AppLocalizations.of(tester.element(find.byType(SendScreen)))!.shared.close;
    await tester.tap(find.widgetWithText(BrandButton, close));
    await settle(tester);
    expect(find.text(words), findsNothing);
    expect(wallet.stops, isFalse);
  }

  Future<void> closeForm(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  }

  final onDesktop = Platform.isLinux || Platform.isMacOS || Platform.isWindows;

  testWidgets('the wallet stops the payment in the sheet: the words, and then a new one', (
    tester,
  ) async {
    await openForm(tester);
    wallet.stops = true; // found between the build and the send
    final words = AppLocalizations.of(tester.element(find.byType(SendScreen)))!
        .shared
        .sendRefusedPaymentWentOutError;
    await send(tester);
    expect(find.byType(ConfirmSendView), findsNothing, reason: 'to be confirmed again');
    await readAndClose(tester, words);
    expect(wallet.sent, isEmpty);

    final before = wallet.built;
    await send(tester);
    expect(wallet.sent.single, greaterThan(0));
    expect(wallet.built, before, reason: 'the form had built it again on its own');
    await closeForm(tester);
  }, skip: !onDesktop);

  testWidgets('it stops the build of a fee too: that is not the user reading it', (tester) async {
    wallet.stops = true;
    await openForm(tester);
    final strings = AppLocalizations.of(tester.element(find.byType(SendScreen)))!.shared;
    expect(wallet.built, 1, reason: 'trying again would not help');
    expect(wallet.stops, isTrue);
    expect(find.text(strings.sendFailedToGetFeesError), findsOneWidget);
    expect(find.text(strings.sendRefusedPaymentWentOutError), findsNothing);

    await tapReview(tester);
    expect(find.byType(ConfirmSendView), findsNothing);
    await readAndClose(tester, strings.sendRefusedPaymentWentOutError);
    await send(tester);
    expect(wallet.sent, hasLength(1));
    await closeForm(tester);
  }, skip: !onDesktop);

  for (final (name, answer, again) in [
    ('refused', const BroadcastFailure(BroadcastOutcome.rejected), true),
    ('not sent at all', const RequestNotSentException(), false),
  ]) {
    testWidgets('a payment $name: the next one is ${again ? 'built anew' : 'the same'}', (
      tester,
    ) async {
      await openForm(tester);
      wallet.answer = answer;
      await send(tester);
      expect(wallet.sent, hasLength(1));
      final before = wallet.built;
      if (find.byType(ConfirmSendView).evaluate().isNotEmpty) {
        await tester.tap(button(tester, find.byType(ConfirmSendView), (l) => l.shared.cancel));
        await settle(tester);
      }
      expect(wallet.built, again ? greaterThan(before) : before);
      await send(tester);
      expect(wallet.sent.last > before, again);

      await closeForm(tester);
    }, skip: !onDesktop);
  }
}
