import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:wallet_ui/wallet_ui.dart' as shared;

import 'package:spice_wallet/l10n/app_localizations.dart';
import 'package:spice_wallet/l10n/shared_strings.dart';
import 'package:spice_wallet/models/fiat_rate_model.dart';
import 'package:spice_wallet/util/amount_units.dart';
import 'package:spice_wallet/util/logging.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_fiat/wallet_fiat.dart' show baseUnitsToFiatMinor;
import 'package:wallet_infra/wallet_infra.dart' show RequestNotSentException;

class ConfirmSendScreenArgs {
  final String coinSymbol;
  final PendingTransaction tx;
  final String destinationAddress;
  final String? destinationOpenAlias;
  final String? destinationContactName;

  /// The address [destinationContactName] belongs to; the name is shown only
  /// when it is [destinationAddress].
  final String? destinationContactAddress;

  /// The fiat amount the user typed, in the currency's minor units, when it is
  /// what [tx] sends. The sheet shows it as typed instead of recomputing it.
  final BigInt? typedFiatMinor;

  ConfirmSendScreenArgs({
    required this.coinSymbol,
    required this.tx,
    required this.destinationAddress,
    this.destinationOpenAlias,
    this.destinationContactName,
    this.destinationContactAddress,
    this.typedFiatMinor,
  });
}

/// Sentinel spliced into the high-fee warning so the shared view can bold the
/// percentage regardless of locale (the sentence itself contains spaces).
const _highFeeToken = '\u0000';
const _highFeeThreshold = 0.10;

/// Outcome of the confirm-send flow, so the caller can route and message each
/// case distinctly. [unresolved] is a broadcast whose reply was lost: the tx is
/// recorded and may be in the network, so it is terminal (route home) but must
/// not read as a clean "Sent!". After [buildAgain] the form stays, and what it
/// had built is not to be used: the server said it refused this payment, which
/// the next one has to exclude, or the wallet stopped it because of an earlier
/// payment. [cancelled] is also a payment that never reached the server: nothing
/// was sent, the user has been told, and the form can send what it has built.
enum ConfirmSendResult { sent, unresolved, buildAgain, cancelled }

