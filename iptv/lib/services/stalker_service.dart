import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:hive/hive.dart';
import 'package:http/http.dart' as http;
import 'iptv_service.dart';

/// عميل بوابات Stalker (MAG middleware) للقنوات المباشرة.
/// المسار: handshake ← get_profile ← get_all_channels، ورابط كل قناة يُطلب عند التشغيل
/// (create_link) لأن الروابط مؤقتة وتنتهي صلاحيتها.
class StalkerClient {
  static const _ua =
      'Mozilla/5.0 (QtEmbedded; U; Linux; C) AppleWebKit/533.3 (KHTML, like Gecko) MAG200 stbapp ver: 2 rev: 250 Safari/533.3';
  static const _timeout = Duration(seconds: 25);

  final String portal, mac, serial, deviceId, deviceId2, login, password;
  String? _endpoint, _token;
  DateTime? _connectedAt;

  StalkerClient._(this.portal, this.mac, this.serial, this.deviceId, this.deviceId2, this.login, this.password);

  factory StalkerClient({
    required String portal,
    required String mac,
    String serial = '',
    String deviceId = '',
    String deviceId2 = '',
    String login = '',
    String password = '',
  }) {
    final m = normalizeMac(mac);
    return StalkerClient._(
      normalPortal(portal),
      m,
      serial.trim().isNotEmpty ? serial.trim() : md5.convert(utf8.encode(m)).toString().toUpperCase().substring(0, 13),
      deviceId.trim().isNotEmpty ? deviceId.trim() : sha256.convert(utf8.encode(m)).toString().toUpperCase(),
      deviceId2.trim().isNotEmpty ? deviceId2.trim() : sha256.convert(utf8.encode('${m}2')).toString().toUpperCase(),
      login.trim(),
      password,
    );
  }

  /// يقبل 00:1A:79:AA:BB:CC أو بدون نقطتين أو بشرطات
  static String normalMac(String raw) => raw.trim().toUpperCase().replaceAll(RegExp(r'[^0-9A-F]'), '');

  static String normalizeMac(String raw) {
    final h = normalMac(raw);
    if (h.length != 12) throw Exception('عنوان MAC غير صحيح (مثال 00:1A:79:AA:BB:CC)');
    return [for (var i = 0; i < 12; i += 2) h.substring(i, i + 2)].join(':');
  }

  static String normalPortal(String input) {
    var u = input.trim();
    if (u.isEmpty) throw Exception('أدخل رابط البوابة');
    if (!u.startsWith('http://') && !u.startsWith('https://')) u = 'http://$u';
    u = u.replaceFirst(RegExp(r'[?#].*$'), '');
    return u.replaceFirst(RegExp(r'/+$'), '');
  }

  /// نقاط الدخول المحتملة للبوابة بحسب الرابط الذي أدخله المستخدم (…/c/ أو …/stalker_portal/c/)
  static List<String> endpoints(String portal) {
    final u = normalPortal(portal);
    if (u.endsWith('/load.php') || u.endsWith('/portal.php')) return [u];
    final base = u.replaceFirst(RegExp(r'/c$'), '');
    if (base.contains('/stalker_portal')) return ['$base/server/load.php'];
    return ['$base/portal.php', '$base/stalker_portal/server/load.php'];
  }

  /// معرّف قصير ثابت للبوابة+MAC (يدخل في رابط القناة stalker://id/…)
  static String idOf(String portal, String mac) =>
      sha1.convert(utf8.encode('${normalPortal(portal)}|${normalMac(mac)}'.toLowerCase())).toString().substring(0, 12);

  String get id => idOf(portal, mac);

  Map<String, String> get _headers => {
        'User-Agent': _ua,
        'X-User-Agent': 'Model: MAG250; Link: WiFi',
        'Accept': '*/*',
        'Cookie': 'mac=${Uri.encodeComponent(mac)}; stb_lang=en; timezone=GMT',
        if (_token != null) 'Authorization': 'Bearer $_token',
      };

  dynamic _decode(String body) {
    final d = jsonDecode(body.replaceFirst('\uFEFF', '').trim());
    return d is Map && d.containsKey('js') ? d['js'] : d;
  }

  Future<dynamic> _call(Map<String, String> q) async {
    final ep = _endpoint;
    if (ep == null) throw Exception('لم يتم الاتصال بالبوابة');
    final base = Uri.parse(ep);
    final uri = base.replace(queryParameters: {...base.queryParameters, ...q, 'JsHttpRequest': '1-xml'});
    final res = await http.get(uri, headers: _headers).timeout(_timeout);
    if (res.statusCode != 200) throw Exception('HTTP ${res.statusCode}');
    return _decode(utf8.decode(res.bodyBytes, allowMalformed: true));
  }

