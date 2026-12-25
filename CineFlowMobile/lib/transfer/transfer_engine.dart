import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'discovery.dart';
import 'protocol.dart';
import 'transfer_models.dart';

/// Callback invoked on receiver before accepting an incoming file.
/// Return `true` to accept or `false` to reject.
typedef IncomingOfferHandler = Future<bool> Function(IncomingOffer offer);

/// Universal Offline Transfer Engine (`CFTP/1.0`).
///
/// Handles:
/// - TCP server & client streaming (constant RAM, safe for 4GB–10GB+ files)
/// - Fresh 6-digit PIN + random session token authentication
/// - Offset-based resume via `.cfpart` partial files
/// - Pause & cancel per transfer ID
/// - Streaming SHA-256 verification (atomic rename only on match)
/// - Duplicate-safe file naming (`movie (1).mkv`)
/// - Optional JSON history persistence
class TransferEngine {
  final String deviceId;
  final String deviceName;
  final String platform;
  final Directory receiveDir;
  final File? historyFile;
  final IncomingOfferHandler? onIncomingOffer;

  ServerSocket? _server;
  int _boundPort = 0;
  String _sessionPin = CftpProtocol.generatePin();
  final Set<String> _authorizedTokens = {};
  final Set<String> _cancelledIds = {};
  final Set<String> _pausedIds = {};
  final Map<String, TransferProgress> _active = {};
  final List<TransferHistoryEntry> _history = [];

  final _progressController =
      StreamController<Map<String, TransferProgress>>.broadcast();
  final _historyController =
      StreamController<List<TransferHistoryEntry>>.broadcast();

  TransferEngine({
    String? deviceId,
    required this.deviceName,
    required this.platform,
    required this.receiveDir,
    this.historyFile,
    this.onIncomingOffer,
  }) : deviceId = deviceId ?? CftpProtocol.generateId();

  bool get isRunning => _server != null;
  int get port => _boundPort;
  String get sessionPin => _sessionPin;
  Stream<Map<String, TransferProgress>> get progressStream =>
      _progressController.stream;
  Stream<List<TransferHistoryEntry>> get historyStream =>
      _historyController.stream;
  List<TransferHistoryEntry> get history => List.unmodifiable(_history);

  void regeneratePin() {
    _sessionPin = CftpProtocol.generatePin();
    _authorizedTokens.clear();
  }

  Future<PeerDevice?> buildLocalQrPeer() async {
    if (!isRunning) return null;
    final ip = await TransferDiscovery.getLocalIpv4();
    if (ip == null) return null;
    return PeerDevice(
      deviceId: deviceId,
      name: deviceName,
      platform: platform,
      ip: ip,
      port: _boundPort,
      pin: _sessionPin,
      lastSeen: DateTime.now(),
    );
  }

  Future<int> startServer({
    List<int> ports = CftpProtocol.fallbackPorts,
    InternetAddress? bindAddress,
    String? fixedPin,
  }) async {
    await stopServer();
    if (!receiveDir.existsSync()) {
      receiveDir.createSync(recursive: true);
    }
    await _loadHistory();
    if (fixedPin != null && fixedPin.isNotEmpty) {
      _sessionPin = fixedPin;
    } else {
      _sessionPin = CftpProtocol.generatePin();
    }
    final addr = bindAddress ?? InternetAddress.anyIPv4;
    ServerSocket? srv;
    Object? lastErr;
    for (final p in ports) {
      try {
        srv = await ServerSocket.bind(addr, p, shared: true);
        _boundPort = srv.port;
        break;
      } catch (e) {
        lastErr = e;
      }
    }
    if (srv == null) {
      throw SocketException('Could not bind CFTP server: $lastErr');
    }
    _server = srv;
    srv.listen(
      (socket) => unawaited(_handleClient(socket)),
      onError: (_) {},
    );
    return _boundPort;
  }

  Future<void> stopServer() async {
    final s = _server;
    _server = null;
    _boundPort = 0;
    await s?.close();
  }

  void cancelTransfer(String transferId) {
    _cancelledIds.add(transferId);
    _updateProgress(
      transferId,
      (p) => p.copyWith(status: TransferStatus.cancelled),
    );
  }

  void pauseTransfer(String transferId) {
    _pausedIds.add(transferId);
    _updateProgress(
      transferId,
      (p) => p.copyWith(status: TransferStatus.paused),
    );
  }

  // ==================== RECEIVER SIDE ====================

