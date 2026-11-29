import 'dart:math' as math;

/// خيارات عرض الفيديو (mpv). كلها آمنة: الخيار غير المعروف يُتجاهل ولا يؤثر على التشغيل.
/// الهدف السلاسة وخفة المعالج/كرت الرسوم (صناديق Android TV) دون فرض 4K أو HDR.
class RenderTuning {
  /// تخفيف كلفة الفك: يسقط الإطارات المتأخرة بدل التقطيع ويتخطى فلتر الحلقة للإطارات غير المرجعية
  static const Map<String, String> lightOptions = {
    'framedrop': 'decoder+vo',
    'vd-lavc-fast': 'yes',
    'vd-lavc-skiploopfilter': 'nonref',
  };

  static Map<String, String> options({required bool light}) => {
        'interpolation': 'no', // لا إطارات مولَّدة (أخف وأنعم على البث المباشر)
        // مقاييس بسيطة: أخف على كرت الرسوم دون فرق ملحوظ في البث
        'scale': 'bilinear',
        'cscale': 'bilinear',
        'dscale': 'bilinear',
        'deband': 'no',
        'sigmoid-upscaling': 'no',
        'autosync': '30', // مزامنة تدريجية للصوت والصورة بدل القفزات
        if (light) ...lightOptions,
      };

  /// خيارات الفصل للبث المباشر: إسقاط الحزم التالفة وإصلاح الطوابع الزمنية (تحسّن المزامنة في TS)
  static const String liveDemuxerFlags = 'fflags=+discardcorrupt+genpts';
}

/// يراقب الإطارات المُسقطة على فترات ثابتة ويقرر متى نخفّف المعالجة.
class DropGovernor {
  int _last = -1;
  int _bad = 0;

  void reset() {
    _last = -1;
    _bad = 0;
  }

  /// يرجع true عندما يكون الإسقاط عالياً في فترتين متتاليتين.
  /// أول عيّنة بعد فتح البث خط أساس فقط (الإسقاط أثناء البدء طبيعي).
  bool sample({required int totalDrops, required double fps, required double seconds}) {
    if (_last < 0) {
      _last = totalDrops;
      return false;
    }
    final delta = math.max(0, totalDrops - _last);
    _last = totalDrops;
    final f = (fps <= 0 || fps > 120) ? 25.0 : fps;
    final rate = delta / math.max(1.0, f * seconds);
    if (rate > 0.15) {
      _bad++;
    } else if (rate < 0.03) {
      _bad = math.max(0, _bad - 1);
    }
    if (_bad >= 2) {
      _bad = 0;
      return true;
    }
    return false;
  }
}
