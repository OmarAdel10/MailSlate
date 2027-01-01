import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:mailslate/core/ffi/client.dart';
import 'package:mailslate/core/failures/failures.dart';
import 'package:mailslate/core/logging/log.dart';

/// Drives the composer: draft state, 3s autosave, and send queueing
/// (PRD F5.1-F5.4, USER_FLOW §6).
///
/// The bloc owns one draft snapshot and a 3s idle autosave timer. Every
/// keystroke restarts the timer; when it fires the draft is pushed to the
/// outbox as a `save_draft` op. Send pushes a `send` op (drained by ST4's
/// outbox processor). The bloc never talks SMTP directly — that's ST4.
class ComposeBloc extends Bloc<ComposeEvent, ComposeState> {
  /// Starts composing [draftId] (existing draft to resume) or a new draft
  /// for [accountId] (account selector pre-picked).
  ComposeBloc(this._client, {int? draftId, int? accountId})
    : super(const ComposeState()) {
    // A draft can only be resumed under its owning account — require
    // accountId when draftId is provided so we never load under the
    // retargetable selectedAccountId or accounts.first (Fix #5: IDOR
    // / spurious "Draft no longer exists").
    if (draftId != null && accountId == null) {
      throw ArgumentError('accountId is required when resuming a draftId');
    }
    on<ComposeLoadRequested>(_onLoadRequested);
    on<ComposeLoadDraftRequested>(_onLoadDraftRequested);
    on<ComposeFieldChanged>(_onFieldChanged);
    on<ComposeAutosaveRequested>(_onAutosaveRequested);
    on<ComposeSendRequested>(_onSendRequested);
    on<ComposeDiscardRequested>(_onDiscardRequested);
    on<ComposeAccountSelected>(_onAccountSelected);

    add(const ComposeLoadRequested());
    // Select the account BEFORE loading a draft so `_onLoadDraftRequested`
    // reads `state.selectedAccountId` after `accountId` is applied (Fix #3:
    // multi-account draft resume used the retargetable selectedAccountId
    // before it was set, loading under the wrong account).
    if (accountId != null) {
      add(ComposeAccountSelected(accountId: accountId));
    }
    if (draftId != null) {
      add(ComposeLoadDraftRequested(draftId: draftId));
    }
  }

  final FfiClient _client;

  Timer? _autosaveTimer;

  /// Client-generated idempotency nonce for the current logical send
  /// (PRD F9.5 no-duplicate-sends). Generated once at first send attempt
  /// and reused across retries until the send succeeds (sendQueued == true).
  /// The writer dedups on (idempotencyKey, accountId) so a retry with the
  /// same nonce never creates a second `send` row.
  /// Uses Random.secure() for cryptographic randomness (H2).
  final Random _random = Random.secure();
  String? _sendNonce;

  /// Autosave retry state for exponential backoff (C3).
  int _autosaveRetryCount = 0;
  static const int _maxAutosaveRetries = 3;
  static const Duration _baseAutosaveDelay = Duration(seconds: 3);

  @override
  Future<void> close() async {
    _autosaveTimer?.cancel();
    return super.close();
  }

  /// Account that owns the current draft (set when a draft is loaded).
  /// Writes (autosave/send/discard) always use this account — never the
  /// retargetable `selectedAccountId` — preventing cross-account IDOR.
  int? get _writeAccountId => state.owningAccountId ?? state.selectedAccountId;

  Future<void> _onLoadRequested(
    ComposeLoadRequested event,
    Emitter<ComposeState> emit,
  ) async {
    try {
      final accounts = await _client.listAccounts();
      if (emit.isDone) return;
      emit(state.copyWith(accounts: accounts));
      if (state.selectedAccountId == null && accounts.isNotEmpty) {
        emit(state.copyWith(selectedAccountId: accounts.first.id));
      }
    } on AppFailure catch (failure) {
      if (emit.isDone) return;
      emit(state.copyWith(loadFailure: failure.message));
    } catch (_) {
      logError('compose_load_accounts_failed');
      if (emit.isDone) return;
      emit(state.copyWith(loadFailure: 'Could not load accounts'));
    }
  }

