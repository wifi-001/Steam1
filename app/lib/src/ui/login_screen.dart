import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../l10n/app_localizations.dart';
import '../app/providers.dart';
import '../app/responsive.dart';
import '../app/theme.dart';
import '../core/models/steam_guard_account.dart';
import '../core/protocol/steam_auth_session.dart';
import '../services/steam_api_client.dart';
import 'widgets/cooldown_button.dart';
import 'widgets/scanline_overlay.dart';
import 'widgets/stepper3.dart';
import 'error_text.dart';

enum LoginReason { add, refresh }

/// Steam guard codes are case-insensitive but shown uppercase everywhere —
/// normalise as the user types (length is preserved, so the caret stays put).
final _upperCase = TextInputFormatter.withFunction(
  (oldValue, newValue) => newValue.copyWith(text: newValue.text.toUpperCase()),
);

class LoginScreen extends ConsumerStatefulWidget {
  final LoginReason reason;
  final SteamGuardAccount? account;
  const LoginScreen({super.key, required this.reason, this.account});

  @override
  ConsumerState<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends ConsumerState<LoginScreen> {
  late final SteamAuthSession _session;
  final _username = TextEditingController();
  final _password = TextEditingController();
  final _code = TextEditingController();

  bool _qrMode = false;
  String? _qrUrl;
  bool _busy = false;
  bool _showPassword = false;
  bool _polling = false;
  bool _waiting = false; // polling for mobile/email confirmation
  String? _status;
  String? _error;
  GuardType? _needGuard;
  bool _canConfirm = false; // approval via the Steam app popup is available
  Timer? _pollTimer;

  /// Stepper position: 0 credentials, 1 confirm, 2 done.
  int get _step => (_waiting || _needGuard != null || _qrMode) ? 1 : 0;

  @override
  void initState() {
    super.initState();
    _session = SteamAuthSession(ref.read(apiClientProvider));
    if (widget.account?.accountName != null) {
      _username.text = widget.account!.accountName!;
    }
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _username.dispose();
    _password.dispose();
    _code.dispose();
    super.dispose();
  }

  Future<void> _startPassword() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _status = null;
    });
    try {
      await _session.beginWithCredentials(
        _username.text.trim(),
        _password.text,
      );
      if (mounted) _afterBegin();
    } catch (e) {
      _fail(e);
    }
  }

  Future<void> _startQr() async {
    setState(() {
      _qrMode = true;
      _busy = true;
      _error = null;
    });
    try {
      final url = await _session.beginWithQr();
      if (!mounted) return;
      setState(() {
        _qrUrl = url;
        _busy = false;
      });
      _beginPolling();
    } catch (e) {
      _fail(e);
    }
  }

  void _afterBegin() {
    final codeType = _session.allowedConfirmations.firstWhere(
      (g) => g == GuardType.deviceCode || g == GuardType.emailCode,
      orElse: () => GuardType.none,
    );
    // The account can also be approved by tapping "allow" in the Steam mobile
    // app (device/email confirmation) — no code required.
    final canConfirm = _session.allowedConfirmations.any(
      (g) =>
          g == GuardType.deviceConfirmation || g == GuardType.emailConfirmation,
    );
    // 即使导入过令牌，登录验证码也只由用户手动输入。
    setState(() {
      _busy = false;
      _needGuard = codeType;
      _canConfirm = canConfirm;
    });
    if (canConfirm || codeType == GuardType.none) _beginPolling();
  }

  Future<void> _submitCode() async {
    final guard = _needGuard;
    if (_busy || guard == null || guard == GuardType.none) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await _session.submitSteamGuardCode(_code.text.trim(), guard);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _needGuard = null;
      });
      _beginPolling();
    } catch (e) {
      _fail(e);
    }
  }

  void _beginPolling() {
    final l = AppLocalizations.of(context);
    setState(() {
      _status = l.loginWaiting;
      _waiting = !_qrMode;
    });
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(seconds: 3), (timer) async {
      if (_polling || _busy) return;
      _polling = true;
      try {
        final result = await _session.poll();
        if (!mounted || !timer.isActive) return;
        if (result.newChallengeUrl != null &&
            result.newChallengeUrl!.isNotEmpty &&
            _qrMode) {
          setState(() => _qrUrl = result.newChallengeUrl);
        }
        if (result.complete) {
          _pollTimer?.cancel();
          await _onLoggedIn(result);
        }
      } catch (e) {
        timer.cancel();
        _fail(e);
      } finally {
        _polling = false;
      }
    });
  }

  Future<void> _onLoggedIn(PollResult result) async {
    // Let the platform password manager offer to save the credentials.
    TextInput.finishAutofillContext();
    final session = _session.toSessionData(result);
    if (!mounted) return;

    final data = ref.read(appControllerProvider).value;
    final id = session.steamId;
    final target = widget.account;
    final name = (result.accountName ?? (_qrMode ? '' : _username.text)).trim();
    if (data == null ||
        data.locked ||
        !data.encrypted ||
        id <= 0 ||
        !session.hasTokens) {
      _loginError('未能验证登录结果，请返回重试。');
      return;
    }
    final existing = data.visibleAccounts
        .where((a) => a.steamId == id)
        .firstOrNull;
    if (target != null && (target.steamId != id || existing == null)) {
      _loginError('当前账号与登录结果不匹配，未修改原账号。请返回并从「登录 Steam」添加账号。');
      return;
    }
    if (existing == null && data.store.entries.any((e) => e.steamId == id)) {
      _loginError('已有账号暂时无法读取，未覆盖本地数据。');
      return;
    }
    // 只新增登录记录或更新同一账号；保留原有令牌，不触发新绑定或换绑。
    final account = existing == null
        ? SteamGuardAccount()
        : SteamGuardAccount.fromJson(existing.toJson());
    if (name.isNotEmpty) account.accountName = name;
    account.fromPortable = existing?.fromPortable ?? false;
    account.password = null;
    account.session = session;
    final saved = await ref
        .read(appControllerProvider.notifier)
        .persistAccount(account);
    if (!mounted) return;
    if (!saved) {
      _loginError('登录成功，但无法保存到本机加密存储。请检查空间后重试。');
      return;
    }
    ref.read(sessionHealthProvider.notifier).clear(id);
    Navigator.of(context).pop(id);
  }

  void _loginError(String message) {
    setState(() {
      _busy = _waiting = _qrMode = false;
      _needGuard = null;
      _error = message;
    });
  }

  void _fail(Object e) {
    if (!mounted) return;
    final l = AppLocalizations.of(context);
    setState(() {
      _busy = false;
      _error = _friendlyError(e, l);
      _status = null;
    });
  }

  /// Users shouldn't be reading raw SteamApiException dumps — map the
  /// common sign-in EResults to human messages, fall back to the dump.
  String _friendlyError(Object e, AppLocalizations l) {
    // A malformed Steam payload (ProtoParseException, any FormatException) is
    // a transport failure — show the network copy, never the parser dump.
    if (e is FormatException) return l.proErrNetwork;
    if (e is SteamApiException) {
      switch (e.eresult) {
        case 5: // InvalidPassword
          return l.loginErrInvalidPassword;
        case 84: // RateLimitExceeded
        case 87: // AccountLoginDeniedThrottle
          return l.loginErrRateLimited;
        case 88: // TwoFactorCodeMismatch
          return l.loginErrCodeMismatch;
      }
    }
    return l.loginFailed(describeError(l, e));
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final hasCodeEntry = _needGuard != null && _needGuard != GuardType.none;
    final Widget content;
    if (_qrMode) {
      content = _buildQr(context, l);
    } else if (hasCodeEntry) {
      // Keep the manual code form available even while we poll for an in-app
      // approval in the background — the user can do whichever is convenient.
      content = _buildForm(context, l);
    } else if (_waiting) {
      content = _buildWaiting(context, l);
    } else {
      content = _buildForm(context, l);
    }
    return Scaffold(
      appBar: AppBar(title: Text(l.loginTitle)),
      body: ScanlineOverlay(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 400),
            child: SingleChildScrollView(
              padding: context.rSafeInsets(all: 24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Stepper3(
                    current: _step,
                    labels: [
                      l.loginStepCredentials,
                      l.loginStepConfirm,
                      l.loginStepDone,
                    ],
                  ),
                  SizedBox(height: context.r(28)),
                  content,
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildWaiting(BuildContext context, AppLocalizations l) {
    final t = Theme.of(context).extension<AvaTokens>()!;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SpinnerRing(
          size: context.r(96),
          child: Icon(
            Icons.phone_android,
            color: t.accent,
            size: context.r(34),
          ),
        ),
        SizedBox(height: context.r(22)),
        Text(
          l.loginWaiting,
          style: TextStyle(color: t.text, fontSize: context.r(15)),
          textAlign: TextAlign.center,
        ),
        SizedBox(height: context.r(8)),
        Text(
          l.loginWaitingDesc,
          style: TextStyle(
            color: t.muted,
            fontSize: context.r(13),
            height: 1.5,
          ),
          textAlign: TextAlign.center,
        ),
        SizedBox(height: context.r(18)),
        if (_error != null) Text(_error!, style: TextStyle(color: t.bad)),
      ],
    );
  }

  Widget _buildForm(BuildContext context, AppLocalizations l) {
    if (_needGuard != null && _needGuard != GuardType.none) {
      final isEmail = _needGuard == GuardType.emailCode;
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(isEmail ? l.loginNeedEmailCode : l.loginNeedGuardCode),
          if (_canConfirm) ...[
            SizedBox(height: context.r(6)),
            Text(
              l.loginOrApprove,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: context.r(12.5),
                color: Theme.of(context).extension<AvaTokens>()?.muted,
              ),
            ),
          ],
          SizedBox(height: context.r(12)),
          TextField(
            controller: _code,
            autofocus: true,
            // Steam Guard codes (email AND authenticator) are alphanumeric —
            // a number keyboard can't type them at all.
            keyboardType: TextInputType.text,
            autocorrect: false,
            enableSuggestions: false,
            textCapitalization: TextCapitalization.characters,
            inputFormatters: [_upperCase],
            autofillHints: null,
            decoration: const InputDecoration(border: OutlineInputBorder()),
            onSubmitted: (_) => _submitCode(),
          ),
          SizedBox(height: context.r(12)),
          CooldownButton(
            onPressed: _busy ? null : _submitCode,
            child: Text(l.loginSubmitCode),
          ),
          if (_error != null)
            Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          if (_status != null) ...[
            SizedBox(height: context.r(12)),
            Text(_status!),
          ],
        ],
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        AutofillGroup(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: _username,
                enabled:
                    !_busy &&
                    (widget.reason == LoginReason.add ||
                        (widget.account?.accountName ?? '').isEmpty),
                autofillHints: const [AutofillHints.username],
                textInputAction: TextInputAction.next,
                decoration: InputDecoration(
                  labelText: l.loginUsername,
                  border: const OutlineInputBorder(),
                ),
              ),
              SizedBox(height: context.r(12)),
              TextField(
                controller: _password,
                obscureText: !_showPassword,
                autofillHints: const [AutofillHints.password],
                textInputAction: TextInputAction.done,
                decoration: InputDecoration(
                  labelText: l.loginPassword,
                  border: const OutlineInputBorder(),
                  suffixIcon: IconButton(
                    tooltip: _showPassword
                        ? l.loginHidePassword
                        : l.loginShowPassword,
                    icon: Icon(
                      _showPassword
                          ? Icons.visibility_off_outlined
                          : Icons.visibility_outlined,
                    ),
                    onPressed: () =>
                        setState(() => _showPassword = !_showPassword),
                  ),
                ),
                onSubmitted: (_) => _startPassword(),
              ),
              const SizedBox(height: 12),
              const Text('登录不会绑定或更换令牌。需要验证时，请手动输入 Steam Guard 或邮箱验证码。'),
            ],
          ),
        ),
        SizedBox(height: context.r(16)),
        SizedBox(
          width: double.infinity,
          child: FilledButton(
            onPressed: _busy ? null : _startPassword,
            child: _busy
                ? SizedBox(
                    height: context.r(18),
                    width: context.r(18),
                    child: CircularProgressIndicator(strokeWidth: context.r(2)),
                  )
                : Text(l.loginButton),
          ),
        ),
        SizedBox(height: context.r(8)),
        TextButton.icon(
          onPressed: _busy ? null : _startQr,
          icon: const Icon(Icons.qr_code),
          label: Text(l.loginViaQr),
        ),
        if (_error != null) ...[
          SizedBox(height: context.r(12)),
          Text(_error!, style: const TextStyle(color: Colors.redAccent)),
        ],
      ],
    );
  }

  Widget _buildQr(BuildContext context, AppLocalizations l) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(l.loginScanWithApp, textAlign: TextAlign.center),
        SizedBox(height: context.r(16)),
        if (_qrUrl != null && _qrUrl!.isNotEmpty)
          Container(
            color: Colors.white,
            padding: context.rInsets(all: 12),
            child: QrImageView(data: _qrUrl!, size: context.r(220)),
          )
        else
          const CircularProgressIndicator(),
        SizedBox(height: context.r(16)),
        if (_status != null) Text(_status!),
        TextButton(
          onPressed: () => setState(() {
            _qrMode = false;
            _pollTimer?.cancel();
          }),
          child: Text(l.loginViaCredentials),
        ),
        if (_error != null) ...[
          SizedBox(height: context.r(12)),
          Text(_error!, style: const TextStyle(color: Colors.redAccent)),
        ],
      ],
    );
  }
}
