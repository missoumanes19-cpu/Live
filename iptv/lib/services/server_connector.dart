import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:hive/hive.dart';
import 'package:http/http.dart' as http;
import '../config.dart';
import 'iptv_service.dart';
import 'stalker_service.dart';

class GhServer {
  final String name;
  final String? host, user, pass, m3u;
  GhServer(this.name, {this.host, this.user, this.pass, this.m3u});
}

class GithubConfig {
  final String fingerprint, name, message, minVersion, updateUrl, epgUrl, latestVersion;
  final bool maintenance;
  final List<GhServer> servers;
  GithubConfig(this.fingerprint, this.name, this.servers, {this.message = '',
    this.minVersion = '', this.latestVersion = '', this.updateUrl = '', this.epgUrl = '', this.maintenance = false});
}

class ServerConnector {
  final IptvService svc;
  ServerConnector(this.svc);
  Box get _s => Hive.box('settings');
  GithubConfig? lastConfig;

  /// الرابط المحفوظ يدوياً أولاً، ثم الرابط المحقون وقت البناء
  String get configUrl {
    final saved = (_s.get('github_config_url', defaultValue: '') as String).trim();
    return saved.isNotEmpty ? saved : AppConfig.githubConfigUrl;
  }

  static String normalHost(String value) {
    var v = value.trim();
    if (v.isEmpty) throw Exception('أدخل عنوان السيرفر');
    if (!v.startsWith('http://') && !v.startsWith('https://')) v = 'http://$v';
    return v.endsWith('/') ? v.substring(0, v.length - 1) : v;
  }

  static String hashOf(String s) => sha1.convert(utf8.encode(s)).toString();

  /// true إذا كان a أقدم من b (مثال 1.0.0 < 1.1.0)
  static bool versionLess(String a, String b) {
    List<int> p(String v) => v.split('.').map((e) => int.tryParse(e.replaceAll(RegExp(r'\D'), '')) ?? 0).toList();
    final x = p(a), y = p(b);
    for (var i = 0; i < 4; i++) {
      final xi = i < x.length ? x[i] : 0, yi = i < y.length ? y[i] : 0;
      if (xi != yi) return xi < yi;
    }
    return false;
  }

  // ---------- السيرفرات المحفوظة ----------
  List<Map<String, dynamic>> get profiles =>
      (_s.get('profiles', defaultValue: <dynamic>[]) as List)
          .map((e) => Map<String, dynamic>.from(e as Map)).toList();

  String _key(Map p) => '${p['type']}|${p['host'] ?? p['url']}|${p['user'] ?? ''}';
  String keyOf(Map p) => _key(p);

  static const maxProfiles = 200;

  /// يحفظ السيرفر في القائمة. عند إعادة حفظ نفس السيرفر نُبقي اسمه المخصص إلا إذا أُعطي اسم جديد صراحةً
  Future<void> saveProfile(Map<String, dynamic> p, {bool explicitName = false}) async {
    final list = profiles;
    final i = list.indexWhere((e) => _key(e) == _key(p));
    if (i >= 0) {
      if (!explicitName) p['name'] = list[i]['name'] ?? p['name'];
      list.removeAt(i);
    }
    list.insert(0, p);
    await _s.put('profiles', list.take(maxProfiles).toList());
  }

  /// مفاتيح السيرفرات النشطة حالياً (واحد، أو عدة سيرفرات عند الدمج)
  List<String> get activeKeys =>
      (_s.get('active_keys', defaultValue: <dynamic>[]) as List).map((e) => '$e').toList();
  Future<void> _setActive(List<String> keys) => _s.put('active_keys', keys);

  Future<void> renameProfile(int i, String name) async {
    final list = profiles;
    if (i < 0 || i >= list.length || name.trim().isEmpty) return;
    list[i]['name'] = name.trim();
    await _s.put('profiles', list);
  }

  /// هل هذا السيرفر هو المتصل حالياً؟
  bool isActiveProfile(Map p) {
    if (activeKeys.isNotEmpty) return activeKeys.contains(_key(p));
    final type = _s.get('server_type') as String?;
    if (p['type'] == 'xtream') {
      return type == 'xtream' && _s.get('xt_host') == normalHost('${p['host']}') && _s.get('xt_user') == '${p['user']}';
    }
    return false;
  }

