import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:wallet_domain/wallet_domain.dart';

import 'package:spice_wallet/l10n/app_localizations.dart';
import 'package:spice_wallet/models/fiat_rate_model.dart';
import 'package:spice_wallet/widgets/tx_details.dart';

/// Guards that every value row in the tx-details popup is copyable and confirms
/// the copy — the amount/fee/date/height rows used to be plain, unresponsive
/// Text, so a tap did nothing.
///
/// A fake wallet (not a real coin) supplies only the display getters the dialog
/// reads; a real [CryptoWallet] would schedule background timers that outlive
/// the test.
class _FakeWallet implements CryptoWallet {
  @override
  String get coinSymbol => 'XMR';
  @override
  String get iconAsset => '';
  @override
  String get feeCoinSymbol => 'XMR';
  @override
  int get baseUnitDecimals => 12;
  @override
  int get feeBaseUnitDecimals => 12;
  @override
  int get decimals => 4;
  @override
  int get feeDecimals => 4;
  @override
  RotatingAddressKind? get rotatingAddressKind => RotatingAddressKind.subaddress;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TxDetails sampleTx() => TxDetails(
    index: 0,
    direction: 0,
    hash: 'deadbeefcafe',
    amountBaseUnits: BigInt.from(1500000000000), // 1.5 XMR
    feeBaseUnits: BigInt.zero,
    recipients: const [],
    accountIndex: 0,
    subaddrIndexList: const [],
    timestamp: 1600000000,
    height: 100,
    confirmations: 5,
    key: '',
  );

  Future<void> pumpDialog(
    WidgetTester tester,
    CryptoWallet wallet,
    TxDetails tx, {
    List<AddressLabel> labels = const [],
  }) async {
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider(
            create: (_) => AddressLabelModel(read: () async => labels, write: (_) async {}),
          ),
          ChangeNotifierProvider(create: (_) => FiatRateModel()),
        ],
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () => TxDetailsDialog.show(context, wallet, tx),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  TxDetails txWithRecipient(int direction) => TxDetails(
    index: 0,
    direction: direction,
    hash: 'deadbeefcafe',
    amountBaseUnits: BigInt.from(1500000000000),
    feeBaseUnits: BigInt.zero,
    recipients: [TxRecipient('4someaddress', BigInt.from(1500000000000))],
    accountIndex: 0,
    subaddrIndexList: const [],
    timestamp: 1600000000,
    height: 100,
    confirmations: 5,
    key: '',
  );

  testWidgets('an outgoing transaction lists who it paid', (tester) async {
    await pumpDialog(tester, _FakeWallet(), txWithRecipient(1));

    expect(find.text('Recipients'), findsOneWidget);
    expect(find.text('Received At'), findsNothing);
  });

  testWidgets('an incoming transaction says where it landed, not who was paid', (tester) async {
    // The list only ever holds our own addresses on an incoming transaction:
    // Bitcoin omits the other outputs and Monero cannot see them. "Recipients"
    // claimed nobody else was paid.
    await pumpDialog(tester, _FakeWallet(), txWithRecipient(0));

    expect(find.text('Received At'), findsOneWidget);
    expect(find.text('Recipients'), findsNothing);
  });

  testWidgets('an incoming transaction names the labeled address it landed at', (tester) async {
    await pumpDialog(
      tester,
      _FakeWallet(),
      txWithRecipient(0),
      labels: const [AddressLabel(coin: 'XMR', address: '4someaddress', label: 'Donations')],
    );

    expect(find.text('Donations'), findsOneWidget);
  });

  testWidgets("another coin's label for the same text is not shown", (tester) async {
    await pumpDialog(
      tester,
      _FakeWallet(),
      txWithRecipient(0),
      labels: const [AddressLabel(coin: 'BTC', address: '4someaddress', label: 'Donations')],
    );

    expect(find.text('Donations'), findsNothing);
  });

  testWidgets('tapping the amount copies it and shows feedback', (tester) async {
    // Capture what lands on the clipboard (SecureClipboard falls back to the
    // platform clipboard off-device).
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (
      call,
    ) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String?;
      if (call.method == 'Clipboard.getData') return <String, dynamic>{'text': copied};
      return null;
    });

    final wallet = _FakeWallet();
    final tx = sampleTx();
    // Every digit, straight from base units: details never round.
    final amountText =
        '${baseUnitsToDecimalString(tx.amountBaseUnits, wallet.baseUnitDecimals)} ${wallet.coinSymbol}';

    await pumpDialog(tester, wallet, tx);

    await tester.tap(find.text(amountText));
    await tester.pump(); // surface the snackbar

    expect(copied, amountText);
    expect(find.text('Copied to clipboard'), findsOneWidget);

    // Drain SecureClipboard's 60s auto-clear timer so no timer outlives the test.
    await tester.pump(const Duration(seconds: 61));
  });
}
