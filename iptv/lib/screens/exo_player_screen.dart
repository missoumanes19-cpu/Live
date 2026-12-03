import 'dart:async';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:video_player/video_player.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import '../services/download_manager.dart';
import '../services/epg_service.dart';
import '../services/iptv_service.dart';
import '../services/parental_control.dart';
import '../services/player_diagnostics.dart';
import '../services/stalker_service.dart';
import '../services/privacy.dart';
import '../services/player_launcher.dart';
import '../services/subtitle_file.dart';
import '../services/smart_subtitle_preloader.dart';
import '../services/subtitle_translator.dart';
import '../state/app_settings.dart';
import '../state/library_state.dart';
import '../widgets/art.dart';
import 'player_screen.dart';

/// المشغّل الداخلي 2: ExoPlayer (Media3) عبر حزمة video_player.
/// يطابق المشغّل الداخلي 1 في الواجهة والتحكم والريموت والقنوات والـ EPG والاسترجاع،
/// ويختلف فقط فيما يخصّ المحرك: لا ترجمة/صوت مدمجان ولا اختيار جودة ولا فك تشفير (يدعم ملفات الترجمة الخارجية).
class ExoPlayerScreen extends StatefulWidget {
  final Channel channel;
  final bool isLive;
  final List<Channel> playlist; // لتبديل القنوات بالريموت
  final List<String> subtitles; // ملفات ترجمة خارجية (للتنزيلات)
  final String? downloadId; // يُمرَّر عند تشغيل ملف محمّل
  final ValueChanged<Channel>? onChannelChanged;

  const ExoPlayerScreen({
    super.key,
    required this.channel,
    this.isLive = true,
    this.playlist = const [],
    this.subtitles = const [],
    this.downloadId,
    this.onChannelChanged,
  });

  @override
  State<ExoPlayerScreen> createState() => _ExoPlayerScreenState();
}

