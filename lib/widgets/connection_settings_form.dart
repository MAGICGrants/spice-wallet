import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'package:spice_wallet/l10n/app_localizations.dart';
import 'package:spice_wallet/l10n/shared_strings.dart';
import 'package:spice_wallet/services/tor_service.dart';
import 'package:spice_wallet/services/tor_settings_service.dart';
import 'package:spice_wallet/util/logging.dart';
import 'package:spice_wallet/widgets/ui/ui.dart';
import 'package:wallet_domain/wallet_domain.dart';

const isDemoMode = String.fromEnvironment('DEMO_MODE') == 'true';

/// Which connection a [ConnectionSettingsForm] reads/writes/tests: the wallet's
/// node server, or its optional explorer.
enum ConnectionTarget { node, explorer }

/// Shared form widget for editing a server connection (address + Tor/SSL/proxy
/// + test). Operates against the wallet identified by [coinSymbol], on either
/// the node or the explorer connection per [target].
class ConnectionSettingsForm extends StatefulWidget {
  final String coinSymbol;
  final String saveButtonLabel;
  final VoidCallback onSaved;
  final bool isInDialog;
  final Future<void> Function()? onBeforeSave;
  final ConnectionTarget target;

  /// When true the Save button is pinned to the bottom of the available height
  /// (the fields scroll above it), matching the connection-setup screen. When
  /// false Save sits inline at the end of the form (dialogs / explorer setup).
  final bool pinnedSave;

  /// Fires with the selected connection type ('lws' / 'node' / '') on load and
  /// whenever the segmented control changes, so the screen can update its copy.
  final ValueChanged<String>? onConnectionTypeChanged;

  const ConnectionSettingsForm({
    super.key,
    required this.coinSymbol,
    required this.saveButtonLabel,
    required this.onSaved,
    this.isInDialog = false,
    this.onBeforeSave,
    this.target = ConnectionTarget.node,
    this.pinnedSave = false,
    this.onConnectionTypeChanged,
  });

  @override
  State<ConnectionSettingsForm> createState() => _ConnectionSettingsFormState();
}

class _ConnectionSettingsFormState extends State<ConnectionSettingsForm> {
  final TextEditingController _addressController = TextEditingController();
  final TextEditingController _customProxyPortController = TextEditingController();

  bool _useTor = false;
  String _connectionType = '';
  List<String> _connectionTypeOptions = const [];
  bool _hasTested = false;
  bool _connectionTestIsLoading = false;
  bool _connectionSuccess = false;
  String? _errorMessage;
  TorConnectionStatus _torStatus = TorService.sharedInstance.status;
  Timer? _torStatusTimer;
  bool _testCancelled = false;
  int? _latencyMs;

  // The saved connection's raw Tor flag (before masking by the global Tor mode).
  // Used to warn when a Tor connection was silently turned off by disabling Tor.
  bool _savedConnectionUsedTor = false;

  @override
  void initState() {
    super.initState();
    _loadPersistedConnection();
  }

  @override
  void dispose() {
    _torStatusTimer?.cancel();
    _addressController.dispose();
    _customProxyPortController.dispose();
    super.dispose();
  }

  bool get _isExplorer => widget.target == ConnectionTarget.explorer;

  Future<void> _loadPersistedConnection() async {
    final manager = Provider.of<WalletManager>(context, listen: false);
    final wallet = manager.getWallet(widget.coinSymbol);
    if (wallet == null) return;

    final conn = await (_isExplorer
        ? wallet.getPersistedExplorerConnection()
        : wallet.getPersistedConnection());
    if (!mounted) return;

    final options = _isExplorer ? const <String>[] : wallet.connectionTypeOptions;

    final useTor = _startsWithTor(conn);
    final type = options.contains(conn.connectionType)
        ? conn.connectionType
        : (options.isNotEmpty ? options.first : '');
    setState(() {
      _addressController.text = conn.address;
      _customProxyPortController.text = conn.proxyPort;
      _useTor = useTor;
      _savedConnectionUsedTor = conn.useTor;
      _connectionTypeOptions = options;
      _connectionType = type;
    });
    widget.onConnectionTypeChanged?.call(_connectionType);

    _watchTorStart();
  }

  /// "Use Tor" as saved, or on for a server not set up yet when Tor is.
  bool _startsWithTor(WalletConnectionDetails saved) => startsWithTor(
    savedAddress: saved.address,
    savedUseTor: saved.useTor,
    torMode: TorSettingsService.sharedInstance.torMode,
  );

  /// Follows the built-in Tor while it starts, for a connection that uses it.
  void _watchTorStart() {
    if (_useTor && TorSettingsService.sharedInstance.torMode == TorMode.builtIn) _pollTorStatus();
  }

