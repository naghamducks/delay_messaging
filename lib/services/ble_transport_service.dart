import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bluetooth_low_energy/bluetooth_low_energy.dart';

import '../models/dtn_message.dart';

final _kServiceUuid    = UUID.fromString('12345678-1234-1234-1234-1234567890ab');
final _kWriteCharUuid  = UUID.fromString('12345678-1234-1234-1234-1234567890ac');
final _kNotifyCharUuid = UUID.fromString('12345678-1234-1234-1234-1234567890ad');

class _PeerState {
  bool writeReady  = false;
  bool notifyReady = false;

  bool get isReady => writeReady || notifyReady;
}

class BleTransportService {

  // ── Callbacks ──────────────────────────────────────────────────────────────

  void Function(String peerId, Map<String, double> peerPreds, List<String> peerMsgIds)? onPeerConnected;
  void Function(DtnMessage msg)?                       onMessageReceived;
  Future<Map<String, dynamic>> Function()?             helloPacketBuilder;
  void Function(String peerId, String name, int rssi)? onDeviceDiscovered;
  void Function(String peerId)?                        onDeviceLost;
  void Function(String peerId, String displayName)?    onPeerDisplayName;

  /// Fires when a HELLO packet is received from a peer, providing the mapping:
  ///   blePeerId (UUID as seen by our CentralManager) → dtnNodeId (peer's stable ID).
  ///
  /// ⚠️  Multiple services need this event. Always CHAIN onto the existing handler:
  ///
  ///   final prev = ble.onPeerNodeId;
  ///   ble.onPeerNodeId = (blePeerId, dtnNodeId) {
  ///     prev?.call(blePeerId, dtnNodeId);
  ///     // your logic here
  ///   };
  void Function(String blePeerId, String dtnNodeId)?  onPeerNodeId;

  /// Fired when we learn our own BLE UUID as seen by a connected peer.
  void Function(String myBleUuid)? onMyBleIdLearned;

  // ── BLE managers ───────────────────────────────────────────────────────────

  final CentralManager    _central    = CentralManager();
  final PeripheralManager _peripheral = PeripheralManager();

  // ── State ──────────────────────────────────────────────────────────────────

  final Map<String, GATTCharacteristic> _writeChars        = {};
  final Map<String, GATTCharacteristic> _notifyChars       = {};
  final Map<String, Peripheral>         _discoveredPeers   = {};
  final Map<String, Central>            _connectedCentrals = {};
  final Map<String, List<int>>       _rxBuffers         = {};

  // FIX: was referenced but never declared
  final Map<String, _PeerState>         _peerState         = {};

  GATTCharacteristic? _myNotifyChar;

  // FIX: was called but never declared — completes when advertising is ready
  Completer<void>? _advertisingReady;

  late final StreamSubscription<BluetoothLowEnergyStateChangedEventArgs>      _centralStateSub;
  late final StreamSubscription<BluetoothLowEnergyStateChangedEventArgs>      _peripheralStateSub;
  late final StreamSubscription<DiscoveredEventArgs>                           _discoverySub;
  late final StreamSubscription<PeripheralConnectionStateChangedEventArgs>     _centralConnSub;
  late final StreamSubscription<GATTCharacteristicNotifiedEventArgs>           _notifiedSub;
  late final StreamSubscription<CentralConnectionStateChangedEventArgs>        _peripheralConnSub;
  late final StreamSubscription<GATTCharacteristicWriteRequestedEventArgs>     _writeRequestSub;
  late final StreamSubscription<GATTCharacteristicNotifyStateChangedEventArgs> _notifyStateSub;

  bool _isSetup       = false;
  bool _isAdvertising = false;
  bool _isScanning    = false;
  bool _recoveringBle = false;
  Timer? _recoveryTimer;
  int _bleEpoch = 0;
  String? _advertisingNodeId;

  void _resetBleState() {
    _bleEpoch++;
    _isAdvertising = false;
    _isScanning = false;
    _myNotifyChar = null;
    _advertisingReady = null;

    _writeChars.clear();
    _notifyChars.clear();
    _discoveredPeers.clear();
    _connectedCentrals.clear();
    _rxBuffers.clear();
    _peerState.clear();
  }