  Future<void> _handleClient(Socket socket) async {
    final reader = SocketStreamReader(socket);
    String? authedToken;
    String peerName = 'Unknown Device';
    String peerPlatform = 'unknown';

    try {
      while (true) {
        Map<String, dynamic> msg;
        try {
          msg = await reader.readFrame();
        } on SocketException {
          break;
        }
        final type = (msg['type'] ?? '').toString();

        if (type == CftpProtocol.pairReq) {
          final pin = (msg['pin'] ?? '').toString().trim();
          if (pin != _sessionPin) {
            await CftpProtocol.writeFrame(socket, {
              'type': CftpProtocol.pairDeny,
              'reason': 'Invalid pairing PIN',
            });
            break;
          }
          peerName = (msg['deviceName'] ?? 'CineFlow Device').toString();
          peerPlatform = (msg['platform'] ?? 'unknown').toString();
          authedToken = CftpProtocol.generateToken();
          _authorizedTokens.add(authedToken);
          await CftpProtocol.writeFrame(socket, {
            'type': CftpProtocol.pairOk,
            'token': authedToken,
            'deviceName': deviceName,
            'platform': platform,
            'maxChunkBytes': CftpProtocol.chunkBytes,
          });
          continue;
        }

        if (type == CftpProtocol.fileOffer) {
          final token = (msg['token'] ?? '').toString();
          if (token.isEmpty || !_authorizedTokens.contains(token)) {
            await CftpProtocol.writeFrame(socket, {
              'type': CftpProtocol.fileReject,
              'transferId': (msg['transferId'] ?? '').toString(),
              'reason': 'Unauthorized session token',
            });
            continue;
          }

          final transferId = (msg['transferId'] ?? CftpProtocol.generateId())
              .toString();
          final rawName = (msg['fileName'] ?? 'file.bin').toString();
          final safeName = CftpProtocol.sanitizeFileName(rawName);
          final fileSize = (msg['fileSize'] as num?)?.toInt() ?? 0;
          final expectedSha = (msg['sha256'] ?? '').toString().toLowerCase();
          final mimeType = (msg['mimeType'] ?? 'application/octet-stream')
              .toString();

          if (fileSize < 0) {
            await CftpProtocol.writeFrame(socket, {
              'type': CftpProtocol.fileReject,
              'transferId': transferId,
              'reason': 'Invalid file size',
            });
            continue;
          }

          final offer = IncomingOffer(
            transferId: transferId,
            senderName: peerName,
            senderPlatform: peerPlatform,
            fileName: safeName,
            fileSize: fileSize,
            mimeType: mimeType,
            sha256: expectedSha,
          );

          final accepted = onIncomingOffer == null
              ? true
              : await onIncomingOffer!(offer);
          if (!accepted) {
            _setProgress(
              TransferProgress(
                transferId: transferId,
                fileName: safeName,
                direction: TransferDirection.receive,
                status: TransferStatus.rejected,
                bytesTransferred: 0,
                totalBytes: fileSize,
              ),
            );
            await CftpProtocol.writeFrame(socket, {
              'type': CftpProtocol.fileReject,
              'transferId': transferId,
              'reason': 'Rejected by receiver',
            });
            continue;
          }

          await _receiveFileStream(
            socket: socket,
            reader: reader,
            transferId: transferId,
            safeName: safeName,
            fileSize: fileSize,
            expectedSha: expectedSha,
            peerName: peerName,
          );
          continue;
        }

        if (type == CftpProtocol.cancel) {
          final tid = (msg['transferId'] ?? '').toString();
          if (tid.isNotEmpty) _cancelledIds.add(tid);
          continue;
        }
      }
    } catch (_) {
      // Close cleanly on unexpected protocol errors.
    } finally {
      await reader.cancel();
      socket.destroy();
    }
  }

