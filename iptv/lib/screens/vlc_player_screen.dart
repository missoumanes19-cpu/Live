import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_vlc_player/flutter_vlc_player.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../services/iptv_service.dart';
import '../services/stalker_service.dart';
import '../state/app_settings.dart';

/// VLC/LibVLC playback screen. Kept separate from MediaKit and ExoPlayer so
/// each native engine owns and disposes only its own controller.
class VlcPlayerScreen extends StatefulWidget {
  final Channel channel;
  final bool isLive;
  final List<Channel> playlist;
  final ValueChanged<Channel>? onChannelChanged;
  final List<String> subtitles;

  const VlcPlayerScreen({
    super.key,
    required this.channel,
    this.isLive = true,
    this.playlist = const <Channel>[],
    this.onChannelChanged,
    this.subtitles = const <String>[],
  });

  @override
  State<VlcPlayerScreen> createState() => _VlcPlayerScreenState();
}

class _VlcPlayerScreenState extends State<VlcPlayerScreen> {
  late Channel _channel;
  late int _index;
  VlcPlayerController? _controller;
  bool _overlayVisible = true;
  bool _loading = true;
  bool _disposed = false;
  String? _error;
  Timer? _hideTimer;
  Timer? _watchdog;
  List<({String url, HwAcc hw})> _plan = <({String url, HwAcc hw})>[];
  int _attempt = 0;
  bool _everPlayed = false;
  bool _failing = false;
  String? _note;
  double _volume = 100;
  double _speed = 1.0;
  bool _subtitlesAttached = false;

  @override
  void initState() {
    super.initState();
    _channel = widget.channel;
    final found = widget.playlist.indexWhere((c) => c.url == widget.channel.url);
    _index = found < 0 ? 0 : found;
    _plan = _buildPlan(_channel.url);
    WakelockPlus.enable();
    _openChannel();
  }

  VlcPlayerOptions _options() => VlcPlayerOptions(
        http: VlcHttpOptions(<String>[
          VlcHttpOptions.httpUserAgent('VLC/3.0.20 LibVLC/3.0.20'),
          VlcHttpOptions.httpReconnect(true),
        ]),
        advanced: VlcAdvancedOptions(<String>[
          VlcAdvancedOptions.networkCaching(1500),
        ]),
      );

  /// مثل بقية المشغّلات: روابط Xtream المباشرة نجرّب .ts ثم .m3u8 (أو العكس)،
  /// ولكل رابط نجرّب فك الترميز التلقائي ثم البرمجي (بعض الأجهزة تعطي شاشة سوداء مع HW).
  List<({String url, HwAcc hw})> _buildPlan(String url) {
    final urls = <String>[url];
    final m = RegExp(r'^(.*/live/[^/]+/[^/]+/\d+)\.(ts|m3u8)$').firstMatch(url);
    if (m != null) urls.add('${m[1]}.${m[2] == 'ts' ? 'm3u8' : 'ts'}');
    return <({String url, HwAcc hw})>[
      for (final u in urls) ...<({String url, HwAcc hw})>[(url: u, hw: HwAcc.auto), (url: u, hw: HwAcc.disabled)],
    ];
  }

  void _startWatchdog() {
    _watchdog?.cancel();
    _watchdog = Timer(Duration(seconds: widget.isLive ? 14 : 30), () {
      if (!mounted || _disposed || _everPlayed) return;
      _fail(t('انتهت مهلة بدء التشغيل'));
    });
  }

  /// فشل المحاولة الحالية: ننتقل للمحاولة التالية، وإذا انتهت المحاولات نعرض الخطأ.
  void _fail(String message) {
    if (!mounted || _disposed || _failing || _error != null) return;
    _failing = true;
    _watchdog?.cancel();
    if (_attempt + 1 < _plan.length) {
      _attempt++;
      _openChannel();
      return;
    }
    setState(() {
      _error = message.isEmpty ? t('تعذر تشغيل البث باستخدام LibVLC') : message;
      _loading = false;
      _note = null;
    });
  }

  void _retry() {
    _attempt = 0;
    _openChannel();
  }

