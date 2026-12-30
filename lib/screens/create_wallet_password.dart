import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'package:spice_wallet/l10n/app_localizations.dart';
import 'package:spice_wallet/l10n/shared_strings.dart';
import 'package:spice_wallet/util/platform.dart';
import 'package:spice_wallet/models/fiat_rate_model.dart';
import 'package:spice_wallet/screens/create_wallet.dart';
import 'package:spice_wallet/screens/desktop/create_password_view.dart';
import 'package:spice_wallet/screens/desktop/onboarding_steps.dart';
import 'package:spice_wallet/util/logging.dart';
import 'package:spice_wallet/widgets/ui/ui.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_backup_platform/backup_ui.dart' show scheduleImportWalletData;

/// Desktop passes the generated/entered seed here so the wallet is created and
/// encrypted at this final step (the design's password-last flow). Absent on
/// the mobile fallback path, where the password is set before wallet creation.
class CreateWalletPasswordArgs {
  final SeedSource seed;
  final RestorePoint from;

  /// A restore from an existing seed, as opposed to a new wallet: afterwards
  /// the metadata backup reports what it found, or offers a backup file.
  final bool restored;

  /// Over a wallet that does not open, whose files are kept aside.
  final bool startOver;
  const CreateWalletPasswordArgs({
    required this.seed,
    required this.from,
    required this.restored,
    this.startOver = false,
  });
}

class CreateWalletPasswordScreen extends StatefulWidget {
  const CreateWalletPasswordScreen({super.key});

  @override
  State<CreateWalletPasswordScreen> createState() => _CreateWalletPasswordScreenState();
}

class _CreateWalletPasswordScreenState extends State<CreateWalletPasswordScreen> {
  bool _isLoading = false;

  /// Mobile fallback: store the password, then go on to the create/restore step.
  Future<void> _savePassword(String password) async {
    setState(() => _isLoading = true);
    try {
      if (mounted) {
        Provider.of<WalletManager>(context, listen: false).setWalletPassword(password);
        Navigator.pushNamed(context, '/create_wallet');
      }
    } catch (e) {
      if (mounted) showBrandToast(context, 'Failed to save password: $e');
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  /// Desktop (password-last): encrypt with this password and create the wallet
  /// from the seed carried in [args].
  Future<void> _createWallet(String password, CreateWalletPasswordArgs args) async {
    setState(() => _isLoading = true);
    final manager = Provider.of<WalletManager>(context, listen: false);
    manager.setWalletPassword(password);
    try {
      await manager.restoreAll(
        seed: args.seed,
        from: args.from,
        freshSeed: !args.restored,
        startOver: args.startOver,
      );
    } catch (error) {
      log(LogLevel.error, error.toString());
      if (mounted) {
        setState(() => _isLoading = false);
        Navigator.pushNamed(
          context,
          '/create_wallet',
          arguments: CreateWalletScreenArgs(toastMessage: 'Sorry, something went wrong.'),
        );
      }
      return;
    }
    manager.syncInBackground();
    if (mounted) {
      if (args.restored) scheduleImportWalletData(context, logo: onboardingLogo());
      Provider.of<FiatRateModel>(context, listen: false).startService(walletManager: manager);
      Navigator.pushNamedAndRemoveUntil(context, '/wallet_home', (route) => false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final i18n = AppLocalizations.of(context)!;
    final args = ModalRoute.of(context)?.settings.arguments as CreateWalletPasswordArgs?;

    final labels = CreatePasswordLabels(
      title: i18n.shared.createWalletPasswordTitle,
      description: i18n.shared.createWalletPasswordDescription,
      passwordHint: i18n.shared.createWalletPasswordHint,
      confirmPasswordHint: i18n.shared.createWalletConfirmPasswordHint,
      submit: i18n.shared.continueText,
      fieldEmptyError: i18n.shared.fieldEmptyError,
      tooShortError: i18n.shared.passwordTooShortError,
      doNotMatchError: i18n.shared.passwordsDoNotMatchError,
    );

    if (isDesktop) {
      return DesktopCreatePasswordView(
        labels: labels,
        continueText: i18n.shared.continueText,
        noteLaunch: i18n.shared.onboardingPasswordNoteLaunch,
        noteNotCloud: i18n.shared.onboardingPasswordNoteNotCloud,
        strongLabel: i18n.shared.onboardingPasswordStrong,
        matchLabel: i18n.shared.onboardingPasswordMatch,
        acknowledgeLabel: i18n.onboardingPasswordAcknowledge,
        loading: _isLoading,
        onSubmit: (password) =>
            args != null ? _createWallet(password, args) : _savePassword(password),
        onBack: () => Navigator.pop(context),
      );
    }

    return CreatePasswordView(loading: _isLoading, onSubmit: _savePassword, labels: labels);
  }
}
