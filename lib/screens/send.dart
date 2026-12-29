import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import 'package:spice_wallet/l10n/app_localizations.dart';
import 'package:spice_wallet/l10n/shared_strings.dart';
import 'package:spice_wallet/util/platform.dart';
import 'package:spice_wallet/util/amount_units.dart';
import 'package:spice_wallet/util/logging.dart';
import 'package:spice_wallet/models/fiat_rate_model.dart';
import 'package:spice_wallet/screens/coin_home.dart';
import 'package:spice_wallet/screens/confirm_send.dart';
import 'package:spice_wallet/screens/scan_qr.dart';
import 'package:spice_wallet/screens/desktop/home_shell.dart';
import 'package:spice_wallet/util/coin_assets.dart';
import 'package:spice_wallet/util/format.dart';
import 'package:spice_wallet/widgets/ui/ui.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_infra/wallet_infra.dart' show StoreReview;

class SendScreenArgs {
  final String coinSymbol;
  final String destinationAddress;

  /// Exact decimal text, never a double: this is a spend amount.
  final String? amount;

  /// Set when the address came from a contact (e.g. Send in the address book),
  /// so Send opens showing the contact card rather than a bare address.
  final Contact? contact;

  /// When true (entered from the multicoin home), the "From" card lists every
  /// asset across chains so the user can pick what to send, not just the tokens
  /// sharing [coinSymbol]'s chain.
  final bool allAssets;

  /// The desktop back link's label: where Back returns to. Null: the coin's
  /// own page (its blockchain name), which is where Send and Receive open from
  /// unless the caller says otherwise.
  final String? backLabel;

  SendScreenArgs({
    required this.coinSymbol,
    required this.destinationAddress,
    this.amount,
    this.contact,
    this.allAssets = false,
    this.backLabel,
  });
}

class SendScreen extends StatefulWidget {
  const SendScreen({super.key});

  @override
  State<SendScreen> createState() => _SendScreenState();
}

final domainRegex = RegExp(r'^(?!-)[A-Za-z0-9-]{1,63}(?<!-)(\.[A-Za-z]{2,})+$');

class _SendScreenState extends State<SendScreen> {
  bool _isLoading = false;
  bool _isLoadingFees = false;
  bool _feesInProgress = false;
  final _destinationAddressController = TextEditingController(text: '');

  /// The amount, typed in the coin or fiat. Read what is spent from
  /// `_amount.baseUnits`, never from its field.
  late final AmountEntryController _amount;
  bool _isSweepAll = false;
  Contact? _selectedContact;

  /// Fee per priority, for display. Filled from the coin's own estimate where it
  /// has one, otherwise from a transaction built to find out.
  List<BigInt?>? _fees;

  /// Transactions built during fee calculation, kept so [_send] can reuse the
  /// selected one. Null entries where the fee came from an estimate instead.
  List<PendingTransaction?>? _feeTxs;
  int _selectedPriority = 1; // 0=Low, 1=Normal, 2=High
  int _feeCalculationCounter = 0;
  String _lastFeeFetchKey = '';
  Timer? _feeDebounce;
  // Bumped on every fee-state change so the (separately-routed) priority
  // selector sheet can rebuild live via a ValueListenableBuilder.
  final ValueNotifier<int> _feeRevision = ValueNotifier(0);

  String _destinationAddressError = '';
  String _lastAddressText = ''; // guards against selection-only listener fires
  String _amountError = '';
  int _openAliasResolving = 0; // >0 while OpenAlias resolution is in flight
  bool _formValid = false; // gates the send button
  final FocusNode _addressFocusNode = FocusNode();
  // Caches the last OpenAlias resolution so re-validation (e.g. amount changes)
  // doesn't repeat the network lookup. Output '' = failed/none.
  String _resolveCacheInput = '';
  String _resolveCacheOutput = '';

  String _coinSymbol = 'XMR';
  bool _argsLoaded = false;
  bool _allAssets = false;
  String? _backLabel;

  // Anchored "From" asset dropdown.
  final LayerLink _assetMenuLink = LayerLink();
  final OverlayPortalController _assetMenuController = OverlayPortalController();
  final FocusNode _assetMenuTrigger = FocusNode(debugLabel: 'SendAssetMenu');
  bool _assetMenuOpen = false;

  /// Opened from the keyboard (the trigger had focus): focus goes into the
  /// list, and back to the trigger when it closes.
  bool _assetMenuByKeyboard = false;

  CryptoWallet _wallet(BuildContext context) {
    final manager = Provider.of<WalletManager>(context, listen: false);
    final wallet = manager.getWallet(_coinSymbol);
    if (wallet == null) {
      throw StateError('No wallet for $_coinSymbol');
    }
    return wallet;
  }

  /// Compares the amount to the unlocked balance in exact integer base units,
  /// so we never use fragile `double ==`/`>`. Returns <0, 0, >0; or null when
  /// the balance is unavailable.
  int? _compareAmountToBalance(CryptoWallet wallet) {
    final balanceUnits = wallet.unlockedBalanceBaseUnits;
    if (balanceUnits == null) return null;
    return _amount.baseUnits.compareTo(balanceUnits);
  }

  Future<String> _resolveAddressIfDomain(String value) async {
    final wallet = _wallet(context);
    if (!domainRegex.hasMatch(value)) return value;
    // All coins use the DNSSEC-over-Tor OpenAlias resolver (Monero included).
    // Empty result → caller shows the resolve error.
    if (wallet.aliasAsset.isNotEmpty) {
      if (value == _resolveCacheInput) return _resolveCacheOutput; // avoid re-lookup
      final i18n = AppLocalizations.of(context)!;
      // Counter (not a bool): resolution runs from several call sites that can
      // overlap (validate, fee calc, send), so the spinner stays up until all
      // finish.
      if (mounted) setState(() => _openAliasResolving++);
      // The asset this lookup is for: the user may switch to another before
      // the answer comes back, and that answer must not land on it.
      final asset = _coinSymbol;
      String resolved = '';
      String error = '';
      var cache = true;
      try {
        resolved = (await wallet.resolveAlias(value))?.address ?? '';
        if (resolved.isNotEmpty && !wallet.isAddressValid(resolved)) resolved = '';
        error = resolved.isEmpty ? i18n.shared.sendOpenAliasResolveError : '';
      } on AliasLookupDisabledException {
        // Turned off in Settings: say so, and do not cache it, so turning it
        // back on takes effect here.
        error = i18n.shared.sendOpenAliasDisabledError;
        cache = false;
      } catch (e) {
        // The wallet already logged why, with the alias fingerprinted; the
        // message itself can name the recipient's domain.
        log(LogLevel.warn, 'openalias resolve failed: ${e.runtimeType}', coin: wallet.coinSymbol);
        resolved = '';
        error = i18n.shared.sendOpenAliasResolveError;
      } finally {
        if (mounted) {
          setState(() {
            _openAliasResolving--;
            if (asset == _coinSymbol) _destinationAddressError = error;
          });
        }
      }
      if (asset != _coinSymbol) return '';
      if (cache) {
        _resolveCacheInput = value;
        _resolveCacheOutput = resolved;
      }
      return resolved;
    }
    return value;
  }