  Future<void> _scanQrCode() async {
    final result = await Navigator.pushNamed(context, '/scan_qr');
    if (!mounted) return;

    // Filled in exactly as if typed: the address rules run at Test and Save,
    // for a scanned address and a typed one alike.
    if (result != null && result is String) {
      final scannedAddress = cleanConnectionAddress(result);
      _addressController.text = scannedAddress;
      _onAddressChange(scannedAddress);
    }
  }

  void _onAddressChange(String rawValue) {
    final input = analyzeAddressInput(rawValue);
    final i18n = AppLocalizations.of(context)!;

    // Strip any http(s):// the user typed from the field itself so it's ignored.
    if (_addressController.text != input.cleaned) {
      _addressController.value = TextEditingValue(
        text: input.cleaned,
        selection: TextSelection.collapsed(offset: input.cleaned.length),
      );
    }

    // Never auto-disable Tor if the user already turned it on.
    _setUseTor(input.isOnion || _useTor);

    setState(() {
      _hasTested = false;
      _errorMessage = input.isRemoteIp ? i18n.shared.connectionRemoteIpNotAllowed : null;
    });

    if (input.hadProtocol) {
      showBrandToast(context, switch (input.protocolHint) {
        AddressProtocolHint.onion => i18n.shared.connectionProtocolHttpOnion,
        AddressProtocolHint.secure => i18n.shared.connectionProtocolHttps,
        AddressProtocolHint.plain => i18n.shared.connectionProtocolHttp,
      });
    }
  }

  void _onProxyPortChange(String value) {
    setState(() {
      _hasTested = false;
    });
  }

  void _setUseTor(bool? value) {
    if (value == true && TorSettingsService.sharedInstance.torMode == TorMode.disabled) {
      log(LogLevel.info, 'Tor is disabled. Not setting useTor to true.');
      value = false;
    }

    setState(() {
      _useTor = value ?? false;
      _hasTested = false;
    });

    if (value == true) {
      _customProxyPortController.text = '';

      if (TorSettingsService.sharedInstance.torMode == TorMode.builtIn) {
        _pollTorStatus();
      }
    }
  }

  void _pollTorStatus() {
    _torStatusTimer?.cancel();

    // Sync to the live status now so a stale snapshot can't keep the
    // "starting" indicator up.
    final current = TorService.sharedInstance.status;
    if (current != _torStatus) {
      setState(() => _torStatus = current);
    }
    if (current == TorConnectionStatus.connected) return;

    _torStatusTimer = Timer.periodic(const Duration(milliseconds: 100), (timer) {
      final status = TorService.sharedInstance.status;
      if (status == TorConnectionStatus.connected) {
        timer.cancel();
        if (mounted) setState(() => _torStatus = status);
      }
    });
  }

  void _setConnectionType(String value) {
    setState(() {
      _connectionType = value;
      _hasTested = false;
      _errorMessage = null;
    });
    widget.onConnectionTypeChanged?.call(value);
    _loadConnectionForType(value);
  }

  /// Swaps the fields to the server saved for [type].
  ///
  /// Servers are stored per connection type, so selecting a mode selects that
  /// mode's server. Leaving the previous mode's address in the field is how an
  /// LWS connection could be saved pointing at a Monero node, which would hand
  /// the node the private view key.
  ///
  /// A mode with nothing saved clears the field rather than inheriting the other
  /// one's address. `_initial*` is deliberately not updated: switching mode is a
  /// change, so Save stays gated on a passing test.
  Future<void> _loadConnectionForType(String type) async {
    if (_isExplorer) return;
    final manager = Provider.of<WalletManager>(context, listen: false);
    final wallet = manager.getWallet(widget.coinSymbol);
    if (wallet == null) return;

    final conn = await wallet.getPersistedConnectionForType(type);
    // The user may have tapped another type while this was in flight.
    if (!mounted || _connectionType != type) return;

    final useTor = _startsWithTor(conn);
    setState(() {
      _addressController.text = conn.address;
      _customProxyPortController.text = conn.proxyPort;
      _useTor = useTor;
      _savedConnectionUsedTor = conn.useTor;
      _hasTested = false;
      _connectionSuccess = false;
      _errorMessage = null;
    });
    _watchTorStart();
  }

  String _connectionTypeLabel(AppLocalizations i18n, String type) {
    switch (type) {
      case 'node':
        return i18n.shared.connectionTypeNode;
      case 'lws':
        return i18n.shared.connectionTypeLws;
      default:
        return type;
    }
  }

  String _connectionAddressErrorMessage(AppLocalizations i18n, ConnectionAddressError error) =>
      switch (error) {
        ConnectionAddressError.remoteIp => i18n.shared.connectionRemoteIpNotAllowed,
        ConnectionAddressError.pathNotSupported => i18n.shared.connectionPathNotSupported,
        ConnectionAddressError.localOverTor => i18n.shared.connectionLocalOverTorNotAllowed,
        ConnectionAddressError.onionNeedsTor => i18n.shared.connectionOnionNeedsTor,
      };