  Future<void> _receiveFileStream({
    required Socket socket,
    required SocketStreamReader reader,
    required String transferId,
    required String safeName,
    required int fileSize,
    required String expectedSha,
    required String peerName,
  }) async {
    _cancelledIds.remove(transferId);
    _pausedIds.remove(transferId);

    final partFile = File(
      '${receiveDir.path}${Platform.pathSeparator}$safeName.cfpart',
    );
    int offset = 0;
    if (partFile.existsSync()) {
      final existingLen = partFile.lengthSync();
      if (existingLen > 0 && existingLen <= fileSize) {
        offset = existingLen;
      } else {
        try {
          partFile.deleteSync();
        } catch (_) {}
      }
    }

    _setProgress(
      TransferProgress(
        transferId: transferId,
        fileName: safeName,
        direction: TransferDirection.receive,
        status: TransferStatus.transferring,
        bytesTransferred: offset,
        totalBytes: fileSize,
      ),
    );

    await CftpProtocol.writeFrame(socket, {
      'type': CftpProtocol.fileAccept,
      'transferId': transferId,
      'offset': offset,
    });

    final remaining = fileSize - offset;
    final sink = partFile.openWrite(
      mode: offset > 0 ? FileMode.append : FileMode.write,
    );
    final startedAt = DateTime.now();
    var receivedNow = 0;
    var lastEmit = DateTime.fromMillisecondsSinceEpoch(0);

    try {
      await reader.readRawStream(
        remaining,
        (chunk) async {
          if (_pausedIds.contains(transferId)) {
            throw const _TransferPausedException();
          }
          sink.add(chunk);
          receivedNow += chunk.length;
          final now = DateTime.now();
          if (now.difference(lastEmit).inMilliseconds >= 120 ||
              offset + receivedNow == fileSize) {
            lastEmit = now;
            final elapsedSec =
                now.difference(startedAt).inMicroseconds / 1000000.0;
            final speed = elapsedSec > 0 ? receivedNow / elapsedSec : 0.0;
            _updateProgress(
              transferId,
              (p) => p.copyWith(
                status: TransferStatus.transferring,
                bytesTransferred: offset + receivedNow,
                speedBytesPerSec: speed,
              ),
            );
          }
        },
        isCancelled: () => _cancelledIds.contains(transferId),
      );
      await sink.flush();
      await sink.close();
    } on TransferCancelledException {
      await sink.close();
      try {
        if (partFile.existsSync()) partFile.deleteSync();
      } catch (_) {}
      _updateProgress(
        transferId,
        (p) => p.copyWith(status: TransferStatus.cancelled),
      );
      return;
    } on _TransferPausedException {
      await sink.flush();
      await sink.close();
      _updateProgress(
        transferId,
        (p) => p.copyWith(
          status: TransferStatus.paused,
          bytesTransferred: offset + receivedNow,
        ),
      );
      return;
    } catch (e) {
      await sink.flush();
      await sink.close();
      _updateProgress(
        transferId,
        (p) => p.copyWith(status: TransferStatus.failed, error: e.toString()),
      );
      return;
    }

    // Read COMPLETE frame from sender
    final doneMsg = await reader.readFrame();
    final senderSha = (doneMsg['sha256'] ?? expectedSha)
        .toString()
        .toLowerCase();

    _updateProgress(
      transferId,
      (p) => p.copyWith(status: TransferStatus.verifying),
    );

    final actualSha = (await CftpProtocol.computeFileSha256(partFile))
        .toLowerCase();
    final hashOk = senderSha.isEmpty || actualSha == senderSha;

    if (!hashOk) {
      try {
        if (partFile.existsSync()) partFile.deleteSync();
      } catch (_) {}
      final err = 'SHA-256 mismatch (expected $senderSha, got $actualSha)';
      await CftpProtocol.writeFrame(socket, {
        'type': CftpProtocol.verified,
        'transferId': transferId,
        'ok': false,
        'error': err,
      });
      _updateProgress(
        transferId,
        (p) => p.copyWith(
          status: TransferStatus.failed,
          error: err,
          sha256Verified: false,
        ),
      );
      return;
    }

    final finalFile = CftpProtocol.resolveUniqueFile(receiveDir, safeName);
    await partFile.rename(finalFile.path);

    await CftpProtocol.writeFrame(socket, {
      'type': CftpProtocol.verified,
      'transferId': transferId,
      'ok': true,
      'savedPath': finalFile.path,
      'sha256': actualSha,
    });

    _updateProgress(
      transferId,
      (p) => p.copyWith(
        status: TransferStatus.completed,
        bytesTransferred: fileSize,
        savedPath: finalFile.path,
        sha256Verified: true,
      ),
    );

    await _addHistory(
      TransferHistoryEntry(
        transferId: transferId,
        fileName: finalFile.uri.pathSegments.last,
        fileSize: fileSize,
        direction: TransferDirection.receive,
        status: TransferStatus.completed,
        peerName: peerName,
        savedPath: finalFile.path,
        sha256: actualSha,
        sha256Verified: true,
        timestamp: DateTime.now(),
      ),
    );
  }

