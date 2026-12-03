import 'package:flutter_test/flutter_test.dart';
import 'package:anes_tv/services/subtitle_file.dart';

Cue c(int s, int e, String t) => Cue(Duration(milliseconds: s), Duration(milliseconds: e), t);

void main() {
  test('readingTime: حد أدنى 1.5ث وأقصى 7ث ويزيد مع الطول', () {
    expect(readingTime('ok'), const Duration(milliseconds: 1500));
    expect(readingTime('a' * 40) > readingTime('a' * 10), isTrue);
    expect(readingTime('a' * 500), const Duration(milliseconds: 7000));
  });

  test('extendShortCues: يمدّ السطر القصير ولا يتجاوز بداية التالي', () {
    final out = extendShortCues([
      c(0, 400, 'مرحباً بك في هذا الفيلم الجميل جداً'), // قصير جداً
      c(1000, 1200, 'نعم'),
    ]);
    expect(out[0].end, const Duration(milliseconds: 920)); // 1000 - 80
    expect(out[1].end, const Duration(milliseconds: 2500)); // 1000 + 1.5ث (الحد الأدنى)
  });

  test('extendShortCues: لا يقصّر سطراً طويلاً ولا يغيّر بدايته', () {
    final out = extendShortCues([c(5000, 12000, 'x')]);
    expect(out.single.start, const Duration(milliseconds: 5000));
    expect(out.single.end, const Duration(milliseconds: 12000));
  });
}