  Future<void> deleteProfile(int i) async {
    final list = profiles;
    if (i < 0 || i >= list.length) return;
    final removed = list.removeAt(i);
    if (removed['type'] == 'm3u_file') await Hive.box('cache').delete(_fileKey(removed));
    await _s.put('profiles', list);
  }

  Future<List<Channel>> connectProfile(Map p) async {
    if (p['type'] == 'xtream') {
      return xtream('${p['host']}', '${p['user']}', '${p['pass'] ?? ''}', name: '${p['name']}');
    }
    if (p['type'] == 'stalker') return _connectStalker(Map<String, dynamic>.from(p));
    if (p['type'] == 'm3u_file') {
      final ch = fileProfileChannels(p);
      await Hive.box('cache').put('file_channels', ch.map((c) => c.toMap()).toList());
      await _s.put('server_type', 'm3u_file');
      await _s.put('last_server_name', '${p['name']}');
      await _setActive([_key(p)]);
      await saveProfile(Map<String, dynamic>.from(p));
      return ch;
    }
    return m3uUrl('${p['url']}', name: '${p['name']}');
  }

  // ---------- ملفات M3U المحفوظة ----------
  String _fileKey(Map p) => 'm3ufile_${'${p['url']}'.replaceFirst('file:', '')}';

  List<Channel> fileProfileChannels(Map p) {
    final raw = Hive.box('cache').get(_fileKey(p));
    if (raw is! List || raw.isEmpty) throw Exception('ملف M3U لم يعد محفوظاً، اختر الملف من جديد');
    return raw.map((e) => Channel.fromMap(Map.from(e as Map))).toList();
  }

  int fileProfileCount(Map p) {
    final raw = Hive.box('cache').get(_fileKey(p));
    return raw is List ? raw.length : 0;
  }

  /// يخزّن محتوى ملف M3U كسيرفر محفوظ (يمكن إضافة عدد غير محدود من الملفات)
  Future<(Map<String, dynamic>, List<Channel>)> _storeFile(String content, String name) async {
    final ch = svc.parseM3u(content);
    if (ch.isEmpty) throw Exception('لم يتم العثور على قنوات في الملف');
    final id = hashOf(content).substring(0, 12);
    final profile = <String, dynamic>{
      'type': 'm3u_file', 'name': name.trim().isEmpty ? 'M3U' : name.trim(), 'url': 'file:$id'};
    await Hive.box('cache').put(_fileKey(profile), ch.map((c) => c.toMap()).toList());
    await saveProfile(profile, explicitName: name.trim().isNotEmpty);
    return (profile, ch);
  }

  /// حفظ ملف M3U في القائمة دون تشغيله
  Future<int> addM3uFileProfile(String content, String name) async => (await _storeFile(content, name)).$2.length;

  Future<List<Channel>> _loadProfile(Map p) async {
    switch ('${p['type']}') {
      case 'xtream':
        return svc.streams(normalHost('${p['host']}'), '${p['user']}', '${p['pass'] ?? ''}', 'live', force: true);
      case 'm3u_file':
        return fileProfileChannels(p);
      case 'stalker':
        return StalkerService.load(p);
      default:
        return svc.loadM3u('${p['url']}', force: true);
    }
  }

  /// يدمج قنوات عدة سيرفرات في قائمة واحدة (الأفلام والمسلسلات غير متاحة في هذا الوضع)
  Future<List<Channel>> connectMany(List<Map> ps) async {
    if (ps.length < 2) throw Exception('اختر سيرفرين على الأقل');
    final results = await Future.wait(ps.map((p) async {
      try {
        return await _loadProfile(p);
      } catch (_) {
        return <Channel>[];
      }
    }));
    final out = <Channel>[];
    final seen = <String>{};
    final keys = <String>[];
    for (var i = 0; i < ps.length; i++) {
      if (results[i].isEmpty) continue;
      keys.add(_key(ps[i]));
      final tag = hashOf(_key(ps[i])).substring(0, 4); // يمنع تصادم المعرّفات بين السيرفرات
      for (final c in results[i]) {
        if (!seen.add(c.url)) continue;
        out.add(Channel(id: '$tag:${c.id}', name: c.name, group: c.group, logo: c.logo, url: c.url, epgId: c.epgId));
      }
    }
    if (out.isEmpty) throw Exception('لم يتم العثور على قنوات في السيرفرات المختارة');
    for (final k in ['xt_host', 'xt_user', 'xt_pass', 'epg_url']) {
      await _s.delete(k);
    }
    await _s.put('server_type', 'multi');
    await _s.put('multi_keys', keys);
    await _setActive(keys);
    await _s.put('last_server_name', '${keys.length} سيرفرات');
    return out;
  }

