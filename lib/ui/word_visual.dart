import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import '../core/applog.dart';
import '../core/store.dart';
import '../data/vocab.dart';
import 'common.dart';

/// Picture memory for every word, in three layers:
///  1. a hand-picked emoji symbol (offline, ~1500 words)
///  2. a unique "word aura": generative art seeded by the word itself, so
///     every word has its own colours and shape (offline, all 3600 words)
///  3. a real photo (Wikipedia / Openverse, cached on disk) or the learner's
///     own picture – the strongest memory hook of all.
class WordVisuals {
  static final Map<String, String> _emoji = {};
  static bool _loaded = false;

  static Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final raw = await rootBundle.loadString('assets/word_emoji.txt');
      for (final line in raw.split('\n')) {
        final i = line.indexOf('=');
        if (i <= 0) continue;
        _emoji[line.substring(0, i).trim()] = line.substring(i + 1).trim();
      }
    } catch (e) {
      AppLog.w('word emoji: $e');
    }
  }

  static String? emoji(Word w) => _emoji[w.id];
  static bool hasEmoji(Word w) => _emoji.containsKey(w.id);

  /// Deterministic aura colours for a word.
  static List<Color> aura(Word w) {
    final h = _hash(w.id);
    const sets = <List<Color>>[
      [Color(0xFF6E58B8), Color(0xFFC97B9E)],
      [Color(0xFF5A7FBF), Color(0xFF9A6BB4)],
      [Color(0xFF4E9C98), Color(0xFF5A7FBF)],
      [Color(0xFFC9786A), Color(0xFFC46F92)],
      [Color(0xFF7C66C2), Color(0xFF4E9F88)],
      [Color(0xFF9A6BB4), Color(0xFFD9A06E)],
      [Color(0xFF5E4A8E), Color(0xFFC97B9E)],
      [Color(0xFF4E9F88), Color(0xFFD48C88)],
    ];
    return sets[h % sets.length];
  }

  static int _hash(String s) {
    var h = 2166136261;
    for (final c in s.codeUnits) {
      h = ((h ^ c) * 16777619) & 0x7FFFFFFF;
    }
    return h;
  }
}

/// Real photos for words (downloaded once, then offline).
class WordPhotos {
  static Directory? _dir;
  static final Map<String, Future<File?>> _inflight = {};
  static final Map<String, File?> _mem = {};
  static int _running = 0;
  static final ValueNotifier<int> changed = ValueNotifier<int>(0);

  static Future<Directory> _folder() async {
    final d = _dir;
    if (d != null) return d;
    final base = await getApplicationSupportDirectory();
    final dir = Directory('${base.path}${Platform.pathSeparator}word_photos');
    if (!await dir.exists()) await dir.create(recursive: true);
    return _dir = dir;
  }

  static String _safe(String id) => id.replaceAll(RegExp(r'[^a-z0-9]'), '_');

  static Set<String> get _none => (Store.p.getStringList('wp_none') ?? const <String>[]).toSet();
  static void _markNone(String id, bool none) {
    final s = _none;
    none ? s.add(id) : s.remove(id);
    Store.p.setStringList('wp_none', s.toList());
  }

  static int _index(String id) => Store.p.getInt('wp_idx_$id') ?? 0;

  /// The learner chose "no photo" for this word.
  static bool hidden(Word w) => _none.contains(w.id);

  /// Cached photo (or the learner's own picture), downloading it if needed.
  static Future<File?> get(Word w, {bool download = true}) {
    if (_mem.containsKey(w.id)) return Future.value(_mem[w.id]);
    return _inflight[w.id] ??= _load(w, download).whenComplete(() => _inflight.remove(w.id));
  }

  static Future<File?> _load(Word w, bool download) async {
    try {
      final dir = await _folder();
      final mine = File('${dir.path}${Platform.pathSeparator}${_safe(w.id)}_mine.img');
      if (await mine.exists()) return _mem[w.id] = mine;
      if (hidden(w)) return _mem[w.id] = null;
      final f = File('${dir.path}${Platform.pathSeparator}${_safe(w.id)}_${_index(w.id)}.img');
      if (await f.exists() && await f.length() > 500) return _mem[w.id] = f;
      if (!download || !Store.wordPhotos) return null;
      while (_running >= 2) {
        await Future.delayed(const Duration(milliseconds: 120));
      }
      _running++;
      try {
        final url = await _findUrl(w, _index(w.id));
        if (url == null) return null;
        final bytes = await _getBytes(url);
        if (bytes == null || bytes.length < 500) return null;
        await f.writeAsBytes(bytes, flush: true);
        return _mem[w.id] = f;
      } finally {
        _running--;
      }
    } catch (e) {
      AppLog.w('word photo ${w.id}: $e');
      return null;
    }
  }

