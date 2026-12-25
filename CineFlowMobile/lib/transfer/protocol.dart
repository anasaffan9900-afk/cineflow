import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// CineFlow Transfer Protocol v1.0 (`CFTP/1.0`)
///
/// Framing: `[4-byte big-endian uint32 length][UTF-8 JSON payload]`
/// After `FILE_ACCEPT`, raw binary bytes flow directly over the TCP socket
/// from `offset` to `fileSize` (zero JSON/base64 overhead, constant RAM).
class CftpProtocol {
  static const String version = 'CFTP/1.0';
  static const int defaultPort = 45454;
  static const List<int> fallbackPorts = [45454, 45456, 45458];
  static const int discoveryPort = 45455;
  static const int maxHeaderBytes = 1024 * 1024; // 1 MB
  static const int chunkBytes = 512 * 1024; // 512 KB streaming chunk

  // Control message types
  static const String pairReq = 'PAIR_REQ';
  static const String pairOk = 'PAIR_OK';
  static const String pairDeny = 'PAIR_DENY';
  static const String fileOffer = 'FILE_OFFER';
  static const String fileAccept = 'FILE_ACCEPT';
  static const String fileReject = 'FILE_REJECT';
  static const String complete = 'COMPLETE';
  static const String verified = 'VERIFIED';
  static const String cancel = 'CANCEL';
  static const String error = 'ERROR';

  static Uint8List encodeFrame(Map<String, dynamic> message) {
    final payload = utf8.encode(jsonEncode(message));
    if (payload.length > maxHeaderBytes) {
      throw const FormatException('CFTP header exceeds 1 MB limit');
    }
    final out = BytesBuilder(copy: false);
    final lenBuf = ByteData(4)..setUint32(0, payload.length, Endian.big);
    out.add(lenBuf.buffer.asUint8List());
    out.add(payload);
    return out.takeBytes();
  }

  static Future<void> writeFrame(
    Socket socket,
    Map<String, dynamic> message,
  ) async {
    socket.add(encodeFrame(message));
    await socket.flush();
  }

  static String generatePin() {
    final rng = Random.secure();
    return (100000 + rng.nextInt(900000)).toString();
  }

  static String generateToken() {
    final rng = Random.secure();
    final bytes = List<int>.generate(24, (_) => rng.nextInt(256));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  static String generateId() {
    final rng = Random.secure();
    final ts = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
    final r = rng.nextInt(0xFFFFFF).toRadixString(36).padLeft(5, '0');
    return '$ts-$r';
  }

  /// Strips traversal segments, separators, control chars, and reserved names.
  static String sanitizeFileName(String raw) {
    var name = raw.replaceAll('\u0000', '').trim();
    // Take basename across both POSIX and Windows separators
    name = name.replaceAll('\\', '/');
    if (name.contains('/')) {
      name = name.split('/').last;
    }
    name = name.replaceAll(RegExp(r'[<>:"|?*\x00-\x1F]'), '_');
    // Collapse leading dots and traversal artifacts
    while (name.contains('..')) {
      name = name.replaceAll('..', '.');
    }
    name = name.replaceAll(RegExp(r'^[.\s]+|[.\s]+$'), '');
    if (name.isEmpty) return 'received_file';

    // Guard Windows reserved device names
    final upperBase = name.split('.').first.toUpperCase();
    const reserved = {
      'CON',
      'PRN',
      'AUX',
      'NUL',
      'COM1',
      'COM2',
      'COM3',
      'COM4',
      'COM5',
      'COM6',
      'COM7',
      'COM8',
      'COM9',
      'LPT1',
      'LPT2',
      'LPT3',
      'LPT4',
      'LPT5',
      'LPT6',
      'LPT7',
      'LPT8',
      'LPT9',
    };
    if (reserved.contains(upperBase)) {
      name = '_$name';
    }
    if (name.length > 200) {
      final dot = name.lastIndexOf('.');
      if (dot > 0 && name.length - dot <= 16) {
        final ext = name.substring(dot);
        name = '${name.substring(0, 200 - ext.length)}$ext';
      } else {
        name = name.substring(0, 200);
      }
    }
    return name;
  }

  /// Returns a non-colliding file path (`file.mp4` → `file (1).mp4`).
  static File resolveUniqueFile(Directory dir, String safeName) {
    final direct = File('${dir.path}${Platform.pathSeparator}$safeName');
    if (!direct.existsSync()) return direct;
    final dot = safeName.lastIndexOf('.');
    final stem = dot > 0 ? safeName.substring(0, dot) : safeName;
    final ext = dot > 0 ? safeName.substring(dot) : '';
    var i = 1;
    while (true) {
      final candidate =
          File('${dir.path}${Platform.pathSeparator}$stem ($i)$ext');
      if (!candidate.existsSync()) return candidate;
      i++;
    }
  }

  /// Computes streaming SHA-256 of a file without loading it into RAM.
  static Future<String> computeFileSha256(
    File file, {
    int? maxBytes,
  }) async {
    final sink = _SingleDigestSink();
    final hasher = sha256.startChunkedConversion(sink);
    var remaining = maxBytes;
    await for (final chunk in file.openRead()) {
      if (remaining == null) {
        hasher.add(chunk);
      } else {
        if (remaining <= 0) break;
        if (chunk.length <= remaining) {
          hasher.add(chunk);
          remaining -= chunk.length;
        } else {
          hasher.add(chunk.sublist(0, remaining));
          remaining = 0;
          break;
        }
      }
    }
    hasher.close();
    return sink.value.toString();
  }

  static String guessMimeType(String fileName) {
    final ext = fileName.contains('.')
        ? fileName.split('.').last.toLowerCase()
        : '';
    switch (ext) {
      case 'mp4':
      case 'mkv':
      case 'mov':
      case 'avi':
      case 'webm':
        return 'video/$ext';
      case 'mp3':
      case 'm4a':
      case 'wav':
      case 'flac':
      case 'ogg':
        return 'audio/$ext';
      case 'jpg':
      case 'jpeg':
      case 'png':
      case 'webp':
      case 'gif':
        return 'image/$ext';
      case 'apk':
        return 'application/vnd.android.package-archive';
      case 'pdf':
        return 'application/pdf';
      case 'zip':
        return 'application/zip';
      default:
        return 'application/octet-stream';
    }
  }
}

/// Pull-based reader over a raw TCP [Socket] that supports cleanly switching
/// between framed JSON control messages and exact-length raw binary streams.
class SocketStreamReader {
  final StreamIterator<Uint8List> _iter;
  Uint8List _buf = Uint8List(0);
  int _offset = 0;
  bool _eof = false;

