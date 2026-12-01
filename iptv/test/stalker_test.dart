import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:anes_tv/services/stalker_service.dart';

void main() {
  group('StalkerClient.normalizeMac', () {
    test('يقبل أشكال MAC المختلفة ويوحّدها', () {
      expect(StalkerClient.normalizeMac('00:1a:79:aa:bb:cc'), '00:1A:79:AA:BB:CC');
      expect(StalkerClient.normalizeMac('001A79AABBCC'), '00:1A:79:AA:BB:CC');
      expect(StalkerClient.normalizeMac(' 00-1A-79-AA-BB-CC '), '00:1A:79:AA:BB:CC');
    });
    test('يرفض عنواناً ناقصاً', () {
      expect(() => StalkerClient.normalizeMac('00:1A:79'), throwsException);
    });
  });

  group('StalkerClient.endpoints', () {
    test('رابط /c/ العادي', () {
      expect(StalkerClient.endpoints('http://host.tv/c/'),
          ['http://host.tv/portal.php', 'http://host.tv/stalker_portal/server/load.php']);
    });
    test('رابط stalker_portal', () {
      expect(StalkerClient.endpoints('host.tv:8080/stalker_portal/c'),
          ['http://host.tv:8080/stalker_portal/server/load.php']);
    });
    test('رابط load.php أو portal.php يُستعمل كما هو', () {
      expect(StalkerClient.endpoints('http://h/portal.php'), ['http://h/portal.php']);
    });
    test('رابط فارغ مرفوض', () {
      expect(() => StalkerClient.endpoints('  '), throwsException);
    });
  });

  test('idOf ثابت ولا يتأثر بشكل MAC أو الشرطة الأخيرة', () {
    final a = StalkerClient.idOf('http://h/c/', '00:1A:79:AA:BB:CC');
    final b = StalkerClient.idOf('http://h/c', '001a79aabbcc');
    expect(a, b);
    expect(a.length, 12);
  });

  group('استخراج الروابط', () {
    test('urlIn يزيل بادئة ffmpeg', () {
      expect(StalkerClient.urlIn('ffmpeg http://s.tv/live/1.ts'), 'http://s.tv/live/1.ts');
      expect(StalkerClient.urlIn('auto'), isNull);
    });
    test('directUrl يرفض localhost لأنه يحتاج create_link', () {
      expect(StalkerClient.directUrl('ffrt http://localhost/ch/12'), isNull);
      expect(StalkerClient.directUrl('ffmpeg http://s.tv/ch/12'), 'http://s.tv/ch/12');
    });
  });

  test('روابط stalker:// تُميَّز ولا تُحلّ إن لم تكن منها', () async {
    expect(StalkerService.isStalkerUrl('stalker://abc/1?cmd=${base64Url.encode(utf8.encode('x'))}'), isTrue);
    expect(await StalkerService.resolve('http://a/b.ts'), 'http://a/b.ts');
  });
}
