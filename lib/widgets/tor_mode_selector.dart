import 'dart:io';

import 'package:flutter/material.dart';

import 'package:spice_wallet/l10n/app_localizations.dart';
import 'package:spice_wallet/l10n/shared_strings.dart';
import 'package:spice_wallet/util/platform.dart';
import 'package:spice_wallet/services/tor_settings_service.dart';
import 'package:spice_wallet/util/socks_http.dart';
import 'package:spice_wallet/widgets/ui/ui.dart';

/// The current choice made in a [TorModeSelector]. [canCommit] is false until a
/// mode is picked, and (for External) a connection test passes.
class TorSelection {
  final TorMode? mode;
  final String port;
  final bool useOrbot;
  final bool canCommit;

  const TorSelection({
    required this.mode,
    required this.port,
    required this.useOrbot,
    required this.canCommit,
  });
}

/// The three-way Tor mode picker (Built-in / External / No Tor) shared by the
/// onboarding "Tor choice" step and the settings Tor sheet. External expands
/// inline with its SOCKS port / Orbot / connection-test controls. Reports every
/// change via [onChanged] so the host can gate its Continue/Save button.
class TorModeSelector extends StatefulWidget {
  final TorMode? initialMode;
  final String initialPort;
  final bool initialUseOrbot;
  final ValueChanged<TorSelection> onChanged;

  const TorModeSelector({
    super.key,
    this.initialMode,
    this.initialPort = '9050',
    this.initialUseOrbot = false,
    required this.onChanged,
  });

  @override
  State<TorModeSelector> createState() => _TorModeSelectorState();
}

class _TorModeSelectorState extends State<TorModeSelector> {
  late TorMode? _selected = widget.initialMode;
  late final TextEditingController _portController = TextEditingController(
    text: widget.initialPort,
  );
  late bool _useOrbot = widget.initialUseOrbot;
  bool _testing = false;
  bool _tested = false;
  bool _testOk = false;

  bool get _canCommit => _selected != null && (_selected != TorMode.external || _testOk);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _emit());
  }

  @override
  void dispose() {
    _portController.dispose();
    super.dispose();
  }

  void _emit() {
    widget.onChanged(
      TorSelection(
        mode: _selected,
        port: _portController.text,
        useOrbot: _useOrbot,
        canCommit: _canCommit,
      ),
    );
  }

  void _select(TorMode mode) {
    setState(() {
      _selected = mode;
      _tested = false;
      _testOk = false;
    });
    _emit();
  }

  Future<void> _test() async {
    if (_testing) return;
    setState(() {
      _testing = true;
      _tested = true;
      _testOk = false;
    });
    _emit();
    try {
      final port = int.tryParse(_portController.text.trim());
      if (port == null || port < 1 || port > 65535) {
        if (mounted) setState(() => _testOk = false);
        return;
      }
      final proxy = (host: InternetAddress.loopbackIPv4, port: port);
      final response = await makeSocksHttpRequest(
        'GET',
        'https://check.torproject.org/api/ip',
        proxy,
      ).timeout(const Duration(seconds: 15));
      final isTor = response.jsonBody != null && response.jsonBody['IsTor'] == true;
      if (mounted) setState(() => _testOk = response.statusCode == HttpStatus.ok && isTor);
    } catch (_) {
      if (mounted) setState(() => _testOk = false);
    } finally {
      if (mounted) setState(() => _testing = false);
      _emit();
    }
  }

  @override
  Widget build(BuildContext context) {
    final i18n = AppLocalizations.of(context)!;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ModeSelectCard(
          title: i18n.shared.torChoiceBuiltInTitle,
          description: i18n.shared.torChoiceBuiltInDesc(appShortName),
          selected: _selected == TorMode.builtIn,
          onTap: () => _select(TorMode.builtIn),
        ),
        const SizedBox(height: 9),
        ModeSelectCard(
          title: i18n.shared.torSettingsModeExternal,
          description: i18n.shared.torChoiceExternalDesc,
          selected: _selected == TorMode.external,
          onTap: () => _select(TorMode.external),
          expanded: _externalFields(i18n, isMobile),
        ),
        const SizedBox(height: 9),
        ModeSelectCard(
          title: i18n.shared.torSettingsModeDisabled,
          description: i18n.shared.torChoiceNoTorDesc,
          selected: _selected == TorMode.disabled,
          onTap: () => _select(TorMode.disabled),
        ),
      ],
    );
  }

  Widget _externalFields(AppLocalizations i18n, bool isMobile) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TorPortField(
          controller: _portController,
          label: i18n.shared.torSettingsSocksPortLabel,
          onChanged: () {
            setState(() {
              _tested = false;
              _testOk = false;
            });
            _emit();
          },
        ),
        if (isMobile)
          OrbotCheck(
            value: _useOrbot,
            label: Platform.isIOS ? i18n.shared.torUseOrbotLabelIos : i18n.shared.torUseOrbotLabel,
            onChanged: (v) {
              setState(() {
                _useOrbot = v;
                if (v) _portController.text = '9050';
                _tested = false;
                _testOk = false;
              });
              _emit();
            },
          ),
        const SizedBox(height: BrandSpacing.md),
        Row(
          children: [
            Expanded(
              child: TorTestStatus(
                testing: _testing,
                tested: _tested,
                ok: _testOk,
                connectedLabel: i18n.shared.torChoiceConnected,
                failedLabel: i18n.shared.torChoiceTestFailed,
              ),
            ),
            const SizedBox(width: BrandSpacing.md),
            TorTestChip(
              label: i18n.shared.torSettingsTestConnectionButton,
              onTap: _testing ? null : _test,
            ),
          ],
        ),
      ],
    );
  }
}

