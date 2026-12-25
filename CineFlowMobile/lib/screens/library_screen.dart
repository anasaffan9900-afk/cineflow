import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../models/video_item.dart';
import '../services/apk_updater.dart';
import '../services/library_service.dart';
import 'player_screen.dart';
import 'transfer_screen.dart';

class LibraryScreen extends StatefulWidget {
  const LibraryScreen({super.key});

  @override
  State<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends State<LibraryScreen> {
  final _lib = LibraryService.instance;
  final _searchController = TextEditingController();

  bool _hasPermission = false;
  bool _scanning = true;
  bool _isGrid = false;
  bool _showSearch = false;
  String _sortBy = 'name';
  String _searchQuery = '';
  int _tabIndex = 0; // 0: Folders, 1: All Videos, 2: Continue
  int _folderTapCount = 0;
  DateTime _lastFolderTap = DateTime.fromMillisecondsSinceEpoch(0);
  String? _openedFolderPath;
  String? _openedFolderName;
  String? _lastPlayedPath;
  bool _inPrivateVault = false;
  bool _decoyUnlocked = false;
  final List<DateTime> _titleTapTimes = [];

  List<VideoFileItem> _allVideos = [];
  List<VideoFileItem> _vaultVideos = [];
  Map<String, int> _positions = {};
  Set<String> _watched = {};
  final List<VideoFileItem> _thumbQueue = [];
  final Set<String> _thumbInFlight = {};
  final Set<String> _thumbAttempted = {};
  final List<VideoFileItem> _thumbDirtyBatch = [];
  int _activeThumbWorkers = 0;

  @override
  void initState() {
    super.initState();
    _boot();
  }

  Future<void> _boot() async {
    await _lib.init();
    _isGrid = _lib.isGridMode;
    _sortBy = _lib.sortBy;

    final ok = await _lib.ensureStoragePermission();
    if (!mounted) return;
    setState(() => _hasPermission = ok);

    final extUri = await _lib.getInitialExternalUri();
    if (extUri != null && extUri.isNotEmpty && mounted) {
      final path = extUri.startsWith('file://') ? Uri.parse(extUri).toFilePath() : extUri;
      final f = File(path);
      if (f.existsSync()) {
        final item = VideoFileItem(
          path: f.path,
          name: f.uri.pathSegments.last,
          folder: f.parent.path,
          folderName: f.parent.path.split('/').last,
          sizeBytes: f.lengthSync(),
          modifiedMs: f.lastModifiedSync().millisecondsSinceEpoch,
          ext: f.path.split('.').last.toUpperCase(),
        );
        _openPlayer([item], 0);
      }
    }

    if (ok) {
      await _refreshLibrary();
    } else {
      setState(() => _scanning = false);
    }
  }

  Future<void> _refreshLibrary() async {
    setState(() => _scanning = true);
    var items = await _lib.scanLocalVideos();
    final migrated = await _lib.migrateLegacyPrivateToOsVault(items);
    if (migrated > 0) {
      items = await _lib.scanLocalVideos();
    }
    final vaultItems = _lib.getVaultVideoItems();
    final pos = _lib.getPositions();
    final watched = _lib.getWatched().toSet();
    final privFolders = _lib.getPrivateFolders().map((e) => e.toLowerCase()).toSet();
    final privVideos = _lib.getPrivateVideos().map((e) => e.toLowerCase()).toSet();
    if (!mounted) return;

    setState(() {
      _allVideos = items;
      _vaultVideos = vaultItems;
      _positions = pos;
      _watched = watched;
      if (_lastPlayedPath == null && pos.isNotEmpty) {
        final firstPublic = items.where((v) => !LibraryService.isVaultedPath(v.path) && !privFolders.contains(v.folder.toLowerCase()) && !privVideos.contains(v.path.toLowerCase()) && (pos[v.path] ?? 0) > 8000).toList();
        if (firstPublic.isNotEmpty) _lastPlayedPath = firstPublic.first.path;
      }
      _scanning = false;
    });

    _thumbQueue.clear();
    _thumbAttempted.clear();
    for (final item in [...items, ...vaultItems]) {
      if (item.thumbPath.isEmpty || item.width == 0 || item.durationMs == 0) {
        _thumbQueue.add(item);
      }
    }
    _pumpThumbWorkers();
  }

  void _prioritizeThumb(VideoFileItem item) {
    if (item.thumbPath.isNotEmpty ||
        _thumbInFlight.contains(item.path) ||
        _thumbAttempted.contains(item.path)) {
      return;
    }
    _thumbQueue.removeWhere((e) => e.path == item.path);
    _thumbQueue.insert(0, item);
    scheduleMicrotask(_pumpThumbWorkers);
  }

  void _pumpThumbWorkers() {
    while (_activeThumbWorkers < 4 && _thumbQueue.isNotEmpty && mounted) {
      final item = _thumbQueue.removeAt(0);
      if ((item.thumbPath.isNotEmpty && item.width > 0 && item.durationMs > 0) ||
          _thumbInFlight.contains(item.path) ||
          _thumbAttempted.contains(item.path)) {
        continue;
      }
      _activeThumbWorkers++;
      _thumbInFlight.add(item.path);
      _thumbAttempted.add(item.path);
      _lib.extractMetaAndThumb(item, persist: false).then((_) async {
        _thumbInFlight.remove(item.path);
        _activeThumbWorkers--;
        if (item.thumbPath.isNotEmpty || item.width > 0) {
          _thumbDirtyBatch.add(item);
        }
        if (_thumbDirtyBatch.length >= 4 || (_thumbQueue.isEmpty && _activeThumbWorkers == 0)) {
          final toSave = List<VideoFileItem>.from(_thumbDirtyBatch);
          _thumbDirtyBatch.clear();
          await _lib.saveMetaBatch(toSave);
          if (mounted) setState(() {});
        } else if (item.thumbPath.isNotEmpty && mounted) {
          setState(() {});
        }
        if (mounted && _thumbQueue.isNotEmpty) {
          _pumpThumbWorkers();
        }
      });
    }
  }

  List<_FolderEntry> get _folders {
    if (_inPrivateVault && _decoyUnlocked) return [];
    final map = <String, _FolderEntry>{};
    final q = _searchQuery.trim().toLowerCase();
    final privFolders = _lib.getPrivateFolders().map((e) => e.toLowerCase()).toSet();
    final privVideos = _lib.getPrivateVideos().map((e) => e.toLowerCase()).toSet();
    final seen = <String>{};
    final epRe = RegExp(r'(S\d{1,2}E\d{1,2}|E\d{1,2})', caseSensitive: false);
    final source = _inPrivateVault ? [..._vaultVideos, ..._allVideos] : _allVideos;
    for (final v in source) {
      if (!seen.add(v.path.toLowerCase())) continue;
      final isFolderPriv = privFolders.contains(v.folder.toLowerCase());
      if (_inPrivateVault) {
        if (!isFolderPriv) continue;
      } else {
        if (LibraryService.isVaultedPath(v.path) || isFolderPriv || privVideos.contains(v.path.toLowerCase())) continue;
      }
      if (q.isNotEmpty && !v.folderName.toLowerCase().contains(q) && !v.name.toLowerCase().contains(q)) {
        continue;
      }
      final posMs = _positions[v.path] ?? 0;
      final isNew = posMs <= 8000 && !_watched.contains(v.path);
      final isDone = _watched.contains(v.path) || (v.durationMs > 60000 && posMs >= v.durationMs * 0.88);
      final cur = map[v.folder];
      if (cur == null) {
        var nextLabel = '';
        if (!isDone) {
          final m = epRe.firstMatch(v.name);
          nextLabel = m != null ? m.group(1)!.toUpperCase() : v.displayName;
        }
        map[v.folder] = _FolderEntry(
          path: v.folder,
          name: v.folderName,
          count: 1,
          newCount: isNew ? 1 : 0,
          watchedCount: isDone ? 1 : 0,
          nextUp: nextLabel,
        );
      } else {
        cur.count++;
        if (isNew) cur.newCount++;
        if (isDone) {
          cur.watchedCount++;
        } else if (cur.nextUp.isEmpty) {
          final m = epRe.firstMatch(v.name);
          cur.nextUp = m != null ? m.group(1)!.toUpperCase() : v.displayName;
        }
      }
    }
    if (!_inPrivateVault) {
      for (final cf in _lib.getCustomFolders()) {
        final normCf = LibraryService.normPath(cf);
        if (privFolders.contains(normCf.toLowerCase())) continue;
        if (!Directory(normCf).existsSync()) continue;
        if (map.containsKey(normCf)) continue;
        final fname = normCf == '/storage/emulated/0' ? 'Internal Storage' : normCf.split('/').last;
        if (q.isNotEmpty && !fname.toLowerCase().contains(q)) continue;
        map[normCf] = _FolderEntry(
          path: normCf,
          name: fname,
          count: 0,
          newCount: 0,
        );
      }
    }
    final list = map.values.toList();
    list.sort((a, b) => naturalCompare(a.name, b.name));
    return list;
  }

  List<VideoFileItem> get _visibleVideos {
    if (_inPrivateVault && _decoyUnlocked) return [];
    final q = _searchQuery.trim().toLowerCase();
    final privFolders = _lib.getPrivateFolders().map((e) => e.toLowerCase()).toSet();
    final privVideos = _lib.getPrivateVideos().map((e) => e.toLowerCase()).toSet();
    final seen = <String>{};
    final source = _inPrivateVault ? [..._vaultVideos, ..._allVideos] : _allVideos;
    final out = source.where((v) {
      final pLow = v.path.toLowerCase();
      if (!seen.add(pLow)) return false;
      final isVaulted = LibraryService.isVaultedPath(v.path);
      final isFolderPriv = privFolders.contains(v.folder.toLowerCase());
      final isLockedItem = isVaulted || isFolderPriv || privVideos.contains(pLow);
      if (_inPrivateVault) {
        if (_openedFolderPath != null) {
          if (v.folder != _openedFolderPath || !isLockedItem) return false;
        } else {
          if (!isLockedItem) return false;
          if (isFolderPriv && !privVideos.contains(pLow)) return false;
        }
      } else {
        if (isLockedItem) return false;
        if (_openedFolderPath != null) {
          if (v.folder != _openedFolderPath) return false;
        } else if (_tabIndex == 2 && (_positions[v.path] ?? 0) <= 8000) {
          return false;
        }
      }
      if (q.isNotEmpty) {
        final hay = '${v.name} ${v.folderName}'.toLowerCase();
        if (!hay.contains(q)) return false;
      }
      return true;
    }).toList();

    if (_sortBy == 'newest') {
      out.sort((a, b) => b.modifiedMs.compareTo(a.modifiedMs));
    } else if (_sortBy == 'size') {
      out.sort((a, b) => b.sizeBytes.compareTo(a.sizeBytes));
    } else {
      out.sort((a, b) => naturalCompare(a.name, b.name));
    }
    return out;
  }

  Future<void> _openPlayer(List<VideoFileItem> queue, int idx) async {
    if (queue.isEmpty) return;
    _lastPlayedPath = queue[idx].path;
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PlayerScreen(queue: queue, initialIndex: idx),
      ),
    );
    if (!mounted) return;
    setState(() {
      _positions = _lib.getPositions();
      _watched = _lib.getWatched().toSet();
    });
  }

  void _resumeLastPlayed() {
    final privFolders = _lib.getPrivateFolders().map((e) => e.toLowerCase()).toSet();
    final privVideos = _lib.getPrivateVideos().map((e) => e.toLowerCase()).toSet();
    final allowedVideos = _inPrivateVault
        ? [
            ..._vaultVideos,
            ..._allVideos.where((v) =>
                privFolders.contains(v.folder.toLowerCase()) ||
                privVideos.contains(v.path.toLowerCase())),
          ]
        : _allVideos
            .where((v) =>
                !LibraryService.isVaultedPath(v.path) &&
                !privFolders.contains(v.folder.toLowerCase()) &&
                !privVideos.contains(v.path.toLowerCase()))
            .toList();

    if (allowedVideos.isEmpty) {
      _pickAnyFile();
      return;
    }
    if (_lastPlayedPath != null) {
      final target = allowedVideos.where((v) => v.path == _lastPlayedPath).toList();
      if (target.isNotEmpty) {
        final folderQueue = allowedVideos.where((v) => v.folder == target.first.folder).toList()
          ..sort((a, b) => naturalCompare(a.name, b.name));
        final idx = folderQueue.indexWhere((v) => v.path == target.first.path);
        _openPlayer(folderQueue, idx >= 0 ? idx : 0);
        return;
      }
    }
    final list = _visibleVideos.isNotEmpty ? _visibleVideos : allowedVideos;
    _openPlayer(list, 0);
  }

  Future<void> _showLaptopUpdateDialog() async {
    final ipCtrl = TextEditingController(text: _lib.laptopUpdateHost);
    var statusText = 'Searching Laptop on same Wi-Fi / Hotspot...';
    var startedProbe = false;
    var downloading = false;
    var progress = 0.0;
    UpdateManifest? foundManifest;

    await showDialog<void>(
      context: context,
      barrierDismissible: !downloading,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) {
          if (!startedProbe) {
            startedProbe = true;
            Future.microtask(() async {
              final hit = await ApkUpdater.autoDiscoverLaptop(savedHost: _lib.laptopUpdateHost);
              if (!ctx.mounted) return;
              setDlg(() {
                foundManifest = hit;
                if (hit != null) {
                  ipCtrl.text = hit.host;
                  _lib.setLaptopUpdateHost(hit.host);
                  final mb = (hit.sizeBytes / (1024 * 1024)).toStringAsFixed(1);
                  statusText = 'Laptop found (${hit.host}) • ${hit.versionLabel} ($mb MB)';
                } else {
                  statusText = 'Laptop auto-detect nahi hua. CineFlow 60 (ya push_update.ps1) on karke IP daalein.';
                }
              });
            });
          }

          return AlertDialog(
            backgroundColor: const Color(0xFF151921),
            title: const Text('Update CineFlow In-Place ⚡', style: TextStyle(color: Colors.white, fontSize: 17)),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(statusText, style: const TextStyle(color: Colors.white70, fontSize: 13)),
                const SizedBox(height: 12),
                TextField(
                  controller: ipCtrl,
                  enabled: !downloading,
                  style: const TextStyle(color: Colors.white),
                  decoration: const InputDecoration(
                    labelText: 'Laptop Wi-Fi IP (e.g. 192.168.1.5)',
                    labelStyle: TextStyle(color: Colors.white54),
                    enabledBorder: OutlineInputBorder(borderSide: BorderSide(color: Colors.white24)),
                    focusedBorder: OutlineInputBorder(borderSide: BorderSide(color: Color(0xFF2196F3))),
                  ),
                ),
                if (downloading) ...[
                  const SizedBox(height: 14),
                  LinearProgressIndicator(
                    value: progress > 0 ? progress : null,
                    color: const Color(0xFF34D399),
                    backgroundColor: Colors.white12,
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Downloading... ${(progress * 100).round()}%',
                    style: const TextStyle(color: Color(0xFF34D399), fontSize: 12),
                  ),
                ],
              ],
            ),
            actions: [
              if (!downloading)
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('Close', style: TextStyle(color: Colors.white54)),
                ),
              if (!downloading)
                ElevatedButton(
                  style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF2196F3), foregroundColor: Colors.white),
                  onPressed: () async {
                    final manualIp = ipCtrl.text.trim();
                    UpdateManifest? target = foundManifest;
                    if (manualIp.isNotEmpty && (target == null || target.host != manualIp)) {
                      setDlg(() {
                        statusText = 'Connecting to $manualIp...';
                      });
                      target = await ApkUpdater.probeHost(manualIp);
                      if (target == null) {
                        if (ctx.mounted) setDlg(() => statusText = 'Connection failed ($manualIp:8765)');
                        return;
                      }
                      await _lib.setLaptopUpdateHost(manualIp);
                    }
                    if (target == null) return;

                    setDlg(() {
                      downloading = true;
                      progress = 0.0;
                    });
                    try {
                      final res = await ApkUpdater.downloadAndInstall(target, (rx, total) {
                        if (!ctx.mounted) return;
                        setDlg(() {
                          progress = total > 0 ? (rx / total).clamp(0.0, 1.0) : 0.0;
                        });
                      });
                      if (!ctx.mounted) return;
                      if (res == 'permission_needed') {
                        setDlg(() {
                          downloading = false;
                          statusText = 'Settings me "Allow from this source" ON karke dobara Install dabayein.';
                        });
                      } else if (res == 'ok') {
                        Navigator.pop(ctx);
                      } else {
                        setDlg(() {
                          downloading = false;
                          statusText = 'Install error: $res';
                        });
                      }
                    } catch (e) {
                      if (ctx.mounted) {
                        setDlg(() {
                          downloading = false;
                          statusText = 'Update error: $e';
                        });
                      }
                    }
                  },
                  child: Text(foundManifest == null ? 'Connect & Update' : 'Install Update'),
                ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _pickAnyFile() async {
    final res = await FilePicker.pickFiles(type: FileType.video);
    final p = res.isNotEmpty ? res.first.path : null;
    if (p == null) return;
    final f = File(p);
    final item = VideoFileItem(
      path: p,
      name: p.split('/').last,
      folder: f.parent.path,
      folderName: f.parent.path.split('/').last,
      sizeBytes: f.existsSync() ? f.lengthSync() : 0,
      modifiedMs: DateTime.now().millisecondsSinceEpoch,
      ext: p.split('.').last.toUpperCase(),
    );
    _openPlayer([item], 0);
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final inFolder = _openedFolderPath != null;
    final showingFoldersList = !inFolder && _tabIndex == 0;
    final folders = _folders;
    final videos = _visibleVideos;

    return PopScope(
      canPop: !inFolder && !_showSearch && !_inPrivateVault,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          if (_showSearch) {
            setState(() {
              _showSearch = false;
              _searchQuery = '';
              _searchController.clear();
            });
          } else if (inFolder) {
            setState(() {
              _openedFolderPath = null;
              _openedFolderName = null;
            });
          } else if (_inPrivateVault) {
            setState(() {
              _inPrivateVault = false;
              _decoyUnlocked = false;
            });
          }
        }
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        appBar: _tabIndex == 3
            ? null
            : AppBar(
          backgroundColor: Colors.black,
          elevation: 0,
          leading: inFolder
              ? IconButton(
                  icon: const Icon(Icons.arrow_back_rounded, color: Colors.white),
                  onPressed: () => setState(() {
                    _openedFolderPath = null;
                    _openedFolderName = null;
                  }),
                )
              : (_inPrivateVault
                  ? IconButton(
                      icon: const Icon(Icons.arrow_back_rounded, color: Colors.white),
                      onPressed: () => setState(() {
                        _inPrivateVault = false;
                        _decoyUnlocked = false;
                      }),
                    )
                  : null),
          title: _showSearch
              ? TextField(
                  controller: _searchController,
                  autofocus: true,
                  onChanged: (v) => setState(() => _searchQuery = v),
                  style: const TextStyle(color: Colors.white, fontSize: 16),
                  decoration: const InputDecoration(
                    hintText: 'Search movies or folders...',
                    hintStyle: TextStyle(color: Colors.white38),
                    border: InputBorder.none,
                  ),
                )
              : GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _onTitleTap,
                  child: Text(
                    inFolder
                        ? (_openedFolderName ?? 'Folder')
                        : (_inPrivateVault
                            ? 'Private Vault'
                            : (_tabIndex == 0
                                ? 'Folders'
                                : (_tabIndex == 1 ? 'All Videos' : 'Continue Watching'))),
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 22,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
          actions: [
            IconButton(
              tooltip: 'Search',
              icon: Icon(
                _showSearch ? Icons.close_rounded : Icons.search_rounded,
                color: Colors.white,
                size: 25,
              ),
              onPressed: () {
                setState(() {
                  _showSearch = !_showSearch;
                  if (!_showSearch) {
                    _searchQuery = '';
                    _searchController.clear();
                  }
                });
              },
            ),
            if (!showingFoldersList)
              IconButton(
                tooltip: _isGrid ? 'List View' : 'Grid View',
                icon: Icon(
                  _isGrid ? Icons.view_list_outlined : Icons.grid_view_outlined,
                  color: Colors.white,
                  size: 24,
                ),
                onPressed: () {
                  setState(() => _isGrid = !_isGrid);
                  _lib.setGridMode(_isGrid);
                },
              ),
            PopupMenuButton<String>(
              icon: const Icon(Icons.more_vert_rounded, color: Colors.white),
              color: const Color(0xFF141821),
              onSelected: (v) {
                if (v == 'new_folder') {
                  _promptCreateNewFolder(defaultParent: _openedFolderPath);
                } else if (v == 'refresh') {
                  _refreshLibrary();
                } else if (v == 'settings') {
                  _showSettingsSheet();
                }
              },
              itemBuilder: (_) => const [
                PopupMenuItem(
                  value: 'new_folder',
                  child: Row(
                    children: [
                      Icon(Icons.create_new_folder_rounded, color: Color(0xFFFBBF24), size: 20),
                      SizedBox(width: 12),
                      Text('Create New Folder', style: TextStyle(color: Colors.white)),
                    ],
                  ),
                ),
                PopupMenuItem(
                  value: 'refresh',
                  child: Row(
                    children: [
                      Icon(Icons.refresh_rounded, color: Color(0xFF34D399), size: 20),
                      SizedBox(width: 12),
                      Text('Refresh Library', style: TextStyle(color: Colors.white)),
                    ],
                  ),
                ),
                PopupMenuDivider(),
                PopupMenuItem(
                  value: 'settings',
                  child: Row(
                    children: [
                      Icon(Icons.settings_rounded, color: Color(0xFF38BDF8), size: 20),
                      SizedBox(width: 12),
                      Text('Settings', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
                    ],
                  ),
                ),
              ],
            ),
          ],
        ),
        floatingActionButton: _tabIndex != 3 && _hasPermission && _allVideos.isNotEmpty
            ? FloatingActionButton(
                backgroundColor: const Color(0x552196F3),
                foregroundColor: Colors.white,
                elevation: 0,
                shape: CircleBorder(
                  side: BorderSide(
                    color: Colors.white.withValues(alpha: 0.45),
                    width: 1.2,
                  ),
                ),
                onPressed: _resumeLastPlayed,
                child: const Icon(Icons.play_arrow_rounded, size: 34),
              )
            : null,
        bottomNavigationBar: inFolder
            ? null
            : BottomNavigationBar(
                backgroundColor: const Color(0xFF0A0D12),
                selectedItemColor: const Color(0xFF2196F3),
                unselectedItemColor: Colors.white54,
                currentIndex: _tabIndex,
                onTap: (i) {
                  if (i == 0) {
                    final now = DateTime.now();
                    if (now.difference(_lastFolderTap).inMilliseconds <= 750) {
                      _folderTapCount += 1;
                    } else {
                      _folderTapCount = 1;
                    }
                    _lastFolderTap = now;
                    if (_folderTapCount >= 3) {
                      _folderTapCount = 0;
                      _togglePrivateVault();
                      return;
                    }
                  } else {
                    _folderTapCount = 0;
                  }
                  setState(() {
                    _tabIndex = i;
                    _inPrivateVault = false;
                    _decoyUnlocked = false;
                    _openedFolderPath = null;
                    _openedFolderName = null;
                  });
                },
                type: BottomNavigationBarType.fixed,
                items: const [
                  BottomNavigationBarItem(icon: Icon(Icons.folder_rounded), label: 'Folders'),
                  BottomNavigationBarItem(icon: Icon(Icons.movie_creation_outlined), label: 'Videos'),
                  BottomNavigationBarItem(icon: Icon(Icons.history_rounded), label: 'Resume'),
                  BottomNavigationBarItem(icon: Icon(Icons.swap_horiz_rounded), label: 'Transfer'),
                ],
              ),
        body: _tabIndex == 3
            ? TransferHubScreen(
                allVideos: _allVideos,
                onCompletedAndRefresh: () {
                  setState(() => _tabIndex = 0);
                  _refreshLibrary();
                },
              )
            : (!_hasPermission
            ? _buildPermissionPrompt()
            : Column(
                children: [
                  if (showingFoldersList && !_showSearch) _buildQuickActionRow(),
                  if (_scanning)
                    const LinearProgressIndicator(
                      minHeight: 2,
                      color: Color(0xFF2196F3),
                      backgroundColor: Colors.black,
                    ),
                  Expanded(
                    child: _inPrivateVault && !inFolder
                        ? _buildPrivateVaultView(folders, videos)
                        : (showingFoldersList ? _buildFoldersList(folders) : _buildVideosView(videos)),
                  ),
                ],
              )),
      ),
    );
  }

  Widget _buildPermissionPrompt() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.folder_copy_rounded, color: Color(0xFF2196F3), size: 58),
            const SizedBox(height: 14),
            const Text(
              'Phone ke saare movie folders dikhane ke liye storage permission allow karein.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white70, fontSize: 15),
            ),
            const SizedBox(height: 18),
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF2196F3),
                foregroundColor: Colors.white,
              ),
              onPressed: () async {
                final ok = await _lib.ensureStoragePermission();
                if (!ok) await _lib.requestAllFilesAccess();
                await _boot();
              },
              icon: const Icon(Icons.check_rounded),
              label: const Text('Allow Video Access', style: TextStyle(fontWeight: FontWeight.bold)),
            ),
            const SizedBox(height: 10),
            TextButton(
              onPressed: _pickAnyFile,
              child: const Text('Or Browse Single File', style: TextStyle(color: Color(0xFF38BDF8))),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildQuickActionRow() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceAround,
        children: [
          _quickTool(Icons.folder_open_rounded, const Color(0xFF38BDF8), 'Browse', _pickAnyFile),
          _quickTool(Icons.history_rounded, const Color(0xFF34D399), 'Resume', () {
            setState(() {
              _inPrivateVault = false;
              _decoyUnlocked = false;
              _openedFolderPath = null;
              _openedFolderName = null;
              _tabIndex = 2;
            });
          }),
          _quickTool(Icons.movie_filter_rounded, const Color(0xFFA78BFA), 'All', () {
            setState(() {
              _inPrivateVault = false;
              _decoyUnlocked = false;
              _openedFolderPath = null;
              _openedFolderName = null;
              _tabIndex = 1;
            });
          }),
          if (_inPrivateVault)
            _quickTool(
              Icons.lock_open_rounded,
              const Color(0xFFFF3B5C),
              'Exit Lock',
              _togglePrivateVault,
            ),
          _quickTool(Icons.settings_rounded, const Color(0xFF38BDF8), 'Settings', _showSettingsSheet),
          _quickTool(Icons.refresh_rounded, const Color(0xFFFBBF24), 'Scan', _refreshLibrary),
        ],
      ),
    );
  }

  Widget _quickTool(IconData icon, Color tint, String label, VoidCallback onTap) {
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: const Color(0xFF151921),
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white10),
              ),
              child: Icon(icon, color: tint, size: 22),
            ),
            const SizedBox(height: 5),
            Text(label, style: const TextStyle(color: Colors.white70, fontSize: 11)),
          ],
        ),
      ),
    );
  }

  Widget _buildFoldersList(List<_FolderEntry> folders) {
    if (folders.isEmpty) {
      return Center(
        child: Text(
          _scanning ? 'Scanning folders...' : 'No video folders found',
          style: const TextStyle(color: Colors.white54),
        ),
      );
    }

    final activeFolder = _lastPlayedPath == null ? null : File(_lastPlayedPath!).parent.path;
    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 84),
      itemCount: folders.length,
      itemBuilder: (_, idx) {
        final f = folders[idx];
        final isActive = activeFolder == f.path;
        return InkWell(
          onTap: () => setState(() {
            _openedFolderPath = f.path;
            _openedFolderName = f.name;
          }),
          onLongPress: () => _showFolderActions(f),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Row(
              children: [
                Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Container(
                      width: 66,
                      height: 48,
                      decoration: BoxDecoration(
                        color: const Color(0xFF3E434B),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: const Icon(Icons.folder_rounded, color: Color(0xFF565D67), size: 34),
                    ),
                    if (f.newCount > 0)
                      Positioned(
                        right: -5,
                        top: -5,
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          decoration: const BoxDecoration(
                            color: Color(0xFFFF3B5C),
                            shape: BoxShape.circle,
                          ),
                          child: Text(
                            '${f.newCount}',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 11,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        f.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: isActive ? const Color(0xFF3B9BFF) : Colors.white,
                          fontSize: 17,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        f.count > 1 && f.watchedCount > 0
                            ? '${f.count} videos • ${f.watchedCount}/${f.count} Watched${f.nextUp.isNotEmpty ? " • Next: ${f.nextUp}" : ""}'
                            : '${f.count} ${f.count == 1 ? "video" : "videos"}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Colors.white54, fontSize: 13),
                      ),
                      if (f.count > 1 && f.watchedCount > 0) ...[
                        const SizedBox(height: 5),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(3),
                          child: LinearProgressIndicator(
                            value: (f.watchedCount / f.count).clamp(0.04, 1.0),
                            minHeight: 3,
                            backgroundColor: Colors.white12,
                            color: const Color(0xFF2196F3),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                IconButton(
                  tooltip: 'Folder Options',
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.more_vert_rounded, color: Colors.white54, size: 20),
                  onPressed: () => _showFolderActions(f),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildVideosView(List<VideoFileItem> videos) {
    if (videos.isEmpty) {
      return Center(
        child: Text(
          _scanning ? 'Scanning movies...' : 'No videos found',
          style: const TextStyle(color: Colors.white54),
        ),
      );
    }

    if (_isGrid) {
      return GridView.builder(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 84),
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 2,
          childAspectRatio: 0.94,
          crossAxisSpacing: 10,
          mainAxisSpacing: 12,
        ),
        itemCount: videos.length,
        itemBuilder: (_, idx) => _buildGridCard(videos, idx),
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 84),
      itemCount: videos.length,
      itemBuilder: (_, idx) => _buildMxListRow(videos, idx),
    );
  }

  Widget _buildMxListRow(List<VideoFileItem> queue, int idx) {
    final item = queue[idx];
    final posMs = _positions[item.path] ?? 0;
    final durMs = item.durationMs;
    final watched = _watched.contains(item.path);
    final isCurrent = _lastPlayedPath == item.path;
    final res = item.resolutionTag.isNotEmpty ? item.resolutionTag : item.ext;
    final progress = (durMs > 0 && posMs > 8000) ? (posMs / durMs).clamp(0.03, 1.0) : 0.0;

    return InkWell(
      onTap: () => _openPlayer(queue, idx),
      onLongPress: () => _showItemActions(queue, idx),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 6, 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 122,
              height: 70,
              child: _buildThumb(item, posMs, watched, progress),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item.displayName,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: isCurrent ? const Color(0xFF3B9BFF) : Colors.white,
                      fontSize: 15,
                      height: 1.25,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      if (res.isNotEmpty) _tagBadge(res, const Color(0xFF10B981)),
                      const SizedBox(width: 6),
                      _tagBadge(item.ext, const Color(0xFF0EA5E9)),
                      const SizedBox(width: 6),
                      Text(
                        item.sizeLabel,
                        style: const TextStyle(color: Colors.white54, fontSize: 11.5),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            IconButton(
              icon: const Icon(Icons.more_vert_rounded, color: Colors.white54, size: 20),
              onPressed: () => _showItemActions(queue, idx),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildGridCard(List<VideoFileItem> queue, int idx) {
    final item = queue[idx];
    final posMs = _positions[item.path] ?? 0;
    final durMs = item.durationMs;
    final watched = _watched.contains(item.path);
    final isCurrent = _lastPlayedPath == item.path;
    final res = item.resolutionTag.isNotEmpty ? item.resolutionTag : item.ext;
    final progress = (durMs > 0 && posMs > 8000) ? (posMs / durMs).clamp(0.03, 1.0) : 0.0;

    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () => _openPlayer(queue, idx),
      onLongPress: () => _showItemActions(queue, idx),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(child: _buildThumb(item, posMs, watched, progress)),
          const SizedBox(height: 6),
          Text(
            item.displayName,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: isCurrent ? const Color(0xFF3B9BFF) : Colors.white,
              fontSize: 13,
              fontWeight: FontWeight.w500,
            ),
          ),
          const SizedBox(height: 2),
          Row(
            children: [
              Expanded(
                child: Text(
                  '$res • ${item.sizeLabel}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white54, fontSize: 11),
                ),
              ),
              InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () => _showItemActions(queue, idx),
                child: const Padding(
                  padding: EdgeInsets.all(2),
                  child: Icon(Icons.more_vert_rounded, color: Colors.white60, size: 18),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildThumb(VideoFileItem item, int posMs, bool watched, double progress) {
    final durStr = formatDurationMs(item.durationMs);
    if (item.thumbPath.isEmpty) {
      _prioritizeThumb(item);
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: Stack(
        fit: StackFit.expand,
        children: [
          Container(color: const Color(0xFF1A1D24)),
          if (item.thumbPath.isNotEmpty && File(item.thumbPath).existsSync())
            Image.file(
              File(item.thumbPath),
              fit: BoxFit.cover,
              alignment: const Alignment(0, -0.2),
              filterQuality: FilterQuality.medium,
            )
          else
            const Center(child: Icon(Icons.play_arrow_rounded, color: Colors.white24, size: 34)),
          if (posMs <= 8000 && !watched)
            Positioned(
              left: 5,
              top: 5,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: const Color(0xFFFF3B5C),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: const Text(
                  'NEW',
                  style: TextStyle(color: Colors.white, fontSize: 9.5, fontWeight: FontWeight.bold),
                ),
              ),
            ),
          if (durStr.isNotEmpty)
            Positioned(
              right: 5,
              bottom: progress > 0 ? 7 : 5,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.78),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  durStr,
                  style: const TextStyle(color: Colors.white, fontSize: 10.5, fontWeight: FontWeight.w600),
                ),
              ),
            ),
          if (progress > 0)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: LinearProgressIndicator(
                value: progress,
                minHeight: 3,
                backgroundColor: Colors.black54,
                color: const Color(0xFF2196F3),
              ),
            ),
        ],
      ),
    );
  }

  Widget _tagBadge(String text, Color bg) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(3)),
      child: Text(
        text,
        style: const TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.bold),
      ),
    );
  }

  void _showItemActions(List<VideoFileItem> queue, int idx) {
    final item = queue[idx];
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF141821),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (_) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.play_arrow_rounded, color: Color(0xFF2196F3)),
                title: const Text('Play / Resume', style: TextStyle(color: Colors.white)),
                onTap: () {
                  Navigator.pop(context);
                  _openPlayer(queue, idx);
                },
              ),
              ListTile(
                leading: const Icon(Icons.drive_file_move_rounded, color: Color(0xFF38BDF8)),
                title: const Text('Move to Another Folder', style: TextStyle(color: Colors.white)),
                onTap: () {
                  Navigator.pop(context);
                  _showMoveMovieSheet(item);
                },
              ),
              ListTile(
                leading: const Icon(Icons.delete_forever_rounded, color: Color(0xFFFF3B5C)),
                title: const Text(
                  'Delete Permanently from Device',
                  style: TextStyle(color: Color(0xFFFF3B5C), fontWeight: FontWeight.bold),
                ),
                onTap: () {
                  Navigator.pop(context);
                  _confirmDeleteVideo(item);
                },
              ),
              const Divider(color: Colors.white12, height: 1),
              ListTile(
                leading: const Icon(Icons.replay_rounded, color: Colors.white70),
                title: const Text('Play from Beginning', style: TextStyle(color: Colors.white)),
                onTap: () async {
                Navigator.pop(context);
                await _lib.clearPosition(item.path);
                _openPlayer(queue, idx);
              },
            ),
            if (_inPrivateVault)
              ListTile(
                leading: const Icon(Icons.lock_open_rounded, color: Color(0xFFFF3B5C)),
                title: const Text('Unlock & Restore from Private', style: TextStyle(color: Colors.white)),
                onTap: () async {
                Navigator.pop(context);
                final currentlyLocked = LibraryService.isVaultedPath(item.path) ||
                    _lib.getPrivateVideos().contains(item.path);
                final authorized = (currentlyLocked || !_lib.hasPrivatePin())
                    ? await _verifyOrSetupPin(currentlyLocked ? 'Confirm Private PIN' : 'Set 4-Digit Private PIN')
                    : true;
                if (!authorized) return;

                if (!await _lib.requestAllFilesAccessForVault()) {
                  if (mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('Device-wide hide ke liye "All files access" permission allow karein')),
                    );
                  }
                  return;
                }

                bool ok;
                if (currentlyLocked) {
                  ok = LibraryService.isVaultedPath(item.path)
                      ? await _lib.unlockVideoFromOsVault(item.path)
                      : true;
                  await _lib.setVideoPrivate(item.path, false);
                } else {
                  ok = await _lib.lockVideoToOsVault(item);
                  if (ok && _lastPlayedPath == item.path) {
                    _lastPlayedPath = null;
                  }
                }
                await _refreshLibrary();
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        currentlyLocked
                            ? (ok
                                ? 'Unlocked & restored — ab har player me show hoga'
                                : 'Restore fail hua — storage check karein')
                            : (ok
                                ? 'Private Vault me hide ho gaya 🔒 (MX/VLC/Gallery se bhi hidden)'
                                : 'Hide fail hua — "All files access" permission check karein'),
                      ),
                    ),
                  );
                }
              },
            ),
            ListTile(
              leading: const Icon(Icons.done_all_rounded, color: Colors.white70),
              title: Text(
                _watched.contains(item.path) ? 'Mark as New' : 'Mark as Watched',
                style: const TextStyle(color: Colors.white),
              ),
              onTap: () async {
                Navigator.pop(context);
                await _lib.toggleWatched(item.path);
                setState(() {
                  _positions = _lib.getPositions();
                  _watched = _lib.getWatched().toSet();
                });
              },
            ),
            if ((_positions[item.path] ?? 0) > 0 || _tabIndex == 2)
              ListTile(
                leading: const Icon(Icons.history_toggle_off_rounded, color: Color(0xFFFBBF24)),
                title: const Text('Remove from Resume History', style: TextStyle(color: Color(0xFFFBBF24))),
                onTap: () async {
                  Navigator.pop(context);
                  await _lib.clearPosition(item.path);
                  if (_lastPlayedPath == item.path) _lastPlayedPath = null;
                  if (mounted) {
                    setState(() => _positions = _lib.getPositions());
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('Resume history se remove ho gaya')),
                    );
                  }
                },
              ),
            if (_tabIndex == 2 && _positions.isNotEmpty)
              ListTile(
                leading: const Icon(Icons.cleaning_services_rounded, color: Color(0xFFFF3B5C)),
                title: const Text('Clear All Resume History', style: TextStyle(color: Color(0xFFFF3B5C))),
                onTap: () {
                  Navigator.pop(context);
                  _confirmClearAllResumeHistory();
                },
              ),
            const Divider(color: Colors.white12, height: 1),
            ListTile(
              leading: const Icon(Icons.edit_rounded, color: Color(0xFF60A5FA)),
              title: const Text('Rename File', style: TextStyle(color: Colors.white)),
              onTap: () {
                Navigator.pop(context);
                _promptRenameVideo(item);
              },
            ),
            ListTile(
              leading: const Icon(Icons.info_outline_rounded, color: Colors.white70),
              title: const Text('Properties', style: TextStyle(color: Colors.white)),
              onTap: () {
                Navigator.pop(context);
                _showVideoPropertiesDialog(item);
              },
            ),
          ],
        ),
      ),
      ),
    );
  }

  void _showFolderActions(_FolderEntry f) {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF141821),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
      builder: (_) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
              child: Text(
                f.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 15),
              ),
            ),
            const Divider(color: Colors.white12, height: 1),
            ListTile(
              leading: const Icon(Icons.folder_open_rounded, color: Color(0xFF38BDF8)),
              title: const Text('Open Folder', style: TextStyle(color: Colors.white)),
              onTap: () {
                Navigator.pop(context);
                setState(() {
                  _openedFolderPath = f.path;
                  _openedFolderName = f.name;
                });
              },
            ),
            if (_inPrivateVault)
              ListTile(
                leading: const Icon(Icons.lock_open_rounded, color: Color(0xFFFBBF24)),
                title: const Text('Unlock from Private', style: TextStyle(color: Colors.white)),
                onTap: () {
                  Navigator.pop(context);
                  _confirmFolderPrivacyToggle(f);
                },
              ),
            ListTile(
              leading: const Icon(Icons.create_new_folder_rounded, color: Color(0xFFFBBF24)),
              title: const Text('Create New Folder Inside', style: TextStyle(color: Colors.white)),
              onTap: () {
                Navigator.pop(context);
                _promptCreateNewFolder(defaultParent: f.path);
              },
            ),
            ListTile(
              leading: const Icon(Icons.edit_rounded, color: Color(0xFF60A5FA)),
              title: const Text('Rename Folder', style: TextStyle(color: Colors.white)),
              onTap: () {
                Navigator.pop(context);
                _promptRenameFolder(f);
              },
            ),
            ListTile(
              leading: const Icon(Icons.info_outline_rounded, color: Colors.white70),
              title: const Text('Properties', style: TextStyle(color: Colors.white)),
              onTap: () {
                Navigator.pop(context);
                showDialog(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    backgroundColor: const Color(0xFF141821),
                    title: const Text('Folder Properties', style: TextStyle(color: Colors.white)),
                    content: Text(
                      'Folder: ${f.name}\nPath: ${f.path}\nVideos: ${f.count}\nWatched: ${f.watchedCount}',
                      style: const TextStyle(color: Colors.white70, height: 1.45),
                    ),
                    actions: [
                      TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close')),
                    ],
                  ),
                );
              },
            ),
            ListTile(
              leading: const Icon(Icons.delete_forever_rounded, color: Color(0xFFFF3B5C)),
              title: const Text('Delete Folder Permanently', style: TextStyle(color: Color(0xFFFF3B5C), fontWeight: FontWeight.w600)),
              onTap: () {
                Navigator.pop(context);
                _confirmDeleteFolder(f);
              },
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _promptRenameVideo(VideoFileItem item) async {
    final dot = item.name.lastIndexOf('.');
    final stem = dot > 0 ? item.name.substring(0, dot) : item.name;
    final ctrl = TextEditingController(text: stem);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF141821),
        title: const Text('Rename File', style: TextStyle(color: Colors.white)),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          style: const TextStyle(color: Colors.white),
          decoration: const InputDecoration(hintText: 'New file name', hintStyle: TextStyle(color: Colors.white38)),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Rename')),
        ],
      ),
    );
    if (ok != true || ctrl.text.trim().isEmpty) return;
    final res = await _lib.renameVideoFile(item, ctrl.text);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(res != null ? 'Renamed successfully' : 'Rename fail hua — name already exists ya permission check karein')),
    );
    if (res != null) _refreshLibrary();
  }

  Future<void> _promptRenameFolder(_FolderEntry f) async {
    final ctrl = TextEditingController(text: f.name);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF141821),
        title: const Text('Rename Folder', style: TextStyle(color: Colors.white)),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          style: const TextStyle(color: Colors.white),
          decoration: const InputDecoration(hintText: 'New folder name', hintStyle: TextStyle(color: Colors.white38)),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Rename')),
        ],
      ),
    );
    if (ok != true || ctrl.text.trim().isEmpty) return;
    final res = await _lib.renameFolderOnDisk(f.path, ctrl.text);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(res != null ? 'Folder renamed successfully' : 'Folder rename fail hua')),
    );
    if (res != null) _refreshLibrary();
  }

  Future<void> _confirmDeleteFolder(_FolderEntry f) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF141821),
        title: const Text('Delete Folder Permanently?', style: TextStyle(color: Color(0xFFFF3B5C))),
        content: Text(
          'Folder: "${f.name}" (${f.count} videos)\n\nYeh folder aur iske andar ki SAARI files pure mobile device se permanently delete ho jayengi!',
          style: const TextStyle(color: Colors.white70),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFFFF3B5C)),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final deleted = await _lib.deleteFolderPermanently(f.path);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(deleted ? '"${f.name}" permanently delete ho gaya' : 'Delete fail hua — protected folder ya permission issue')),
    );
    if (deleted) _refreshLibrary();
  }

  void _showVideoPropertiesDialog(VideoFileItem item) {
    final dot = item.name.lastIndexOf('.');
    final fmt = dot > 0 ? item.name.substring(dot + 1).toUpperCase() : 'VIDEO';
    final res = (item.width > 0 && item.height > 0) ? '${item.width}x${item.height}' : 'Unknown';
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF141821),
        title: const Text('Properties', style: TextStyle(color: Colors.white)),
        content: Text(
          'File: ${item.name}\nFormat: $fmt\nSize: ${item.sizeLabel}\nResolution: $res\nDuration: ${formatDurationMs(item.durationMs)}\nPath: ${item.path}',
          style: const TextStyle(color: Colors.white70, height: 1.45),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close')),
        ],
      ),
    );
  }

  Future<String?> _promptCreateNewFolder({String? defaultParent}) async {
    final parentDir = (defaultParent != null && defaultParent.isNotEmpty)
        ? LibraryService.normPath(defaultParent)
        : (Directory('/storage/emulated/0/Movies').existsSync()
            ? '/storage/emulated/0/Movies'
            : '/storage/emulated/0');
    final ctrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF141821),
        title: const Text('Create New Folder', style: TextStyle(color: Colors.white)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Inside: $parentDir',
              style: const TextStyle(color: Colors.white54, fontSize: 12),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: ctrl,
              autofocus: true,
              style: const TextStyle(color: Colors.white),
              decoration: const InputDecoration(
                hintText: 'Folder name (e.g. Action Movies)',
                hintStyle: TextStyle(color: Colors.white38),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF2196F3), foregroundColor: Colors.white),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Create'),
          ),
        ],
      ),
    );
    final name = ctrl.text.trim();
    if (ok != true || name.isEmpty) return null;

    final created = await _lib.createNewFolderOnDisk(parentDir, name);
    if (created != null) {
      await _refreshLibrary();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('New folder "$name" created!')),
        );
      }
    } else if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Folder create fail — "All files access" permission check karein')),
      );
    }
    return created;
  }

  Future<void> _showMoveMovieSheet(VideoFileItem item) async {
    final folderSet = <String>{};
    for (final v in _allVideos) {
      folderSet.add(LibraryService.normPath(v.folder));
    }
    for (final cf in _lib.getCustomFolders()) {
      final n = LibraryService.normPath(cf);
      if (Directory(n).existsSync()) folderSet.add(n);
    }
    for (final std in [
      '/storage/emulated/0/Movies',
      '/storage/emulated/0/Download',
      '/storage/emulated/0/DCIM',
    ]) {
      if (Directory(std).existsSync()) folderSet.add(std);
    }
    folderSet.removeWhere((p) => p.toLowerCase() == LibraryService.normPath(item.folder).toLowerCase());
    final dests = folderSet.toList()..sort((a, b) => naturalCompare(a.split('/').last, b.split('/').last));

    final picked = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: const Color(0xFF101726),
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.72),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
                child: Row(
                  children: [
                    const Expanded(
                      child: Text(
                        'Move Movie to Folder',
                        style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
                      ),
                    ),
                    TextButton.icon(
                      onPressed: () => Navigator.pop(ctx, '__NEW__'),
                      icon: const Icon(Icons.create_new_folder_rounded, color: Color(0xFFFBBF24), size: 18),
                      label: const Text('New Folder', style: TextStyle(color: Color(0xFFFBBF24))),
                    ),
                  ],
                ),
              ),
              const Divider(color: Colors.white12, height: 1),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: dests.length,
                  itemBuilder: (_, idx) {
                    final dirPath = dests[idx];
                    final name = dirPath == '/storage/emulated/0' ? 'Internal Storage' : dirPath.split('/').last;
                    return ListTile(
                      leading: const Icon(Icons.folder_rounded, color: Color(0xFF38BDF8)),
                      title: Text(name, style: const TextStyle(color: Colors.white)),
                      subtitle: Text(dirPath, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white38, fontSize: 11)),
                      onTap: () => Navigator.pop(ctx, dirPath),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );

    if (picked == null) return;
    var dest = picked;
    if (dest == '__NEW__') {
      final created = await _promptCreateNewFolder(defaultParent: item.folder);
      if (created == null) return;
      dest = created;
    }

    final movedPath = await _lib.moveVideoToFolder(item, dest);
    await _refreshLibrary();
    if (mounted) {
      final folderLabel = dest.split('/').last;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            movedPath != null
                ? 'Moved to "$folderLabel"!'
                : 'Move fail hua — "All files access" permission check karein',
          ),
        ),
      );
    }
  }

  Future<void> _confirmDeleteVideo(VideoFileItem item) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF141821),
        title: const Text('Delete Permanently?', style: TextStyle(color: Color(0xFFFF3B5C))),
        content: Text(
          '"${item.displayName}" (${item.sizeLabel})\n\nYeh video pure mobile device se permanently delete ho jayega. Restore nahi hoga!',
          style: const TextStyle(color: Colors.white70),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFFF3B5C), foregroundColor: Colors.white),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirm != true) return;

    final ok = await _lib.deleteVideoPermanently(item);
    if (ok && _lastPlayedPath == item.path) {
      _lastPlayedPath = null;
    }
    await _refreshLibrary();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            ok
                ? '"${item.displayName}" pure device se delete ho gaya'
                : 'Delete fail hua — "All files access" permission check karein',
          ),
        ),
      );
    }
  }

  Future<void> _confirmClearAllResumeHistory() async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF141821),
        title: const Text('Clear Resume History?', style: TextStyle(color: Color(0xFFFF3B5C))),
        content: const Text(
          'Saari Continue Watching / Resume history clear ho jayegi.\n\nMovies delete nahi hongi, sirf resume history gayab hogi.',
          style: TextStyle(color: Colors.white70),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFFF3B5C), foregroundColor: Colors.white),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Clear All'),
          ),
        ],
      ),
    );
    if (confirm != true) return;
    await _lib.clearAllPositions();
    _lastPlayedPath = null;
    if (mounted) {
      setState(() => _positions = {});
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Resume history clear ho gayi!')),
      );
    }
  }

  Future<bool> _verifyOrSetupPin(String title) async {
    final hasPin = _lib.hasPrivatePin();
    if (!hasPin) {
      final pinCtrl = TextEditingController();
      final ansCtrl = TextEditingController();
      var selectedQ = LibraryService.securityQuestions.first;
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDlg) => AlertDialog(
            backgroundColor: const Color(0xFF141821),
            title: const Text('Set Private PIN & Recovery Question', style: TextStyle(color: Colors.white, fontSize: 17)),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    controller: pinCtrl,
                    obscureText: true,
                    keyboardType: TextInputType.number,
                    maxLength: 6,
                    autofocus: true,
                    style: const TextStyle(color: Colors.white, fontSize: 18, letterSpacing: 6),
                    decoration: const InputDecoration(
                      labelText: 'New 4-6 Digit PIN',
                      labelStyle: TextStyle(color: Colors.white70, letterSpacing: 0),
                      hintText: 'Enter 4-digit PIN',
                      hintStyle: TextStyle(color: Colors.white38, letterSpacing: 0),
                    ),
                  ),
                  const SizedBox(height: 8),
                  const Text('Security Question (agar PIN bhul jao to reset karne ke liye):', style: TextStyle(color: Color(0xFF38BDF8), fontSize: 12)),
                  const SizedBox(height: 6),
                  DropdownButtonFormField<String>(
                    value: selectedQ,
                    dropdownColor: const Color(0xFF1B2230),
                    isExpanded: true,
                    style: const TextStyle(color: Colors.white, fontSize: 13),
                    items: LibraryService.securityQuestions
                        .map((q) => DropdownMenuItem(value: q, child: Text(q, overflow: TextOverflow.ellipsis)))
                        .toList(),
                    onChanged: (v) {
                      if (v != null) setDlg(() => selectedQ = v);
                    },
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: ansCtrl,
                    style: const TextStyle(color: Colors.white),
                    decoration: const InputDecoration(
                      labelText: 'Your Answer',
                      labelStyle: TextStyle(color: Colors.white70),
                      hintText: 'Type answer (yaad rakhna)',
                      hintStyle: TextStyle(color: Colors.white38),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
              ElevatedButton(
                style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF2196F3), foregroundColor: Colors.white),
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('Save PIN'),
              ),
            ],
          ),
        ),
      );
      if (ok != true) return false;
      final pin = pinCtrl.text.trim();
      final ans = ansCtrl.text.trim();
      if (pin.length < 4) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('PIN kam se kam 4 digits ka enter karein')),
          );
        }
        return false;
      }
      if (ans.isEmpty) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Recovery ke liye Security Question ka answer zaroor likhein')),
          );
        }
        return false;
      }
      await _lib.setPrivatePin(pin);
      await _lib.setSecurityQuestion(selectedQ, ans);
      _decoyUnlocked = false;
      return true;
    }

    final ctrl = TextEditingController();
    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF141821),
        title: Text(title, style: const TextStyle(color: Colors.white)),
        content: TextField(
          controller: ctrl,
          obscureText: true,
          keyboardType: TextInputType.number,
          maxLength: 6,
          autofocus: true,
          style: const TextStyle(color: Colors.white, fontSize: 18, letterSpacing: 6),
          decoration: const InputDecoration(
            hintText: 'Enter 4-digit PIN',
            hintStyle: TextStyle(color: Colors.white38, letterSpacing: 0),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'forgot'),
            child: const Text('Forgot PIN?', style: TextStyle(color: Color(0xFFFBBF24))),
          ),
          TextButton(onPressed: () => Navigator.pop(ctx, 'cancel'), child: const Text('Cancel')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF2196F3), foregroundColor: Colors.white),
            onPressed: () => Navigator.pop(ctx, 'ok'),
            child: const Text('Unlock'),
          ),
        ],
      ),
    );
    if (action == 'forgot') {
      return await _resetPinViaSecurityQuestion();
    }
    if (action != 'ok') return false;
    final pin = ctrl.text.trim();
    if (pin.length < 4) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('PIN kam se kam 4 digits ka enter karein')),
        );
      }
      return false;
    }
    if (title == 'Unlock Private Vault' && _lib.verifyDecoyPin(pin)) {
      _decoyUnlocked = true;
      return true;
    }
    if (!_lib.verifyPrivatePin(pin)) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Wrong Private PIN')),
        );
      }
      return false;
    }
    _decoyUnlocked = false;
    return true;
  }

  Future<bool> _resetPinViaSecurityQuestion() async {
    if (!_lib.hasSecurityQuestion()) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Security Question abhi set nahi hai — Settings > Security Question se pehle set karein')),
        );
      }
      return false;
    }
    final question = _lib.getSecurityQuestion();
    final ansCtrl = TextEditingController();
    final newPinCtrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF141821),
        title: const Text('Reset Forgotten PIN 🔐', style: TextStyle(color: Colors.white)),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Question: $question', style: const TextStyle(color: Color(0xFF38BDF8), fontWeight: FontWeight.w600)),
              const SizedBox(height: 8),
              TextField(
                controller: ansCtrl,
                autofocus: true,
                style: const TextStyle(color: Colors.white),
                decoration: const InputDecoration(
                  labelText: 'Security Answer',
                  labelStyle: TextStyle(color: Colors.white70),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: newPinCtrl,
                obscureText: true,
                keyboardType: TextInputType.number,
                maxLength: 6,
                style: const TextStyle(color: Colors.white, fontSize: 18, letterSpacing: 6),
                decoration: const InputDecoration(
                  labelText: 'New 4-6 Digit PIN',
                  labelStyle: TextStyle(color: Colors.white70, letterSpacing: 0),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF2196F3), foregroundColor: Colors.white),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Reset PIN'),
          ),
        ],
      ),
    );
    if (ok != true) return false;
    if (!_lib.verifySecurityAnswer(ansCtrl.text)) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Security Answer galat hai')),
        );
      }
      return false;
    }
    final newPin = newPinCtrl.text.trim();
    if (newPin.length < 4) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('New PIN kam se kam 4 digits ka rakhein')),
        );
      }
      return false;
    }
    await _lib.setPrivatePin(newPin);
    _decoyUnlocked = false;
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Private PIN reset ho gaya! ✅')),
      );
    }
    return true;
  }

  Future<void> _changePinDialog() async {
    if (!_lib.hasPrivatePin()) {
      await _verifyOrSetupPin('Set Private PIN');
      return;
    }
    final oldCtrl = TextEditingController();
    final newCtrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF141821),
        title: const Text('Change Private PIN', style: TextStyle(color: Colors.white)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: oldCtrl,
              obscureText: true,
              keyboardType: TextInputType.number,
              maxLength: 6,
              autofocus: true,
              style: const TextStyle(color: Colors.white, fontSize: 18, letterSpacing: 6),
              decoration: const InputDecoration(
                labelText: 'Old PIN',
                labelStyle: TextStyle(color: Colors.white70, letterSpacing: 0),
              ),
            ),
            TextField(
              controller: newCtrl,
              obscureText: true,
              keyboardType: TextInputType.number,
              maxLength: 6,
              style: const TextStyle(color: Colors.white, fontSize: 18, letterSpacing: 6),
              decoration: const InputDecoration(
                labelText: 'New 4-6 Digit PIN',
                labelStyle: TextStyle(color: Colors.white70, letterSpacing: 0),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF2196F3), foregroundColor: Colors.white),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Change PIN'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    if (!_lib.verifyPrivatePin(oldCtrl.text.trim())) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Old PIN galat hai')),
        );
      }
      return;
    }
    final np = newCtrl.text.trim();
    if (np.length < 4) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('New PIN kam se kam 4 digits ka rakhein')),
        );
      }
      return;
    }
    await _lib.setPrivatePin(np);
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Private PIN change ho gaya! ✅')),
      );
    }
  }

  Future<void> _setSecurityQuestionDialog() async {
    if (_lib.hasPrivatePin() && !await _verifyOrSetupPin('Verify Current PIN')) {
      return;
    }
    var selectedQ = _lib.hasSecurityQuestion() && LibraryService.securityQuestions.contains(_lib.getSecurityQuestion())
        ? _lib.getSecurityQuestion()
        : LibraryService.securityQuestions.first;
    final ansCtrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          backgroundColor: const Color(0xFF141821),
          title: const Text('Set Security Question', style: TextStyle(color: Colors.white)),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DropdownButtonFormField<String>(
                value: selectedQ,
                dropdownColor: const Color(0xFF1B2230),
                isExpanded: true,
                style: const TextStyle(color: Colors.white, fontSize: 13),
                items: LibraryService.securityQuestions
                    .map((q) => DropdownMenuItem(value: q, child: Text(q, overflow: TextOverflow.ellipsis)))
                    .toList(),
                onChanged: (v) {
                  if (v != null) setDlg(() => selectedQ = v);
                },
              ),
              const SizedBox(height: 10),
              TextField(
                controller: ansCtrl,
                autofocus: true,
                style: const TextStyle(color: Colors.white),
                decoration: const InputDecoration(
                  labelText: 'Security Answer',
                  labelStyle: TextStyle(color: Colors.white70),
                ),
              ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF2196F3), foregroundColor: Colors.white),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
    if (ok != true) return;
    final ans = ansCtrl.text.trim();
    if (ans.isEmpty) return;
    await _lib.setSecurityQuestion(selectedQ, ans);
    if (mounted) {
      setState(() {});
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Security Question & Answer saved! ✅')),
      );
    }
  }

  void _showSettingsSheet() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF101520),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(18))),
      builder: (_) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.only(bottom: 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(18, 16, 18, 8),
                child: Row(
                  children: [
                    Icon(Icons.settings_rounded, color: Color(0xFF38BDF8), size: 22),
                    SizedBox(width: 10),
                    Text('Settings', style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold)),
                  ],
                ),
              ),
              const Divider(color: Colors.white12, height: 1),
              const Padding(
                padding: EdgeInsets.fromLTRB(18, 12, 18, 4),
                child: Text('SORT ORDER', style: TextStyle(color: Colors.white54, fontSize: 11, fontWeight: FontWeight.bold, letterSpacing: 0.8)),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: Wrap(
                  spacing: 8,
                  children: [
                    for (final entry in const [
                      ('name', 'Name (A-Z)'),
                      ('newest', 'Latest First'),
                      ('size', 'Size'),
                    ])
                      ChoiceChip(
                        label: Text(entry.$2),
                        selected: _sortBy == entry.$1,
                        selectedColor: const Color(0xFF0E3A53),
                        backgroundColor: const Color(0xFF182132),
                        labelStyle: TextStyle(
                          color: _sortBy == entry.$1 ? const Color(0xFF38F2FF) : Colors.white70,
                          fontSize: 12,
                        ),
                        onSelected: (_) {
                          setState(() => _sortBy = entry.$1);
                          _lib.setSortBy(entry.$1);
                          Navigator.pop(context);
                        },
                      ),
                  ],
                ),
              ),
              const Padding(
                padding: EdgeInsets.fromLTRB(18, 14, 18, 4),
                child: Text('LIBRARY & STORAGE', style: TextStyle(color: Colors.white54, fontSize: 11, fontWeight: FontWeight.bold, letterSpacing: 0.8)),
              ),
              ListTile(
                leading: const Icon(Icons.folder_open_rounded, color: Color(0xFF38BDF8)),
                title: const Text('Browse Video File', style: TextStyle(color: Colors.white)),
                onTap: () {
                  Navigator.pop(context);
                  _pickAnyFile();
                },
              ),
              ListTile(
                leading: const Icon(Icons.create_new_folder_rounded, color: Color(0xFFFBBF24)),
                title: const Text('Create New Folder', style: TextStyle(color: Colors.white)),
                onTap: () {
                  Navigator.pop(context);
                  _promptCreateNewFolder(defaultParent: _openedFolderPath);
                },
              ),
              ListTile(
                leading: const Icon(Icons.refresh_rounded, color: Color(0xFF34D399)),
                title: const Text('Refresh / Scan Folders', style: TextStyle(color: Colors.white)),
                onTap: () {
                  Navigator.pop(context);
                  _refreshLibrary();
                },
              ),
              ListTile(
                leading: const Icon(Icons.cleaning_services_rounded, color: Color(0xFFFF3B5C)),
                title: const Text('Clear All Resume History', style: TextStyle(color: Colors.white)),
                onTap: () {
                  Navigator.pop(context);
                  _confirmClearAllResumeHistory();
                },
              ),
              const Divider(color: Colors.white12, height: 1),
              const Padding(
                padding: EdgeInsets.fromLTRB(18, 12, 18, 4),
                child: Text('APP & UPDATES', style: TextStyle(color: Colors.white54, fontSize: 11, fontWeight: FontWeight.bold, letterSpacing: 0.8)),
              ),
              ListTile(
                leading: const Icon(Icons.system_update_rounded, color: Color(0xFF34D399)),
                title: const Text('Check Update from Laptop (OTA)', style: TextStyle(color: Colors.white)),
                subtitle: const Text('CineFlow MX • v1.0.34+35', style: TextStyle(color: Colors.white54, fontSize: 12)),
                onTap: () {
                  Navigator.pop(context);
                  _showLaptopUpdateDialog();
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showPinSettingsSheet() {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF141821),
      builder: (_) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 14, 16, 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text('Private Vault Security Settings 🔐', style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold)),
              ),
            ),
            const Divider(color: Colors.white12, height: 1),
            ListTile(
              leading: const Icon(Icons.password_rounded, color: Color(0xFF38BDF8)),
              title: const Text('Change Private PIN (Old -> New)', style: TextStyle(color: Colors.white)),
              onTap: () {
                Navigator.pop(context);
                _changePinDialog();
              },
            ),
            ListTile(
              leading: const Icon(Icons.lock_reset_rounded, color: Color(0xFFFBBF24)),
              title: const Text('Forgot / Reset PIN via Security Question', style: TextStyle(color: Colors.white)),
              onTap: () {
                Navigator.pop(context);
                _resetPinViaSecurityQuestion();
              },
            ),
            ListTile(
              leading: const Icon(Icons.help_outline_rounded, color: Color(0xFF34D399)),
              title: Text(
                _lib.hasSecurityQuestion() ? 'Update Security Question & Answer' : 'Set Security Question & Answer (Required for Reset)',
                style: const TextStyle(color: Colors.white),
              ),
              onTap: () {
                Navigator.pop(context);
                _setSecurityQuestionDialog();
              },
            ),
            ListTile(
              leading: const Icon(Icons.shield_outlined, color: Colors.white70),
              title: Text(_lib.hasDecoyPin() ? 'Update / Remove Decoy PIN' : 'Set Decoy Fake PIN', style: const TextStyle(color: Colors.white)),
              onTap: () {
                Navigator.pop(context);
                _setDecoyPinDialog();
              },
            ),
          ],
        ),
      ),
    );
  }

  void _onTitleTap() {
    if (_showSearch || _openedFolderPath != null) return;
    final now = DateTime.now();
    _titleTapTimes.removeWhere((t) => now.difference(t).inMilliseconds > 1200);
    _titleTapTimes.add(now);
    if (_titleTapTimes.length >= 3) {
      _titleTapTimes.clear();
      _togglePrivateVault();
    }
  }

  Future<void> _setDecoyPinDialog() async {
    final ctrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF141821),
        title: const Text('Decoy Fake PIN', style: TextStyle(color: Colors.white)),
        content: TextField(
          controller: ctrl,
          obscureText: true,
          keyboardType: TextInputType.number,
          maxLength: 6,
          autofocus: true,
          style: const TextStyle(color: Colors.white, fontSize: 18, letterSpacing: 6),
          decoration: const InputDecoration(
            hintText: '4-digit fake PIN (khali = off)',
            hintStyle: TextStyle(color: Colors.white38, letterSpacing: 0),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF2196F3), foregroundColor: Colors.white),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final pin = ctrl.text.trim();
    if (pin.isNotEmpty && pin.length < 4) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Decoy PIN kam se kam 4 digits ka rakhein')),
        );
      }
      return;
    }
    if (pin.isNotEmpty && _lib.verifyPrivatePin(pin)) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Decoy PIN real PIN se alag rakhein')),
        );
      }
      return;
    }
    await _lib.setDecoyPin(pin);
    if (mounted) {
      setState(() {});
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(pin.isEmpty ? 'Decoy PIN removed' : 'Decoy Fake PIN saved!')),
      );
    }
  }

  Future<void> _togglePrivateVault() async {
    if (_inPrivateVault) {
      setState(() {
        _inPrivateVault = false;
        _decoyUnlocked = false;
        _openedFolderPath = null;
        _openedFolderName = null;
      });
      return;
    }
    if (await _verifyOrSetupPin('Unlock Private Vault')) {
      final vaultItems = _lib.getVaultVideoItems();
      if (mounted) {
        setState(() {
          _vaultVideos = vaultItems;
          _inPrivateVault = true;
          _openedFolderPath = null;
          _openedFolderName = null;
        });
      }
    }
  }

  Future<void> _confirmFolderPrivacyToggle(_FolderEntry f) async {
    final isPriv = _inPrivateVault || _lib.getPrivateFolders().contains(f.path);
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF141821),
      builder: (_) => SafeArea(
        child: ListTile(
          leading: Icon(isPriv ? Icons.lock_open_rounded : Icons.lock_rounded, color: const Color(0xFFFF3B5C)),
          title: Text(
            isPriv ? 'Unlock "${f.name}" from Private' : 'Hide & Lock "${f.name}" in Private Vault',
            style: const TextStyle(color: Colors.white),
          ),
          onTap: () async {
            Navigator.pop(context);
            final authorized = (isPriv || !_lib.hasPrivatePin())
                ? await _verifyOrSetupPin(isPriv ? 'Confirm Private PIN' : 'Set 4-Digit Private PIN')
                : true;
            if (!authorized) return;
            if (!await _lib.requestAllFilesAccessForVault()) {
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('Device-wide hide ke liye "All files access" permission allow karein')),
                );
              }
              return;
            }
            if (isPriv) {
              await _lib.unlockFolderFromOsVault(f.path);
              if (_openedFolderPath?.toLowerCase() == f.path.toLowerCase()) {
                _openedFolderPath = null;
                _openedFolderName = null;
              }
              await _refreshLibrary();
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text('"${f.name}" unlock ho gaya — ab har player me wapas show hoga')),
                );
              }
            } else {
              final folderItems = _allVideos
                  .where((v) => v.folder.toLowerCase() == f.path.toLowerCase())
                  .toList();
              final count = await _lib.lockFolderToOsVault(f.path, folderItems);
              if (_lastPlayedPath != null &&
                  LibraryService.normPath(File(_lastPlayedPath!).parent.path).toLowerCase() ==
                      f.path.toLowerCase()) {
                _lastPlayedPath = null;
              }
              await _refreshLibrary();
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(
                      count >= 0
                          ? '"${f.name}" ($count videos) pure device aur sabhi players se hide ho gaya 🔒'
                          : 'Hide fail hua — "All files access" permission check karein',
                    ),
                  ),
                );
              }
            }
          },
        ),
      ),
    );
  }

  Widget _buildPrivateVaultView(List<_FolderEntry> privFolders, List<VideoFileItem> privVideos) {
    return Column(
      children: [
        if (!_decoyUnlocked)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 8, 14, 4),
            child: Column(
              children: [
                Row(
                  children: [
                    Expanded(
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF2196F3),
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(vertical: 11),
                        ),
                        onPressed: _showAddMoviesToPrivateSheet,
                        icon: const Icon(Icons.add_rounded),
                        label: const Text('Add Movies to Locker', style: TextStyle(fontWeight: FontWeight.bold)),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: const Color(0xFFFF3B5C),
                        side: const BorderSide(color: Color(0xFFFF3B5C)),
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
                      ),
                      onPressed: () => setState(() {
                        _inPrivateVault = false;
                        _decoyUnlocked = false;
                      }),
                      icon: const Icon(Icons.lock_rounded, size: 18),
                      label: const Text('Lock'),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: _lib.stealthPrivate ? const Color(0xFF38BDF8) : Colors.white70,
                          side: BorderSide(color: _lib.stealthPrivate ? const Color(0xFF38BDF8) : Colors.white24),
                        ),
                        onPressed: () async {
                          final next = !_lib.stealthPrivate;
                          await _lib.setStealthPrivate(next);
                          if (mounted) {
                            setState(() {});
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(
                                  next
                                      ? 'Stealth ON: Privacy button hide ho gaya! Top title par 3-tap se kholein.'
                                      : 'Stealth OFF: Privacy button wapas visible hai.',
                                ),
                              ),
                            );
                          }
                        },
                        icon: Icon(_lib.stealthPrivate ? Icons.visibility_off_rounded : Icons.visibility_rounded, size: 16),
                        label: Text(
                          _lib.stealthPrivate ? 'Stealth: ON' : 'Hide Button',
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: _lib.hasSecurityQuestion() ? const Color(0xFF34D399) : const Color(0xFFFBBF24),
                          side: BorderSide(color: _lib.hasSecurityQuestion() ? const Color(0xFF34D399) : const Color(0xFFFBBF24)),
                        ),
                        onPressed: _showPinSettingsSheet,
                        icon: const Icon(Icons.settings_rounded, size: 16),
                        label: Text(
                          _lib.hasSecurityQuestion() ? 'PIN & Recovery' : 'Set Recovery Q!',
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        Expanded(
          child: privVideos.isEmpty && privFolders.isEmpty
              ? const Center(
                  child: Padding(
                    padding: EdgeInsets.all(24),
                    child: Text(
                      'Private Locker abhi khali hai.\n\nUpar "+ Add Movies to Locker" dabakar movies lock karein, ya kisi bhi movie ke (⋮) menu se "Move to Private Locker" chunein.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.white54, fontSize: 14),
                    ),
                  ),
                )
              : ListView(
                  padding: const EdgeInsets.only(bottom: 84),
                  children: [
                    if (privFolders.isNotEmpty) ...[
                      const Padding(
                        padding: EdgeInsets.fromLTRB(16, 6, 16, 4),
                        child: Text('LOCKED FOLDERS', style: TextStyle(color: Colors.white54, fontSize: 11, fontWeight: FontWeight.bold)),
                      ),
                      for (final f in privFolders)
                        ListTile(
                          leading: const Icon(Icons.folder_rounded, color: Color(0xFFFF3B5C), size: 34),
                          title: Text(f.name, style: const TextStyle(color: Colors.white)),
                          subtitle: Text('${f.count} videos', style: const TextStyle(color: Colors.white54)),
                          trailing: IconButton(
                            icon: const Icon(Icons.lock_open_rounded, color: Colors.white70),
                            onPressed: () => _confirmFolderPrivacyToggle(f),
                          ),
                          onTap: () => setState(() {
                            _openedFolderPath = f.path;
                            _openedFolderName = f.name;
                          }),
                        ),
                    ],
                    if (privVideos.isNotEmpty) ...[
                      const Padding(
                        padding: EdgeInsets.fromLTRB(16, 10, 16, 4),
                        child: Text('LOCKED MOVIES', style: TextStyle(color: Colors.white54, fontSize: 11, fontWeight: FontWeight.bold)),
                      ),
                      for (var i = 0; i < privVideos.length; i++) _buildMxListRow(privVideos, i),
                    ],
                  ],
                ),
        ),
      ],
    );
  }

  Future<void> _showAddMoviesToPrivateSheet() async {
    final privVideos = _lib.getPrivateVideos().toSet();
    final selected = <String>{
      ..._vaultVideos.map((v) => v.path),
      ...privVideos,
    };
    final candidates = <VideoFileItem>[..._vaultVideos, ..._allVideos]
      ..sort((a, b) => naturalCompare(a.name, b.name));

    final save = await showModalBottomSheet<bool>(
      context: context,
      backgroundColor: const Color(0xFF101726),
      isScrollControlled: true,
      builder: (ctx) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.78,
        maxChildSize: 0.92,
        builder: (_, scrollCtrl) => StatefulBuilder(
          builder: (_, setModal) => Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 12, 8),
                child: Row(
                  children: [
                    const Expanded(
                      child: Text(
                        'Select Movies for Private Locker',
                        style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
                      ),
                    ),
                    ElevatedButton(
                      style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF2196F3), foregroundColor: Colors.white),
                      onPressed: () => Navigator.pop(ctx, true),
                      child: Text('Done (${selected.length})'),
                    ),
                  ],
                ),
              ),
              const Divider(color: Colors.white12, height: 1),
              Expanded(
                child: ListView.builder(
                  controller: scrollCtrl,
                  itemCount: candidates.length,
                  itemBuilder: (_, idx) {
                    final v = candidates[idx];
                    final checked = selected.contains(v.path);
                    return CheckboxListTile(
                      value: checked,
                      activeColor: const Color(0xFF2196F3),
                      title: Text(v.displayName, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white, fontSize: 14)),
                      subtitle: Text('${v.folderName} • ${v.sizeLabel}', style: const TextStyle(color: Colors.white54, fontSize: 12)),
                      onChanged: (on) {
                        setModal(() {
                          if (on == true) {
                            selected.add(v.path);
                          } else {
                            selected.remove(v.path);
                          }
                        });
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );

    if (save == true) {
      if (!await _lib.requestAllFilesAccessForVault()) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Device-wide hide ke liye "All files access" permission allow karein')),
          );
        }
        return;
      }
      for (final v in candidates) {
        final lock = selected.contains(v.path);
        final isCurrentlyVaulted = LibraryService.isVaultedPath(v.path);
        if (lock && !isCurrentlyVaulted) {
          await _lib.lockVideoToOsVault(v);
          if (_lastPlayedPath == v.path) _lastPlayedPath = null;
        } else if (!lock && isCurrentlyVaulted) {
          await _lib.unlockVideoFromOsVault(v.path);
        } else if (!lock) {
          await _lib.setVideoPrivate(v.path, false);
        }
      }
      await _refreshLibrary();
    }
  }
}

class _FolderEntry {
  _FolderEntry({
    required this.path,
    required this.name,
    required this.count,
    required this.newCount,
    this.watchedCount = 0,
    this.nextUp = '',
  });

  final String path;
  final String name;
  int count;
  int newCount;
  int watchedCount;
  String nextUp;
}
