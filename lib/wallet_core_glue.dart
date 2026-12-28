import 'dart:io';
import 'dart:ui' show Color;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_svg/flutter_svg.dart';
import 'package:provider/provider.dart';

import 'package:spice_wallet/app_version.dart' show appVersion;
import 'package:spice_wallet/periodic_tasks.dart' show backgroundDispatcher;
import 'package:spice_wallet/services/foreground_sync_service.dart' show foregroundSyncCallback;
import 'package:spice_wallet/services/notifications_service.dart';
import 'package:spice_wallet/services/shared_preferences_service.dart';
import 'package:spice_wallet/services/tor_settings_service.dart';

import 'package:wallet_infra/wallet_infra.dart' as wcore;
import 'package:wallet_background/wallet_background.dart' show BackgroundSync, NotificationIcon;
import 'package:wallet_fiat/wallet_fiat.dart' show FiatRates;
import 'package:wallet_domain/wallet_domain.dart'
    show WalletAppConfig, WalletManager, CryptoWallet, MoneroSeedCodec;
import 'package:wallet_monero/wallet_monero.dart' show MoneroWallet, closeOrphanedMoneroWallets;
import 'package:wallet_monero_oxide/wallet_monero_oxide.dart'
    show OxideMoneroBackend, OxidePbkdf2, OxideSeedCodec;
import 'package:wallet_bitcoin/wallet_bitcoin.dart' show BitcoinWallet, BitcoinTestnetWallet;
import 'package:wallet_ethereum/wallet_ethereum.dart'
    show EthereumWallet, EthereumSepoliaWallet, DaiWallet, DaiSepoliaWallet;
import 'package:wallet_backup_platform/wallet_backup_platform.dart'
    show MetadataBackupConfig, MetadataBackupSetup;
import 'package:wallet_fhse/security_keys_ui.dart' show SecurityKeysUi, SecurityKeysUiConfig;
import 'package:wallet_fhse/wallet_fhse.dart' show FhseNative, FhseWalletGuard;
import 'package:wallet_openalias/wallet_openalias.dart' show resolveOpenAlias;
import 'package:wallet_ui/wallet_ui.dart' show formatExactAmount;

bool get _isMobile => Platform.isAndroid || Platform.isIOS;

/// baseUnitDecimals per coin, for formatting incoming-tx notification amounts.
/// The notifier only receives a `coinSymbol`, not the wallet, so the magnitudes
/// are listed here rather than read off each `CryptoWallet`.
const _baseUnitDecimals = <String, int>{
  'XMR': 12,
  'BTC': 8,
  'TBTC': 8,
  'ETH': 18,
  'SETH': 18,
  'DAI': 18,
  'SDAI': 18,
};

/// The coins spice registers. A fresh list each call — [WalletManager] and each
/// background isolate own their own instances.
List<CryptoWallet> buildCoins() => [
  newMoneroWallet(),
  BitcoinWallet(),
  BitcoinTestnetWallet(),
  EthereumWallet(),
  EthereumSepoliaWallet(),
  DaiWallet(),
  DaiSepoliaWallet(),
];

bool _walletCoreInstalled = false;

