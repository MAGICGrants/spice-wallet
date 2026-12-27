# Spice architecture

How the Spice app is put together on top of **wallet-core**. This documents only
the *spice-specific* choices; wallet-core is the source of truth for anything
below the app layer. Don't duplicate it here; link to it.

## What Spice is

A **multicoin**, self-custody wallet (XMR, BTC, ETH, and ERC-20 DAI, each with a
testnet variant). Its wallet engine is entirely **wallet-core**; the app owns UI,
navigation, branding, and app-support glue.

## How Spice consumes wallet-core

- **Dependency**: all twelve wallet-core packages (`wallet_infra`,
  `wallet_domain`, `wallet_monero`, `wallet_bitcoin`, `wallet_ethereum`,
  `wallet_openalias`, `wallet_fhse`, `wallet_backup`, `wallet_backup_platform`,
  `wallet_background`, `wallet_fiat`, `wallet_ui`) are SHA-pinned in
  `pubspec.yaml`. Local dev redirects them to `../wallet-core` via
  the gitignored `pubspec_overrides.yaml`. **Wallet-core changes only reach a
  release build once the pin is bumped** — the override is dev-only.
- **No adapter layer.** Screens bind **directly** to wallet-core's `CryptoWallet`
  and `WalletManager` (its own types — Spice's architecture is the base).
  Skylight wraps them in an `AppWallet`/`MoneroWalletAdapter`
  neutral-type layer because it deleted its own `WalletModel`; Spice never had
  that indirection and doesn't need it (it's already multicoin against the
  generic interface).
- **Glue lives in `lib/wallet_core_glue.dart`.** `installWalletCore()` is the one
  place app differences are injected (called from `main()` and from each
  background isolate, since statics don't cross isolates):
  - `WalletAppConfig.spice` — file names (`mywallet_<coin>`) and `xmr_`-prefixed
    pref keys. **Neither app migrates on-disk state.**
  - `CryptoWallet.aliasResolver` → `resolveOpenAlias`
  - `newMoneroWallet()` → `MoneroWallet` on wallet_monero_oxide's
    `OxideMoneroBackend` (Rust, on monero-oxide); every Monero wallet the app
    makes comes from it
  - `WalletManager.closeOrphanedWallets` → wallet_monero's
    `closeOrphanedMoneroWallets`, on the same backend
  - `WalletManager.passwordGuard` → wallet_fhse's `FhseWalletGuard` (security
    keys), where the platform supports them
  - `BackgroundSync.install` → wallet_background's view-only background runs
  - `FiatRates.install` → wallet_fiat, with the Tor proxy
  - `WalletLog.sink` → routes into `lib/util/logging.dart`
  - `CryptoWallet.incomingTxNotifier` → builds coin-correct notification text
  - `NotificationService` Windows branding
  - the coin registry (`buildCoins()`)

## App-local vs shared

- **Kept app-local** (`lib/util/`, `lib/services/`): logging, dirs, Tor service,
  `TorSettingsService`, secure screen, socks, amount/formatting helpers.
  wallet-core has its own internal copies (`wallet_infra`); the two are bridged by
  **injection**, not by importing `wallet_infra` into the UI.
- **Shared via wallet-core** (deleted from / re-exported by Spice): the entire
  wallet engine (`CryptoWallet`/`WalletManager`/coins); the
  `SharedPreferencesService` + `SettingsKeys`, `NotificationService` and
  `SecureClipboard` in `wallet_infra`; the background-sync/notification
  orchestration in `wallet_background`; the `FiatRateModel` in `wallet_fiat`;
  and the tx-details popup in `wallet_ui`. Spice re-exports the moved
  symbols under their old paths (and keeps a thin `TxDetailsDialog` adapter that
  supplies its l10n strings), keeps its `SharedPreferencesKeys` (referencing
  `SettingsKeys` + its 2 extras), and injects the app seams
  (`BackgroundSync.install`, `FiatRates.install`, notification branding) in the
  glue. `SecureClipboard`'s native handler is registered under the shared neutral
  channel name (`org.magicgrants.wallet/secure_clipboard`).

## Coin registry

`buildCoins()` in the glue registers: `MoneroWallet`, `BitcoinWallet`,
`BitcoinTestnetWallet`, `EthereumWallet`, `EthereumSepoliaWallet`, `DaiWallet`,
`DaiSepoliaWallet`. Connection types: **XMR is LWS or node**; BTC (Electrum) and
ETH (RPC) are always **light** (server-backed). So **node mode is XMR-only** — it
is the only heavy, locally-scanning connection. ERC-20 (DAI) pays fees in ETH
(`feeIsForeign`).

## Background sync & notifications — the multicoin dimension only

The background-sync + tx-notification **design is shared with Skylight**, not
spice-specific: the security rationale (key exposure vs. the LWS/node mode split)
is wallet-core's, and the orchestration now lives in the shared
**`wallet_background`** package. Spice keeps only the
thin isolate **entry points** (`periodic_tasks.dart`, `foreground_sync_service.dart`
— they bootstrap the isolate then delegate), the `BackgroundSync.install(...)`
config in the glue (coin registry, a Tor hook, iOS bundle id, foreground title),
the desktop-announce/mobile-mark-seen in `main.dart` (widget-lifecycle-bound),
and the native `AppDelegate.swift`/`Info.plist`.

The only genuinely **spice-specific** part is that spice is multicoin:

- **Node-mode XMR is the only full scan.** BTC (Electrum), ETH (RPC) and
  XMR-LWS are checks of a server that already scanned. One app-wide **Sync
  Frequency** setting (Settings > Behavior: Continuous, Periodic, Off) covers
  every coin; under Periodic, checks run on any network and the XMR-node scan
  only while charging (and on WiFi, on Android). wallet_background's README
  has the table for every platform and coin combination.
- `runTxNotifier` therefore opens **only the coins a window can sync** and
  filters a heterogeneous set per window, and a background task is registered
  only while some configured coin gives it work.
- **Every background run is view-only, security keys or not**: XMR-node opens
  its view-only background copy, XMR-LWS asks its server with the view key, BTC
  checks with the account xpub and ETH with the address. No run loads the wallet
  password or the seed (wallet-core's `WalletManager.isUnattendedRun`), and a
  coin whose view-only material is not set up yet is skipped. Changing Sync
  Frequency sets that material up (`applySyncFrequency`,
  `WalletManager.applySyncSettings`). Transaction Notifications only decides
  whether a run that finds a payment says so.
- **The app and the Continuous Sync service take turns** holding the wallets
  (wallet_background's `SyncHandoff`, `ForegroundSyncLink`, installed in
  `main.dart`): the service watches only while the app has nothing open, and
  lets go before the app opens its wallets. A periodic run does the same
  (`WalletHolders`): it skips while the app holds the wallets, and closes when
  the app claims them.

## Testing

wallet-core owns the engine's tests and the fake seams
(`FakeMoneroBackend`, `FakeElectrumClient`, `fake_ethereum_rpc`). Spice keeps
app-level tests (`test/wallet_core_glue_test.dart` guards the coin registry and
the no-migration key/file naming). Background-sync / notification / iOS paths are
plugin- and device-coupled and are verified on device.
