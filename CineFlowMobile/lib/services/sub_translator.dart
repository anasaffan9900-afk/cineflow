import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

enum SubLanguageMode { hindi, hinglish }

class _SubCue {
  final String timestamp;
  final String text;
  const _SubCue(this.timestamp, this.text);
}

class SubTranslator {
  static const _sepToken = '88009911';
  static final _srtBlockRe = RegExp(
    r'(\d+\s*\r?\n)?(\d{1,2}:?\d{2}:\d{2}[,\.]\d{3}\s*-->\s*\d{1,2}:?\d{2}:\d{2}[,\.]\d{3}[^\r\n]*)\r?\n([\s\S]*?)(?=\r?\n\s*\r?\n|\s*$)',
  );
  static final _assLineRe = RegExp(
    r'^Dialogue:\s*\d+,(\d+:\d{2}:\d{2}\.\d{2}),(\d+:\d{2}:\d{2}\.\d{2}),[^,]*,[^,]*,\d+,\d+,\d+,[^,]*,(.*)$',
    multiLine: true,
  );
  static final _tagRe = RegExp(r'<[^>]+>|\{[^}]+\}');

  static const Map<String, String> _devCons = {
    'क': 'k', 'ख': 'kh', 'ग': 'g', 'घ': 'gh', 'ङ': 'ng',
    'च': 'ch', 'छ': 'chh', 'ज': 'j', 'झ': 'jh', 'ञ': 'ny',
    'ट': 't', 'ठ': 'th', 'ड': 'd', 'ढ': 'dh', 'ण': 'n',
    'त': 't', 'थ': 'th', 'द': 'd', 'ध': 'dh', 'न': 'n',
    'प': 'p', 'फ': 'ph', 'ब': 'b', 'भ': 'bh', 'म': 'm',
    'य': 'y', 'र': 'r', 'ल': 'l', 'व': 'v', 'श': 'sh',
    'ष': 'sh', 'स': 's', 'ह': 'h',
  };
  static const Map<String, String> _devVowels = {
    'अ': 'a', 'आ': 'aa', 'इ': 'i', 'ई': 'ee', 'उ': 'u', 'ऊ': 'oo',
    'ऋ': 'ri', 'ए': 'e', 'ऐ': 'ai', 'ओ': 'o', 'औ': 'au',
  };
  static const Map<String, String> _devMatras = {
    'ा': 'a', 'ि': 'i', 'ी': 'ee', 'ु': 'u', 'ू': 'oo', 'ृ': 'ri',
    'े': 'e', 'ै': 'ai', 'ो': 'o', 'ौ': 'au', 'ं': 'n', 'ँ': 'n', 'ः': 'h',
  };

  static final List<(RegExp, String)> _enIdiomPre = [
    (RegExp(r'\bnot\s+gonna\s+make\s+it\b|\bnot\s+going\s+to\s+make\s+it\b', caseSensitive: false), 'cannot survive this'),
    (RegExp(r"\byou(?:'re|\s+are)\s+gonna\s+make\s+it\b", caseSensitive: false), 'you will survive'),
    (RegExp(r'\bfinna\b', caseSensitive: false), 'going to'),
    (RegExp(r'^yeah([,.\s])', caseSensitive: false, multiLine: true), r'yes$1'),
    (RegExp(r'\bwork(?:ing)?\s+on\s+(?:my|your|his|her|their)\s+nerves\b', caseSensitive: false), 'irritating me a lot'),
    (RegExp(r'\bgetting\s+a\s+raise\b', caseSensitive: false), 'getting a salary increase'),
    (RegExp(r'\bhazard\s+pay\b', caseSensitive: false), 'extra risk money'),
    (RegExp(r'\brais(?:e|ed)\s+(him|her|me|you|them)\s+to\s+see\s+race\b', caseSensitive: false), r'brought $1 up to judge skin color'),
    (RegExp(r'\bin\s+person\b', caseSensitive: false), 'face to face'),
    (RegExp(r'\b(?:you\s+were|being)\s+roughed\s+up\b', caseSensitive: false), 'you were beaten up'),
    (RegExp(r'\bmess(?:ing)?\s+with\b', caseSensitive: false), 'troubling'),
    (RegExp(r'\bpissed\s+off\b', caseSensitive: false), 'very angry'),
    (RegExp(r'\bfreak(?:ing)?\s+out\b', caseSensitive: false), 'panicking'),
    (RegExp(r'\bchill\s+out\b', caseSensitive: false), 'relax'),
    (RegExp(r'\bhang\s+on\b', caseSensitive: false), 'wait a second'),
    (RegExp(r'\bgive\s+me\s+a\s+break\b', caseSensitive: false), 'leave it alone'),
  ];

