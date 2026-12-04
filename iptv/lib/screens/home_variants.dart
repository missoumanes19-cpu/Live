import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:hive/hive.dart';
import 'package:provider/provider.dart';
import '../config.dart';
import '../services/epg_service.dart';
import '../services/iptv_service.dart';
import '../state/app_settings.dart';
import '../widgets/art.dart';
import 'classic_ui.dart';
import 'downloads_screen.dart';
import 'radio_screen.dart';

/// معرّفات الواجهات الجديدة (تُحفظ في AppSettings.uiStyle).
const List<String> kHomeVariants = <String>['cinema', 'guide', 'launcher'];

/// يختار الشاشة المناسبة للواجهة [style]. [h] يحمل كل بيانات وأحداث الصفحة الرئيسية
/// (نفس الكائن الذي تستعمله الواجهة الكلاسيكية)، وما لا تعيد الواجهة الجديدة رسمه يُعرض بالواجهة الكلاسيكية.
Widget buildHomeVariant(String style, ClassicHome h) {
  final ready = h.hasData && !h.loading && h.error == null;
  final home = h.section == 'الرئيسية';
  switch (style) {
    case 'cinema':
      if (home) return _CinemaHome(h);
      if (ready && (h.section == 'الأفلام' || h.section == 'المسلسلات')) return _PosterBrowser(h);
      return h;
    case 'guide':
      if (home) return _GuideHome(h);
      if (ready && h.section == 'البث المباشر') return _GuideBrowser(h);
      return h;
    case 'launcher':
      if (home) return _LauncherHome(h);
      return h;
  }
  return h;
}

// ============================ عناصر مشتركة ============================

Color _hue(String s, {double l = .30}) =>
    HSLColor.fromAHSL(1, (s.hashCode.abs() % 360).toDouble(), .55, l).toColor();

Widget _placeholder(Channel c) => Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight,
            colors: <Color>[_hue(c.name, l: .42), _hue(c.name, l: .20)]),
      ),
      alignment: Alignment.center,
      child: Text(c.name.isEmpty ? '?' : c.name.characters.first.toUpperCase(),
          style: const TextStyle(fontSize: 34, fontWeight: FontWeight.bold, color: Colors.white70)),
    );

Widget _logo(Channel c, {BoxFit fit = BoxFit.cover}) => c.logo.isEmpty
    ? _placeholder(c)
    : CachedNetworkImage(
        imageUrl: c.logo,
        fit: fit,
        placeholder: (_, __) => _placeholder(c),
        errorWidget: (_, __, ___) => _placeholder(c));

Channel? _lastChannel() {
  final last = Hive.box('settings').get('last_channel');
  if (last is Map) {
    try {
      return Channel.fromMap(Map<dynamic, dynamic>.from(last));
    } catch (_) {}
  }
  return null;
}

class _Shell extends StatelessWidget {
  final Widget child;
  const _Shell({required this.child});
  @override
  Widget build(BuildContext context) => Container(
        decoration: BoxDecoration(
            gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: kHomeGrad)),
        child: SafeArea(child: child),
      );
}

/// عنصر قابل للتركيز بالريموت: إطار ذهبي وتكبير خفيف عند التحديد.
class _Fx extends StatefulWidget {
  final Widget Function(bool focused) builder;
  final VoidCallback onTap;
  final double radius;
  final bool autofocus;
  const _Fx({required this.builder, required this.onTap, this.radius = 14, this.autofocus = false});
  @override
  State<_Fx> createState() => _FxState();
}

class _FxState extends State<_Fx> {
  bool _f = false;
  @override
  Widget build(BuildContext context) => FocusableActionDetector(
        autofocus: widget.autofocus,
        onShowFocusHighlight: (v) => setState(() => _f = v),
        child: InkWell(
          onTap: widget.onTap,
          borderRadius: BorderRadius.circular(widget.radius),
          child: AnimatedScale(
            scale: _f ? 1.04 : 1,
            duration: const Duration(milliseconds: 120),
            child: Container(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(widget.radius),
                border: Border.all(color: _f ? kAccent2 : Colors.white12, width: _f ? 3 : 1),
              ),
              child: ClipRRect(
                  borderRadius: BorderRadius.circular(widget.radius - 1), child: widget.builder(_f)),
            ),
          ),
        ),
      );
}

