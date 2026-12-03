import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/ffmpeg_commands.dart';
import '../services/ffmpeg_tools.dart';
import '../services/iptv_service.dart';
import '../services/player_launcher.dart';
import '../services/stalker_service.dart';
import '../state/app_settings.dart';
import '../widgets/art.dart';

/// أدوات FFmpeg: معلومات الوسائط، تحويل الحاوية، استخراج الصوت، تحويل الترجمة، القص، وحفظ مقطع من بث.
class FfmpegToolsScreen extends StatefulWidget {
  /// رابط/مسار يُعبَّأ مسبقاً (اختياري).
  final String? initialInput;
  const FfmpegToolsScreen({super.key, this.initialInput});

  @override
  State<FfmpegToolsScreen> createState() => _FfmpegToolsScreenState();
}

class _FfmpegToolsScreenState extends State<FfmpegToolsScreen> {
  final _input = TextEditingController();
  final _start = TextEditingController(text: '00:00:00');
  final _end = TextEditingController(text: '00:01:00');
  final _secs = TextEditingController(text: '60');

  FfTool _tool = FfTool.info;
  String _videoExt = 'mp4';
  String _subExt = 'srt';

  bool _busy = false;
  double? _progress;
  String? _error;
  String? _result;
  String _lastLog = '';
  final List<String> _log = <String>[];
  MediaSummary? _summary;

  @override
  void initState() {
    super.initState();
    if (widget.initialInput != null) _input.text = widget.initialInput!;
  }

  @override
  void dispose() {
    _input.dispose();
    _start.dispose();
    _end.dispose();
    _secs.dispose();
    super.dispose();
  }

  String _toolName(FfTool x) => switch (x) {
        FfTool.info => t('معلومات الوسائط'),
        FfTool.remux => t('تحويل الحاوية'),
        FfTool.audio => t('استخراج الصوت'),
        FfTool.subtitle => t('تحويل الترجمة'),
        FfTool.trim => t('قص مقطع'),
        FfTool.capture => t('حفظ من بث'),
      };

  String _toolHint(FfTool x) => switch (x) {
        FfTool.info => t('يعرض المدة والترميز والدقة والمسارات (ffprobe). يعمل مع الملفات والروابط.'),
        FfTool.remux => t('تحويل إلى MP4 أو MKV بدون إعادة ترميز (سريع وبدون فقدان جودة).'),
        FfTool.audio => t('استخراج أول مسار صوتي إلى ملف M4A (AAC).'),
        FfTool.subtitle => t('تحويل بين SRT وVTT وASS. الملف المصدر يجب أن يكون بترميز UTF-8.'),
        FfTool.trim => t('قص جزء من الملف بدون إعادة ترميز؛ القص يتم عند أقرب إطار مفتاحي.'),
        FfTool.capture => t('حفظ عدد من الثواني من رابط بث إلى ملف TS. استخدمه فقط لمحتوى مصرّح لك به.'),
      };

  Future<void> _pick() async {
    try {
      final r = await FilePicker.platform.pickFiles();
      final p = (r == null || r.files.isEmpty) ? null : r.files.first.path;
      if (p != null && mounted) setState(() => _input.text = p);
    } catch (e) {
      _toast('$e');
    }
  }

  void _toast(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
  }