  SocketStreamReader(Socket socket) : _iter = StreamIterator<Uint8List>(socket);

  int get _available => _buf.length - _offset;

  Future<bool> _fill() async {
    if (_eof) return false;
    final hasNext = await _iter.moveNext();
    if (!hasNext) {
      _eof = true;
      return false;
    }
    _buf = _iter.current;
    _offset = 0;
    return true;
  }

  Future<Uint8List> readExact(int count) async {
    final out = Uint8List(count);
    var written = 0;
    while (written < count) {
      if (_available == 0) {
        final ok = await _fill();
        if (!ok) {
          throw const SocketException('Unexpected EOF while reading frame');
        }
      }
      final take = min(_available, count - written);
      out.setRange(written, written + take, _buf, _offset);
      _offset += take;
      written += take;
    }
    return out;
  }

  Future<Map<String, dynamic>> readFrame() async {
    final lenBytes = await readExact(4);
    final headerLen =
        ByteData.sublistView(lenBytes).getUint32(0, Endian.big);
    if (headerLen <= 0 || headerLen > CftpProtocol.maxHeaderBytes) {
      throw FormatException('Invalid CFTP header length: $headerLen');
    }
    final payload = await readExact(headerLen);
    return jsonDecode(utf8.decode(payload)) as Map<String, dynamic>;
  }

  /// Streams exactly [byteCount] raw bytes to [onChunk] without buffering the
  /// entire file in memory.
  Future<void> readRawStream(
    int byteCount,
    FutureOr<void> Function(Uint8List chunk) onChunk, {
    bool Function()? isCancelled,
  }) async {
    var remaining = byteCount;
    while (remaining > 0) {
      if (isCancelled?.call() == true) {
        throw const TransferCancelledException();
      }
      if (_available == 0) {
        final ok = await _fill();
        if (!ok) {
          throw const SocketException('Stream interrupted before completion');
        }
      }
      final take = min(_available, remaining);
      final slice = Uint8List.sublistView(_buf, _offset, _offset + take);
      _offset += take;
      remaining -= take;
      await onChunk(slice);
    }
  }

  Future<void> cancel() => _iter.cancel();
}

class TransferCancelledException implements Exception {
  const TransferCancelledException();

  @override
  String toString() => 'Transfer cancelled';
}

class _SingleDigestSink implements Sink<Digest> {
  Digest? _digest;

  Digest get value {
    final d = _digest;
    if (d == null) throw StateError('SHA-256 digest not finalized');
    return d;
  }

  @override
  void add(Digest data) {
    _digest = data;
  }

  @override
  void close() {}
}
