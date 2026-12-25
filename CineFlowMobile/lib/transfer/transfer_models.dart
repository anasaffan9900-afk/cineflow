import 'dart:convert';

/// Universal Offline Transfer Platform (`CFTP/1.0`) core models.
enum TransferDirection { send, receive }

enum TransferStatus {
  queued,
  waitingAccept,
  connecting,
  transferring,
  paused,
  verifying,
  completed,
  failed,
  cancelled,
  rejected,
}

class PeerDevice {
  final String deviceId;
  final String name;
  final String platform;
  final String ip;
  final int port;
  final String pin;
  final DateTime lastSeen;

  const PeerDevice({
    required this.deviceId,
    required this.name,
    required this.platform,
    required this.ip,
    required this.port,
    this.pin = '',
    required this.lastSeen,
  });

  String get qrPayload => jsonEncode({
        'proto': 'CFTP/1.0',
        'id': deviceId,
        'name': name,
        'platform': platform,
        'ip': ip,
        'port': port,
        'pin': pin,
      });

  static PeerDevice? fromQrPayload(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    try {
      final map = jsonDecode(trimmed) as Map<String, dynamic>;
      if (map['proto'] != 'CFTP/1.0') return null;
      final ip = (map['ip'] ?? '').toString().trim();
      final port = (map['port'] as num?)?.toInt() ?? 45454;
      if (ip.isEmpty || port <= 0 || port > 65535) return null;
      return PeerDevice(
        deviceId: (map['id'] ?? ip).toString(),
        name: (map['name'] ?? 'CineFlow Device').toString(),
        platform: (map['platform'] ?? 'unknown').toString(),
        ip: ip,
        port: port,
        pin: (map['pin'] ?? '').toString(),
        lastSeen: DateTime.now(),
      );
    } catch (_) {
      return null;
    }
  }

  Map<String, dynamic> toJson() => {
        'deviceId': deviceId,
        'name': name,
        'platform': platform,
        'ip': ip,
        'port': port,
        'pin': pin,
        'lastSeen': lastSeen.toIso8601String(),
      };
}

class IncomingOffer {
  final String transferId;
  final String senderName;
  final String senderPlatform;
  final String fileName;
  final int fileSize;
  final String mimeType;
  final String sha256;

  const IncomingOffer({
    required this.transferId,
    required this.senderName,
    required this.senderPlatform,
    required this.fileName,
    required this.fileSize,
    required this.mimeType,
    required this.sha256,
  });
}

class TransferProgress {
  final String transferId;
  final String fileName;
  final TransferDirection direction;
  final TransferStatus status;
  final int bytesTransferred;
  final int totalBytes;
  final double speedBytesPerSec;
  final String? savedPath;
  final String? error;
  final bool sha256Verified;

  const TransferProgress({
    required this.transferId,
    required this.fileName,
    required this.direction,
    required this.status,
    required this.bytesTransferred,
    required this.totalBytes,
    this.speedBytesPerSec = 0,
    this.savedPath,
    this.error,
    this.sha256Verified = false,
  });

  double get fraction =>
      totalBytes <= 0 ? 0.0 : (bytesTransferred / totalBytes).clamp(0.0, 1.0);

  double get speedMBps => speedBytesPerSec / (1024 * 1024);

  Duration? get eta {
    if (speedBytesPerSec <= 1 || bytesTransferred >= totalBytes) return null;
    final rem = (totalBytes - bytesTransferred) / speedBytesPerSec;
    return Duration(milliseconds: (rem * 1000).round());
  }

  TransferProgress copyWith({
    TransferStatus? status,
    int? bytesTransferred,
    int? totalBytes,
    double? speedBytesPerSec,
    String? savedPath,
    String? error,
    bool? sha256Verified,
  }) {
    return TransferProgress(
      transferId: transferId,
      fileName: fileName,
      direction: direction,
      status: status ?? this.status,
      bytesTransferred: bytesTransferred ?? this.bytesTransferred,
      totalBytes: totalBytes ?? this.totalBytes,
      speedBytesPerSec: speedBytesPerSec ?? this.speedBytesPerSec,
      savedPath: savedPath ?? this.savedPath,
      error: error ?? this.error,
      sha256Verified: sha256Verified ?? this.sha256Verified,
    );
  }
}

class TransferHistoryEntry {
  final String transferId;
  final String fileName;
  final int fileSize;
  final TransferDirection direction;
  final TransferStatus status;
  final String peerName;
  final String savedPath;
  final String sha256;
  final bool sha256Verified;
  final DateTime timestamp;

  const TransferHistoryEntry({
    required this.transferId,
    required this.fileName,
    required this.fileSize,
    required this.direction,
    required this.status,
    required this.peerName,
    required this.savedPath,
    required this.sha256,
    required this.sha256Verified,
    required this.timestamp,
  });

  Map<String, dynamic> toJson() => {
        'transferId': transferId,
        'fileName': fileName,
        'fileSize': fileSize,
        'direction': direction.name,
        'status': status.name,
        'peerName': peerName,
        'savedPath': savedPath,
        'sha256': sha256,
        'sha256Verified': sha256Verified,
        'timestamp': timestamp.toIso8601String(),
      };

  static TransferHistoryEntry fromJson(Map<String, dynamic> j) {
    return TransferHistoryEntry(
      transferId: (j['transferId'] ?? '').toString(),
      fileName: (j['fileName'] ?? '').toString(),
      fileSize: (j['fileSize'] as num?)?.toInt() ?? 0,
      direction: (j['direction'] == 'send')
          ? TransferDirection.send
          : TransferDirection.receive,
      status: TransferStatus.values.firstWhere(
        (s) => s.name == j['status'],
        orElse: () => TransferStatus.completed,
      ),
      peerName: (j['peerName'] ?? '').toString(),
      savedPath: (j['savedPath'] ?? '').toString(),
      sha256: (j['sha256'] ?? '').toString(),
      sha256Verified: j['sha256Verified'] == true,
      timestamp: DateTime.tryParse((j['timestamp'] ?? '').toString()) ??
          DateTime.now(),
    );
  }
}
