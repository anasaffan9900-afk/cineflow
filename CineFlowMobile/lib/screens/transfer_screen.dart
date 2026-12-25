import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../models/video_item.dart';
import '../services/library_service.dart';
import '../transfer/discovery.dart';
import '../transfer/transfer_engine.dart';
import '../transfer/transfer_models.dart';

class _TransferFileItem {
  _TransferFileItem({
    required this.name,
    required this.size,
    required this.direction,
  });

  final String name;
  final int size;
  final String direction;
  double progress = 0.0;
  int transferred = 0;
  bool done = false;
  bool canceled = false;
}

class _InstalledAppEntry {
  _InstalledAppEntry({
    required this.name,
    required this.packageName,
    required this.apkPath,
    required this.sizeBytes,
    this.iconBytes,
  });

  final String name;
  final String packageName;
  final String apkPath;
  final int sizeBytes;
  final Uint8List? iconBytes;
}

class _SimpleMediaEntry {
  _SimpleMediaEntry({
    required this.path,
    required this.name,
    required this.folder,
    required this.folderName,
    required this.sizeBytes,
    this.modifiedMs = 0,
  });

  final String path;
  final String name;
  final String folder;
  final String folderName;
  final int sizeBytes;
  final int modifiedMs;
}

String _fmtBytes(int bytes) {
  const units = ['B', 'KB', 'MB', 'GB'];
  double v = bytes.toDouble();
  int u = 0;
  while (v >= 1024 && u < units.length - 1) {
    v /= 1024;
    u++;
  }
  return u == 0 ? '$bytes B' : '${v.toStringAsFixed(1)} ${units[u]}';
}

String _fmtDur(int ms) {
  final total = (ms / 1000).floor();
  final m = (total % 3600) ~/ 60;
  final s = total % 60;
  final h = total ~/ 3600;
  final mm = m.toString().padLeft(2, '0');
  final ss = s.toString().padLeft(2, '0');
  return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
}

class TransferHubScreen extends StatefulWidget {
  const TransferHubScreen({
    super.key,
    required this.allVideos,
    required this.onCompletedAndRefresh,
  });

  final List<VideoFileItem> allVideos;
  final VoidCallback onCompletedAndRefresh;

  @override
  State<TransferHubScreen> createState() => _TransferHubScreenState();
}

class _TransferHubScreenState extends State<TransferHubScreen> {
  static const _channel = MethodChannel('cineflow/media');

  String _mode = 'hub'; // hub | send_pick | receive_wait | transferring
  int _pickTab = 2; // 0: History, 1: Apps, 2: Videos, 3: Files, 4: Photos, 5: Songs
  int _subTab = 0; // 0: Items, 1: Folders/Albums
  String? _openedVideoFolder;
  String? _openedPhotoFolder;
  String? _openedSongFolder;
  String _search = '';

  final Set<String> _selectedPaths = {};
  List<_InstalledAppEntry> _apps = [];
  bool _loadingApps = false;
  List<_SimpleMediaEntry> _photos = [];
  List<_SimpleMediaEntry> _songs = [];
  bool _loadingPhotos = false;
  bool _loadingSongs = false;
  int _freeBytes = 0;
  int _totalBytes = 0;
  final List<String> _history = [];

  HttpServer? _server;
  String _localIp = '127.0.0.1';
  int _serverPort = 9090;
  String _peerUrl = '';
  bool _fastMode = true;

  final List<_TransferFileItem> _activeItems = [];
  double _speedMbps = 0.0;
  double _etaSec = 0.0;
  double _overallProgress = 0.0;
  bool _allDone = false;
  final String _receiveDir = '/storage/emulated/0/Movies/CineFlow_Received';

  // Universal CFTP/1.0 Engine & Zero-Internet UDP Discovery
  late final TransferEngine _cftpEngine;
  late final TransferDiscovery _discovery;
  StreamSubscription<List<PeerDevice>>? _peerSub;
  StreamSubscription<Map<String, TransferProgress>>? _progressSub;
  List<PeerDevice> _nearbyPeers = [];

  @override
  void initState() {
    super.initState();
    _cftpEngine = TransferEngine(
      deviceName: 'CineFlow Android',
      platform: 'android',
      receiveDir: Directory(_receiveDir),
    );
    _discovery = TransferDiscovery(
      deviceId: _cftpEngine.deviceId,
      deviceName: _cftpEngine.deviceName,
      platform: 'android',
    );
    _peerSub = _discovery.peersStream.listen((list) {
      if (mounted) setState(() => _nearbyPeers = list);
    });
    _progressSub = _cftpEngine.progressStream.listen((map) {
      if (!mounted || map.isEmpty) return;
      final latest = map.values.last;
      setState(() {
        _speedMbps = latest.speedMBps;
        _etaSec = (latest.eta?.inMilliseconds ?? 0) / 1000.0;
        _overallProgress = latest.fraction;
      });
    });
    _detectIp();
    _loadStorageInfo();
    unawaited(_initDiscovery());
  }

  Future<void> _initDiscovery() async {
    try {
      final ip = await TransferDiscovery.getLocalIpv4();
      if (ip != null && mounted) setState(() => _localIp = ip);
      await _discovery.start(tcpPort: 45454);
    } catch (_) {}
  }

  @override
  void dispose() {
    _peerSub?.cancel();
    _progressSub?.cancel();
    unawaited(_discovery.dispose());
    unawaited(_cftpEngine.dispose());
    _stopServer();
    super.dispose();
  }

  Future<void> _detectIp() async {
    try {
      final ip = await TransferDiscovery.getLocalIpv4();
      if (ip != null && mounted) setState(() => _localIp = ip);
    } catch (_) {}
  }

  Future<void> _loadStorageInfo() async {
    try {
      final m = await _channel.invokeMapMethod<String, dynamic>('getStorageInfo');
      if (m != null && mounted) {
        setState(() {
          _freeBytes = (m['freeBytes'] as num?)?.toInt() ?? 0;
          _totalBytes = (m['totalBytes'] as num?)?.toInt() ?? 0;
        });
      }
    } catch (_) {}
  }

  Future<void> _loadInstalledApps() async {
    if (_apps.isNotEmpty || _loadingApps) return;
    setState(() => _loadingApps = true);
    try {
      final raw = await _channel.invokeMethod<List<dynamic>>('listInstalledApps');
      final out = <_InstalledAppEntry>[];
      if (raw != null) {
        for (final e in raw) {
          final m = Map<String, dynamic>.from(e as Map);
          final p = (m['apkPath'] as String?) ?? '';
          if (p.isEmpty) continue;
          final icon = m['icon'];
          out.add(_InstalledAppEntry(
            name: (m['name'] as String?) ?? 'App',
            packageName: (m['packageName'] as String?) ?? '',
            apkPath: p,
            sizeBytes: (m['sizeBytes'] as num?)?.toInt() ?? 0,
            iconBytes: icon is Uint8List && icon.isNotEmpty ? icon : null,
          ));
        }
      }
      out.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
      if (mounted) setState(() => _apps = out);
    } catch (_) {}
    if (mounted) setState(() => _loadingApps = false);
  }

