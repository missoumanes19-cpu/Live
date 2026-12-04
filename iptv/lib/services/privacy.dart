import 'package:hive/hive.dart';
import '../state/app_settings.dart' show t;
import 'player_diagnostics.dart' show maskUrl;

/// يستبدل أي رابط http(s) داخل نص (رسائل الأخطاء مثلاً) برمز مخفي
String stripUrls(String s) => s.replaceAll(RegExp(r'https?://[^\s,)\]]+'), '•••');

/// هل المصدر الحالي هو السيرفر الأونلاين (GitHub)؟ هذا المصدر لا تُعرض أي بيانات منه في التطبيق
bool get hideServerInfo {
  try {
    return Hive.box('settings').get('server_type') == 'github';
  } catch (_) {
    return false;
  }
}

/// الرابط كما يُعرض في «معلومات البث»: مخفي بالكامل لسيرفر GitHub، وبدون بيانات دخول لغيره
String shownUrl(String url) => hideServerInfo ? '••• (${t('مخفي')})' : maskUrl(url);

/// نص الخطأ التقني كما يُعرض في شاشة الخطأ: null (لا يُعرض) لسيرفر GitHub
String? shownRaw(String raw) => hideServerInfo || raw.isEmpty ? null : stripUrls(raw);
