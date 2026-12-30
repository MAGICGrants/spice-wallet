import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'package:spice_wallet/l10n/app_localizations.dart';
import 'package:spice_wallet/l10n/shared_strings.dart';
import 'package:spice_wallet/periodic_tasks.dart' show applyBackgroundTaskRegistration;
import 'package:spice_wallet/screens/coin_home.dart';
import 'package:spice_wallet/services/foreground_sync_service.dart';
import 'package:spice_wallet/util/coin_assets.dart';
import 'package:spice_wallet/util/logging.dart';
import 'package:spice_wallet/util/platform.dart';
import 'package:spice_wallet/widgets/connection_settings_form.dart';
import 'package:spice_wallet/widgets/ui/ui.dart';
import 'package:wallet_domain/wallet_domain.dart';

class ConnectionSetupScreenArgs {
  final String coinSymbol;

  ConnectionSetupScreenArgs({required this.coinSymbol});
}

/// Desktop: connection setup as a modal (opened from the coin-settings modal).
Future<void> showConnectionSetupSheet(BuildContext context, {required String coinSymbol}) {
  return showBrandSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (ctx) => ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxSheetHeight(ctx)),
      child: ConnectionSetupScreen(coinSymbol: coinSymbol, asModal: true),
    ),
  );
}

/// Connection setup for a coin that has a server: the modal on desktop, else the
/// screen. Completes once the user is back.
Future<void> openConnectionSetup(BuildContext context, {required String coinSymbol}) => isDesktop
    ? showConnectionSetupSheet(context, coinSymbol: coinSymbol)
    : Navigator.pushNamed(
        context,
        '/connection_setup',
        arguments: ConnectionSetupScreenArgs(coinSymbol: coinSymbol),
      );

class ConnectionSetupScreen extends StatefulWidget {
  /// Set when shown as a modal; otherwise the coin comes from the route args.
  final String? coinSymbol;
  final bool asModal;

  const ConnectionSetupScreen({super.key, this.coinSymbol, this.asModal = false});

  @override
  State<ConnectionSetupScreen> createState() => _ConnectionSetupScreenState();
}

class _ConnectionSetupScreenState extends State<ConnectionSetupScreen> {
  bool? _wasConfigured;
  String? _selectedType; // 'lws' / 'node' / '' — reported by the form.

  /// Name shown in "Enter the address of your {type}.", following the form's
  /// segmented selection (Monero LWS ↔ node) rather than the persisted type.
  String _descriptionType(AppLocalizations i18n, CryptoWallet? wallet) {
    switch (_selectedType) {
      case 'lws':
        return i18n.shared.connectionTypeLws;
      case 'node':
        return i18n.shared.connectionTypeNode;
      default:
        return wallet?.connectionTypeName ?? 'server';
    }
  }

  @override
  Widget build(BuildContext context) {
    final i18n = AppLocalizations.of(context)!;
    final args = ModalRoute.of(context)?.settings.arguments as ConnectionSetupScreenArgs?;
    final coinSymbol = widget.coinSymbol ?? args?.coinSymbol ?? 'XMR';
    final manager = Provider.of<WalletManager>(context, listen: false);
    final wallet = manager.getWallet(coinSymbol);
    final connectionTypeName = _descriptionType(i18n, wallet);

    _wasConfigured ??= wallet?.connectionAddress.isNotEmpty ?? false;

    void onSaved() {
      unawaited(() async {
        try {
          // Rebuild first if the server kind changed (e.g. Monero LWS↔node),
          // then refresh against the new connection.
          await manager.applyConnectionChange(coinSymbol);
          await manager.getWallet(coinSymbol)?.load();

          // The chain's tokens (e.g. DAI) got the same server when it was
          // saved. Load their balances from it now, not at their next refresh.
          for (final token in tokensOf(manager, coinSymbol)) {
            await token.load();
          }
        } catch (e) {
          // No answer yet; the wallets try again by themselves. The rest does
          // not depend on it.
          log(LogLevel.warn, 'A saved connection did not connect: ${e.runtimeType}');
        }

        // Restart the foreground service so its isolate re-reads the new server.
        await restartForegroundSyncIfRunning();
        // Only now, with the wallet rebuilt for the new server: a background
        // task is registered only while some coin gives it work, and this
        // server may be the first (or the last) one that does. Not if the
        // rebuild failed, which leaves the wallet closed: looking for the new
        // kind's file, and not finding it, would undo what the user saved.
        if (manager.getWallet(coinSymbol)?.isLoaded ?? false) {
          await applyBackgroundTaskRegistration();
        }
      }());

      // Modal, or editing an existing connection: return to where it opened.
      // A first-time setup (from the coin card) advances into the coin home.
      if (widget.asModal || _wasConfigured == true) {
        Navigator.pop(context);
      } else {
        Navigator.pushReplacementNamed(
          context,
          '/coin_home',
          arguments: CoinHomeScreenArgs(coinSymbol: coinSymbol),
        );
      }
    }

    final form = ConnectionSettingsForm(
      coinSymbol: coinSymbol,
      saveButtonLabel: i18n.shared.save,
      onSaved: onSaved,
      // Modal sizes to content (inline Save); the full screen pins Save to the
      // bottom of the available height.
      pinnedSave: !widget.asModal,
      onConnectionTypeChanged: (type) {
        if (type != _selectedType) setState(() => _selectedType = type);
      },
    );

    // The dialog's title in the desktop modal.
    final title = Semantics(
      header: true,
      namesRoute: widget.asModal,
      child: Text(i18n.shared.connectionSetupTitle, style: BrandText.title),
    );

    final body = Column(
      mainAxisSize: widget.asModal ? MainAxisSize.min : MainAxisSize.max,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!widget.asModal)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            child: BrandScreenHeader(
              onBack: () => Navigator.pop(context),
              center: CoinBadge(wallet: wallet, fallback: coinSymbol),
            ),
          ),
        Padding(
          padding: EdgeInsets.fromLTRB(
            // Desktop modal: the card owns the edge padding.
            widget.asModal ? 0 : 20,
            widget.asModal ? 0 : 14,
            widget.asModal ? 0 : 20,
            0,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // In the modal there's no header, so the coin mark leads the title
              // (as the LWS keys modal does).
              if (widget.asModal && wallet != null)
                Row(
                  children: [
                    ExcludeSemantics(
                      child: CoinMark(
                        coinSymbol: wallet.coinSymbol,
                        iconAsset: wallet.iconAsset,
                        size: 34,
                      ),
                    ),
                    const SizedBox(width: 11),
                    Expanded(child: title),
                  ],
                )
              else
                title,
              const SizedBox(height: 8),
              Text(
                _selectedType == 'lws'
                    ? i18n.connectionSetupDescriptionLws(connectionTypeName)
                    : i18n.connectionSetupDescription(connectionTypeName),
                style: BrandText.bodyMuted.copyWith(fontSize: 13, height: 1.5),
              ),
            ],
          ),
        ),
        const SizedBox(height: 22),
        if (widget.asModal)
          Flexible(child: SingleChildScrollView(child: form))
        else
          Expanded(child: form),
      ],
    );

    if (widget.asModal) return body;

    return Scaffold(
      backgroundColor: BrandColors.paper,
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 500), child: body),
        ),
      ),
    );
  }
}
