import 'package:flutter_test/flutter_test.dart';
import 'package:anes_tv/services/privacy.dart';

void main() {
  test('stripUrls يخفي الروابط من نصوص الأخطاء', () {
    expect(stripUrls('Failed to open http://host.tv:80/live/u/p/1.ts (timeout)'), 'Failed to open ••• (timeout)');
    expect(stripUrls('no urls here'), 'no urls here');
    expect(stripUrls('a https://x.y/z?u=1, b'), 'a •••, b');
  });
}