  bool get _bluetoothReady =>
      _central.state == BluetoothLowEnergyState.poweredOn &&
      _peripheral.state == BluetoothLowEnergyState.poweredOn;

  Future<void> ensureRunning(String nodeId) async {
    await setup();
    _advertisingNodeId = nodeId;

    _recoveryTimer ??= Timer.periodic(
      const Duration(seconds: 3),
      (_) => _handleBluetoothState(),
    );

    await _handleBluetoothState();
  }

  Future<void> _handleBluetoothState() async {
    if (!_bluetoothReady) {
      _resetBleState();
      return;
    }

    if (_advertisingNodeId == null ||
        _recoveringBle ||
        (_isAdvertising && _isScanning)) return;

    _recoveringBle = true;
    final epoch = _bleEpoch;

    try {
      print('[BLE] Starting or restoring Bluetooth services');
      final scanStarted = await startScan();
      if (!scanStarted) {
        print('[BLE] Scan failed to start');
      }

      if (_bluetoothReady && epoch == _bleEpoch) {
        await startAdvertising(_advertisingNodeId!);
      }

      print('[BLE] Status: advertising=$_isAdvertising scanning=$_isScanning');
    } catch (e) {
      print('[BLE] Recovery failed: $e');
    } finally {
      _recoveringBle = false;
    }
  }

  // ── Peer-ready helpers ─────────────────────────────────────────────────────

  void _markReady(String id, {bool? write, bool? notify}) {
    final p = _peerState[id] ??= _PeerState();
    if (write  != null) p.writeReady  = write;
    if (notify != null) p.notifyReady = notify;
  }


  // FIX: was called in startAdvertising but never defined
  void _completeAdvertisingReady() {
    if (_advertisingReady != null && !_advertisingReady!.isCompleted) {
      _advertisingReady!.complete();
    }
  }

  // ── Setup ──────────────────────────────────────────────────────────────────

  Future<void> setup() async {
    if (_isSetup) return;
    _isSetup = true;

    _centralStateSub = _central.stateChanged.listen((e) async {
      if (Platform.isAndroid && e.state == BluetoothLowEnergyState.unauthorized) {
        try { await _central.authorize(); } catch (_) {}
      }
      await _handleBluetoothState();
    });

    _peripheralStateSub = _peripheral.stateChanged.listen((e) async {
      if (Platform.isAndroid && e.state == BluetoothLowEnergyState.unauthorized) {
        try { await _peripheral.authorize(); } catch (_) {}
      }
      await _handleBluetoothState();
    });

    _listenCentralEvents();
    _listenPeripheralEvents();
  }

  Future<void> dispose() async {
    await stopAdvertising();
    await stopScan();
    await _centralStateSub.cancel();
    await _peripheralStateSub.cancel();
    await _discoverySub.cancel();
    await _centralConnSub.cancel();
    await _notifiedSub.cancel();
    await _peripheralConnSub.cancel();
    await _writeRequestSub.cancel();
    await _notifyStateSub.cancel();
  }

  // ── Advertising ────────────────────────────────────────────────────────────

  Future<void> startAdvertising(String nodeId) async {
    if (!_bluetoothReady || _isAdvertising) return;
    final epoch = _bleEpoch;
    _isAdvertising = true;

    try {
      await _peripheral.removeAllServices();

      final writeChar = GATTCharacteristic.mutable(
        uuid: _kWriteCharUuid,
        properties: [
          GATTCharacteristicProperty.write,
          GATTCharacteristicProperty.writeWithoutResponse,
        ],
        permissions: [
          GATTCharacteristicPermission.write,
          GATTCharacteristicPermission.writeEncrypted,
        ],
        descriptors: [],
      );

      final notifyChar = GATTCharacteristic.mutable(
        uuid: _kNotifyCharUuid,
        properties: [GATTCharacteristicProperty.notify],
        permissions: [GATTCharacteristicPermission.read],
        descriptors: [
          GATTDescriptor.mutable(
            uuid: UUID.fromString('00002902-0000-1000-8000-00805f9b34fb'),
            permissions: [
              GATTCharacteristicPermission.read,
              GATTCharacteristicPermission.write,
            ],
          ),
        ],
      );

      await _peripheral.addService(
        GATTService(
          uuid: _kServiceUuid,
          isPrimary: true,
          characteristics: [writeChar, notifyChar],
          includedServices: [],
        ),
      );

      await _peripheral.startAdvertising(
        Advertisement(
          name: 'DTN-$nodeId',
          serviceUUIDs: [_kServiceUuid],
        ),
      );

      // Set AFTER startAdvertising so _myNotifyChar != null only when
      // the GATT service is fully registered and advertising has started.
      // The retry loop in _sendHelloToCentralWithRetry checks this.
      if (!_bluetoothReady || epoch != _bleEpoch) {
        _isAdvertising = false;
        return;
      }
      _myNotifyChar = notifyChar;
      print('✅ [BLE] Advertising ready — notifyChar set, completing ready signal');
      _completeAdvertisingReady();

    } catch (e) {
      print('❌ [BLE] startAdvertising failed: $e');
      _isAdvertising = false;
    }
  }

