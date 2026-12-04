import 'package:flutter_test/flutter_test.dart';
import 'package:anes_tv/services/ffmpeg_commands.dart';

void main() {
  group('Timecode', () {
    test('parseTimecode يقبل الصيغ الشائعة', () {
      expect(parseTimecode('90'), const Duration(seconds: 90));
      expect(parseTimecode('1:30'), const Duration(seconds: 90));
      expect(parseTimecode('01:02:03.5'), const Duration(hours: 1, minutes: 2, seconds: 3, milliseconds: 500));
      expect(parseTimecode('١:٣٠'), const Duration(seconds: 90)); // أرقام عربية
      expect(parseTimecode('0,5'), const Duration(milliseconds: 500));
    });
    test('parseTimecode يرفض المدخلات الخاطئة', () {
      expect(parseTimecode(''), isNull);
      expect(parseTimecode('abc'), isNull);
      expect(parseTimecode('-5'), isNull);
      expect(parseTimecode('1:2:3:4'), isNull);
    });
    test('formatTimecode', () {
      expect(formatTimecode(const Duration(hours: 1, minutes: 2, seconds: 3, milliseconds: 500)), '01:02:03.500');
      expect(formatTimecode(Duration.zero), '00:00:00.000');
    });
  });

  group('Names', () {
    test('inputExtension', () {
      expect(inputExtension('http://h/a/b.M3U8?x=1'), 'm3u8');
      expect(inputExtension('/storage/movie.mkv'), 'mkv');
      expect(inputExtension('noext'), isNull);
      expect(inputExtension('/a/.hidden'), isNull);
    });
    test('suggestOutputName ينظّف الاسم', () {
      expect(suggestOutputName('/a/My Movie.mkv', FfTool.remux, 'mp4'), matches(RegExp(r'^My_Movie_remux_\d{5}\.mp4$')));
      expect(suggestOutputName('http://host/live/123.ts?token=1', FfTool.capture, 'ts'), matches(RegExp(r'^123_rec_\d{5}\.ts$')));
      expect(suggestOutputName('http://', FfTool.audio, 'm4a'), startsWith('output_audio_'));
    });
  });

  group('Args', () {
    test('remux: mp4 يضيف faststart، mkv لا يضيفه', () {
      final mp4 = remuxArgs('in.ts', 'out.mp4');
      expect(mp4, containsAllInOrder(<String>['-i', 'in.ts', '-c', 'copy']));
      expect(mp4, contains('+faststart'));
      expect(mp4.last, 'out.mp4');
      expect(remuxArgs('in.ts', 'out.mkv'), isNot(contains('-movflags')));
    });
    test('audio', () {
      final a = audioArgs('in.mp4', 'out.m4a');
      expect(a, containsAllInOrder(<String>['-vn', '-map', '0:a:0', '-c:a', 'aac', '-b:a', '192k']));
      expect(a.last, 'out.m4a');
    });
    test('subtitle', () {
      expect(subtitleArgs('a.srt', 'a.vtt'), <String>['-hide_banner', '-y', '-i', 'a.srt', 'a.vtt']);
    });
    test('trim: -ss قبل -i، والمدة = النهاية - البداية', () {
      final a = trimArgs('in.mp4', 'out.mp4', const Duration(seconds: 10), const Duration(seconds: 70));
      expect(a.indexOf('-ss'), lessThan(a.indexOf('-i')));
      expect(a[a.indexOf('-ss') + 1], '00:00:10.000');
      expect(a[a.indexOf('-t') + 1], '00:01:00.000');
    });
    test('trim يرفض نطاقاً خاطئاً', () {
      expect(() => trimArgs('i', 'o', const Duration(seconds: 5), const Duration(seconds: 5)), throwsArgumentError);
      expect(() => trimArgs('i', 'o', const Duration(seconds: 9), const Duration(seconds: 3)), throwsArgumentError);
    });
    test('capture: reconnect للروابط فقط', () {
      final h = captureArgs('https://h/live.m3u8', 'o.ts', 30);
      expect(h, contains('-reconnect'));
      expect(h[h.indexOf('-t') + 1], '30');
      expect(captureArgs('/sdcard/a.ts', 'o.ts', 30), isNot(contains('-reconnect')));
      expect(() => captureArgs('http://h', 'o.ts', 0), throwsArgumentError);
    });
  });

  group('Progress', () {
    test('progressFraction', () {
      expect(progressFraction(500, const Duration(seconds: 1)), 0.5);
      expect(progressFraction(5000, const Duration(seconds: 1)), 1.0);
      expect(progressFraction(500, null), isNull);
      expect(progressFraction(500, Duration.zero), isNull);
    });
  });

  group('ffprobe', () {
    test('parseMediaInfo', () {
      final m = parseMediaInfo(<String, dynamic>{
        'format': {'format_name': 'mpegts', 'duration': '120.5', 'size': '1048576', 'bit_rate': '8000000'},
        'streams': [
          {'codec_type': 'video', 'codec_name': 'h264', 'width': 1920, 'height': 1080, 'avg_frame_rate': '25/1', 'bit_rate': '4000000'},
          {'codec_type': 'video', 'codec_name': 'hevc', 'avg_frame_rate': '30000/1001'},
          {'codec_type': 'audio', 'codec_name': 'aac', 'sample_rate': '48000', 'channels': 2, 'tags': {'language': 'ara'}},
        ],
      });
      expect(m.format, 'mpegts');
      expect(m.duration, const Duration(milliseconds: 120500));
      expect(m.sizeBytes, 1048576);
      expect(m.bitrate, 8000000);
      expect(m.streams.length, 3);
      expect(m.streams[0].detail, '1920x1080 · 25 fps · 4000 kbps');
      expect(m.streams[1].detail, '29.97 fps');
      expect(m.streams[2].detail, '48000 Hz · 2 ch · ara');
    });
    test('parseMediaInfo يتحمّل بيانات ناقصة', () {
      final m = parseMediaInfo(<String, dynamic>{});
      expect(m.streams, isEmpty);
      expect(m.duration, isNull);
    });
  });
}
