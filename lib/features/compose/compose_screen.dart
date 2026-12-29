import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter/services.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:mailslate/core/di/di.dart';
import 'package:mailslate/core/ffi/client.dart';
import 'package:mailslate/core/theme/tokens.dart';
import 'package:mailslate/features/compose/compose_bloc.dart';

/// The composer: full-pane route replacing the reader column (USER_FLOW §2).
///
/// Fields: account selector, To/Cc/Bcc recipients, subject, plaintext body.
/// Autosaves every 3s of idle edits; send queues a `send` outbox op (ST4).
class ComposeScreen extends StatefulWidget {
  const ComposeScreen({super.key, this.accountId, this.draftId, this.onClose});

  /// Account that owns the draft being resumed (required when draftId is set).
  final int? accountId;

  /// Optional draft id to resume (reply/forward from ST5 lands here).
  final int? draftId;

  /// Called when the composer should close (send or discard).
  final VoidCallback? onClose;

  @override
  State<ComposeScreen> createState() => _ComposeScreenState();
}

class _ComposeScreenState extends State<ComposeScreen> {
  late final ComposeBloc _bloc;
  final _subjectController = TextEditingController();
  final _bodyController = TextEditingController();
  final _toController = TextEditingController();
  final _ccController = TextEditingController();
  final _bccController = TextEditingController();

  /// True while a discard op is in flight; used to close the composer
  /// only after the delete confirms (Fix #12).
  bool _discarding = false;

  @override
  void initState() {
    super.initState();
    _bloc = ComposeBloc(
      getIt<FfiClient>(),
      accountId: widget.accountId,
      draftId: widget.draftId,
    );
    // The bloc constructor already adds ComposeLoadDraftRequested when
    // draftId != null; do not double-emit here (ST3 L15).
  }

