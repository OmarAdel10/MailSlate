import 'dart:async';

import 'package:mailslate/core/ffi/client.dart';
import 'package:mailslate/core/failures/failures.dart';
import 'package:mailslate/src/rust/api/search.dart' as rust_search;
import 'package:mailslate/src/rust/api/drafts.dart' as rust_drafts;

const SearchHit _defaultSearchHit = SearchHit(messageId: 1, accountId: 42);

/// Test double for [FfiClient]: never loads Rust, never touches a daemon.
class FakeFfiClient extends FfiClient {
  FakeFfiClient({
    this.status = const DaemonStatus(state: DaemonState.unavailable),
    this.pingResult = const PingInfo(
      protocolVersion: 1,
      daemonVersion: '0.0.0-test',
    ),
    this.startFailure,
    this.statusFailure,
    this.statusThrow,
    this.logDir = '',
    this.eventStream = _emptyEvents,
    this.accounts = const [],
    this.accountsFailure,
    this.addImapResult = 7,
    this.addImapFailure,
    this.oauthUrl = 'https://accounts.example.test/auth',
    this.startOauthFailure,
    this.reauthUrl = 'https://accounts.example.test/reauth',
    this.reauthFailure,
    this.completeOauthResult = 11,
    this.completeOauthFailure,
    this.testConnectionResult = const ConnectionTest(
      imap: ConnectionStep(ok: true),
      smtp: ConnectionStep(ok: true),
    ),
    this.testConnectionFailure,
    this.abortOauthFailure,
    this.searchResult = const SearchResult(
      messages: [_defaultSearchHit],
      total: 1,
    ),
    this.searchFailure,
    this.searchThrow,
    this.searchGate,
    this.loadedDraft,
    this.shouldFailDraft = false,
    this.saveDraftResult = 1,
    this.sendDraftResult = 2,
    this.deleteDraftError,
  });

  // Draft configuration parameters.
  final rust_drafts.DraftPayload? loadedDraft;
  final bool shouldFailDraft;
  final int saveDraftResult;
  final int sendDraftResult;
  final Exception? deleteDraftError;

  DraftPayload? _loadedDraft;
  final bool _shouldFailDraft = false;
  final int _saveDraftResult = 1;
  final int _sendDraftResult = 2;
  Exception? _deleteDraftError;

  @override
  Future<int> saveDraft({
    required int accountId,
    required String subject,
    required List<String> to,
    required List<String> cc,
    required List<String> bcc,
    required String body,
    int? draftId,
  }) async {
    saveDraftCalls += 1;
    lastSaveDraftAccountId = accountId;
    if (_shouldFailDraft) throw UnexpectedFailure(message: 'save failed');
    return _saveDraftResult;
  }

  @override
  Future<DraftPayload?> loadDraft({
    required int accountId,
    required int id,
  }) async {
    loadDraftCalls += 1;
    lastLoadDraftAccountId = accountId;
    lastLoadDraftId = id;
    if (_shouldFailDraft) throw UnexpectedFailure(message: 'load failed');
    return _loadedDraft;
  }

  @override
  Future<void> deleteDraft({required int accountId, required int id}) async {
    deleteDraftCalls += 1;
    lastDeleteDraftAccountId = accountId;
    lastDeleteDraftId = id;
    if (_deleteDraftError != null) throw _deleteDraftError!;
  }

  @override
  Future<int> sendDraft({
    required int accountId,
    required String subject,
    required List<String> to,
    required List<String> cc,
    required List<String> bcc,
    required String body,
    int? draftId,
    String? idempotencyKey,
  }) async {
    sendDraftCalls += 1;
    lastSendDraftAccountId = accountId;
    lastSendDraftId = draftId;
    lastSendDraftIdempotencyKey = idempotencyKey;
    if (_shouldFailDraft) throw UnexpectedFailure(message: 'send failed');
    return _sendDraftResult;
  }

  @override
  Future<List<DraftSummary>> listDrafts({required int accountId}) async {
    listDraftsCalls += 1;
    return const [];
  }

  int saveDraftCalls = 0;
  int loadDraftCalls = 0;
  int deleteDraftCalls = 0;
  int sendDraftCalls = 0;
  int listDraftsCalls = 0;

  int? lastSaveDraftAccountId;
  int? lastLoadDraftAccountId;
  int? lastLoadDraftId;
  int? lastDeleteDraftAccountId;
  int? lastDeleteDraftId;
  int? lastSendDraftAccountId;
  int? lastSendDraftId;
  String? lastSendDraftIdempotencyKey;

  /// For backward compatibility with compose_bloc_test.dart's FakeFfiClient.
  DraftPayload get savedDraft =>
      _loadedDraft ??
      DraftPayload(
        id: _saveDraftResult,
        accountId: lastSaveDraftAccountId ?? 1,
        subject: '',
        body: '',
        to: const [],
        cc: const [],
        bcc: const [],
      );

  /// For backward compatibility with compose_bloc_test.dart's FakeFfiClient.
  Exception? get deleteError => _deleteDraftError;

  static Stream<AppEvent> _emptyEvents() => const Stream<AppEvent>.empty();

