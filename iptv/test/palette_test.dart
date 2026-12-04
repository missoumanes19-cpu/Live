import 'package:flutter_test/flutter_test.dart';
import 'package:anes_tv/widgets/art.dart';

void main() {
  test('كل لوحة تغيّر أسطح الواجهة والخلفية والبلاطات', () {
    final seen = <int>{};
    for (final p in kPalettes) {
      applyPalette(p.id);
      expect(kHomeGrad.length, 3);
      expect(kTileGrad.length, 2);
      expect(kBg == kCard, isFalse);
      seen.add(kCard.toARGB32());
    }
    expect(kPalettes.length, greaterThanOrEqualTo(12));
    expect(seen.length, greaterThan(8)); // ألوان مختلفة فعلاً
  });
}