class _Clock extends StatefulWidget {
  const _Clock();
  @override
  State<_Clock> createState() => _ClockState();
}

class _ClockState extends State<_Clock> {
  Timer? _t;
  @override
  void initState() {
    super.initState();
    _t = Timer.periodic(const Duration(seconds: 20), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _t?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final n = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    return Text('${two(n.hour)}:${two(n.minute)}',
        style: const TextStyle(fontSize: 28, fontWeight: FontWeight.bold));
  }
}

void _openRadio(BuildContext c) =>
    Navigator.push(c, MaterialPageRoute(builder: (_) => const RadioScreen()));
void _openDownloads(BuildContext c) =>
    Navigator.push(c, MaterialPageRoute(builder: (_) => const DownloadsScreen()));

/// شريط علوي: شعار + أقسام + بحث/إعدادات.
class _NavBar extends StatelessWidget {
  final ClassicHome h;
  const _NavBar(this.h);
  @override
  Widget build(BuildContext context) {
    Widget tab(String label, String section) {
      final on = h.section == section;
      return InkWell(
        onTap: () => h.onSection(section),
        borderRadius: BorderRadius.circular(24),
        child: Container(
          margin: const EdgeInsets.symmetric(horizontal: 3),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          decoration: BoxDecoration(
              color: on ? kAccent2 : Colors.transparent, borderRadius: BorderRadius.circular(24)),
          child: Text(label,
              style: TextStyle(
                  fontSize: 15, fontWeight: FontWeight.w600, color: on ? const Color(0xFF1A1033) : Colors.white)),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: Row(children: <Widget>[
        Image.asset('assets/logo.png', height: 40),
        const SizedBox(width: 12),
        Expanded(
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(children: <Widget>[
              tab(t('الرئيسية'), 'الرئيسية'),
              tab(t('البث المباشر'), 'البث المباشر'),
              tab(t('الأفلام'), 'الأفلام'),
              tab(t('المسلسلات'), 'المسلسلات'),
              InkWell(
                onTap: () => _openRadio(context),
                borderRadius: BorderRadius.circular(24),
                child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                    child: Text(t('الراديو'), style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600))),
              ),
            ]),
          ),
        ),
        IconButton(onPressed: () => h.onSection('البث المباشر'), icon: const Icon(Icons.search_rounded)),
        IconButton(onPressed: h.onSettings, icon: const Icon(Icons.settings_rounded)),
      ]),
    );
  }
}

Widget _emptyState(ClassicHome h) => Center(
      child: Column(mainAxisSize: MainAxisSize.min, children: <Widget>[
        Image.asset('assets/logo.png', height: 90),
        const SizedBox(height: 16),
        Text(t('اختر سيرفراً لعرض المحتوى'), style: const TextStyle(fontSize: 16)),
        const SizedBox(height: 12),
        FilledButton.icon(onPressed: h.onServer, icon: const Icon(Icons.dns_rounded), label: Text(t('سيرفر'))),
      ]),
    );