/// The inline connection-test status for the external-Tor controls: a spinner
/// while [testing], then a success dot / error icon with label once [tested].
/// Shared by the settings Tor sheet and the desktop onboarding Tor step.
class TorTestStatus extends StatelessWidget {
  final bool testing;
  final bool tested;
  final bool ok;
  final String connectedLabel;
  final String failedLabel;

  const TorTestStatus({
    super.key,
    required this.testing,
    required this.tested,
    required this.ok,
    required this.connectedLabel,
    required this.failedLabel,
  });

  // One live region across every state, so each result is spoken as it comes.
  @override
  Widget build(BuildContext context) =>
      Semantics(container: true, liveRegion: true, child: _status(context));

  Widget _status(BuildContext context) {
    if (testing) {
      return Align(
        alignment: Alignment.centerLeft,
        child: SizedBox(
          width: 16,
          height: 16,
          child: CircularProgressIndicator(
            strokeWidth: 2,
            color: BrandColors.primary,
            semanticsLabel: AppLocalizations.of(context)!.shared.a11yLoading,
          ),
        ),
      );
    }
    if (!tested) return const SizedBox.shrink();
    if (ok) {
      return Row(
        children: [
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(color: BrandColors.success, shape: BoxShape.circle),
          ),
          const SizedBox(width: BrandSpacing.sm),
          Text(
            connectedLabel,
            style: BrandText.caption.copyWith(
              color: BrandColors.success,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      );
    }
    return Row(
      children: [
        Icon(Icons.error_outline, color: BrandColors.error, size: 18),
        const SizedBox(width: BrandSpacing.sm),
        Text(
          failedLabel,
          style: BrandText.caption.copyWith(color: BrandColors.error, fontWeight: FontWeight.w500),
        ),
      ],
    );
  }
}

/// The SOCKS port of an external Tor, inside the choice's card. Shared by the
/// settings Tor sheet and the desktop onboarding Tor step.
class TorPortField extends StatelessWidget {
  final TextEditingController controller;
  final String label;
  final VoidCallback onChanged;

  const TorPortField({
    super.key,
    required this.controller,
    required this.label,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) => InsetField(
    nested: true,
    number: true,
    label: label,
    icon: HeadingIcons.port,
    controller: controller,
    hint: '9050',
    onChanged: (_) => onChanged(),
  );
}

/// The button that tests the connection.
class TorTestChip extends StatelessWidget {
  final String label;
  final VoidCallback? onTap;

  const TorTestChip({super.key, required this.label, required this.onTap});

  @override
  Widget build(BuildContext context) =>
      BrandButton.secondary(label: label, dense: true, expand: false, onPressed: onTap);
}
