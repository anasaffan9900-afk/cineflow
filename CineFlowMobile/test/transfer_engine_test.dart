import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cineflow_mobile/transfer/protocol.dart';
import 'package:cineflow_mobile/transfer/transfer_engine.dart';
import 'package:cineflow_mobile/transfer/transfer_models.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _randomBytes(int length, {int seed = 42}) {
  final rng = Random(seed);
  final data = Uint8List(length);
  for (var i = 0; i < length; i++) {
    data[i] = rng.nextInt(256);
  }
  return data;
}

void main() {
  group('CftpProtocol helpers', () {
    test('sanitizeFileName strips traversal and Windows reserved names', () {
      expect(CftpProtocol.sanitizeFileName('../../etc/passwd'), 'passwd');
      expect(CftpProtocol.sanitizeFileName(r'..\..\CON.txt'), '_CON.txt');
      expect(CftpProtocol.sanitizeFileName('bad:name*?.mp4'), 'bad_name__.mp4');
      expect(CftpProtocol.sanitizeFileName('   '), 'received_file');
    });

    test('PeerDevice QR payload round-trips cleanly', () {
      final peer = PeerDevice(
        deviceId: 'dev-1',
        name: 'RMX3870',
        platform: 'android',
        ip: '192.168.43.1',
        port: 45454,
        pin: '482910',
        lastSeen: DateTime.now(),
      );
      final parsed = PeerDevice.fromQrPayload(peer.qrPayload);
      expect(parsed, isNotNull);
      expect(parsed!.ip, '192.168.43.1');
      expect(parsed.port, 45454);
      expect(parsed.pin, '482910');
      expect(parsed.name, 'RMX3870');
      expect(PeerDevice.fromQrPayload('not-json'), isNull);
    });
  });

  group('TransferEngine TCP loopback', () {
    late Directory tempRoot;
    late Directory sendDir;
    late Directory recvDir;
    late TransferEngine receiver;
    late TransferEngine sender;
    late int port;
    late PeerDevice recvPeer;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('cftp_test_');
      sendDir = await Directory('${tempRoot.path}/send').create();
      recvDir = await Directory('${tempRoot.path}/recv').create();

      receiver = TransferEngine(
        deviceName: 'Test Receiver',
        platform: 'android',
        receiveDir: recvDir,
        historyFile: File('${tempRoot.path}/recv_history.json'),
      );
      sender = TransferEngine(
        deviceName: 'Test Sender',
        platform: 'windows',
        receiveDir: sendDir,
        historyFile: File('${tempRoot.path}/send_history.json'),
      );

      port = await receiver.startServer(
        ports: [0],
        bindAddress: InternetAddress.loopbackIPv4,
        fixedPin: '123456',
      );
      recvPeer = PeerDevice(
        deviceId: receiver.deviceId,
        name: receiver.deviceName,
        platform: receiver.platform,
        ip: '127.0.0.1',
        port: port,
        pin: '123456',
        lastSeen: DateTime.now(),
      );
    });

    tearDown(() async {
      await receiver.dispose();
      await sender.dispose();
      if (tempRoot.existsSync()) {
        tempRoot.deleteSync(recursive: true);
      }
    });

    test('streams multi-chunk file with SHA-256 verification', () async {
      final srcFile = File('${sendDir.path}/movie_sample.bin');
      final bytes = _randomBytes(1500 * 1024); // ~1.5 MB (> 2 chunks)
      await srcFile.writeAsBytes(bytes);

      final result = await sender.sendFile(
        peer: recvPeer,
        file: srcFile,
        pin: '123456',
      );

      expect(result.status, TransferStatus.completed);
      expect(result.sha256Verified, isTrue);
      expect(result.savedPath, isNotNull);

      final received = File(result.savedPath!);
      expect(received.existsSync(), isTrue);
      expect(await received.readAsBytes(), bytes);
      expect(receiver.history.length, 1);
      expect(sender.history.length, 1);
    });

    test('rejects wrong pairing PIN', () async {
      final srcFile = File('${sendDir.path}/secret.bin');
      await srcFile.writeAsBytes(_randomBytes(4096));

      final result = await sender.sendFile(
        peer: recvPeer,
        file: srcFile,
        pin: '999999',
      );

      expect(result.status, TransferStatus.rejected);
      expect(recvDir.listSync(), isEmpty);
    });

    test('resumes cleanly from existing .cfpart partial file', () async {
      final srcFile = File('${sendDir.path}/resume_test.bin');
      final bytes = _randomBytes(1200 * 1024, seed: 7);
      await srcFile.writeAsBytes(bytes);

      // Simulate interrupted transfer holding first 400 KB on receiver
      final partFile = File('${recvDir.path}/resume_test.bin.cfpart');
      await partFile.writeAsBytes(bytes.sublist(0, 400 * 1024));

      final result = await sender.sendFile(
        peer: recvPeer,
        file: srcFile,
        pin: '123456',
      );

      expect(result.status, TransferStatus.completed);
      expect(result.sha256Verified, isTrue);
      final finalFile = File('${recvDir.path}/resume_test.bin');
      expect(finalFile.existsSync(), isTrue);
      expect(partFile.existsSync(), isFalse);
      expect(await finalFile.readAsBytes(), bytes);
    });

    test('creates unique name on duplicate transfer without overwriting', () async {
      final srcFile = File('${sendDir.path}/clip.mp4');
      final bytes = _randomBytes(8192, seed: 9);
      await srcFile.writeAsBytes(bytes);

      final r1 = await sender.sendFile(peer: recvPeer, file: srcFile, pin: '123456');
      final r2 = await sender.sendFile(peer: recvPeer, file: srcFile, pin: '123456');

      expect(r1.status, TransferStatus.completed);
      expect(r2.status, TransferStatus.completed);
      expect(r1.savedPath, isNot(equals(r2.savedPath)));
      expect(File(r1.savedPath!).existsSync(), isTrue);
      expect(File(r2.savedPath!).existsSync(), isTrue);
      expect(r2.savedPath!.contains('clip (1).mp4'), isTrue);
    });

    test('honors receiver Reject callback', () async {
      final rejectRecvDir = await Directory('${tempRoot.path}/recv_rej').create();
      final rejectServer = TransferEngine(
        deviceName: 'Strict Receiver',
        platform: 'android',
        receiveDir: rejectRecvDir,
        onIncomingOffer: (_) async => false,
      );
      try {
        final rPort = await rejectServer.startServer(
          ports: [0],
          bindAddress: InternetAddress.loopbackIPv4,
          fixedPin: '654321',
        );
        final srcFile = File('${sendDir.path}/declined.bin');
        await srcFile.writeAsBytes(_randomBytes(2048));
        final res = await sender.sendFile(
          peer: PeerDevice(
            deviceId: 'strict',
            name: 'Strict Receiver',
            platform: 'android',
            ip: '127.0.0.1',
            port: rPort,
            lastSeen: DateTime.now(),
          ),
          file: srcFile,
          pin: '654321',
        );
        expect(res.status, TransferStatus.rejected);
        expect(rejectRecvDir.listSync(), isEmpty);
      } finally {
        await rejectServer.dispose();
      }
    });
  });
}
