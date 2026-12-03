import 'dart:async';
import 'dart:io';

import 'package:ffmpeg_kit_flutter_new_https/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_https/ffprobe_kit.dart';
import 'package:path_provider/path_provider.dart';

import 'ffmpeg_commands.dart';

class FfmpegResult {
  final bool success, cancelled;
  final String log;
  const FfmpegResult({required this.success, required this.cancelled, required this.log});
}

/// غلاف رفيع حول FFmpegKit/FFprobeKit (نسخة https بترخيص LGPL — بدون x264/x265).
/// يُستعمل `dynamic` عمداً عند قراءة نتائج الجلسات لتفادي الاعتماد على أسماء أنواع تتغير بين إصدارات الـ fork.
class FfmpegTools {
  FfmpegTools._();

  static Future<Directory> outputDir() async {
    final base = await getApplicationDocumentsDirectory();
    final d = Directory('${base.path}/ANES_Tools');
    if (!await d.exists()) await d.create(recursive: true);
    return d;
  }

  /// ffprobe: معلومات ملف أو رابط. null إذا تعذّر القراءة.
  static Future<MediaSummary?> probe(String input) async {
    try {
      final dynamic session = await FFprobeKit.getMediaInformation(input);
      final dynamic info = await session.getMediaInformation();
      if (info == null) return null;
      final dynamic props = await info.getAllProperties();
      if (props is Map) return parseMediaInfo(props);
    } catch (_) {}
    return null;
  }

  /// يشغّل FFmpeg بقائمة وسائط (بدون مشاكل اقتباس المسارات) ويرجع عند الانتهاء.
  static Future<FfmpegResult> run(
    List<String> args, {
    Duration? total,
    void Function(double? progress)? onProgress,
    void Function(String line)? onLog,
  }) async {
    final done = Completer<FfmpegResult>();
    final logs = StringBuffer();
    try {
      await FFmpegKit.executeWithArgumentsAsync(
        args,
        (session) async {
          try {
            final dynamic rc = await session.getReturnCode();
            final dynamic v = rc == null ? null : rc.getValue();
            if (!done.isCompleted) {
              done.complete(FfmpegResult(success: v == 0, cancelled: v == 255, log: logs.toString()));
            }
          } catch (e) {
            if (!done.isCompleted) {
              done.complete(FfmpegResult(success: false, cancelled: false, log: '$logs\n$e'));
            }
          }
        },
        (log) {
          final dynamic m = log.getMessage();
          final line = '$m'.trimRight();
          if (line.isEmpty) return;
          if (logs.length < 200000) logs.writeln(line);
          onLog?.call(line);
        },
        (stats) {
          final dynamic raw = stats.getTime();
          final ms = raw is num ? raw : 0;
          onProgress?.call(progressFraction(ms, total));
        },
      );
    } catch (e) {
      if (!done.isCompleted) {
        done.complete(FfmpegResult(success: false, cancelled: false, log: '$e'));
      }
    }
    return done.future;
  }

  static Future<void> cancel() => FFmpegKit.cancel();
}