  /// Resolves the SOCKS proxy port to pass to `wallet.testConnection`.
  /// When the user enabled Tor, this comes from the running TorService;
  /// otherwise it's the optional custom HTTP/SOCKS proxy field.
  Future<String?> _resolveProxyPort() async {
    if (_useTor) {
      final proxyInfo = await TorSettingsService.sharedInstance.getProxy();
      return proxyInfo?.port.toString();
    }
    final custom = _customProxyPortController.text.trim();
    return custom.isEmpty ? null : custom;
  }

  /// Whether this connection may carry a path after host:port (a server behind
  /// a reverse proxy at `/wallet`). The coin decides: some clients drop a path.
  bool get _allowsPath =>
      _isExplorer ||
      (Provider.of<WalletManager>(
            context,
            listen: false,
          ).getWallet(widget.coinSymbol)?.connectionAllowsPath(_connectionType) ??
          true);

  Future _testConnection() async {
    final i18n = AppLocalizations.of(context)!;
    final manager = Provider.of<WalletManager>(context, listen: false);
    final wallet = manager.getWallet(widget.coinSymbol);
    if (wallet == null) return;

    final daemonAddress = cleanConnectionAddress(_addressController.text);

    if (isDemoMode && daemonAddress == 'demo') {
      setState(() {
        _hasTested = true;
        _connectionSuccess = true;
      });
      return;
    }

    final addrError = validateConnectionAddress(
      address: daemonAddress,
      useTor: _useTor,
      hasProxy: _customProxyPortController.text.trim().isNotEmpty,
      allowPath: _allowsPath,
    );
    if (addrError != null) {
      setState(() {
        _hasTested = false;
        _errorMessage = _connectionAddressErrorMessage(i18n, addrError);
      });
      return;
    }

    if (_useTor && TorSettingsService.sharedInstance.torMode == TorMode.disabled) {
      showBrandToast(context, i18n.shared.lwsSetupTorDisabledError);
      return;
    }

    setState(() {
      _testCancelled = false;
      _hasTested = true;
      _connectionTestIsLoading = true;
      _connectionSuccess = false;
      _errorMessage = null;
      _latencyMs = null;
    });

    final stopwatch = Stopwatch()..start();
    try {
      final proxyPort = await _resolveProxyPort();
      // Tor on but no proxy resolved (e.g. bootstrap failed): fail closed with a
      // reason instead of probing clearnet and reporting it as Tor.
      if (_useTor && (proxyPort == null || proxyPort.isEmpty)) {
        if (!mounted || _testCancelled) return;
        setState(() {
          _hasTested = false;
          _errorMessage = i18n.connectionTorUnavailable;
        });
        return;
      }
      if (_isExplorer) {
        await wallet.testExplorerConnection(
          address: daemonAddress,
          proxyPort: proxyPort,
          useTor: _useTor,
        );
      } else {
        await wallet.testConnection(
          address: daemonAddress,
          proxyPort: proxyPort,
          useTor: _useTor,
          connectionType: _connectionType,
        );
      }
      if (!mounted || _testCancelled) return;
      setState(() {
        _connectionSuccess = true;
        _latencyMs = stopwatch.elapsedMilliseconds;
      });
    } catch (error) {
      log(LogLevel.warn, 'testConnection failed: $error', coin: widget.coinSymbol);
      if (!mounted || _testCancelled) return;
      setState(() {
        _connectionSuccess = false;
      });
    } finally {
      if (mounted && !_testCancelled) {
        setState(() {
          _connectionTestIsLoading = false;
        });
      }
    }
  }

  /// Best-effort UI cancel: the in-flight network call can't be aborted, but we
  /// drop its result and return the card to the untested state.
  void _stopTest() {
    setState(() {
      _testCancelled = true;
      _hasTested = false;
      _connectionTestIsLoading = false;
      _connectionSuccess = false;
    });
  }

  Future<void> _saveConnection() async {
    final daemonAddress = cleanConnectionAddress(_addressController.text);
    final proxyAddress = _customProxyPortController.text;

    final addrError = validateConnectionAddress(
      address: daemonAddress,
      useTor: _useTor,
      hasProxy: proxyAddress.trim().isNotEmpty,
      allowPath: _allowsPath,
    );
    if (addrError != null) {
      setState(
        () => _errorMessage = _connectionAddressErrorMessage(
          AppLocalizations.of(context)!,
          addrError,
        ),
      );
      return;
    }

    final manager = Provider.of<WalletManager>(context, listen: false);
    if (manager.getWallet(widget.coinSymbol) == null) return;

    // Through the manager: the chain's tokens use the same server and explorer.
    if (_isExplorer) {
      await manager.saveExplorerConnection(
        widget.coinSymbol,
        address: daemonAddress,
        proxyPort: proxyAddress,
        useTor: _useTor,
      );
    } else {
      await manager.saveConnection(
        widget.coinSymbol,
        address: daemonAddress,
        proxyPort: proxyAddress,
        useTor: _useTor,
        connectionType: _connectionType,
      );
    }
    await widget.onBeforeSave?.call();

    widget.onSaved();
  }