  /// يبني الوسائط ويحدّد المدة المتوقعة للتقدم. يرمي ArgumentError عند مدخلات خاطئة.
  ({List<String> args, String ext, Duration? total}) _plan(String input, String out) {
    switch (_tool) {
      case FfTool.remux:
        return (args: remuxArgs(input, out), ext: _videoExt, total: null);
      case FfTool.audio:
        return (args: audioArgs(input, out), ext: 'm4a', total: null);
      case FfTool.subtitle:
        return (args: subtitleArgs(input, out), ext: _subExt, total: null);
      case FfTool.trim:
        final s = parseTimecode(_start.text);
        final e = parseTimecode(_end.text);
        if (s == null || e == null) throw ArgumentError(t('صيغة الوقت غير صحيحة (مثال 00:01:30)'));
        if (e <= s) throw ArgumentError(t('وقت النهاية يجب أن يكون بعد البداية'));
        return (args: trimArgs(input, out, s, e), ext: '', total: e - s);
      case FfTool.capture:
        final n = int.tryParse(normalizeDigits(_secs.text.trim()));
        if (n == null || n < 1) throw ArgumentError(t('أدخل عدد ثوانٍ صحيح'));
        return (args: captureArgs(input, out, n), ext: 'ts', total: Duration(seconds: n));
      case FfTool.info:
        return (args: const <String>[], ext: '', total: null);
    }
  }