  @override
  void initState() {
    super.initState();
    _destinationAddressController.addListener(_onAddressChanged);
    _addressFocusNode.addListener(_onAddressFocusChanged);
  }

  @override
  void dispose() {
    _assetMenuTrigger.dispose();
    _feeDebounce?.cancel();
    _destinationAddressController.removeListener(_onAddressChanged);
    _amount.removeListener(_onAmountChanged);
    _addressFocusNode.removeListener(_onAddressFocusChanged);
    _addressFocusNode.dispose();
    _destinationAddressController.dispose();
    _amount.dispose();
    _feeRevision.dispose();
    super.dispose();
  }

  /// Resolve OpenAlias when the address field loses focus (the user finished
  /// typing), rather than on every keystroke.
  void _onAddressFocusChanged() {
    if (!_addressFocusNode.hasFocus) {
      _feeDebounce?.cancel();
      unawaited(() async {
        // Resolve the alias even if the amount isn't filled yet (shows the
        // spinner / address error). Fee calc runs after and reuses the cache.
        await _resolveDestinationAddress();
        await _calculateFeesIfValid();
      }());
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_argsLoaded) return;
    _argsLoaded = true;
    final args = ModalRoute.of(context)!.settings.arguments as SendScreenArgs?;
    if (args != null) _coinSymbol = args.coinSymbol;

    final wallet = Provider.of<WalletManager>(context, listen: false).getWallet(_coinSymbol);
    _amount = AmountEntryController(
      quotes: Provider.of<FiatRateModel>(context, listen: false),
      coinSymbol: _coinSymbol,
      coinDecimals: wallet?.baseUnitDecimals ?? 0,
    );
    _amount.addListener(_onAmountChanged);
    _loadFormFromArgs(args, wallet);
  }

  void _loadFormFromArgs(SendScreenArgs? args, CryptoWallet? wallet) {
    if (args != null) {
      _destinationAddressController.text = args.destinationAddress;
      final amount = args.amount;
      if (amount != null && amount.isNotEmpty) _amount.setCoinText(amount);
      // Same pair the in-send picker sets, so the contact card renders here too.
      // Set after the text, so the listener cannot check it: check it here.
      final contact = args.contact;
      _selectedContact =
          contact != null &&
              wallet != null &&
              contact.ownsAddress(chainSymbolOf(wallet), args.destinationAddress)
          ? contact
          : null;
      _allAssets = args.allAssets;
      _backLabel = args.backLabel;
    }
  }

  void _pasteAddressFromClipboard() async {
    ClipboardData? data = await Clipboard.getData(Clipboard.kTextPlain);
    if (data == null || !mounted) return;

    final text = data.text ?? '';
    // Assigning text fires _onAddressChanged, which clears any stale error; then
    // surface the invalid-address warning inline so a bad paste is seen at once
    // rather than only on focus-loss.
    _destinationAddressController.text = text;
    _showInvalidAddressIfNeeded(text);
  }

