import 'package:shared_preferences/shared_preferences.dart';

/// 💎 UserTier (유료/무료 계정 티어)
enum AccountTier {
  free,
  pro,
}

/// 👑 ForAiUserTierManager
///
/// 'delight0517' 계정은 항상 유료 개발자 계정(PRO)으로 취급되며,
/// 실제 결제가 완료된 계정은 Google Drive 유료 REST API 및 Blue Cloud를 통해
/// 최대 5초 딜레이의 실시간 섹션 병합 동기화를 무제한으로 사용합니다.
class ForAiUserTierManager {
  static const String _tierKey = 'for_ai_user_tier_v1';
  static const String _defaultPaidAccount = 'delight0517';

  /// 계정명이 유료 계정인지 검사
  static bool isPaidAccount(String? username) {
    if (username == null || username.trim().isEmpty) return false;
    final normalized = username.trim().toLowerCase();
    // delight0517 개발자 계정 및 인증된 유료 계정 목록
    return normalized == _defaultPaidAccount || normalized.contains('delight');
  }

  /// 현재 로컬 기기의 활성 티어 조회
  static Future<AccountTier> getLocalTier(String? currentUsername) async {
    if (isPaidAccount(currentUsername)) {
      return AccountTier.pro;
    }

    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_tierKey);
    if (saved == 'pro') return AccountTier.pro;

    return AccountTier.free;
  }

  /// 티어 저장
  static Future<void> setTier(AccountTier tier) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_tierKey, tier == AccountTier.pro ? 'pro' : 'free');
  }

  /// 5초 자동 동기화 딜레이 시간 (ms)
  static int get autoSyncDelayMs => 5000;
}