  // ==================== SENDER SIDE ====================

  /// Connects, authenticates via PIN, and streams [file] to [peer].
  /// Supports automatic offset resume if receiver already has a `.cfpart` file.
  Future<TransferProgress> sendFile({
    required PeerDevice peer,
    required File file,
    required String pin,
    String? transferId,
    Duration timeout = const Duration(seconds: 10),
    int maxRetries = 2,
  }) async {
    final tid = transferId ?? CftpProtocol.generateId();
    final safeName = CftpProtocol.sanitizeFileName(
      file.uri.pathSegments.isNotEmpty ? file.uri.pathSegments.last : 'file',
    );
    final fileSize = await file.length();
    final shaHex = await CftpProtocol.computeFileSha256(file);

    _cancelledIds.remove(tid);
    _pausedIds.remove(tid);
    _setProgress(
      TransferProgress(
        transferId: tid,
        fileName: safeName,
        direction: TransferDirection.send,
        status: TransferStatus.connecting,
        bytesTransferred: 0,
        totalBytes: fileSize,
      ),
    );

    Object? lastErr;
    for (var attempt = 0; attempt <= maxRetries; attempt++) {
      Socket? socket;
      SocketStreamReader? reader;
      try {
        socket = await Socket.connect(peer.ip, peer.port, timeout: timeout);
        reader = SocketStreamReader(socket);

        // 1. Authenticate
        await CftpProtocol.writeFrame(socket, {
          'type': CftpProtocol.pairReq,
          'deviceId': deviceId,
          'deviceName': deviceName,
          'platform': platform,
          'pin': pin.trim(),
          'version': CftpProtocol.version,
        });
        final pairResp = await reader.readFrame();
        if (pairResp['type'] != CftpProtocol.pairOk) {
          final reason = (pairResp['reason'] ?? 'Pairing denied').toString();
          final failed = TransferProgress(
            transferId: tid,
            fileName: safeName,
            direction: TransferDirection.send,
            status: TransferStatus.rejected,
            bytesTransferred: 0,
            totalBytes: fileSize,
            error: reason,
          );
          _setProgress(failed);
          return failed;
        }
        final token = (pairResp['token'] ?? '').toString();

        // 2. Offer file
        await CftpProtocol.writeFrame(socket, {
          'type': CftpProtocol.fileOffer,
          'token': token,
          'transferId': tid,
          'fileName': safeName,
          'fileSize': fileSize,
          'sha256': shaHex,
          'mimeType': CftpProtocol.guessMimeType(safeName),
        });

        final offerResp = await reader.readFrame();
        if (offerResp['type'] != CftpProtocol.fileAccept) {
          final reason = (offerResp['reason'] ?? 'Rejected').toString();
          final rejected = TransferProgress(
            transferId: tid,
            fileName: safeName,
            direction: TransferDirection.send,
            status: TransferStatus.rejected,
            bytesTransferred: 0,
            totalBytes: fileSize,
            error: reason,
          );
          _setProgress(rejected);
          return rejected;
        }

        final offset = (offerResp['offset'] as num?)?.toInt() ?? 0;
        var sentNow = 0;
        final startedAt = DateTime.now();
        var lastEmit = DateTime.fromMillisecondsSinceEpoch(0);

        _updateProgress(
          tid,
          (p) => p.copyWith(
            status: TransferStatus.transferring,
            bytesTransferred: offset,
          ),
        );

        // 3. Stream raw binary chunks from offset (constant memory)
        final raf = await file.open(mode: FileMode.read);
        try {
          await raf.setPosition(offset);
          while (offset + sentNow < fileSize) {
            if (_cancelledIds.contains(tid)) {
              await CftpProtocol.writeFrame(socket, {
                'type': CftpProtocol.cancel,
                'transferId': tid,
              });
              final cancelled = _active[tid]!.copyWith(
                status: TransferStatus.cancelled,
              );
              _setProgress(cancelled);
              return cancelled;
            }
            if (_pausedIds.contains(tid)) {
              final paused = _active[tid]!.copyWith(
                status: TransferStatus.paused,
                bytesTransferred: offset + sentNow,
              );
              _setProgress(paused);
              return paused;
            }
            final chunk = await raf.read(CftpProtocol.chunkBytes);
            if (chunk.isEmpty) break;
            socket.add(chunk);
            sentNow += chunk.length;
            final now = DateTime.now();
            if (now.difference(lastEmit).inMilliseconds >= 120 ||
                offset + sentNow >= fileSize) {
              await socket.flush();
              lastEmit = now;
              final elapsedSec =
                  now.difference(startedAt).inMicroseconds / 1000000.0;
              final speed = elapsedSec > 0 ? sentNow / elapsedSec : 0.0;
              _updateProgress(
                tid,
                (p) => p.copyWith(
                  status: TransferStatus.transferring,
                  bytesTransferred: offset + sentNow,
                  speedBytesPerSec: speed,
                ),
              );
            }
          }
          await socket.flush();
        } finally {
          await raf.close();
        }

        // 4. Send COMPLETE and await receiver SHA-256 verification
        await CftpProtocol.writeFrame(socket, {
          'type': CftpProtocol.complete,
          'transferId': tid,
          'bytesSent': fileSize,
          'sha256': shaHex,
        });

        _updateProgress(
          tid,
          (p) => p.copyWith(status: TransferStatus.verifying),
        );

        final verMsg = await reader.readFrame();
        final ok = verMsg['type'] == CftpProtocol.verified &&
            verMsg['ok'] == true;
        if (!ok) {
          final err = (verMsg['error'] ?? 'Verification failed').toString();
          final failed = _active[tid]!.copyWith(
            status: TransferStatus.failed,
            error: err,
            sha256Verified: false,
          );
          _setProgress(failed);
          return failed;
        }

        final done = _active[tid]!.copyWith(
          status: TransferStatus.completed,
          bytesTransferred: fileSize,
          savedPath: (verMsg['savedPath'] ?? '').toString(),
          sha256Verified: true,
        );
        _setProgress(done);

        await _addHistory(
          TransferHistoryEntry(
            transferId: tid,
            fileName: safeName,
            fileSize: fileSize,
            direction: TransferDirection.send,
            status: TransferStatus.completed,
            peerName: peer.name,
            savedPath: file.path,
            sha256: shaHex,
            sha256Verified: true,
            timestamp: DateTime.now(),
          ),
        );
        return done;
      } catch (e) {
        lastErr = e;
        if (_cancelledIds.contains(tid) || _pausedIds.contains(tid)) break;
        if (attempt < maxRetries) {
          await Future<void>.delayed(Duration(milliseconds: 300 * (attempt + 1)));
        }
      } finally {
        await reader?.cancel();
        socket?.destroy();
      }
    }

    final failed = TransferProgress(
      transferId: tid,
      fileName: safeName,
      direction: TransferDirection.send,
      status: _cancelledIds.contains(tid)
          ? TransferStatus.cancelled
          : TransferStatus.failed,
      bytesTransferred: _active[tid]?.bytesTransferred ?? 0,
      totalBytes: fileSize,
      error: lastErr?.toString(),
    );
    _setProgress(failed);
    return failed;
  }

