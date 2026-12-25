import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

class UpdateManifest {
  final String host;
  final int port;
  final int sizeBytes;
  final String versionLabel;

  const UpdateManifest({
    required this.host,
    required this.port,
    required this.sizeBytes,
    required this.versionLabel,
  });
}

class ApkUpdater {
  static const int defaultPort = 8765;
  static const _channel = MethodChannel('cineflow/media');

  static Future<UpdateManifest?> probeHost(String host, {int port = defaultPort}) async {
    final clean = host.trim();
    if (clean.isEmpty) return null;
    final client = HttpClient()..connectionTimeout = const Duration(milliseconds: 650);
    try {
      final req = await client.getUrl(Uri.parse('http://$clean:$port/version.json'));
      final res = await req.close().timeout(const Duration(milliseconds: 900));
      if (res.statusCode != 200) return null;
      final txt = await res.transform(utf8.decoder).join();
      final data = jsonDecode(txt) as Map<String, dynamic>;
      return UpdateManifest(
        host: clean,
        port: port,
        sizeBytes: (data['size'] as num?)?.toInt() ?? 0,
        versionLabel: (data['version'] ?? 'Latest').toString(),
      );
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static Future<UpdateManifest?> autoDiscoverLaptop({String savedHost = ''}) async {
    if (savedHost.isNotEmpty) {
      final direct = await probeHost(savedHost);
      if (direct != null) return direct;
    }

    final prefixes = <String>{};
    try {
      final ifaces = await NetworkInterface.list(type: InternetAddressType.IPv4);
      for (final iface in ifaces) {
        for (final addr in iface.addresses) {
          final ip = addr.address;
          if (ip.startsWith('127.')) continue;
          final parts = ip.split('.');
          if (parts.length == 4) {
            prefixes.add('${parts[0]}.${parts[1]}.${parts[2]}');
          }
        }
      }
    } catch (_) {}

    // Also probe USB / Mobile Hotspot common gateway subnets if Wi-Fi gave none
    if (prefixes.isEmpty) {
      prefixes.addAll(['192.168.1', '192.168.0', '192.168.43']);
    }

    for (final p in prefixes) {
      final ips = <String>[for (var i = 1; i <= 254; i++) '$p.$i'];
      const chunk = 36;
      for (var i = 0; i < ips.length; i += chunk) {
        final end = (i + chunk < ips.length) ? i + chunk : ips.length;
        final batch = ips.sublist(i, end);
        final hits = await Future.wait(batch.map((ip) => probeHost(ip)));
        for (final hit in hits) {
          if (hit != null) return hit;
        }
      }
    }
    return null;
  }

  static Future<String> downloadAndInstall(
    UpdateManifest manifest,
    void Function(int received, int total) onProgress,
  ) async {
    final tmp = await getTemporaryDirectory();
    final outFile = File('${tmp.path}/CineFlow_Update.apk');
    if (outFile.existsSync()) {
      try {
        outFile.deleteSync();
      } catch (_) {}
    }

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final req = await client.getUrl(
        Uri.parse('http://${manifest.host}:${manifest.port}/CineFlow-MX-24fps.apk'),
      );
      final res = await req.close().timeout(const Duration(seconds: 60));
      if (res.statusCode != 200) {
        throw Exception('HTTP ${res.statusCode}');
      }
      final total = res.contentLength > 0 ? res.contentLength : manifest.sizeBytes;
      var received = 0;
      final sink = outFile.openWrite();
      await for (final chunk in res) {
        sink.add(chunk);
        received += chunk.length;
        onProgress(received, total);
      }
      await sink.flush();
      await sink.close();
    } finally {
      client.close(force: true);
    }

    return await _channel.invokeMethod<String>('installApk', {'path': outFile.path}) ?? 'error';
  }
}
