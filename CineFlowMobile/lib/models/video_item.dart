class VideoFileItem {
  VideoFileItem({
    required this.path,
    required this.name,
    required this.folder,
    required this.folderName,
    required this.sizeBytes,
    required this.modifiedMs,
    required this.ext,
    this.width = 0,
    this.height = 0,
    this.durationMs = 0,
    this.thumbPath = '',
  });

  final String path;
  final String name;
  final String folder;
  final String folderName;
  final int sizeBytes;
  final int modifiedMs;
  final String ext;
  int width;
  int height;
  int durationMs;
  String thumbPath;

  String get displayName {
    final dot = name.lastIndexOf('.');
    final stem = dot > 0 ? name.substring(0, dot) : name;
    return stem.replaceAll('.', ' ');
  }

  String get sizeLabel {
    if (sizeBytes <= 0) return '0 MB';
    final gb = sizeBytes / (1024 * 1024 * 1024);
    if (gb >= 1.0) return '${gb.toStringAsFixed(2)} GB';
    return '${(sizeBytes / (1024 * 1024)).round()} MB';
  }

  String get resolutionTag => classifyResolution(width, height);
}

String classifyResolution(int width, int height) {
  if (width >= 3600 || height >= 2000) return '4K';
  if (width >= 1800 || height >= 1000) return '1080p';
  if (width >= 1200 || height >= 680) return '720p';
  if (width >= 800 || height >= 440) return '480p';
  if (width >= 600 || height >= 340) return '360p';
  if (height > 0) return '${height}p';
  return '';
}

String formatDurationMs(int ms) {
  if (ms <= 0) return '';
  final totalSec = ms ~/ 1000;
  final h = totalSec ~/ 3600;
  final m = (totalSec % 3600) ~/ 60;
  final s = totalSec % 60;
  if (h > 0) {
    return '$h:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }
  return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
}

int naturalCompare(String a, String b) {
  final reg = RegExp(r'(\d+|\D+)');
  final ta = reg.allMatches(a.toLowerCase()).map((m) => m.group(0)!).toList();
  final tb = reg.allMatches(b.toLowerCase()).map((m) => m.group(0)!).toList();
  final len = ta.length < tb.length ? ta.length : tb.length;
  for (var i = 0; i < len; i++) {
    final na = int.tryParse(ta[i]);
    final nb = int.tryParse(tb[i]);
    if (na != null && nb != null) {
      if (na != nb) return na.compareTo(nb);
    } else {
      final c = ta[i].compareTo(tb[i]);
      if (c != 0) return c;
    }
  }
  return ta.length.compareTo(tb.length);
}