  /// Candidate #[idx]: 0 = Wikipedia picture, then Openverse results.
  static Future<String?> _findUrl(Word w, int idx) async {
    final q = Uri.encodeComponent(w.en.trim());
    if (idx == 0) {
      final j = await _getJson('https://en.wikipedia.org/api/rest_v1/page/summary/$q');
      if (j is Map && j['type'] != 'disambiguation') {
        final t = j['thumbnail'];
        if (t is Map && t['source'] is String) return t['source'] as String;
      }
    }
    final j = await _getJson('https://api.openverse.org/v1/images/?q=$q&page_size=8&mature=false');
    if (j is Map && j['results'] is List) {
      final l = (j['results'] as List).whereType<Map>().toList();
      if (l.isEmpty) return null;
      final r = l[max(0, idx - 1) % l.length];
      final u = r['thumbnail'] ?? r['url'];
      if (u is String) return u;
    }
    return null;
  }

  static Future<HttpClient> _client() async => HttpClient()
    ..connectionTimeout = const Duration(seconds: 7)
    ..userAgent = 'Shavix/2.4 (English learning app)';

  static Future<Object?> _getJson(String url) async {
    final b = await _getBytes(url);
    if (b == null) return null;
    try {
      return jsonDecode(utf8.decode(b));
    } catch (_) {
      return null;
    }
  }

  static Future<List<int>?> _getBytes(String url) async {
    final c = await _client();
    try {
      final req = await c.getUrl(Uri.parse(url)).timeout(const Duration(seconds: 8));
      final res = await req.close().timeout(const Duration(seconds: 10));
      if (res.statusCode != 200) return null;
      final out = <int>[];
      await for (final chunk in res.timeout(const Duration(seconds: 15))) {
        out.addAll(chunk);
        if (out.length > 3 * 1024 * 1024) return null;
      }
      return out;
    } catch (_) {
      return null;
    } finally {
      c.close(force: true);
    }
  }

  static Future<void> _clear(Word w) async {
    _mem.remove(w.id);
    final dir = await _folder();
    await for (final e in dir.list()) {
      final n = e.path.split(Platform.pathSeparator).last;
      if (n.startsWith('${_safe(w.id)}_') && e is File) {
        try {
          await e.delete();
        } catch (_) {}
      }
    }
  }

  /// Another photo for this word.
  static Future<void> next(Word w) async {
    await _clear(w);
    _markNone(w.id, false);
    Store.p.setInt('wp_idx_${w.id}', _index(w.id) + 1);
    changed.value++;
  }

  static Future<void> hide(Word w) async {
    await _clear(w);
    _markNone(w.id, true);
    changed.value++;
  }

  /// The learner's own picture (strongest memory hook).
  static Future<bool> pickMine(Word w) async {
    try {
      final picked = await FilePicker.pickFiles(type: FileType.image);
      if (picked.isEmpty) return false;
      final bytes = await picked.first.readAsBytes();
      await _clear(w);
      _markNone(w.id, false);
      final dir = await _folder();
      await File('${dir.path}${Platform.pathSeparator}${_safe(w.id)}_mine.img').writeAsBytes(bytes, flush: true);
      changed.value++;
      return true;
    } catch (e) {
      AppLog.w('pick photo: $e');
      return false;
    }
  }
}

/// Picture of a word: aura + emoji, and the real photo when available.
class WordArt extends StatefulWidget {
  final Word word;
  final double size;
  final double? height;
  final double radius;
  final bool photo;
  const WordArt(this.word, {super.key, this.size = 96, this.height, this.radius = 24, this.photo = true});
  @override
  State<WordArt> createState() => _WordArtState();
}

class _WordArtState extends State<WordArt> {
  File? file;
  int _gen = 0;

  @override
  void initState() {
    super.initState();
    WordPhotos.changed.addListener(_reload);
    _load();
  }

  @override
  void didUpdateWidget(WordArt old) {
    super.didUpdateWidget(old);
    if (old.word.id != widget.word.id) {
      file = null;
      _load();
    }
  }

  @override
  void dispose() {
    WordPhotos.changed.removeListener(_reload);
    super.dispose();
  }

  void _reload() {
    file = null;
    _load();
  }

