import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/video_item.dart';

class LibraryService {
  LibraryService._();
  static final LibraryService instance = LibraryService._();

  static const _channel = MethodChannel('cineflow/media');
  static const videoExts = {
    'mkv', 'mp4', 'avi', 'mov', 'webm', 'm4v', 'flv', 'ts', 'm2ts', 'wmv', '3gp',
  };
  static const _skipDirs = {
    'android', 'cache', '.thumbnails', 'thumbnails', '.trash', 'lost.dir',
  };

  static String normPath(String raw) {
    var p = raw.trim().replaceAll('\\', '/');
    while (p.length > 1 && p.endsWith('/')) {
      p = p.substring(0, p.length - 1);
    }
    if (p.startsWith('/sdcard/')) {
      p = '/storage/emulated/0/${p.substring('/sdcard/'.length)}';
    } else if (p == '/sdcard') {
      p = '/storage/emulated/0';
    }
    return p;
  }

  SharedPreferences? _prefs;
  String _cacheDir = '';

  Future<void> init() async {
    _prefs ??= await SharedPreferences.getInstance();
    if (_cacheDir.isEmpty) {
      final dir = await getTemporaryDirectory();
      _cacheDir = dir.path;
    }
  }

  Future<bool> ensureStoragePermission() async {
    if (!Platform.isAndroid) return true;
    var videos = await Permission.videos.status;
    var storage = await Permission.storage.status;
    var manage = await Permission.manageExternalStorage.status;

    if (manage.isGranted || videos.isGranted || storage.isGranted) {
      return true;
    }

    final req = await [
      Permission.videos,
      Permission.storage,
    ].request();

    if (req[Permission.videos]?.isGranted == true ||
        req[Permission.storage]?.isGranted == true) {
      return true;
    }

    manage = await Permission.manageExternalStorage.request();
    return manage.isGranted;
  }

  Future<bool> requestAllFilesAccess() async {
    final res = await Permission.manageExternalStorage.request();
    return res.isGranted;
  }

  Future<String?> getInitialExternalUri() async {
    try {
      return await _channel.invokeMethod<String>('getInitialUri');
    } catch (_) {
      return null;
    }
  }

  Future<List<VideoFileItem>> scanLocalVideos() async {
    await init();
    final roots = <Directory>[
      Directory('/storage/emulated/0'),
    ];
    final custom = getCustomFolders();
    for (final c in custom) {
      final d = Directory(c);
      if (d.existsSync()) roots.add(d);
    }

    final seenPaths = <String>{};
    final found = <VideoFileItem>[];
    final cachedMeta = _loadMetaCache();

    void walk(Directory dir, int depth) {
      if (depth > 5) return;
      List<FileSystemEntity> entries;
      try {
        entries = dir.listSync(followLinks: false);
      } catch (_) {
        return;
      }
      for (final entity in entries) {
        final path = normPath(entity.path);
        final name = path.split('/').last;
        final lowName = name.toLowerCase();
        if (lowName.startsWith('.')) continue;

        if (entity is Directory) {
          if (_skipDirs.contains(lowName)) continue;
          walk(entity, depth + 1);
        } else if (entity is File) {
          final dot = lowName.lastIndexOf('.');
          if (dot < 0) continue;
          final ext = lowName.substring(dot + 1);
          if (!videoExts.contains(ext)) continue;
          if (!seenPaths.add(path.toLowerCase())) continue;

          try {
            final stat = entity.statSync();
            if (stat.size < 100 * 1024) continue; // skip tiny corrupt stubs
            final parent = normPath(entity.parent.path);
            final folderName = parent == '/storage/emulated/0'
                ? 'Internal Storage'
                : parent.split('/').last;
            final meta = cachedMeta[path];
            final rawThumb = (meta?['thumbPath'] as String?) ?? '';
            final validThumb = rawThumb.endsWith('_v2.jpg') && File(rawThumb).existsSync()
                ? rawThumb
                : '';
            found.add(
              VideoFileItem(
                path: path,
                name: name,
                folder: parent,
                folderName: folderName,
                sizeBytes: stat.size,
                modifiedMs: stat.modified.millisecondsSinceEpoch,
                ext: ext.toUpperCase(),
                width: (meta?['width'] as num?)?.toInt() ?? 0,
                height: (meta?['height'] as num?)?.toInt() ?? 0,
                durationMs: (meta?['durationMs'] as num?)?.toInt() ?? 0,
                thumbPath: validThumb,
              ),
            );
          } catch (_) {
            continue;
          }
        }
      }
    }

    for (final root in roots) {
      if (root.existsSync()) {
        walk(root, 0);
      }
    }

    found.sort((a, b) => naturalCompare(a.name, b.name));
    return found;
  }

