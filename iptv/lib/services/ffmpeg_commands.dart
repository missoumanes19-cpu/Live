/// أوامر FFmpeg النقية — لا تعتمد على أي إضافة (plugin) كي يمكن اختبارها بـ `flutter test`.
/// التنفيذ الفعلي في `ffmpeg_tools.dart`.
library;

enum FfTool { info, remux, audio, subtitle, trim, capture }

/// يحوّل الأرقام العربية-الهندية (٠١٢…) والفارسية إلى أرقام لاتينية.
String normalizeDigits(String s) {
  const arabic = '٠١٢٣٤٥٦٧٨٩';
  const persian = '۰۱۲۳۴۵۶۷۸۹';
  final b = StringBuffer();
  for (final r in s.runes) {
    final ch = String.fromCharCode(r);
    final a = arabic.indexOf(ch);
    final p = persian.indexOf(ch);
    b.write(a >= 0 ? '$a' : (p >= 0 ? '$p' : ch));
  }
  return b.toString();
}

/// يقبل: «90» أو «1:30» أو «01:02:03.5» (فاصلة عشرية أو نقطة). يرجع null إن كانت الصيغة خاطئة.
Duration? parseTimecode(String input) {
  final s = normalizeDigits(input).trim().replaceAll(',', '.').replaceAll('٫', '.');
  if (s.isEmpty) return null;
  final parts = s.split(':');
  if (parts.length > 3) return null;
  double total = 0;
  for (final p in parts) {
    final v = double.tryParse(p.trim());
    if (v == null || v < 0 || v.isNaN || v.isInfinite) return null;
    total = total * 60 + v;
  }
  return Duration(microseconds: (total * 1000000).round());
}

/// HH:MM:SS.mmm
String formatTimecode(Duration d) {
  String two(int n) => n.toString().padLeft(2, '0');
  final ms = d.inMilliseconds.remainder(1000);
  return '${two(d.inHours)}:${two(d.inMinutes.remainder(60))}:${two(d.inSeconds.remainder(60))}'
      '.${ms.toString().padLeft(3, '0')}';
}

/// الامتداد (بحروف صغيرة وبدون نقطة) أو null.
String? inputExtension(String pathOrUrl) {
  var s = pathOrUrl.trim();
  final q = s.indexOf(RegExp(r'[?#]'));
  if (q >= 0) s = s.substring(0, q);
  final slash = s.lastIndexOf(RegExp(r'[/\\]'));
  final name = slash >= 0 ? s.substring(slash + 1) : s;
  final dot = name.lastIndexOf('.');
  if (dot <= 0 || dot == name.length - 1) return null;
  final ext = name.substring(dot + 1).toLowerCase();
  return RegExp(r'^[a-z0-9]{1,5}$').hasMatch(ext) ? ext : null;
}

/// اسم ملف ناتج آمن: <اسم_الأصل>_<لاحقة>.<ext>
String suggestOutputName(String pathOrUrl, FfTool tool, String ext) {
  var s = pathOrUrl.trim();
  final q = s.indexOf(RegExp(r'[?#]'));
  if (q >= 0) s = s.substring(0, q);
  while (s.endsWith('/') || s.endsWith('\\')) {
    s = s.substring(0, s.length - 1);
  }
  final slash = s.lastIndexOf(RegExp(r'[/\\]'));
  var base = slash >= 0 ? s.substring(slash + 1) : s;
  final dot = base.lastIndexOf('.');
  if (dot > 0) base = base.substring(0, dot);
  base = base.replaceAll(RegExp(r'[^\p{L}\p{N}_\-]+', unicode: true), '_').replaceAll(RegExp(r'_+'), '_');
  base = base.replaceAll(RegExp(r'^_+|_+$'), '');
  if (base.isEmpty || RegExp(r'^(https?|rtmp|rtsp|stalker)$', caseSensitive: false).hasMatch(base)) base = 'output';
  if (base.length > 60) base = base.substring(0, 60);
  final suffix = switch (tool) {
    FfTool.remux => 'remux',
    FfTool.audio => 'audio',
    FfTool.subtitle => 'sub',
    FfTool.trim => 'cut',
    FfTool.capture => 'rec',
    FfTool.info => 'info',
  };
  final stamp = DateTime.now().millisecondsSinceEpoch.toString();
  return '${base}_${suffix}_${stamp.substring(stamp.length - 5)}.$ext';
}

const List<String> _head = <String>['-hide_banner', '-y'];

bool _isHttp(String u) => RegExp(r'^https?://', caseSensitive: false).hasMatch(u.trim());

/// تحويل الحاوية بدون إعادة ترميز (ts/mkv/… → mp4 أو mkv). الترجمات المدمجة تُحذف.
List<String> remuxArgs(String input, String output) => <String>[
      ..._head,
      '-i', input,
      '-map', '0:v?', '-map', '0:a?',
      '-c', 'copy',
      if (output.toLowerCase().endsWith('.mp4')) ...<String>['-movflags', '+faststart'],
      output,
    ];