  Future<void> _openChannel() async {
    if (_disposed) return;
    _hideTimer?.cancel();
    _watchdog?.cancel();
    _failing = false;
    _everPlayed = false;
    final old = _controller;
    old?.removeListener(_onPlayerChanged);
    if (mounted) {
      setState(() {
        _controller = null;
        _loading = true;
        _error = null;
        _note = _plan.length > 1 ? '${_attempt + 1}/${_plan.length}' : null;
      });
    }
    // Let Flutter detach the old platform view before disposing its native player.
    await WidgetsBinding.instance.endOfFrame
        .timeout(const Duration(milliseconds: 600), onTimeout: () {});
    try {
      await old?.stopRendererScanning();
      await old?.dispose();
    } catch (_) {}
    if (_disposed) return;

    try {
      final step = _plan[_attempt];
      var url = step.url;
      if (StalkerService.isStalkerUrl(url)) url = await resolveStreamUrl(url);
      if (_disposed) return;
      final VlcPlayerController controller = url.toLowerCase().startsWith('http')
          ? VlcPlayerController.network(url, hwAcc: step.hw, autoPlay: true, options: _options())
          : VlcPlayerController.file(File(url.replaceFirst('file://', '')),
              hwAcc: step.hw, autoPlay: true, options: _options());
      _subtitlesAttached = false;
      controller.addListener(_onPlayerChanged);
      if (!mounted || _disposed) {
        controller.removeListener(_onPlayerChanged);
        await controller.dispose();
        return;
      }
      setState(() {
        _controller = controller;
        _loading = true; // يبقى المؤشر ظاهراً حتى يبدأ التشغيل فعلاً
      });
      _startWatchdog();
      _showControlsBriefly();
    } catch (e) {
      if (!mounted || _disposed) return;
      _fail(e.toString());
    }
  }

  void _onPlayerChanged() {
    if (!mounted || _disposed) return;
    final value = _controller?.value;
    if (value == null) return;
    if (value.isPlaying) {
      _everPlayed = true;
      _watchdog?.cancel();
    }
    if (value.hasError && !_everPlayed) {
      _fail(value.errorDescription);
      return;
    }
    if ((value.isPlaying || (value.isInitialized && value.duration > Duration.zero)) && _loading) {
      setState(() {
        _loading = false;
        _note = null;
      });
    } else {
      setState(() {});
    }
    if (value.isInitialized && !_subtitlesAttached && widget.subtitles.isNotEmpty) {
      _subtitlesAttached = true;
      _attachSubtitleFiles();
    }
  }

  Future<void> _attachSubtitleFiles() async {
    final c = _controller;
    if (c == null) return;
    for (final path in widget.subtitles) {
      try {
        final file = File(path);
        if (await file.exists()) {
          await c.addSubtitleFromFile(file, isSelected: true);
        }
      } catch (_) {}
    }
  }

  void _showControlsBriefly() {
    _hideTimer?.cancel();
    if (!_overlayVisible && mounted) setState(() => _overlayVisible = true);
    _hideTimer = Timer(const Duration(seconds: 5), () {
      if (mounted && !_disposed) setState(() => _overlayVisible = false);
    });
  }

  Future<void> _togglePlayback() async {
    final c = _controller;
    if (c == null) return;
    try {
      if (c.value.isPlaying) {
        await c.pause();
        _hideTimer?.cancel();
        if (mounted) setState(() => _overlayVisible = true);
      } else {
        await c.play();
        _showControlsBriefly();
      }
    } catch (e) {
      _showError(e);
    }
  }

  Future<void> _seekBy(int seconds) async {
    final c = _controller;
    if (c == null || widget.isLive || c.value.duration <= Duration.zero) return;
    final next = c.value.position + Duration(seconds: seconds);
    final bounded = next < Duration.zero
        ? Duration.zero
        : (next > c.value.duration ? c.value.duration : next);
    try {
      await c.seekTo(bounded);
      _showControlsBriefly();
    } catch (e) {
      _showError(e);
    }
  }

  Future<void> _changeChannel(int delta) async {
    if (widget.playlist.isEmpty) return;
    final next = (_index + delta + widget.playlist.length) % widget.playlist.length;
    setState(() {
      _index = next;
      _channel = widget.playlist[next];
      _plan = _buildPlan(_channel.url);
      _attempt = 0;
    });
    widget.onChannelChanged?.call(_channel);
    await _openChannel();
  }