/// بطاقة معاينة قناة مع «الآن/التالي» وشريط تقدم وزر تشغيل.
class _PreviewCard extends StatelessWidget {
  final ClassicHome h;
  final Channel? channel;
  final double height;
  const _PreviewCard(this.h, this.channel, {this.height = 260});
  @override
  Widget build(BuildContext context) {
    final c = channel;
    if (c == null) return SizedBox(height: height, child: _emptyState(h));
    final epg = context.watch<EpgService>();
    final now = epg.now(c.epgId), next = epg.next(c.epgId);
    final compact = height < 230;
    return Container(
      height: height,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: kAccent2.withOpacity(.7), width: 2),
        gradient: LinearGradient(begin: Alignment.topRight, end: Alignment.bottomLeft,
            colors: <Color>[_hue(c.name, l: .38), const Color(0xFF1B0F44)]),
      ),
      padding: const EdgeInsets.all(20),
      child: Row(children: <Widget>[
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisAlignment: MainAxisAlignment.end, children: <Widget>[
            if (!compact) ...<Widget>[
              Text(c.group, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: kAccent3, fontSize: 13)),
              const SizedBox(height: 4),
            ],
            Text(c.name, maxLines: compact ? 1 : 2, overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: compact ? 22 : 28, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            if (now != null) ...<Widget>[
              Text('${t('الآن')}: ${now.title}', maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 14, color: Colors.white70)),
              const SizedBox(height: 6),
              ClipRRect(borderRadius: BorderRadius.circular(4),
                  child: LinearProgressIndicator(value: now.progress, minHeight: 5, color: kAccent2, backgroundColor: Colors.white24)),
            ],
            if (next != null && !compact)
              Padding(padding: const EdgeInsets.only(top: 6),
                  child: Text('${t('التالي')}: ${next.title}', maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12, color: Colors.white54))),
            SizedBox(height: compact ? 8 : 12),
            FilledButton.icon(
                onPressed: () => h.onPlay(c), icon: const Icon(Icons.play_arrow_rounded), label: Text(t('تشغيل'))),
          ]),
        ),
        const SizedBox(width: 16),
        SizedBox(width: height * .55, child: ClipRRect(borderRadius: BorderRadius.circular(16), child: _logo(c, fit: BoxFit.contain))),
      ]),
    );
  }
}

// ============================ 1) سينمائية ============================

class _CinemaHome extends StatelessWidget {
  final ClassicHome h;
  const _CinemaHome(this.h);
  @override
  Widget build(BuildContext context) {
    final last = _lastChannel() ?? (h.items.isNotEmpty ? h.items.first : null);
    final epg = context.watch<EpgService>();
    final now = last == null ? null : epg.now(last.epgId);
    return _Shell(
      child: Column(children: <Widget>[
        _NavBar(h),
        Expanded(
          child: ListView(padding: const EdgeInsets.only(bottom: 24), children: <Widget>[
            Container(
              margin: const EdgeInsets.fromLTRB(16, 8, 16, 18),
              height: 250,
              padding: const EdgeInsets.all(26),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(24),
                gradient: LinearGradient(begin: Alignment.centerRight, end: Alignment.centerLeft,
                    colors: <Color>[const Color(0xFF3A1177), _hue(last?.name ?? 'anes', l: .22), const Color(0xFF0B1030)]),
              ),
              child: last == null
                  ? _emptyState(h)
                  : Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisAlignment: MainAxisAlignment.end, children: <Widget>[
                      Container(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                          decoration: BoxDecoration(color: kAccent2.withOpacity(.2), borderRadius: BorderRadius.circular(20)),
                          child: Text(t('آخر قناة'), style: TextStyle(color: kAccent2, fontSize: 12))),
                      const SizedBox(height: 10),
                      Text(last.name, maxLines: 1, overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 40, fontWeight: FontWeight.bold)),
                      if (now != null)
                        Padding(padding: const EdgeInsets.only(top: 4),
                            child: Text(now.title, maxLines: 1, overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 16, color: Colors.white70))),
                      const SizedBox(height: 16),
                      Row(children: <Widget>[
                        FilledButton.icon(
                            onPressed: () => h.onPlay(last),
                            icon: const Icon(Icons.play_arrow_rounded),
                            label: Text(t('تشغيل'))),
                        const SizedBox(width: 10),
                        OutlinedButton(onPressed: () => h.onSection('البث المباشر'), child: Text(t('البث المباشر'))),
                      ]),
                    ]),
            ),
            if (h.items.isNotEmpty) ...<Widget>[
              Padding(padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
                  child: Text(t('قنوات للمتابعة'), style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold))),
              SizedBox(
                height: 200,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                  itemCount: h.items.length > 24 ? 24 : h.items.length,
                  separatorBuilder: (_, __) => const SizedBox(width: 12),
                  itemBuilder: (_, i) => SizedBox(width: 130, child: _PosterTile(h.items[i], h.onPlay)),
                ),
              ),
            ],
          ]),
        ),
      ]),
    );
  }
}