  // ==================== HELPERS ====================

  void _setProgress(TransferProgress p) {
    _active[p.transferId] = p;
    if (!_progressController.isClosed) {
      _progressController.add(Map.unmodifiable(_active));
    }
  }

  void _updateProgress(
    String id,
    TransferProgress Function(TransferProgress) updater,
  ) {
    final cur = _active[id];
    if (cur == null) return;
    _setProgress(updater(cur));
  }

  Future<void> _loadHistory() async {
    final f = historyFile;
    if (f == null || !f.existsSync()) return;
    try {
      final raw = await f.readAsString();
      final list = jsonDecode(raw) as List<dynamic>;
      _history
        ..clear()
        ..addAll(
          list.map((e) => TransferHistoryEntry.fromJson(e as Map<String, dynamic>)),
        );
      if (!_historyController.isClosed) {
        _historyController.add(List.unmodifiable(_history));
      }
    } catch (_) {}
  }

  Future<void> _addHistory(TransferHistoryEntry entry) async {
    _history.insert(0, entry);
    if (_history.length > 200) {
      _history.removeRange(200, _history.length);
    }
    if (!_historyController.isClosed) {
      _historyController.add(List.unmodifiable(_history));
    }
    final f = historyFile;
    if (f != null) {
      try {
        await f.writeAsString(
          jsonEncode(_history.map((e) => e.toJson()).toList()),
        );
      } catch (_) {}
    }
  }

  Future<void> dispose() async {
    await stopServer();
    await _progressController.close();
    await _historyController.close();
  }
}

class _TransferPausedException implements Exception {
  const _TransferPausedException();
}