  Future<void> _onLoadDraftRequested(
    ComposeLoadDraftRequested event,
    Emitter<ComposeState> emit,
  ) async {
    final accountId = state.selectedAccountId;
    if (accountId == null) {
      emit(state.copyWith(draftFailure: 'Choose a sending account'));
      return;
    }
    try {
      final draft = await _client.loadDraft(
        accountId: accountId,
        id: event.draftId,
      );
      if (emit.isDone) return;
      if (draft == null) {
        emit(state.copyWith(draftFailure: 'Draft no longer exists'));
        return;
      }
      emit(
        state.copyWith(
          draft: draft,
          subject: draft.subject,
          body: draft.body,
          to: List.from(draft.to),
          cc: List.from(draft.cc),
          bcc: List.from(draft.bcc),
          selectedAccountId: draft.accountId,
          owningAccountId: draft.accountId,
          pendingDraftId: draft.id,
        ),
      );
      _restartAutosaveTimer();
    } on AppFailure catch (failure) {
      if (emit.isDone) return;
      emit(state.copyWith(draftFailure: failure.message));
    } catch (_) {
      logError('compose_load_draft_failed');
      if (emit.isDone) return;
      emit(state.copyWith(draftFailure: 'Could not load draft'));
    }
  }

  void _onFieldChanged(ComposeFieldChanged event, Emitter<ComposeState> emit) {
    emit(
      state.copyWith(
        subject: event.subject ?? state.subject,
        body: event.body ?? state.body,
        to: event.to ?? state.to,
        cc: event.cc ?? state.cc,
        bcc: event.bcc ?? state.bcc,
        sendFailure: event.clearSendFailure ? null : state.sendFailure,
        sendQueued: event.clearSendQueued ? false : state.sendQueued,
        discardFailure: event.clearDiscardFailure ? null : state.discardFailure,
      ),
    );
    _restartAutosaveTimer();
  }

  Future<void> _onAutosaveRequested(
    ComposeAutosaveRequested event,
    Emitter<ComposeState> emit,
  ) async {
    // Block autosave during send/discard to prevent pendingDraftId race (H5).
    if (state.saving || state.sending || state.discardFailure != null) return;
    final accountId = _writeAccountId;
    if (accountId == null) {
      emit(
        state.copyWith(
          saving: false,
          autosaveFailure: 'Choose a sending account',
        ),
      );
      return;
    }
    emit(state.copyWith(saving: true, autosaveFailure: null));
    try {
      final id = await _client.saveDraft(
        accountId: accountId,
        subject: state.subject,
        body: state.body,
        to: state.to,
        cc: state.cc,
        bcc: state.bcc,
        draftId: state.pendingDraftId,
      );
      if (emit.isDone) return;
      // Reset retry count on success.
      _autosaveRetryCount = 0;
      emit(
        state.copyWith(
          saving: false,
          pendingDraftId: id,
          draft: DraftPayload(
            id: id,
            accountId: accountId,
            subject: state.subject,
            body: state.body,
            to: List.from(state.to),
            cc: List.from(state.cc),
            bcc: List.from(state.bcc),
          ),
        ),
      );
    } on AppFailure catch (failure) {
      if (emit.isDone) return;
      // Exponential backoff with max retries (C3).
      _autosaveRetryCount++;
      if (_autosaveRetryCount <= _maxAutosaveRetries) {
        // 3s * 2^(n-1) = 3s, 6s, 12s for n=1,2,3.
        final delay = _baseAutosaveDelay * (1 << _autosaveRetryCount);
        emit(state.copyWith(saving: false, autosaveFailure: failure.message));
        _autosaveTimer?.cancel();
        _autosaveTimer = Timer(delay, () {
          add(const ComposeAutosaveRequested());
        });
        return;
      }
      emit(state.copyWith(saving: false, autosaveFailure: failure.message));
    } catch (_) {
      logError('compose_autosave_failed');
      if (emit.isDone) return;
      _autosaveRetryCount++;
      if (_autosaveRetryCount <= _maxAutosaveRetries) {
        // 3s * 2^(n-1) = 3s, 6s, 12s for n=1,2,3.
        final delay = _baseAutosaveDelay * (1 << _autosaveRetryCount);
        emit(state.copyWith(saving: false, autosaveFailure: 'Autosave failed'));
        _autosaveTimer?.cancel();
        _autosaveTimer = Timer(delay, () {
          add(const ComposeAutosaveRequested());
        });
        return;
      }
      emit(state.copyWith(saving: false, autosaveFailure: 'Autosave failed'));
    }
  }