class _PosterTile extends StatelessWidget {
  final Channel c;
  final ValueChanged<Channel> onPlay;
  const _PosterTile(this.c, this.onPlay);
  @override
  Widget build(BuildContext context) => _Fx(
        onTap: () => onPlay(c),
        builder: (f) => Stack(fit: StackFit.expand, children: <Widget>[
          _logo(c),
          Positioned(
            left: 0, right: 0, bottom: 0,
            child: Container(
              padding: const EdgeInsets.all(8),
              decoration: const BoxDecoration(
                  gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter,
                      colors: <Color>[Colors.transparent, Color(0xDD000000)])),
              child: Text(c.name, maxLines: 2, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
            ),
          ),
        ]),
      );
}

class _PosterBrowser extends StatelessWidget {
  final ClassicHome h;
  const _PosterBrowser(this.h);
  @override
  Widget build(BuildContext context) => _Shell(
        child: Column(children: <Widget>[
          _NavBar(h),
          SizedBox(
            height: 46,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              itemCount: h.categories.length,
              separatorBuilder: (_, __) => const SizedBox(width: 6),
              itemBuilder: (_, i) {
                final cat = h.categories[i];
                final n = h.counts[cat];
                return ChoiceChip(
                  label: Text(n == null ? cat : '$cat ($n)', style: const TextStyle(fontSize: 12)),
                  selected: h.category == cat,
                  visualDensity: VisualDensity.compact,
                  onSelected: (_) => h.onCategory(cat),
                );
              },
            ),
          ),
          Expanded(
            child: h.items.isEmpty
                ? Center(child: Text(t('لا توجد قنوات')))
                : GridView.builder(
                    padding: const EdgeInsets.all(16),
                    gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                        maxCrossAxisExtent: 170, childAspectRatio: .66, mainAxisSpacing: 12, crossAxisSpacing: 12),
                    itemCount: h.items.length,
                    itemBuilder: (_, i) => _PosterTile(h.items[i], h.onPlay),
                  ),
          ),
        ]),
      );
}

// ============================ 2) دليل القنوات ============================

class _SideItem extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool on;
  final VoidCallback onTap;
  const _SideItem(this.icon, this.label, this.on, this.onTap);
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: _Fx(
          radius: 12,
          onTap: onTap,
          builder: (f) => Container(
            color: on ? kAccent2 : Colors.white10,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            child: Row(children: <Widget>[
              Icon(icon, size: 20, color: on ? const Color(0xFF1A1033) : Colors.white),
              const SizedBox(width: 12),
              Expanded(
                child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: on ? const Color(0xFF1A1033) : Colors.white)),
              ),
            ]),
          ),
        ),
      );
}

