import 'package:flutter/widgets.dart';
import 'package:wallet_domain/wallet_domain.dart' show CryptoWallet, WalletManager;
import 'package:wallet_monero/wallet_monero.dart' show LwsPendingApproval, MoneroWallet;

import 'package:spice_wallet/l10n/app_localizations.dart';
import 'package:spice_wallet/l10n/shared_strings.dart';
import 'package:spice_wallet/widgets/ui/ui.dart';

/// Everything [wallet]'s own screen has to say above its balance, or null: the
/// server still waiting ([lwsApprovalNotice]), that the wallet did not open
/// though others did, what an update to new files left to look at, and coins it
/// cannot send.
Widget? coinNotices(AppLocalizations i18n, WalletManager manager, CryptoWallet wallet) =>
    walletNotices(
      wallet: wallet,
      appName: appShortName,
      openProblem: wallet.isLoaded ? null : manager.openProblemFor(wallet.coinSymbol),
      first: lwsApprovalNotice(i18n, wallet),
    );

/// The notice for a light-wallet server still waiting to approve this Monero
/// wallet, or null when nothing is pending (or [wallet] is not Monero).
Widget? lwsApprovalNotice(AppLocalizations i18n, CryptoWallet wallet) {
  if (wallet is! MoneroWallet) return null;
  return switch (wallet.lwsPendingApproval) {
    null => null,
    LwsPendingApproval.account => WarningCallout(i18n.shared.lwsAwaitingApprovalAccount),
    LwsPendingApproval.restoreHeight => WarningCallout(
      i18n.shared.lwsAwaitingApprovalRestoreHeight,
    ),
  };
}