  Future<void> _load() async {
    if (!widget.photo) return;
    final g = ++_gen;
    final f = await WordPhotos.get(widget.word);
    if (!mounted || g != _gen) return;
    setState(() => file = f);
  }

  @override
  Widget build(BuildContext context) {
    final w = widget.word;
    final cols = WordVisuals.aura(w);
    final e = WordVisuals.emoji(w);
    final h = widget.height ?? widget.size;
    final f = file;
    return SizedBox(
      width: widget.size,
      height: h,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(widget.radius),
        child: Stack(fit: StackFit.expand, children: [
          CustomPaint(painter: _AuraPainter(WordVisuals._hash(w.id), cols)),
          if (f == null)
            Center(
              child: e != null
                  ? Text(e, style: TextStyle(fontSize: min(widget.size, h) * 0.46))
                  : Text(w.en.characters.first.toUpperCase(),
                      style: TextStyle(color: Colors.white, fontSize: min(widget.size, h) * 0.46, fontWeight: FontWeight.w900, shadows: const [Shadow(blurRadius: 12, color: Colors.black26)])),
            )
          else ...[
            Image.file(f, fit: BoxFit.cover, gaplessPlayback: true, errorBuilder: (_, __, ___) => const SizedBox.shrink()),
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [Colors.transparent, cols.last.withAlpha(110)]),
              ),
            ),
            if (e != null && widget.size >= 80)
              Positioned(
                left: 8,
                bottom: 8,
                child: Container(
                  padding: const EdgeInsets.all(5),
                  decoration: BoxDecoration(color: Colors.white.withAlpha(200), borderRadius: BorderRadius.circular(12)),
                  child: Text(e, style: TextStyle(fontSize: widget.size * 0.13)),
                ),
              ),
          ],
        ]),
      ),
    );
  }
}

/// Generative "aura": soft orbs and a ring placed by the word's hash.
class _AuraPainter extends CustomPainter {
  final int seed;
  final List<Color> cols;
  _AuraPainter(this.seed, this.cols);

  @override
  void paint(Canvas canvas, Size size) {
    final r = Offset.zero & size;
    canvas.drawRect(r, Paint()..shader = LinearGradient(colors: cols, begin: Alignment.topRight, end: Alignment.bottomLeft).createShader(r));
    final rnd = Random(seed);
    final m = max(size.width, size.height);
    for (var i = 0; i < 3; i++) {
      final c = Offset(rnd.nextDouble() * size.width, rnd.nextDouble() * size.height);
      final rad = m * (0.25 + rnd.nextDouble() * 0.35);
      canvas.drawCircle(
          c, rad, Paint()..shader = RadialGradient(colors: [Colors.white.withAlpha(70), Colors.white.withAlpha(0)]).createShader(Rect.fromCircle(center: c, radius: rad)));
    }
    final ring = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = max(1.0, m * 0.012)
      ..color = Colors.white.withAlpha(45);
    final c = Offset(size.width * (0.2 + rnd.nextDouble() * 0.6), size.height * (0.2 + rnd.nextDouble() * 0.6));
    canvas.drawCircle(c, m * (0.3 + rnd.nextDouble() * 0.2), ring);
    canvas.drawCircle(c, m * (0.12 + rnd.nextDouble() * 0.1), ring);
  }

  @override
  bool shouldRepaint(_AuraPainter o) => o.seed != seed;
}

/// Buttons under a word picture: another photo / my own picture / no photo.
class WordPhotoActions extends StatelessWidget {
  final Word word;
  const WordPhotoActions(this.word, {super.key});
  @override
  Widget build(BuildContext context) => Wrap(alignment: WrapAlignment.center, spacing: 4, children: [
        TextButton.icon(
          onPressed: () async {
            if (!Store.wordPhotos) Store.wordPhotos = true;
            await WordPhotos.next(word);
          },
          icon: const Icon(Icons.image_search_rounded, size: 18),
          label: const Text('عکس دیگر'),
        ),
        TextButton.icon(
          onPressed: () async {
            final ok = await WordPhotos.pickMine(word);
            if (context.mounted && ok) toast(context, 'تصویر خودت برای «${word.en}» ذخیره شد \uD83E\uDDE0');
          },
          icon: const Icon(Icons.add_photo_alternate_rounded, size: 18),
          label: const Text('تصویر خودم'),
        ),
        TextButton.icon(
          onPressed: () => WordPhotos.hide(word),
          icon: const Icon(Icons.hide_image_rounded, size: 18),
          label: const Text('بدون عکس'),
        ),
      ]);
}