  void _showError(Object error) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(error.toString()), duration: const Duration(seconds: 3)),
    );
  }

  KeyEventResult _handleRemote(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.mediaPlayPause ||
        key == LogicalKeyboardKey.space ||
        key == LogicalKeyboardKey.select ||
        key == LogicalKeyboardKey.enter) {
      _togglePlayback();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      _changeChannel(-1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      _changeChannel(1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowLeft) {
      if (widget.isLive) {
        _changeChannel(-1);
      } else {
        _seekBy(-10);
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowRight) {
      if (widget.isLive) {
        _changeChannel(1);
      } else {
        _seekBy(10);
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape || key == LogicalKeyboardKey.goBack) {
      Navigator.of(context).maybePop();
      return KeyEventResult.handled;
    }
    _showControlsBriefly();
    return KeyEventResult.ignored;
  }

  String _time(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }

  Future<void> _changeSpeed() async {
    const speeds = <double>[0.75, 1.0, 1.25, 1.5, 2.0];
    final i = speeds.indexOf(_speed);
    final next = speeds[(i + 1) % speeds.length];
    try {
      await _controller?.setPlaybackSpeed(next);
      if (mounted) setState(() => _speed = next);
    } catch (e) {
      _showError(e);
    }
    _showControlsBriefly();
  }

  Future<void> _showTracks() async {
    final c = _controller;
    if (c == null || !c.value.isInitialized) return;
    try {
      final audio = await c.getAudioTracks();
      final subtitles = await c.getSpuTracks();
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(t('الصوت والترجمة')),
          content: SizedBox(
            width: 420,
            child: ListView(
              shrinkWrap: true,
              children: <Widget>[
                Text(t('مسار الصوت'), style: TextStyle(fontWeight: FontWeight.bold)),
                ...audio.entries.map((entry) => ListTile(
                  dense: true,
                  title: Text(entry.value),
                  onTap: () async {
                    await c.setAudioTrack(entry.key);
                    if (dialogContext.mounted) Navigator.pop(dialogContext);
                  },
                )),
                const Divider(),
                Text(t('الترجمة'), style: TextStyle(fontWeight: FontWeight.bold)),
                ListTile(
                  dense: true,
                  title: Text(t('إيقاف الترجمة')),
                  onTap: () async {
                    await c.setSpuTrack(-1);
                    if (dialogContext.mounted) Navigator.pop(dialogContext);
                  },
                ),
                ...subtitles.entries.map((entry) => ListTile(
                  dense: true,
                  title: Text(entry.value),
                  onTap: () async {
                    await c.setSpuTrack(entry.key);
                    if (dialogContext.mounted) Navigator.pop(dialogContext);
                  },
                )),
              ],
            ),
          ),
          actions: <Widget>[
            TextButton(onPressed: () => Navigator.pop(dialogContext), child: Text(t('إغلاق'))),
          ],
        ),
      );
    } catch (e) {
      _showError(e);
    }
    _showControlsBriefly();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    return Scaffold(
      backgroundColor: Colors.black,
      body: Focus(
        autofocus: true,
        onKeyEvent: _handleRemote,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _showControlsBriefly,
          onDoubleTap: _togglePlayback,
          child: Stack(
            fit: StackFit.expand,
            children: <Widget>[
              if (controller != null)
                Center(
                  child: ValueListenableBuilder<VlcPlayerValue>(
                    valueListenable: controller,
                    builder: (context, value, _) {
                      final ratio = value.isInitialized && value.aspectRatio > 0
                          ? value.aspectRatio
                          : 16 / 9;
                      return AspectRatio(
                        aspectRatio: ratio,
                        child: VlcPlayer(
                          key: ValueKey<String>(_channel.url),
                          controller: controller,
                          aspectRatio: ratio,
                          virtualDisplay: true,
                          placeholder: const Center(
                            child: CircularProgressIndicator(color: Colors.white),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              if (_loading)
                Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      const CircularProgressIndicator(color: Colors.white),
                      if (_note != null) ...<Widget>[
                        const SizedBox(height: 12),
                        Text('${t('جارٍ المحاولة')} $_note',
                            style: const TextStyle(color: Colors.white70, fontSize: 12)),
                      ],
                    ],
                  ),
                ),
              if (_error != null)
                Center(
                  child: Container(
                    constraints: const BoxConstraints(maxWidth: 520),
                    padding: const EdgeInsets.all(24),
                    margin: const EdgeInsets.all(24),
                    decoration: BoxDecoration(
                      color: const Color(0xEE171717),
                      borderRadius: BorderRadius.circular(18),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        const Icon(Icons.error_outline, color: Colors.orange, size: 42),
                        const SizedBox(height: 12),
                        Text(t('تعذر تشغيل القناة'), style: TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.bold)),
                        const SizedBox(height: 8),
                        Text(_error!, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white70)),
                        const SizedBox(height: 16),
                        Wrap(
                          spacing: 12,
                          children: <Widget>[
                            ElevatedButton.icon(
                              onPressed: _retry,
                              icon: const Icon(Icons.refresh),
                              label: Text(t('إعادة المحاولة')),
                            ),
                            OutlinedButton(
                              onPressed: () => Navigator.of(context).maybePop(),
                              child: Text(t('رجوع')),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              if (_overlayVisible && _error == null)
                _buildOverlay(controller),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildOverlay(VlcPlayerController? controller) {
    final value = controller?.value;
    final duration = value?.duration ?? Duration.zero;
    final position = value?.position ?? Duration.zero;
    final seekable = !widget.isLive && duration > Duration.zero;
    final maxMs = duration.inMilliseconds > 0 ? duration.inMilliseconds.toDouble() : 1.0;
    final currentMs = position.inMilliseconds.clamp(0, maxMs.toInt()).toDouble();

    return DecoratedBox(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: <Color>[Color(0xB8000000), Colors.transparent, Colors.transparent, Color(0xD9000000)],
          stops: <double>[0, 0.25, 0.62, 1],
        ),
      ),
      child: SafeArea(
        child: Column(
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 12),
              child: Row(
                children: <Widget>[
                  IconButton(
                    autofocus: true,
                    onPressed: () => Navigator.of(context).maybePop(),
                    icon: const Icon(Icons.arrow_back, color: Colors.white),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(_channel.name, maxLines: 1, overflow: TextOverflow.ellipsis,
                            style: const TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold)),
                        Text(_channel.group, maxLines: 1, overflow: TextOverflow.ellipsis,
                            style: const TextStyle(color: Colors.white70, fontSize: 12)),
                      ],
                    ),
                  ),
                  const Text('LIBVLC', style: TextStyle(color: Colors.white70, fontSize: 11, letterSpacing: 1.4)),
                ],
              ),
            ),
            const Spacer(),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: <Widget>[
                IconButton.filledTonal(
                  onPressed: widget.playlist.isEmpty ? null : () => _changeChannel(-1),
                  icon: const Icon(Icons.skip_previous),
                  color: Colors.white,
                ),
                const SizedBox(width: 24),
                IconButton.filled(
                  onPressed: _togglePlayback,
                  iconSize: 38,
                  style: IconButton.styleFrom(backgroundColor: Colors.white, foregroundColor: Colors.black),
                  icon: Icon(value?.isPlaying == true ? Icons.pause : Icons.play_arrow),
                ),
                const SizedBox(width: 24),
                IconButton.filledTonal(
                  onPressed: widget.playlist.isEmpty ? null : () => _changeChannel(1),
                  icon: const Icon(Icons.skip_next),
                  color: Colors.white,
                ),
              ],
            ),
            const Spacer(),
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 8, 24, 18),
              child: Column(
                children: <Widget>[
                  if (seekable)
                    Row(
                      children: <Widget>[
                        Text(_time(position), style: const TextStyle(color: Colors.white, fontSize: 12)),
                        Expanded(
                          child: Slider(
                            value: currentMs,
                            min: 0,
                            max: maxMs,
                            onChanged: (v) => controller?.seekTo(Duration(milliseconds: v.round())),
                          ),
                        ),
                        Text(_time(duration), style: const TextStyle(color: Colors.white, fontSize: 12)),
                      ],
                    ),
                  Row(
                    children: <Widget>[
                      IconButton(
                        onPressed: _changeSpeed,
                        icon: const Icon(Icons.speed, color: Colors.white),
                        tooltip: t('سرعة التشغيل'),
                      ),
                      Text('${_speed}x', style: const TextStyle(color: Colors.white70)),
                      IconButton(
                        onPressed: _showTracks,
                        icon: const Icon(Icons.subtitles, color: Colors.white),
                        tooltip: t('الصوت والترجمة'),
                      ),
                      const Spacer(),
                      const Icon(Icons.volume_up, color: Colors.white70, size: 19),
                      SizedBox(
                        width: 120,
                        child: Slider(
                          value: _volume,
                          min: 0,
                          max: 100,
                          onChanged: (v) {
                            setState(() => _volume = v);
                            controller?.setVolume(v.round());
                          },
                        ),
                      ),
                      if (value?.isBuffering == true)
                        const Padding(
                          padding: EdgeInsets.only(left: 12),
                          child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white)),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  void dispose() {
    _disposed = true;
    _hideTimer?.cancel();
    _watchdog?.cancel();
    final controller = _controller;
    controller?.removeListener(_onPlayerChanged);
    if (controller != null) {
      unawaited(controller.stopRendererScanning().catchError((_) {}));
      unawaited(controller.dispose().catchError((_) {}));
    }
    WakelockPlus.disable();
    super.dispose();
  }
}