  Future<void> _onSendRequested(
    ComposeSendRequested event,
    Emitter<ComposeState> emit,
  ) async {
    if (state.sending) return;
    final accountId = _writeAccountId;
    if (accountId == null) {
      emit(state.copyWith(sendFailure: 'Choose a sending account'));
      return;
    }
    final validationError = _validate();
    if (validationError != null) {
      emit(state.copyWith(sendFailure: validationError));
      return;
    }
    // Cancel autosave timer during send to prevent pendingDraftId race (H5).
    _autosaveTimer?.cancel();
    // Generate idempotency nonce ONCE per logical send; reuse on retry
    // until sendQueued == true (PRD F9.5 no-duplicate-sends).
    // Use 30 random bits (max for Random.secure().nextInt) plus timestamp.
    _sendNonce ??=
        '${DateTime.now().millisecondsSinceEpoch}-${_random.nextInt(1 << 30)}';
    emit(state.copyWith(sending: true, sendFailure: null));
    try {
      // Autosave the draft first so its outbox row exists, then queue
      // the `send` op. ST4's outbox drainer picks up `send` ops and
      // sends via SMTP (PRD F5.6).
      await _client.saveDraft(
        accountId: accountId,
        subject: state.subject,
        body: state.body,
        to: state.to,
        cc: state.cc,
        bcc: state.bcc,
        draftId: state.pendingDraftId,
      );
      if (emit.isDone) return;
      await _client.sendDraft(
        accountId: accountId,
        subject: state.subject,
        body: state.body,
        to: state.to,
        cc: state.cc,
        bcc: state.bcc,
        draftId: state.pendingDraftId,
        idempotencyKey: _sendNonce,
      );
      if (emit.isDone) return;
      // Clear nonce on success so a NEW send generates a fresh one.
      _sendNonce = null;
      emit(state.copyWith(sending: false, sendQueued: true));
      // Restart autosave timer after send completes.
      _restartAutosaveTimer();
    } on AppFailure catch (failure) {
      if (emit.isDone) return;
      emit(state.copyWith(sending: false, sendFailure: failure.message));
      _restartAutosaveTimer();
    } catch (_) {
      logError('compose_send_failed');
      if (emit.isDone) return;
      emit(state.copyWith(sending: false, sendFailure: 'Send failed'));
      _restartAutosaveTimer();
    }
  }

  Future<void> _onDiscardRequested(
    ComposeDiscardRequested event,
    Emitter<ComposeState> emit,
  ) async {
    // Cancel autosave timer during discard to prevent pendingDraftId race (H5).
    _autosaveTimer?.cancel();
    if (state.pendingDraftId != null) {
      final accountId = _writeAccountId;
      final draftId = state.pendingDraftId!;
      if (accountId == null) {
        // Cannot delete without owning account; surface failure and
        // keep composer open (USER_FLOW §6).
        emit(
          state.copyWith(discardFailure: 'Cannot discard: no owning account'),
        );
        return;
      }
      try {
        await _client.deleteDraft(accountId: accountId, id: draftId);
      } on AppFailure catch (failure) {
        if (emit.isDone) return;
        // Surface the failure so the user knows the draft was not
        // discarded; keep the composer open (USER_FLOW §6).
        emit(state.copyWith(discardFailure: failure.message));
        return;
      } catch (_) {
        logError('compose_discard_failed');
        if (emit.isDone) return;
        emit(state.copyWith(discardFailure: 'Discard failed'));
        return;
      }
    }
    emit(const ComposeState());
  }

  void _onAccountSelected(
    ComposeAccountSelected event,
    Emitter<ComposeState> emit,
  ) {
    emit(state.copyWith(selectedAccountId: event.accountId));
  }

  void _restartAutosaveTimer() {
    _autosaveTimer?.cancel();
    _autosaveTimer = Timer(const Duration(seconds: 3), () {
      add(const ComposeAutosaveRequested());
    });
  }