  Future<Map<String, dynamic>?> extractMetaAndThumb(
    VideoFileItem item, {
    bool persist = true,
  }) async {
    await init();
    try {
      final res = await _channel.invokeMapMethod<String, dynamic>(
        'getVideoMeta',
        {'path': item.path, 'cacheDir': _cacheDir},
      );
      if (res != null) {
        item.width = (res['width'] as num?)?.toInt() ?? item.width;
        item.height = (res['height'] as num?)?.toInt() ?? item.height;
        item.durationMs = (res['durationMs'] as num?)?.toInt() ?? item.durationMs;
        final thumb = (res['thumbPath'] as String?) ?? '';
        if (thumb.isNotEmpty && File(thumb).existsSync()) {
          item.thumbPath = thumb;
        }
        if (persist) {
          await _saveSingleMeta(item);
        }
      }
      return res;
    } catch (_) {
      return null;
    }
  }

  Future<void> saveMetaBatch(List<VideoFileItem> items) async {
    if (items.isEmpty) return;
    await init();
    final map = _loadMetaCache();
    for (final item in items) {
      map[item.path] = {
        'width': item.width,
        'height': item.height,
        'durationMs': item.durationMs,
        'thumbPath': item.thumbPath,
      };
    }
    await _prefs?.setString('meta_cache_v1', jsonEncode(map));
  }

  Map<String, Map<String, dynamic>> _loadMetaCache() {
    final raw = _prefs?.getString('meta_cache_v1');
    if (raw == null || raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      return decoded.map((k, v) => MapEntry(k, Map<String, dynamic>.from(v as Map)));
    } catch (_) {
      return {};
    }
  }

  Future<void> _saveSingleMeta(VideoFileItem item) async {
    final map = _loadMetaCache();
    map[item.path] = {
      'width': item.width,
      'height': item.height,
      'durationMs': item.durationMs,
      'thumbPath': item.thumbPath,
    };
    await _prefs?.setString('meta_cache_v1', jsonEncode(map));
  }