  DaemonStatus status;
  PingInfo pingResult;
  AppFailure? startFailure;
  AppFailure? statusFailure;
  Object? statusThrow;
  String logDir;
  Stream<AppEvent> Function() eventStream;
  List<AccountSummary> accounts;
  AppFailure? accountsFailure;
  Object? listAccountsError;
  int addImapResult;
  AppFailure? addImapFailure;
  String oauthUrl;
  AppFailure? startOauthFailure;
  String reauthUrl;
  AppFailure? reauthFailure;
  Object? reauthThrow;
  int completeOauthResult;
  AppFailure? completeOauthFailure;
  ConnectionTest testConnectionResult;
  AppFailure? testConnectionFailure;
  AppFailure? abortOauthFailure;
  rust_search.SearchResult searchResult;
  AppFailure? searchFailure;
  Object? searchThrow;
  Completer<void>? searchGate;
  AppFailure? searchFailureAfterGate;
  Object? searchThrowAfterGate;
  final List<Completer<void>> searchGates = [];
  int searchCalls = 0;
  int? lastSearchAccountId;
  String? lastSearchQuery;
  int listAccountsCalls = 0;
  int addImapCalls = 0;
  int startOauthCalls = 0;
  int reauthCalls = 0;
  int completeOauthCalls = 0;
  int updateCalls = 0;
  int removeCalls = 0;
  ImapDraft? lastAddDraft;
  String? lastAddPassword;
  String? lastOauthProvider;
  int? lastReauthId;
  String? lastCompleteDisplayName;
  String? lastCompleteEmail;
  String? lastCompleteColor;
  int? lastUpdateId;
  AccountPatch? lastPatch;
  int? lastRemoveId;
  int testConnectionCalls = 0;
  int abortCalls = 0;
  ImapDraft? lastTestDraft;
  String? lastTestPassword;
  int startCalls = 0;
  int statusCalls = 0;
  Completer<void>? statusGate;

  @override
  Future<void> initApp() async {}

  @override
  Future<DaemonStatus> daemonStatus() async {
    statusCalls += 1;
    final gate = statusGate;
    if (gate != null) {
      await gate.future;
    }
    final thrown = statusThrow;
    if (thrown != null) {
      throw thrown;
    }
    final failure = statusFailure;
    if (failure != null) {
      throw failure;
    }
    return status;
  }

  @override
  Future<PingInfo> startDaemon() async {
    startCalls += 1;
    final failure = startFailure;
    if (failure != null) {
      throw failure;
    }
    return pingResult;
  }

  @override
  Future<String> daemonLogDir() async => logDir;

  @override
  Stream<AppEvent> events() => eventStream();

  @override
  Future<PingInfo> ping() async => pingResult;

  @override
  Future<List<AccountSummary>> listAccounts() async {
    listAccountsCalls += 1;
    final failure = accountsFailure;
    if (failure != null) {
      throw failure;
    }
    final thrown = listAccountsError;
    if (thrown != null) {
      throw thrown;
    }
    return accounts;
  }

  @override
  Future<int> addImapAccount({
    required ImapDraft draft,
    required String password,
  }) async {
    addImapCalls += 1;
    lastAddDraft = draft;
    lastAddPassword = password;
    final failure = addImapFailure;
    if (failure != null) {
      throw failure;
    }
    return addImapResult;
  }

  @override
  Future<String> startOauth({required String provider}) async {
    startOauthCalls += 1;
    lastOauthProvider = provider;
    final failure = startOauthFailure;
    if (failure != null) {
      throw failure;
    }
    return oauthUrl;
  }

  @override
  Future<String> startReauth({required int accountId}) async {
    reauthCalls += 1;
    lastReauthId = accountId;
    final failure = reauthFailure;
    if (failure != null) {
      throw failure;
    }
    final thrown = reauthThrow;
    if (thrown != null) {
      throw thrown;
    }
    return reauthUrl;
  }

  @override
  Future<int> completeOauthAccount({
    required String displayName,
    required String email,
    String? color,
  }) async {
    completeOauthCalls += 1;
    lastCompleteDisplayName = displayName;
    lastCompleteEmail = email;
    lastCompleteColor = color;
    final failure = completeOauthFailure;
    if (failure != null) {
      throw failure;
    }
    return completeOauthResult;
  }

  @override
  Future<void> updateAccount({
    required int accountId,
    required AccountPatch patch,
  }) async {
    updateCalls += 1;
    lastUpdateId = accountId;
    lastPatch = patch;
    final failure = accountsFailure;
    if (failure != null) {
      throw failure;
    }
  }

  @override
  Future<void> removeAccount({required int accountId}) async {
    removeCalls += 1;
    lastRemoveId = accountId;
    final failure = accountsFailure;
    if (failure != null) {
      throw failure;
    }
  }

  @override
  Future<ConnectionTest> testConnection({
    required ImapDraft draft,
    required String password,
  }) async {
    testConnectionCalls += 1;
    lastTestDraft = draft;
    lastTestPassword = password;
    final failure = testConnectionFailure;
    if (failure != null) {
      throw failure;
    }
    return testConnectionResult;
  }

  @override
  Future<void> abortOauthAccount() async {
    abortCalls += 1;
    final failure = abortOauthFailure;
    if (failure != null) {
      throw failure;
    }
  }

  @override
  Future<rust_search.SearchResult> search({
    required int accountId,
    required String query,
  }) async {
    searchCalls += 1;
    lastSearchAccountId = accountId;
    lastSearchQuery = query;
    final thrown = searchThrow;
    if (thrown != null) {
      throw thrown;
    }
    final failure = searchFailure;
    if (failure != null) {
      throw failure;
    }
    if (searchGates.isNotEmpty) {
      await searchGates.removeAt(0).future;
    } else {
      final gate = searchGate;
      if (gate != null) {
        await gate.future;
      }
    }
    final lateFailure = searchFailureAfterGate;
    if (lateFailure != null) {
      throw lateFailure;
    }
    final lateThrow = searchThrowAfterGate;
    if (lateThrow != null) {
      throw lateThrow;
    }
    return searchResult;
  }
}