class _GuideHome extends StatelessWidget {
  final ClassicHome h;
  const _GuideHome(this.h);
  @override
  Widget build(BuildContext context) {
    final last = _lastChannel() ?? (h.items.isNotEmpty ? h.items.first : null);
    return _Shell(
      child: Row(children: <Widget>[
        Container(
          width: 250,
          color: Colors.black26,
          padding: const EdgeInsets.all(14),
          child: ListView(children: <Widget>[
            Padding(padding: const EdgeInsets.only(bottom: 16), child: Image.asset('assets/logo.png', height: 56)),
            _SideItem(Icons.home_rounded, t('الرئيسية'), true, () {}),
            _SideItem(Icons.live_tv_rounded, t('البث المباشر'), false, () => h.onSection('البث المباشر')),
            _SideItem(Icons.movie_rounded, t('الأفلام'), false, () => h.onSection('الأفلام')),
            _SideItem(Icons.video_library_rounded, t('المسلسلات'), false, () => h.onSection('المسلسلات')),
            _SideItem(Icons.radio_rounded, t('الراديو'), false, () => _openRadio(context)),
            _SideItem(Icons.download_rounded, t('التنزيلات'), false, () => _openDownloads(context)),
            _SideItem(Icons.dns_rounded, t('سيرفر'), false, h.onServer),
            _SideItem(Icons.settings_rounded, t('الإعدادات'), false, h.onSettings),
          ]),
        ),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: <Widget>[
              Row(children: <Widget>[
                Text(t('آخر قناة'), style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                const Spacer(),
                const _Clock(),
              ]),
              const SizedBox(height: 12),
              _PreviewCard(h, last, height: 260),
              const SizedBox(height: 16),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: FilledButton.icon(
                    onPressed: () => h.onSection('البث المباشر'),
                    icon: const Icon(Icons.view_list_rounded),
                    label: Text(t('دليل القنوات'))),
              ),
            ]),
          ),
        ),
      ]),
    );
  }
}

class _GuideBrowser extends StatelessWidget {
  final ClassicHome h;
  const _GuideBrowser(this.h);
  @override
  Widget build(BuildContext context) {
    final epg = context.watch<EpgService>();
    final sel = h.selected ?? (h.items.isNotEmpty ? h.items.first : null);
    return _Shell(
      child: Row(children: <Widget>[
        Container(
          width: 230,
          color: Colors.black26,
          padding: const EdgeInsets.all(12),
          child: Column(children: <Widget>[
            _SideItem(Icons.home_rounded, t('الرئيسية'), false, () => h.onSection('الرئيسية')),
            Expanded(
              child: ListView.builder(
                itemCount: h.categories.length,
                itemBuilder: (_, i) {
                  final cat = h.categories[i];
                  final n = h.counts[cat];
                  return _SideItem(Icons.folder_rounded, n == null ? cat : '$cat ($n)', h.category == cat, () => h.onCategory(cat));
                },
              ),
            ),
          ]),
        ),
        Expanded(
          child: Column(children: <Widget>[
            Padding(padding: const EdgeInsets.fromLTRB(16, 12, 16, 8), child: _PreviewCard(h, sel, height: 190)),
            Expanded(
              child: h.items.isEmpty
                  ? Center(child: Text(t('لا توجد قنوات')))
                  : ListView.builder(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                      itemExtent: 78,
                      itemCount: h.items.length,
                      itemBuilder: (_, i) {
                        final c = h.items[i];
                        final now = epg.now(c.epgId), next = epg.next(c.epgId);
                        final selected = sel != null && sel.url == c.url;
                        return Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: _Fx(
                            radius: 14,
                            onTap: () => selected ? h.onPlay(c) : h.onSelect(c),
                            builder: (f) => Container(
                              color: selected ? const Color(0x33FFC933) : Colors.white10,
                              padding: const EdgeInsets.symmetric(horizontal: 12),
                              child: Row(children: <Widget>[
                                SizedBox(width: 34, child: Text('${i + 1}', style: TextStyle(color: kMuted, fontSize: 13))),
                                SizedBox(width: 52, height: 52, child: ClipRRect(borderRadius: BorderRadius.circular(10), child: _logo(c, fit: BoxFit.contain))),
                                const SizedBox(width: 12),
                                SizedBox(width: 150, child: Text(c.name, maxLines: 2, overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700))),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: <Widget>[
                                    if (now != null) ...<Widget>[
                                      Text(now.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13)),
                                      const SizedBox(height: 4),
                                      ClipRRect(borderRadius: BorderRadius.circular(3),
                                          child: LinearProgressIndicator(value: now.progress, minHeight: 4, color: kAccent2, backgroundColor: Colors.white24)),
                                    ] else
                                      Text(c.group, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: kMuted, fontSize: 12)),
                                    if (next != null)
                                      Padding(padding: const EdgeInsets.only(top: 3),
                                          child: Text('${t('التالي')}: ${next.title}', maxLines: 1, overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(fontSize: 11, color: Colors.white54))),
                                  ]),
                                ),
                                const Icon(Icons.play_circle_outline_rounded, color: Colors.white54),
                              ]),
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ]),
        ),
      ]),
    );
  }
}

