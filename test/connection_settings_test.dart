// The server form: whether a new server starts on Tor, and that what is saved
// for a chain is what its token uses, answer or no answer.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_ethereum/wallet_ethereum.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';

import 'package:spice_wallet/l10n/app_localizations.dart';
import 'package:spice_wallet/screens/connection_setup.dart';
import 'package:spice_wallet/screens/explorer_setup.dart';
import 'package:spice_wallet/theme/palette.dart';
import 'package:spice_wallet/widgets/connection_settings_form.dart';
import 'package:spice_wallet/widgets/security_checklist_setup.dart';
import 'package:spice_wallet/widgets/ui/ui.dart'
    show BrandColors, ConnectionFormView, SecurityStep, WalletUiLocalizations;

const _mnemonic = 'test test test test test test test test test test test junk';

void main() {
  late Directory tmp;
  late FakeEthereumRpc rpc;
  late FakeEthereumRpc tokenRpc;
  late EthereumWallet eth;
  late DaiWallet dai;
  late WalletManager manager;

  setUpAll(() => WalletFileCrypto.kdf = const FastTestPbkdf2());
  tearDownAll(() => WalletFileCrypto.kdf = null);

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('connection_settings');
    SharedPreferencesService.store = MemoryPreferenceStore();
    WalletSecrets.store = MemorySecretStore();
    WalletAppConfig.install(WalletAppConfig.spice, directories: FixedDirectories(tmp));
    WalletLog.sink = MemoryLogSink();
    TorSettingsService.sharedInstance.resetForTesting();
    await TorSettingsService.sharedInstance.save(torMode: TorMode.external, socksPort: '9150');
    BrandColors.install(spicePalette);
    rpc = FakeEthereumRpc();
    tokenRpc = FakeEthereumRpc();
    eth = EthereumWallet(rpc: rpc, explorer: FakeEthereumExplorer());
    dai = DaiWallet(rpc: tokenRpc, explorer: FakeEthereumExplorer());
    manager = WalletManager(coins: () => [eth, dai])..setWalletPassword('pw');
  });

  tearDown(() {
    manager.dispose();
    WalletAppConfig.resetForTesting();
    SharedPreferencesService.resetForTesting();
    WalletSecrets.resetForTesting();
    TorSettingsService.sharedInstance.resetForTesting();
    WalletLog.resetForTesting();
    tmp.deleteSync(recursive: true);
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> show(WidgetTester tester, Widget screen) async {
    // The test font is wider than the app's.
    final previousOnError = FlutterError.onError;
    FlutterError.onError = (details) {
      if (!details.exceptionAsString().contains('overflowed')) previousOnError?.call(details);
    };
    addTearDown(() => FlutterError.onError = previousOnError);
    await tester.binding.setSurfaceSize(const Size(900, 1400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      ChangeNotifierProvider<WalletManager>.value(
        value: manager,
        child: MaterialApp(
          localizationsDelegates: const [
            ...AppLocalizations.localizationsDelegates,
            WalletUiLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(body: Text('home')),
        ),
      ),
    );
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    navigator.push(MaterialPageRoute<void>(builder: (_) => Scaffold(body: screen)));
    await settle(tester);
  }

  ConnectionFormView form(WidgetTester tester) => tester.widget(find.byType(ConnectionFormView));

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  }

  for (final target in ConnectionTarget.values) {
    testWidgets('a new ${target.name} starts on Tor when Tor is on, a saved one as saved', (
      tester,
    ) async {
      Future<bool> useTor() async {
        await show(
          tester,
          ConnectionSettingsForm(
            key: UniqueKey(),
            coinSymbol: 'ETH',
            target: target,
            saveButtonLabel: 'Save',
            onSaved: () {},
          ),
        );
        final on = form(tester).useTor;
        await close(tester);
        return on;
      }

      expect(await useTor(), isTrue);

      await manager.saveConnection('ETH', address: 'a.example.com', proxyPort: '', useTor: false);
      await manager.saveExplorerConnection(
        'ETH',
        address: 'a.example.com',
        proxyPort: '',
        useTor: false,
      );
      expect(await useTor(), isFalse);

      await manager.saveConnection('ETH', address: '', proxyPort: '', useTor: false);
      await manager.saveExplorerConnection('ETH', address: '', proxyPort: '', useTor: false);
      await tester.runAsync(
        () => TorSettingsService.sharedInstance.save(torMode: TorMode.disabled),
      );
      expect(await useTor(), isFalse, reason: 'Tor is off');
    });
  }

  testWidgets('a server saved for the chain is the token\'s at once, though it does not answer', (
    tester,
  ) async {
    await tester.runAsync(() async {
      for (final w in [eth, dai]) {
        await w.restoreFromSeed(
          seed: const Bip39Seed(_mnemonic),
          from: RestorePoint.date(DateTime.utc(2026, 3, 14)),
          password: 'pw',
        );
      }
      await manager.saveConnection('ETH', address: 'old.example.com', proxyPort: '', useTor: false);
      await eth.load();
      await dai.load();
    });
    expect(dai.isConnected, isTrue);

    await show(tester, const ConnectionSetupScreen(coinSymbol: 'ETH', asModal: true));
    form(tester).onAddressChanged('new.example.com');
    form(tester).onToggleTor();
    await settle(tester);
    expect(form(tester).useTor, isTrue);

    for (final r in [rpc, tokenRpc]) {
      r.calls.clear();
      r.configurations.clear();
      r.failing['chainId'] = const SocketException('no answer');
    }
    await tester.runAsync(() async {
      form(tester).onSave();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await dai.checkConnectionTask();
      await dai.refreshTask();
    });
    await settle(tester);

    expect((dai.connectionAddress, dai.connectionUseTor), ('new.example.com', true));
    expect(tokenRpc.configurations.toSet(), {(url: 'new.example.com', socksPort: 9150)});
    expect(tokenRpc.calls.toSet(), {'chainId'}, reason: 'no refresh went anywhere');
    await close(tester);
  });

  testWidgets('removing the chain\'s explorer removes the token\'s', (tester) async {
    await manager.saveExplorerConnection(
      'ETH',
      address: 'explorer.example.com',
      proxyPort: '',
      useTor: false,
    );
    expect(dai.explorerAddress, 'explorer.example.com');

    await show(tester, const ExplorerSetupScreen(coinSymbol: 'ETH', asModal: true));
    await tester.tap(find.byIcon(Icons.delete_outline));
    await settle(tester);
    expect(dai.explorerAddress, isEmpty);
    expect((await dai.getPersistedExplorerConnection()).address, isEmpty);
    await close(tester);
  });

  testWidgets('the checklist ticks Tor once every server uses it', (tester) async {
    await show(tester, const SizedBox());
    final checklist = appSecurityChecklist(tester.element(find.text('home', skipOffstage: false)));
    addTearDown(checklist.dispose);
    Future<bool?> ticked() async {
      await tester.runAsync(checklist.refresh);
      return checklist.steps?[SecurityStep.tor];
    }

    expect(await ticked(), isTrue, reason: 'no server yet, and Tor is on');
    await manager.saveConnection('ETH', address: 'a.example.com', proxyPort: '', useTor: false);
    expect(await ticked(), isFalse);
    await manager.saveConnection('ETH', address: 'a.example.com', proxyPort: '', useTor: true);
    expect(await ticked(), isTrue);
    await manager.saveExplorerConnection(
      'ETH',
      address: 'b.example.com',
      proxyPort: '',
      useTor: false,
    );
    expect(await ticked(), isFalse, reason: 'the explorer');
    await close(tester);
  });
}