  Future<List<Channel>> restoreMulti() async {
    final keys = (_s.get('multi_keys', defaultValue: <dynamic>[]) as List).map((e) => '$e').toSet();
    final ps = profiles.where((p) => keys.contains(_key(p))).toList();
    if (ps.isEmpty) throw Exception('السيرفرات المحفوظة لم تعد موجودة');
    return ps.length == 1 ? connectProfile(ps.first) : connectMany(ps);
  }

  /// يتحقق من بيانات Xtream ويحفظها في القائمة دون تشغيلها (لإضافة عدة سيرفرات بسرعة)
  Future<void> addXtreamProfile(String name, String host, String user, String pass) async {
    final h = normalHost(host);
    if (user.trim().isEmpty) throw Exception('أدخل اسم المستخدم');
    final d = await svc.accountInfo(h, user.trim(), pass);
    final u = d['user_info'];
    if (u is Map && '${u['auth']}' != '1') throw Exception('بيانات الدخول خاطئة أو انتهى الاشتراك');
    await saveProfile(<String, dynamic>{'type': 'xtream', 'name': name.trim().isEmpty ? h.replaceFirst(RegExp(r'^https?://'), '') : name.trim(),
      'host': h, 'user': user.trim(), 'pass': pass}, explicitName: name.trim().isNotEmpty);
  }

  /// يتحقق من رابط M3U ويحفظه في القائمة دون تشغيله
  Future<int> addM3uProfile(String name, String url) async {
    if (url.trim().isEmpty) throw Exception('أدخل رابط M3U');
    final ch = await svc.loadM3u(url.trim(), force: true);
    if (ch.isEmpty) throw Exception('لم يتم العثور على قنوات في القائمة');
    await saveProfile(<String, dynamic>{'type': 'm3u', 'name': name.trim().isEmpty ? _m3uDefaultName(url) : name.trim(), 'url': url.trim()},
        explicitName: name.trim().isNotEmpty);
    return ch.length;
  }

  static String _m3uDefaultName(String url) {
    final h = Uri.tryParse(url.trim())?.host ?? '';
    return h.isEmpty ? 'M3U' : 'M3U • $h';
  }

  // ---------- Xtream ----------
  Future<List<Channel>> xtream(String host, String user, String pass, {String? name}) async {
    final h = normalHost(host);
    if (user.trim().isEmpty) throw Exception('أدخل اسم المستخدم');
    final ch = await svc.streams(h, user.trim(), pass, 'live', force: true);
    if (ch.isEmpty) throw Exception('تم الاتصال لكن لم يتم العثور على قنوات');
    await _s.put('xt_host', h);
    await _s.put('xt_user', user.trim());
    await _s.put('xt_pass', pass);
    await _s.put('server_type', 'xtream');
    await _s.put('last_server_name', (name ?? '').trim().isNotEmpty ? name!.trim() : 'Xtream');
    await _s.delete('epg_url');
    final given = (name ?? '').trim();
    final profile = <String, dynamic>{'type': 'xtream', 'name': given.isNotEmpty ? given : h.replaceFirst(RegExp(r'^https?://'), ''),
      'host': h, 'user': user.trim(), 'pass': pass};
    await saveProfile(profile, explicitName: given.isNotEmpty);
    await _setActive([_key(profile)]);
    return ch;
  }