class _ExoPlayerScreenState extends State<ExoPlayerScreen> {
  late final LibraryState _lib;
  late final AppSettings _cfg;
  final _focus = FocusNode();
  final _fits = [BoxFit.contain, BoxFit.cover, BoxFit.fill, BoxFit.scaleDown, BoxFit.contain, BoxFit.contain];
  final _fitNames = ['احتواء', 'ملء الشاشة', 'تمديد', 'الحجم الأصلي', '16:9', '4:3'];
  final _ratios = <double?>[null, null, null, null, 16 / 9, 4 / 3];
  final _rates = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0];

  VideoPlayerController? _vc;
  late Channel _ch;
  int _index = 0, _fit = 0, _attempt = 0, _sleepMin = 0, _lastSec = -1;

  List<String> _urls = [];
  bool _buffering = true, _disposed = false, _historyAdded = false, _overlay = true;
  bool _playing = true, _drag = false, _showList = false;
  String? _error, _note, _osd;
  String _numBuf = '';
  Duration _pos = Duration.zero, _dur = Duration.zero;
  double _dragVal = 0, _volume = 100, _rate = 1.0, _dtX = 0;
  double _dim = 0; // تعتيم الشاشة داخل المشغّل (0 = بدون تعتيم، 0.8 = أقصى)
  bool _muted = false;
  int? _vw, _vh;
  ScrollController? _listCtrl;
  bool _stats = false;
  Timer? _statsTimer;
  String _statsText = '';
  SubtitleTranslator? _translator;
  bool _preBusy = false, _preCancel = false;
  double _prePct = 0;
  double _subSize = 22;
  int _subColor = 0xFFFFFFFF, _subBg = 0x99000000;
  bool _trOn = false;
  String? _trText;
  String _trSrc = '';
  Timer? _hideTimer, _numTimer, _sleepTimer, _osdTimer, _retryTimer;

  // ---- محرّك المراقبة والاسترجاع (نفس سياسة المشغّل 1) ----
  final _policy = ReconnectPolicy();
  PlayerDiagnosis? _diag;
  Timer? _watchdog, _switchTimer, _netTimer;
  int _gen = 0, _errGen = -1, _lastSaved = 0, _progressTicks = 0, _stillTicks = 0;
  bool _handling = false, _everHealthy = false, _behindLive = false;
  DateTime? _bufferingSince, _pausedAt, _netWaitSince;
  Duration _tickPos = const Duration(seconds: -1);
  Duration? _pendingResume;
  double _swipeDx = 0;
  bool _volSide = true;

  // ---- ملف الترجمة الخارجي ----
  List<Cue> _cues = [];
  String _subLine = '';

  bool get _seekable => !widget.isLive && _dur.inMilliseconds > 0;
  bool get _liveLike => widget.isLive || (!_seekable && _everHealthy);

  @override
  void initState() {
    super.initState();
    _lib = context.read<LibraryState>();
    _cfg = context.read<AppSettings>();
    _ch = widget.channel;
    final i = widget.playlist.indexWhere((c) => c.url == _ch.url);
    _index = i < 0 ? 0 : i;
    _fit = _cfg.fit.clamp(0, _fits.length - 1).toInt();
    _subSize = _cfg.subSize;
    _subColor = _cfg.subColor;
    _subBg = _cfg.subBg;
    _urls = _candidates(_ch.url);
    WakelockPlus.enable();
    _showOverlayBriefly();
    _watchdog = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
    _openCurrent();
    // Smart Preload runs beside video startup; missing subtitles never block playback.
    if (!widget.isLive && widget.subtitles.isEmpty && widget.downloadId == null && _cfg.smartSubs) {
      _autoPrepareSubtitle();
    }
  }

  Future<void> _autoPrepareSubtitle() async {
    try {
      final path = await SmartSubtitlePreloader.prepare(_ch, isCancelled: () => _disposed || !mounted);
      if (path == null || _disposed || !mounted) return;
      if (_cues.isNotEmpty) return; // المستخدم حمّل ترجمة بنفسه: لا نستبدلها
      await _loadSubtitleFile(path); // إرفاق متأخر دون إعادة تشغيل
    } catch (_) { /* فشل الترجمة لا يوقف الفيديو */ }
  }

  /// روابط Xtream المباشرة: جرّب .ts ثم .m3u8 (أو العكس) عند الفشل
  List<String> _candidates(String url) {
    final out = <String>[url];
    final m = RegExp(r'^(.*/live/[^/]+/[^/]+/\d+)\.(ts|m3u8)$').firstMatch(url);
    if (m != null) {
      out.add('${m[1]}.${m[2] == 'ts' ? 'm3u8' : 'ts'}');
      final pref = _cfg.liveFormat;
      if (pref != 'auto') {
        out.sort((a, b) => (b.endsWith('.$pref') ? 1 : 0).compareTo(a.endsWith('.$pref') ? 1 : 0));
      }
    }
    return out;
  }

  // ---------- فتح البث ----------
  Future<void> _openCurrent() async {
    if (_disposed || !mounted) return;
    _retryTimer?.cancel();
    _netTimer?.cancel();
    final gen = ++_gen;
    _bufferingSince = DateTime.now();
    _pausedAt = null;
    _behindLive = false;
    _everHealthy = false;
    _progressTicks = 0;
    _stillTicks = 0;
    _tickPos = const Duration(seconds: -1);
    final old = _vc;
    old?.removeListener(_onTick);
    setState(() {
      _vc = null;
      _buffering = true;
      _error = null;
      _pos = Duration.zero;
      _dur = Duration.zero;
      _vw = null;
      _vh = null;
    });
    // ننتظر إزالة الودجت القديم من الشجرة قبل التخلص من المتحكم
    await WidgetsBinding.instance.endOfFrame;
    try {
      await old?.dispose();
    } catch (_) {}
    if (_disposed || !mounted || gen != _gen) return;

    final resume = widget.isLive ? Duration.zero : (_pendingResume ?? _lib.resumePosition(_ch.id));
    _pendingResume = null;
    String url;
    try {
      url = await resolveStreamUrl(_urls[_attempt]); // روابط Stalker المؤقتة تُحلّ عند كل فتح
    } catch (e) {
      if (gen == _gen) _handleFailure('$e');
      return;
    }
    if (_disposed || gen != _gen) return;
    final VideoPlayerController c = url.toLowerCase().startsWith('http')
        ? VideoPlayerController.networkUrl(
            Uri.parse(url),
            httpHeaders: kHttpHeaders,
            formatHint: url.toLowerCase().contains('.m3u8') ? VideoFormat.hls : null,
          )
        : VideoPlayerController.file(File(url));
    try {
      await c.initialize();
      if (_disposed || !mounted || gen != _gen) {
        await c.dispose();
        return;
      }
      if (resume > Duration.zero && resume < c.value.duration) await c.seekTo(resume);
      await c.setVolume(_muted ? 0.0 : _volume / 100);
      await c.setPlaybackSpeed(_rate);
      c.addListener(_onTick);
      await c.play();
      if (_disposed || !mounted || gen != _gen) {
        c.removeListener(_onTick);
        await c.dispose();
        return;
      }
      setState(() => _vc = c);
      if (widget.subtitles.isNotEmpty && _cues.isEmpty) {
        // نفضّل النسخة العربية (…_ar_…) ثم آخر ملف مضاف
        final sp = widget.subtitles.lastWhere((p) => p.split(RegExp(r'[\\/]')).last.contains('_ar_'),
            orElse: () => widget.subtitles.last);
        try {
          await _loadSubtitleFile(sp);
        } catch (_) {}
      }
      if (!_historyAdded) {
        _historyAdded = true;
        _lib.addHistory(_ch);
      }
    } catch (e) {
      try {
        await c.dispose();
      } catch (_) {}
      if (gen == _gen) _handleFailure('$e');
    }
  }

  /// يُستدعى عند كل تغيّر في حالة المتحكم (الموضع، التخزين، الخطأ...)
  void _onTick() {
    final c = _vc;
    if (c == null || _disposed || !mounted) return;
    final v = c.value;
    if (v.hasError) {
      if (_errGen != _gen) {
        _errGen = _gen;
        _handleFailure(v.errorDescription ?? 'playback error');
      }
      return;
    }
    if (!v.isInitialized) return;
    var changed = false;
    _pos = v.position;
    if (v.duration != _dur) {
      final was = _seekable;
      _dur = v.duration;
      if (was != _seekable) changed = true;
    }
    if (v.isPlaying != _playing) {
      if (widget.isLive) {
        if (!v.isPlaying) {
          _pausedAt ??= DateTime.now();
        } else {
          final pa = _pausedAt;
          _pausedAt = null;
          // بعد توقف طويل على بث مباشر نصبح خلف البث الحالي
          if (pa != null && DateTime.now().difference(pa) > const Duration(seconds: 8)) _behindLive = true;
        }
      }
      _playing = v.isPlaying;
      if (v.isPlaying && _error != null) _error = null;
      changed = true;
    }
    if (v.isBuffering != _buffering) {
      if (v.isBuffering) {
        _bufferingSince ??= DateTime.now();
      } else {
        _bufferingSince = null;
      }
      _buffering = v.isBuffering;
      changed = true;
    }
    final w = v.size.width.round(), h = v.size.height.round();
    if (w > 0 && (w != _vw || h != _vh)) {
      _vw = w;
      _vh = h;
      changed = true;
    }
    if (_seekable && (_pos.inSeconds - _lastSaved >= 5 || _pos.inSeconds < _lastSaved)) {
      _lastSaved = _pos.inSeconds;
      _lib.savePosition(_ch.id, _pos);
    }
    final line = _cueAt(_pos);
    if (line != _subLine) {
      _subLine = line;
      changed = true;
      if (_trOn) _onSubText(line);
    }
    if (_overlay && !_drag && _pos.inSeconds != _lastSec) {
      _lastSec = _pos.inSeconds;
      changed = true;
    }
    if (changed) setState(() {});
  }

  // ---------- الاسترجاع ----------
  void _onError(String e) => _handleFailure(e);

  /// قلب الاسترجاع: تشخيص ← رابط بديل ← انتظار الشبكة ← إعادة اتصال محدودة ← رسالة خطأ
  Future<void> _handleFailure(String raw) async {
    if (_disposed || !mounted || raw.isEmpty || _handling) return;
    if ((_retryTimer?.isActive ?? false) || (_netTimer?.isActive ?? false)) return; // معالجة جارية
    _handling = true;
    final gen = _gen;
    PlayerDiagnosis d;
    try {
      d = await diagnosePlayerError(raw, _urls[_attempt]);
    } catch (_) {
      d = classifyPlayerError(raw);
    }
    _handling = false;
    if (_disposed || !mounted || gen != _gen) return;
    _diag = d;

    // 1) رابط بديل (.ts ↔ .m3u8) ما لم تكن المشكلة في الشبكة
    if (_attempt + 1 < _urls.length && d.kind != PlayerFailure.networkUnavailable) {
      _attempt++;
      setState(() => _note = '${t('جارٍ تجربة رابط بديل')} ${_attempt + 1}/${_urls.length}');
      _openCurrent();
      return;
    }
    // 2) لا إنترنت: ننتظر عودته دون استهلاك محاولات الاتصال
    if (d.kind == PlayerFailure.networkUnavailable) {
      _waitForNetwork(d);
      return;
    }
    // 3) إعادة اتصال بتأخير متزايد وعدد محدود
    final delay = d.retryable ? _policy.next() : null;
    if (delay == null) {
      _giveUp(d);
      return;
    }
    if (!widget.isLive && _pos > Duration.zero) _pendingResume = _pos; // نكمل من نفس الموضع
    setState(() {
      _buffering = true;
      _note = '${d.title} — ${t('إعادة الاتصال')} (${_policy.attempt}/${_policy.max})...';
    });
    _retryTimer?.cancel();
    _retryTimer = Timer(delay, () {
      if (!_disposed && mounted) {
        _attempt = 0;
        _openCurrent();
      }
    });
  }

  /// مراقب يعمل كل ثانية: تعليق التخزين وتوقف التقدّم، وتصفير العدّادات عند الاستقرار
  void _tick() {
    if (_disposed || !mounted) return;
    if (_error != null || _preBusy) return;
    if (_handling || (_retryTimer?.isActive ?? false) || (_netTimer?.isActive ?? false)) return;
    final now = DateTime.now();
    final moved = _pos != _tickPos;
    _tickPos = _pos;
    if (moved) {
      _stillTicks = 0;
      if (_playing) _progressTicks++;
    } else {
      _stillTicks++;
    }
    // مؤشر التحميل عالق مع أن الفيديو يتقدّم
    if (_buffering && moved && _progressTicks >= 2) {
      _bufferingSince = null;
      setState(() => _buffering = false);
    }
    if (_progressTicks >= 3) {
      _everHealthy = true;
      if (_note != null) setState(() => _note = null);
    }
    if (_progressTicks >= 8) _policy.reset();
    final bs = _bufferingSince;
    if (_buffering && bs != null) {
      final limit = _everHealthy ? (_liveLike ? 15 : 25) : 30;
      if (now.difference(bs).inSeconds >= limit) {
        _bufferingSince = now;
        _handleFailure('timeout: buffering did not finish');
        return;
      }
    }
    final stillLimit = _liveLike ? 10 : 20;
    if (_playing && !_buffering && _everHealthy && _stillTicks >= stillLimit) {
      _stillTicks = 0;
      _handleFailure('stalled: playback position is not advancing');
    }
  }

  void _reload() {
    _switchTimer?.cancel();
    _policy.reset();
    _attempt = 0;
    _handling = false;
    if (!widget.isLive && _pos > Duration.zero) _pendingResume = _pos;
    _flash(t('إعادة تحميل البث'));
    _openCurrent();
  }

  /// العودة لموضع البث المباشر الحالي
  void _goLive() {
    _behindLive = false;
    if (_dur > const Duration(seconds: 10)) {
      _vc?.seekTo(_dur - const Duration(seconds: 2));
      if (!_playing) _vc?.play();
      _flash('LIVE');
    } else {
      _reload(); // فتح البث من جديد يبدأ من الحافة الحية
    }
  }

  /// يستبدل هذه الشاشة بالمشغّل الداخلي 1 (media_kit)
  void _openInternal1() {
    Navigator.of(context).pushReplacement(MaterialPageRoute(
      builder: (_) => PlayerScreen(
        channel: _ch,
        isLive: widget.isLive,
        playlist: widget.playlist,
        subtitles: widget.subtitles,
        downloadId: widget.downloadId,
        onChannelChanged: widget.onChannelChanged,
      ),
    ));
  }

  // ---------- تبديل القنوات ----------
  void _switchTo(int i) {
    final pl = widget.playlist;
    if (i < 0 || i >= pl.length) return;
    if (context.read<ParentalControl>().isLocked(pl[i].group)) {
      setState(() => _note = '🔒 ${pl[i].group}');
      return;
    }
    _index = i;
    _ch = pl[i];
    _urls = _candidates(_ch.url);
    _attempt = 0;
    _policy.reset();
    _historyAdded = false;
    _handling = false;
    _retryTimer?.cancel();
    _netTimer?.cancel();
    _vw = null;
    _vh = null;
    _cues = [];
    _subLine = '';
    _trText = null;
    _trSrc = '';
    widget.onChannelChanged?.call(_ch);
    _showOverlayBriefly();
    _flash('${i + 1}  ${_ch.name}');
    setState(() {
      _buffering = true;
      _error = null;
      _note = null;
    });
    // تأخير بسيط: عند التنقل السريع بين القنوات نفتح الأخيرة فقط (بدون تراكم اتصالات)
    _switchTimer?.cancel();
    _switchTimer = Timer(const Duration(milliseconds: 250), () {
      if (_disposed || !mounted) return;
      _openCurrent();
    });
  }

  // ---------- أدوات التحكم ----------
  void _togglePlay() {
    final c = _vc;
    if (c == null) return;
    if (c.value.isPlaying) {
      c.pause();
    } else {
      c.play();
    }
  }

  void _seekBy(int sec) {
    if (!_seekable) return;
    var target = _pos + Duration(seconds: sec);
    if (target < Duration.zero) target = Duration.zero;
    if (target > _dur) target = _dur;
    _vc?.seekTo(target);
    _flash(sec < 0 ? '⏪ ${-sec}s' : '${sec}s ⏩');
    _showOverlayBriefly();
  }

  void _changeVolume(double delta) {
    _muted = false;
    _volume = (_volume + delta).clamp(0.0, 100.0).toDouble();
    _vc?.setVolume(_volume / 100);
    _flash('🔊 ${_volume.round()}%');
  }

  Future<void> _applySubStyle() async {}

  // ---------- الترجمة الخارجية ----------
  Future<void> _loadSubtitleFile(String path) async {
    final ext = path.split('.').last.toLowerCase();
    final bytes = await File(path).readAsBytes();
    final cues = parseSubtitle(decodeSubtitle(bytes), ext == 'sub' ? 'srt' : ext);
    if (cues.isEmpty) throw Exception('empty');
    _cues = extendShortCues(cues); // يرتّب ويمدّ الأسطر القصيرة جداً لتُقرأ
    _subLine = '';
    _trText = null;
    _trSrc = '';
    if (mounted) setState(() {});
  }

  /// نص السطر الظاهر عند الموضع [p] (بحث ثنائي ثم فحص الأسطر المتداخلة)
  String _cueAt(Duration p) {
    if (_cues.isEmpty) return '';
    var lo = 0, hi = _cues.length - 1, idx = -1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      if (_cues[mid].start <= p) {
        idx = mid;
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    for (var i = idx; i >= 0 && i > idx - 3; i--) {
      if (p < _cues[i].end) return _cues[i].text.replaceAll(RegExp(r'<[^>]+>'), '').trim();
    }
    return '';
  }

  Future<void> _toggleTranslate() async {
    if (_trOn) {
      setState(() {
        _trOn = false;
        _trText = null;
      });
      _flash(t('إيقاف التعريب'));
      return;
    }
    if (_cues.isEmpty) {
      _flash(t('لا توجد ترجمة في هذا الفيديو — أضف ملف ترجمة'));
      return;
    }
    _translator ??= SubtitleTranslator(target: currentSubLang());
    if (!mounted) return;
    setState(() => _trOn = true);
    _trSrc = '';
    _onSubText(_subLine);
    _flash(t('تعريب الترجمة: تشغيل'));
  }

  Future<void> _pickSubtitle() async {
    final r = await FilePicker.platform.pickFiles(type: FileType.any);
    final path = r?.files.single.path;
    if (path == null || !mounted) return;
    final ext = path.split('.').last.toLowerCase();
    if (!const ['srt', 'vtt', 'ass', 'ssa', 'sub'].contains(ext)) {
      _flash(t('صيغة الترجمة غير مدعومة'));
      return;
    }
    var use = path;
    final id = widget.downloadId;
    if (id != null) use = await context.read<DownloadManager>().addSubtitle(id, path);
    try {
      await _loadSubtitleFile(use);
      _trOn = false;
      _flash(t('تمت إضافة الترجمة'));
    } catch (_) {
      _flash(t('تعذر تحميل الترجمة'));
    }
  }

  void _tracksSheet() {
    showModalBottomSheet(
      context: context,
      backgroundColor: kCard,
      isScrollControlled: true,
      builder: (c) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            if (!widget.isLive)
              ListTile(
                dense: true,
                leading: const Icon(Icons.auto_fix_high_rounded),
                title: Text(t('ترجمة ملف الترجمة كاملاً قبل التشغيل')),
                onTap: () {
                  Navigator.pop(c);
                  _preTranslate();
                },
              ),
            if (!widget.isLive)
              ListTile(
                dense: true,
                leading: const Icon(Icons.upload_file_rounded),
                title: Text(t('إضافة ملف ترجمة')),
                onTap: () {
                  Navigator.pop(c);
                  _pickSubtitle();
                },
              ),
            Padding(
              padding: const EdgeInsets.all(14),
              child: Text(t('الترجمة'), style: const TextStyle(fontWeight: FontWeight.bold)),
            ),
            ListTile(
              dense: true,
              leading: const Icon(Icons.subtitles_off_rounded, size: 20),
              title: Text(t('إيقاف الترجمة')),
              trailing: _cues.isEmpty ? const Icon(Icons.check) : null,
              onTap: () {
                setState(() {
                  _cues = [];
                  _subLine = '';
                  _trOn = false;
                  _trText = null;
                });
                Navigator.pop(c);
              },
            ),
            for (final p in widget.subtitles)
              ListTile(
                dense: true,
                leading: const Icon(Icons.subtitles_rounded, size: 20),
                title: Text(p.split(RegExp(r'[\\/]')).last, maxLines: 1, overflow: TextOverflow.ellipsis),
                onTap: () async {
                  Navigator.pop(c);
                  try {
                    await _loadSubtitleFile(p);
                  } catch (_) {
                    _flash(t('تعذر تحميل الترجمة'));
                  }
                },
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
              child: Text(
                t('ExoPlayer لا يعرض الترجمة ولا المسارات الصوتية المدمجة في الفيديو؛ أضف ملف ترجمة'),
                style: const TextStyle(color: Colors.white54, fontSize: 11),
              ),
            ),
          ],
        ),
      ),
    ).then((_) => _focus.requestFocus());
  }

  // ---------- معلومات وإحصائيات ----------
  String _bufferAhead() {
    final v = _vc?.value;
    if (v == null || v.buffered.isEmpty) return '-';
    return '${((v.buffered.last.end - v.position).inMilliseconds / 1000).toStringAsFixed(1)} s';
  }

  Future<void> _infoSheet() async {
    _hideTimer?.cancel();
    final type = widget.isLive ? t('بث مباشر') : (_seekable ? t('فيديو (VOD)') : t('بث بدون مدة'));
    final rows = <MapEntry<String, String>>[
      MapEntry(t('القناة'), _ch.name),
      MapEntry(t('الرابط'), shownUrl(_urls[_attempt])),
      MapEntry(t('النوع'), type),
      MapEntry(t('المحرك'), 'ExoPlayer (Media3)'),
      MapEntry(t('الفيديو'), '${_vw ?? '-'}x${_vh ?? '-'}'),
      MapEntry(t('المدة'), _seekable ? _fmt(_dur) : '-'),
      MapEntry(t('التخزين المؤقت'), _bufferAhead()),
      MapEntry(t('سرعة التشغيل'), '${_rate}x'),
      MapEntry(t('إعادة الاتصال'), '${_policy.attempt}/${_policy.max}'),
    ];
    if (!mounted) return;
    await showModalBottomSheet(
      context: context,
      backgroundColor: kCard,
      isScrollControlled: true,
      builder: (c) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.symmetric(vertical: 8),
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              child: Text(t('معلومات البث'), style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
            ),
            for (final r in rows)
              ListTile(
                dense: true,
                title: Text(r.key, style: const TextStyle(color: Colors.white54, fontSize: 12)),
                subtitle: SelectableText(r.value, style: const TextStyle(color: Colors.white, fontSize: 13)),
              ),
          ],
        ),
      ),
    );
    if (mounted && !_showList) _showOverlayBriefly();
    _focus.requestFocus();
  }

  void _toggleStats() {
    setState(() => _stats = !_stats);
    _statsTimer?.cancel();
    if (_stats) {
      _pollStats();
      _statsTimer = Timer.periodic(const Duration(seconds: 1), (_) => _pollStats());
    }
  }

  void _pollStats() {
    if (!mounted || !_stats) return;
    setState(() => _statsText = 'Engine: ExoPlayer (Media3)\n'
        'Res: ${_vw ?? '-'}x${_vh ?? '-'}   Speed: ${_rate}x\n'
        'Buffer: ${_bufferAhead()}   Retries: ${_policy.attempt}/${_policy.max}');
  }

  // ---------- القائمة ----------
  void _menu() {
    final fav = _lib.isFavorite(_ch.id);
    showModalBottomSheet(
      context: context,
      backgroundColor: kCard,
      builder: (c) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(
              leading: Icon(fav ? Icons.star : Icons.star_border),
              title: Text(fav ? t('أزيلت من المفضلة') : t('أضيفت إلى المفضلة')),
              onTap: () {
                _lib.toggleFavorite(_ch);
                Navigator.pop(c);
              },
            ),
            if (widget.isLive && widget.playlist.length > 1)
              ListTile(
                leading: const Icon(Icons.format_list_numbered),
                title: Text(t('قائمة القنوات')),
                onTap: () {
                  Navigator.pop(c);
                  _openList();
                },
              ),
            if (!widget.isLive && widget.downloadId == null)
              ListTile(
                leading: const Icon(Icons.download_rounded),
                title: Text(t('تحميل للمشاهدة بدون إنترنت')),
                onTap: () {
                  Navigator.pop(c);
                  _download();
                },
              ),
            if (!widget.isLive)
              ListTile(
                leading: const Icon(Icons.auto_fix_high_rounded),
                title: Text(t('ترجمة ملف الترجمة كاملاً قبل التشغيل')),
                onTap: () {
                  Navigator.pop(c);
                  _preTranslate();
                },
              ),
            ListTile(
              leading: const Icon(Icons.speed_rounded),
              title: Text(t('إحصائيات التشغيل')),
              onTap: () {
                Navigator.pop(c);
                _toggleStats();
              },
            ),
            ListTile(
              leading: const Icon(Icons.info_outline_rounded),
              title: Text(t('معلومات البث')),
              onTap: () {
                Navigator.pop(c);
                _infoSheet();
              },
            ),
            ListTile(
              leading: const Icon(Icons.refresh_rounded),
              title: Text(t('إعادة تحميل البث')),
              onTap: () {
                Navigator.pop(c);
                _reload();
              },
            ),
            ListTile(
              leading: const Icon(Icons.text_fields_rounded),
              title: Text(t('حجم الترجمة وألوانها')),
              onTap: () {
                Navigator.pop(c);
                _styleSheet();
              },
            ),
            ListTile(
              leading: const Icon(Icons.translate),
              title: Text(_trOn ? t('إيقاف التعريب') : t('تعريب الترجمة')),
              onTap: () {
                Navigator.pop(c);
                _toggleTranslate();
              },
            ),
            ListTile(
              leading: const Icon(Icons.subtitles),
              title: Text(t('الترجمة')),
              onTap: () {
                Navigator.pop(c);
                _tracksSheet();
              },
            ),
            ListTile(
              leading: const Icon(Icons.aspect_ratio),
              title: Text('${t('نسبة العرض')}: ${t(_fitNames[_fit])}'),
              onTap: () {
                Navigator.pop(c);
                _aspectSheet();
              },
            ),
            ListTile(
              leading: const Icon(Icons.bedtime),
              title: Text(_sleepMin == 0 ? t('مؤقّت النوم') : '${t('مؤقّت النوم')}: $_sleepMin'),
              onTap: () {
                Navigator.pop(c);
                _cycleSleep();
              },
            ),
            ListTile(
              leading: const Icon(Icons.play_circle_outline_rounded),
              title: Text(t('مشغّل داخلي 1')),
              onTap: () {
                Navigator.pop(c);
                _openInternal1();
              },
            ),
            ListTile(
              leading: const Icon(Icons.open_in_new_rounded),
              title: const Text('MX Player'),
              onTap: () async {
                Navigator.pop(c);
                final opened = await openPlayer(context, _ch,
                    live: widget.isLive, playlist: widget.playlist,
                    player: 'mx', fallbackToInternal: false);
                if (opened && mounted) _vc?.pause();
              },
            ),
          ],
        ),
      ),
    ).then((_) => _focus.requestFocus());
  }

  String? get _quality {
    final h = _vh;
    if (h == null || h <= 0) return null;
    final label = h >= 2000 ? '4K' : h >= 1000 ? 'FHD' : h >= 700 ? 'HD' : 'SD';
    return '$label ${_vw ?? ''}x$h';
  }

  @override
  void dispose() {
    _disposed = true;
    _hideTimer?.cancel();
    _numTimer?.cancel();
    _sleepTimer?.cancel();
    _osdTimer?.cancel();
    _statsTimer?.cancel();
    _retryTimer?.cancel();
    _switchTimer?.cancel();
    _watchdog?.cancel();
    _netTimer?.cancel();
    _trHold?.cancel();
    _focus.dispose();
    _listCtrl?.dispose();
    _translator?.flush();
    if (_seekable) _lib.savePosition(_ch.id, _pos);
    final c = _vc;
    if (c != null) {
      c.removeListener(_onTick);
      try {
        unawaited(c.dispose().catchError((_) {}));
      } catch (_) {}
    }
    WakelockPlus.disable();
    super.dispose();
  }

  /// عرض الفيديو حسب وضع النسبة المختار
  Widget _video(VideoPlayerController? c) {
    if (c == null || !c.value.isInitialized) return const SizedBox.shrink();
    final size = c.value.size;
    final w = size.width <= 0 ? 16.0 : size.width;
    final h = size.height <= 0 ? 9.0 : size.height;
    final ratio = _ratios[_fit];
    if (ratio != null) {
      return Center(child: AspectRatio(aspectRatio: ratio, child: VideoPlayer(c)));
    }
    return SizedBox.expand(
      child: FittedBox(
        fit: _fits[_fit],
        clipBehavior: Clip.hardEdge,
        child: SizedBox(width: w, height: h, child: VideoPlayer(c)),
      ),
    );
  }

  void _flash(String s) {
    _osdTimer?.cancel();
    if (mounted) setState(() => _osd = s);
    _osdTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) setState(() => _osd = null);
    });
  }

  void _changeBrightness(double delta) {
    _dim = (_dim - delta / 100).clamp(0.0, 0.8).toDouble();
    _flash('🔆 ${((1 - _dim) * 100).round()}%');
  }

  void _levelSheet({required bool volume}) {
    _hideTimer?.cancel();
    showModalBottomSheet(
      context: context,
      backgroundColor: kCard,
      builder: (c) => StatefulBuilder(
        builder: (c, setS) {
          final double lo = volume ? 0.0 : 20.0;
          void upd(VoidCallback f) {
            setState(f);
            setS(() {});
          }

          double current() => volume ? (_muted ? 0.0 : _volume) : (1 - _dim) * 100;

          void setLevel(double nv) {
            final v = nv.clamp(lo, 100.0).toDouble();
            upd(() {
              if (volume) {
                _volume = v;
                _muted = v == 0;
              } else {
                _dim = ((100 - v) / 100).clamp(0.0, 0.8).toDouble();
              }
            });
            if (volume) _vc?.setVolume((_muted ? 0.0 : _volume) / 100);
          }

          final cur = current().clamp(lo, 100.0).toDouble();
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 14),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(volume ? Icons.volume_up_rounded : Icons.brightness_6_rounded,
                          color: kAccent3),
                      const SizedBox(width: 10),
                      Text(
                        volume ? t('مستوى الصوت') : t('سطوع الشاشة'),
                        style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
                      ),
                      const Spacer(),
                      if (volume)
                        IconButton(
                          tooltip: t('كتم الصوت'),
                          icon: Icon(_muted ? Icons.volume_off_rounded : Icons.volume_mute_rounded,
                              color: _muted ? kAccent2 : Colors.white),
                          onPressed: () {
                            if (_muted && _volume == 0) _volume = 50;
                            upd(() => _muted = !_muted);
                            _vc?.setVolume((_muted ? 0.0 : _volume) / 100);
                          },
                        ),
                    ],
                  ),
                  Row(
                    children: [
                      IconButton(
                        icon: Icon(volume ? Icons.volume_down_rounded : Icons.brightness_low_rounded),
                        onPressed: () => setLevel(cur - 5),
                      ),
                      Expanded(
                        child: Slider(
                          min: lo,
                          max: 100,
                          divisions: ((100 - lo) / 5).round(),
                          value: cur,
                          label: '${cur.round()}%',
                          onChanged: setLevel,
                        ),
                      ),
                      IconButton(
                        icon: Icon(volume ? Icons.volume_up_rounded : Icons.brightness_high_rounded),
                        onPressed: () => setLevel(cur + 5),
                      ),
                      SizedBox(width: 44, child: Text('${cur.round()}%', textAlign: TextAlign.end)),
                    ],
                  ),
                  if (!volume)
                    Text(
                      t('يخفّض السطوع داخل المشغّل فقط'),
                      style: const TextStyle(color: Colors.white54, fontSize: 11),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    ).whenComplete(() {
      if (mounted && !_showList) _showOverlayBriefly();
    });
  }

  void _doubleTap(double width) {
    if (widget.isLive || !_seekable) {
      _togglePlay();
      return;
    }
    _seekBy(_dtX < width / 2 ? -10 : 10);
  }

  void _optionSheet(String title, List<({String label, bool on, VoidCallback tap})> items, {String? footer}) {
    _hideTimer?.cancel();
    showModalBottomSheet(
      context: context,
      backgroundColor: kCard,
      isScrollControlled: true,
      builder: (c) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            Padding(
              padding: const EdgeInsets.all(14),
              child: Text(title, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
            ),
            for (final it in items)
              ListTile(
                dense: true,
                title: Text(it.label),
                trailing: it.on ? const Icon(Icons.check) : null,
                onTap: () {
                  Navigator.pop(c);
                  it.tap();
                },
              ),
            if (footer != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                child: Text(footer, style: const TextStyle(color: Colors.white54, fontSize: 11)),
              ),
          ],
        ),
      ),
    ).whenComplete(() {
      if (mounted && !_showList) _showOverlayBriefly();
      _focus.requestFocus();
    });
  }

  void _speedSheet() => _optionSheet(t('سرعة التشغيل'), [
        for (final r in _rates)
          (
            label: '${r}x',
            on: r == _rate,
            tap: () {
              setState(() => _rate = r);
              _vc?.setPlaybackSpeed(r);
              _flash('${r}x');
            }
          ),
      ]);

  void _aspectSheet() => _optionSheet(t('نسبة العرض'), [
        for (var i = 0; i < _fits.length; i++)
          (
            label: t(_fitNames[i]),
            on: i == _fit,
            tap: () {
              setState(() => _fit = i);
              _flash(t(_fitNames[i]));
            }
          ),
      ]);

  void _openList() {
    if (widget.playlist.length < 2) {
      _showOverlayBriefly();
      return;
    }
    _listCtrl?.dispose();
    _listCtrl = ScrollController(
      initialScrollOffset: (_index * 44.0 - 120).clamp(0.0, double.infinity).toDouble(),
    );
    setState(() => _showList = true);
    _hideTimer?.cancel();
  }

  void _showOverlayBriefly() {
    _hideTimer?.cancel();
    if (mounted) setState(() => _overlay = true);
    _hideTimer = Timer(const Duration(seconds: 5), () {
      if (mounted && !_drag) setState(() => _overlay = false);
    });
  }

  void _toggleOverlay() {
    if (_showList) {
      setState(() => _showList = false);
      return;
    }
    if (_overlay) {
      _hideTimer?.cancel();
      setState(() => _overlay = false);
    } else {
      _showOverlayBriefly();
    }
  }

  void _cycleSleep() {
    const opts = [0, 15, 30, 60, 90];
    _sleepMin = opts[(opts.indexOf(_sleepMin) + 1) % opts.length];
    _sleepTimer?.cancel();
    if (_sleepMin > 0) {
      _sleepTimer = Timer(Duration(minutes: _sleepMin), () {
        if (mounted) Navigator.pop(context);
      });
    }
    setState(() => _note = _sleepMin == 0 ? t('مؤقّت النوم') : '${t('مؤقّت النوم')}: $_sleepMin');
  }

  void _digit(String d) {
    _numBuf = _numBuf.length >= 4 ? d : _numBuf + d;
    setState(() {});
    _numTimer?.cancel();
    _numTimer = Timer(const Duration(milliseconds: 1500), () {
      if (!mounted) return;
      final n = int.tryParse(_numBuf) ?? 0;
      setState(() => _numBuf = '');
      if (n >= 1 && n <= widget.playlist.length) _switchTo(n - 1);
    });
  }

  void _step(int dir) {
    final pl = widget.playlist;
    if (pl.length < 2) return;
    final pc = context.read<ParentalControl>();
    var i = _index;
    for (var n = 0; n < pl.length; n++) {
      i = (i + dir + pl.length) % pl.length;
      if (!pc.isLocked(pl[i].group)) {
        _switchTo(i);
        return;
      }
    }
  }

  Future<void> _download() async {
    final ok = await context.read<DownloadManager>().enqueue(_ch);
    _flash(ok ? t('بدأ التحميل') : t('هذا الرابط لا يدعم التحميل'));
  }

  void _giveUp(PlayerDiagnosis d) {
    if (_disposed || !mounted) return;
    _retryTimer?.cancel();
    _netTimer?.cancel();
    setState(() {
      _buffering = false;
      _note = null;
      _diag = d;
      _error = d.message;
    });
  }

  void _waitForNetwork(PlayerDiagnosis d) {
    _netWaitSince ??= DateTime.now();
    setState(() {
      _buffering = true;
      _note = t('لا يوجد اتصال بالإنترنت — بانتظار عودة الشبكة...');
    });
    _netTimer?.cancel();
    _netTimer = Timer.periodic(const Duration(seconds: 4), (tm) async {
      if (_disposed || !mounted) {
        tm.cancel();
        return;
      }
      final since = _netWaitSince ?? DateTime.now();
      if (DateTime.now().difference(since) > const Duration(minutes: 3)) {
        tm.cancel();
        _netWaitSince = null;
        _giveUp(d); // لا ننتظر إلى الأبد
        return;
      }
      if (await hasInternet()) {
        tm.cancel();
        _netWaitSince = null;
        if (_disposed || !mounted) return;
        _policy.reset();
        _attempt = 0;
        _openCurrent();
      }
    });
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent e) {
    if (e is! KeyDownEvent && e is! KeyRepeatEvent) return KeyEventResult.ignored;
    final k = e.logicalKey;
    final live = widget.isLive;
    if (e is KeyRepeatEvent) {
      // الضغط المستمر على اليمين/اليسار يقدّم أو يؤخّر الفيديو تباعاً (الأفلام والحلقات)
      if (!live && (k == LogicalKeyboardKey.arrowLeft || k == LogicalKeyboardKey.arrowRight)) {
        _seekBy(k == LogicalKeyboardKey.arrowLeft ? -10 : 10);
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (k == LogicalKeyboardKey.arrowUp ||
        k == LogicalKeyboardKey.channelUp ||
        k == LogicalKeyboardKey.mediaTrackNext) {
      if (live) {
        _step(1);
      } else {
        _showOverlayBriefly();
      }
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowDown ||
        k == LogicalKeyboardKey.channelDown ||
        k == LogicalKeyboardKey.mediaTrackPrevious) {
      if (live) {
        _step(-1);
      } else {
        _showOverlayBriefly();
      }
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowLeft) {
      if (live) {
        _openList();
      } else {
        _seekBy(-10);
      }
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowRight) {
      if (live) {
        _showOverlayBriefly();
      } else {
        _seekBy(10);
      }
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.mediaPlayPause) {
      _togglePlay();
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.mediaPlay) { _vc?.play(); _showOverlayBriefly(); return KeyEventResult.handled; }
    if (k == LogicalKeyboardKey.mediaPause) { _vc?.pause(); _showOverlayBriefly(); return KeyEventResult.handled; }
    if (!live && k == LogicalKeyboardKey.mediaFastForward) { _seekBy(30); return KeyEventResult.handled; }
    if (!live && k == LogicalKeyboardKey.mediaRewind) { _seekBy(-30); return KeyEventResult.handled; }
    if (k == LogicalKeyboardKey.select || k == LogicalKeyboardKey.enter ||
        k == LogicalKeyboardKey.numpadEnter || k == LogicalKeyboardKey.gameButtonA) {
      if (!live) {
        _togglePlay();
        _showOverlayBriefly();
      } else if (_overlay) {
        _menu();
      } else {
        _showOverlayBriefly();
      }
      return KeyEventResult.handled;
    }
    final label = k.keyLabel;
    if (live && label.length == 1 && '0123456789'.contains(label)) {
      _digit(label);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  String _trLast = ''; // آخر سطر أصلي غير فارغ
  DateTime? _trShownAt;
  Timer? _trHold;

  void _onSubText(String v) {
    if (!_trOn || !mounted) return;
    final src = SubtitleTranslator.clean(v);
    if (src == _trSrc) return;
    _trSrc = src;
    if (src.isEmpty) {
      _holdThenClear(); // انتهى السطر الأصلي: نُبقي الترجمة ظاهرة مدة كافية للقراءة
      return;
    }
    _trLast = src;
    _trHold?.cancel();
    _translator!.translate(src).then((r) {
      // نتجاهل الترجمة فقط إن بدأ بعدها سطر أحدث؛ إن انتهى سطرها الأصلي أثناء الانتظار نعرضها مع ذلك
      if (!mounted || !_trOn || _trLast != src) return;
      setState(() {
        _trText = r ?? src;
        _trShownAt = DateTime.now();
      });
      if (_trSrc.isEmpty) _holdThenClear();
    });
  }

  void _holdThenClear() {
    final text = _trText;
    if (text == null) return;
    _trHold?.cancel();
    final shown = _trShownAt;
    final left = readingTime(text) - (shown == null ? Duration.zero : DateTime.now().difference(shown));
    if (shown != null && left > Duration.zero) {
      _trHold = Timer(left, () {
        if (mounted && _trSrc.isEmpty) setState(() => _trText = null);
      });
    } else if (mounted) {
      setState(() => _trText = null);
    }
  }

  Widget _subText(String text) {
    final clear = ((_subBg >> 24) & 0xFF) == 0;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
      decoration: BoxDecoration(color: Color(_subBg), borderRadius: BorderRadius.circular(6)),
      child: Text(
        text,
        textAlign: TextAlign.center,
        textDirection: TextDirection.rtl,
        style: TextStyle(
          color: Color(_subColor),
          fontSize: _subSize,
          height: 1.3,
          fontWeight: FontWeight.w600,
          shadows: clear
              ? const [
                  Shadow(blurRadius: 4, color: Colors.black, offset: Offset(1.5, 1.5)),
                  Shadow(blurRadius: 4, color: Colors.black, offset: Offset(-1.5, -1.5)),
                ]
              : null,
        ),
      ),
    );
  }

  void _styleSheet() {
    const textColors = [0xFFFFFFFF, 0xFFFFD84D, 0xFF7CFF8C, 0xFF6FE7FF];
    const backgrounds = [0x00000000, 0x80000000, 0xFF000000, 0xCC0B3D91, 0xCC0B5D1E, 0xCC8B1A1A, 0xCCFFD84D];
    _hideTimer?.cancel();
    showModalBottomSheet(
      context: context,
      backgroundColor: kCard,
      isScrollControlled: true,
      builder: (c) => StatefulBuilder(
        builder: (c, setS) {
          void upd(VoidCallback f) {
            setState(f);
            setS(() {});
            _cfg.saveSubStyle(_subSize, _subColor, _subBg);
            _applySubStyle();
          }

          Widget swatch(int v, bool on, VoidCallback f) => GestureDetector(
                onTap: f,
                child: Container(
                  width: 34,
                  height: 34,
                  margin: const EdgeInsets.all(5),
                  decoration: BoxDecoration(
                    color: Color(v),
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: on ? kAccent2 : Colors.white38,
                      width: on ? 3 : 1,
                    ),
                  ),
                  child: ((v >> 24) & 0xFF) == 0
                      ? const Icon(Icons.block, size: 18, color: Colors.white70)
                      : null,
                ),
              );

          return SafeArea(
            child: SingleChildScrollView(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 14, 20, 14),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      t('حجم الترجمة وألوانها'),
                      style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
                    ),
                    Row(
                      children: [
                        IconButton(
                          icon: const Icon(Icons.text_decrease_rounded),
                          onPressed: () =>
                              upd(() => _subSize = (_subSize - 2).clamp(12.0, 48.0).toDouble()),
                        ),
                        Expanded(
                          child: Slider(
                            min: 12,
                            max: 48,
                            divisions: 36,
                            value: _subSize,
                            label: _subSize.round().toString(),
                            onChanged: (v) => upd(() => _subSize = v),
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.text_increase_rounded),
                          onPressed: () =>
                              upd(() => _subSize = (_subSize + 2).clamp(12.0, 48.0).toDouble()),
                        ),
                        Text('${_subSize.round()}'),
                      ],
                    ),
                    Text(t('لون النص'), style: const TextStyle(color: Colors.white70, fontSize: 12)),
                    Wrap(
                      children: [
                        for (final v in textColors)
                          swatch(v, v == _subColor, () => upd(() => _subColor = v)),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(t('الخلفية'), style: const TextStyle(color: Colors.white70, fontSize: 12)),
                    Wrap(
                      children: [
                        for (final v in backgrounds)
                          swatch(v, v == _subBg, () => upd(() => _subBg = v)),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      decoration: BoxDecoration(
                        color: const Color(0xFF3A4252),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Center(child: _subText(t('نص تجريبي'))),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    ).then((_) {
      _showOverlayBriefly();
      _focus.requestFocus();
    });
  }

  Future<void> _preTranslate() async {
    if (_preBusy) return;
    String? src;
    for (final p in widget.subtitles) {
      if (!p.endsWith('_ar.srt') && !p.split(RegExp(r'[\\/]')).last.contains('_ar_')) src = p;
    }
    if (src == null) {
      final r = await FilePicker.platform.pickFiles(type: FileType.any);
      src = r?.files.single.path;
      if (src == null || !mounted) return;
    }
    final ext = src.split('.').last.toLowerCase();
    if (!const ['srt', 'vtt', 'ass', 'ssa'].contains(ext)) {
      _flash(t('صيغة الترجمة غير مدعومة'));
      return;
    }
    await _vc?.pause();
    if (!mounted) return;
    setState(() {
      _preBusy = true;
      _preCancel = false;
      _prePct = 0;
      _showList = false;
    });
    try {
      final bytes = await File(src).readAsBytes();
      final cues = parseSubtitle(decodeSubtitle(bytes), ext);
      if (cues.isEmpty) throw Exception('empty');
      final base = await getApplicationDocumentsDirectory();
      final dir = Directory('${base.path}/translated_subs');
      await dir.create(recursive: true);
      final out = File('${dir.path}/${md5.convert(bytes).toString().substring(0, 12)}_ar.srt');
      if (!await out.exists()) {
        final tr = _translator ??= SubtitleTranslator(target: currentSubLang());
        final map = await tr.translateAll(
          cues.map((c) => c.text).toList(),
          onProgress: (p) {
            if (mounted) setState(() => _prePct = p);
          },
          isCancelled: () => _preCancel,
        );
        if (_preCancel) return;
        for (final c in cues) {
          c.text = map[SubtitleTranslator.clean(c.text)] ?? SubtitleTranslator.clean(c.text);
        }
        await out.writeAsString(toSrt(extendShortCues(cues)));
      }
      var path = out.path;
      final id = widget.downloadId;
      if (id != null && mounted) path = await context.read<DownloadManager>().addSubtitle(id, out.path);
      if (!mounted) return;
      _trOn = false;
      _trText = null;
      await _loadSubtitleFile(path);
      _flash(t('اكتملت ترجمة الفيلم'));
    } catch (_) {
      _flash(t('تعذر ترجمة الملف'));
    } finally {
      if (mounted) setState(() => _preBusy = false);
      if (!_disposed) {
        try {
          await _vc?.play();
        } catch (_) {}
      }
    }
  }

  String _hm(DateTime d) => '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';

  String _fmt(Duration d) {
    final h = d.inHours, m = d.inMinutes.remainder(60), s = d.inSeconds.remainder(60);
    final mm = m.toString().padLeft(2, '0'), ss = s.toString().padLeft(2, '0');
    return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
  }

  IconData _errIcon() => switch (_diag?.kind) {
        PlayerFailure.networkUnavailable => Icons.wifi_off_rounded,
        PlayerFailure.timeout => Icons.timer_off_rounded,
        PlayerFailure.invalidStream => Icons.link_off_rounded,
        PlayerFailure.unsupportedFormat => Icons.videocam_off_rounded,
        PlayerFailure.serverUnavailable => Icons.cloud_off_rounded,
        _ => Icons.error_outline,
      };

  Widget _btn(IconData i, String tip, VoidCallback f, {double size = 26, Color color = Colors.white}) =>
      IconButton(
        icon: Icon(i, color: color, size: size),
        tooltip: tip,
        onPressed: () {
          f();
          if (!_showList) _showOverlayBriefly();
        },
      );

  Widget _chip(String s) => Container(
        margin: const EdgeInsets.only(left: 6, right: 6),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(color: Colors.white24, borderRadius: BorderRadius.circular(6)),
        child: Text(s, style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w600)),
      );

  Widget _liveChip() {
    final atLive = !_behindLive;
    return GestureDetector(
      onTap: () {
        _goLive();
        _showOverlayBriefly();
      },
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 6),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: atLive ? const Color(0xFFE53935) : Colors.white24,
          borderRadius: BorderRadius.circular(6),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.circle, size: 8, color: atLive ? Colors.white : Colors.redAccent),
            const SizedBox(width: 4),
            Text(
              atLive ? 'LIVE' : t('الذهاب للمباشر'),
              style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w700),
            ),
          ],
        ),
      ),
    );
  }

  BoxDecoration _controlDecoration({required bool top}) {
    switch (_cfg.playerSkin) {
      case 'glass':
        return BoxDecoration(
          color: const Color(0xD91A2230),
          border: Border.all(color: Colors.white.withAlpha(42)),
          borderRadius: BorderRadius.vertical(
            bottom: top ? const Radius.circular(22) : Radius.zero,
            top: top ? Radius.zero : const Radius.circular(22),
          ),
          boxShadow: const [BoxShadow(color: Colors.black38, blurRadius: 18)],
        );
      case 'minimal':
        return BoxDecoration(
          color: Colors.black.withAlpha(105),
          borderRadius: BorderRadius.vertical(
            bottom: top ? const Radius.circular(8) : Radius.zero,
            top: top ? Radius.zero : const Radius.circular(8),
          ),
        );
      default:
        return BoxDecoration(
          gradient: LinearGradient(
            begin: top ? Alignment.topCenter : Alignment.bottomCenter,
            end: top ? Alignment.bottomCenter : Alignment.topCenter,
            colors: [Colors.black87, Colors.transparent],
          ),
        );
    }
  }

  Widget _topBar(bool fav) => Positioned(
        top: 0,
        left: 0,
        right: 0,
        child: Container(
          padding: const EdgeInsets.fromLTRB(16, 8, 8, 22),
          decoration: _controlDecoration(top: true),
          child: Row(
            children: [
              _btn(Icons.arrow_back_rounded, t('رجوع'), () => Navigator.pop(context), size: 24),
              if (widget.isLive && widget.playlist.length > 1)
                Container(
                  margin: const EdgeInsetsDirectional.only(end: 10),
                  padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
                  decoration: BoxDecoration(
                    color: const Color(0xFFFF8A00),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text('${_index + 1}', style: const TextStyle(fontWeight: FontWeight.bold)),
                ),
              Expanded(
                child: Text(
                  _ch.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w600),
                ),
              ),
              if (_quality != null) _chip(_quality!),
              if (_liveLike) _liveChip(),
              _btn(_muted || _volume == 0 ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                  t('مستوى الصوت'), () => _levelSheet(volume: true),
                  size: 24, color: _muted ? kAccent2 : Colors.white),
              _btn(Icons.brightness_6_rounded, t('سطوع الشاشة'), () => _levelSheet(volume: false),
                  size: 24, color: _dim > 0 ? kAccent2 : Colors.white),
              _btn(fav ? Icons.star : Icons.star_border, t('المفضلة'), () => _lib.toggleFavorite(_ch), size: 22),
              _btn(Icons.close, 'X', () => Navigator.pop(context), size: 22),
            ],
          ),
        ),
      );

  Widget _bottomBar(Program? now, Program? next) {
    final live = widget.isLive;
    final total = _dur.inMilliseconds.toDouble();
    final max = total <= 0 ? 1.0 : total;
    final cur = (_drag ? _dragVal : _pos.inMilliseconds.toDouble()).clamp(0.0, max).toDouble();
    return Positioned(
      bottom: 0,
      left: 0,
      right: 0,
      child: Container(
        padding: const EdgeInsets.fromLTRB(20, 24, 20, 8),
        decoration: _controlDecoration(top: false),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (live && now != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${_hm(now.start)} – ${_hm(now.stop)}   ${now.title}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.white, fontSize: 13),
                    ),
                    const SizedBox(height: 4),
                    LinearProgressIndicator(value: now.progress, minHeight: 3),
                    if (next != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          '${_hm(next.start)}   ${next.title}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: Colors.white60, fontSize: 11),
                        ),
                      ),
                  ],
                ),
              ),
            if (!live && !_seekable && _pos > Duration.zero)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: Text(_fmt(_pos), style: const TextStyle(color: Colors.white, fontSize: 12)),
                ),
              ),
            if (_seekable)
              Row(
                children: [
                  Text(
                    _fmt(_drag ? Duration(milliseconds: _dragVal.round()) : _pos),
                    style: const TextStyle(color: Colors.white, fontSize: 12),
                  ),
                  Expanded(
                    child: SliderTheme(
                      data: SliderTheme.of(context).copyWith(
                        trackHeight: 3,
                        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
                      ),
                      child: Slider(
                        min: 0,
                        max: max,
                        value: cur,
                        onChangeStart: (v) {
                          _drag = true;
                          _dragVal = v;
                          _hideTimer?.cancel();
                        },
                        onChanged: (v) => setState(() => _dragVal = v),
                        onChangeEnd: (v) {
                          _drag = false;
                          _vc?.seekTo(Duration(milliseconds: v.round()));
                          _showOverlayBriefly();
                        },
                      ),
                    ),
                  ),
                  Text(_fmt(_dur), style: const TextStyle(color: Colors.white, fontSize: 12)),
                ],
              ),
            LayoutBuilder(
              builder: (ctx, box) => SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: ConstrainedBox(
                  constraints: BoxConstraints(minWidth: box.maxWidth),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      if (live && widget.playlist.length > 1)
                        _btn(Icons.skip_previous_rounded, '-', () => _step(-1), size: 30),
                      if (_seekable) _btn(Icons.replay_10_rounded, '-10', () => _seekBy(-10), size: 30),
                      _btn(
                        _playing ? Icons.pause_circle_filled_rounded : Icons.play_circle_fill_rounded,
                        '▶',
                        () => _togglePlay(),
                        size: 44,
                      ),
                      if (_seekable) _btn(Icons.forward_10_rounded, '+10', () => _seekBy(10), size: 30),
                      if (live && widget.playlist.length > 1)
                        _btn(Icons.skip_next_rounded, '+', () => _step(1), size: 30),
                      const SizedBox(width: 18),
                      if (_liveLike) _liveChip(),
                      if (live && widget.playlist.length > 1)
                        _btn(Icons.format_list_numbered_rounded, t('قائمة القنوات'), _openList),
                      if (_seekable)
                        TextButton(
                          onPressed: () {
                            _speedSheet();
                            _showOverlayBriefly();
                          },
                          child: Text('${_rate}x', style: const TextStyle(color: Colors.white)),
                        ),
                      _btn(Icons.aspect_ratio_rounded, t('نسبة العرض'), _aspectSheet),
                      _btn(Icons.subtitles_rounded, t('الصوت والترجمة'), _tracksSheet),
                      _btn(Icons.refresh_rounded, t('إعادة تحميل البث'), _reload),
                      _btn(Icons.info_outline_rounded, t('معلومات البث'), _infoSheet),
                      _btn(Icons.text_fields_rounded, t('حجم الترجمة وألوانها'), _styleSheet),
                      _btn(
                        Icons.translate_rounded,
                        t('تعريب الترجمة'),
                        _toggleTranslate,
                        color: _trOn ? kAccent2 : Colors.white,
                      ),
                      _btn(Icons.more_vert_rounded, '⋮', _menu),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _channelPanel() {
    final pl = widget.playlist;
    return Positioned(
      top: 0,
      bottom: 0,
      right: 0,
      width: 330,
      child: Container(
        color: const Color(0xEE0B1020),
        child: Column(
          children: [
            Container(
              height: 44,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              color: Colors.white10,
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '${t('قائمة القنوات')} (${pl.length})',
                      style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
                    ),
                  ),
                  InkWell(
                    onTap: () => setState(() => _showList = false),
                    child: const Icon(Icons.close, color: Colors.white70, size: 20),
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListView.builder(
                controller: _listCtrl,
                itemExtent: 44,
                itemCount: pl.length,
                itemBuilder: (_, i) {
                  final on = i == _index;
                  return InkWell(
                    onTap: () => _switchTo(i),
                    child: Container(
                      color: on ? const Color(0x44FFD84D) : null,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: Row(
                        children: [
                          SizedBox(
                            width: 38,
                            child: Text(
                              '${i + 1}',
                              style: TextStyle(
                                fontSize: 12,
                                color: on ? kAccent2 : Colors.white54,
                              ),
                            ),
                          ),
                          Expanded(
                            child: Text(
                              pl[i].name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13,
                                color: on ? kAccent2 : Colors.white,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final epg = context.watch<EpgService>();
    final fav = context.watch<LibraryState>().isFavorite(_ch.id);
    final now = epg.now(_ch.epgId), next = epg.next(_ch.epgId);
    final subShown = _trOn ? _trText : (_subLine.isEmpty ? null : _subLine);

    return PopScope(
      canPop: !_showList,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && mounted) setState(() => _showList = false);
      },
      child: Focus(
        focusNode: _focus,
        autofocus: true,
        onKeyEvent: _onKey,
        child: Scaffold(
          backgroundColor: Colors.black,
          body: LayoutBuilder(
            builder: (ctx, box) => GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _toggleOverlay,
              onDoubleTapDown: (d) => _dtX = d.localPosition.dx,
              onDoubleTap: () => _doubleTap(box.maxWidth),
              onVerticalDragStart: (d) => _volSide = d.localPosition.dx > box.maxWidth / 2,
              onVerticalDragUpdate: (d) {
                if (_volSide) {
                  _changeVolume(-d.delta.dy / 2.0);
                } else {
                  _changeBrightness(-d.delta.dy / 2.0);
                }
              },
              // السحب الأفقي: تبديل القنوات في البث المباشر فقط
              onHorizontalDragStart: (_) => _swipeDx = 0,
              onHorizontalDragUpdate: (d) => _swipeDx += d.delta.dx,
              onHorizontalDragEnd: (d) {
                final v = d.primaryVelocity ?? 0;
                final dx = _swipeDx;
                _swipeDx = 0;
                if (!widget.isLive || widget.playlist.length < 2) return;
                if (dx.abs() > 90 || v.abs() > 900) _step((dx != 0 ? dx : v) < 0 ? 1 : -1);
              },
              child: Stack(
                fit: StackFit.expand,
                children: [
                  _video(_vc),
                  if (_dim > 0)
                    Positioned.fill(
                      child: IgnorePointer(child: ColoredBox(color: Color.fromRGBO(0, 0, 0, _dim))),
                    ),
                  if (subShown != null && _error == null)
                    Positioned(
                      left: 48,
                      right: 48,
                      bottom: _overlay ? 118 : 34,
                      child: IgnorePointer(child: Center(child: _subText(subShown))),
                    ),
                  if (_buffering && _error == null)
                    const Center(child: CircularProgressIndicator()),
                  if (_note != null && _error == null)
                    Positioned(
                      top: 64,
                      left: 0,
                      right: 0,
                      child: Center(
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                          decoration: BoxDecoration(
                            color: Colors.black54,
                            borderRadius: BorderRadius.circular(20),
                          ),
                          child: Text(_note!, style: const TextStyle(color: Colors.white, fontSize: 13)),
                        ),
                      ),
                    ),
                  if (_osd != null)
                    Center(
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
                        decoration: BoxDecoration(
                          color: Colors.black54,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Text(
                          _osd!,
                          style: const TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.w600),
                        ),
                      ),
                    ),
                  if (_error != null)
                    Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 520),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(_errIcon(), color: Colors.redAccent, size: 48),
                              const SizedBox(height: 8),
                              Text(
                                _diag?.title ?? t('فشل التشغيل'),
                                textAlign: TextAlign.center,
                                style: const TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold),
                              ),
                              const SizedBox(height: 6),
                              Text(_error!, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white70)),
                              if (_diag != null && shownRaw(_diag!.raw) != null)
                                Padding(
                                  padding: const EdgeInsets.only(top: 8),
                                  child: Text(
                                    shownRaw(_diag!.raw)!,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    textAlign: TextAlign.center,
                                    style: const TextStyle(color: Colors.white30, fontSize: 10),
                                  ),
                                ),
                              const SizedBox(height: 14),
                              Wrap(
                                spacing: 10,
                                runSpacing: 8,
                                alignment: WrapAlignment.center,
                                children: [
                                  FilledButton(onPressed: _reload, child: Text(t('إعادة المحاولة'))),
                                  OutlinedButton(
                                    onPressed: _openInternal1,
                                    child: Text(t('مشغّل داخلي 1')),
                                  ),
                                  OutlinedButton(
                                    onPressed: () => Navigator.pop(context),
                                    child: Text(t('رجوع')),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  if (_preBusy)
                    Positioned.fill(
                      child: GestureDetector(
                        onTap: () {},
                        child: Container(
                          color: Colors.black87,
                          child: Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(Icons.translate_rounded, size: 40, color: Colors.white70),
                                const SizedBox(height: 14),
                                Text(
                                  '${t('جارٍ ترجمة الترجمة')} ${(_prePct * 100).round()}%',
                                  style: const TextStyle(color: Colors.white, fontSize: 18),
                                ),
                                const SizedBox(height: 12),
                                SizedBox(
                                  width: 280,
                                  child: LinearProgressIndicator(value: _prePct, minHeight: 5),
                                ),
                                const SizedBox(height: 16),
                                OutlinedButton(
                                  onPressed: () => setState(() => _preCancel = true),
                                  child: Text(t('إلغاء')),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  if (_stats)
                    Positioned(
                      top: 64,
                      left: 16,
                      child: IgnorePointer(
                        child: Container(
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: Colors.black87,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            _statsText.isEmpty ? '...' : _statsText,
                            style: const TextStyle(
                              color: Color(0xFF7CFF8C),
                              fontSize: 11,
                              fontFamily: 'monospace',
                              height: 1.4,
                            ),
                          ),
                        ),
                      ),
                    ),
                  if (_numBuf.isNotEmpty)
                    Center(
                      child: Text(
                        _numBuf,
                        style: const TextStyle(fontSize: 72, color: Colors.white, fontWeight: FontWeight.bold),
                      ),
                    ),
                  if (_overlay) _topBar(fav),
                  if (_overlay) _bottomBar(now, next),
                  if (_showList) _channelPanel(),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