  Future<void> _run() async {
    var input = _input.text.trim();
    if (input.isEmpty) {
      _toast(t('اختر ملفاً أو الصق رابطاً'));
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _result = null;
      _summary = null;
      _progress = null;
      _lastLog = '';
      _log.clear();
    });
    try {
      if (StalkerService.isStalkerUrl(input)) input = await resolveStreamUrl(input);

      if (_tool == FfTool.info) {
        final s = await FfmpegTools.probe(input);
        if (!mounted) return;
        setState(() {
          _summary = s;
          if (s == null) _error = t('تعذر قراءة معلومات الوسائط');
        });
        return;
      }

      String ext;
      if (_tool == FfTool.trim) {
        const keep = <String>{'mp4', 'mkv', 'ts', 'mov', 'm4a', 'mp3', 'aac', 'webm'};
        final e = inputExtension(input);
        ext = (e != null && keep.contains(e)) ? e : 'mp4';
      } else {
        ext = _plan(input, 'x').ext; // الامتداد فقط (يتحقق أيضاً من المدخلات قبل أي عمل)
      }
      final dir = await FfmpegTools.outputDir();
      final out = '${dir.path}/${suggestOutputName(input, _tool, ext)}';
      final plan = _plan(input, out);

      var total = plan.total;
      if (total == null && (_tool == FfTool.remux || _tool == FfTool.audio)) {
        total = (await FfmpegTools.probe(input))?.duration;
      }

      final res = await FfmpegTools.run(
        plan.args,
        total: total,
        onProgress: (p) {
          if (mounted) setState(() => _progress = p);
        },
        onLog: (l) {
          _lastLog = l;
          _log.add(l);
          if (_log.length > 300) _log.removeRange(0, _log.length - 300);
        },
      );
      if (!mounted) return;
      final f = File(out);
      final ok = res.success && await f.exists() && await f.length() > 0;
      setState(() {
        _progress = ok ? 1 : _progress;
        if (ok) {
          _result = out;
        } else if (res.cancelled) {
          _error = t('أُلغيت العملية');
        } else {
          _error = t('فشل التنفيذ — راجع السجل');
        }
      });
    } on ArgumentError catch (e) {
      if (mounted) setState(() => _error = '${e.message}');
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _playResult() async {
    final p = _result;
    if (p == null) return;
    final name = p.split(RegExp(r'[/\\]')).last;
    await openPlayer(
      context,
      Channel(id: 'ffmpeg_$name', name: name, group: 'FFmpeg', logo: '', url: p),
      live: false,
      player: 'internal',
    );
  }

  // ------------------------- واجهة -------------------------

  Widget _card(List<Widget> children) => Container(
        margin: const EdgeInsets.only(bottom: 14),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: kField,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: kBorder),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: children),
      );

  Widget _chips<T>(List<(String, T)> options, T current, void Function(T) onPick) => Wrap(
        spacing: 6,
        runSpacing: 6,
        children: <Widget>[
          for (final o in options)
            ChoiceChip(
              label: Text(o.$1, style: const TextStyle(fontSize: 12)),
              selected: current == o.$2,
              visualDensity: VisualDensity.compact,
              onSelected: _busy ? null : (_) => onPick(o.$2),
            ),
        ],
      );

  Widget _field(TextEditingController c, String label, {TextInputType? type}) => Padding(
        padding: const EdgeInsets.only(top: 10),
        child: TextField(
          controller: c,
          enabled: !_busy,
          keyboardType: type,
          textDirection: TextDirection.ltr,
          decoration: InputDecoration(labelText: label, isDense: true, border: const OutlineInputBorder()),
        ),
      );

  List<Widget> _options() {
    switch (_tool) {
      case FfTool.remux:
        return <Widget>[
          const SizedBox(height: 10),
          _chips<String>(const <(String, String)>[('MP4', 'mp4'), ('MKV', 'mkv')], _videoExt, (v) => setState(() => _videoExt = v)),
        ];
      case FfTool.subtitle:
        return <Widget>[
          const SizedBox(height: 10),
          _chips<String>(const <(String, String)>[('SRT', 'srt'), ('VTT', 'vtt'), ('ASS', 'ass')], _subExt, (v) => setState(() => _subExt = v)),
        ];
      case FfTool.trim:
        return <Widget>[
          _field(_start, t('البداية (ساعة:دقيقة:ثانية)'), type: TextInputType.datetime),
          _field(_end, t('النهاية (ساعة:دقيقة:ثانية)'), type: TextInputType.datetime),
        ];
      case FfTool.capture:
        return <Widget>[_field(_secs, t('المدة بالثواني'), type: TextInputType.number)];
      case FfTool.info:
      case FfTool.audio:
        return const <Widget>[];
    }
  }

  String _fmtSize(int b) => b >= (1 << 30)
      ? '${(b / (1 << 30)).toStringAsFixed(2)} GB'
      : b >= (1 << 20)
          ? '${(b / (1 << 20)).toStringAsFixed(1)} MB'
          : '${(b / 1024).toStringAsFixed(0)} KB';

  Widget _summaryCard(MediaSummary s) {
    Widget row(String k, String v) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: <Widget>[
            SizedBox(width: 92, child: Text(k, style: TextStyle(color: kMuted, fontSize: 12))),
            Expanded(child: Text(v, textDirection: TextDirection.ltr, textAlign: TextAlign.start, style: const TextStyle(fontSize: 13))),
          ]),
        );
    return _card(<Widget>[
      Text(t('معلومات الوسائط'), style: const TextStyle(fontWeight: FontWeight.bold)),
      const SizedBox(height: 8),
      if (s.format != null) row(t('الصيغة'), s.format!),
      if (s.duration != null) row(t('المدة'), formatTimecode(s.duration!).split('.').first),
      if (s.sizeBytes != null) row(t('الحجم'), _fmtSize(s.sizeBytes!)),
      if (s.bitrate != null) row(t('معدل البت'), '${(s.bitrate! / 1000).round()} kbps'),
      const Divider(height: 18),
      for (final st in s.streams)
        row(st.type, st.detail.isEmpty ? st.codec : '${st.codec} · ${st.detail}'),
      if (s.streams.isEmpty) Text(t('لا توجد مسارات'), style: TextStyle(color: kMuted, fontSize: 12)),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final canPlay = _result != null && _tool != FfTool.subtitle;
    return Scaffold(
      appBar: AppBar(title: Text(t('أدوات FFmpeg'))),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: ListView(padding: const EdgeInsets.all(16), children: <Widget>[
            _card(<Widget>[
              Text(t('المصدر'), style: const TextStyle(fontWeight: FontWeight.bold)),
              const SizedBox(height: 8),
              Row(children: <Widget>[
                Expanded(
                  child: TextField(
                    controller: _input,
                    enabled: !_busy,
                    textDirection: TextDirection.ltr,
                    decoration: InputDecoration(
                      hintText: t('مسار ملف أو رابط http(s)'),
                      isDense: true,
                      border: const OutlineInputBorder(),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton.filledTonal(
                  onPressed: _busy ? null : _pick,
                  icon: const Icon(Icons.folder_open_rounded),
                  tooltip: t('اختيار ملف'),
                ),
              ]),
            ]),
            _card(<Widget>[
              Text(t('الأداة'), style: const TextStyle(fontWeight: FontWeight.bold)),
              const SizedBox(height: 8),
              _chips<FfTool>(<(String, FfTool)>[for (final x in FfTool.values) (_toolName(x), x)], _tool, (v) {
                setState(() {
                  _tool = v;
                  _error = null;
                  _result = null;
                  _summary = null;
                  _progress = null;
                });
              }),
              const SizedBox(height: 10),
              Text(_toolHint(_tool), style: TextStyle(color: kMuted, fontSize: 12)),
              ..._options(),
            ]),
            Row(children: <Widget>[
              Expanded(
                child: FilledButton.icon(
                  onPressed: _busy ? null : _run,
                  icon: _busy
                      ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.play_arrow_rounded),
                  label: Text(t('تشغيل الأداة')),
                ),
              ),
              if (_busy && _tool != FfTool.info) ...<Widget>[
                const SizedBox(width: 10),
                OutlinedButton.icon(
                  onPressed: FfmpegTools.cancel,
                  icon: const Icon(Icons.stop_rounded),
                  label: Text(t('إلغاء')),
                ),
              ],
            ]),
            const SizedBox(height: 14),
            if (_busy && _tool != FfTool.info) ...<Widget>[
              LinearProgressIndicator(value: _progress),
              if (_lastLog.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(_lastLog, maxLines: 1, overflow: TextOverflow.ellipsis, textDirection: TextDirection.ltr, style: TextStyle(color: kMuted, fontSize: 11)),
                ),
              const SizedBox(height: 14),
            ],
            if (_error != null)
              _card(<Widget>[
                Row(children: <Widget>[
                  const Icon(Icons.error_outline, color: Colors.orange),
                  const SizedBox(width: 8),
                  Expanded(child: Text(_error!)),
                ]),
              ]),
            if (_summary != null) _summaryCard(_summary!),
            if (_result != null)
              _card(<Widget>[
                Row(children: <Widget>[
                  const Icon(Icons.check_circle_rounded, color: Colors.greenAccent),
                  const SizedBox(width: 8),
                  Text(t('تم بنجاح'), style: const TextStyle(fontWeight: FontWeight.bold)),
                ]),
                const SizedBox(height: 8),
                SelectableText(_result!, textDirection: TextDirection.ltr, style: TextStyle(color: kMuted, fontSize: 12)),
                const SizedBox(height: 10),
                Wrap(spacing: 8, children: <Widget>[
                  OutlinedButton.icon(
                    onPressed: () async {
                      await Clipboard.setData(ClipboardData(text: _result!));
                      _toast(t('تم نسخ المسار'));
                    },
                    icon: const Icon(Icons.copy_rounded, size: 18),
                    label: Text(t('نسخ المسار')),
                  ),
                  if (canPlay)
                    FilledButton.icon(
                      onPressed: _playResult,
                      icon: const Icon(Icons.play_circle_rounded, size: 18),
                      label: Text(t('تشغيل')),
                    ),
                ]),
              ]),
            if (_log.isNotEmpty && !_busy)
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: Text(t('سجل FFmpeg'), style: const TextStyle(fontSize: 13)),
                children: <Widget>[
                  Container(
                    constraints: const BoxConstraints(maxHeight: 240),
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(10)),
                    child: SingleChildScrollView(
                      child: SelectableText(_log.join('\n'), textDirection: TextDirection.ltr, style: const TextStyle(fontFamily: 'monospace', fontSize: 10.5)),
                    ),
                  ),
                ],
              ),
          ]),
        ),
      ),
    );
  }
}