/// Installs wallet-core's app config + injectable seams. Idempotent: main()
/// calls it, and each background isolate calls it too (a fresh isolate does not
/// inherit the main one's statics).
void installWalletCore() {
  if (_walletCoreInstalled) return;
  _walletCoreInstalled = true;

  WalletAppConfig.install(WalletAppConfig.spice);
  CryptoWallet.aliasResolver = resolveOpenAlias;
  // What wallet files' keys are derived with. No default: without this line
  // nothing in the isolate could open one.
  wcore.WalletFileCrypto.kdf = const OxidePbkdf2();
  // Polyseed and Monero's 25-word seeds, from the library that restores them.
  MoneroSeedCodec.current = const OxideSeedCodec();
  // Android: native Monero wallets an app isolate left open when it was
  // destroyed (swiped away) are closed by whoever takes over.
  WalletManager.closeOrphanedWallets = ({String? exceptToken}) =>
      closeOrphanedMoneroWallets(exceptToken: exceptToken, backend: const OxideMoneroBackend());

  // Where the wallet password is generated (mobile and macOS) it is FHSE's
  // root, derived from the seed, and security keys can later take it out of
  // the keystore (Settings > Advanced Security). One password, and so one FHSE
  // file, covers every coin. Installed in every isolate, so background runs
  // know when the password is behind keys and check in view-only instead
  // (Monero's view key, Bitcoin's account xpub, the Ethereum address). Where
  // the user types it (Linux, Windows), a new wallet gets the same root and
  // the typed password unlocks it, together with a key once keys are on; only
  // where FHSE's library loads, so a computer without it keeps the typed
  // password as the wallet password.
  if (wcore.WalletSecrets.holdsWalletPassword || FhseNative.isAvailable) {
    WalletManager.passwordGuard = const FhseWalletGuard();
  }

  wcore.NotificationService.windowsAppName = 'Spice Wallet';
  wcore.NotificationService.windowsAppUserModelId = 'org.magicgrants.spice';
  wcore.NotificationService.windowsGuid = 'cbba854c-01bf-4e96-95f4-da59ab43beae';
  // Same status-bar mark as the continuous-sync foreground-service notification.
  wcore.NotificationService.androidSmallIcon = 'ic_stat_spice';

  BackgroundSync.install(
    coins: buildCoins,
    workmanagerCallback: backgroundDispatcher,
    foregroundCallback: foregroundSyncCallback,
    ensureTorConnected: TorSettingsService.sharedInstance.ensureConnected,
    iosBundleId: 'org.magicgrants.spicewallet',
    foregroundTitle: 'Spice Wallet',
    // Spice's spiral mark (white silhouette) as the sync notification's small
    // icon, tinted cinnamon; the res + manifest meta-data live in android/.
    foregroundIcon: const NotificationIcon(
      metaDataName: 'org.magicgrants.spicewallet.notification_icon',
      backgroundColor: Color(0xFFA0451C),
    ),
  );

  FiatRates.install(getTorProxy: TorSettingsService.sharedInstance.getProxy);

  // The whole logger lives in wallet-core now: console + file sinks fan out
  // from one installed sink; the file sink writes only with logging on.
  wcore.WalletLog.sink = wcore.CompositeLogSink([
    const wcore.DebugPrintLogSink(),
    wcore.FileLogSink(),
  ]);
  wcore.WalletLog.isLoggingOn = () async =>
      await SharedPreferencesService.get<bool>(SharedPreferencesKeys.loggingEnabled) ?? false;

  CryptoWallet.incomingTxNotifier = (tx, coinSymbol) {
    final decimals = _baseUnitDecimals[coinSymbol] ?? 0;
    Future<void> show() async {
      // A background run has its own isolate, which has not read them yet.
      await wcore.NumberSeparators.load();
      final amount = formatExactAmount(tx.amountBaseUnits, decimals, symbol: coinSymbol);
      await NotificationService().showIncomingTxNotification(
        title: 'Incoming transaction',
        body: 'You received $amount',
      );
    }

    if (!_isMobile) {
      // Desktop has no notifications toggle (Android/iOS-only), so it always
      // shows an incoming-tx notification.
      show();
      return;
    }
    // Mobile respects the toggle.
    SharedPreferencesService.get<bool>(SharedPreferencesKeys.notificationsEnabled).then((on) {
      if (on ?? false) show();
    });
  };
}

/// The wallets the app's [WalletManager] holds. Tests can swap it for sample
/// ones, which makes it easier to take promotional screenshots and recordings.
@visibleForTesting
List<CryptoWallet> Function() appCoins = buildCoins;

/// The wallet-core [WalletManager] provider.
ChangeNotifierProvider<WalletManager> walletManagerProvider() =>
    ChangeNotifierProvider(create: (_) => WalletManager(coins: appCoins));

/// The shared security-key screens (wallet_fhse): Spice's name, mark and home
/// route, and where they find the wallet manager. UI isolate only.
void installSecurityKeysUi() {
  SecurityKeysUi.install(
    SecurityKeysUiConfig(
      appName: 'Spice',
      walletManagerOf: (context) => Provider.of<WalletManager>(context, listen: false),
      homeRoute: '/wallet_home',
      logo: (_) => SvgPicture.asset(
        'assets/spice-mark.svg',
        width: 44,
        height: 44,
        excludeFromSemantics: true,
      ),
    ),
  );
}

/// The metadata backup (wallet_backup): who each Monero payment went to, its
/// transaction key, and the address book, encrypted with the seed. Off until the
/// user turns it on in Settings > Backup; then saved on this device, and to
/// iCloud (iOS) or Android's Auto Backup (Android) only if the user turns that
/// on too. UI isolate only, so a background run never writes a backup file.
void installMetadataBackup() {
  MetadataBackupSetup.install(
    const MetadataBackupConfig(
      appName: 'Spice',
      iCloudContainer: 'iCloud.org.magicgrants.spicewallet',
      exportFileStem: 'spice-backup',
    ),
  );
}

/// The Monero network this build talks to: 0 mainnet (the default), 1 testnet,
/// 2 stagenet. `--dart-define=MONERO_NETWORK=1` builds a testnet app.
const int moneroNetworkType = int.fromEnvironment('MONERO_NETWORK');

/// A [MoneroWallet] on the monero-oxide backend, for [moneroNetworkType].
MoneroWallet newMoneroWallet() => MoneroWallet(
  backend: const OxideMoneroBackend(),
  networkTypeOverride: moneroNetworkType == 0 ? null : moneroNetworkType,
  appVersion: appVersion,
);
