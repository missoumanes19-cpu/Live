import 'package:flutter_test/flutter_test.dart';
import 'package:anes_tv/services/render_tuning.dart';

void main() {
  test('DropGovernor: العيّنة الأولى خط أساس، ثم فترتان سيئتان تشغّلان التخفيف', () {
    final g = DropGovernor();
    expect(g.sample(totalDrops: 40, fps: 25, seconds: 5), isFalse); // خط أساس
    expect(g.sample(totalDrops: 60, fps: 25, seconds: 5), isFalse); // 20/125 = 16% (فترة سيئة أولى)
    expect(g.sample(totalDrops: 80, fps: 25, seconds: 5), isTrue); // ثانية
  });

  test('DropGovernor: إسقاط قليل لا يخفّف شيئاً', () {
    final g = DropGovernor()..sample(totalDrops: 0, fps: 25, seconds: 5);
    for (var i = 1; i <= 10; i++) {
      expect(g.sample(totalDrops: i, fps: 25, seconds: 5), isFalse);
    }
  });

  test('RenderTuning: الوضع الخفيف يضيف خيارات الإسقاط فقط', () {
    expect(RenderTuning.options(light: false).containsKey('framedrop'), isFalse);
    expect(RenderTuning.options(light: true)['framedrop'], 'decoder+vo');
    expect(RenderTuning.options(light: false)['interpolation'], 'no');
  });
}
