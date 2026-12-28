import 'dart:io';

import 'package:flutter_svg/flutter_svg.dart';

import 'package:bip39/bip39.dart' as bip39;
// ignore: implementation_imports — the BIP39 English wordlist for per-word checks.
import 'package:bip39/src/wordlists/english.dart' show WORDLIST;
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import 'package:spice_wallet/l10n/app_localizations.dart';
import 'package:spice_wallet/l10n/shared_strings.dart';
import 'package:spice_wallet/util/platform.dart';
import 'package:spice_wallet/models/fiat_rate_model.dart';
import 'package:spice_wallet/screens/create_wallet_password.dart';
import 'package:spice_wallet/screens/desktop/onboarding_steps.dart';
import 'package:spice_wallet/util/logging.dart';
import 'package:spice_wallet/util/secure_screen.dart';
import 'package:spice_wallet/widgets/ui/ui.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_backup_platform/backup_ui.dart' show scheduleImportWalletData;

class RestoreWalletScreen extends StatefulWidget {
  const RestoreWalletScreen({super.key});

  @override
  State<RestoreWalletScreen> createState() => _RestoreWalletScreenState();
}

class _RestoreWalletScreenState extends State<RestoreWalletScreen> with SecureScreenMixin {
  static final Set<String> _wordSet = WORDLIST.toSet();

  final _restoreWalletController = RestoreWalletController();

  DateTime? _restoreDate; // null once chosen = "I'm not sure" (scan from genesis)
  bool _scanChosen = false;
  bool _isLoading = false;

  bool _valid(String w) => _wordSet.contains(w);

  /// Fills the seed fields from a scanned QR.
  ///
  /// Any `height` in the payload is ignored on purpose: Spice restores from a
  /// month, not a block, and there is no height-to-date inverse here. The user
  /// still picks the scan-from, which this screen already requires before the
  /// restore button enables.
  Future<void> _scanQrCode() async {
    final result = await Navigator.pushNamed(context, '/scan_qr');
    if (result is! String) return;

    final parsed = parseRestoreQr(result);
    if (parsed == null) return;

    _restoreWalletController.setWords(parsed.seed.trim().split(RegExp(r'\s+')));
  }

  Future<void> _openScanFrom() async {
    final i18n = AppLocalizations.of(context)!;
    final result = await showScanFromSheet(
      context: context,
      initial: _restoreDate,
      chosen: _scanChosen,
      labels: ScanFromSheetLabels(
        title: i18n.shared.restoreScanTitle,
        description: i18n.restoreScanDescription,
        pickMonth: i18n.shared.restoreScanPickMonth,
        notSure: i18n.shared.restoreScanNotSure,
        notSureDesc: i18n.shared.restoreScanNotSureDesc,
        done: i18n.shared.restoreScanDone,
        locale: Localizations.localeOf(context).toString(),
      ),
    );
    if (!mounted) return;
    if (result != null) {
      setState(() {
        _restoreDate = result.date;
        _scanChosen = true;
      });
    }
  }