  static final List<(RegExp, String)> _phraseReplaces = [
    (RegExp(r'\b(?:vetan\s+mein?\s+badhotari|salary\s+(?:vriddhi|me\s+increment))\b', caseSensitive: false), 'salary me hike'),
    (RegExp(r'\bkharch\s+vahan\b', caseSensitive: false), 'afford'),
    (RegExp(r'\bvaastav\s+mein?\b|\bdarasal\b', caseSensitive: false), 'actually'),
    (RegExp(r'\bvyaktigat\s+roop\s+se\b', caseSensitive: false), 'personally'),
    (RegExp(r'\bsamjhauta\s+baithak\b', caseSensitive: false), 'compromise meeting'),
    (RegExp(r'\bki\s+vyavastha\s+karne\b', caseSensitive: false), 'arrange karne'),
    (RegExp(r'\bka\s+anand\s+le\b', caseSensitive: false), 'enjoy kar'),
    (RegExp(r'\bgolibari\s+ki\s+suchana\b', caseSensitive: false), 'firing ki news'),
    (RegExp(r'\bsuchit\s+karen\b', caseSensitive: false), 'inform karo'),
    (RegExp(r'\basliyat\s+mein?\b', caseSensitive: false), 'actually'),
    (RegExp(r'\bspasht\s+roop\s+se\b', caseSensitive: false), 'clearly'),
    (RegExp(r'\bsachmuch\s+mein?\b', caseSensitive: false), 'sach me'),
    (RegExp(r'\bkshama\s+karen\b|\bmaaf\s+kijiye\b|\bkshama\s+chahata\b', caseSensitive: false), 'sorry'),
    (RegExp(r'\bmujhse\s+maafi\s+mango\b', caseSensitive: false), 'mujhse sorry bolo'),
    (RegExp(r'\bdhanyavaad\b|\bdhanyavad\b', caseSensitive: false), 'thanks'),
    (RegExp(r'\baapka\s+swagat\s+hai\b', caseSensitive: false), 'welcome'),
    (RegExp(r'\bkripya\b', caseSensitive: false), 'please'),
    (RegExp(r'\bkya\s+aap\s+nishchit\s+hain?\b', caseSensitive: false), 'kya tum sure ho'),
    (RegExp(r'\bkya\s+bakwas\s+hai\b', caseSensitive: false), 'kya bakwaas hai'),
    (RegExp(r'\bkoi\s+baat\s+nahin?\b', caseSensitive: false), 'koi baat nahi'),
    (RegExp(r'\baavashyakta\s+hogi\b', caseSensitive: false), 'zaroorat padegi'),
    (RegExp(r'\baavashyakta\s+hai\b', caseSensitive: false), 'zaroorat hai'),
    (RegExp(r'\bplease\s+tension\s+na\s+karen\b', caseSensitive: false), 'please tension mat lo'),
    (RegExp(r'\bmujhe\s+aasha\s+hai\b', caseSensitive: false), 'umeed hai'),
    (RegExp(r'\benjoy\s+lenge\b', caseSensitive: false), 'enjoy karenge'),
    (RegExp(r'\bmere\s+saath\s+pitai\s+ki\b', caseSensitive: false), 'mujhe maara'),
    (RegExp(r'\bkar\s+me\b', caseSensitive: false), 'car me'),
    (RegExp(r'^hain,', caseSensitive: false, multiLine: true), 'Haan,'),
    (RegExp(r'\bmad[ia]+\b', caseSensitive: false), 'Madea'),
  ];