  @override
  void dispose() {
    _bloc.close();
    _subjectController.dispose();
    _bodyController.dispose();
    _toController.dispose();
    _ccController.dispose();
    _bccController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    return BlocProvider.value(
      value: _bloc,
      child: BlocListener<ComposeBloc, ComposeState>(
        bloc: _bloc,
        listener: (context, state) {
          // Sync text controllers from bloc state after the frame, never
          // during build (setting controller.text inside build throws
          // "setState() called during build" — ST3 H1).
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            _syncControllers(state);
          });
          if (state.sendFailure != null) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(state.sendFailure!),
                backgroundColor: tokens.error,
                behavior: SnackBarBehavior.floating,
              ),
            );
            _bloc.add(const ComposeFieldChanged(clearSendFailure: true));
          }
          if (state.discardFailure != null) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(state.discardFailure!),
                backgroundColor: tokens.error,
                behavior: SnackBarBehavior.floating,
              ),
            );
            _bloc.add(const ComposeFieldChanged(clearDiscardFailure: true));
            _discarding = false;
          }
          // Close the composer only after the delete confirms (Fix #12).
          if (_discarding &&
              state.discardFailure == null &&
              state.pendingDraftId == null) {
            _discarding = false;
            widget.onClose?.call();
          }
          // NOTE: do NOT auto-close on sendQueued in ST3 — the actual SMTP
          // send (and close) lands in ST4. sendQueued just marks the draft
          // as queued for the outbox drainer (ST3 M1).
        },
        child: CallbackShortcuts(
          bindings: <ShortcutActivator, VoidCallback>{
            const SingleActivator(LogicalKeyboardKey.enter, control: true):
                _send,
            const SingleActivator(LogicalKeyboardKey.enter, meta: true): _send,
            const SingleActivator(LogicalKeyboardKey.escape): _discard,
          },
          child: Focus(
            autofocus: true,
            child: Scaffold(
              backgroundColor: tokens.canvas,
              appBar: AppBar(
                backgroundColor: tokens.surfaceSoft,
                elevation: 0,
                title: const Text('New message'),
                leading: IconButton(
                  icon: const Icon(Symbols.close, size: 20),
                  onPressed: _discard,
                  tooltip: 'Close composer',
                ),
                actions: [
                  BlocBuilder<ComposeBloc, ComposeState>(
                    bloc: _bloc,
                    builder: (context, state) {
                      return FilledButton(
                        onPressed: state.sending
                            ? null
                            : () => _bloc.add(const ComposeSendRequested()),
                        child: state.sending
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Text('Send'),
                      );
                    },
                  ),
                ],
              ),
              body: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    BlocBuilder<ComposeBloc, ComposeState>(
                      bloc: _bloc,
                      builder: (context, state) {
                        return _AccountSelector(
                          accountId: state.selectedAccountId,
                          accounts: state.accounts,
                          onChanged: (id) {
                            if (id != null) {
                              _bloc.add(ComposeAccountSelected(accountId: id));
                            }
                          },
                        );
                      },
                    ),
                    const SizedBox(height: 16),
                    _RecipientField(
                      label: 'To',
                      controller: _toController,
                      onChanged: (text) =>
                          _bloc.add(ComposeFieldChanged(to: _parse(text))),
                    ),
                    const SizedBox(height: 8),
                    _RecipientField(
                      label: 'Cc',
                      controller: _ccController,
                      onChanged: (text) =>
                          _bloc.add(ComposeFieldChanged(cc: _parse(text))),
                    ),
                    const SizedBox(height: 8),
                    _RecipientField(
                      label: 'Bcc',
                      controller: _bccController,
                      onChanged: (text) =>
                          _bloc.add(ComposeFieldChanged(bcc: _parse(text))),
                    ),
                    const SizedBox(height: 16),
                    _TextField(
                      controller: _subjectController,
                      label: 'Subject',
                      placeholder: 'No subject',
                      onChanged: (text) =>
                          _bloc.add(ComposeFieldChanged(subject: text)),
                    ),
                    const SizedBox(height: 16),
                    Expanded(
                      child: _TextField(
                        controller: _bodyController,
                        label: null,
                        placeholder: 'Message',
                        maxLines: null,
                        expands: true,
                        onChanged: (text) =>
                            _bloc.add(ComposeFieldChanged(body: text)),
                      ),
                    ),
                    const SizedBox(height: 16),
                    BlocBuilder<ComposeBloc, ComposeState>(
                      bloc: _bloc,
                      builder: (context, state) {
                        final failures = <String>[
                          if (state.autosaveFailure != null)
                            state.autosaveFailure!,
                          if (state.sendFailure != null) state.sendFailure!,
                        ];
                        if (failures.isEmpty) {
                          return const SizedBox.shrink();
                        }
                        return Column(
                          mainAxisSize: MainAxisSize.min,
                          children: failures
                              .map((m) => _FailureBanner(message: m))
                              .toList(),
                        );
                      },
                    ),
                    const SizedBox(height: 8),
                    BlocBuilder<ComposeBloc, ComposeState>(
                      bloc: _bloc,
                      builder: (context, state) {
                        return _SendButton(
                          sending: state.sending,
                          onPressed: state.sending ? null : _send,
                        );
                      },
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _syncControllers(ComposeState state) {
    if (_subjectController.text != state.subject) {
      _subjectController.text = state.subject;
    }
    if (_bodyController.text != state.body) {
      _bodyController.text = state.body;
    }
    if (_toController.text != state.to.join(', ')) {
      _toController.text = state.to.join(', ');
    }
    if (_ccController.text != state.cc.join(', ')) {
      _ccController.text = state.cc.join(', ');
    }
    if (_bccController.text != state.bcc.join(', ')) {
      _bccController.text = state.bcc.join(', ');
    }
  }

  List<String> _parse(String text) {
    return text
        .split(',')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
  }

  void _send() {
    _bloc.add(const ComposeSendRequested());
  }

  void _discard() {
    _discarding = true;
    _bloc.add(const ComposeDiscardRequested());
    // Do NOT call onClose here — wait for the bloc to confirm the delete
    // succeeded (discard-success path), then close in the listener below.
  }
}

/// App bar for the composer pane.
/// Account selector for the sending account.
class _AccountSelector extends StatelessWidget {
  const _AccountSelector({
    required this.accountId,
    required this.accounts,
    required this.onChanged,
  });

  final int? accountId;
  final List<AccountSummary> accounts;
  final ValueChanged<int?> onChanged;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    return DropdownButtonFormField<int>(
      initialValue: accountId,
      decoration: InputDecoration(
        labelText: 'From',
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: BorderSide(color: tokens.hairline),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: BorderSide(color: tokens.hairline),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: BorderSide(color: tokens.ink),
        ),
      ),
      items: accounts
          .map(
            (a) => DropdownMenuItem(
              value: a.id,
              child: Text('${a.displayName} <${a.email}>'),
            ),
          )
          .toList(),
      onChanged: onChanged,
    );
  }
}

/// Recipient field (To / Cc / Bcc).
class _RecipientField extends StatelessWidget {
  const _RecipientField({
    required this.label,
    required this.controller,
    required this.onChanged,
  });

  final String label;
  final TextEditingController controller;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    return TextField(
      controller: controller,
      decoration: InputDecoration(
        labelText: label,
        hintText: label == 'To' ? 'you@example.com' : null,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: BorderSide(color: tokens.hairline),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: BorderSide(color: tokens.hairline),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: BorderSide(color: tokens.ink),
        ),
      ),
      onChanged: onChanged,
    );
  }
}

/// Generic text field (subject / body).
class _TextField extends StatelessWidget {
  const _TextField({
    required this.controller,
    required this.label,
    required this.placeholder,
    this.maxLines = 1,
    this.expands = false,
    required this.onChanged,
  });

  final TextEditingController controller;
  final String? label;
  final String placeholder;
  final int? maxLines;
  final bool expands;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    return TextField(
      controller: controller,
      decoration: InputDecoration(
        labelText: label,
        hintText: placeholder,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: BorderSide(color: tokens.hairline),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: BorderSide(color: tokens.hairline),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: BorderSide(color: tokens.ink),
        ),
      ),
      maxLines: expands ? null : maxLines,
      expands: expands,
      keyboardType: expands ? TextInputType.multiline : TextInputType.text,
      textInputAction: expands ? TextInputAction.newline : TextInputAction.next,
      onChanged: onChanged,
    );
  }
}

/// Autosave / send failure banner.
class _FailureBanner extends StatelessWidget {
  const _FailureBanner({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
      decoration: BoxDecoration(
        color: tokens.surfaceCard,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: tokens.hairline),
      ),
      child: Row(
        children: [
          Icon(Symbols.error, size: 20, color: tokens.error),
          const SizedBox(width: 12),
          Expanded(
            child: Text(message, style: Theme.of(context).textTheme.bodySmall),
          ),
        ],
      ),
    );
  }
}

/// Send button (primary action).
class _SendButton extends StatelessWidget {
  const _SendButton({required this.sending, required this.onPressed});

  final bool sending;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return FilledButton(
      onPressed: onPressed,
      style: FilledButton.styleFrom(
        padding: const EdgeInsets.symmetric(vertical: 12),
      ),
      child: sending
          ? const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Text('Send'),
    );
  }
}
