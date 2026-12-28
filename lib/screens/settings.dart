import 'dart:io';

import 'package:flutter/material.dart';
import 'package:spice_wallet/app_version.dart';
import 'package:spice_wallet/util/logging.dart';
import 'package:spice_wallet/util/platform.dart';
import 'package:provider/provider.dart';

import 'package:spice_wallet/l10n/app_localizations.dart';
import 'package:spice_wallet/l10n/shared_strings.dart';
import 'package:spice_wallet/models/fiat_rate_model.dart';
import 'package:spice_wallet/widgets/fiat_api_settings_sheet.dart';
import 'package:spice_wallet/widgets/open_alias_sheet.dart';
import 'package:spice_wallet/widgets/security_checklist_setup.dart';
import 'package:spice_wallet/widgets/tor_settings_sheet.dart';
import 'package:spice_wallet/models/language_model.dart';
import 'package:spice_wallet/models/theme_model.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:spice_wallet/services/foreground_sync_service.dart';
import 'package:spice_wallet/services/notifications_service.dart';
import 'package:spice_wallet/services/shared_preferences_service.dart';
import 'package:spice_wallet/services/tor_settings_service.dart';
import 'package:spice_wallet/widgets/sync_frequency_sheet.dart';
import 'package:spice_wallet/widgets/theme_language_sheets.dart';
import 'package:spice_wallet/widgets/ui/ui.dart';
import 'package:spice_wallet/screens/reveal_seed.dart';
import 'package:spice_wallet/widgets/wallet_navigation_bar.dart';
import 'package:wallet_backup_platform/backup_ui.dart' show BackupLocalizations;
import 'package:wallet_fhse/security_keys_ui.dart'
    show AppLockTile, DesktopAutoLockTile, FhseLocalizations, SecurityKeysState, securityKeysState;
import 'package:wallet_fhse/wallet_fhse.dart' show SecurityKeyService;
import 'package:wallet_infra/wallet_infra.dart'
    show NumberSeparators, SyncFrequency, loadSyncFrequency;

/// Desktop: settings as a wide centered modal (opened from the sidebar); mobile
/// keeps the full-screen tab.
Future<void> showSettingsSheet(BuildContext context) {
  return showBrandSheet<void>(
    context: context,
    isScrollControlled: true,
    maxWidth: 720,
    builder: (ctx) => ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 640),
      child: const SettingsScreen(asModal: true),
    ),
  );
}

class SettingsScreen extends StatefulWidget {
  /// Content-only render for the desktop settings modal (2-column, no shell).
  final bool asModal;

  const SettingsScreen({super.key, this.asModal = false});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  var _newTxNotificationsEnabled = false;
  var _syncFrequency = SyncFrequency.periodic;
  var _loggingEnabled = false;
  var _testnetCoinsEnabled = false;
  SecurityKeysState? _securityKeys;
  FiatApiMode _fiatMode = FiatApiMode.torOnly;
  OpenAliasMode _openAliasMode = OpenAliasMode.torOnly;
  var _checklistShown = true;
  // Toggles animate only after the stored values have loaded, so they don't
  // slide from off→on when the screen first appears.
  var _animateToggles = false;

  @override
  void initState() {
    super.initState();
    _loadPreferences();
  }