  bool get connected =>
      _token != null && _connectedAt != null && DateTime.now().difference(_connectedAt!) < const Duration(minutes: 20);

  /// تسجيل الدخول للبوابة (handshake). يجرّب نقاط الدخول المحتملة بالترتيب
  Future<void> connect() async {
    Object? last;
    for (final ep in endpoints(portal)) {
      try {
        _endpoint = ep;
        _token = null;
        final js = await _call({'type': 'stb', 'action': 'handshake', 'token': ''});
        final tok = js is Map ? '${js['token'] ?? ''}' : '';
        if (tok.isEmpty) throw Exception('رفضت البوابة الاتصال، تحقق من عنوان MAC');
        _token = tok;
        await _profile();
        _connectedAt = DateTime.now();
        return;
      } catch (e) {
        last = e;
      }
    }
    _endpoint = null;
    _token = null;
    throw last ?? Exception('تعذّر الاتصال بالبوابة');
  }

  Future<void> ensure() async {
    if (!connected) await connect();
  }

  Future<void> _profile() async {
    try {
      await _call({
        'type': 'stb', 'action': 'get_profile', 'hd': '1', 'num_banks': '2', 'sn': serial,
        'stb_type': 'MAG250', 'client_type': 'STB', 'image_version': '218', 'video_out': 'hdmi',
        'device_id': deviceId, 'device_id2': deviceId2, 'signature': '', 'auth_second_step': '1',
        'hw_version': '1.7-BD-00', 'not_valid_token': '0', 'api_signature': '262',
        'ver': 'ImageDescription: 0.2.18-r14-pub-250; PORTAL version: 5.6.1; API Version: JS API version: 328',
      });
    } catch (_) {/* بعض البوابات لا تحتاجه */}
    if (login.isNotEmpty) {
      final r = await _call({
        'type': 'stb', 'action': 'do_auth', 'login': login, 'password': password,
        'device_id': deviceId, 'device_id2': deviceId2,
      });
      if (r == false || '$r' == 'false') throw Exception('بيانات الدخول خاطئة');
    }
  }

  String get _root {
    final u = Uri.parse(_endpoint ?? portal);
    return '${u.scheme}://${u.host}${u.hasPort ? ':${u.port}' : ''}';
  }

  String _logo(String l) {
    l = l.trim();
    if (l.isEmpty) return '';
    if (l.startsWith('http')) return l;
    if (l.startsWith('/')) return '$_root$l';
    final sp = (_endpoint ?? '').contains('/stalker_portal') ? '/stalker_portal' : '';
    return '$_root$sp/misc/logos/320/$l';
  }

  Future<List<dynamic>> _paged() async {
    final out = <dynamic>[];
    for (var p = 1; p <= 200; p++) {
      final js = await _call({
        'type': 'itv', 'action': 'get_ordered_list', 'genre': '*', 'force_ch_link_check': '',
        'fav': '0', 'sortby': 'number', 'hd': '0', 'p': '$p',
      });
      if (js is! Map || js['data'] is! List) break;
      final d = js['data'] as List;
      if (d.isEmpty) break;
      out.addAll(d);
      final total = int.tryParse('${js['total_items']}') ?? 0;
      if (total > 0 && out.length >= total) break;
    }
    return out;
  }

  /// قنوات البوابة. رابط كل قناة: stalker://<id>/<channelId>?cmd=<base64url>
  Future<List<Channel>> channels() async {
    await ensure();
    final genres = <String, String>{};
    try {
      final g = await _call({'type': 'itv', 'action': 'get_genres'});
      if (g is List) {
        for (final e in g) {
          if (e is Map) genres['${e['id']}'] = '${e['title'] ?? e['name'] ?? ''}'.trim();
        }
      }
    } catch (_) {}
    List<dynamic> list = const [];
    try {
      final js = await _call({'type': 'itv', 'action': 'get_all_channels'});
      if (js is Map && js['data'] is List) {
        list = js['data'] as List;
      } else if (js is List) {
        list = js;
      }
    } catch (_) {}
    if (list.isEmpty) list = await _paged();

    final out = <Channel>[];
    final seen = <String>{};
    for (final e in list) {
      if (e is! Map) continue;
      final cmd = '${e['cmd'] ?? ''}'.trim();
      final cid = '${e['id'] ?? ''}'.trim();
      final name = '${e['name'] ?? ''}'.trim();
      if (cmd.isEmpty || cid.isEmpty || name.isEmpty || !seen.add(cid)) continue;
      final genre = genres['${e['tv_genre_id'] ?? ''}'] ?? '';
      final x = '${e['xmltv_id'] ?? ''}'.trim();
      out.add(Channel(
        id: 'st${id}_$cid',
        name: name,
        group: genre.isEmpty ? 'Stalker' : genre,
        logo: _logo('${e['logo'] ?? ''}'),
        url: 'stalker://$id/$cid?cmd=${base64Url.encode(utf8.encode(cmd))}',
        epgId: x.isEmpty ? null : x,
      ));
    }
    if (out.isEmpty) throw Exception('تم الاتصال بالبوابة لكن لم يتم العثور على قنوات');
    return out;
  }

