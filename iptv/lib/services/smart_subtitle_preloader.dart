import 'dart:async';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';
import 'iptv_service.dart';
import 'subtitle_fetcher.dart';
import 'subtitle_file.dart';
import 'subtitle_translator.dart';

/// ANES Smart Preload: البحث عن الترجمة وتجهيزها مستقل تماماً عن بث الفيديو (بدون ذكاء اصطناعي).
/// الترجمة تستخدم خدمة الترجمة المجانية الحالية وذاكرتها المحلية.
class SmartSubtitlePreloader {
  static final Map<String, Future<String?>> _inflight = {};
  static const _maxFiles = 150; // سقف ملفات الكاش (الأقدم يُحذف أولاً)
  static const _timeout = Duration(minutes: 4); // لا ننتظر للأبد: الفيديو يعمل بدونها

  /// الاستعلام الفعلي: أفلام Xtream (`/movie/`) داخل تصنيف يحتوي رقماً (مثل "4K" أو "2024")
  /// كانت تُعامَل كحلقات بلا رقم حلقة فتُتجاهل؛ هنا نعاملها كأفلام.
  static SubQuery? queryFor(Channel channel) {
    var q = SubQuery.fromChannel(channel);
    if (channel.url.contains('/movie/') && q.isEpisode) q = SubQuery(q.title, year: q.year);
    if (q.title.trim().isEmpty || (q.isEpisode && q.episode == null)) return null;
    return q;
  }

  static String cacheKey(SubQuery q, String target) =>
      md5.convert('${q.title.toLowerCase()}|${q.year}|${q.season}|${q.episode}|$target'.codeUnits).toString();

  /// يرجع مسار ملف SRT جاهز أو null. [isCancelled] يوقف العمل عند إغلاق المشغّل.
  /// طلبان لنفس الفيلم يشتركان في عملية واحدة بدل بحث وترجمة مكررين.
  static Future<String?> prepare(Channel channel, {String? targetLanguage, bool Function()? isCancelled}) {
    final target = targetLanguage ?? currentSubLang();
    final q = queryFor(channel);
    if (q == null) return Future.value(null);
    final key = cacheKey(q, target);
    return _inflight[key] ??= _run(q, target, key, isCancelled).whenComplete(() => _inflight.remove(key));
  }

  static Future<String?> _run(SubQuery q, String target, String key, bool Function()? external) async {
    final dir = await getApplicationSupportDirectory();
    final cacheDir = Directory('${dir.path}/anes_smart_subtitles');
    await cacheDir.create(recursive: true);
    final cached = File('${cacheDir.path}/$key.srt');
    if (await cached.exists() && await cached.length() > 0) {
      try {
        await cached.setLastModified(DateTime.now()); // آخر استخدام (للحذف الأقدم)
      } catch (_) {}
      return cached.path;
    }

    var timedOut = false;
    bool cancelled() => timedOut || (external?.call() ?? false);
    final fetcher = SubtitleFetcher();
    final translator = SubtitleTranslator(target: target);
    try {
      final path = await _build(q, target, key, cacheDir, fetcher, translator, cancelled)
          .timeout(_timeout, onTimeout: () {
        timedOut = true; // يوقف عمّال الترجمة الجارية
        return null;
      });
      return path;
    } catch (_) {
      return null;
    } finally {
      translator.flush();
      fetcher.close();
      unawaited(_prune(cacheDir));
    }
  }

  static Future<String?> _build(SubQuery q, String target, String key, Directory cacheDir, SubtitleFetcher fetcher,
      SubtitleTranslator translator, bool Function() cancelled) async {
    // نفضّل الإنجليزية كمصدر ثم لغة المستخدم
    FoundSubtitle? source = await fetcher.find(q, 'en');
    if (cancelled()) return null;
    source ??= await fetcher.find(q, target);
    if (cancelled() || source == null || source.srt.trim().isEmpty) return null;
    final cues = parseSubtitle(source.srt, 'srt');
    if (cues.isEmpty) return null;

    var complete = true;
    if (source.lang != target) {
      final texts = cues.map((c) => c.text).toList();
      final unique = texts.map(SubtitleTranslator.clean).where((e) => e.isNotEmpty).toSet().length;
      final map = await translator.translateAll(texts, isCancelled: cancelled);
      if (cancelled()) return null;
      for (final cue in cues) {
        final c = SubtitleTranslator.clean(cue.text);
        cue.text = map[c] ?? c;
      }
      // فشلت الشبكة/الخدمة لأكثر من 10% من الأسطر: نعرض ما لدينا لكن لا نخزّنه كترجمة نهائية
      complete = unique == 0 || translator.failed <= unique * 0.1;
    }

    final target0 = File('${cacheDir.path}/$key.${complete ? 'srt' : 'partial.srt'}');
    final tmp = File('${target0.path}.tmp');
    await tmp.writeAsString(toSrt(extendShortCues(cues)), flush: true);
    await tmp.rename(target0.path); // كتابة ذرّية: لا ملف نصف مكتوب عند الانقطاع
    return target0.path;
  }

  static Future<void> _prune(Directory dir) async {
    try {
      final files = <File>[];
      await for (final e in dir.list()) {
        if (e is File && e.path.endsWith('.srt')) files.add(e);
      }
      if (files.length <= _maxFiles) return;
      final stamped = <MapEntry<File, DateTime>>[];
      for (final f in files) {
        stamped.add(MapEntry(f, await f.lastModified()));
      }
      stamped.sort((a, b) => a.value.compareTo(b.value));
      for (final e in stamped.take(files.length - _maxFiles)) {
        await e.key.delete();
      }
    } catch (_) {}
  }
}