  Map<String, int> getPositions() {
    final raw = _prefs?.getString('resume_positions_v1');
    if (raw == null || raw.isEmpty) return {};
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      return map.map((k, v) => MapEntry(k, (v as num).toInt()));
    } catch (_) {
      return {};
    }
  }

  Future<void> savePosition(String path, int posMs, int durMs) async {
    await init();
    final map = getPositions();
    final watched = getWatched().toSet();
    if (durMs > 0 && posMs > durMs - 25000) {
      map.remove(path);
      watched.add(path);
      await _prefs?.setStringList('watched_v1', watched.toList());
    } else if (posMs > 8000) {
      map[path] = posMs;
    }
    await _prefs?.setString('resume_positions_v1', jsonEncode(map));
  }

  Future<void> clearPosition(String path) async {
    await init();
    final map = getPositions();
    map.remove(path);
    await _prefs?.setString('resume_positions_v1', jsonEncode(map));
  }

  Future<void> clearAllPositions() async {
    await init();
    await _prefs?.remove('resume_positions_v1');
  }

  List<String> getWatched() => _prefs?.getStringList('watched_v1') ?? [];

  Future<void> toggleWatched(String path) async {
    await init();
    final w = getWatched().toSet();
    if (w.contains(path)) {
      w.remove(path);
    } else {
      w.add(path);
      await clearPosition(path);
    }
    await _prefs?.setStringList('watched_v1', w.toList());
  }

  List<String> getCustomFolders() => _prefs?.getStringList('custom_folders_v1') ?? [];

  Future<void> addCustomFolder(String dir) async {
    await init();
    final list = getCustomFolders();
    if (!list.contains(dir)) {
      list.add(dir);
      await _prefs?.setStringList('custom_folders_v1', list);
    }
  }

  bool get isGridMode => _prefs?.getBool('grid_mode_v1') ?? false;
  Future<void> setGridMode(bool v) async => _prefs?.setBool('grid_mode_v1', v);

  String get sortBy => _prefs?.getString('sort_by_v1') ?? 'name';
  Future<void> setSortBy(String v) async => _prefs?.setString('sort_by_v1', v);

  int get nightGamma => _prefs?.getInt('night_gamma_v1') ?? 0;
  Future<void> setNightGamma(int v) async => _prefs?.setInt('night_gamma_v1', v);

  String get eqPreset => _prefs?.getString('eq_preset_v1') ?? 'off';
  Future<void> setEqPreset(String v) async => _prefs?.setString('eq_preset_v1', v);

  double get subSize => _prefs?.getDouble('sub_size_v1') ?? 40.0;
  Future<void> setSubSize(double v) async => _prefs?.setDouble('sub_size_v1', v);

  String get subColor => _prefs?.getString('sub_color_v1') ?? '#FFFFFFFF';
  Future<void> setSubColor(String v) async => _prefs?.setString('sub_color_v1', v);

  String get subBack => _prefs?.getString('sub_back_v1') ?? '#AF000000';
  Future<void> setSubBack(String v) async => _prefs?.setString('sub_back_v1', v);

  static String vaultDirForPath(String origPath) {
    final p = normPath(origPath);
    if (p.startsWith('/storage/emulated/0/')) {
      return '/storage/emulated/0/.CineFlowVault';
    }
    final parts = p.split('/');
    if (parts.length >= 3 && parts[1] == 'storage') {
      return '/storage/${parts[2]}/.CineFlowVault';
    }
    return '/storage/emulated/0/.CineFlowVault';
  }

  static bool isVaultedPath(String path) =>
      normPath(path).toLowerCase().contains('/.cineflowvault/');

  Future<bool> hasAllFilesAccess() async {
    if (!Platform.isAndroid) return true;
    return await Permission.manageExternalStorage.isGranted;
  }

  Future<bool> requestAllFilesAccessForVault() async {
    if (!Platform.isAndroid) return true;
    if (await Permission.manageExternalStorage.isGranted) return true;
    final res = await Permission.manageExternalStorage.request();
    return res.isGranted;
  }

  Map<String, Map<String, dynamic>> _loadVaultRecords() {
    var raw = _prefs?.getString('vault_records_v1') ?? '';
    if (raw.isEmpty) {
      try {
        final backup = File('/storage/emulated/0/.CineFlowVault/.vault_index.json');
        if (backup.existsSync()) raw = backup.readAsStringSync();
      } catch (_) {}
    }
    if (raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      return decoded.map((k, v) => MapEntry(k, Map<String, dynamic>.from(v as Map)));
    } catch (_) {
      return {};
    }
  }

  Future<void> _saveVaultRecords(Map<String, Map<String, dynamic>> map) async {
    final encoded = jsonEncode(map);
    await _prefs?.setString('vault_records_v1', encoded);
    try {
      final dir = Directory('/storage/emulated/0/.CineFlowVault');
      if (!dir.existsSync()) dir.createSync(recursive: true);
      await File('${dir.path}/.vault_index.json').writeAsString(encoded);
    } catch (_) {}
  }

  Future<void> _migratePathKeys(String fromPath, String toPath) async {
    final posMap = getPositions();
    if (posMap.containsKey(fromPath)) {
      posMap[toPath] = posMap.remove(fromPath)!;
      await _prefs?.setString('resume_positions_v1', jsonEncode(posMap));
    }
    final watched = getWatched().toSet();
    if (watched.remove(fromPath)) {
      watched.add(toPath);
      await _prefs?.setStringList('watched_v1', watched.toList());
    }
    final meta = _loadMetaCache();
    if (meta.containsKey(fromPath)) {
      meta[toPath] = meta.remove(fromPath)!;
      await _prefs?.setString('meta_cache_v1', jsonEncode(meta));
    }
  }

  List<VideoFileItem> getVaultVideoItems() {
    final records = _loadVaultRecords();
    final meta = _loadMetaCache();
    final items = <VideoFileItem>[];
    for (final entry in records.entries) {
      final vp = entry.key;
      final r = entry.value;
      if (!File(vp).existsSync()) continue;
      final m = meta[vp];
      final rawThumb = (m?['thumbPath'] as String?) ?? (r['thumbPath'] as String?) ?? '';
      final validThumb = rawThumb.endsWith('_v2.jpg') && File(rawThumb).existsSync()
          ? rawThumb
          : '';
      items.add(
        VideoFileItem(
          path: vp,
          name: (r['origName'] as String?) ?? vp.split('/').last,
          folder: (r['origFolder'] as String?) ?? '/storage/emulated/0',
          folderName: (r['origFolderName'] as String?) ?? 'Private',
          sizeBytes: (r['sizeBytes'] as num?)?.toInt() ?? 0,
          modifiedMs: (r['modifiedMs'] as num?)?.toInt() ?? 0,
          ext: (r['ext'] as String?) ?? 'MP4',
          width: (m?['width'] as num?)?.toInt() ?? (r['width'] as num?)?.toInt() ?? 0,
          height: (m?['height'] as num?)?.toInt() ?? (r['height'] as num?)?.toInt() ?? 0,
          durationMs: (m?['durationMs'] as num?)?.toInt() ?? (r['durationMs'] as num?)?.toInt() ?? 0,
          thumbPath: validThumb,
        ),
      );
    }
    items.sort((a, b) => naturalCompare(a.name, b.name));
    return items;
  }

  Future<bool> lockVideoToOsVault(VideoFileItem item) async {
    await init();
    if (!await requestAllFilesAccessForVault()) return false;
    if (isVaultedPath(item.path)) return true;
    final dir = vaultDirForPath(item.path);
    final seq = DateTime.now().microsecondsSinceEpoch;
    final vaultPath = '$dir/cf_$seq.cfv';
    bool ok = false;
    try {
      ok = await _channel.invokeMethod<bool>('moveAndHideMedia', {
            'origPath': item.path,
            'vaultPath': vaultPath,
          }) ??
          false;
    } catch (_) {
      ok = false;
    }
    if (!ok) return false;
    final records = _loadVaultRecords();
    records[vaultPath] = {
      'vaultPath': vaultPath,
      'origPath': item.path,
      'origFolder': item.folder,
      'origFolderName': item.folderName,
      'origName': item.name,
      'ext': item.ext,
      'sizeBytes': item.sizeBytes,
      'modifiedMs': item.modifiedMs,
      'width': item.width,
      'height': item.height,
      'durationMs': item.durationMs,
      'thumbPath': item.thumbPath,
    };
    await _saveVaultRecords(records);
    await _migratePathKeys(item.path, vaultPath);
    await setVideoPrivate(item.path, false);
    return true;
  }

  Future<bool> unlockVideoFromOsVault(String vaultPath) async {
    await init();
    if (!await requestAllFilesAccessForVault()) return false;
    final records = _loadVaultRecords();
    final rec = records[vaultPath];
    if (rec == null) {
      await setVideoPrivate(vaultPath, false);
      return true;
    }
    final origPath = (rec['origPath'] as String?) ?? '';
    if (origPath.isEmpty) return false;
    bool ok = false;
    try {
      ok = await _channel.invokeMethod<bool>('restoreHiddenMedia', {
            'vaultPath': vaultPath,
            'origPath': origPath,
          }) ??
          false;
    } catch (_) {
      ok = false;
    }
    if (!ok) return false;
    records.remove(vaultPath);
    await _saveVaultRecords(records);
    await _migratePathKeys(vaultPath, origPath);
    await setVideoPrivate(origPath, false);
    return true;
  }

  Future<int> lockFolderToOsVault(String folderPath, List<VideoFileItem> folderItems) async {
    await init();
    if (!await requestAllFilesAccessForVault()) return -1;
    final target = normPath(folderPath);
    final folders = getPrivateFolders();
    if (!folders.any((x) => x.toLowerCase() == target.toLowerCase())) {
      folders.add(target);
      await _prefs?.setStringList('private_folders_v1', folders);
    }
    var count = 0;
    for (final item in folderItems) {
      if (isVaultedPath(item.path)) continue;
      if (await lockVideoToOsVault(item)) count++;
    }
    return count;
  }

  Future<int> unlockFolderFromOsVault(String folderPath) async {
    await init();
    if (!await requestAllFilesAccessForVault()) return -1;
    final target = normPath(folderPath).toLowerCase();
    final records = _loadVaultRecords();
    final matchingVaultPaths = records.entries
        .where((e) => normPath((e.value['origFolder'] as String?) ?? '').toLowerCase() == target)
        .map((e) => e.key)
        .toList();
    var count = 0;
    for (final vp in matchingVaultPaths) {
      if (await unlockVideoFromOsVault(vp)) count++;
    }
    final folders = getPrivateFolders().where((x) => x.toLowerCase() != target).toList();
    await _prefs?.setStringList('private_folders_v1', folders);
    return count;
  }

  Future<bool> deleteVideoPermanently(VideoFileItem item) async {
    await init();
    if (!await requestAllFilesAccessForVault()) return false;
    bool ok = false;
    try {
      ok = await _channel.invokeMethod<bool>('deleteMediaPermanently', {'path': item.path}) ?? false;
    } catch (_) {
      ok = false;
    }
    if (!ok) return false;

    if (isVaultedPath(item.path)) {
      final records = _loadVaultRecords();
      if (records.remove(item.path) != null) {
        await _saveVaultRecords(records);
      }
    }
    await setVideoPrivate(item.path, false);
    await clearPosition(item.path);

    final watched = getWatched().where((p) => p != item.path).toList();
    await _prefs?.setStringList('watched_v1', watched);

    final meta = _loadMetaCache();
    if (meta.remove(item.path) != null) {
      await _prefs?.setString('meta_cache_v1', jsonEncode(meta));
    }
    if (item.thumbPath.isNotEmpty) {
      try {
        final tf = File(item.thumbPath);
        if (tf.existsSync()) tf.deleteSync();
      } catch (_) {}
    }
    return true;
  }

  Future<String?> createNewFolderOnDisk(String parentDir, String rawName) async {
    await init();
    if (!await requestAllFilesAccessForVault()) return null;
    final cleanName = rawName.trim().replaceAll(RegExp(r'[\\/:*?"<>|]+'), '_');
    if (cleanName.isEmpty || cleanName == '.' || cleanName == '..') return null;
    final cleanParent = normPath(parentDir);
    final targetDir = '$cleanParent/$cleanName';
    bool ok = false;
    try {
      ok = await _channel.invokeMethod<bool>('createFolderOnDisk', {'folderPath': targetDir}) ?? false;
    } catch (_) {
      ok = false;
    }
    if (!ok) return null;
    await addCustomFolder(targetDir);
    return targetDir;
  }

  Future<String?> renameVideoFile(VideoFileItem item, String newStem) async {
    await init();
    if (!await requestAllFilesAccessForVault()) return null;
    final cleanStem = newStem.trim().replaceAll(RegExp(r'[\\/:*?"<>|]+'), '_');
    if (cleanStem.isEmpty || cleanStem == '.' || cleanStem == '..') return null;
    final dot = item.name.lastIndexOf('.');
    final ext = dot > 0 ? item.name.substring(dot) : '';
    final dstPath = '${normPath(item.folder)}/$cleanStem$ext';
    if (dstPath == item.path || File(dstPath).existsSync()) return null;
    bool ok = false;
    try {
      ok = await _channel.invokeMethod<bool>('moveMediaToFolder', {
            'srcPath': item.path,
            'dstPath': dstPath,
          }) ??
          false;
    } catch (_) {
      ok = false;
    }
    if (!ok) return null;
    final oldPos = getPositions()[item.path] ?? 0;
    await clearPosition(item.path);
    if (oldPos > 0) await savePosition(dstPath, oldPos, item.durationMs);
    final isPriv = getPrivateVideos().any((p) => p.toLowerCase() == item.path.toLowerCase());
    if (isPriv) {
      await setVideoPrivate(item.path, false);
      await setVideoPrivate(dstPath, true);
    }
    final watched = getWatched();
    if (watched.contains(item.path)) {
      final updated = watched.map((p) => p == item.path ? dstPath : p).toList();
      await _prefs?.setStringList('watched_v1', updated);
    }
    final meta = _loadMetaCache();
    final oldMeta = meta.remove(item.path);
    if (oldMeta != null) {
      meta[dstPath] = oldMeta;
      await _prefs?.setString('meta_cache_v1', jsonEncode(meta));
    }
    return dstPath;
  }

  Future<bool> deleteFolderPermanently(String folderPath) async {
    await init();
    if (!await requestAllFilesAccessForVault()) return false;
    final clean = normPath(folderPath);
    bool ok = false;
    try {
      ok = await _channel.invokeMethod<bool>('deleteFolderPermanently', {'folderPath': clean}) ?? false;
    } catch (_) {
      ok = false;
    }
    if (!ok) return false;
    final prefix = '$clean/';
    final watched = getWatched().where((p) => !normPath(p).startsWith(prefix)).toList();
    await _prefs?.setStringList('watched_v1', watched);
    final posMap = getPositions();
    for (final k in posMap.keys.toList()) {
      if (normPath(k).startsWith(prefix)) await clearPosition(k);
    }
    final meta = _loadMetaCache();
    meta.removeWhere((k, _) => normPath(k).startsWith(prefix));
    await _prefs?.setString('meta_cache_v1', jsonEncode(meta));
    final privFolders = getPrivateFolders().where((x) => normPath(x).toLowerCase() != clean.toLowerCase()).toList();
    await _prefs?.setStringList('private_folders_v1', privFolders);
    return true;
  }

  Future<String?> renameFolderOnDisk(String folderPath, String rawNewName) async {
    await init();
    if (!await requestAllFilesAccessForVault()) return null;
    final cleanName = rawNewName.trim().replaceAll(RegExp(r'[\\/:*?"<>|]+'), '_');
    if (cleanName.isEmpty || cleanName == '.' || cleanName == '..') return null;
    final src = normPath(folderPath);
    final slash = src.lastIndexOf('/');
    if (slash <= 0) return null;
    final dst = '${src.substring(0, slash)}/$cleanName';
    if (dst == src || Directory(dst).existsSync()) return null;
    bool ok = false;
    try {
      ok = await _channel.invokeMethod<bool>('renameFolderOnDisk', {
            'srcPath': src,
            'dstPath': dst,
          }) ??
          false;
    } catch (_) {
      ok = false;
    }
    if (!ok) return null;
    final prefix = '$src/';
    String swap(String p) {
      final np = normPath(p);
      if (np == src) return dst;
      if (np.startsWith(prefix)) return '$dst/${np.substring(prefix.length)}';
      return p;
    }
    final watched = getWatched().map(swap).toList();
    await _prefs?.setStringList('watched_v1', watched);
    final posMap = getPositions();
    for (final entry in posMap.entries.toList()) {
      if (normPath(entry.key).startsWith(prefix)) {
        await clearPosition(entry.key);
        await savePosition(swap(entry.key), entry.value, 0);
      }
    }
    final privFolders = getPrivateFolders();
    if (privFolders.any((x) => normPath(x).toLowerCase() == src.toLowerCase())) {
      final updatedPriv = privFolders.map((x) => normPath(x).toLowerCase() == src.toLowerCase() ? dst : x).toList();
      await _prefs?.setStringList('private_folders_v1', updatedPriv);
    }
    await addCustomFolder(dst);
    return dst;
  }

  Future<String?> moveVideoToFolder(VideoFileItem item, String destFolder) async {
    await init();
    if (!await requestAllFilesAccessForVault()) return null;
    final targetFolder = normPath(destFolder);
    final folderName = targetFolder == '/storage/emulated/0'
        ? 'Internal Storage'
        : targetFolder.split('/').last;

    if (isVaultedPath(item.path)) {
      final records = _loadVaultRecords();
      final rec = records[item.path];
      if (rec != null) {
        rec['origFolder'] = targetFolder;
        rec['origFolderName'] = folderName;
        rec['origPath'] = '$targetFolder/${item.name}';
        await _saveVaultRecords(records);
      }
      await addCustomFolder(targetFolder);
      return item.path;
    }

    if (normPath(item.folder).toLowerCase() == targetFolder.toLowerCase()) {
      return item.path;
    }

    var dstPath = '$targetFolder/${item.name}';
    if (File(dstPath).existsSync()) {
      final dot = item.name.lastIndexOf('.');
      final stem = dot > 0 ? item.name.substring(0, dot) : item.name;
      final ext = dot > 0 ? item.name.substring(dot) : '';
      var i = 1;
      while (File('$targetFolder/${stem}_$i$ext').existsSync()) {
        i++;
      }
      dstPath = '$targetFolder/${stem}_$i$ext';
    }

    bool ok = false;
    try {
      ok = await _channel.invokeMethod<bool>('moveMediaToFolder', {
            'srcPath': item.path,
            'dstPath': dstPath,
          }) ??
          false;
    } catch (_) {
      ok = false;
    }
    if (!ok) return null;

    await _migratePathKeys(item.path, dstPath);
    if (getPrivateVideos().any((p) => p.toLowerCase() == item.path.toLowerCase())) {
      await setVideoPrivate(item.path, false);
      await setVideoPrivate(dstPath, true);
    }
    await addCustomFolder(targetFolder);
    return dstPath;
  }

  Future<int> migrateLegacyPrivateToOsVault(List<VideoFileItem> publicItems) async {
    await init();
    if (!await hasAllFilesAccess()) return 0;
    final privFolders = getPrivateFolders().map((e) => e.toLowerCase()).toSet();
    final privVideos = getPrivateVideos().map((e) => e.toLowerCase()).toSet();
    if (privFolders.isEmpty && privVideos.isEmpty) return 0;
    var count = 0;
    for (final item in publicItems) {
      if (privFolders.contains(item.folder.toLowerCase()) ||
          privVideos.contains(item.path.toLowerCase())) {
        if (await lockVideoToOsVault(item)) count++;
      }
    }
    return count;
  }

  List<String> getPrivateFolders() => (_prefs?.getStringList('private_folders_v1') ?? []).map(normPath).toList();
  Future<void> togglePrivateFolder(String folderPath) async {
    await init();
    final target = normPath(folderPath);
    final list = getPrivateFolders().where((x) => x.toLowerCase() != target.toLowerCase()).toList();
    if (list.length == getPrivateFolders().length) {
      list.add(target);
    }
    await _prefs?.setStringList('private_folders_v1', list);
  }

  List<String> getPrivateVideos() => (_prefs?.getStringList('private_videos_v1') ?? []).map(normPath).toList();
  Future<void> togglePrivateVideo(String videoPath) async {
    await init();
    final target = normPath(videoPath);
    final list = getPrivateVideos().where((x) => x.toLowerCase() != target.toLowerCase()).toList();
    if (list.length == getPrivateVideos().length) {
      list.add(target);
    }
    await _prefs?.setStringList('private_videos_v1', list);
  }

  Future<void> setVideoPrivate(String videoPath, bool makePrivate) async {
    await init();
    final target = normPath(videoPath);
    final list = getPrivateVideos().where((x) => x.toLowerCase() != target.toLowerCase()).toList();
    if (makePrivate) {
      list.add(target);
    }
    await _prefs?.setStringList('private_videos_v1', list);
  }

  String _hashPin(String pin) {
    var h = 0xcbf29ce484222325;
    for (final c in 'cineflow:$pin'.codeUnits) {
      h ^= c;
      h = (h * 0x100000001b3) & 0x7fffffffffffffff;
    }
    return h.toRadixString(16);
  }

  static const List<String> securityQuestions = [
    'What is your age?',
    'What is your name / nickname?',
    'What is your favourite movie?',
    'What is your birth city?',
  ];

  bool hasPrivatePin() => (_prefs?.getString('private_pin_v1') ?? '').isNotEmpty;

  Future<void> setPrivatePin(String pin) async {
    await init();
    await _prefs?.setString('private_pin_v1', _hashPin(pin));
  }

  bool verifyPrivatePin(String pin) => (_prefs?.getString('private_pin_v1') ?? '') == _hashPin(pin);

  String getSecurityQuestion() => _prefs?.getString('security_question_v1') ?? '';

  bool hasSecurityQuestion() =>
      getSecurityQuestion().isNotEmpty &&
      (_prefs?.getString('security_answer_hash_v1') ?? '').isNotEmpty;

  Future<void> setSecurityQuestion(String question, String answer) async {
    await init();
    await _prefs?.setString('security_question_v1', question.trim());
    await _prefs?.setString('security_answer_hash_v1', _hashPin(answer.trim().toLowerCase()));
  }

  bool verifySecurityAnswer(String answer) {
    final stored = _prefs?.getString('security_answer_hash_v1') ?? '';
    return stored.isNotEmpty && stored == _hashPin(answer.trim().toLowerCase());
  }

  bool get stealthPrivate => _prefs?.getBool('stealth_private_v1') ?? false;
  Future<void> setStealthPrivate(bool v) async {
    await init();
    await _prefs?.setBool('stealth_private_v1', v);
  }

  bool hasDecoyPin() => (_prefs?.getString('decoy_pin_v1') ?? '').isNotEmpty;

  Future<void> setDecoyPin(String pin) async {
    await init();
    final clean = pin.trim();
    if (clean.isEmpty) {
      await _prefs?.remove('decoy_pin_v1');
    } else {
      await _prefs?.setString('decoy_pin_v1', _hashPin(clean));
    }
  }

  bool verifyDecoyPin(String pin) {
    final stored = _prefs?.getString('decoy_pin_v1') ?? '';
    return stored.isNotEmpty && stored == _hashPin(pin);
  }

  String get laptopUpdateHost => _prefs?.getString('laptop_update_host_v1') ?? '';
  Future<void> setLaptopUpdateHost(String host) async {
    await init();
    await _prefs?.setString('laptop_update_host_v1', host.trim());
  }

  Future<bool> enterPip() async {
    try {
      return await _channel.invokeMethod<bool>('enterPip') ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> saveScreenshot(Uint8List bytes, String filename) async {
    try {
      return await _channel.invokeMethod<bool>('saveScreenshot', {
            'bytes': bytes,
            'filename': filename,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  void Function(bool isInPip)? _onPipChanged;
  void Function(String path, int sec, Uint8List bytes)? _onSeekThumb;
  bool _channelHandlerBound = false;

  void _ensureChannelHandler() {
    if (_channelHandlerBound) return;
    _channelHandlerBound = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onPipChanged') {
        _onPipChanged?.call(call.arguments == true);
      } else if (call.method == 'onSeekThumb' && call.arguments is Map) {
        final args = call.arguments as Map;
        final path = args['path'] as String?;
        final sec = (args['sec'] as num?)?.toInt();
        final bytes = args['bytes'] as Uint8List?;
        if (path != null && sec != null && bytes != null) {
          _onSeekThumb?.call(path, sec, bytes);
        }
      }
    });
  }

  Future<Uint8List?> getSeekFrame(String path, int posMs) async {
    try {
      return await _channel.invokeMethod<Uint8List>('getSeekFrame', {
        'path': path,
        'posMs': posMs,
      });
    } catch (_) {
      return null;
    }
  }

  Future<Map<int, Uint8List>> getCachedStoryboard(String path) async {
    try {
      final raw = await _channel.invokeMethod<Map>('getCachedStoryboard', {'path': path});
      if (raw == null) return {};
      final out = <int, Uint8List>{};
      raw.forEach((k, v) {
        final sec = k is int ? k : int.tryParse('$k');
        if (sec != null && v is Uint8List) out[sec] = v;
      });
      return out;
    } catch (_) {
      return {};
    }
  }

  Future<void> startSeekStoryboard(String path, int durationMs) async {
    try {
      await _channel.invokeMethod('startSeekStoryboard', {
        'path': path,
        'durationMs': durationMs,
      });
    } catch (_) {}
  }

  Future<void> stopSeekStoryboard() async {
    try {
      await _channel.invokeMethod('stopSeekStoryboard');
    } catch (_) {}
  }

  void setPipListener(void Function(bool isInPip)? onChanged) {
    _ensureChannelHandler();
    _onPipChanged = onChanged;
  }

  void setSeekThumbListener(void Function(String path, int sec, Uint8List bytes)? onThumb) {
    _ensureChannelHandler();
    _onSeekThumb = onThumb;
  }

  Map<String, int> _loadIntroMap() {
    final raw = _prefs?.getString('intro_map_v1');
    if (raw == null || raw.isEmpty) return {};
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      return map.map((k, v) => MapEntry(k, (v as num).toInt()));
    } catch (_) {
      return {};
    }
  }

  int getIntroSeconds(String path, String folder, int durationMs) {
    final map = _loadIntroMap();
    if (map.containsKey(path)) return map[path]!;
    if (map.containsKey(folder)) return map[folder]!;
    if (durationMs > 3600000) return 120; // Full movie (>60m)
    if (durationMs > 0 && durationMs < 1500000) return 45; // Short clip (<25m)
    return 75; // Standard series episode (25m-60m)
  }

  Future<void> setIntroSeconds(String key, int seconds) async {
    await init();
    final map = _loadIntroMap();
    map[key] = seconds.clamp(10, 600);
    await _prefs?.setString('intro_map_v1', jsonEncode(map));
  }
}