  static const Map<String, String> _wordReplaces = {
    'nahin': 'nahi',
    'hun': 'hoon',
    'han': 'hain',
    'sar': 'sir',
    'shriman': 'sir',
    'kamishnar': 'commissioner',
    'lakin': 'lekin',
    'kyonki': 'kyunki',
    'kyon': 'kyun',
    'men': 'me',
    'mein': 'me',
    'hamen': 'hume',
    'tumhen': 'tumhe',
    'unhen': 'unhe',
    'inhen': 'inhe',
    'unhonne': 'unhone',
    'vah': 'wo',
    'wah': 'wo',
    'yah': 'ye',
    've': 'wo log',
    'chahie': 'chahiye',
    'chahata': 'chahta',
    'chahati': 'chahti',
    'chahate': 'chahte',
    'lagata': 'lagta',
    'lagati': 'lagti',
    'lagate': 'lagte',
    'karata': 'karta',
    'karati': 'karti',
    'karate': 'karte',
    'jaegi': 'jayegi',
    'jaega': 'jayega',
    'vetan': 'salary',
    'badhotari': 'increment',
    'vriddhi': 'hike',
    'darasal': 'actually',
    'aavashyakta': 'zaroorat',
    'avashyak': 'zaroori',
    'jarur': 'zaroor',
    'jarurat': 'zaroorat',
    'vaastav': 'actually',
    'vastav': 'actually',
    'samasya': 'problem',
    'samadhan': 'solution',
    'sahayata': 'madad',
    'kshama': 'sorry',
    'pratiksha': 'intezaar',
    'prayas': 'koshish',
    'prayatna': 'koshish',
    'anurodh': 'request',
    'vishwas': 'bharosa',
    'shanka': 'doubt',
    'chinta': 'tension',
    'chintit': 'tensed',
    'prashna': 'sawaal',
    'uttar': 'jawaab',
    'sandesh': 'message',
    'sampark': 'contact',
    'chetavani': 'warning',
    'anumati': 'permission',
    'adhikar': 'haq',
    'swatantra': 'free',
    'apradhi': 'criminal',
    'hatya': 'murder',
    'suraksha': 'safety',
    'pariksha': 'exam',
    'vidyalaya': 'school',
    'mahavidyalaya': 'college',
    'chikitsak': 'doctor',
    'chikitsalaya': 'hospital',
    'aspatal': 'hospital',
    'aushadhi': 'dawai',
    'nyayalaya': 'court',
    'vaahan': 'gaadi',
    'durghatna': 'accident',
    'ghatna': 'incident',
    'sthiti': 'haalat',
    'parivartan': 'change',
    'avsar': 'mauka',
    'bhavishya': 'future',
    'samay': 'time',
    'vishesh': 'special',
    'sadhaaran': 'normal',
    'sambhav': 'possible',
    'asambhav': 'impossible',
    'nishchit': 'pakka',
    'yadi': 'agar',
    'parantu': 'par',
    'kintu': 'lekin',
    'athava': 'ya',
    'evam': 'aur',
    'tatha': 'aur',
    'turant': 'abhi',
    'shighra': 'jaldi',
    'keval': 'sirf',
    'maatra': 'sirf',
    'sampurna': 'poora',
    'uchit': 'sahi',
    'anuchit': 'galat',
    'krodhit': 'gussa',
    'prasann': 'khush',
    'dukhit': 'udaas',
    'mahila': 'ladki',
    'mahilaon': 'ladkiyon',
    'purush': 'aadmi',
    'vyakti': 'banda',
    'murkh': 'bewakoof',
    'moorkh': 'bewakoof',
    'shant': 'shaant',
    'samapt': 'khatam',
    'shuruaat': 'start',
    'antim': 'last',
    'pratham': 'pehla',
    'prapt': 'haasil',
    'pradaan': 'dena',
    'parichay': 'intro',
    'uddeshya': 'maqsad',
    'parinam': 'result',
    'khatarnak': 'dangerous',
    'narak': 'hell',
    'diwaliya': 'bankrupt',
    'apmaan': 'insult',
    'shandar': 'awesome',
    'badhiya': 'badiya',
    'spasht': 'clear',
    'spashtata': 'clarity',
    'vyavastha': 'arrange',
    'sthapit': 'fix',
    'suchana': 'news',
    'suchit': 'inform',
    'bhojan': 'khana',
    'anand': 'enjoy',
    'imarat': 'building',
    'samarthan': 'support',
    'samarpan': 'surrender',
    'aasha': 'umeed',
    'baithak': 'meeting',
    'golibari': 'firing',
    'tainat': 'deploy',
    'maarpeet': 'pitai',
    'honth': 'lips',
    'hothon': 'lips',
    'khun': 'khoon',
    'bhagya': 'kismat',
    'swayam': 'khud',
    'uphaar': 'gift',
    'adbhut': 'kamaal',
    'priye': 'dear',
  };