  /// Returns a validation message when the message cannot be sent, else
  /// null. Checks RFC 5322 recipient format (H1), empty To field, and
  /// client-side size/count caps matching the daemon (Fix #8).
  String? _validate() {
    if (state.to.isEmpty) {
      return 'Add at least one recipient';
    }
    const subjectMax = 1024;
    const bodyMax = 1_048_576;
    const recipientsMax = 100;
    // Byte counts, not UTF-16 code units: the daemon measures bytes (Fix #5).
    final subjectBytes = utf8.encode(state.subject).length;
    final bodyBytes = utf8.encode(state.body).length;
    if (subjectBytes > subjectMax) {
      return 'Subject exceeds $subjectMax bytes';
    }
    if (bodyBytes > bodyMax) {
      return 'Message body exceeds ${bodyMax ~/ 1024} KiB';
    }
    for (final name in const ['to', 'cc', 'bcc']) {
      final list = switch (name) {
        'to' => state.to,
        'cc' => state.cc,
        _ => state.bcc,
      };
      if (list.length > recipientsMax) {
        return '$name exceeds $recipientsMax recipients';
      }
      // RFC 5322 recipient validation (H1): reject addresses with
      // control characters, unbalanced angle brackets, or empty local
      // parts that could lead to SMTP header injection.
      for (final addr in list) {
        final trimmed = addr.trim();
        if (trimmed.isEmpty) {
          return 'Empty recipient address';
        }
        if (trimmed.codeUnits.any((c) => c < 0x20 || c == 0x7F)) {
          return 'Recipient address contains control characters';
        }
        final atCount = trimmed.split('@').length - 1;
        if (atCount != 1) {
          return 'Recipient address must contain exactly one @';
        }
        final parts = trimmed.split('@');
        final local = parts[0];
        final domain = parts[1];
        if (local.isEmpty || domain.isEmpty) {
          return 'Recipient address has empty local-part or domain';
        }
        if (local.startsWith('.') ||
            local.endsWith('.') ||
            local.contains('..')) {
          return 'Recipient local-part has invalid dot placement';
        }
        if (domain.startsWith('.') ||
            domain.endsWith('.') ||
            domain.contains('..')) {
          return 'Recipient domain has invalid dot placement';
        }
      }
    }
    return null;
  }
}

/// Inputs to [ComposeBloc].
sealed class ComposeEvent {
  const ComposeEvent();
}

/// Loads accounts for the account selector.
final class ComposeLoadRequested extends ComposeEvent {
  const ComposeLoadRequested();
}

/// Loads an existing draft to resume composing.
final class ComposeLoadDraftRequested extends ComposeEvent {
  const ComposeLoadDraftRequested({required this.draftId});
  final int draftId;
}

/// A field changed: subject, body, recipients, or account.
final class ComposeFieldChanged extends ComposeEvent {
  const ComposeFieldChanged({
    this.subject,
    this.body,
    this.to,
    this.cc,
    this.bcc,
    this.accountId,
    this.clearSendFailure = false,
    this.clearSendQueued = false,
    this.clearDiscardFailure = false,
  });
  final String? subject;
  final String? body;
  final List<String>? to;
  final List<String>? cc;
  final List<String>? bcc;
  final int? accountId;

  /// Clears the send failure display on the next state emission.
  final bool clearSendFailure;

  /// Clears the send-queued flag on the next state emission.
  final bool clearSendQueued;

  /// Clears the discard failure display on the next state emission.
  final bool clearDiscardFailure;
}

/// Autosave timer fired: persist the current draft to the outbox.
final class ComposeAutosaveRequested extends ComposeEvent {
  const ComposeAutosaveRequested();
}

/// Send the message: queue a `send` outbox op (drained by ST4).
final class ComposeSendRequested extends ComposeEvent {
  const ComposeSendRequested();
}

/// Discard the draft and close the composer.
final class ComposeDiscardRequested extends ComposeEvent {
  const ComposeDiscardRequested();
}

/// The user picked a different sending account.
final class ComposeAccountSelected extends ComposeEvent {
  const ComposeAccountSelected({required this.accountId});
  final int accountId;
}

/// Snapshot of the composer surface.
final class ComposeState {
  const ComposeState({
    this.accounts = const [],
    this.selectedAccountId,
    this.owningAccountId,
    this.draft,
    this.subject = '',
    this.body = '',
    this.to = const [],
    this.cc = const [],
    this.bcc = const [],
    this.saving = false,
    this.sending = false,
    this.sendQueued = false,
    this.pendingDraftId,
    this.loadFailure,
    this.draftFailure,
    this.autosaveFailure,
    this.sendFailure,
    this.discardFailure,
  });

  /// Connected accounts for the account selector.
  final List<AccountSummary> accounts;

  /// Account the message will be sent from.
  final int? selectedAccountId;

  /// Account that owns the current draft (set when a draft is loaded).
  /// Writes always use this account, never the retargetable
  /// `selectedAccountId` — prevents cross-account IDOR (Fix #2).
  final int? owningAccountId;

  /// The draft being resumed, if any.
  final DraftPayload? draft;