/// استخراج أول مسار صوت إلى AAC (m4a).
List<String> audioArgs(String input, String output, {int kbps = 192}) => <String>[
      ..._head,
      '-i', input,
      '-vn', '-map', '0:a:0',
      '-c:a', 'aac', '-b:a', '${kbps}k',
      output,
    ];

/// تحويل صيغة الترجمة (srt / vtt / ass …) حسب امتداد الملف الناتج.
List<String> subtitleArgs(String input, String output) => <String>[..._head, '-i', input, output];

/// قص مقطع بدون إعادة ترميز (القص عند أقرب إطار مفتاحي).
List<String> trimArgs(String input, String output, Duration start, Duration end) {
  if (start < Duration.zero) throw ArgumentError('start < 0');
  if (end <= start) throw ArgumentError('end must be after start');
  final dur = end - start;
  return <String>[
    ..._head,
    '-ss', formatTimecode(start),
    '-i', input,
    '-t', formatTimecode(dur),
    '-map', '0:v?', '-map', '0:a?',
    '-c', 'copy',
    '-avoid_negative_ts', 'make_zero',
    output,
  ];
}

/// حفظ [seconds] ثانية من بث (رابط أو ملف) بدون إعادة ترميز. يُفضّل الامتداد .ts
List<String> captureArgs(String url, String output, int seconds) {
  if (seconds < 1) throw ArgumentError('seconds < 1');
  return <String>[
    ..._head,
    if (_isHttp(url)) ...<String>['-reconnect', '1', '-reconnect_streamed', '1', '-reconnect_delay_max', '5'],
    '-i', url,
    '-t', '$seconds',
    '-map', '0:v?', '-map', '0:a?',
    '-c', 'copy',
    output,
  ];
}

/// نسبة التقدم 0..1 من الزمن المعالَج والمدة الكلية؛ null إن لم تُعرف المدة.
double? progressFraction(num processedMs, Duration? total) {
  if (total == null || total.inMilliseconds <= 0) return null;
  return (processedMs / total.inMilliseconds).clamp(0.0, 1.0).toDouble();
}

// ----------------------- نتيجة ffprobe -----------------------

class StreamSummary {
  final String type; // video | audio | subtitle | data …
  final String codec;
  final String detail;
  const StreamSummary(this.type, this.codec, this.detail);
}

class MediaSummary {
  final String? format;
  final Duration? duration;
  final int? sizeBytes;
  final int? bitrate; // bit/s
  final List<StreamSummary> streams;
  const MediaSummary({this.format, this.duration, this.sizeBytes, this.bitrate, this.streams = const <StreamSummary>[]});
}

double? _fps(dynamic v) {
  final s = '$v';
  final m = RegExp(r'^(\d+(?:\.\d+)?)/(\d+(?:\.\d+)?)$').firstMatch(s);
  if (m != null) {
    final a = double.parse(m.group(1)!), b = double.parse(m.group(2)!);
    return b == 0 || a == 0 ? null : a / b;
  }
  final d = double.tryParse(s);
  return (d == null || d <= 0) ? null : d;
}

/// يحوّل JSON الذي يعيده ffprobe (مفاتيح `format` و`streams`) إلى ملخص مقروء.
MediaSummary parseMediaInfo(Map<dynamic, dynamic> json) {
  final fmt = json['format'] is Map ? Map<dynamic, dynamic>.from(json['format'] as Map) : <dynamic, dynamic>{};
  final secs = double.tryParse('${fmt['duration'] ?? ''}');
  final streams = <StreamSummary>[];
  final raw = json['streams'];
  if (raw is List) {
    for (final e in raw) {
      if (e is! Map) continue;
      final type = '${e['codec_type'] ?? 'data'}';
      final codec = '${e['codec_name'] ?? '?'}';
      final parts = <String>[];
      if (type == 'video') {
        if (e['width'] != null && e['height'] != null) parts.add('${e['width']}x${e['height']}');
        final f = _fps(e['avg_frame_rate'] ?? e['r_frame_rate']);
        if (f != null) parts.add('${f.toStringAsFixed(f == f.roundToDouble() ? 0 : 2)} fps');
      } else if (type == 'audio') {
        if (e['sample_rate'] != null) parts.add('${e['sample_rate']} Hz');
        if (e['channels'] != null) parts.add('${e['channels']} ch');
      }
      final br = int.tryParse('${e['bit_rate'] ?? ''}');
      if (br != null && br > 0) parts.add('${(br / 1000).round()} kbps');
      final tags = e['tags'];
      if (tags is Map && tags['language'] != null) parts.add('${tags['language']}');
      streams.add(StreamSummary(type, codec, parts.join(' · ')));
    }
  }
  return MediaSummary(
    format: fmt['format_name'] == null ? null : '${fmt['format_name']}',
    duration: secs == null ? null : Duration(milliseconds: (secs * 1000).round()),
    sizeBytes: int.tryParse('${fmt['size'] ?? ''}'),
    bitrate: int.tryParse('${fmt['bit_rate'] ?? ''}'),
    streams: streams,
  );
}