  static final RegExp _wordRe = () {
    final keys = _wordReplaces.keys.toList()..sort((a, b) => b.length.compareTo(a.length));
    return RegExp('\\b(${keys.join('|')})\\b', caseSensitive: false);
  }();

  static String devanagariToHinglish(String text) {
    final runes = text.runes.toList();
    final sb = StringBuffer();
    for (var i = 0; i < runes.length; i++) {
      final ch = String.fromCharCode(runes[i]);
      final nxt = i + 1 < runes.length ? String.fromCharCode(runes[i + 1]) : '';
      if (_devCons.containsKey(ch)) {
        final cons = _devCons[ch]!;
        if (nxt == '्') {
          sb.write(cons);
          i++;
        } else if (_devMatras.containsKey(nxt)) {
          sb.write('$cons${_devMatras[nxt]}');
          i++;
        } else {
          final isDevNext = nxt.isNotEmpty && nxt.codeUnitAt(0) >= 0x0900 && nxt.codeUnitAt(0) <= 0x097F;
          sb.write(isDevNext ? '${cons}a' : cons);
        }
      } else if (_devVowels.containsKey(ch)) {
        sb.write(_devVowels[ch]);
      } else if (_devMatras.containsKey(ch)) {
        sb.write(_devMatras[ch]);
      } else if (ch == '।') {
        sb.write('.');
      } else {
        sb.write(ch);
      }
    }
    return sb.toString();
  }

  static String toNaturalHinglish(String text) {
    var s = text.replaceAll(_tagRe, '').trim();
    if (s.startsWith("'") || s.startsWith('"')) s = s.substring(1);
    if (s.endsWith("'") || s.endsWith('"')) s = s.substring(0, s.length - 1);
    s = s.replaceAll(RegExp(r'\s+'), ' ');
    s = s.replaceAllMapped(_wordRe, (m) {
      final k = (m.group(0) ?? '').toLowerCase();
      return _wordReplaces[k] ?? (m.group(0) ?? '');
    });
    for (final rule in _phraseReplaces) {
      s = s.replaceAll(rule.$1, rule.$2);
    }
    s = s.replaceAll(RegExp(r'\s+([,.!?])'), r'$1').trim();
    if (s.isNotEmpty && RegExp(r'[a-z]').hasMatch(s[0])) {
      s = s[0].toUpperCase() + s.substring(1);
    }
    return s;
  }