  Future<void> stopAdvertising() async {
    _advertisingNodeId = null;
    _recoveryTimer?.cancel();
    _recoveryTimer = null;
    try {
      await _peripheral.stopAdvertising();
      await _peripheral.removeAllServices();
    } catch (_) {
    } finally {
      _myNotifyChar = null;
      _advertisingReady = null;
      _isAdvertising = false;
    }
  }

  // ── Scanning ───────────────────────────────────────────────────────────────

  Future<bool> startScan() async {
    if (_isScanning) return true;
    _isScanning = true;
    try {
      if (_central.state != BluetoothLowEnergyState.poweredOn) {
        _isScanning = false;
        print('[BLE] Scan not started: Bluetooth is not powered on');
        return false;
      }
      await _central.startDiscovery();
      print('[BLE] Scanning started');
      return true;
    } catch (e) {
      _isScanning = false;
      print('[BLE] Scan failed to start: $e');
      return false;
    }
  }

  Future<void> stopScan() async {
    try { await _central.stopDiscovery(); } catch (_) {}
    _isScanning = false;
  }

  // ── Central events ─────────────────────────────────────────────────────────

  void _listenCentralEvents() {
    _discoverySub = _central.discovered.listen((e) {
      final id = e.peripheral.uuid.toString();
      final hasOurService = e.advertisement.serviceUUIDs.any(
        (u) => u.toString().toLowerCase() ==
            _kServiceUuid.toString().toLowerCase(),
      );

      if (!hasOurService) {
        final name = e.advertisement.name;
        if (name?.startsWith('DTN-') == true) {
          print('[BLE] Ignoring $id ($name): expected service UUID is missing');
        }
        return;
      }

      if (!_discoveredPeers.containsKey(id)) {
        _discoveredPeers[id] = e.peripheral;
        print('[BLE] DTN peer discovered: $id');
        onDeviceDiscovered?.call(
          id, e.advertisement.name ?? 'DTN Node', e.rssi,
        );
        _connectToPeer(e.peripheral);
      }
    });

    _centralConnSub = _central.connectionStateChanged.listen((e) {
      final id = e.peripheral.uuid.toString();
      if (e.state == ConnectionState.disconnected) {
        _discoveredPeers.remove(id);
        _writeChars.remove(id);
        _notifyChars.remove(id);
        _rxBuffers.remove(id);
        _peerState.remove(id);
        onDeviceLost?.call(id);
      }
    });

    _notifiedSub = _central.characteristicNotified.listen((e) {
      final id = e.peripheral.uuid.toString();
      print('🔔 Notify from peripheral: $id  bytes: ${e.value.length}');
      _onData(id, e.value);
    });
  }

  // ── Peripheral events ──────────────────────────────────────────────────────

  void _listenPeripheralEvents() {
    _peripheralConnSub = _peripheral.connectionStateChanged.listen((e) {
      final id = e.central.uuid.toString();
      if (e.state == ConnectionState.connected) {
        _connectedCentrals[id] = e.central;
        // Send HELLO after notification subscription.
      } else {
        _connectedCentrals.remove(id);
        _rxBuffers.remove(id);
        _peerState.remove(id);
      }
    });

    _writeRequestSub = _peripheral.characteristicWriteRequested.listen((e) async {
      final id = e.central.uuid.toString();
      print('✏️ Write request from central: $id  bytes: ${e.request.value.length}');
      _onData(id, e.request.value);
      try { await _peripheral.respondWriteRequest(e.request); } catch (_) {}
    });

    _notifyStateSub = _peripheral.characteristicNotifyStateChanged.listen((e) {
      if (e.characteristic.uuid.toString().toLowerCase() !=
          _kNotifyCharUuid.toString().toLowerCase()) return;

      final id = e.central.uuid.toString();

      if (e.state) {
        print('[BLE] Notification subscription ready for $id');
        _connectedCentrals[id] = e.central;
        _sendHelloToCentralWithRetry(id);
      } else {
        _peerState.remove(id);
      }
    });
  }

