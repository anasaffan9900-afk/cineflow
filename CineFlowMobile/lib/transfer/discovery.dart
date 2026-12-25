import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'protocol.dart';
import 'transfer_models.dart';

/// Zero-internet UDP LAN discovery (port 45455).
/// Works on home Wi-Fi, office LAN, and phone hotspot without any hardcoded IP.
class TransferDiscovery {
  final String deviceId;
  final String deviceName;
  final String platform;
  final int discoveryPort;

  RawDatagramSocket? _socket;
  Timer? _beaconTimer;
  Timer? _pruneTimer;
  final Map<String, PeerDevice> _peers = {};
  final _peersController = StreamController<List<PeerDevice>>.broadcast();

  TransferDiscovery({
    required this.deviceId,
    required this.deviceName,
    required this.platform,
    this.discoveryPort = CftpProtocol.discoveryPort,
  });

  Stream<List<PeerDevice>> get peersStream => _peersController.stream;

  List<PeerDevice> get peers => List.unmodifiable(_peers.values);

  static Future<String?> getLocalIpv4() async {
    try {
      final ifaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      String? hotspotIp;
      String? wifiIp;
      String? fallback;
      for (final iface in ifaces) {
        final name = iface.name.toLowerCase();
        // Skip cellular/VPN/dummy interfaces (e.g. rmnet_data0 5G carrier IP)
        if (name.contains('rmnet') ||
            name.contains('ccmni') ||
            name.contains('pdp') ||
            name.contains('seth') ||
            name.contains('tun') ||
            name.contains('ppp') ||
            name.contains('dummy') ||
            name.contains('v4-')) {
          continue;
        }
        for (final addr in iface.addresses) {
          final ip = addr.address;
          if (ip.startsWith('127.') || ip.startsWith('169.254.')) continue;
          if (name.contains('ap') ||
              name.contains('swlan') ||
              name.contains('softap') ||
              name.contains('tether')) {
            hotspotIp ??= ip;
          } else if (name.contains('wlan') ||
              name.contains('wi-fi') ||
              name.contains('en')) {
            wifiIp ??= ip;
          } else if (ip.startsWith('192.168.') || ip.startsWith('172.')) {
            fallback ??= ip;
          }
        }
      }
      return hotspotIp ?? wifiIp ?? fallback;
    } catch (_) {
      return null;
    }
  }

  Future<void> start({required int tcpPort}) async {
    await stop();
    try {
      _socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        discoveryPort,
        reuseAddress: true,
      );
      _socket!.broadcastEnabled = true;
      _socket!.listen((event) {
        if (event != RawSocketEvent.read) return;
        final dg = _socket?.receive();
        if (dg == null) return;
        _handlePacket(dg);
      });
      _broadcastBeacon(tcpPort);
      _beaconTimer = Timer.periodic(
        const Duration(seconds: 2),
        (_) => _broadcastBeacon(tcpPort),
      );
      _pruneTimer = Timer.periodic(
        const Duration(seconds: 4),
        (_) => _pruneStalePeers(),
      );
    } catch (_) {
      // Discovery is best-effort; QR & manual IP remain available.
    }
  }

  void _broadcastBeacon(int tcpPort) {
    final sock = _socket;
    if (sock == null) return;
    final payload = utf8.encode(jsonEncode({
      'proto': CftpProtocol.version,
      'id': deviceId,
      'name': deviceName,
      'platform': platform,
      'port': tcpPort,
    }));
    try {
      sock.send(payload, InternetAddress('255.255.255.255'), discoveryPort);
    } catch (_) {}
  }

  void _handlePacket(Datagram dg) {
    try {
      final map = jsonDecode(utf8.decode(dg.data)) as Map<String, dynamic>;
      if (map['proto'] != CftpProtocol.version) return;
      final id = (map['id'] ?? '').toString();
      if (id.isEmpty || id == deviceId) return;
      final peer = PeerDevice(
        deviceId: id,
        name: (map['name'] ?? 'CineFlow Device').toString(),
        platform: (map['platform'] ?? 'unknown').toString(),
        ip: dg.address.address,
        port: (map['port'] as num?)?.toInt() ?? CftpProtocol.defaultPort,
        lastSeen: DateTime.now(),
      );
      _peers[id] = peer;
      _emit();
    } catch (_) {}
  }

  void _pruneStalePeers() {
    final cutoff = DateTime.now().subtract(const Duration(seconds: 10));
    final before = _peers.length;
    _peers.removeWhere((_, p) => p.lastSeen.isBefore(cutoff));
    if (_peers.length != before) _emit();
  }

  void _emit() {
    if (!_peersController.isClosed) {
      _peersController.add(List.unmodifiable(_peers.values));
    }
  }

  Future<void> stop() async {
    _beaconTimer?.cancel();
    _beaconTimer = null;
    _pruneTimer?.cancel();
    _pruneTimer = null;
    _socket?.close();
    _socket = null;
    _peers.clear();
  }

  Future<void> dispose() async {
    await stop();
    await _peersController.close();
  }
}