  static File? findAdjacentSrt(String videoPath) {
    final vf = File(videoPath);
    final dir = vf.parent;
    final name = vf.uri.pathSegments.last;
    final dot = name.lastIndexOf('.');
    final stem = dot > 0 ? name.substring(0, dot) : name;

    final candidates = [
      '${dir.path}/$stem.en.srt',
      '${dir.path}/$stem.eng.srt',
      '${dir.path}/$stem.srt',
      '${dir.path}/$stem.en.vtt',
      '${dir.path}/$stem.vtt',
      '${dir.path}/$stem.ass',
    ];
    for (final c in candidates) {
      final f = File(c);
      if (f.existsSync() && f.lengthSync() > 20) return f;
    }

    try {
      final stemLow = stem.toLowerCase();
      for (final ent in dir.listSync(followLinks: false)) {
        if (ent is File) {
          final fn = ent.uri.pathSegments.last.toLowerCase();
          if ((fn.endsWith('.srt') || fn.endsWith('.vtt') || fn.endsWith('.ass') || fn.endsWith('.ssa')) &&
              fn.startsWith(stemLow) &&
              !fn.endsWith('.hi.srt') &&
              !fn.endsWith('.hinglish.srt')) {
            return ent;
          }
        }
      }
    } catch (_) {}
    return null;
  }

  static (String, int?) _cleanMovieTitleYear(String videoPath) {
    var stem = File(videoPath).uri.pathSegments.last;
    final dot = stem.lastIndexOf('.');
    if (dot > 0) stem = stem.substring(0, dot);
    stem = stem.replaceFirst(RegExp(r'^\d{1,2}[\.\-\s]+(?=[A-Za-z])'), '');
    final ym = RegExp(r'\b(19\d{2}|20\d{2})\b').firstMatch(stem);
    int? year;
    if (ym != null) {
      year = int.tryParse(ym.group(1)!);
      stem = stem.substring(0, ym.start);
    }
    stem = stem.replaceFirst(
      RegExp(r'\b(720p|1080p|2160p|4k|web-?dl|bluray|brrip|hdrip|x264|x265|hevc|hindi|english|esub|dual)\b.*', caseSensitive: false),
      '',
    );
    final title = stem.replaceAll(RegExp(r'[\._\(\)\[\]]+'), ' ').replaceAll(RegExp(r'^[\s\-_]+|[\s\-_]+$'), '');
    return (title, year);
  }

  static List<int>? _extractFirstSrtFromZipBytes(Uint8List zipBytes) {
    final bd = ByteData.sublistView(zipBytes);
    var offset = 0;
    while (offset + 30 <= zipBytes.length) {
      final sig = bd.getUint32(offset, Endian.little);
      if (sig != 0x04034B50) break;
      final flags = bd.getUint16(offset + 6, Endian.little);
      final method = bd.getUint16(offset + 8, Endian.little);
      var compSize = bd.getUint32(offset + 18, Endian.little);
      final nameLen = bd.getUint16(offset + 26, Endian.little);
      final extraLen = bd.getUint16(offset + 28, Endian.little);
      final nameStart = offset + 30;
      if (nameStart + nameLen + extraLen > zipBytes.length) break;
      final fname = utf8.decode(zipBytes.sublist(nameStart, nameStart + nameLen), allowMalformed: true).toLowerCase();
      final dataStart = nameStart + nameLen + extraLen;

      if ((flags & 0x08) != 0 && compSize == 0) {
        // Data descriptor fallback: scan to next PK signature
        var nextPk = dataStart;
        while (nextPk + 4 <= zipBytes.length) {
          if (bd.getUint32(nextPk, Endian.little) == 0x04034B50 ||
              bd.getUint32(nextPk, Endian.little) == 0x02014B50 ||
              bd.getUint32(nextPk, Endian.little) == 0x08074B50) {
            break;
          }
          nextPk++;
        }
        compSize = nextPk - dataStart;
      }
      if (dataStart + compSize > zipBytes.length) break;
      final payload = zipBytes.sublist(dataStart, dataStart + compSize);
      if (fname.endsWith('.srt')) {
        if (method == 0) return payload;
        if (method == 8) return ZLibCodec(raw: true).decode(payload);
      }
      offset = dataStart + compSize;
      if ((flags & 0x08) != 0 && offset + 12 <= zipBytes.length && bd.getUint32(offset, Endian.little) == 0x08074B50) {
        offset += 16;
      }
    }
    return null;
  }

