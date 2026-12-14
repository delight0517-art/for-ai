import 'package:flutter_test/flutter_test.dart';
import 'package:memo_squares/data/for_ai_account_storage.dart';

void main() {
  test('keeps unauthenticated local drafts on the legacy key', () {
    expect(
      forAiAccountStorageKey('for_ai_request_draft_v1', null),
      'for_ai_request_draft_v1',
    );
    expect(
      forAiAccountStorageKey('for_ai_request_draft_v1', ''),
      'for_ai_request_draft_v1',
    );
  });

  test('isolates and deterministically reuses each Blue Cloud account key', () {
    const base = 'for_ai_feedback_outbox_v1';
    expect(
      forAiAccountStorageKey(base, 'cloud-user-a'),
      'for_ai_feedback_outbox_v1_cloud-user-a',
    );
    expect(
      forAiAccountStorageKey(base, 'cloud-user-b'),
      'for_ai_feedback_outbox_v1_cloud-user-b',
    );
    expect(
      forAiAccountStorageKey(base, 'cloud-user-a'),
      forAiAccountStorageKey(base, 'cloud-user-a'),
    );
  });
}