  Future<void> _scanMediaExtensions(Set<String> exts, List<String> roots, void Function(List<_SimpleMediaEntry>) onDone) async {
    final found = <_SimpleMediaEntry>[];
    final seen = <String>{};
    for (final r in roots) {
      final dir = Directory(r);
      if (!dir.existsSync()) continue;
      try {
        await for (final entity in dir.list(recursive: true, followLinks: false)) {
          if (entity is! File) continue;
          final p = entity.path;
          if (p.contains('/Android/data') || p.contains('/.CineFlowVault')) continue;
          final dot = p.lastIndexOf('.');
          if (dot < 0) continue;
          final ext = p.substring(dot).toLowerCase();
          if (!exts.contains(ext)) continue;
          if (!seen.add(p)) continue;
          int sz = 0;
          int modMs = 0;
          try {
            final st = entity.statSync();
            sz = st.size;
            modMs = st.modified.millisecondsSinceEpoch;
          } catch (_) {}
          final folder = entity.parent.path;
          found.add(_SimpleMediaEntry(
            path: p,
            name: entity.uri.pathSegments.last,
            folder: folder,
            folderName: folder.split('/').last,
            sizeBytes: sz,
            modifiedMs: modMs,
          ));
          if (found.length >= 600) break;
        }
      } catch (_) {}
      if (found.length >= 600) break;
    }
    found.sort((a, b) => b.modifiedMs.compareTo(a.modifiedMs));
    onDone(found);
  }

  Future<void> _loadPhotos() async {
    if (_photos.isNotEmpty || _loadingPhotos) return;
    setState(() => _loadingPhotos = true);
    await _scanMediaExtensions(
      {'.jpg', '.jpeg', '.png', '.webp'},
      ['/storage/emulated/0/DCIM', '/storage/emulated/0/Pictures', '/storage/emulated/0/Download'],
      (list) {
        if (mounted) setState(() => _photos = list);
      },
    );
    if (mounted) setState(() => _loadingPhotos = false);
  }

  Future<void> _loadSongs() async {
    if (_songs.isNotEmpty || _loadingSongs) return;
    setState(() => _loadingSongs = true);
    await _scanMediaExtensions(
      {'.mp3', '.m4a', '.wav', '.flac', '.aac', '.ogg'},
      ['/storage/emulated/0/Music', '/storage/emulated/0/Download', '/storage/emulated/0/Ringtones'],
      (list) {
        if (mounted) setState(() => _songs = list);
      },
    );
    if (mounted) setState(() => _loadingSongs = false);
  }