  /// Sets the inline `Invalid <coin> address` error immediately for a pasted or
  /// scanned value. OpenAlias domains are skipped — they resolve on unfocus.
  void _showInvalidAddressIfNeeded(String value) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return;
    final wallet = _wallet(context);
    if (domainRegex.hasMatch(trimmed) && wallet.aliasAsset.isNotEmpty) return;
    if (!wallet.isAddressValid(trimmed)) {
      setState(
        () =>
            _destinationAddressError = AppLocalizations.of(context)!
                .invalidAddressForChain(wallet.blockchainName),
      );
    }
  }

  Future<void> _scanQrCode() async {
    final wallet = _wallet(context);
    final i18n = AppLocalizations.of(context)!;
    // Any asset the From card offers may claim the code, the current one
    // first: a payment request for another asset switches the form to it.
    final manager = Provider.of<WalletManager>(context, listen: false);
    final offered = _allAssets ? sendableAssets(manager) : assetsOnChainOf(manager, wallet);
    final candidates = [wallet, ...offered.where((w) => w != wallet)];

    // The scanner only returns a code one of these claims — a standard payment
    // URI (monero:/bitcoin:/ethereum:) or a bare address for this coin — and
    // keeps scanning on anything else, so an unexpected QR never pops back to
    // this form.
    bool accept(String text) =>
        parsePaymentUri(text, candidates) != null || wallet.isAddressValid(text);

    final result = await Navigator.pushNamed(
      context,
      '/scan_qr',
      arguments: ScanQrArgs(accept: accept, invalidMessage: i18n.shared.scanQrUnexpectedCode),
    );

    if (result == null || result is! String) return;

    // Accepted, so it parses as a payment URI for an offered asset or is a
    // bare address for this one.
    final request = parsePaymentUri(result, candidates);
    final address = request?.address ?? result;
    final amount = request?.amount;

    if (!mounted) return;
    if (request != null && request.coinSymbol != _coinSymbol) {
      _clearSelectedContact();
      _selectAsset(request.coinSymbol);
    }
    _destinationAddressController.text = address;
    if (amount != null && amount.isNotEmpty) {
      // A payment request is denominated in the coin, so entry switches to it.
      _amount.setCoinText(_asExactAmount(amount, _wallet(context)));
    }
  }

  /// A scanned amount as this asset can actually express it.
  ///
  /// Text the whole way. Parsing to a double and back is what used to change
  /// the value; base units are exact, so the round trip here can only drop
  /// digits finer than one base unit — and it shows the user the amount that
  /// will really be spent instead of one that gets truncated later.
  ///
  /// Unparseable input is put in the field verbatim so the form's own
  /// validation rejects it and the user can see what was scanned.
  String _asExactAmount(String raw, CryptoWallet wallet) {
    try {
      final units = decimalToBaseUnits(raw, wallet.baseUnitDecimals);
      return baseUnitsToDecimalString(units, wallet.baseUnitDecimals);
    } on FormatException {
      return raw;
    }
  }

  void _showContactPicker() async {
    // Contacts hold one address per blockchain; a token (DAI) uses its chain's.
    final manager = Provider.of<WalletManager>(context, listen: false);
    final contactModel = Provider.of<ContactModel>(context, listen: false);
    final i18n = AppLocalizations.of(context)!;
    final chainSymbol = chainSymbolOf(_wallet(context));
    final chain = manager.getWallet(chainSymbol) ?? _wallet(context);

    final contact = await showContactPickerSheet<Contact>(
      context: context,
      labels: ContactPickerLabels(
        title: i18n.shared.sendPickContactTitle,
        subtitle: i18n.sendPickContactSubtitle(chain.blockchainName),
        searchHint: i18n.shared.addressBookSearchHint,
        cancel: i18n.shared.cancel,
        noContacts: i18n.addressBookNoContactsForCoin(chainSymbol),
        noResults: i18n.shared.addressBookNoSearchResults,
      ),
      headerIcon: CoinMark(coinSymbol: chainSymbol, iconAsset: chain.iconAsset, size: 34),
      search: (query) {
        final results = contactModel.searchContacts(query);
        // Selectable contacts (with an address on this chain) first.
        bool has(Contact c) => c.addressFor(chainSymbol) != null;
        final ordered = [...results.where(has), ...results.where((c) => !has(c))];
        return [for (final c in ordered) _contactEntry(c, chain, chainSymbol)];
      },
    );

    if (contact == null || !mounted) return;
    final address = contact.addressFor(chainSymbol);
    if (address == null) return;
    setState(() {
      _selectedContact = contact;
      _destinationAddressController.text = address;
    });
  }

  ContactPickerEntry<Contact> _contactEntry(
    Contact contact,
    CryptoWallet chain,
    String chainSymbol,
  ) {
    final i18n = AppLocalizations.of(context)!;
    final address = contact.addressFor(chainSymbol);
    final enabled = address != null;
    // Enabled: this chain's badge + address. Disabled: the first chain the
    // contact does have, so the "No X address" reason reads honestly.
    final badgeSymbol = enabled
        ? chainSymbol
        : (contact.addresses.keys.isNotEmpty ? contact.addresses.keys.first : chainSymbol);
    return ContactPickerEntry<Contact>(
      value: contact,
      name: contact.name,
      addressShort: enabled ? shortenMiddle(address, head: 8, tail: 10) : null,
      disabledReason: enabled ? null : i18n.sendContactNoAddress(chain.blockchainName),
      badgeCoinSymbol: badgeSymbol,
    );
  }

  void _clearSelectedContact() {
    _destinationAddressController.text = '';

    setState(() {
      _selectedContact = null;
    });
  }

  Future<String> _resolveDestinationAddress() async {
    return _resolveAddressIfDomain(_destinationAddressController.text);
  }

  Future<bool> _validateForm({bool setErrors = true}) async {
    final unresolvedDestinationAddress = _destinationAddressController.text;
    String destinationAddress = '';

    if (_amount.baseUnits == BigInt.zero) {
      return false;
    }

    final wallet = _wallet(context);
    final i18n = AppLocalizations.of(context)!;

    if (domainRegex.hasMatch(unresolvedDestinationAddress)) {
      destinationAddress = await _resolveAddressIfDomain(unresolvedDestinationAddress);
      if (!mounted) return false;

      if (destinationAddress == '') {
        if (setErrors) {
          setState(() {
            _destinationAddressError = i18n.shared.sendOpenAliasResolveError;
          });
        }
        return false;
      }
    } else if (wallet.isAddressValid(unresolvedDestinationAddress)) {
      destinationAddress = unresolvedDestinationAddress;
    } else {
      if (setErrors) {
        setState(() {
          _destinationAddressError = i18n.invalidAddressForChain(wallet.blockchainName);
        });
      }
      return false;
    }

    if (destinationAddress.isEmpty) return false;

    if ((_compareAmountToBalance(wallet) ?? 1) > 0) {
      if (setErrors) {
        setState(() {
          _amountError = i18n.shared.sendInsufficientBalanceError;
        });
      }
      return false;
    }

    return true;
  }

  Future<PendingTransaction?> _createTxForPriority(String destinationAddress, int priority) async {
    final wallet = _wallet(context);
    final amountUnits = _amount.baseUnits;
    final maxRetries = 10;

    for (int i = 0; i < maxRetries; i++) {
      try {
        return await wallet.createTx(
          destinationAddress,
          amountUnits,
          _isSweepAll,
          priority: priority,
        );
      } catch (error) {
        if (error.toString().contains('Unlocked funds too low')) {
          return null;
        }

        // One that the user has to read about first fails as often as it is tried.
        if (i == maxRetries - 1 || isAboutRefusedPayment(error)) {
          rethrow;
        }
      }
    }

    throw Exception('Failed to create fee priority transaction after $maxRetries retries');
  }

  Future<void> _calculateFees() async {
    final feeFetchKey = '${_destinationAddressController.text}-${_amount.coinText}';

    if (feeFetchKey == _lastFeeFetchKey) {
      return;
    }

    _lastFeeFetchKey = feeFetchKey;

    final i18n = AppLocalizations.of(context)!;

    _feeCalculationCounter++;
    final currentRequest = _feeCalculationCounter;

    setState(() {
      _isLoadingFees = true;
      _feesInProgress = true;
      _fees = null;
      _feeTxs = null;
    });
    _feeRevision.value++;

    final wallet = _wallet(context);
    final amountUnits = _amount.baseUnits;
    final destinationAddress = await _resolveDestinationAddress();

    try {
      final fees = List<BigInt?>.filled(3, null);
      final builtTxs = List<PendingTransaction?>.filled(3, null);
      final priorityOrder = [
        _selectedPriority,
        for (var i = 0; i < 3; i++)
          if (i != _selectedPriority) i,
      ];

      for (final idx in priorityOrder) {
        if (currentRequest != _feeCalculationCounter) return;

        await Future<void>.delayed(Duration.zero);

        // Estimate a normal send cheaply; build the tx for a sweep or when no
        // estimate comes back, caching it for send to reuse.
        BigInt? fee = _isSweepAll
            ? null
            : await wallet.estimateFee(destinationAddress, amountUnits, priority: idx + 1);
        PendingTransaction? tx;
        if (fee == null) {
          tx = await _createTxForPriority(destinationAddress, idx + 1);
          fee = tx?.feeBaseUnits;
        }
        builtTxs[idx] = tx;
        fees[idx] = fee;

        if (currentRequest == _feeCalculationCounter && mounted) {
          setState(() {
            _fees = List.from(fees);
            _feeTxs = List.from(builtTxs);
            if (idx == _selectedPriority) {
              _isLoadingFees = false;
            }
          });
          _feeRevision.value++;
        }
      }

      if (currentRequest == _feeCalculationCounter && mounted) {
        setState(() {
          _isLoadingFees = false;
          _feesInProgress = false;

          if (_fees?[_selectedPriority] == null) {
            for (int i = _selectedPriority; i >= 0; i--) {
              if (_fees?[i] != null) {
                _selectedPriority = i;
                break;
              }
            }
          }
        });
        _feeRevision.value++;
      }
    } catch (error) {
      if (currentRequest == _feeCalculationCounter && mounted) {
        setState(() {
          _isLoadingFees = false;
          _feesInProgress = false;
        });
        _feeRevision.value++;

        // What the user has to read before they pay again comes when they send.
        showBrandToast(context, i18n.shared.sendFailedToGetFeesError);
      }
    }
  }

  Future<void> _send() async {
    final wallet = _wallet(context);
    final i18n = AppLocalizations.of(context)!;

    setState(() {
      _isLoading = true;
      _destinationAddressError = '';
      _amountError = '';
    });

    final isValid = await _validateForm();
    if (!mounted) return;

    if (!isValid) {
      setState(() {
        _isLoading = false;
      });
      return;
    }

    final destinationAddressUnresolved = _destinationAddressController.text;
    // Read with the text: the form can change while the tx is being built.
    final contact = _selectedContact;
    final amountUnits = _amount.baseUnits;
    String destinationAddress = '';
    String? destinationOpenAlias;

    if (domainRegex.hasMatch(destinationAddressUnresolved)) {
      destinationAddress = await _resolveAddressIfDomain(destinationAddressUnresolved);
      destinationOpenAlias = destinationAddressUnresolved;
    } else {
      destinationAddress = destinationAddressUnresolved;
    }

    try {
      PendingTransaction tx;

      // Keyed on the text resolved above, not the field's text now: the field
      // can change during that lookup, and a tx cached for its new text would
      // pay an address other than the one the confirm sheet shows.
      final currentFeeFetchKey = '$destinationAddressUnresolved-${_amount.coinText}';
      final cachedTx = _feeTxs != null && _feeTxs!.length > _selectedPriority
          ? _feeTxs![_selectedPriority]
          : null;

      if (currentFeeFetchKey == _lastFeeFetchKey && cachedTx != null) {
        tx = cachedTx;
      } else {
        tx = await wallet.createTx(
          destinationAddress,
          amountUnits,
          _isSweepAll,
          priority: _selectedPriority + 1,
        );
      }

      if (!mounted) return;
      setState(() {
        _isLoading = false;
      });

      if (mounted) {
        final result = await showConfirmSendSheet(
          context,
          ConfirmSendScreenArgs(
            // Bind to the wallet that built `tx`, not `_coinSymbol` which the
            // picker can flip mid-send.
            coinSymbol: wallet.coinSymbol,
            tx: tx,
            destinationAddress: destinationAddress,
            destinationOpenAlias: destinationOpenAlias,
            // The sheet shows the name only if the tx pays this address (a
            // token's contact address is its chain's).
            destinationContactName: contact?.name,
            destinationContactAddress: contact?.addressFor(chainSymbolOf(wallet)),
            // The fiat the user typed, when it is what `tx` sends (not a Max,
            // whose amount is the balance less the fee).
            typedFiatMinor:
                _amount.unit == AmountUnit.fiat &&
                    !_isSweepAll &&
                    tx.amountBaseUnits == _amount.baseUnits
                ? _amount.fiatMinorUnits
                : null,
          ),
          onSending: () {
            if (mounted) setState(() => _isLoading = true);
          },
        );
        if (result == ConfirmSendResult.buildAgain && mounted) {
          // What was built before a refusal need not exclude the payment that was
          // refused, and the wallet would not send it; what is built now does.
          _lastFeeFetchKey = '';
          unawaited(_calculateFeesIfValid());
        }
        if (result == ConfirmSendResult.sent) {
          // The send went through: ask for a store review on a later launch.
          unawaited(StoreReview.markEligible());
        }
        // `sent` and `unresolved` are both terminal — route home. Only a clean
        // send shows the success toast; an unresolved one was already warned about.
        if ((result == ConfirmSendResult.sent || result == ConfirmSendResult.unresolved) &&
            mounted) {
          Navigator.pushNamedAndRemoveUntil(
            context,
            '/coin_home',
            // remove until the coin home screen is reached
            (route) => route.settings.name == '/wallet_home',
            arguments: CoinHomeScreenArgs(
              coinSymbol: _coinSymbol,
              showTxSuccessToast: result == ConfirmSendResult.sent,
            ),
          );
        }
      }
    } catch (error) {
      if (!mounted) return;
      if (error.toString().contains('Insufficient gas funds')) {
        setState(() {
          _amountError = i18n.sendInsufficientGasError;
        });
      } else if (error.toString().contains('Unlocked funds too low')) {
        if ((_compareAmountToBalance(wallet) ?? 0) < 0) {
          setState(() {
            _amountError = i18n.shared.sendInsufficientBalanceToCoverFeeError;
          });
        } else {
          setState(() {
            _amountError = i18n.shared.sendInsufficientBalanceError;
          });
        }
      } else {
        setState(() {
          _isLoading = false;
        });
        await showTxBuildFailure(context, i18n.shared, error);
        if (!mounted) return;
        if (isAboutRefusedPayment(error)) {
          // Read now, so the wallet can build again; the fees as well, which Max
          // has from builds that stopped too.
          _lastFeeFetchKey = '';
          unawaited(_calculateFeesIfValid());
        }
      }
    }

    if (!mounted) return;
    setState(() {
      _isLoading = false;
    });
  }

  void _setBalanceAsSendAmount() {
    final wallet = _wallet(context);
    final units = wallet.unlockedBalanceBaseUnits;
    if (units == null) {
      _amount.clear();
    } else {
      _amount.setMax(units);
    }

    setState(() {
      _isSweepAll = true;
    });
  }

  void _setPriority(int priority) {
    if (priority == _selectedPriority) return;
    // Fees for all three priorities are computed together in _calculateFees, so
    // switching just re-reads the cached one (no recalculation needed).
    setState(() => _selectedPriority = priority);
    _feeRevision.value++;
  }

  void _onAddressChanged() {
    // The controller also notifies on selection changes — setting text emits a
    // second, selection-only fire a frame later. Ignore those, or that fire
    // would wipe the invalid-address error a paste just set.
    final text = _destinationAddressController.text;
    if (text == _lastAddressText) return;
    _lastAddressText = text;

    // Anything but the contact's own address in the field (Paste on desktop,
    // where the pill stays beside the contact card) ends the contact: the card
    // turns back into the address field, and no name reaches the confirm sheet.
    // _selectAsset switches the asset before it moves the contact to the new
    // chain's address, so a moved contact matches here.
    final contact = _selectedContact;
    if (contact != null && !contact.ownsAddress(chainSymbolOf(_wallet(context)), text)) {
      setState(() => _selectedContact = null);
    }

    // Input changed: invalidate the resolution cache + clear any stale error.
    _resolveCacheInput = '';
    _resolveCacheOutput = '';
    if (_destinationAddressError.isNotEmpty) {
      setState(() => _destinationAddressError = '');
    }

    final isOpenAliasDomain = domainRegex.hasMatch(text) && _wallet(context).aliasAsset.isNotEmpty;

    // While the user is actively typing a domain, defer the (network) OpenAlias
    // resolution until the field unfocuses. Just clear fees + disable send.
    if (isOpenAliasDomain && _addressFocusNode.hasFocus) {
      _feeDebounce?.cancel();
      _feeCalculationCounter++;
      setState(() {
        _fees = null;
        _feeTxs = null;
        _isLoadingFees = false;
        _feesInProgress = false;
        _formValid = false;
      });
      _feeRevision.value++;
      return;
    }

    _scheduleFeeCalculation();
  }

  void _onAmountChanged() {
    final wallet = _wallet(context);
    final isFullBalance = _compareAmountToBalance(wallet) == 0;

    if (isFullBalance && !_isSweepAll) {
      setState(() {
        _isSweepAll = true;
      });
    }

    if (!isFullBalance && _isSweepAll) {
      setState(() {
        _isSweepAll = false;
      });
    }

    _scheduleFeeCalculation();
  }

  void _scheduleFeeCalculation() {
    _feeDebounce?.cancel();
    _feeDebounce = Timer(Duration(milliseconds: 400), () {
      unawaited(_calculateFeesIfValid());
    });
  }

  Future<void> _calculateFeesIfValid() async {
    final wallet = _wallet(context);
    final amountUnits = _amount.baseUnits;

    if (amountUnits <= BigInt.zero || (_compareAmountToBalance(wallet) ?? 1) > 0) {
      _feeCalculationCounter++;
      _lastFeeFetchKey = '';
      if (mounted) {
        setState(() {
          _isLoadingFees = false;
          _feesInProgress = false;
          _fees = null;
          _feeTxs = null;
          _formValid = false;
        });
        _feeRevision.value++;
      }
      return;
    }

    final valid = await _validateForm(setErrors: false);
    if (mounted) setState(() => _formValid = valid);
    if (valid) {
      await _calculateFees();
    }
  }

  @override
  Widget build(BuildContext context) {
    final i18n = AppLocalizations.of(context)!;
    final walletManager = context.watch<WalletManager>();
    final wallet = walletManager.getWallet(_coinSymbol);

    if (wallet == null) {
      return Scaffold(
        backgroundColor: BrandColors.paper,
        body: SafeArea(
          child: Center(child: Text('Unknown coin: $_coinSymbol', style: BrandText.body)),
        ),
      );
    }

    final fiatRate = context.watch<FiatRateModel>();
    final quote = fiatRate.quoteFor(wallet.coinSymbol);

    if (isDesktop) {
      return DesktopShell(
        active: DesktopNav.home,
        child: _desktopBody(context, walletManager, wallet, fiatRate, quote),
      );
    }

    return SendView(
      labels: SendLabels(
        title: i18n.shared.sendTitle,
        toLabel: i18n.shared.sendToLabel,
        amount: i18n.shared.amount,
        priorityHeading: i18n.shared.sendPriorityHeading,
        networkFee: i18n.shared.sendNetworkFee,
        sendButton: i18n.shared.sendSendButton,
        cancel: i18n.shared.cancel,
        pasteButton: i18n.shared.sendPasteButton,
        scanButton: i18n.shared.sendScanButton,
        contactsButton: i18n.shared.sendContactsButton,
        maxButton: i18n.shared.sendMaxButton,
        // Anchor the label to the settlement chain, not the asset — a DAI send
        // goes to an "Ethereum address", not a "Dai address".
        addressHint: i18n.sendAddressHint(chainNameOf(walletManager, wallet)),
        priorityLabels: [
          i18n.shared.sendPriorityLow,
          i18n.shared.sendPriorityNormal,
          i18n.shared.sendPriorityHigh,
        ],
        switchUnit: i18n.shared.sendSwitchUnit,
      ),
      onBack: () => Navigator.pop(context),
      assetSection: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SectionHeader(
            label: i18n.sendFromLabel,
            padding: const EdgeInsets.only(left: 4, bottom: 8),
          ),
          _fromCard(
            wallet,
            _allAssets ? sendableAssets(walletManager) : assetsOnChainOf(walletManager, wallet),
            fiatRate,
          ),
        ],
      ),
      addressController: _destinationAddressController,
      addressFocusNode: _addressFocusNode,
      addressError: _destinationAddressError,
      openAliasResolving: _openAliasResolving > 0,
      onPaste: _pasteAddressFromClipboard,
      onScan: _scanQrCode,
      onPickContact: _showContactPicker,
      contactName: _selectedContact?.name,
      contactAddressShort: _selectedContact != null
          ? shortenMiddle(_destinationAddressController.text, head: 8, tail: 10)
          : null,
      onClearContact: _clearSelectedContact,
      amount: _amount,
      amountError: _amountError,
      onMax: _setBalanceAsSendAmount,
      selectedPriority: _selectedPriority,
      onSelectPriority: _setPriority,
      feeValue: _feeValue(wallet, quote),
      onCancel: () => Navigator.pop(context),
      onSend: (_formValid && _openAliasResolving == 0 && !_isLoading) ? _send : null,
      sendLoading: _isLoading,
    );
  }

  // ----- Desktop two-column form -----

  Widget _desktopBody(
    BuildContext context,
    WalletManager walletManager,
    CryptoWallet wallet,
    FiatRateModel fiatRate,
    FiatQuote? quote,
  ) {
    final i18n = AppLocalizations.of(context)!;
    final assets = _allAssets
        ? sendableAssets(walletManager)
        : assetsOnChainOf(walletManager, wallet);
    final canSend = _formValid && _openAliasResolving == 0 && !_isLoading;

    return ListView(
      padding: const EdgeInsets.fromLTRB(44, 30, 44, 36),
      children: [
        Semantics(
          container: true,
          button: true,
          child: InkWell(
            mouseCursor: WidgetStateMouseCursor.clickable,
            onTap: () => Navigator.pop(context),
            borderRadius: BorderRadius.circular(8),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.chevron_left, size: 18, color: BrandColors.primary),
                  const SizedBox(width: 2),
                  Text(
                    _backLabel ?? wallet.blockchainName,
                    style: TextStyle(
                      fontFamily: 'Ubuntu',
                      fontSize: 12.5,
                      height: 1,
                      fontWeight: FontWeight.w500,
                      color: BrandColors.primary,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(height: 16),
        Semantics(
          header: true,
          namesRoute: true,
          child: Text(i18n.shared.sendTitle, style: desktopTitleStyle),
        ),
        const SizedBox(height: 24),
        _sendForm(context, i18n, wallet, assets, fiatRate, quote, canSend),
      ],
    );
  }

  Widget _sendForm(
    BuildContext context,
    AppLocalizations i18n,
    CryptoWallet wallet,
    List<CryptoWallet> assets,
    FiatRateModel fiatRate,
    FiatQuote? quote,
    bool canSend,
  ) {
    final addressHint = i18n.sendAddressHint(chainNameOf(context.read<WalletManager>(), wallet));
    final formColumn = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _dField(i18n.sendFromLabel, _fromCard(wallet, assets, fiatRate)),
        const SizedBox(height: 16),
        _dField(i18n.shared.sendToLabel, _dToCard(addressHint, i18n)),
        if (_destinationAddressError.isNotEmpty) _dError(_destinationAddressError),
        const SizedBox(height: 16),
        _dField(i18n.shared.amount, _dAmountCard()),
        if (_amountError.isNotEmpty) _dError(_amountError),
      ],
    );
    final sideColumn = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _dField(
          i18n.shared.sendPriorityHeading,
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              BrandSegmented(
                labels: [
                  i18n.shared.sendPriorityLow,
                  i18n.shared.sendPriorityNormal,
                  i18n.shared.sendPriorityHigh,
                ],
                selectedIndex: _selectedPriority,
                onSelect: _setPriority,
              ),
              const SizedBox(height: 12),
              MergeSemantics(
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      i18n.shared.sendNetworkFee,
                      style: TextStyle(
                        fontFamily: 'Ubuntu',
                        fontSize: 12.5,
                        color: BrandColors.inkMuted,
                      ),
                    ),
                    _feeValue(wallet, quote),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),
        BrandButton(
          label: i18n.shared.sendSendButton,
          loading: _isLoading,
          onPressed: canSend ? _send : null,
        ),
        const SizedBox(height: 9),
        BrandButton.ghost(label: i18n.shared.cancel, onPressed: () => Navigator.pop(context)),
        const SizedBox(height: 16),
        Text(
          i18n.sendIrreversibleNote,
          style: TextStyle(
            fontFamily: 'Ubuntu',
            fontSize: 12,
            height: 1.6,
            color: BrandColors.inkMuted,
          ),
        ),
      ],
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        // Two columns only when the form + fixed side column both fit; below
        // that, stack them into a single column.
        const twoColMinWidth = 640.0;
        if (constraints.maxWidth < twoColMinWidth) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [formColumn, const SizedBox(height: 24), sideColumn],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: formColumn),
            const SizedBox(width: 28),
            SizedBox(width: 316, child: sideColumn),
          ],
        );
      },
    );
  }

  Widget _dField(String caption, Widget child) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Align(
        alignment: Alignment.centerLeft,
        child: Text(caption.toUpperCase(), semanticsLabel: caption, style: BrandText.section),
      ),
      const SizedBox(height: 8),
      child,
    ],
  );

  // Spoken when it appears or changes.
  Widget _dError(String text) => Padding(
    padding: const EdgeInsets.only(top: 8, left: 2),
    child: Semantics(
      container: true,
      liveRegion: true,
      child: Text(text, style: BrandText.caption.copyWith(color: BrandColors.error)),
    ),
  );

  Widget _dCard({required Widget child}) => Container(
    decoration: BoxDecoration(
      color: BrandColors.card,
      border: Border.all(color: BrandColors.border),
      borderRadius: BorderRadius.circular(16),
    ),
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 15),
    child: child,
  );

  Widget _dToCard(String addressHint, AppLocalizations i18n) {
    final contact = _selectedContact;
    return _dCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (contact != null)
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        contact.name,
                        style: TextStyle(
                          fontFamily: 'Ubuntu',
                          fontSize: 14,
                          fontWeight: FontWeight.w500,
                          color: BrandColors.ink,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        shortenMiddle(_destinationAddressController.text, head: 10, tail: 12),
                        semanticsLabel: spokenShortened(
                          _destinationAddressController.text,
                          i18n.shared.a11yAddressEnds,
                          head: 10,
                          tail: 12,
                        ),
                        style: TextStyle(
                          fontFamily: 'Ubuntu Mono',
                          fontSize: 12,
                          color: BrandColors.inkMuted,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  icon: Icon(
                    Icons.close,
                    size: 18,
                    color: BrandColors.inkMuted,
                    semanticLabel: i18n.shared.a11yClear,
                  ),
                  onPressed: _clearSelectedContact,
                ),
              ],
            )
          else
            // Named by the caption above it, not only by the placeholder.
            Semantics(
              label: i18n.shared.sendToLabel,
              child: TextField(
                controller: _destinationAddressController,
                focusNode: _addressFocusNode,
                minLines: 1,
                maxLines: 2,
                style: TextStyle(
                  fontFamily: 'Ubuntu Mono',
                  fontSize: 13.5,
                  height: 1.6,
                  color: BrandColors.ink,
                ),
                decoration: InputDecoration.collapsed(
                  hintText: addressHint,
                  hintStyle: TextStyle(
                    fontFamily: 'Ubuntu Mono',
                    fontSize: 13.5,
                    height: 1.6,
                    color: BrandColors.inkFaint,
                  ),
                ),
              ),
            ),
          const SizedBox(height: 14),
          Row(
            children: [
              _dPill(Icons.content_paste, i18n.shared.sendPasteButton, _pasteAddressFromClipboard),
              const SizedBox(width: 8),
              _dPill(Icons.people_outline, i18n.shared.sendContactsButton, _showContactPicker),
            ],
          ),
        ],
      ),
    );
  }

  Widget _dAmountCard() {
    final i18n = AppLocalizations.of(context)!;
    return _dCard(
      child: ListenableBuilder(
        listenable: _amount,
        builder: (_, _) => SendAmountCard(
          amount: _amount,
          maxLabel: i18n.shared.sendMaxButton,
          switchUnitLabel: i18n.shared.sendSwitchUnit,
          onMax: _setBalanceAsSendAmount,
        ),
      ),
    );
  }

  Widget _dPill(IconData icon, String label, VoidCallback onTap) => Material(
    color: BrandColors.surfaceSunken,
    borderRadius: BorderRadius.circular(11),
    child: Semantics(
      container: true,
      button: true,
      child: InkWell(
        mouseCursor: WidgetStateMouseCursor.clickable,
        onTap: onTap,
        borderRadius: BorderRadius.circular(11),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 16, color: BrandColors.primaryDeep),
              const SizedBox(width: 7),
              Text(
                label,
                style: TextStyle(
                  fontFamily: 'Ubuntu',
                  fontSize: 12.5,
                  height: 1,
                  fontWeight: FontWeight.w500,
                  color: BrandColors.primaryDeep,
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );

  Widget _fromCard(CryptoWallet wallet, List<CryptoWallet> assets, FiatRateModel fiatRate) {
    final canChoose = assets.length > 1;
    final card = AnimatedContainer(
      duration: BrandMotion.transition,
      decoration: BoxDecoration(color: BrandColors.card, borderRadius: BorderRadius.circular(16)),
      // Border drawn over the content (CSS border-box) so thickening it on open
      // doesn't shift the layout.
      foregroundDecoration: BoxDecoration(
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: _assetMenuOpen ? BrandColors.primary : BrandColors.border,
          width: _assetMenuOpen ? 2 : 1,
        ),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
      child: Row(
        children: [
          ExcludeSemantics(
            child: CoinMark(coinSymbol: wallet.coinSymbol, iconAsset: wallet.iconAsset, size: 32),
          ),
          const SizedBox(width: 12),
          Expanded(child: _assetLabel(wallet)),
          if (canChoose)
            AnimatedRotation(
              turns: _assetMenuOpen ? 0.5 : 0,
              duration: BrandMotion.transition,
              child: Icon(Icons.keyboard_arrow_down, size: 20, color: BrandColors.inkMuted),
            ),
        ],
      ),
    );
    if (!canChoose) return card;
    return CompositedTransformTarget(
      link: _assetMenuLink,
      child: OverlayPortal(
        controller: _assetMenuController,
        overlayChildBuilder: (ctx) => _assetDropdown(ctx, assets, fiatRate),
        child: Tappable(
          behavior: HitTestBehavior.opaque,
          onTap: _toggleAssetMenu,
          focusNode: _assetMenuTrigger,
          expanded: _assetMenuOpen,
          focusRadius: BorderRadius.circular(16),
          child: card,
        ),
      ),
    );
  }

  void _toggleAssetMenu() {
    if (_assetMenuOpen) return _closeAssetMenu();
    _assetMenuByKeyboard = _assetMenuTrigger.hasPrimaryFocus;
    setState(() => _assetMenuOpen = true);
    FocusScope.of(context).unfocus();
    _assetMenuController.show();
  }

  void _closeAssetMenu() {
    if (!_assetMenuOpen) return;
    setState(() => _assetMenuOpen = false);
    _assetMenuController.hide();
    if (_assetMenuByKeyboard) _assetMenuTrigger.requestFocus();
  }

  Widget _assetDropdown(BuildContext ctx, List<CryptoWallet> assets, FiatRateModel fiatRate) {
    final width = math.min(MediaQuery.of(ctx).size.width, 480.0) - 32;
    // The tap-outside barrier, Esc, the "Close" action for screen readers and
    // keyboard focus in the list are DropdownLayer's.
    return DropdownLayer(
      onClose: _closeAssetMenu,
      takeFocus: _assetMenuByKeyboard,
      menu: CompositedTransformFollower(
        link: _assetMenuLink,
        showWhenUnlinked: false,
        targetAnchor: Alignment.bottomLeft,
        followerAnchor: Alignment.topLeft,
        offset: const Offset(0, 6),
        child: SizedBox(
          width: width,
          child: Material(
            color: Colors.transparent,
            child: BrandCard(
              radius: 20,
              clipBehavior: Clip.antiAlias,
              shadow: const [
                BoxShadow(color: Color(0x1F2C170C), blurRadius: 24, offset: Offset(0, 12)),
              ],
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [for (final asset in assets) _assetDropdownRow(asset, fiatRate)],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _assetDropdownRow(CryptoWallet asset, FiatRateModel fiatRate) {
    final i18n = AppLocalizations.of(context)!;
    final configured = asset.connectionAddress.isNotEmpty;
    final selected = asset.coinSymbol == _coinSymbol;
    final balance = asset.unlockedBalance;
    final quote = fiatRate.quoteFor(asset.coinSymbol);
    final fiat = (quote != null && balance is double) ? balance * quote.rate : null;
    // Every digit: the send screen never rounds.
    final units = asset.unlockedBalanceBaseUnits;
    final subtitle = !configured
        ? i18n.homeNoConnection
        : (units != null
              ? formatExactAmount(units, asset.baseUnitDecimals, symbol: asset.coinSymbol)
              : '—');

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      child: Material(
        color: selected ? BrandColors.surfaceSunken : Colors.transparent,
        borderRadius: BorderRadius.circular(12),
        child: Semantics(
          container: true,
          button: true,
          selected: selected,
          child: InkWell(
            mouseCursor: WidgetStateMouseCursor.clickable,
            borderRadius: BorderRadius.circular(12),
            onTap: () {
              _closeAssetMenu();
              _selectAsset(asset.coinSymbol);
            },
            child: Opacity(
              opacity: configured ? 1 : 0.5,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 11),
                child: Row(
                  children: [
                    ExcludeSemantics(
                      child: CoinMark(
                        coinSymbol: asset.coinSymbol,
                        iconAsset: asset.iconAsset,
                        size: 32,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            asset.assetName,
                            style: TextStyle(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w500,
                              height: 1.25,
                              color: BrandColors.ink,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            subtitle,
                            style: TextStyle(
                              fontFamily: 'Ubuntu Mono',
                              fontSize: 11.5,
                              height: 1.3,
                              color: BrandColors.inkMuted,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    // A dash for "no value" is not read.
                    ExcludeSemantics(
                      excluding: fiat == null,
                      child: Text(
                        fiat != null
                            ? '${quote!.currency.symbol}${userNumber(NumberFormat('0').format(fiat))}'
                            : '—',
                        style: TextStyle(
                          fontFamily: 'Ubuntu Mono',
                          fontSize: 13,
                          color: BrandColors.inkMuted,
                        ),
                      ),
                    ),
                    if (selected) ...[
                      const SizedBox(width: 8),
                      Icon(Icons.check, size: 18, color: BrandColors.primary),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _assetLabel(CryptoWallet wallet) {
    final i18n = AppLocalizations.of(context)!;
    // Every digit: the send screen never rounds.
    final units = wallet.unlockedBalanceBaseUnits;
    final available = units == null
        ? '—'
        : '${formatExactAmount(units, wallet.baseUnitDecimals)} ${i18n.shared.sendAvailableSuffix}';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          wallet.assetName,
          style: TextStyle(
            fontSize: 14.5,
            fontWeight: FontWeight.w500,
            height: 1.25,
            color: BrandColors.ink,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          available,
          // The dash stands for a balance not loaded yet.
          semanticsLabel: units == null ? i18n.shared.a11yLoading : null,
          style: TextStyle(
            fontFamily: 'Ubuntu Mono',
            fontSize: 11.5,
            height: 1.3,
            color: BrandColors.inkMuted,
          ),
        ),
      ],
    );
  }

  /// Switches the send form to another asset. The fee state resets, and so
  /// does a coin amount; a fiat amount carries over (`$100` of ETH becomes
  /// `$100` of DAI). Assets on one chain share an address format, so the
  /// destination stays. From the home every asset is offered, so the chain can
  /// change too: a picked contact then moves to its address on the new chain
  /// (or is dropped without one), and a typed address is checked again.
  void _selectAsset(String coinSymbol) {
    if (coinSymbol == _coinSymbol) return;
    final previousChain = chainSymbolOf(_wallet(context));
    setState(() {
      // An OpenAlias name resolves per asset (xmr, btc, eth, dai).
      _resolveCacheInput = '';
      _resolveCacheOutput = '';
      _destinationAddressError = '';
      _coinSymbol = coinSymbol;
      _isSweepAll = false;
      _fees = null;
      _feeTxs = null;
      _isLoadingFees = false;
      _feesInProgress = false;
      _formValid = false;
      _amountError = '';
      _lastFeeFetchKey = '';
    });
    _feeCalculationCounter++;
    final wallet = _wallet(context);
    final chain = chainSymbolOf(wallet);
    if (chain != previousChain) {
      final contact = _selectedContact;
      final contactAddress = contact?.addressFor(chain);
      if (contact == null) {
        _showInvalidAddressIfNeeded(_destinationAddressController.text);
      } else if (contactAddress != null) {
        _destinationAddressController.text = contactAddress;
      } else {
        _clearSelectedContact();
      }
    }
    // Notifies → _onAmountChanged → revalidates for the new asset.
    _amount.setCoin(wallet.coinSymbol, wallet.baseUnitDecimals);
  }

  Widget _feeValue(CryptoWallet wallet, FiatQuote? quote) {
    final feeUnits = (_fees != null && _fees!.length > _selectedPriority)
        ? _fees![_selectedPriority]
        : null;
    if (_isLoadingFees || (_feesInProgress && feeUnits == null)) {
      return SizedBox(
        width: 14,
        height: 14,
        child: CircularProgressIndicator(
          strokeWidth: 2,
          color: BrandColors.primary,
          semanticsLabel: AppLocalizations.of(context)!.shared.a11yLoading,
        ),
      );
    }
    if (feeUnits == null) {
      return Text(
        '—',
        style: TextStyle(fontFamily: 'Ubuntu Mono', fontSize: 12, color: BrandColors.inkMuted),
      );
    }
    final fee = displayAmount(feeUnits, wallet.feeBaseUnitDecimals);
    // A fee from a transaction already built (BTC, ETH, tokens, a Monero Max)
    // is exact and shows every digit. Only Monero estimates a normal send, and
    // its estimate assumes one input, so it keeps a "~" and 5 decimals.
    final builtTx = (_feeTxs != null && _feeTxs!.length > _selectedPriority)
        ? _feeTxs![_selectedPriority]
        : null;
    final feeStr = builtTx != null
        ? formatExactAmount(feeUnits, wallet.feeBaseUnitDecimals, symbol: wallet.feeCoinSymbol)
        : '~${userNumber(fee.toStringAsFixed(5))} ${wallet.feeCoinSymbol}';
    final feeFiat = (quote != null && !wallet.feeIsForeign)
        ? ' · ${formatFiat(fee * quote.rate, quote.currency)}'
        : '';
    return Text(
      '$feeStr$feeFiat',
      style: TextStyle(fontFamily: 'Ubuntu Mono', fontSize: 12, color: BrandColors.inkMuted),
    );
  }
}
