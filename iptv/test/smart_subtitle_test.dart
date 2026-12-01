import 'package:flutter_test/flutter_test.dart';
import 'package:anes_tv/services/iptv_service.dart';
import 'package:anes_tv/services/smart_subtitle_preloader.dart';
import 'package:anes_tv/services/subtitle_fetcher.dart';

Channel ch(String name, String group, String url) =>
    Channel(id: '1', name: name, group: group, logo: '', url: url);

void main() {
  test('فيلم Xtream داخل تصنيف فيه رقم يُعامل كفيلم لا كحلقة', () {
    final q = SmartSubtitlePreloader.queryFor(ch('Inception (2010)', '4K Movies', 'http://h/movie/u/p/1.mkv'));
    expect(q, isNotNull);
    expect(q!.isEpisode, isFalse);
    expect(q.title.toLowerCase(), contains('inception'));
  });

  test('حلقة بلا رقم حلقة تُتجاهل، وحلقة SxxExx تُقبل', () {
    expect(SmartSubtitlePreloader.queryFor(ch('Show', 'Season 2', 'http://h/series/u/p/1.mkv')), isNull);
    final q = SmartSubtitlePreloader.queryFor(ch('Show S02E05', 'Series', 'http://h/series/u/p/1.mkv'));
    expect(q?.season, 2);
    expect(q?.episode, 5);
  });

  test('مفتاح الكاش ثابت ويختلف باللغة والحلقة', () {
    const a = SubQuery('Show', season: 1, episode: 2);
    const b = SubQuery('Show', season: 1, episode: 3);
    expect(SmartSubtitlePreloader.cacheKey(a, 'ar'), SmartSubtitlePreloader.cacheKey(a, 'ar'));
    expect(SmartSubtitlePreloader.cacheKey(a, 'ar'), isNot(SmartSubtitlePreloader.cacheKey(a, 'fr')));
    expect(SmartSubtitlePreloader.cacheKey(a, 'ar'), isNot(SmartSubtitlePreloader.cacheKey(b, 'ar')));
  });
}