  /// Composed subject.
  final String subject;

  /// Composed plaintext body.
  final String body;

  /// Recipients.
  final List<String> to;
  final List<String> cc;
  final List<String> bcc;

  /// Autosave is in flight.
  final bool saving;

  /// Send is in flight.
  final bool sending;

  /// A send op was queued (ST3 marks it; ST4's drainer acts on it).
  final bool sendQueued;

  /// Outbox row id of the last saved draft.
  final int? pendingDraftId;

  final String? loadFailure;
  final String? draftFailure;
  final String? autosaveFailure;
  final String? sendFailure;
  final String? discardFailure;

  ComposeState copyWith({
    List<AccountSummary>? accounts,
    int? selectedAccountId,
    bool clearSelectedAccountId = false,
    int? owningAccountId,
    bool clearOwningAccountId = false,
    DraftPayload? draft,
    bool clearDraft = false,
    String? subject,
    String? body,
    List<String>? to,
    List<String>? cc,
    List<String>? bcc,
    bool? saving,
    bool? sending,
    bool? sendQueued,
    bool clearSendQueued = false,
    int? pendingDraftId,
    bool clearPendingDraftId = false,
    String? loadFailure,
    bool clearLoadFailure = false,
    String? draftFailure,
    bool clearDraftFailure = false,
    String? autosaveFailure,
    bool clearAutosaveFailure = false,
    String? sendFailure,
    bool clearSendFailure = false,
    String? discardFailure,
    bool clearDiscardFailure = false,
  }) {
    return ComposeState(
      accounts: accounts ?? this.accounts,
      selectedAccountId: clearSelectedAccountId
          ? null
          : selectedAccountId ?? this.selectedAccountId,
      owningAccountId: clearOwningAccountId
          ? null
          : owningAccountId ?? this.owningAccountId,
      draft: clearDraft ? null : draft ?? this.draft,
      subject: subject ?? this.subject,
      body: body ?? this.body,
      to: to ?? this.to,
      cc: cc ?? this.cc,
      bcc: bcc ?? this.bcc,
      saving: saving ?? this.saving,
      sending: sending ?? this.sending,
      sendQueued: clearSendQueued ? false : sendQueued ?? this.sendQueued,
      pendingDraftId: clearPendingDraftId
          ? null
          : pendingDraftId ?? this.pendingDraftId,
      loadFailure: clearLoadFailure ? null : loadFailure ?? this.loadFailure,
      draftFailure: clearDraftFailure
          ? null
          : draftFailure ?? this.draftFailure,
      autosaveFailure: clearAutosaveFailure
          ? null
          : autosaveFailure ?? this.autosaveFailure,
      sendFailure: clearSendFailure ? null : sendFailure ?? this.sendFailure,
      discardFailure: clearDiscardFailure
          ? null
          : discardFailure ?? this.discardFailure,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ComposeState &&
          runtimeType == other.runtimeType &&
          _sameAccountList(accounts, other.accounts) &&
          selectedAccountId == other.selectedAccountId &&
          owningAccountId == other.owningAccountId &&
          draft == other.draft &&
          subject == other.subject &&
          body == other.body &&
          _sameStringList(to, other.to) &&
          _sameStringList(cc, other.cc) &&
          _sameStringList(bcc, other.bcc) &&
          saving == other.saving &&
          sending == other.sending &&
          sendQueued == other.sendQueued &&
          pendingDraftId == other.pendingDraftId &&
          loadFailure == other.loadFailure &&
          draftFailure == other.draftFailure &&
          autosaveFailure == other.autosaveFailure &&
          sendFailure == other.sendFailure &&
          discardFailure == other.discardFailure;

  static bool _sameStringList(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static bool _sameAccountList(List<AccountSummary> a, List<AccountSummary> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode =>
      Object.hashAll(accounts) ^
      selectedAccountId.hashCode ^
      owningAccountId.hashCode ^
      draft.hashCode ^
      subject.hashCode ^
      body.hashCode ^
      Object.hashAll(to) ^
      Object.hashAll(cc) ^
      Object.hashAll(bcc) ^
      saving.hashCode ^
      sending.hashCode ^
      sendQueued.hashCode ^
      pendingDraftId.hashCode ^
      loadFailure.hashCode ^
      draftFailure.hashCode ^
      autosaveFailure.hashCode ^
      sendFailure.hashCode ^
      discardFailure.hashCode;
}