  // ---------- Stalker ----------
  static Map<String, dynamic> stalkerProfile({
    required String name, required String portal, required String mac,
    String serial = '', String deviceId = '', String deviceId2 = '', String login = '', String password = '',
  }) {
    final p = StalkerClient.normalPortal(portal);
    final m = StalkerClient.normalizeMac(mac);
    final given = name.trim();
    return <String, dynamic>{
      'type': 'stalker',
      'name': given.isNotEmpty ? given : 'Stalker • ${Uri.tryParse(p)?.host ?? p}',
      'host': p, 'user': m, // نفس مفتاح الحفظ: النوع|الرابط|MAC
      if (serial.trim().isNotEmpty) 'serial': serial.trim(),
      if (deviceId.trim().isNotEmpty) 'device_id': deviceId.trim(),
      if (deviceId2.trim().isNotEmpty) 'device_id2': deviceId2.trim(),
      if (login.trim().isNotEmpty) 'login': login.trim(),
      if (login.trim().isNotEmpty) 'password': password,
    };
  }

  Future<List<Channel>> _activateStalker(Map<String, dynamic> profile, {bool explicitName = false}) async {
    final ch = await StalkerService.load(profile);
    await Hive.box('cache').put('stalker_channels', ch.map((c) => c.toMap()).toList());
    await _s.put('server_type', 'stalker');
    await _s.put('last_server_name', '${profile['name']}');
    await _s.delete('epg_url');
    await saveProfile(profile, explicitName: explicitName);
    await _setActive([_key(profile)]);
    return ch;
  }

  Future<List<Channel>> _connectStalker(Map<String, dynamic> profile) => _activateStalker(profile);

  /// اتصال وتشغيل بوابة Stalker جديدة
  Future<List<Channel>> stalker(String portal, String mac, {String name = '', String serial = '',
      String deviceId = '', String deviceId2 = '', String login = '', String password = ''}) {
    final profile = stalkerProfile(name: name, portal: portal, mac: mac, serial: serial,
        deviceId: deviceId, deviceId2: deviceId2, login: login, password: password);
    return _activateStalker(profile, explicitName: name.trim().isNotEmpty);
  }

  /// يتحقق من البوابة ويحفظها في القائمة دون تشغيلها
  Future<int> addStalkerProfile(String portal, String mac, {String name = '', String serial = '',
      String deviceId = '', String deviceId2 = '', String login = '', String password = ''}) async {
    final profile = stalkerProfile(name: name, portal: portal, mac: mac, serial: serial,
        deviceId: deviceId, deviceId2: deviceId2, login: login, password: password);
    final ch = await StalkerService.load(profile);
    await saveProfile(profile, explicitName: name.trim().isNotEmpty);
    return ch.length;
  }

  List<Channel> savedStalkerChannels() {
    final raw = Hive.box('cache').get('stalker_channels');
    if (raw is! List) return [];
    return raw.map((e) => Channel.fromMap(Map.from(e as Map))).toList();
  }

  /// استعادة بوابة Stalker النشطة عند فتح التطبيق؛ بدون إنترنت تُستعمل آخر قائمة محفوظة
  Future<List<Channel>> restoreStalker() async {
    final keys = activeKeys.toSet();
    final p = profiles.where((e) => e['type'] == 'stalker' && (keys.isEmpty || keys.contains(_key(e)))).toList();
    if (p.isEmpty) return savedStalkerChannels();
    try {
      final ch = await StalkerService.load(p.first);
      await Hive.box('cache').put('stalker_channels', ch.map((c) => c.toMap()).toList());
      return ch;
    } catch (_) {
      final cached = savedStalkerChannels();
      if (cached.isNotEmpty) return cached;
      rethrow;
    }
  }

  // ---------- M3U ----------
  Future<List<Channel>> m3uUrl(String url, {String? name}) async {
    if (url.trim().isEmpty) throw Exception('أدخل رابط M3U');
    final ch = await svc.loadM3u(url.trim(), force: true);
    if (ch.isEmpty) throw Exception('لم يتم العثور على قنوات في القائمة');
    await _s.put('m3u_url', url.trim());
    await _s.put('server_type', 'm3u_url');
    final given = (name ?? '').trim();
    final profile = <String, dynamic>{'type': 'm3u', 'name': given.isNotEmpty ? given : _m3uDefaultName(url), 'url': url.trim()};
    await _s.put('last_server_name', profile['name']);
    await saveProfile(profile, explicitName: given.isNotEmpty);
    await _setActive([_key(profile)]);
    return ch;
  }