// ============================ 3) لوحة التحكم (Launcher) ============================

class _LauncherHome extends StatelessWidget {
  final ClassicHome h;
  const _LauncherHome(this.h);

  @override
  Widget build(BuildContext context) {
    final box = Hive.box('settings');
    final server = box.get('last_server_name') as String?;
    final last = _lastChannel() ?? (h.items.isNotEmpty ? h.items.first : null);

    Widget tile(IconData icon, String label, int hue, VoidCallback f, {bool big = false}) => _Fx(
          radius: 20,
          onTap: f,
          builder: (focused) => Container(
            decoration: BoxDecoration(
              gradient: LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: <Color>[
                HSLColor.fromAHSL(1, hue.toDouble(), .65, .45).toColor(),
                HSLColor.fromAHSL(1, ((hue + 40) % 360).toDouble(), .60, .22).toColor(),
              ]),
            ),
            padding: const EdgeInsets.all(16),
            child: Column(mainAxisAlignment: MainAxisAlignment.center, children: <Widget>[
              Icon(icon, size: big ? 56 : 38, color: Colors.white),
              const SizedBox(height: 8),
              Text(label, textAlign: TextAlign.center, maxLines: 2, overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: big ? 20 : 14, fontWeight: FontWeight.bold)),
            ]),
          ),
        );

    final tiles = <Widget>[
      tile(Icons.live_tv_rounded, t('البث المباشر'), 265, () => h.onSection('البث المباشر'), big: true),
      tile(Icons.movie_rounded, t('الأفلام'), 20, () => h.onSection('الأفلام')),
      tile(Icons.video_library_rounded, t('المسلسلات'), 190, () => h.onSection('المسلسلات')),
      tile(Icons.radio_rounded, t('الراديو'), 140, () => _openRadio(context)),
      tile(Icons.download_rounded, t('التنزيلات'), 330, () => _openDownloads(context)),
      tile(Icons.dns_rounded, t('سيرفر'), 210, h.onServer),
      tile(Icons.settings_rounded, t('الإعدادات'), 50, h.onSettings),
      tile(Icons.refresh_rounded, t('إعادة تحميل'), 160, h.onReload),
      tile(Icons.logout_rounded, t('خروج'), 0, h.onExit),
    ];

    return _Shell(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 10, 20, 10),
        child: Column(children: <Widget>[
          Row(children: <Widget>[
            Image.asset('assets/logo.png', height: 52),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: <Widget>[
                const Text('ANES TV', style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
                if (server != null) Text(server, style: const TextStyle(fontSize: 12, color: Colors.white60)),
              ]),
            ),
            const _Clock(),
          ]),
          const SizedBox(height: 12),
          Expanded(
            child: LayoutBuilder(builder: (context, c) {
              final wide = c.maxWidth >= 760;
              final grid = GridView.count(
                crossAxisCount: wide ? 3 : 3,
                mainAxisSpacing: 12,
                crossAxisSpacing: 12,
                childAspectRatio: wide ? 1.25 : 1.0,
                children: tiles,
              );
              if (!wide) {
                return Column(children: <Widget>[
                  _PreviewCard(h, last, height: 170),
                  const SizedBox(height: 12),
                  Expanded(child: grid),
                ]);
              }
              return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: <Widget>[
                Expanded(flex: 5, child: Align(alignment: Alignment.topCenter, child: _PreviewCard(h, last, height: 330))),
                const SizedBox(width: 18),
                Expanded(flex: 6, child: grid),
              ]);
            }),
          ),
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: Text('v${AppConfig.version}', style: const TextStyle(color: Colors.white54, fontSize: 12)),
          ),
        ]),
      ),
    );
  }
}