  Future<void> _restore(String mnemonic, String _) async {
    if (_isLoading) return;
    if (!bip39.validateMnemonic(mnemonic)) return;

    // Linux and Windows (password-last flow): carry the seed to the password
    // step, which encrypts and creates the wallet. Elsewhere, macOS included,
    // the password is generated.
    if (typesWalletPassword) {
      Navigator.pushNamed(
        context,
        '/create_wallet_password',
        arguments: CreateWalletPasswordArgs(
          restored: true,
          startOver: StartOver.of(context),
          seed: Bip39Seed(mnemonic),
          from: RestorePoint.date(_restoreDate ?? DateTime(2014, 4, 18)),
        ),
      );
      return;
    }

    final i18n = AppLocalizations.of(context)!;
    final manager = Provider.of<WalletManager>(context, listen: false);
    final startOver = StartOver.of(context);
    setState(() => _isLoading = true);

    try {
      // From the unlock screen there may be none: that can be why the wallet
      // does not open.
      if (!manager.hasPassword) manager.useGeneratedPassword();
      await manager.restoreAll(
        seed: Bip39Seed(mnemonic),
        from: RestorePoint.date(_restoreDate ?? DateTime(2014, 4, 18)),
        startOver: startOver,
      );
    } catch (error) {
      log(LogLevel.error, error.toString());
      if (mounted) {
        setState(() => _isLoading = false);
        showBrandToast(context, i18n.shared.unknownError);
      }
      return;
    }

    manager.syncInBackground();
    if (mounted) {
      // Asks whether to import wallet data (payment details, address book).
      scheduleImportWalletData(context);
      Provider.of<FiatRateModel>(context, listen: false).startService(walletManager: manager);
      Navigator.pushNamedAndRemoveUntil(context, '/wallet_home', (route) => false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final i18n = AppLocalizations.of(context)!;

    final String scanValue;
    final TextStyle scanStyle;
    if (!_scanChosen) {
      scanValue = i18n.shared.restoreWalletNotSet;
      scanStyle = BrandText.body.copyWith(color: BrandColors.inkFaint);
    } else if (_restoreDate != null) {
      scanValue = DateFormat.yMMM(Localizations.localeOf(context).toString()).format(_restoreDate!);
      scanStyle = BrandText.amount;
    } else {
      scanValue = i18n.shared.restoreScanFromStart;
      scanStyle = BrandText.body;
    }

    final view = RestoreWalletView(
      controller: _restoreWalletController,
      embedded: isDesktop,
      labels: RestoreWalletLabels(
        title: i18n.shared.restoreWalletTitle,
        subtitle: i18n.restoreWalletSubtitle,
        seedLength: i18n.shared.restoreWalletSeedLength,
        paste: i18n.shared.restoreWalletPaste,
        restoreButton: i18n.shared.restoreWalletRestoreButton,
        badWord: (position) => i18n.shared.restoreWalletBadWord(position),
        didYouMean: (word) => i18n.shared.restoreWalletDidYouMean(word),
      ),
      seedTypes: [
        SeedTypeOption(
          id: 'bip39',
          label: 'BIP39', // single type → selector hidden, label unseen

          lengthOptions: const [12, 15, 18, 21, 24],
          defaultLength: 15,
          isValidWord: _valid,
          suggestWord: _suggest,
          mnemonicError: (mnemonic) =>
              bip39.validateMnemonic(mnemonic) ? null : i18n.shared.restoreWalletChecksumError,
        ),
      ],
      restoring: _isLoading,
      onScan: (Platform.isAndroid || Platform.isIOS) ? _scanQrCode : null,
      canRestore: () => _scanChosen,
      onRestore: _restore,
      restorePointFields: ScanFromCard(
        label: i18n.shared.restoreWalletScanFrom,
        reason: i18n.shared.restoreWalletScanFromReason,
        value: scanValue,
        valueStyle: scanStyle,
        onTap: _openScanFrom,
      ),
    );

    if (!isDesktop) return view;

    // Desktop: the shared onboarding shell supplies the header, step dots and
    // Continue; the controller drives its enabled state and triggers restore.
    return ValueListenableBuilder<bool>(
      valueListenable: _restoreWalletController.canRestore,
      builder: (context, valid, _) => DesktopOnboardingScaffold(
        logo: SvgPicture.asset('assets/spice-mark.svg', height: 52, excludeFromSemantics: true),
        title: i18n.shared.restoreWalletTitle,
        description: i18n.restoreWalletSubtitle,
        step: 4,
        totalSteps: desktopOnboardingSteps,
        continueLabel: i18n.shared.restoreWalletRestoreButton,
        continueEnabled: valid,
        loading: _isLoading,
        onBack: () => Navigator.pop(context),
        onContinue: _restoreWalletController.restore,
        content: view,
      ),
    );
  }

  String? _suggestWord;
  String? _suggestResult;

  /// Closest wordlist word within edit distance 2, for the "did you mean" hint.
  /// Cached so it doesn't rescan 2048 words unless the input changed.
  String? _suggest(String word) {
    if (word == _suggestWord) return _suggestResult;
    _suggestWord = word;
    _suggestResult = _computeSuggest(word);
    return _suggestResult;
  }

  String? _computeSuggest(String word) {
    if (word.isEmpty) return null;
    String? best;
    var bestDist = 3;
    for (final w in WORDLIST) {
      if ((w.length - word.length).abs() >= bestDist) continue;
      final d = _levenshtein(word, w);
      if (d < bestDist) {
        bestDist = d;
        best = w;
      }
    }
    return best;
  }

  int _levenshtein(String a, String b) {
    final prev = List<int>.generate(b.length + 1, (i) => i);
    final cur = List<int>.filled(b.length + 1, 0);
    for (var i = 0; i < a.length; i++) {
      cur[0] = i + 1;
      for (var j = 0; j < b.length; j++) {
        final cost = a[i] == b[j] ? 0 : 1;
        cur[j + 1] = [cur[j] + 1, prev[j + 1] + 1, prev[j] + cost].reduce((x, y) => x < y ? x : y);
      }
      for (var j = 0; j <= b.length; j++) {
        prev[j] = cur[j];
      }
    }
    return prev[b.length];
  }
}