  void _loadPreferences() async {
    final newTxNotificationsEnabled =
        await SharedPreferencesService.get<bool>(SharedPreferencesKeys.notificationsEnabled) ??
        false;

    final loggingEnabled =
        await SharedPreferencesService.get<bool>(SharedPreferencesKeys.loggingEnabled) ?? false;

    final testnetCoinsEnabled =
        await SharedPreferencesService.get<bool>(SharedPreferencesKeys.testnetCoinsEnabled) ??
        false;

    final fiatMode = await FiatRateModel.loadFiatApiMode();
    final openAliasMode = await OpenAliasMode.load();
    final checklist = await SecurityChecklistSettings.load();
    final syncFrequency = await loadSyncFrequency();
    await _loadSecurityKeys();

    if (!mounted) return;
    setState(() {
      _newTxNotificationsEnabled = newTxNotificationsEnabled;
      _loggingEnabled = loggingEnabled;
      _testnetCoinsEnabled = testnetCoinsEnabled;
      _fiatMode = fiatMode;
      _openAliasMode = openAliasMode;
      _checklistShown = checklist.showOnHome;
      _syncFrequency = syncFrequency;
    });
    // Enable animation a frame after the loaded values are painted.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() => _animateToggles = true);
    });
  }

  Future<void> _loadSecurityKeys() async {
    if (!SecurityKeyService.isSupportedPlatform) return;
    try {
      final state = await securityKeysState();
      if (mounted) setState(() => _securityKeys = state);
    } catch (_) {
      // Advanced Security says what went wrong; the rest of Settings loads.
    }
  }

  Future<void> _openAdvancedSecurity() async {
    await Navigator.pushNamed(context, '/advanced_security');
    await _loadSecurityKeys();
  }

  String _securityKeysValue(FhseLocalizations i18n) {
    final state = _securityKeys;
    if (state == null || !state.engaged) return i18n.advancedSecurityOff;
    if (state.unreadable) return i18n.advancedSecurityNeedsAttention;
    return i18n.advancedSecurityKeyCount(state.keys.length);
  }

  void _setTestnetCoinsEnabled(bool value) async {
    setState(() {
      _testnetCoinsEnabled = value;
    });

    final manager = Provider.of<WalletManager>(context, listen: false);
    await manager.setTestnetCoinsEnabled(value);

    if (mounted) {
      final fiatRate = Provider.of<FiatRateModel>(context, listen: false);
      fiatRate.startService(walletManager: manager);
    }
  }

  /// Only whether a background run that finds a payment says so. Whether runs
  /// happen at all is Sync Frequency's.
  void _setTxNotificationsEnabled(bool value) async {
    if (value) {
      final isAllowed = await NotificationService().promptPermission();
      if (!mounted) return;
      if (!isAllowed) {
        setState(() => _newTxNotificationsEnabled = false);
        return;
      }
      await SharedPreferencesService.set<bool>(SharedPreferencesKeys.notificationsEnabled, true);
    } else {
      await SharedPreferencesService.set<bool>(SharedPreferencesKeys.notificationsEnabled, false);
    }
    if (!mounted) return;
    setState(() => _newTxNotificationsEnabled = value);
  }

  void _showSyncFrequency() async {
    final frequency = await showSyncFrequencySettings(context);
    if (frequency != null && mounted) setState(() => _syncFrequency = frequency);
  }

  void _setLoggingEnabled(bool value) async {
    setState(() {
      _loggingEnabled = value;
    });

    await SharedPreferencesService.set<bool>(SharedPreferencesKeys.loggingEnabled, value);
  }

  void _exportLogs() async {
    final i18n = AppLocalizations.of(context)!;

    try {
      final logFiles = await getLogFiles();

      if (logFiles.isEmpty) {
        if (mounted) {
          showBrandToast(context, i18n.shared.settingsExportLogsError);
        }
        return;
      }

      if (mounted) {
        ExportLogsDialog.show(
          context,
          logFiles,
          ExportLogsLabels(
            title: i18n.shared.settingsExportLogsLabel,
            cancel: i18n.shared.cancel,
            exportError: i18n.shared.settingsExportLogsFailed,
          ),
        );
      }
    } catch (e) {
      // Not "no logs found": the listing itself failed, which is a different
      // thing to tell the user than an empty list.
      if (mounted) {
        showBrandToast(context, i18n.shared.settingsExportLogsFailed);
      }
    }
  }

  void _showDeleteWalletDialog() {
    final i18n = AppLocalizations.of(context)!;
    showConfirmSheet(
      context: context,
      icon: Icons.delete_outline,
      iconBg: BrandColors.errorBg,
      iconColor: BrandColors.error,
      title: i18n.shared.settingsDeleteWalletButton,
      body: i18n.shared.settingsDeleteWalletDialogText,
      confirmLabel: i18n.shared.settingsDeleteWalletDialogDeleteButton,
      cancelLabel: i18n.shared.cancel,
      onConfirm: _deleteWallet,
    );
  }

  void _showDeleteAddressBookDialog() {
    final i18n = AppLocalizations.of(context)!;
    showConfirmSheet(
      context: context,
      icon: Icons.delete_outline,
      iconBg: BrandColors.errorBg,
      iconColor: BrandColors.error,
      title: i18n.shared.settingsDeleteAddressBookButton,
      body: i18n.shared.settingsDeleteAddressBookDialogText,
      confirmLabel: i18n.shared.settingsDeleteAddressBookDialogDeleteButton,
      cancelLabel: i18n.shared.cancel,
      onConfirm: _deleteAddressBook,
    );
  }

  // Only the address book: deleting the wallet keeps it, and this keeps the
  // wallet. A backup syncing to iCloud, Android backup or a sync folder records
  // the deletions.
  Future<void> _deleteAddressBook() async {
    final i18n = AppLocalizations.of(context)!;
    await Provider.of<ContactModel>(context, listen: false).deleteAll();
    if (mounted) showBrandToast(context, i18n.shared.settingsAddressBookDeleted);
  }

  void _showDeleteAddressLabelsDialog() {
    final i18n = AppLocalizations.of(context)!;
    showConfirmSheet(
      context: context,
      icon: Icons.delete_outline,
      iconBg: BrandColors.errorBg,
      iconColor: BrandColors.error,
      title: i18n.shared.settingsDeleteAddressLabelsButton,
      body: i18n.shared.settingsDeleteAddressLabelsDialogText,
      confirmLabel: i18n.shared.settingsDeleteAddressLabelsDialogDeleteButton,
      cancelLabel: i18n.shared.cancel,
      onConfirm: _deleteAddressLabels,
    );
  }

  // Only the labels: the addresses and their transactions stay. A backup
  // syncing to a location records the removals, as for the address book.
  Future<void> _deleteAddressLabels() async {
    final i18n = AppLocalizations.of(context)!;
    await Provider.of<AddressLabelModel>(context, listen: false).deleteAll();
    if (mounted) showBrandToast(context, i18n.shared.settingsAddressLabelsDeleted);
  }

  Future<void> _deleteWallet() async {
    final manager = Provider.of<WalletManager>(context, listen: false);
    // Tears down background sync *before* the files go, so the foreground
    // service's isolate can't keep syncing (and rewriting) a deleted wallet.
    // The order lives in wallet-core so both apps cannot drift on it.
    try {
      await stopSyncAndDeleteWallets(manager);
    } catch (e) {
      // Only when nothing was deleted: the app could not write that it began.
      log(LogLevel.error, 'Deleting the wallet failed: $e');
      if (mounted) showBrandToast(context, AppLocalizations.of(context)!.shared.unknownError);
      return;
    }
    if (mounted) {
      Navigator.pushNamedAndRemoveUntil(context, '/welcome', (Route<dynamic> route) => false);
    }
  }

  void _showFiatApiSettings() async {
    final changed = await showFiatApiSettingsSheet(context);
    if (changed == true) {
      final mode = await FiatRateModel.loadFiatApiMode();
      if (mounted) setState(() => _fiatMode = mode);
    }
  }

  void _showTrimDecimals() {
    final i18n = AppLocalizations.of(context)!;
    final fiatRate = context.read<FiatRateModel>();
    // The priced mainnet coins the wallet uses, previewed in the sheet.
    final priced = context
        .read<WalletManager>()
        .allWallets
        .where((w) => !w.isTestnet && fiatRate.isSupported(w.coinSymbol))
        .toList();
    final configured = priced.where((w) => w.connectionAddress.isNotEmpty).toList();
    showTrimDecimalsSheet(
      context,
      fiatRate: fiatRate,
      strings: i18n.shared,
      coins: [
        for (final w in configured.isEmpty ? priced : configured)
          (coinSymbol: w.coinSymbol, baseUnitDecimals: w.baseUnitDecimals),
      ],
    );
  }

  void _showNumberSeparators() => showNumberSeparatorsSheet(
    context,
    strings: AppLocalizations.of(context)!.shared,
    currency: context.read<FiatRateModel>().fiatCurrency,
  );

  void _showOpenAliasSettings() async {
    final changed = await showOpenAliasSheet(context);
    if (changed == true) {
      final mode = await OpenAliasMode.load();
      if (mounted) setState(() => _openAliasMode = mode);
    }
  }

  Future<void> _showSecurityChecklist() async {
    final saved = await showAppSecurityChecklistSheet(context);
    if (saved != true) return;
    final checklist = await SecurityChecklistSettings.load();
    if (mounted) setState(() => _checklistShown = checklist.showOnHome);
  }

  String _openAliasModeLabel(AppLocalizations i18n) => switch (_openAliasMode) {
    OpenAliasMode.torOnly => i18n.shared.fiatApiSettingsModeTorOnly,
    OpenAliasMode.clearnet => i18n.shared.clearnetOnlyChoice,
    OpenAliasMode.disabled => i18n.shared.fiatApiSettingsModeDisabled,
  };

  String _fiatModeLabel(AppLocalizations i18n) => switch (_fiatMode) {
    FiatApiMode.torOnly => i18n.shared.fiatApiSettingsModeTorOnly,
    FiatApiMode.clearnet => i18n.shared.clearnetOnlyChoice,
    FiatApiMode.disabled => i18n.shared.fiatApiSettingsModeDisabled,
  };

  String _torModeLabel(AppLocalizations i18n) =>
      switch (TorSettingsService.sharedInstance.torMode) {
        TorMode.builtIn => i18n.shared.torSettingsModeBuiltIn,
        TorMode.external => i18n.shared.torSettingsModeExternal,
        TorMode.disabled => i18n.shared.torSettingsModeDisabled,
      };

  void _showTorSettings() async {
    final changed = await showTorSettingsSheet(context);
    // Disabling Tor can auto-disable a Tor-only fiat mode, so refresh the row.
    if (changed == true) {
      final mode = await FiatRateModel.loadFiatApiMode();
      if (mounted) setState(() => _fiatMode = mode);
    }
  }

  /// Opens the recovery phrase, which needs a passing App Lock every time: the
  /// `/reveal_seed` route is an AppLockGate, so every path to it (Settings, a
  /// deep link) asks, and the desktop sheet ([showRevealSeedSheet]) asks itself.
  void _revealSeed() async {
    if (isDesktop) {
      await showRevealSeedSheet(context);
    } else {
      Navigator.pushNamed(context, '/reveal_seed');
    }
  }

  static const _languageNames = {'en': 'English', 'pt': 'Português'};

  @override
  Widget build(BuildContext context) {
    final i18n = AppLocalizations.of(context)!;
    final language = context.watch<LanguageModel>();
    final theme = context.watch<ThemeModel>();

    final themeLabel = {
      'system': i18n.shared.settingsThemeSystem,
      'light': i18n.shared.settingsThemeLight,
      'dark': i18n.shared.settingsThemeDark,
    }[theme.theme];

    final fiatRate = context.watch<FiatRateModel>();
    final fiatCode = fiatRate.fiatCode;
    final hasContacts = context.watch<ContactModel>().contacts.isNotEmpty;
    final hasLabels = context.watch<AddressLabelModel>().count > 0;
    final fiatSubtitle = _fiatMode == FiatApiMode.disabled
        ? _fiatModeLabel(i18n)
        : '${_fiatModeLabel(i18n)} · $fiatCode';

    final groups = <Widget>[
      SettingsGroup(
        label: i18n.shared.settingsSectionGeneral,
        tiles: [
          SettingsNavTile(
            title: i18n.shared.settingsThemeLabel,
            value: themeLabel,
            onTap: () => showThemeSheet(context),
          ),
          SettingsNavTile(
            title: i18n.shared.settingsLanguageLabel,
            value: _languageNames[language.language] ?? language.language.toUpperCase(),
            onTap: () => showLanguageSheet(context),
          ),
          SettingsLinkTile(
            title: i18n.shared.settingsFiatApiSettingsLabel,
            subtitle: fiatSubtitle,
            linkLabel: i18n.shared.settingsLwsViewKeysButton,
            onTap: _showFiatApiSettings,
          ),
          // Needs a price to work from, so it is only offered with prices on.
          if (_fiatMode != FiatApiMode.disabled)
            SettingsNavTile(
              title: i18n.shared.trimDecimalsLabel,
              value: trimDecimalsValue(i18n.shared, fiatRate.trimDecimals, fiatRate.fiatCurrency),
              onTap: _showTrimDecimals,
            ),
          SettingsNavTile(
            title: i18n.shared.numberSeparatorsLabel,
            value: numberSeparatorsValue(NumberSeparators.current),
            onTap: _showNumberSeparators,
          ),
        ],
      ),
      SettingsGroup(
        label: i18n.shared.settingsSectionSecurityPrivacy,
        tiles: [
          // Always on: how long the app may be away before it asks again.
          const AppLockTile(),
          if (isDesktopOS) const DesktopAutoLockTile(),
          if (SecurityKeyService.isSupportedPlatform)
            SettingsNavTile(
              title: FhseLocalizations.of(context).advancedSecurityLabel,
              value: _securityKeysValue(FhseLocalizations.of(context)),
              onTap: _openAdvancedSecurity,
            ),
          SettingsLinkTile(
            title: i18n.shared.settingsTorSettingsLabel,
            subtitle: _torModeLabel(i18n),
            linkLabel: i18n.shared.settingsLwsViewKeysButton,
            onTap: _showTorSettings,
          ),
          SettingsLinkTile(
            title: i18n.shared.settingsOpenAliasSettingsLabel,
            subtitle: _openAliasModeLabel(i18n),
            linkLabel: i18n.shared.settingsLwsViewKeysButton,
            onTap: _showOpenAliasSettings,
          ),
          SettingsLinkTile(
            title: i18n.shared.securityChecklistLabel,
            subtitle: _checklistShown
                ? i18n.shared.securityChecklistShown
                : i18n.shared.securityChecklistHidden,
            linkLabel: i18n.shared.settingsLwsViewKeysButton,
            onTap: _showSecurityChecklist,
          ),
        ],
      ),
      SettingsGroup(
        label: i18n.shared.settingsSectionData,
        tiles: [
          SettingsNavTile(
            title: BackupLocalizations.of(context).backupTitle,
            onTap: () => Navigator.pushNamed(context, '/metadata_backup'),
          ),
          SettingsToggleTile(
            title: i18n.shared.settingsLoggingLabel,
            description: Platform.isIOS
                ? i18n.shared.settingsLoggingDescriptionIos
                : i18n.shared.settingsLoggingDescription,
            value: _loggingEnabled,
            onChanged: _setLoggingEnabled,
            animate: _animateToggles,
          ),
          // Only meaningful with logs to export.
          if (Platform.isIOS && _loggingEnabled)
            SettingsLinkTile(
              title: i18n.shared.settingsExportLogsLabel,
              linkLabel: i18n.shared.settingsExportLogsButton,
              onTap: _exportLogs,
            ),
          // Each only while there is something to delete.
          if (hasContacts)
            SettingsLinkTile(
              title: i18n.shared.settingsDeleteAddressBookButton,
              titleColor: BrandColors.error,
              onTap: _showDeleteAddressBookDialog,
            ),
          if (hasLabels)
            SettingsLinkTile(
              title: i18n.shared.settingsDeleteAddressLabelsButton,
              titleColor: BrandColors.error,
              onTap: _showDeleteAddressLabelsDialog,
            ),
        ],
      ),
      SettingsGroup(
        label: i18n.shared.settingsSectionBehaviour,
        tiles: [
          if (isMobile)
            SettingsNavTile(
              title: i18n.shared.settingsSyncFrequencyLabel,
              value: syncFrequencyLabels(i18n).nameOf(_syncFrequency),
              onTap: _showSyncFrequency,
            ),
          if (isMobile)
            SettingsToggleTile(
              title: i18n.shared.settingsNotifyNewTxsLabel,
              description: i18n.shared.settingsNotifyNewTxsDescription,
              value: _newTxNotificationsEnabled,
              onChanged: _setTxNotificationsEnabled,
              animate: _animateToggles,
            ),
          SettingsToggleTile(
            title: i18n.settingsTestnetCoinsLabel,
            description: i18n.settingsTestnetCoinsDescription,
            value: _testnetCoinsEnabled,
            onChanged: _setTestnetCoinsEnabled,
            animate: _animateToggles,
          ),
        ],
      ),
      SettingsGroup(
        label: i18n.shared.settingsSectionWallet,
        tiles: [
          SettingsLinkTile(
            title: i18n.settingsSeedPhraseLabel,
            linkLabel: i18n.shared.settingsLwsViewKeysButton,
            onTap: _revealSeed,
          ),
          SettingsLinkTile(
            title: i18n.shared.settingsDeleteWalletButton,
            titleColor: BrandColors.error,
            onTap: _showDeleteWalletDialog,
          ),
        ],
      ),
      SettingsGroup(
        label: i18n.shared.settingsSectionAbout,
        tiles: [
          SettingsNavTile(
            title: i18n.welcomeTermsLink,
            onTap: () => Navigator.pushNamed(context, '/terms_of_service', arguments: true),
          ),
          SettingsNavTile(
            title: i18n.welcomePrivacyLink,
            onTap: () => Navigator.pushNamed(context, '/privacy_policy', arguments: true),
          ),
          SettingsNavTile(
            title: i18n.shared.settingsLicensesLabel,
            onTap: () => Navigator.pushNamed(context, '/open_source_licenses', arguments: true),
          ),
        ],
      ),
    ];

    final versionFooter = Center(
      child: Text(
        'Spice Wallet v$appVersion (build $appBuildNumber)',
        style: BrandText.caption.copyWith(color: BrandColors.inkFaint),
      ),
    );

    if (widget.asModal) return _modalBody(i18n, groups, versionFooter);

    final tiles = <Widget>[
      for (var i = 0; i < groups.length; i++) ...[if (i > 0) const SizedBox(height: 20), groups[i]],
      const SizedBox(height: 20),
      versionFooter,
    ];

    return Scaffold(
      backgroundColor: BrandColors.paper,
      bottomNavigationBar: const WalletNavigationBar(selectedIndex: 3),
      body: SafeArea(
        bottom: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                  child: BrandScreenHeader(
                    center: Text(
                      i18n.shared.settingsTitle,
                      style: BrandText.appBar.copyWith(fontSize: 16),
                    ),
                  ),
                ),
                Expanded(
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                    children: tiles,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// The desktop settings modal: a header + a two-column body of the groups that
  /// wraps to one column when the modal is narrow (design: 720px, 2 columns).
  Widget _modalBody(AppLocalizations i18n, List<Widget> groups, Widget versionFooter) {
    final hpad = isDesktopModal ? 0.0 : 20.0;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(hpad, 2, isDesktopModal ? 34 : hpad, 18),
          child: Row(
            children: [
              Container(
                width: 38,
                height: 38,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: BrandColors.orangeBg,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(Icons.tune, size: 19, color: BrandColors.primary),
              ),
              const SizedBox(width: 13),
              Semantics(
                header: true,
                namesRoute: true,
                child: Text(
                  i18n.shared.settingsTitle,
                  style: TextStyle(
                    fontFamily: 'Ubuntu',
                    fontSize: 21,
                    height: 1.25,
                    fontWeight: FontWeight.w700,
                    color: BrandColors.ink,
                  ),
                ),
              ),
            ],
          ),
        ),
        Flexible(
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(hpad, 0, hpad, 2),
            child: LayoutBuilder(
              builder: (context, constraints) {
                const gap = 20.0;
                Widget stack(List<Widget> gs, {Widget? tail}) => Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var i = 0; i < gs.length; i++) ...[
                      if (i > 0) const SizedBox(height: gap),
                      gs[i],
                    ],
                    if (tail != null) ...[const SizedBox(height: gap), tail],
                  ],
                );
                // Two columns when there's room; split the groups down the middle.
                if (constraints.maxWidth >= 520) {
                  final half = (groups.length / 2).ceil();
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(child: stack(groups.sublist(0, half))),
                      const SizedBox(width: 22),
                      Expanded(child: stack(groups.sublist(half), tail: versionFooter)),
                    ],
                  );
                }
                return stack(groups, tail: versionFooter);
              },
            ),
          ),
        ),
      ],
    );
  }
}