/// Presents the "Confirm Send" review as the shared brand bottom sheet. Builds
/// the display strings + high-fee flag from the wallet/tx + fiat rate, then
/// delegates to the shared [shared.showConfirmSendSheet] with `onConfirm` =
/// Spice's own `commitTx`. On an unresolved broadcast the confirm sheet closes
/// and a warning sheet is shown instead.
///
/// [onSending] is called when the payment goes out, for the form underneath to
/// take no other until this returns.
Future<ConfirmSendResult> showConfirmSendSheet(
  BuildContext context,
  ConfirmSendScreenArgs args, {
  VoidCallback? onSending,
}) async {
  final i18n = AppLocalizations.of(context)!;
  final manager = Provider.of<WalletManager>(context, listen: false);
  final fiatRate = Provider.of<FiatRateModel>(context, listen: false);
  final wallet = manager.getWallet(args.coinSymbol);

  final coinSymbol = wallet?.coinSymbol ?? args.coinSymbol;
  final feeSymbol = wallet?.feeCoinSymbol ?? coinSymbol;
  final feeIsForeign = wallet?.feeIsForeign ?? false;

  final amount = wallet == null
      ? 0.0
      : displayAmount(args.tx.amountBaseUnits, wallet.baseUnitDecimals);
  final fee = wallet == null
      ? 0.0
      : displayAmount(args.tx.feeBaseUnits, wallet.feeBaseUnitDecimals);

  final quote = fiatRate.quoteFor(coinSymbol);
  final coinRate = quote?.rate;
  // As typed when the user typed fiat; otherwise the exact amount at the rate.
  final amountFiatMinor = quote == null || wallet == null
      ? null
      : args.typedFiatMinor ??
            baseUnitsToFiatMinor(
              args.tx.amountBaseUnits,
              quote.rate,
              coinDecimals: wallet.baseUnitDecimals,
              fiatDecimals: quote.currency.decimals,
            );
  // The fee is in ETH for tokens; its fiat can't use the token's rate, so omit it.
  final networkFeeFiat = coinRate != null && !feeIsForeign ? fee * coinRate : null;

  // Every digit, straight from base units: the confirm sheet never rounds.
  final amountText = wallet == null
      ? '0 $coinSymbol'
      : shared.formatExactAmount(
          args.tx.amountBaseUnits,
          wallet.baseUnitDecimals,
          symbol: coinSymbol,
        );
  String fiatText(BigInt minorUnits) => shared.formatFiat(
    minorUnits.toDouble() / math.pow(10, quote!.currency.decimals),
    quote.currency,
  );
  // One coin pays for both: the exact sum. A token's fee is in another coin, so
  // the two add up only in fiat, and only with a price for each. In fiat it is
  // the sum of the two figures above it, each rounded as it is shown.
  final totalText = wallet == null || feeIsForeign
      ? null
      : shared.formatExactAmount(
          args.tx.amountBaseUnits + args.tx.feeBaseUnits,
          wallet.baseUnitDecimals,
          symbol: coinSymbol,
        );
  final feeQuote = fiatRate.quoteFor(feeSymbol);
  final totalFiatMinor = amountFiatMinor == null || feeQuote == null || wallet == null
      ? null
      : amountFiatMinor +
            baseUnitsToFiatMinor(
              args.tx.feeBaseUnits,
              feeQuote.rate,
              coinDecimals: wallet.feeBaseUnitDecimals,
              fiatDecimals: feeQuote.currency.decimals,
            );

  final feeRatio = _feeToAmountRatio(fiatRate, wallet, args, amount, fee, feeIsForeign, feeSymbol);
  final showHighFeeWarning = feeRatio != null && feeRatio > _highFeeThreshold;

  // Set when the commit comes back unresolved; the confirm sheet still closes
  // normally, and the warning sheet is shown afterwards.
  var unresolved = false;
  // Set when the server said it refused the payment, on any try from this sheet,
  // or the wallet would not send it. In the second case the sheet closes too, and
  // the user is told why afterwards.
  var buildAgain = false;
  TxBuildFailure? stopped;
  // Set when the request never reached the server; the sheet closes (nothing was
  // sent) and the user lands back on the send form with the error toast shown.
  var connectionFailed = false;

  final committed = await shared.showConfirmSendSheet(
    context: context,
    labels: shared.ConfirmSendLabels(
      title: i18n.shared.confirmSendTitle,
      description: i18n.shared.confirmSendDescription,
      amount: i18n.shared.amount,
      networkFee: i18n.shared.networkFee,
      total: i18n.shared.confirmSendTotal,
      address: i18n.shared.address,
      send: i18n.shared.confirmSendButton(amountText),
      cancel: i18n.shared.cancel,
    ),
    coinSymbol: coinSymbol,
    iconAsset: wallet?.iconAsset ?? '',
    amountText: amountText,
    amountFiat: amountFiatMinor != null ? fiatText(amountFiatMinor) : null,
    feeText: wallet == null
        ? '0 $feeSymbol'
        : shared.formatExactAmount(
            args.tx.feeBaseUnits,
            wallet.feeBaseUnitDecimals,
            symbol: feeSymbol,
          ),
    feeFiat: networkFeeFiat != null ? shared.formatFiat(networkFeeFiat, quote!.currency) : null,
    totalText: totalText,
    totalFiat: totalFiatMinor != null ? fiatText(totalFiatMinor) : null,
    address: args.destinationAddress,
    openAlias: args.destinationOpenAlias,
    contactName: args.destinationContactName,
    contactAddress: args.destinationContactAddress,
    showHighFeeWarning: showHighFeeWarning,
    highFeeWarning: showHighFeeWarning
        ? i18n.shared.confirmSendHighFeeWarning(_highFeeToken)
        : null,
    highFeeToken: _highFeeToken,
    highFeePercent: showHighFeeWarning ? '${(feeRatio * 100).round()}%' : null,
    onConfirm: () {
      onSending?.call();
      return _commitTx(
        context,
        args,
        onUnresolved: () => unresolved = true,
        onRefused: () => buildAgain = true,
        onStopped: (failure) {
          buildAgain = true;
          stopped = failure;
        },
        onConnectionFailed: () => connectionFailed = true,
      );
    },
  );

  if (unresolved) {
    if (context.mounted) await _showUnresolvedSendSheet(context);
    return ConfirmSendResult.unresolved;
  }
  if (stopped case final failure?) {
    if (context.mounted) await shared.showTxBuildFailure(context, i18n.shared, failure);
    return ConfirmSendResult.buildAgain;
  }
  // Nothing was sent: the sheet is already closed, the toast is shown, and the
  // user stays on the send form to retry — not a success, so no navigation.
  if (committed == true && !connectionFailed) return ConfirmSendResult.sent;
  return buildAgain ? ConfirmSendResult.buildAgain : ConfirmSendResult.cancelled;
}