  Future<List<Channel>> m3uText(String content, {String name = ''}) async {
    final (profile, ch) = await _storeFile(content, name);
    await Hive.box('cache').put('file_channels', ch.map((c) => c.toMap()).toList());
    await _s.put('server_type', 'm3u_file');
    await _s.put('last_server_name', profile['name']);
    await _setActive([_key(profile)]);
    return ch;
  }

  List<Channel> savedFileChannels() {
    final raw = Hive.box('cache').get('file_channels');
    if (raw is! List) return [];
    return raw.map((e) => Channel.fromMap(Map.from(e as Map))).toList();
  }

  /// قطع الاتصال: يوقف التحديث التلقائي ويمسح بيانات السيرفر الحالي
  Future<void> disconnect() async {
    await _s.put('server_type', 'none');
    for (final k in ['xt_host', 'xt_user', 'xt_pass', 'github_fp', 'github_last_sync',
        'github_server_names', 'github_server_index', 'last_server_name', 'epg_url', 'active_keys', 'multi_keys']) {
      await _s.delete(k);
    }
    lastConfig = null;
  }

  // ---------- GitHub (تحديث تلقائي) ----------
  /// يقبل رابط raw أو رابط github.com العادي (blob) أو رابط المستودع فقط،
  /// ويولّد روابط بديلة (main/master + jsDelivr) في حال فشل الرابط الأول
  static List<String> configCandidates(String input) {
    final u = input.trim();
    String? user, repo, branch, path;
    final g = RegExp(r'^https?://github\.com/([^/]+)/([^/?#]+?)(?:\.git)?(?:/(?:blob|raw)/([^/]+)/([^?#]+))?/?(?:[?#].*)?$').firstMatch(u);
    if (g != null) {
      user = g[1]; repo = g[2]; branch = g[3]; path = g[4];
    } else {
      final r = RegExp(r'^https?://raw\.githubusercontent\.com/([^/]+)/([^/]+)/([^/?#]+)/([^?#]+)').firstMatch(u);
      if (r != null) { user = r[1]; repo = r[2]; branch = r[3]; path = r[4]; }
    }
    if (user == null) return [u];
    final file = path ?? 'xtream_config.json';
    final branches = <String>{if (branch != null) branch, 'main', 'master'}.toList();
    return [
      for (final b in branches) 'https://raw.githubusercontent.com/$user/$repo/$b/$file',
      for (final b in branches) 'https://cdn.jsdelivr.net/gh/$user/$repo@$b/$file',
    ];
  }

  Future<GithubConfig> fetchConfig(String url) async {
    String? body;
    for (final candidate in configCandidates(url)) {
      try {
        final base = Uri.parse(candidate);
        final uri = base.replace(queryParameters: {
          ...base.queryParameters,
          't': '${DateTime.now().millisecondsSinceEpoch}', // كسر كاش CDN
        });
        final res = await http.get(uri, headers: {...kHttpHeaders, 'Cache-Control': 'no-cache'})
            .timeout(const Duration(seconds: 25));
        if (res.statusCode == 200) { body = utf8.decode(res.bodyBytes); break; }
      } catch (_) {/* جرّب الرابط البديل */}
    }
    if (body == null) {
      throw Exception('ملف الإعدادات غير موجود على الرابط — تأكد أن المستودع عام (Public) وأن xtream_config.json '
          'في المجلد الرئيسي، أو الصق رابط الملف الصحيح في الخانة أعلاه');
    }
    final d = jsonDecode(body);
    if (d is! Map) throw Exception('تنسيق JSON غير صحيح');
    if (d['status']?.toString().toLowerCase() != 'active') {
      throw Exception('الإعدادات غير مفعّلة (status ليس active)');
    }
    final servers = <GhServer>[];
    final list = d['xtream_servers'];
    if (list is List) {
      for (final s in list) {
        if (s is! Map) continue;
        final n = s['server_name']?.toString() ?? 'Server ${servers.length + 1}';
        if ('${s['host'] ?? ''}'.isNotEmpty && '${s['username'] ?? ''}'.isNotEmpty) {
          servers.add(GhServer(n, host: normalHost('${s['host']}'),
              user: '${s['username']}', pass: '${s['password'] ?? ''}'));
        } else if ('${s['m3u_url'] ?? ''}'.isNotEmpty) {
          servers.add(GhServer(n, m3u: '${s['m3u_url']}'));
        }
      }
    }
    final top = d['m3u_url']?.toString() ?? '';
    if (top.isNotEmpty) servers.add(GhServer('M3U', m3u: top));
    final maintenance = d['maintenance'] == true;
    if (servers.isEmpty && !maintenance) {
      throw Exception('لا توجد بيانات xtream_servers أو m3u_url في الملف');
    }
    return GithubConfig(hashOf(body), d['server_name']?.toString() ?? 'أونلاين', servers,
        message: d['message']?.toString() ?? '',
        minVersion: d['min_version']?.toString() ?? '',
        latestVersion: d['latest_version']?.toString() ?? '',
        updateUrl: d['update_url']?.toString() ?? '',
        epgUrl: d['epg_url']?.toString() ?? '',
        maintenance: maintenance);
  }