  Future<bool> _ensureTransferPermissions({bool needCamera = false}) async {
    try {
      Future<Map<String, bool>> readAll() async {
        await _detectIp();
        final cam = !needCamera || (await Permission.camera.isGranted);
        final storage = await Permission.manageExternalStorage.isGranted;
        bool wifiOn = false;
        bool hotspotOn = false;
        try {
          final ns = await _channel.invokeMapMethod<String, dynamic>('getNetworkState');
          wifiOn = ns?['wifiOn'] == true;
          hotspotOn = ns?['hotspotOn'] == true;
        } catch (_) {}
        return {
          'cam': cam,
          'storage': storage,
          'wifi': wifiOn,
          'hotspot': hotspotOn,
        };
      }

      var st = await readAll();
      final readyNow = st['cam']! && st['storage']! && (st['wifi']! || st['hotspot']!);
      if (readyNow) return true;
      if (!mounted) return true;

      Timer? pollTimer;
      final go = await showDialog<bool>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDlg) {
            pollTimer ??= Timer.periodic(const Duration(milliseconds: 900), (_) async {
              final next = await readAll();
              if (!ctx.mounted) {
                pollTimer?.cancel();
                return;
              }
              setDlg(() => st = next);
            });
            final wifiOk = st['wifi'] == true;
            final hotOk = st['hotspot'] == true;
            final allReady = (st['cam'] == true) && (st['storage'] == true) && (wifiOk || hotOk);

            return AlertDialog(
              backgroundColor: const Color(0xFF141821),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
              title: const Text('Permissions & Connection', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _permRow(
                    ok: st['storage'] == true,
                    icon: Icons.folder_rounded,
                    title: 'All Files Access',
                    subtitle: 'Movies, APKs & folders access',
                    btnLabel: st['storage'] == true ? 'ON' : 'Allow',
                    onTap: () async {
                      final r = await Permission.manageExternalStorage.request();
                      setDlg(() => st['storage'] = r.isGranted);
                    },
                  ),
                  if (needCamera) ...[
                    const SizedBox(height: 10),
                    _permRow(
                      ok: st['cam'] == true,
                      icon: Icons.qr_code_scanner_rounded,
                      title: 'Camera (QR Scan)',
                      subtitle: 'Receiver QR scan karne ke liye',
                      btnLabel: st['cam'] == true ? 'ON' : 'Allow',
                      onTap: () async {
                        final r = await Permission.camera.request();
                        setDlg(() => st['cam'] = r.isGranted);
                      },
                    ),
                  ],
                  const SizedBox(height: 10),
                  _permRow(
                    ok: wifiOk,
                    icon: Icons.wifi_rounded,
                    title: 'Wi-Fi',
                    subtitle: wifiOk ? 'Connected / ON' : 'Same Wi-Fi pe connect karein',
                    btnLabel: wifiOk ? 'ON' : 'Turn On',
                    onTap: () async {
                      try {
                        await _channel.invokeMethod('openWifiSettings');
                      } catch (_) {}
                    },
                  ),
                  const SizedBox(height: 10),
                  _permRow(
                    ok: hotOk,
                    icon: Icons.wifi_tethering_rounded,
                    title: 'Hotspot',
                    subtitle: hotOk ? 'Hotspot Active' : '0 MB offline share ke liye ON karein',
                    btnLabel: hotOk ? 'ON' : 'Turn On',
                    onTap: () async {
                      try {
                        await _channel.invokeMethod('openHotspotSettings');
                      } catch (_) {}
                    },
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () {
                    pollTimer?.cancel();
                    Navigator.pop(ctx, false);
                  },
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: allReady ? const Color(0xFF16C76B) : const Color(0xFF2563EB),
                  ),
                  onPressed: () {
                    pollTimer?.cancel();
                    Navigator.pop(ctx, true);
                  },
                  child: Text(allReady ? 'Ready → Continue' : 'Continue'),
                ),
              ],
            );
          },
        ),
      );
      pollTimer?.cancel();
      return go == true;
    } catch (_) {
      return true;
    }
  }

  Widget _permRow({
    required bool ok,
    required IconData icon,
    required String title,
    required String subtitle,
    required String btnLabel,
    required VoidCallback onTap,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: const Color(0xFF1B2333),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: ok ? const Color(0xFF16C76B) : Colors.white12),
      ),
      child: Row(
        children: [
          Icon(ok ? Icons.check_circle_rounded : icon, color: ok ? const Color(0xFF16C76B) : const Color(0xFF38BDF8), size: 22),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600, fontSize: 13)),
                Text(subtitle, style: const TextStyle(color: Colors.white54, fontSize: 11)),
              ],
            ),
          ),
          const SizedBox(width: 6),
          TextButton(
            style: TextButton.styleFrom(
              backgroundColor: ok ? const Color(0x3316C76B) : const Color(0xFF2196F3),
              foregroundColor: ok ? const Color(0xFF16C76B) : Colors.white,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              minimumSize: Size.zero,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
            ),
            onPressed: ok ? null : onTap,
            child: Text(btnLabel, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
  }

  Future<void> _startReceiveServer() async {
    final okPerm = await _ensureTransferPermissions(needCamera: false);
    if (!okPerm) return;
    await _stopServer();
    await _detectIp();
    final dir = Directory(_receiveDir);
    if (!dir.existsSync()) dir.createSync(recursive: true);

    HttpServer? srv;
    for (final p in [9090, 9091, 9092]) {
      try {
        srv = await HttpServer.bind(InternetAddress.anyIPv4, p, shared: true);
        _serverPort = p;
        break;
      } catch (_) {}
    }
    if (srv == null) return;
    _server = srv;
    try {
      await _cftpEngine.startServer();
    } catch (_) {}
    setState(() {
      _mode = 'receive_wait';
      _allDone = false;
    });

    srv.listen((HttpRequest req) async {
      final path = req.uri.path;
      if (path == '/' || path == '/index.html') {
        req.response.headers.contentType = ContentType.html;
        req.response.write(_buildWebBridgeHtml());
        await req.response.close();
        return;
      }
      if (path.startsWith('/upload/') && (req.method == 'PUT' || req.method == 'POST')) {
        final rawName = Uri.decodeComponent(path.substring('/upload/'.length));
        final safeName = rawName.replaceAll(RegExp(r'[\\/:*?"<>|]+'), '_');
        final outFile = File('${dir.path}/$safeName');
        final totalBytes = req.contentLength;
        final item = _TransferFileItem(
          name: safeName,
          size: totalBytes > 0 ? totalBytes : 0,
          direction: 'RECEIVE',
        );
        if (mounted) {
          setState(() {
            _mode = 'transferring';
            _allDone = false;
            _activeItems.add(item);
          });
        }
        final sink = outFile.openWrite();
        final sw = Stopwatch()..start();
        int got = 0;
        await for (final chunk in req) {
          if (item.canceled) {
            await sink.close();
            if (outFile.existsSync()) outFile.deleteSync();
            req.response.statusCode = 499;
            await req.response.close();
            return;
          }
          sink.add(chunk);
          got += chunk.length;
          final secs = sw.elapsedMilliseconds / 1000.0;
          if (secs > 0.05 && mounted) {
            final mbps = (got / (1024 * 1024)) / secs;
            final rem = totalBytes > got ? (totalBytes - got) / (1024 * 1024) : 0.0;
            setState(() {
              item.transferred = got;
              item.progress = totalBytes > 0 ? (got / totalBytes).clamp(0.0, 1.0) : 0.5;
              _speedMbps = mbps;
              _etaSec = mbps > 0.05 ? rem / mbps : 0.0;
              _overallProgress = _calcOverall();
            });
          }
        }
        await sink.flush();
        await sink.close();
        try {
          await _channel.invokeMethod('scanMediaFile', {'path': outFile.path});
        } catch (_) {}
        if (mounted) {
          setState(() {
            item.transferred = got;
            item.progress = 1.0;
            item.done = true;
            _history.insert(0, 'Received: $safeName (${_fmtBytes(got)})');
            _overallProgress = _calcOverall();
            _allDone = _activeItems.every((x) => x.done);
          });
        }
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({'ok': true, 'bytes': got}));
        await req.response.close();
        return;
      }
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
    });
  }

  Future<void> _stopServer() async {
    try {
      await _server?.close(force: true);
    } catch (_) {}
    _server = null;
  }

  double _calcOverall() {
    if (_activeItems.isEmpty) return 0.0;
    double sum = 0.0;
    for (final it in _activeItems) {
      sum += it.progress;
    }
    return (sum / _activeItems.length).clamp(0.0, 1.0);
  }

  String _buildWebBridgeHtml() => '''
<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>CineFlow Transfer</title>
<style>body{background:#0b1220;color:#fff;font-family:system-ui;padding:20px;text-align:center}
.btn{background:#16c76b;color:#fff;border:none;border-radius:10px;padding:12px 22px;font-size:16px;font-weight:700}
input{margin:16px 0;display:block;width:100%}</style></head>
<body><h2>CineFlow Transfer</h2><p>Send movies, folders or APKs offline over Wi-Fi</p>
<input id="f" type="file" multiple><button class="btn" onclick="go()">Send Files</button><p id="s"></p>
<script>async function go(){const f=document.getElementById('f').files;const s=document.getElementById('s');
for(let i=0;i<f.length;i++){s.textContent='Sending '+f[i].name+'...';await fetch('/upload/'+encodeURIComponent(f[i].name),{method:'PUT',body:f[i]});}
s.textContent='Done!';}</script></body></html>''';

  Future<void> _sendSelectedToUrl(String baseUrl) async {
    final cleanUrl = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    if (cleanUrl.isEmpty || _selectedPaths.isEmpty) return;
    final paths = _selectedPaths.toList();
    setState(() {
      _peerUrl = cleanUrl;
      _mode = 'transferring';
      _allDone = false;
    });

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 6);
    for (final p in paths) {
      final f = File(p);
      if (!f.existsSync()) continue;
      final name = f.uri.pathSegments.last;
      final total = f.lengthSync();
      final item = _TransferFileItem(name: name, size: total, direction: 'SEND');
      if (mounted) setState(() => _activeItems.add(item));

      try {
        final req = await client.putUrl(Uri.parse('$cleanUrl/upload/${Uri.encodeComponent(name)}'));
        req.contentLength = total;
        final sw = Stopwatch()..start();
        int sent = 0;
        await for (final chunk in f.openRead()) {
          if (item.canceled) {
            req.abort();
            break;
          }
          req.add(chunk);
          sent += chunk.length;
          final secs = sw.elapsedMilliseconds / 1000.0;
          if (secs > 0.05 && mounted) {
            final mbps = (sent / (1024 * 1024)) / secs;
            final rem = total > sent ? (total - sent) / (1024 * 1024) : 0.0;
            setState(() {
              item.transferred = sent;
              item.progress = total > 0 ? (sent / total).clamp(0.0, 1.0) : 1.0;
              _speedMbps = mbps;
              _etaSec = mbps > 0.05 ? rem / mbps : 0.0;
              _overallProgress = _calcOverall();
            });
          }
        }
        final resp = await req.close();
        await resp.drain();
        if (mounted) {
          setState(() {
            item.transferred = total;
            item.progress = 1.0;
            item.done = true;
            _history.insert(0, 'Sent: $name (${_fmtBytes(total)})');
            _overallProgress = _calcOverall();
          });
        }
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Send error ($name): $e')));
        }
      }
    }
    client.close();
    if (mounted) {
      setState(() {
        _selectedPaths.clear();
        _allDone = _activeItems.isNotEmpty && _activeItems.every((x) => x.done);
        _etaSec = 0.0;
      });
    }
  }

  Future<void> _shareThisApp() async {
    try {
      final res = await _channel.invokeMethod<Map<dynamic, dynamic>>('getOwnAppPackages');
      if (res == null) throw Exception('APK metadata unavailable');
      final rawPaths = (res['apkPaths'] as List<dynamic>? ?? [])
          .map((e) => e.toString())
          .where((p) => p.isNotEmpty)
          .toList();
      if (rawPaths.isEmpty) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not locate installed CineFlow APK.')),
        );
        return;
      }
      final isSplit = res['isSplit'] == true;
      final totalBytes = (res['totalBytes'] as num?)?.toInt() ?? 0;
      setState(() {
        _selectedPaths
          ..clear()
          ..addAll(rawPaths);
      });
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            isSplit
                ? 'CineFlow + Split APKs ready (${_fmtBytes(totalBytes)}, original signature kept).'
                : 'CineFlow APK ready (${_fmtBytes(totalBytes)}, original signature kept).',
          ),
        ),
      );
      await _promptConnectAndSend();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Share This App failed: $e')),
      );
    }
  }

  Future<void> _sendSelectedViaCftp(PeerDevice peer) async {
    if (_selectedPaths.isEmpty) return;
    setState(() {
      _activeItems
        ..clear()
        ..addAll(_selectedPaths.map((p) {
          final f = File(p);
          return _TransferFileItem(
            name: f.uri.pathSegments.isNotEmpty ? f.uri.pathSegments.last : p,
            size: f.existsSync() ? f.lengthSync() : 0,
            direction: 'SEND',
          );
        }));
      _overallProgress = 0.0;
      _speedMbps = 0.0;
      _etaSec = 0.0;
      _allDone = false;
      _mode = 'transferring';
    });

    final paths = _selectedPaths.toList();
    for (var i = 0; i < paths.length; i++) {
      final f = File(paths[i]);
      final res = await _cftpEngine.sendFile(
        peer: peer,
        file: f,
        pin: peer.pin,
      );
      if (!mounted) return;
      setState(() {
        final item = _activeItems[i];
        item.done = res.status == TransferStatus.completed;
        item.progress = item.done ? 1.0 : 0.0;
        item.transferred = res.bytesTransferred;
        if (!item.done) {
          item.canceled = true;
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('CFTP error (${item.name}): ${res.error ?? res.status.name}')),
          );
        } else {
          _history.insert(0, 'Sent (SHA-256 ✓) • ${item.name}');
        }
      });
    }
    if (mounted) {
      setState(() {
        _selectedPaths.clear();
        _allDone = _activeItems.isNotEmpty && _activeItems.every((x) => x.done);
        _etaSec = 0.0;
      });
    }
  }

  Future<void> _promptConnectAndSend() async {
    final result = await Navigator.push<String>(
      context,
      MaterialPageRoute(builder: (_) => const _QrScanPage()),
    );
    if (result == null || result.isEmpty) return;
    if (result == '__MANUAL__') {
      if (!mounted) return;
      final defaultHint = _peerUrl.isNotEmpty
          ? _peerUrl
          : (_nearbyPeers.isNotEmpty
              ? 'http://${_nearbyPeers.first.ip}:9090'
              : 'http://192.168.43.1:9090');
      final ctrl = TextEditingController(text: defaultHint);
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: const Color(0xFF141821),
          title: const Text('Enter Receiver IP', style: TextStyle(color: Colors.white)),
          content: TextField(
            controller: ctrl,
            style: const TextStyle(color: Colors.white),
            decoration: const InputDecoration(
              hintText: 'http://192.168.x.x:9090',
              hintStyle: TextStyle(color: Colors.white38),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: const Color(0xFF16C76B)),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Send Now'),
            ),
          ],
        ),
      );
      if (ok == true) await _sendSelectedToUrl(ctrl.text);
      return;
    }
    final cftpPeer = PeerDevice.fromQrPayload(result);
    if (cftpPeer != null) {
      await _sendSelectedViaCftp(cftpPeer);
      return;
    }
    await _sendSelectedToUrl(result);
  }

  Future<void> _completeAndClose() async {
    await _stopServer();
    _activeItems.clear();
    _selectedPaths.clear();
    _overallProgress = 0.0;
    _speedMbps = 0.0;
    _etaSec = 0.0;
    _allDone = false;
    setState(() => _mode = 'hub');
    widget.onCompletedAndRefresh();
  }

  Widget _selectCircle(bool selected) {
    return Container(
      width: 24,
      height: 24,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: selected ? const Color(0xFF16C76B) : Colors.transparent,
        border: Border.all(color: selected ? const Color(0xFF16C76B) : Colors.white38, width: 1.8),
      ),
      child: selected ? const Icon(Icons.check_rounded, color: Colors.white, size: 16) : null,
    );
  }

  Widget _subToggle(String left, String right) {
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 10, 16, 6),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: const Color(0xFF16C76B), width: 1.4),
      ),
      child: Row(
        children: [
          for (final pair in [(0, left), (1, right)])
            Expanded(
              child: InkWell(
                borderRadius: BorderRadius.circular(22),
                onTap: () => setState(() => _subTab = pair.$1),
                child: Container(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: _subTab == pair.$1 ? const Color(0xFF16C76B) : Colors.transparent,
                    borderRadius: BorderRadius.circular(22),
                  ),
                  child: Text(
                    pair.$2,
                    style: TextStyle(
                      color: _subTab == pair.$1 ? Colors.white : const Color(0xFF16C76B),
                      fontWeight: FontWeight.bold,
                      fontSize: 13.5,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _selectAllHeader(String title, List<String> allPaths) {
    final allSel = allPaths.isNotEmpty && allPaths.every(_selectedPaths.contains);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 14, 4),
      child: Row(
        children: [
          Text(title, style: const TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.bold)),
          const Spacer(),
          InkWell(
            onTap: () {
              setState(() {
                if (allSel) {
                  _selectedPaths.removeAll(allPaths);
                } else {
                  _selectedPaths.addAll(allPaths);
                }
              });
            },
            child: Row(
              children: [
                const Text('Select All', style: TextStyle(color: Colors.white70, fontSize: 13)),
                const SizedBox(width: 8),
                _selectCircle(allSel),
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final Widget body = _mode == 'send_pick'
        ? _buildSendPicker()
        : (_mode == 'receive_wait'
            ? _buildReceiveWait()
            : (_mode == 'transferring' ? _buildTransferring() : _buildHub()));
    return Container(
      color: const Color(0xFF0A0D12),
      child: SafeArea(child: body),
    );
  }

  Widget _buildHub() {
    return Container(
      color: const Color(0xFF0A0D12),
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 30),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('CineFlow Transfer', style: TextStyle(color: Colors.white, fontSize: 24, fontWeight: FontWeight.bold)),
              const SizedBox(height: 6),
              const Text('Offline High-Speed Wi-Fi Share (Zero Data)', style: TextStyle(color: Colors.white54, fontSize: 13)),
              const SizedBox(height: 36),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  _bigCircleBtn('Send', Icons.send_rounded, const Color(0xFF16C76B), () async {
                    final okPerm = await _ensureTransferPermissions(needCamera: true);
                    if (!okPerm || !mounted) return;
                    setState(() {
                      _mode = 'send_pick';
                      _pickTab = 2;
                      _subTab = 0;
                    });
                  }),
                  _bigCircleBtn('Receive', Icons.arrow_downward_rounded, const Color(0xFF2196F3), _startReceiveServer),
                ],
              ),
              const SizedBox(height: 32),
              Row(
                children: [
                  Expanded(
                    child: _pillBtn(Icons.history_rounded, 'History', const Color(0xFF818CF8), () {
                      setState(() {
                        _mode = 'send_pick';
                        _pickTab = 0;
                      });
                    }),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: _pillBtn(Icons.computer_rounded, 'Connect to PC', const Color(0xFF34D399), () {
                      final pcPeer = _nearbyPeers.where((p) => p.platform == 'windows').toList();
                      if (pcPeer.isNotEmpty) {
                        _peerUrl = 'http://${pcPeer.first.ip}:9090';
                      } else {
                        _peerUrl = '';
                      }
                      setState(() {
                        _mode = 'send_pick';
                        _pickTab = 2;
                      });
                    }),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                child: _pillBtn(
                  Icons.share_rounded,
                  'SHARE THIS APP (Offline APK)',
                  const Color(0xFF00D4FF),
                  _shareThisApp,
                ),
              ),
              if (_nearbyPeers.isNotEmpty) ...[
                const SizedBox(height: 14),
                Text(
                  'Nearby: ${_nearbyPeers.map((p) => "${p.name} (${p.ip})").join(", ")}',
                  style: const TextStyle(color: Color(0xFF34D399), fontSize: 12),
                  textAlign: TextAlign.center,
                ),
              ],
              const SizedBox(height: 18),
              Text('Local IP: $_localIp  •  Saves to Movies/CineFlow_Received', style: const TextStyle(color: Colors.white38, fontSize: 12)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _bigCircleBtn(String label, IconData icon, Color color, VoidCallback onTap) {
    return InkWell(
      borderRadius: BorderRadius.circular(60),
      onTap: onTap,
      child: Column(
        children: [
          Container(
            width: 96,
            height: 96,
            decoration: BoxDecoration(
              color: color,
              shape: BoxShape.circle,
              boxShadow: [BoxShadow(color: color.withValues(alpha: 0.35), blurRadius: 20)],
            ),
            child: Icon(icon, color: Colors.white, size: 42),
          ),
          const SizedBox(height: 10),
          Text(label, style: const TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.w600)),
        ],
      ),
    );
  }

  Widget _pillBtn(IconData icon, String label, Color tint, VoidCallback onTap) {
    return InkWell(
      borderRadius: BorderRadius.circular(18),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 14),
        decoration: BoxDecoration(
          color: const Color(0xFF141B29),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: Colors.white10),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, color: tint, size: 22),
            const SizedBox(width: 8),
            Flexible(child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600))),
          ],
        ),
      ),
    );
  }

  Widget _buildSendPicker() {
    final q = _search.trim().toLowerCase();
    const tabs = [(0, 'History'), (1, 'Apps'), (2, 'Videos'), (3, 'Files'), (4, 'Photos'), (5, 'Songs')];
    return Container(
      color: const Color(0xFF0A0D12),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 6, 12, 4),
            child: Row(
              children: [
                IconButton(
                  icon: const Icon(Icons.arrow_back_rounded, color: Colors.white),
                  onPressed: () => setState(() => _mode = _activeItems.isNotEmpty ? 'transferring' : 'hub'),
                ),
                const Text('Send', style: TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.bold)),
                const SizedBox(width: 12),
                Expanded(
                  child: Container(
                    height: 38,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    decoration: BoxDecoration(color: const Color(0xFF151C2A), borderRadius: BorderRadius.circular(20)),
                    child: TextField(
                      style: const TextStyle(color: Colors.white, fontSize: 14),
                      decoration: const InputDecoration(
                        hintText: 'Search',
                        hintStyle: TextStyle(color: Colors.white38),
                        border: InputBorder.none,
                        suffixIcon: Icon(Icons.search, color: Colors.white54, size: 20),
                      ),
                      onChanged: (v) => setState(() => _search = v),
                    ),
                  ),
                ),
              ],
            ),
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Row(
              children: [
                for (final t in tabs)
                  InkWell(
                    onTap: () {
                      setState(() {
                        _pickTab = t.$1;
                        _subTab = 0;
                      });
                      if (t.$1 == 1) _loadInstalledApps();
                      if (t.$1 == 4) _loadPhotos();
                      if (t.$1 == 5) _loadSongs();
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 14),
                      decoration: BoxDecoration(
                        border: Border(
                          bottom: BorderSide(
                            color: _pickTab == t.$1 ? const Color(0xFF16C76B) : Colors.transparent,
                            width: 2.5,
                          ),
                        ),
                      ),
                      child: Text(
                        t.$2,
                        style: TextStyle(
                          color: _pickTab == t.$1 ? const Color(0xFF16C76B) : Colors.white70,
                          fontWeight: _pickTab == t.$1 ? FontWeight.bold : FontWeight.w500,
                          fontSize: 14,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const Divider(color: Colors.white12, height: 1),
          Expanded(
            child: switch (_pickTab) {
              0 => _buildHistoryTab(),
              1 => _buildAppsTab(q),
              2 => _buildVideosTab(q),
              3 => _buildFilesTab(),
              4 => _buildPhotosTab(q),
              _ => _buildSongsTab(q),
            },
          ),
          Container(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
            decoration: const BoxDecoration(
              color: Color(0xFF0E1420),
              border: Border(top: BorderSide(color: Colors.white12)),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Container(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(borderRadius: BorderRadius.circular(24), border: Border.all(color: Colors.white24)),
                    child: Text('${_selectedPaths.length} SELECTED', style: const TextStyle(color: Colors.white70, fontWeight: FontWeight.bold)),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF16C76B),
                      padding: const EdgeInsets.symmetric(vertical: 13),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
                    ),
                    onPressed: _selectedPaths.isEmpty
                        ? null
                        : () {
                            if (_peerUrl.isNotEmpty && _activeItems.isNotEmpty) {
                              _sendSelectedToUrl(_peerUrl);
                            } else {
                              _promptConnectAndSend();
                            }
                          },
                    child: const Text('NEXT', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildVideosTab(String q) {
    final allVids = widget.allVideos
        .where((v) => !LibraryService.isVaultedPath(v.path))
        .where((v) => q.isEmpty || v.displayName.toLowerCase().contains(q))
        .toList()
      ..sort((a, b) => b.modifiedMs.compareTo(a.modifiedMs));
    final vids = (_subTab == 1 && _openedVideoFolder != null)
        ? allVids.where((v) => v.folderName == _openedVideoFolder).toList()
        : allVids;
    if (_subTab == 1 && _openedVideoFolder == null) {
      final map = <String, List<VideoFileItem>>{};
      for (final v in allVids) {
        map.putIfAbsent(v.folderName, () => []).add(v);
      }
      final keys = map.keys.toList()..sort();
      return Column(
        children: [
          _subToggle('Videos', 'Folders'),
          Expanded(
            child: ListView.builder(
              itemCount: keys.length,
              itemBuilder: (_, idx) {
                final k = keys[idx];
                final items = map[k]!;
                final paths = items.map((e) => e.path).toList();
                final allSel = paths.every(_selectedPaths.contains);
                return ListTile(
                  leading: const Icon(Icons.folder_rounded, color: Color(0xFFFACC15), size: 38),
                  title: Text('$k (${items.length})', style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w500)),
                  trailing: InkWell(
                    borderRadius: BorderRadius.circular(20),
                    onTap: () => setState(() => allSel ? _selectedPaths.removeAll(paths) : _selectedPaths.addAll(paths)),
                    child: Padding(padding: const EdgeInsets.all(6), child: _selectCircle(allSel)),
                  ),
                  onTap: () => setState(() => _openedVideoFolder = k),
                );
              },
            ),
          ),
        ],
      );
    }

    return Column(
      children: [
        _subToggle('Videos', 'Folders'),
        if (_subTab == 1 && _openedVideoFolder != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 2, 12, 0),
            child: Row(
              children: [
                IconButton(
                  icon: const Icon(Icons.arrow_back_rounded, color: Colors.white, size: 20),
                  onPressed: () => setState(() => _openedVideoFolder = null),
                ),
                Text(_openedVideoFolder!, style: const TextStyle(color: Color(0xFF16C76B), fontWeight: FontWeight.bold, fontSize: 14)),
              ],
            ),
          ),
        _selectAllHeader(
          _subTab == 1 && _openedVideoFolder != null ? 'Inside (${vids.length})' : 'Recent Videos (${vids.length})',
          vids.map((e) => e.path).toList(),
        ),
        Expanded(
          child: vids.isEmpty
              ? const Center(child: Text('No videos found', style: TextStyle(color: Colors.white54)))
              : ListView.builder(
                  itemCount: vids.length,
                  itemBuilder: (_, idx) {
                    final v = vids[idx];
                    final sel = _selectedPaths.contains(v.path);
                    final hasThumb = v.thumbPath.isNotEmpty && File(v.thumbPath).existsSync();
                    return InkWell(
                      onTap: () => setState(() => sel ? _selectedPaths.remove(v.path) : _selectedPaths.add(v.path)),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                        child: Row(
                          children: [
                            ClipRRect(
                              borderRadius: BorderRadius.circular(8),
                              child: SizedBox(
                                width: 92,
                                height: 56,
                                child: Stack(
                                  fit: StackFit.expand,
                                  children: [
                                    hasThumb
                                        ? Image.file(File(v.thumbPath), fit: BoxFit.cover)
                                        : Container(color: const Color(0xFF1A2232), child: const Icon(Icons.movie_rounded, color: Colors.white38)),
                                    Positioned(
                                      left: 4,
                                      bottom: 4,
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                                        decoration: BoxDecoration(color: Colors.black87, borderRadius: BorderRadius.circular(3)),
                                        child: Text(_fmtDur(v.durationMs), style: const TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.w600)),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(v.displayName, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w500)),
                                  const SizedBox(height: 3),
                                  Text(v.sizeLabel, style: const TextStyle(color: Colors.white54, fontSize: 12)),
                                ],
                              ),
                            ),
                            const SizedBox(width: 10),
                            _selectCircle(sel),
                          ],
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildAppsTab(String q) {
    if (_loadingApps) return const Center(child: CircularProgressIndicator(color: Color(0xFF16C76B)));
    final list = _apps.where((a) => q.isEmpty || a.name.toLowerCase().contains(q)).toList();
    return Column(
      children: [
        _selectAllHeader('Apps (${list.length})', list.map((e) => e.apkPath).toList()),
        Expanded(
          child: list.isEmpty
              ? const Center(child: Text('No apps found', style: TextStyle(color: Colors.white54)))
              : GridView.builder(
                  padding: const EdgeInsets.all(10),
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 4,
                    childAspectRatio: 0.72,
                    crossAxisSpacing: 8,
                    mainAxisSpacing: 10,
                  ),
                  itemCount: list.length,
                  itemBuilder: (_, idx) {
                    final a = list[idx];
                    final sel = _selectedPaths.contains(a.apkPath);
                    return InkWell(
                      onTap: () => setState(() => sel ? _selectedPaths.remove(a.apkPath) : _selectedPaths.add(a.apkPath)),
                      child: Column(
                        children: [
                          Stack(
                            children: [
                              ClipRRect(
                                borderRadius: BorderRadius.circular(14),
                                child: SizedBox(
                                  width: 56,
                                  height: 56,
                                  child: a.iconBytes != null
                                      ? Image.memory(a.iconBytes!, fit: BoxFit.cover)
                                      : Container(color: const Color(0xFF1A2232), child: const Icon(Icons.android_rounded, color: Color(0xFF16C76B), size: 32)),
                                ),
                              ),
                              Positioned(right: 0, bottom: 0, child: _selectCircle(sel)),
                            ],
                          ),
                          const SizedBox(height: 5),
                          Text(a.name, maxLines: 1, overflow: TextOverflow.ellipsis, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white, fontSize: 11.5)),
                          Text(_fmtBytes(a.sizeBytes), style: const TextStyle(color: Colors.white54, fontSize: 10)),
                        ],
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildPhotosTab(String q) {
    if (_loadingPhotos) return const Center(child: CircularProgressIndicator(color: Color(0xFF16C76B)));
    final list = _photos
        .where((p) => q.isEmpty || p.name.toLowerCase().contains(q))
        .where((p) => _openedPhotoFolder == null || _subTab == 1 || p.folderName == _openedPhotoFolder)
        .toList();
    if (_subTab == 1) {
      final map = <String, List<_SimpleMediaEntry>>{};
      for (final p in list) {
        map.putIfAbsent(p.folderName, () => []).add(p);
      }
      final keys = map.keys.toList()..sort();
      return Column(
        children: [
          _subToggle('Photos', 'Albums'),
          Expanded(
            child: ListView.builder(
              itemCount: keys.length,
              itemBuilder: (_, idx) {
                final k = keys[idx];
                final items = map[k]!;
                final paths = items.map((e) => e.path).toList();
                final allSel = paths.every(_selectedPaths.contains);
                return ListTile(
                  leading: ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: SizedBox(width: 48, height: 48, child: Image.file(File(items.first.path), fit: BoxFit.cover, cacheWidth: 160)),
                  ),
                  title: Text('$k (${items.length})', style: const TextStyle(color: Colors.white)),
                  trailing: InkWell(
                    borderRadius: BorderRadius.circular(20),
                    onTap: () => setState(() => allSel ? _selectedPaths.removeAll(paths) : _selectedPaths.addAll(paths)),
                    child: Padding(padding: const EdgeInsets.all(6), child: _selectCircle(allSel)),
                  ),
                  onTap: () => setState(() {
                    _openedPhotoFolder = k;
                    _subTab = 0;
                  }),
                );
              },
            ),
          ),
        ],
      );
    }

    return Column(
      children: [
        _subToggle('Photos', 'Albums'),
        _selectAllHeader('Photos (${list.length})', list.map((e) => e.path).toList()),
        Expanded(
          child: list.isEmpty
              ? const Center(child: Text('No photos found', style: TextStyle(color: Colors.white54)))
              : GridView.builder(
                  padding: const EdgeInsets.all(6),
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: 3, crossAxisSpacing: 4, mainAxisSpacing: 4),
                  itemCount: list.length,
                  itemBuilder: (_, idx) {
                    final p = list[idx];
                    final sel = _selectedPaths.contains(p.path);
                    return InkWell(
                      onTap: () => setState(() => sel ? _selectedPaths.remove(p.path) : _selectedPaths.add(p.path)),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          Image.file(File(p.path), fit: BoxFit.cover, cacheWidth: 260),
                          Positioned(right: 6, bottom: 6, child: _selectCircle(sel)),
                        ],
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildSongsTab(String q) {
    if (_loadingSongs) return const Center(child: CircularProgressIndicator(color: Color(0xFF16C76B)));
    final list = _songs
        .where((s) => q.isEmpty || s.name.toLowerCase().contains(q))
        .where((s) => _openedSongFolder == null || _subTab == 1 || s.folderName == _openedSongFolder)
        .toList();
    if (_subTab == 1) {
      final map = <String, List<_SimpleMediaEntry>>{};
      for (final s in list) {
        map.putIfAbsent(s.folderName, () => []).add(s);
      }
      final keys = map.keys.toList()..sort();
      return Column(
        children: [
          _subToggle('Songs', 'Folders'),
          Expanded(
            child: ListView.builder(
              itemCount: keys.length,
              itemBuilder: (_, idx) {
                final k = keys[idx];
                final items = map[k]!;
                final paths = items.map((e) => e.path).toList();
                final allSel = paths.every(_selectedPaths.contains);
                return ListTile(
                  leading: const Icon(Icons.folder_rounded, color: Color(0xFFFACC15), size: 36),
                  title: Text('$k (${items.length})', style: const TextStyle(color: Colors.white)),
                  trailing: InkWell(
                    borderRadius: BorderRadius.circular(20),
                    onTap: () => setState(() => allSel ? _selectedPaths.removeAll(paths) : _selectedPaths.addAll(paths)),
                    child: Padding(padding: const EdgeInsets.all(6), child: _selectCircle(allSel)),
                  ),
                  onTap: () => setState(() {
                    _openedSongFolder = k;
                    _subTab = 0;
                  }),
                );
              },
            ),
          ),
        ],
      );
    }

    return Column(
      children: [
        _subToggle('Songs', 'Folders'),
        _selectAllHeader('Songs (${list.length})', list.map((e) => e.path).toList()),
        Expanded(
          child: list.isEmpty
              ? const Center(child: Text('No songs found', style: TextStyle(color: Colors.white54)))
              : ListView.builder(
                  itemCount: list.length,
                  itemBuilder: (_, idx) {
                    final s = list[idx];
                    final sel = _selectedPaths.contains(s.path);
                    return ListTile(
                      leading: Container(
                        width: 44,
                        height: 44,
                        decoration: BoxDecoration(color: const Color(0xFF7C3AED), borderRadius: BorderRadius.circular(10)),
                        child: const Icon(Icons.music_note_rounded, color: Colors.white),
                      ),
                      title: Text(s.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white)),
                      subtitle: Text(_fmtBytes(s.sizeBytes), style: const TextStyle(color: Colors.white54, fontSize: 12)),
                      trailing: _selectCircle(sel),
                      onTap: () => setState(() => sel ? _selectedPaths.remove(s.path) : _selectedPaths.add(s.path)),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildFilesTab() {
    final usedRatio = _totalBytes > 0 ? ((_totalBytes - _freeBytes) / _totalBytes).clamp(0.0, 1.0) : 0.0;
    Future<void> pickAny() async {
      final picked = await FilePicker.pickFiles();
      if (picked.isNotEmpty && mounted) {
        setState(() {
          for (final f in picked) {
            if (f.path != null && f.path!.isNotEmpty) _selectedPaths.add(f.path!);
          }
        });
      }
    }

    return ListView(
      padding: const EdgeInsets.symmetric(vertical: 8),
      children: [
        ListTile(
          leading: const CircleAvatar(backgroundColor: Color(0xFF1E293B), child: Icon(Icons.phone_android_rounded, color: Colors.white70)),
          title: const Text('Internal Storage', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
          subtitle: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SizedBox(height: 4),
              Text(
                _totalBytes > 0 ? 'Available: ${_fmtBytes(_freeBytes)} / ${_fmtBytes(_totalBytes)}' : 'Tap to browse all files',
                style: const TextStyle(color: Colors.white54, fontSize: 12),
              ),
              const SizedBox(height: 5),
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(value: usedRatio, minHeight: 4, backgroundColor: Colors.white12, color: const Color(0xFF16C76B)),
              ),
            ],
          ),
          onTap: pickAny,
        ),
        const Divider(color: Colors.white12, height: 16),
        ListTile(
          leading: const CircleAvatar(backgroundColor: Color(0xFF2563EB), child: Icon(Icons.description_rounded, color: Colors.white, size: 20)),
          title: const Text('Documents', style: TextStyle(color: Colors.white)),
          subtitle: const Text('doc, ppt, xls, wps, etc.', style: TextStyle(color: Colors.white54, fontSize: 12)),
          onTap: pickAny,
        ),
        ListTile(
          leading: const CircleAvatar(backgroundColor: Color(0xFFEC4899), child: Icon(Icons.menu_book_rounded, color: Colors.white, size: 20)),
          title: const Text('Ebooks', style: TextStyle(color: Colors.white)),
          subtitle: const Text('pdf, txt, mobi, epub, etc.', style: TextStyle(color: Colors.white54, fontSize: 12)),
          onTap: pickAny,
        ),
        ListTile(
          leading: const CircleAvatar(backgroundColor: Color(0xFF06B6D4), child: Icon(Icons.archive_rounded, color: Colors.white, size: 20)),
          title: const Text('Archives', style: TextStyle(color: Colors.white)),
          subtitle: const Text('zip, rar, iso, 7z, etc.', style: TextStyle(color: Colors.white54, fontSize: 12)),
          onTap: pickAny,
        ),
        ListTile(
          leading: const CircleAvatar(backgroundColor: Color(0xFFF97316), child: Icon(Icons.insert_drive_file_rounded, color: Colors.white, size: 20)),
          title: const Text('Large files', style: TextStyle(color: Colors.white)),
          subtitle: const Text('files > 50MB', style: TextStyle(color: Colors.white54, fontSize: 12)),
          onTap: pickAny,
        ),
      ],
    );
  }

  Widget _buildHistoryTab() {
    if (_history.isEmpty) {
      return const Center(child: Text('No transfer history yet', style: TextStyle(color: Colors.white54)));
    }
    return ListView.builder(
      itemCount: _history.length,
      itemBuilder: (_, idx) => ListTile(
        leading: const Icon(Icons.check_circle_rounded, color: Color(0xFF16C76B)),
        title: Text(_history[idx], style: const TextStyle(color: Colors.white, fontSize: 14)),
      ),
    );
  }

  Widget _buildReceiveWait() {
    final url = 'http://$_localIp:$_serverPort';
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xFF0E74E8), Color(0xFF0B192C)],
        ),
      ),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 10, 12, 6),
            child: Row(
              children: [
                IconButton(icon: const Icon(Icons.arrow_back_rounded, color: Colors.white), onPressed: _completeAndClose),
                const Expanded(child: Text('Waiting for sender...', style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold))),
                const Chip(backgroundColor: Colors.white12, label: Text('Wi-Fi Direct', style: TextStyle(color: Colors.white, fontSize: 11))),
              ],
            ),
          ),
          const Spacer(),
          Container(
            margin: const EdgeInsets.symmetric(horizontal: 24),
            padding: const EdgeInsets.all(22),
            decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(20)),
            child: Column(
              children: [
                QrImageView(
                  data: url,
                  version: QrVersions.auto,
                  size: 190,
                  backgroundColor: Colors.white,
                ),
                const SizedBox(height: 8),
                const Text('Sender scans this QR or opens link:', style: TextStyle(color: Colors.black54, fontSize: 12)),
                const SizedBox(height: 6),
                SelectableText(url, style: const TextStyle(color: Color(0xFF0E74E8), fontSize: 20, fontWeight: FontWeight.bold)),
                const SizedBox(height: 12),
                FilledButton.icon(
                  style: FilledButton.styleFrom(backgroundColor: const Color(0xFF0E74E8)),
                  onPressed: () {
                    Clipboard.setData(ClipboardData(text: url));
                    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Link copied!')));
                  },
                  icon: const Icon(Icons.copy_rounded, size: 18),
                  label: const Text('Copy Link'),
                ),
                const SizedBox(height: 10),
                SwitchListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Fast mode', style: TextStyle(color: Colors.black87, fontWeight: FontWeight.w600)),
                  value: _fastMode,
                  onChanged: (v) => setState(() => _fastMode = v),
                ),
              ],
            ),
          ),
          const Spacer(),
          Text(
            _totalBytes > 0 ? 'Internal Storage: ${_fmtBytes(_freeBytes)} / ${_fmtBytes(_totalBytes)}' : 'Saves to $_receiveDir',
            style: const TextStyle(color: Colors.white70, fontSize: 12),
          ),
          const SizedBox(height: 18),
        ],
      ),
    );
  }

  Widget _buildTransferring() {
    final pct = (_overallProgress * 100).round();
    final etaLabel = _allDone ? '0.0' : _etaSec.toStringAsFixed(1);
    return Container(
      color: const Color(0xFF0A0D12),
      child: Column(
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(8, 10, 14, 10),
            color: const Color(0xFF16C76B),
            child: Row(
              children: [
                IconButton(icon: const Icon(Icons.close_rounded, color: Colors.white), onPressed: _completeAndClose),
                Expanded(
                  child: Text(_allDone ? 'Transfer Complete!' : 'Transferring... $pct%', style: const TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold)),
                ),
                const Icon(Icons.swap_vert_rounded, color: Colors.white),
              ],
            ),
          ),
          Container(
            height: 54,
            width: double.infinity,
            decoration: const BoxDecoration(gradient: LinearGradient(colors: [Color(0xFFDCE729), Color(0xFFF5A623)])),
            padding: const EdgeInsets.symmetric(horizontal: 18),
            child: Row(
              children: [
                Text('${_speedMbps.toStringAsFixed(1)} MB/s', style: const TextStyle(color: Colors.white, fontSize: 22, fontWeight: FontWeight.bold)),
                const Spacer(),
                Text(etaLabel, style: const TextStyle(color: Colors.white, fontSize: 24, fontWeight: FontWeight.bold)),
                const SizedBox(width: 6),
                const Text('Sec\nLeft', style: TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w600, height: 1.05)),
              ],
            ),
          ),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.all(14),
              itemCount: _activeItems.length,
              itemBuilder: (_, idx) {
                final it = _activeItems[idx];
                return Card(
                  color: const Color(0xFF141B29),
                  margin: const EdgeInsets.only(bottom: 10),
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(
                              it.canceled
                                  ? Icons.cancel_rounded
                                  : (it.direction == 'SEND' ? Icons.upload_rounded : Icons.download_rounded),
                              color: it.canceled
                                  ? const Color(0xFFFF3B5C)
                                  : (it.done ? const Color(0xFF16C76B) : const Color(0xFF38BDF8)),
                            ),
                            const SizedBox(width: 8),
                            Expanded(child: Text(it.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600))),
                            Text(
                              it.canceled ? 'CANCELED' : (it.done ? 'DONE' : '${(it.progress * 100).round()}%'),
                              style: TextStyle(
                                color: it.canceled
                                    ? const Color(0xFFFF3B5C)
                                    : (it.done ? const Color(0xFF16C76B) : Colors.white70),
                                fontWeight: FontWeight.bold,
                                fontSize: 12,
                              ),
                            ),
                            if (!it.done && !it.canceled)
                              IconButton(
                                tooltip: 'Cancel file',
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.only(left: 6),
                                constraints: const BoxConstraints(),
                                icon: const Icon(Icons.close_rounded, color: Color(0xFFFF3B5C), size: 20),
                                onPressed: () => setState(() => it.canceled = true),
                              ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text('${_fmtBytes(it.transferred)} / ${_fmtBytes(it.size)}', style: const TextStyle(color: Colors.white54, fontSize: 12)),
                        const SizedBox(height: 6),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(4),
                          child: LinearProgressIndicator(value: it.progress, minHeight: 5, backgroundColor: Colors.white12, color: const Color(0xFF16C76B)),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            child: Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: const Color(0xFF16C76B),
                      side: const BorderSide(color: Color(0xFF16C76B)),
                      padding: const EdgeInsets.symmetric(vertical: 13),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
                    ),
                    onPressed: () => setState(() => _mode = 'send_pick'),
                    icon: const Icon(Icons.send_rounded, size: 18),
                    label: const Text('Send Files', style: TextStyle(fontWeight: FontWeight.bold)),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF16C76B),
                      padding: const EdgeInsets.symmetric(vertical: 13),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
                    ),
                    onPressed: _completeAndClose,
                    icon: const Icon(Icons.check_circle_rounded, size: 18),
                    label: const Text('Complete', style: TextStyle(fontWeight: FontWeight.bold)),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _QrScanPage extends StatefulWidget {
  const _QrScanPage();

  @override
  State<_QrScanPage> createState() => _QrScanPageState();
}

class _QrScanPageState extends State<_QrScanPage> with SingleTickerProviderStateMixin {
  final MobileScannerController _camCtrl = MobileScannerController();
  late final AnimationController _laserCtrl;
  bool _popped = false;
  bool _matched = false;
  bool _torchOn = false;

  @override
  void initState() {
    super.initState();
    _laserCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1800),
    )..repeat(reverse: true);
  }

  @override
  void dispose() {
    _laserCtrl.dispose();
    _camCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const boxSize = 256.0;
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          MobileScanner(
            controller: _camCtrl,
            onDetect: (capture) {
              if (_popped) return;
              for (final b in capture.barcodes) {
                final raw = b.rawValue;
                if (raw != null && raw.startsWith('http')) {
                  _popped = true;
                  HapticFeedback.mediumImpact();
                  setState(() => _matched = true);
                  Future.delayed(const Duration(milliseconds: 550), () {
                    if (mounted) Navigator.pop(context, raw);
                  });
                  return;
                }
              }
            },
          ),
          // Dark overlay with centered cutout
          CustomPaint(
            size: MediaQuery.of(context).size,
            painter: _QrOverlayPainter(
              boxSize: boxSize,
              accent: _matched ? const Color(0xFF16C76B) : const Color(0xFF00D4FF),
            ),
          ),
          // Animated laser line inside scan box
          if (!_matched)
            Center(
              child: SizedBox(
                width: boxSize - 24,
                height: boxSize - 24,
                child: AnimatedBuilder(
                  animation: _laserCtrl,
                  builder: (_, __) => Align(
                    alignment: Alignment(0, -1 + (_laserCtrl.value * 2)),
                    child: Container(
                      height: 3,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(2),
                        gradient: const LinearGradient(
                          colors: [Colors.transparent, Color(0xFF00D4FF), Color(0xFF16C76B), Colors.transparent],
                        ),
                        boxShadow: const [
                          BoxShadow(color: Color(0xAA00D4FF), blurRadius: 10, spreadRadius: 1),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          if (_matched)
            const Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.check_circle_rounded, color: Color(0xFF16C76B), size: 68),
                  SizedBox(height: 8),
                  Text('QR Matched! Connecting...', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 16)),
                ],
              ),
            ),
          // Top bar
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              child: Row(
                children: [
                  IconButton(
                    icon: const Icon(Icons.arrow_back_rounded, color: Colors.white),
                    onPressed: () => Navigator.pop(context),
                  ),
                  const Expanded(
                    child: Text('Scan Receiver QR', style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold)),
                  ),
                  IconButton(
                    icon: Icon(_torchOn ? Icons.flash_on_rounded : Icons.flash_off_rounded, color: _torchOn ? const Color(0xFFFACC15) : Colors.white),
                    onPressed: () async {
                      await _camCtrl.toggleTorch();
                      setState(() => _torchOn = !_torchOn);
                    },
                  ),
                ],
              ),
            ),
          ),
          // Bottom hint + Manual IP fallback button
          Positioned(
            left: 24,
            right: 24,
            bottom: 36,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  _matched
                      ? 'Connected!'
                      : 'Align the receiver QR code inside the box to connect',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white70, fontSize: 14, fontWeight: FontWeight.w500),
                ),
                const SizedBox(height: 14),
                if (!_matched)
                  OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.white,
                      side: const BorderSide(color: Colors.white38),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
                      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                    ),
                    onPressed: () => Navigator.pop(context, '__MANUAL__'),
                    icon: const Icon(Icons.keyboard_rounded, size: 18),
                    label: const Text('Enter IP Manually'),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _QrOverlayPainter extends CustomPainter {
  _QrOverlayPainter({required this.boxSize, required this.accent});

  final double boxSize;
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Rect.fromCenter(
      center: Offset(size.width / 2, size.height / 2),
      width: boxSize,
      height: boxSize,
    );
    final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(18));
    final path = Path()
      ..addRect(Rect.fromLTWH(0, 0, size.width, size.height))
      ..addRRect(rrect)
      ..fillType = PathFillType.evenOdd;
    canvas.drawPath(path, Paint()..color = Colors.black.withValues(alpha: 0.62));

    final p = Paint()
      ..color = accent
      ..strokeWidth = 4.5
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;
    const c = 30.0;
    // Top-left
    canvas.drawLine(Offset(rect.left, rect.top + c), Offset(rect.left, rect.top + 10), p);
    canvas.drawLine(Offset(rect.left + 10, rect.top), Offset(rect.left + c, rect.top), p);
    // Top-right
    canvas.drawLine(Offset(rect.right - c, rect.top), Offset(rect.right - 10, rect.top), p);
    canvas.drawLine(Offset(rect.right, rect.top + 10), Offset(rect.right, rect.top + c), p);
    // Bottom-left
    canvas.drawLine(Offset(rect.left, rect.bottom - c), Offset(rect.left, rect.bottom - 10), p);
    canvas.drawLine(Offset(rect.left + 10, rect.bottom), Offset(rect.left + c, rect.bottom), p);
    // Bottom-right
    canvas.drawLine(Offset(rect.right - c, rect.bottom), Offset(rect.right - 10, rect.bottom), p);
    canvas.drawLine(Offset(rect.right, rect.bottom - 10), Offset(rect.right, rect.bottom - c), p);
  }

  @override
  bool shouldRepaint(covariant _QrOverlayPainter old) => old.accent != accent;
}