  /// رابط البث الفعلي للقناة (مؤقت)
  Future<String> createLink(String cmd) async {
    await ensure();
    final js = await _call({
      'type': 'itv', 'action': 'create_link', 'cmd': cmd, 'series': '', 'forced_storage': 'undefined',
      'disable_ad': '0', 'download': '0', 'force_ch_link_check': '0',
    });
    final u = urlIn(js is Map ? '${js['cmd'] ?? ''}' : '');
    if (u == null) throw Exception('تعذّر الحصول على رابط البث من البوابة');
    return u;
  }

  /// يستخرج أول رابط http من نص مثل "ffmpeg http://host/..."
  static String? urlIn(String s) {
    final m = RegExp(r'https?://[^\s]+').firstMatch(s);
    return m?.group(0);
  }

  /// رابط مباشر صالح من cmd بدون الحاجة لـ create_link (غير localhost)
  static String? directUrl(String cmd) {
    final u = urlIn(cmd);
    if (u == null || u.contains('localhost') || u.contains('127.0.0.1')) return null;
    return u;
  }
}

/// سجل جلسات البوابات: يحوّل روابط stalker:// إلى روابط بث حقيقية عند التشغيل
class StalkerService {
  static final Map<String, StalkerClient> _clients = {};

  static bool isStalkerUrl(String u) => u.startsWith('stalker://');

  static StalkerClient clientFor(Map p) {
    final c = StalkerClient(
      portal: '${p['host']}',
      mac: '${p['user'] ?? p['mac'] ?? ''}',
      serial: '${p['serial'] ?? ''}',
      deviceId: '${p['device_id'] ?? ''}',
      deviceId2: '${p['device_id2'] ?? ''}',
      login: '${p['login'] ?? ''}',
      password: '${p['password'] ?? ''}',
    );
    // نعيد الجلسة الموجودة إن كانت لنفس البوابة (تحافظ على التوكن)
    return _clients.putIfAbsent(c.id, () => c);
  }

  static Future<List<Channel>> load(Map p) => clientFor(p).channels();

  static Map? _profileById(String pid) {
    final raw = Hive.box('settings').get('profiles', defaultValue: <dynamic>[]);
    if (raw is! List) return null;
    for (final e in raw) {
      if (e is! Map || '${e['type']}' != 'stalker') continue;
      try {
        if (StalkerClient.idOf('${e['host']}', '${e['user'] ?? e['mac'] ?? ''}') == pid) return e;
      } catch (_) {}
    }
    return null;
  }

  /// يرجع الرابط كما هو لغير stalker://، ويحلّه من البوابة لغيره (يعيد الاتصال مرة عند انتهاء الجلسة)
  static Future<String> resolve(String url) async {
    if (!isStalkerUrl(url)) return url;
    final uri = Uri.parse(url);
    final pid = uri.host;
    final b64 = uri.queryParameters['cmd'] ?? '';
    final cmd = utf8.decode(base64Url.decode(base64Url.normalize(b64)));
    var client = _clients[pid];
    if (client == null) {
      final p = _profileById(pid);
      if (p == null) throw Exception('البوابة المحفوظة لهذه القناة لم تعد موجودة');
      client = clientFor(p);
    }
    try {
      return await client.createLink(cmd);
    } catch (_) {}
    try {
      await client.connect();
      return await client.createLink(cmd);
    } catch (_) {}
    final d = StalkerClient.directUrl(cmd);
    if (d != null) return d;
    throw Exception('تعذّر الحصول على رابط البث من البوابة');
  }
}

/// يستعمله المشغّل قبل الفتح: روابط stalker:// تُحلّ، وغيرها تمر كما هي
Future<String> resolveStreamUrl(String url) => StalkerService.resolve(url);