  // ── Connection ─────────────────────────────────────────────────────────────

  Future<void> _sendHelloToCentralWithRetry(String centralId) async {
    for (int attempt = 0; attempt < 15; attempt++) {
      if (!_connectedCentrals.containsKey(centralId)) return;

      if (_myNotifyChar != null) {
        try {
          await _sendHelloToCentral(centralId);
          print('[BLE] HELLO sent to $centralId');
          return;
        } catch (e) {
          print('[BLE] HELLO attempt failed: $e');
        }
      }

      await Future.delayed(const Duration(seconds: 2));
    }
    print('[BLE] HELLO retries exhausted for $centralId');
  }

  Future<void> _connectToPeer(Peripheral peripheral) async {
    final id = peripheral.uuid.toString();
    try {
      await _central.connect(peripheral);

      if (Platform.isAndroid) {
        try { await _central.requestMTU(peripheral, mtu: 517); } catch (_) {}
      }

      final services = await _central.discoverGATT(peripheral);

      for (final svc in services) {
        if (svc.uuid.toString().toLowerCase() != _kServiceUuid.toString().toLowerCase()) continue;

        for (final char in svc.characteristics) {
          final uuid = char.uuid.toString().toLowerCase();

          if (uuid == _kWriteCharUuid.toString().toLowerCase()) {
            _writeChars[id] = char;
            _markReady(id, write: true);
          }

          if (uuid == _kNotifyCharUuid.toString().toLowerCase()) {
            _notifyChars[id] = char;
            try {
              await _central.setCharacteristicNotifyState(peripheral, char, state: true);
              print('✅ Notify subscribed for $id');
              _markReady(id, notify: true);
            } catch (_) {}
          }
        }
      }

      await _sendHello(id);
    } catch (_) {
      _discoveredPeers.remove(id);
    }
  }

  // ── Sending ────────────────────────────────────────────────────────────────

  Future<void> _sendHello(String peerId) async {
    final packet = await _buildHelloPacket();
    // Tell the peripheral its own BLE UUID as we (the central) see it.
    packet['recipientBleId'] = peerId;
    await _writePacket(peerId, packet);
  }

  final Map<String, Future<void>> _txQueues = {};

  Future<void> _serializeTx(
    String key,
    Future<void> Function() action,
  ) {
    final previous = _txQueues[key] ?? Future<void>.value();
    final next = previous.then<void>(
      (_) => action(),
      onError: (Object e, StackTrace st) => action(),
    );
    _txQueues[key] = next;
    return next.whenComplete(() {
      if (identical(_txQueues[key], next)) {
        _txQueues.remove(key);
      }
    });
  }

  Future<void> _notifyPacket(
    Central central,
    GATTCharacteristic char,
    Uint8List raw,
  ) async {
    return _serializeTx(
      'notify:${central.uuid}',
      () => _notifyPacketInternal(central, char, raw),
    );
  }

  Future<void> _notifyPacketInternal(
    Central central,
    GATTCharacteristic char,
    Uint8List raw,
  ) async {
    final maxLength =
        await _peripheral.getMaximumNotifyLength(central);

    if (maxLength <= 0) {
      throw StateError('Invalid BLE notification length');
    }

    for (int start = 0; start < raw.length; start += maxLength) {
      final end = start + maxLength < raw.length
          ? start + maxLength
          : raw.length;

      await _peripheral.notifyCharacteristic(
        central,
        char,
        value: raw.sublist(start, end),
      );
    }
  }

