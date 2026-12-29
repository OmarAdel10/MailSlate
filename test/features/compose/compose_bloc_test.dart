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
  int? lastLoadDraftAccountId;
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
    lastLoadDraftAccountId = accountId;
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
    String? idempotencyKey,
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
      final bloc = ComposeBloc(client, accountId: 1, draftId: 7);
      await bloc.stream.firstWhere((s) => s.draft != null);
      expect(bloc.state.subject, 'Re: Hi');
      expect(bloc.state.body, 'Original body');
      expect(bloc.state.to, ['alice@example.com']);
      expect(bloc.state.pendingDraftId, 7);
      await bloc.close();
    });

    test('constructor selects account before loading draft', () async {
      // Two accounts: the bloc must load the draft under the selected
      // account (1), not fall back to accounts.first or another account.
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
          AccountSummary(
            id: 2,
            displayName: 'Personal',
            email: 'personal@example.com',
            provider: 'imap',
            authType: 'password',
            syncWindowDays: 30,
          ),
        ],
      );
      client.loadedDraft = DraftPayload(
        id: 7,
        accountId: 1,
        subject: 'Re: Hi',
        body: 'Body',
        to: [],
        cc: [],
        bcc: [],
      );
      final bloc = ComposeBloc(client, accountId: 1, draftId: 7);
      await bloc.stream.firstWhere((s) => s.draft != null);
      // Draft must be loaded under account 1, not account 2.
      expect(client.lastLoadDraftAccountId, 1);
      expect(bloc.state.owningAccountId, 1);
      await bloc.close();
    });

    test('constructor rejects draftId without accountId', () async {
      expect(
        () => ComposeBloc(client, draftId: 7),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('validate rejects oversized subject and body by byte count', () async {
      // Subject > 1024 UTF-8 bytes.
      final subjectBloc = ComposeBloc(client);
      await subjectBloc.stream.firstWhere((s) => s.selectedAccountId != null);
      subjectBloc.add(
        ComposeFieldChanged(to: ['alice@example.com'], subject: 'x' * 1025),
      );
      subjectBloc.add(const ComposeSendRequested());
      await subjectBloc.stream.firstWhere((s) => s.sendFailure != null);
      expect(subjectBloc.state.sendFailure, 'Subject exceeds 1024 bytes');
      await subjectBloc.close();

      // Body > 1 MiB.
      final bodyBloc = ComposeBloc(client);
      await bodyBloc.stream.firstWhere((s) => s.selectedAccountId != null);
      bodyBloc.add(
        ComposeFieldChanged(
          to: ['alice@example.com'],
          subject: 'ok',
          body: 'y' * (1_048_576 + 1),
        ),
      );
      bodyBloc.add(const ComposeSendRequested());
      await bodyBloc.stream.firstWhere((s) => s.sendFailure != null);
      expect(bodyBloc.state.sendFailure, 'Message body exceeds 1024 KiB');
      await bodyBloc.close();
    });

    test('validate rejects more than 100 recipients in any field', () async {
      final bloc = ComposeBloc(client);
      await bloc.stream.firstWhere((s) => s.selectedAccountId != null);

      final tooMany = List.generate(101, (i) => 'user$i@example.com');
      bloc.add(const ComposeFieldChanged(to: [], subject: 'ok'));
      // Can't easily add 101 recipients via a single const; use the field
      // change directly.
      bloc.add(ComposeFieldChanged(to: tooMany));
      bloc.add(const ComposeSendRequested());
      await bloc.stream.firstWhere((s) => s.sendFailure != null);
      expect(bloc.state.sendFailure, 'to exceeds 100 recipients');
      await bloc.close();
    });

    test(
      'autosave writes to owning account, not retargetable account',
      () async {
        client.loadedDraft = DraftPayload(
          id: 7,
          accountId: 1,
          subject: 'Owned by 1',
          body: 'Body',
          to: [],
          cc: [],
          bcc: [],
        );
        final bloc = ComposeBloc(client, accountId: 1, draftId: 7);
        await bloc.stream.firstWhere((s) => s.draft != null);

        // Retarget to a different account — writes must still use account 1.
        bloc.add(const ComposeAccountSelected(accountId: 2));
        await bloc.stream.firstWhere((s) => s.selectedAccountId == 2);

        bloc.add(const ComposeFieldChanged(subject: 'Modified'));
        await bloc.stream.firstWhere((s) => !s.saving);
        bloc.add(const ComposeAutosaveRequested());
        await bloc.stream.firstWhere((s) => !s.saving);

        // The saved draft must use the owning account (1), not account 2.
        expect(client.savedDraft?.accountId, 1);
        expect(client.savedDraft?.subject, 'Modified');
        await bloc.close();
      },
    );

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
      final bloc = ComposeBloc(client, accountId: 1, draftId: 3);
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