  /// How the successful probe reached the server (the one server fact we can
  /// state from an unauthenticated test). Height / subaddress support aren't
  /// returned by the probe, so they're not shown.
  String _successDetail(AppLocalizations i18n) {
    if (_useTor) return i18n.shared.connectionReachedOverTor;
    if (_customProxyPortController.text.trim().isNotEmpty) {
      return i18n.shared.connectionReachedViaProxy;
    }
    return i18n.shared.connectionReachedDirect;
  }

  /// Maps this wrapper's flags onto the shared test-card state. Order matches
  /// the old `_buildTestCard`: starting-Tor takes over; then idle / testing /
  /// success / failure.
  ConnectionTestState _testState(TorMode torMode) {
    if (_useTor && torMode == TorMode.builtIn && _torStatus != TorConnectionStatus.connected) {
      return ConnectionTestState.startingTor;
    }
    if (!_hasTested) return ConnectionTestState.idle;
    if (_connectionTestIsLoading) return ConnectionTestState.testing;
    return _connectionSuccess ? ConnectionTestState.success : ConnectionTestState.failure;
  }

  @override
  Widget build(BuildContext context) {
    final i18n = AppLocalizations.of(context)!;
    final torMode = TorSettingsService.sharedInstance.torMode;
    final wallet = Provider.of<WalletManager>(context, listen: false).getWallet(widget.coinSymbol);
    final addressHint =
        (_isExplorer
            ? wallet?.explorerAddressExample
            : wallet?.connectionAddressExampleForType(_connectionType)) ??
        '';
    final addressLabel = _isExplorer ? i18n.explorerAddressLabel : i18n.shared.address;

    final hasWorkingConnection = _hasTested && _connectionSuccess && !_connectionTestIsLoading;
    final canSave = !_connectionTestIsLoading && hasWorkingConnection;

    return ConnectionFormView(
      labels: ConnectionFormLabels(
        proxyPortLabel: i18n.connectionProxyPortLabel,
        proxyPortHint: i18n.connectionProxyPortHint,
        useTorLabel: i18n.shared.lwsSetupUseTorLabel,
        startingTorTitle: i18n.shared.lwsSetupStartingTor,
        testButton: i18n.shared.lwsSetupTestConnectionButton,
        testStop: i18n.shared.connectionTestStop,
        testingTitle: i18n.shared.connectionTestingTitle,
        testingDetail: i18n.shared.connectionTestingDetail,
        testAgain: i18n.shared.connectionTestAgain,
        resultWorksTitle: i18n.shared.connectionResultWorksTitle,
        resultFailedTitle: i18n.shared.connectionResultFailedTitle,
        resultFailedDetail: i18n.shared.connectionResultFailedDetail,
      ),
      addressLabel: addressLabel,
      addressHint: addressHint,
      addressController: _addressController,
      onAddressChanged: _onAddressChange,
      onScan: (Platform.isAndroid || Platform.isIOS) ? _scanQrCode : null,
      errorMessage: _errorMessage,
      warning: (_savedConnectionUsedTor && torMode == TorMode.disabled)
          ? i18n.shared.connectionTorDisabledWarning
          : null,
      proxyController: _customProxyPortController,
      onProxyChanged: _onProxyPortChange,
      proxyEnabled: !_useTor,
      connectionTypeLabels: [for (final t in _connectionTypeOptions) _connectionTypeLabel(i18n, t)],
      selectedTypeIndex: _connectionTypeOptions.indexOf(_connectionType),
      onSelectType: (i) => _setConnectionType(_connectionTypeOptions[i]),
      useTor: _useTor,
      torDisabled: torMode == TorMode.disabled,
      onToggleTor: () => _setUseTor(!_useTor),
      pillProxyPort: _customProxyPortController.text,
      pillAddress: cleanConnectionAddress(_addressController.text),
      testState: _testState(torMode),
      onTest: _testConnection,
      onStopTest: _stopTest,
      onTestAgain: _testConnection,
      successDetail: _successDetail(i18n),
      successLatency: _latencyMs != null ? '$_latencyMs ms' : null,
      saveButtonLabel: widget.saveButtonLabel,
      canSave: canSave,
      onSave: _saveConnection,
      pinnedSave: widget.pinnedSave,
      // As the title above it on these pages.
      sideMargin: 20,
    );
  }
}