/// Commits the transaction. Surfaces its own errors as snackbars (matching the
/// prior behaviour) and rethrows so the shared sheet keeps itself open on
/// failure; on success it returns normally and the sheet pops `true`.
///
/// An unresolved broadcast is neither: it calls [onUnresolved] and returns
/// normally so the sheet closes, and the caller shows the warning sheet. It must
/// not be retried from the open sheet.
Future<void> _commitTx(
  BuildContext context,
  ConfirmSendScreenArgs args, {
  required VoidCallback onUnresolved,
  required VoidCallback onRefused,
  required ValueChanged<TxBuildFailure> onStopped,
  required VoidCallback onConnectionFailed,
}) async {
  final manager = Provider.of<WalletManager>(context, listen: false);
  final i18n = AppLocalizations.of(context)!;
  final wallet = manager.getWallet(args.coinSymbol);
  if (wallet == null) return;

  try {
    await wallet.commitTx(args.tx, args.destinationAddress);
  } on BroadcastFailure catch (failure) {
    if (failure.outcome == BroadcastOutcome.unknown) {
      // The bytes may be in the network and the tx is recorded as unresolved.
      // Close the sheet (return normally) and let the caller warn, rather than
      // claim success or leave a retry button that would build a second payment.
      onUnresolved();
      return;
    }
    // Rejected, by the server's word: keep the sheet open to retry, which sends
    // the same bytes and so cannot pay twice.
    onRefused();
    if (context.mounted) shared.showBrandToast(context, i18n.shared.unknownError);
    rethrow;
  } on TxBuildFailure catch (failure) {
    // Not sent, because of an earlier payment. Close the sheet (return normally)
    // and let the caller say what became of that one. Then the form builds this
    // one again, for the user to confirm if they still want it.
    onStopped(failure);
    return;
  } on RequestNotSentException {
    // Never reached the server (no connection / Tor circuit): nothing was sent.
    // Close the sheet and return to the form rather than leave it open.
    if (context.mounted) shared.showBrandToast(context, i18n.shared.sendNoConnectionError);
    onConnectionFailed();
    return;
  } on FormatException catch (error) {
    // A definite rejection: nothing moved, and the message carries the
    // daemon's reason (node mode, and LWS servers that send it).
    if (context.mounted) {
      shared.showBrandToast(context, error.message);
    }
    rethrow;
  } catch (error) {
    log(LogLevel.error, error.toString());
    if (context.mounted) {
      shared.showBrandToast(context, i18n.shared.unknownError);
    }
    rethrow;
  }
}

/// Warns that a send went out but was never confirmed, so it may or may not be in
/// the network. Single acknowledgement — there is nothing to retry here; the tx
/// is in history and the next sync settles it.
Future<void> _showUnresolvedSendSheet(BuildContext context) {
  final i18n = AppLocalizations.of(context)!;
  return shared.showBrandSheet<void>(
    context: context,
    builder: (sheetContext) => SafeArea(
      top: false,
      child: Padding(
        padding: shared.isDesktopModal ? EdgeInsets.zero : const EdgeInsets.fromLTRB(22, 8, 22, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const shared.SheetHandle(),
            Row(
              children: [
                shared.SheetIcon(
                  icon: Icons.warning_rounded,
                  bg: shared.BrandColors.warningBg,
                  color: shared.BrandColors.warning,
                ),
                const SizedBox(width: 11),
                Expanded(
                  child: Semantics(
                    header: true,
                    namesRoute: true,
                    child: Text(i18n.shared.warning, style: shared.BrandText.sheetTitle),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 7),
            Text(
              i18n.shared.txDetailsUnknownStatus,
              style: shared.BrandText.bodyMuted.copyWith(fontSize: 13, height: 1.5),
            ),
            const SizedBox(height: 18),
            shared.BrandButton(
              label: i18n.shared.close,
              onPressed: () => Navigator.pop(sheetContext),
            ),
          ],
        ),
      ),
    ),
  );
}

/// Fee as a fraction of the amount, or null when it can't be determined (token
/// send with no fiat rate). Same-currency fees compare directly; foreign
/// (token) fees compare in fiat.
double? _feeToAmountRatio(
  FiatRateModel fiatRate,
  CryptoWallet? wallet,
  ConfirmSendScreenArgs args,
  double amount,
  double fee,
  bool feeIsForeign,
  String feeSymbol,
) {
  if (amount <= 0) return null;
  if (!feeIsForeign) return fee / amount;

  final amountRate = fiatRate.rateFor(wallet?.coinSymbol ?? args.coinSymbol);
  final feeRate = fiatRate.rateFor(feeSymbol);
  if (amountRate == null || feeRate == null) return null;

  final amountFiat = amount * amountRate;
  if (amountFiat <= 0) return null;
  return (fee * feeRate) / amountFiat;
}