  Future<void> _sendHelloToCentral(String centralId) async {
    final central = _connectedCentrals[centralId];
    final char    = _myNotifyChar;
    if (central == null || char == null) throw StateError("HELLO path unavailable");

    final packet = await _buildHelloPacket();
    final raw = Uint8List.fromList(utf8.encode('${jsonEncode(packet)}\n'));

    try {
      await _notifyPacket(central, char, raw);
    } catch (e) {
      print('❌ notifyCharacteristic FAILED: $e');
      rethrow;
    }
  }

  Future<Map<String, dynamic>> _buildHelloPacket() async {
    if (helloPacketBuilder != null) return helloPacketBuilder!();
    return {'type': 'HELLO', 'nodeId': 'unknown', 'preds': {}, 'msgIds': []};
  }

  Future<void> sendMessage(String peerId, DtnMessage msg) async {
    final packet     = _msgToPacket(msg);
    final writeChar  = _writeChars[peerId];
    final peripheral = _discoveredPeers[peerId];
    final central    = _connectedCentrals[peerId];

    print('📤 [BLE sendMessage] peerId=$peerId msgId=${msg.id}');
    print('   writeChar=${writeChar != null} peripheral=${peripheral != null} central=${central != null}');

    if (writeChar != null && peripheral != null) {
      // We are the central — use GATT write
      print('   → path: central→write');
      await _writePacket(peerId, packet);
      print('✅ [BLE sendMessage] write sent for ${msg.id}');
    } else if (central != null && _myNotifyChar != null) {
      // We are the peripheral — use notify
      print('   → path: peripheral→notify');
      final raw = Uint8List.fromList(utf8.encode('${jsonEncode(packet)}\n'));
      try {
        await _notifyPacket(central, _myNotifyChar!, raw);
        print('✅ [BLE sendMessage] notify sent for ${msg.id}');
      } catch (e) {
        print('❌ [BLE sendMessage] notify failed for ${msg.id}: $e');
        rethrow;
      }
    } else {
      print('❌ [BLE sendMessage] NO SEND PATH for $peerId — writeChar=$writeChar peripheral=$peripheral central=$central myNotifyChar=${_myNotifyChar != null}');
      throw StateError("BLE send path unavailable");
    }
  }

  Future<void> sendMessageToCentral(String centralId, DtnMessage msg) async {
    final central = _connectedCentrals[centralId];
    final char    = _myNotifyChar;
    if (central == null || char == null) return;
    final raw = Uint8List.fromList(utf8.encode('${jsonEncode(_msgToPacket(msg))}\n'));
    try {
      await _notifyPacket(central, char, raw);
    } catch (_) {}
  }

  // The sender's display name is injected by DtnManager via helloPacketBuilder.
  // We store it here so _msgToPacket can include it.
  String? myDisplayName;

  Map<String, dynamic> _msgToPacket(DtnMessage msg) => {
    'type':            'MSG',
    'id':              msg.id,
    'source':          msg.source,
    'senderName':      myDisplayName ?? '',
    'destination':     msg.destination,
    'nodeDestination': msg.nodeDestination,
    'payload':         msg.payload,
    'ttl':             msg.ttl,
    'priority':        msg.priority,
    'createdAt':       msg.createdAt.toIso8601String(),
  };

  Future<void> _writePacket(String peerId, Map<String, dynamic> packet) {
    return _serializeTx(
      'write:$peerId',
      () => _writePacketInternal(peerId, packet),
    );
  }

  Future<void> _writePacketInternal(String peerId, Map<String, dynamic> packet) async {
    final char       = _writeChars[peerId];
    final peripheral = _discoveredPeers[peerId];
    if (char == null || peripheral == null) {
      throw StateError('BLE write path unavailable');
    }

    final raw          = Uint8List.fromList(utf8.encode('${jsonEncode(packet)}\n'));
    final fragmentSize = await _central.getMaximumWriteLength(
      peripheral,
      type: GATTCharacteristicWriteType.withoutResponse,
    );

    if (fragmentSize <= 0) {
      throw StateError('Invalid BLE write length');
    }

    var start = 0;
    while (start < raw.length) {
      final end   = start + fragmentSize;
      final chunk = end < raw.length ? raw.sublist(start, end) : raw.sublist(start);
      try {
        await _central.writeCharacteristic(
          peripheral, char,
          value: chunk,
          type: GATTCharacteristicWriteType.withoutResponse,
        );
      } catch (_) {
        rethrow;
      }
      start = end;
    }
  }