  Future<bool> configChanged() async {
    final cfg = await fetchConfig(configUrl);
    return cfg.fingerprint != (_s.get('github_fp') as String?);
  }

  Future<List<Channel>> syncGithub() async {
    final url = configUrl;
    if (url.isEmpty) throw Exception('لا يوجد رابط للسيرفر الأونلاين');
    GithubConfig cfg;
    try {
      cfg = await fetchConfig(url);
    } catch (e) {
      // بدون إنترنت: استخدم آخر بيانات محفوظة
      final host = (_s.get('xt_host', defaultValue: '') as String);
      final user = (_s.get('xt_user', defaultValue: '') as String);
      if (host.isNotEmpty && user.isNotEmpty) {
        return svc.streams(host, user, _s.get('xt_pass', defaultValue: '') as String, 'live');
      }
      rethrow;
    }
    lastConfig = cfg;
    if (cfg.maintenance) {
      throw Exception(cfg.message.isEmpty ? 'الخدمة في صيانة حالياً' : cfg.message);
    }
    final start = ((_s.get('github_server_index', defaultValue: 0) as int)
        .clamp(0, cfg.servers.length - 1)).toInt();
    // جرّب السيرفر المختار ثم بقية السيرفرات بالترتيب إن فشل
    List<Channel> ch = [];
    GhServer sv = cfg.servers[start];
    Object? lastError;
    for (var k = 0; k < cfg.servers.length; k++) {
      final i = (start + k) % cfg.servers.length;
      final cand = cfg.servers[i];
      try {
        final list = cand.host != null
            ? await svc.streams(cand.host!, cand.user!, cand.pass!, 'live', force: true)
            : await svc.loadM3u(cand.m3u!, force: true);
        if (list.isEmpty) continue;
        ch = list; sv = cand;
        await _s.put('github_server_index', i);
        break;
      } catch (e) {
        lastError = e;
      }
    }
    if (ch.isEmpty && lastError != null) throw lastError;
    if (sv.host != null) {
      await _s.put('xt_host', sv.host);
      await _s.put('xt_user', sv.user);
      await _s.put('xt_pass', sv.pass);
    } else {
      await _s.put('xt_host', '');
    }
    if (ch.isEmpty) throw Exception('تم الاتصال لكن لم يتم العثور على قنوات');
    await _s.put('github_server_names', cfg.servers.map((e) => e.name).toList());
    if (cfg.epgUrl.isNotEmpty) { await _s.put('epg_url', cfg.epgUrl); } else { await _s.delete('epg_url'); }
    await _s.put('server_type', 'github');
    await _s.put('github_fp', cfg.fingerprint);
    await _s.put('github_last_sync', DateTime.now().millisecondsSinceEpoch);
    await _s.put('last_server_name', cfg.name); // اسم عام: لا نعرض اسم السيرفر الفعلي
    await _setActive(const []);
    return ch;
  }
}
