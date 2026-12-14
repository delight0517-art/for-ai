/// Returns an account-scoped preference key while preserving the legacy key
/// for local drafts that have not been associated with a Blue Cloud account.
String forAiAccountStorageKey(String base, String? cloudUserId) {
  if (cloudUserId == null || cloudUserId.isEmpty) return base;
  return '${base}_$cloudUserId';
}
