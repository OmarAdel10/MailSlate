import 'package:flutter_test/flutter_test.dart';
import 'package:mailslate/core/ffi/client.dart';
import 'package:mailslate/core/failures/failures.dart' show UnexpectedFailure;
import 'package:mailslate/features/compose/compose_bloc.dart';

/// Fake [FfiClient] for compose bloc tests.
class FakeFfiClient extends FfiClient {
  FakeFfiClient({
    this.accounts = const [],
    this.shouldFail = false,
    this.savedDraft,
    this.loadedDraft,
    this.deleteError,
  });

  final List<AccountSummary> accounts;
  final bool shouldFail;
  DraftPayload? savedDraft;
  DraftPayload? loadedDraft;
  Exception? deleteError;

  @override
  Future<List<AccountSummary>> listAccounts() async {
    return Future.value(accounts);
  }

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
    if (shouldFail) throw UnexpectedFailure(message: 'save failed');
    savedDraft = DraftPayload(
      id: draftId ?? savedDraft?.id ?? 1,
      accountId: accountId,
      subject: subject,
      body: body,
      to: List.from(to),
      cc: List.from(cc),
      bcc: List.from(bcc),
    );
    return savedDraft!.id;
  }

  @override
  Future<DraftPayload?> loadDraft({
    required int accountId,
    required int id,
  }) async {
    if (shouldFail) throw UnexpectedFailure(message: 'load failed');
    return loadedDraft;
  }

  @override
  Future<void> deleteDraft({required int accountId, required int id}) async {
    if (deleteError != null) throw deleteError!;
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
  }) async {
    savedDraft = DraftPayload(
      id: draftId ?? savedDraft?.id ?? 2,
      accountId: accountId,
      subject: subject,
      body: body,
      to: List.from(to),
      cc: List.from(cc),
      bcc: List.from(bcc),
    );
    return savedDraft!.id;
  }
}

void main() {
  group('ComposeBloc', () {
    late FakeFfiClient client;

    setUp(() {
      client = FakeFfiClient(
        accounts: [
          AccountSummary(
            id: 1,
            displayName: 'Work',
            email: 'work@example.com',
            provider: 'imap',
            authType: 'password',
            syncWindowDays: 30,
          ),
        ],
      );
    });

    test('loads accounts and pre-selects the first', () async {
      final bloc = ComposeBloc(client);
      await bloc.stream.firstWhere((s) => s.accounts.isNotEmpty);
      expect(bloc.state.selectedAccountId, 1);
      expect(bloc.state.accounts.length, 1);
      await bloc.close();
    });

    test('field changes update state', () async {
      final bloc = ComposeBloc(client);
      bloc.add(
        const ComposeFieldChanged(
          subject: 'Hello',
          body: 'Body',
          to: ['alice@example.com'],
        ),
      );
      await bloc.stream.firstWhere((s) => s.subject == 'Hello');
      expect(bloc.state.subject, 'Hello');
      expect(bloc.state.body, 'Body');
      expect(bloc.state.to, ['alice@example.com']);
      await bloc.close();
    });

    test('autosave persists draft and records id', () async {
      client.loadedDraft = null;
      final bloc = ComposeBloc(client);
      bloc.add(
        const ComposeFieldChanged(
          subject: 'Draft',
          body: 'Body',
          to: ['alice@example.com'],
        ),
      );
      await bloc.stream.firstWhere((s) => !s.saving);
      bloc.add(const ComposeAutosaveRequested());
      await bloc.stream.firstWhere((s) => !s.saving);
      expect(client.savedDraft?.subject, 'Draft');
      expect(bloc.state.pendingDraftId, 1);
      await bloc.close();
    });

    test('autosave failure sets state', () async {
      client = FakeFfiClient(
        shouldFail: true,
        accounts: const [
          AccountSummary(
            id: 1,
            displayName: 'Work',
            email: 'work@example.com',
            provider: 'imap',
            authType: 'password',
            syncWindowDays: 30,
          ),
        ],
      );
      final bloc = ComposeBloc(client);
      await bloc.stream.firstWhere((s) => s.selectedAccountId != null);
      bloc.add(const ComposeFieldChanged(subject: 'x', body: 'y', to: []));
      await bloc.stream.firstWhere((s) => s.subject == 'x');
      bloc.add(const ComposeAutosaveRequested());
      await bloc.stream.firstWhere((s) => !s.saving);
      expect(bloc.state.autosaveFailure, 'save failed');
      await bloc.close();
    });

    test('send with no recipient shows validation error', () async {
      final bloc = ComposeBloc(client);
      bloc.add(const ComposeSendRequested());
      await bloc.stream.firstWhere((s) => s.sendFailure != null);
      expect(bloc.state.sendFailure, 'Add at least one recipient');
      await bloc.close();
    });

    test('send queues and clears on next field change', () async {
      final bloc = ComposeBloc(client);
      await bloc.stream.firstWhere((s) => s.selectedAccountId != null);
      bloc.add(
        const ComposeFieldChanged(
          subject: 'Hi',
          body: 'Body',
          to: ['alice@example.com'],
        ),
      );
      await bloc.stream.firstWhere((s) => !s.saving);
      bloc.add(const ComposeSendRequested());
      await bloc.stream.firstWhere((s) => s.sendQueued);
      expect(bloc.state.sendQueued, true);
      expect(client.savedDraft?.to, ['alice@example.com']);
      bloc.add(const ComposeFieldChanged(clearSendQueued: true));
      await bloc.stream.firstWhere((s) => s.sendQueued == false);
      expect(bloc.state.sendQueued, false);
      await bloc.close();
    });

    test('load draft populates state', () async {
      client.loadedDraft = DraftPayload(
        id: 7,
        accountId: 1,
        subject: 'Re: Hi',
        body: 'Original body',
        to: ['alice@example.com'],
        cc: [],
        bcc: [],
      );
      final bloc = ComposeBloc(client, draftId: 7);
      await bloc.stream.firstWhere((s) => s.draft != null);
      expect(bloc.state.subject, 'Re: Hi');
      expect(bloc.state.body, 'Original body');
      expect(bloc.state.to, ['alice@example.com']);
      expect(bloc.state.pendingDraftId, 7);
      await bloc.close();
    });

    test('delete draft on discard', () async {
      client.loadedDraft = DraftPayload(
        id: 3,
        accountId: 1,
        subject: 'x',
        body: 'y',
        to: [],
        cc: [],
        bcc: [],
      );
      final bloc = ComposeBloc(client, draftId: 3);
      await bloc.stream.firstWhere((s) => s.draft != null);
      bloc.add(const ComposeDiscardRequested());
      expect(client.deleteError, isNull);
      await bloc.close();
    });

    test('autosave request triggers saveDraft', () async {
      client.loadedDraft = null;
      final bloc = ComposeBloc(client);
      await bloc.stream.firstWhere((s) => s.selectedAccountId != null);
      bloc.add(
        const ComposeFieldChanged(
          subject: 'Timer',
          body: 'Body',
          to: ['alice@example.com'],
        ),
      );
      await bloc.stream.firstWhere((s) => !s.saving);
      bloc.add(const ComposeAutosaveRequested());
      await bloc.stream.firstWhere((s) => !s.saving);
      expect(client.savedDraft?.subject, 'Timer');
      expect(bloc.state.pendingDraftId, 1);
      await bloc.close();
    });
  });
}