  // ── Receiving ──────────────────────────────────────────────────────────────

  void _onData(String peerId, Uint8List data) {
    print('📡 [BLE _onData] from=$peerId bytes=${data.length}');
    final buf = _rxBuffers[peerId] ??= <int>[];
    buf.addAll(data);

    final frames = <String>[];
    int boundary;

    while ((boundary = buf.indexOf(10)) >= 0) {
      final bytes = buf.sublist(0, boundary);
      buf.removeRange(0, boundary + 1);
      frames.add(utf8.decode(bytes, allowMalformed: true));
    }

    for (final frame in frames) {
      if (frame.trim().isEmpty) continue;
      try {
        final map = jsonDecode(frame) as Map<String, dynamic>;
        print('📡 [BLE _onData] parsed frame type=${map['type']}');
        _handlePacket(peerId, map);
      } catch (e) {
        print('❌ [BLE _onData] failed to parse frame: $e  raw="${frame.length > 80 ? frame.substring(0,80) : frame}"');
      }
    }
  }

  void _handlePacket(String peerId, Map<String, dynamic> map) {
    final type = map['type'] as String? ?? '';

    switch (type) {
      case 'HELLO':
        print('📨 HELLO packet from $peerId: nodeId=${map['nodeId']}');

        final preds = Map<String, double>.from(
          (map['preds'] as Map? ?? {}).map(
            (k, v) => MapEntry(k as String, (v as num).toDouble()),
          ),
        );

        final peerNodeId   = map['nodeId']      as String?;
        final peerDispName = map['displayName'] as String?;

        if (peerNodeId != null && peerNodeId.isNotEmpty) {
          onPeerNodeId?.call(peerId, peerNodeId);
        }

        // Tell DtnManager our own BLE UUID so it can match incoming messages
        final myBleId = map['recipientBleId'] as String?;
        if (myBleId != null && myBleId.isNotEmpty) {
          onMyBleIdLearned?.call(myBleId);
        }

        if (peerDispName != null && peerDispName.isNotEmpty) {
          onPeerDisplayName?.call(peerId, peerDispName);
        }

        onPeerConnected?.call(
          peerId,
          preds,
          List<String>.from(map['msgIds'] as List? ?? []),
        );
        break;

      case 'MSG':
        print('📨 [BLE _handlePacket] MSG received from $peerId');
        print('   id=${map['id']} src=${map['source']} dest=${map['destination']} nodeDest=${map['nodeDestination']}');
        print('   payload=${map['payload']} ttl=${map['ttl']} priority=${map['priority']}');

        // Peer identity and display name are learned from HELLO.
        // A relayed message's source is not the immediate BLE transmitter.

        try {
          final msg = DtnMessage(
            id:              map['id']          as String,
            source:          map['source']      as String,
            destination:     map['destination'] as String,
            nodeDestination: (map['nodeDestination'] as String?)?.isNotEmpty == true
                ? map['nodeDestination'] as String
                : map['destination'] as String,
            payload:         map['payload']   as String,
            createdAt:       DateTime.parse(map['createdAt'] as String),
            ttl:             map['ttl']       as int,
            priority:        map['priority']  as int,
          );
          print('📨 [BLE _handlePacket] DtnMessage built OK, calling onMessageReceived');
          if (onMessageReceived != null) {
            onMessageReceived!.call(msg);
            print('📨 [BLE _handlePacket] onMessageReceived callback returned');
          } else {
            print('⚠️ [BLE _handlePacket] onMessageReceived is NULL — message dropped!');
          }
        } catch (e) {
          print('❌ [BLE _handlePacket] Failed to build DtnMessage from MSG: $e  map=$map');
        }
        break;

      default:
        break;
    }
  }

  // ── Utility ────────────────────────────────────────────────────────────────

  bool isConnected(String peerId) =>
      _writeChars.containsKey(peerId) || _connectedCentrals.containsKey(peerId);

  List<String> get connectedPeerIds =>
      {..._writeChars.keys, ..._connectedCentrals.keys}.toList();

  void clearDiscoveryCache() {
    _discoveredPeers.removeWhere((id, _) => !_writeChars.containsKey(id));
  }
}