  static Future<bool> fetchOnlineEnglishSrt(String videoPath, File outSrt) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 7);
    try {
      final (title, year) = _cleanMovieTitleYear(videoPath);
      if (title.length < 2) return false;
      final alnum = title.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
      final firstCh = alnum.isNotEmpty ? alnum[0] : 'a';
      final q = Uri.encodeComponent(year != null ? '$title $year' : title);
      final imdbReq = await client.getUrl(Uri.parse('https://v3.sg.media-imdb.com/suggestion/$firstCh/$q.json'));
      imdbReq.headers.set('User-Agent', 'Mozilla/5.0');
      final imdbRes = await imdbReq.close().timeout(const Duration(seconds: 7));
      if (imdbRes.statusCode != 200) return false;
      final imdbJson = jsonDecode(await imdbRes.transform(utf8.decoder).join()) as Map<String, dynamic>;
      var cands = (imdbJson['d'] as List<dynamic>? ?? const [])
          .where((x) => x is Map && (x['id'] ?? '').toString().startsWith('tt'))
          .cast<Map<String, dynamic>>()
          .toList();
      if (cands.isEmpty) return false;
      if (year != null) {
        final exact = cands.where((x) {
          final y = x['y'];
          return y is num && (y.toInt() - year).abs() <= 1;
        }).toList();
        if (exact.isNotEmpty) cands = exact;
      }
      final ttId = cands.first['id'].toString();

      final pReq = await client.getUrl(Uri.parse('https://yifysubtitles.ch/movie-imdb/$ttId'));
      pReq.headers.set('User-Agent', 'Mozilla/5.0');
      final pRes = await pReq.close().timeout(const Duration(seconds: 9));
      if (pRes.statusCode != 200) return false;
      final html = await pRes.transform(utf8.decoder).join();

      final links = RegExp(r'href="(/subtitles/[^"]+)"', caseSensitive: false)
          .allMatches(html)
          .map((m) => m.group(1)!)
          .toList();
      final eng = links.where((l) => l.toLowerCase().contains('-english-yify-')).toList();
      final pure = eng
          .where((l) => !RegExp(r'-(dutch|french|spanish|arabic|german|italian|portuguese)-english-', caseSensitive: false).hasMatch(l))
          .toList();
      final pick = (pure.isNotEmpty ? pure : eng).firstOrNull;
      if (pick == null) return false;

      final subPage = 'https://yifysubtitles.ch$pick';
      final spReq = await client.getUrl(Uri.parse(subPage));
      spReq.headers.set('User-Agent', 'Mozilla/5.0');
      final spRes = await spReq.close().timeout(const Duration(seconds: 8));
      if (spRes.statusCode != 200) return false;
      final pHtml = await spRes.transform(utf8.decoder).join();
      final zipMatch = RegExp(r'href="([^"]+\.zip)"', caseSensitive: false).firstMatch(pHtml);
      if (zipMatch == null) return false;
      final zRaw = zipMatch.group(1)!;
      final zUrl = zRaw.startsWith('http') ? zRaw : 'https://yifysubtitles.ch$zRaw';

      final zReq = await client.getUrl(Uri.parse(zUrl));
      zReq.headers.set('User-Agent', 'Mozilla/5.0');
      zReq.headers.set('Referer', subPage);
      final zRes = await zReq.close().timeout(const Duration(seconds: 12));
      if (zRes.statusCode != 200) return false;
      final chunks = <int>[];
      await for (final c in zRes) {
        chunks.addAll(c);
      }
      final srtBytes = _extractFirstSrtFromZipBytes(Uint8List.fromList(chunks));
      if (srtBytes == null || srtBytes.length < 100) return false;
      await outSrt.writeAsBytes(srtBytes, flush: true);
      return outSrt.existsSync() && outSrt.lengthSync() > 100;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  static List<_SubCue> _parseCues(String raw, String pathLower) {
    final cues = <_SubCue>[];
    if (pathLower.endsWith('.ass') || pathLower.endsWith('.ssa')) {
      for (final m in _assLineRe.allMatches(raw)) {
        final s = _assTsToSrt(m.group(1)!);
        final e = _assTsToSrt(m.group(2)!);
        final txt = (m.group(3) ?? '')
            .replaceAll(r'\N', ' ')
            .replaceAll(r'\n', ' ')
            .replaceAll(_tagRe, '')
            .trim();
        if (txt.isNotEmpty) cues.add(_SubCue('$s --> $e', txt));
      }
      if (cues.isNotEmpty) return cues;
    }

    for (final m in _srtBlockRe.allMatches(raw)) {
      var ts = (m.group(2) ?? '').trim().replaceAll('.', ',');
      if (RegExp(r'^\d{2}:\d{2},\d{3}').hasMatch(ts)) {
        ts = ts.replaceAllMapped(RegExp(r'\b(\d{2}:\d{2},\d{3})\b'), (mm) => '00:${mm.group(1)}');
      }
      final body = (m.group(3) ?? '')
          .replaceAll(_tagRe, '')
          .replaceAll(RegExp(r'\r?\n'), ' ')
          .trim();
      if (body.isNotEmpty) {
        cues.add(_SubCue(ts, body));
      }
    }
    return cues;
  }

  static String _assTsToSrt(String assTs) {
    final parts = assTs.split('.');
    final hms = parts[0].split(':');
    final h = hms[0].padLeft(2, '0');
    final ms = (parts.length > 1 ? parts[1] : '00').padRight(3, '0').substring(0, 3);
    return '$h:${hms[1]}:${hms[2]},$ms';
  }

  static Future<List<String>?> _translateBatchOnline(
    List<String> lines, {
    SubLanguageMode mode = SubLanguageMode.hinglish,
  }) async {
    if (lines.isEmpty) return [];
    final preLines = <String>[
      for (final ln in lines)
        if (mode == SubLanguageMode.hinglish)
          _enIdiomPre.fold<String>(ln, (acc, rule) => acc.replaceAll(rule.$1, rule.$2))
        else
          ln,
    ];
    const sep = '\n$_sepToken\n';
    final payload = preLines.join(sep);
    final uri = Uri.parse(
      'https://translate.googleapis.com/translate_a/single'
      '?client=gtx&sl=en&tl=hi&dt=t&dt=rm&q=${Uri.encodeQueryComponent(payload)}',
    );
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final req = await client.getUrl(uri);
      req.headers.set('User-Agent', 'Mozilla/5.0');
      final res = await req.close().timeout(const Duration(seconds: 12));
      if (res.statusCode != 200) return null;
      final body = await res.transform(utf8.decoder).join();
      final decoded = jsonDecode(body) as List<dynamic>;
      final rows = decoded[0] as List<dynamic>? ?? const [];

      final hiBuf = StringBuffer();
      final rmBuf = StringBuffer();
      for (final seg in rows) {
        if (seg is! List) continue;
        if (seg.isNotEmpty && seg[0] != null) hiBuf.write(seg[0].toString());
        if (seg.length > 2 && seg[0] == null && seg[2] != null) rmBuf.write(seg[2].toString());
      }

      final hiStr = hiBuf.toString();
      final rmStr = rmBuf.toString();
      final useRm = mode == SubLanguageMode.hinglish && rmStr.trim().isNotEmpty;
      final parts = (useRm ? rmStr : hiStr).split(_sepToken).map((e) => e.trim()).toList();
      if (parts.length != lines.length) return null;

      return [
        for (var i = 0; i < parts.length; i++)
          if (parts[i].isEmpty)
            lines[i]
          else if (mode == SubLanguageMode.hinglish)
            toNaturalHinglish(useRm ? parts[i] : devanagariToHinglish(parts[i]))
          else
            parts[i],
      ];
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static Future<(List<String>, bool)> translateLines(
    List<String> lines, {
    SubLanguageMode mode = SubLanguageMode.hinglish,
  }) async {
    final res = await _translateBatchOnline(lines, mode: mode);
    if (res != null) return (res, true);

    final fallback = <String>[];
    var anyOnline = false;
    for (final line in lines) {
      final single = await _translateBatchOnline([line], mode: mode);
      if (single != null && single.isNotEmpty) {
        anyOnline = true;
        fallback.add(single.first);
      } else {
        fallback.add(line);
      }
    }
    return (fallback, anyOnline);
  }

  static Future<(File, bool)> translateSrtToHindi(
    File srtFile, {
    String? fallbackDir,
    SubLanguageMode mode = SubLanguageMode.hinglish,
  }) async {
    final raw = await srtFile.readAsString();
    final cues = _parseCues(raw, srtFile.path.toLowerCase());
    if (cues.isEmpty) {
      throw Exception('Valid subtitle cues nahi mile (.srt/.vtt/.ass)');
    }

    const batchSize = 24;
    final chunks = <List<String>>[];
    for (var i = 0; i < cues.length; i += batchSize) {
      final end = (i + batchSize < cues.length) ? i + batchSize : cues.length;
      chunks.add([for (var k = i; k < end; k++) cues[k].text]);
    }

    final translatedChunks = List<List<String>>.filled(chunks.length, const []);
    var usedOnline = false;
    const concurrency = 4;

    for (var start = 0; start < chunks.length; start += concurrency) {
      final end = (start + concurrency < chunks.length) ? start + concurrency : chunks.length;
      final futures = <Future<void>>[];
      for (var cIdx = start; cIdx < end; cIdx++) {
        futures.add(() async {
          final (res, online) = await translateLines(chunks[cIdx], mode: mode);
          translatedChunks[cIdx] = res;
          if (online) usedOnline = true;
        }());
      }
      await Future.wait(futures);
    }

    final translated = <String>[for (final sub in translatedChunks) ...sub];
    final outBuffer = StringBuffer();
    for (var i = 0; i < cues.length; i++) {
      outBuffer.writeln('${i + 1}');
      outBuffer.writeln(cues[i].timestamp);
      outBuffer.writeln(translated[i]);
      outBuffer.writeln();
    }

    final suffix = mode == SubLanguageMode.hinglish ? '.hinglish.srt' : '.hi.srt';
    final baseName = srtFile.uri.pathSegments.last.replaceAll(RegExp(r'\.(srt|vtt|ass|ssa)$', caseSensitive: false), '');

    if (fallbackDir != null && fallbackDir.isNotEmpty) {
      final safeOut = File('$fallbackDir/$baseName$suffix');
      await safeOut.writeAsString(outBuffer.toString(), encoding: utf8);
      return (safeOut, usedOnline);
    }

    final dirPath = srtFile.parent.path;
    try {
      final outFile = File('$dirPath/$baseName$suffix');
      await outFile.writeAsString(outBuffer.toString(), encoding: utf8);
      return (outFile, usedOnline);
    } catch (_) {
      final alt = File('${Directory.systemTemp.path}/$baseName$suffix');
      await alt.writeAsString(outBuffer.toString(), encoding: utf8);
      return (alt, usedOnline);
    }
  }
}
