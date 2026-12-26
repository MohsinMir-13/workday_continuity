import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bluetooth_low_energy/bluetooth_low_energy.dart' as ble;
import 'package:bonsoir/bonsoir.dart';

import '../domain/sync_models.dart';
import '../security/pairing_service.dart';
import '../brand.dart';

/// Transport carries opaque frames only. Application security (pairing,
/// authenticated identity, encryption, replay protection) is handled by
/// PairingService/SecureSession; discovery is never an authorization signal.
abstract interface class SyncTransport {
  TransportKind get kind;
  Future<bool> isAvailable();
  Future<void> connect(String peerId);
  Future<List<int>> exchangeEncryptedFrames(List<int> outboundFrame);
  Future<void> disconnect();
}

typedef IncomingFrameHandler = Future<List<int>> Function(List<int> frame);

typedef PlaintextFrameHandler = Future<List<int>> Function(List<int> cleartext);

/// Adapts a trusted SecureSession to the host-side transport callback. It
/// rejects unauthenticated, replayed and out-of-order frames before invoking
/// application code, and returns an authenticated encrypted response.

IncomingFrameHandler secureFrameHandler({
  required SecureSession session,
  required PlaintextFrameHandler onMessage,
}) {
  return (wireFrame) async {
    List<int>? cleartext;
    List<int>? reply;
    try {
      cleartext = await session.decryptFrame(utf8.decode(wireFrame));
      reply = await onMessage(cleartext);
      final encrypted = await session.encryptFrame(reply);
      return utf8.encode(encrypted);
    } catch (_) {
      // A transport may have delivered a frame while the caller observed a
      // timeout or disconnect. Sequence state is no longer safe to reuse.
      session.close();
      rethrow;
    } finally {
      if (cleartext != null) {
        for (var index = 0; index < cleartext.length; index++) {
          cleartext[index] = 0;
        }
      }
      if (reply != null) {
        for (var index = 0; index < reply.length; index++) {
          reply[index] = 0;
        }
      }
    }
  };
}

/// Encrypts before transport and authenticates/decrypts the reply. Any
/// transport or authentication failure closes this session so that a caller
/// must establish a new session instead of reusing uncertain sequence state.
extension SecureSyncTransport on SyncTransport {
  Future<List<int>> exchangeSecureMessage({
    required SecureSession session,
    required List<int> plaintext,
  }) async {
    final cleartext = List<int>.of(plaintext);
    try {
      final encrypted = await session.encryptFrame(cleartext);
      final wireReply = await exchangeEncryptedFrames(utf8.encode(encrypted));
      return await session.decryptFrame(utf8.decode(wireReply));
    } catch (_) {
      session.close();
      rethrow;
    } finally {
      for (var index = 0; index < cleartext.length; index++) {
        cleartext[index] = 0;
      }
    }
  }
}

class DiscoveredLocalPeer {
  const DiscoveredLocalPeer({
    required this.name,
    required this.host,
    required this.port,
    required this.peerId,
  });
  final String name;
  final String host;
  final int port;
  final String peerId;
}

/// Bonjour/mDNS + TCP transport for same-LAN and reachable hotspot peers.
/// Frames are length-prefixed and size-limited. Never send plaintext workspace
/// data here: pass a frame produced by an established SecureSession.
class LocalNetworkTransport implements SyncTransport {
  LocalNetworkTransport({
    this.serviceType = '_wccsync._tcp',
    this.maxFrameBytes = 1024 * 1024,
  }) {
    if (maxFrameBytes < 1024 || maxFrameBytes > 16 * 1024 * 1024) {
      throw ArgumentError.value(maxFrameBytes, 'maxFrameBytes');
    }
  }

  final String serviceType;
  final int maxFrameBytes;
  Socket? _socket;
  ServerSocket? _server;
  BonsoirBroadcast? _broadcast;
  BonsoirDiscovery? _discovery;
  StreamSubscription<BonsoirDiscoveryEvent>? _discoverySubscription;
  IncomingFrameHandler? _hostHandler;
  bool _exchangeInFlight = false;
  _SocketFrameReader? _clientReader;
  final Set<Socket> _clientSockets = {};

  int? get listeningPort => _server?.port;

  @override
  TransportKind get kind => TransportKind.localWifi;

  @override
  Future<bool> isAvailable() async {
    try {
      final interfaces = await NetworkInterface.list(
        includeLoopback: false,
        type: InternetAddressType.any,
      );
      return interfaces.any((interface) => interface.addresses.isNotEmpty);
    } on SocketException {
      return false;
    }
  }

  /// Starts a TCP host and publishes it through Bonjour/Android NSD.
  /// Hotspot users can connect when client-to-client traffic is permitted.
  Future<int> startHost({
    required String serviceName,
    required IncomingFrameHandler onFrame,
    int port = 0,
    InternetAddress? bindAddress,
    bool publishBonjour = true,
  }) async {
    if (_server != null)
      throw StateError('Local network host is already running.');
    if (serviceName.trim().isEmpty || serviceName.length > 63) {
      throw ArgumentError.value(serviceName, 'serviceName');
    }
    _hostHandler = onFrame;
    final server = await ServerSocket.bind(
      bindAddress ?? InternetAddress.anyIPv4,
      port,
    );
    _server = server;
    server.listen(
      (socket) {
        if (_clientSockets.length >= 1) {
          socket.destroy();
          return;
        }
        _clientSockets.add(socket);
        unawaited(
          _serveClient(socket).whenComplete(() {
            _clientSockets.remove(socket);
            socket.destroy();
          }),
        );
      },
      onError: (Object error, StackTrace stack) {},
      cancelOnError: false,
    );

    if (publishBonjour) {
      final broadcast = BonsoirBroadcast(
        service: BonsoirService(
          name: serviceName,
          type: serviceType,
          port: server.port,
          attributes: const {'proto': '1'},
        ),
      );
      try {
        await broadcast.initialize();
        await broadcast.start();
        _broadcast = broadcast;
      } catch (_) {
        await server.close();
        _server = null;
        _hostHandler = null;
        rethrow;
      }
    }
    return server.port;
  }

  /// Discovers resolved peers and returns routable IP addresses from
  /// Bonjour/NSD, not `.local` hostnames. Resolution may take several seconds.
  Future<List<DiscoveredLocalPeer>> discoverPeers({
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final found = <String, DiscoveredLocalPeer>{};
    final discovery = BonsoirDiscovery(type: serviceType);
    await discovery.initialize();
    _discovery = discovery;

    _discoverySubscription = discovery.eventStream!.listen((event) {
      if (event is BonsoirDiscoveryServiceFoundEvent) {
        final service = event.service;
        if (service != null) {
          unawaited(service.resolve(discovery.serviceResolver));
        }
      } else if (event is BonsoirDiscoveryServiceResolvedEvent) {
        final service = event.service;
        if (service == null) return;
        final addresses = service.hostAddresses;
        for (final host in addresses) {
          final parsedAddress = InternetAddress.tryParse(host);
          if (parsedAddress == null ||
              parsedAddress.type != InternetAddressType.IPv4) {
            continue;
          }
          final peerId = _peerId(host, service.port);
          found[peerId] = DiscoveredLocalPeer(
            name: service.name,
            host: host,
            port: service.port,
            peerId: peerId,
          );
        }
      }
    });
    try {
      await discovery.start();
      await Future<void>.delayed(timeout);
      return found.values.toList(growable: false);
    } finally {
      await discovery.stop();
      await _discoverySubscription?.cancel();
      _discoverySubscription = null;
      _discovery = null;
    }
  }

  @override
  Future<void> connect(String peerId) async {
    if (_socket != null) await disconnect();
    final parsed = _parsePeerId(peerId);
    final socket = await Socket.connect(
      parsed.$1,
      parsed.$2,
      timeout: const Duration(seconds: 10),
    );
    _socket = socket;
    _clientReader = _SocketFrameReader(socket);
  }

  @override
  Future<List<int>> exchangeEncryptedFrames(List<int> outboundFrame) async {
    final socket = _socket;
    if (socket == null) throw StateError('Connect to a local peer first.');
    if (_exchangeInFlight) {
      throw StateError(
        'Concurrent exchanges on one transport are not allowed.',
      );
    }
    if (outboundFrame.isEmpty || outboundFrame.length > maxFrameBytes) {
      throw ArgumentError.value(outboundFrame.length, 'outboundFrame.length');
    }

    _exchangeInFlight = true;
    try {
      await _writeFrame(socket, outboundFrame);
      final reader = _clientReader;
      if (reader == null)
        throw StateError('Socket frame reader is unavailable.');
      final header = await reader
          .readExactly(4)
          .timeout(const Duration(minutes: 2));
      final length = _readUint32(header);
      if (length <= 0 || length > maxFrameBytes) {
        throw const FormatException('Peer frame length is invalid.');
      }
      return await reader
          .readExactly(length)
          .timeout(const Duration(minutes: 2));
    } finally {
      _exchangeInFlight = false;
    }
  }

  Future<void> _serveClient(Socket socket) async {
    final reader = _SocketFrameReader(socket);
    try {
      while (true) {
        final header = await reader
            .readExactly(4)
            .timeout(const Duration(minutes: 2));
        final length = _readUint32(header);
        if (length <= 0 || length > maxFrameBytes) {
          throw const FormatException('Incoming frame length is invalid.');
        }
        final frame = await reader
            .readExactly(length)
            .timeout(const Duration(minutes: 2));
        final handler = _hostHandler;
        if (handler == null) throw StateError('No local host frame handler.');
        final reply = await handler(frame).timeout(const Duration(minutes: 2));
        if (reply.isEmpty || reply.length > maxFrameBytes) {
          throw StateError('Host frame handler returned an invalid response.');
        }
        await _writeFrame(socket, reply);
      }
    } on SocketException {
      // Peer disconnected.
    } on StateError {
      // Socket closed or host is shutting down.
    } on FormatException {
      // Malformed / over-sized frame: close only this peer connection.
    } catch (_) {
      // Fail closed without logging potentially sensitive frame data.
    } finally {
      await reader.close();
    }
  }

  @override
  Future<void> disconnect() async {
    final socket = _socket;
    _socket = null;
    await _clientReader?.close();
    _clientReader = null;
    socket?.destroy();
  }

  Future<void> stopHost() async {
    await _broadcast?.stop();
    _broadcast = null;
    await _server?.close();
    _server = null;
    _hostHandler = null;
    for (final client in _clientSockets.toList()) {
      client.destroy();
    }
    _clientSockets.clear();
    await disconnect();
  }

  Future<void> dispose() async {
    await stopHost();
    await _discovery?.stop();
    await _discoverySubscription?.cancel();
    _discovery = null;
    _discoverySubscription = null;
  }

  String _peerId(String host, int port) {
    final formattedHost = host.contains(':') ? '[$host]' : host;
    return '$formattedHost:$port';
  }

  (String, int) _parsePeerId(String peerId) {
    final match = RegExp(r'^\[(.+)\]:(\d+)$').firstMatch(peerId);
    if (match != null) {
      return (match.group(1)!, int.parse(match.group(2)!));
    }
    final separator = peerId.lastIndexOf(':');
    if (separator <= 0) throw FormatException('Peer must be host:port.');
    final host = peerId.substring(0, separator);
    final port = int.tryParse(peerId.substring(separator + 1));
    if (port == null || port < 1 || port > 65535) {
      throw FormatException('Invalid peer port: $peerId');
    }
    return (host, port);
  }
}

/// Minimal 4-byte big-endian frame length.
Future<void> _writeFrame(Socket socket, List<int> frame) async {
  final header = Uint8List(4);
  ByteData.sublistView(header).setUint32(0, frame.length, Endian.big);
  socket.add(header);
  socket.add(frame);
  await socket.flush();
}

int _readUint32(List<int> bytes) {
  if (bytes.length != 4) throw const FormatException('Invalid frame header.');
  return ByteData.sublistView(
    Uint8List.fromList(bytes),
  ).getUint32(0, Endian.big);
}

class _SocketFrameReader {
  _SocketFrameReader(Socket socket)
    : _iterator = StreamIterator<List<int>>(socket);
  final StreamIterator<List<int>> _iterator;
  final BytesBuilder _buffer = BytesBuilder(copy: false);
  bool _closed = false;

  Future<List<int>> readExactly(int length) async {
    if (_closed) throw StateError('Socket frame reader is closed.');
    if (length < 0 || length > 16 * 1024 * 1024) {
      throw ArgumentError.value(length, 'length');
    }
    while (_buffer.length < length) {
      if (!await _iterator.moveNext()) {
        throw const SocketException(
          'Peer closed before the full frame arrived.',
        );
      }
      _buffer.add(_iterator.current);
    }
    final all = _buffer.takeBytes();
    final result = all.sublist(0, length);
    if (all.length > length) _buffer.add(all.sublist(length));
    return result;
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _iterator.cancel();
  }
}

class BluetoothLePeer {
  const BluetoothLePeer({
    required this.id,
    required this.name,
    required this.rssi,
  });
  final String id;
  final String name;
  final int rssi;
}

/// Bidirectional BLE GATT transport.
/// A device can advertise as a peripheral with startHost(), or scan/connect
/// as a central. It transports opaque frame bytes; it does not authorize peers.
class BluetoothLeTransport implements SyncTransport {
  BluetoothLeTransport({this.maxMessageBytes = 128 * 1024}) {
    if (maxMessageBytes < 1024 || maxMessageBytes > 1024 * 1024) {
      throw ArgumentError.value(maxMessageBytes, 'maxMessageBytes');
    }
    _central = ble.CentralManager();
    _peripheral = ble.PeripheralManager();
    _notificationSubscription = _central.characteristicNotified.listen(
      _onNotification,
    );
    _writeSubscription = _peripheral.characteristicWriteRequested.listen(
      _onWriteRequested,
    );
    _notifyStateSubscription = _peripheral.characteristicNotifyStateChanged
        .listen(_onNotifyStateChanged);
    _clientConnectionSubscription = _central.connectionStateChanged.listen(
      _onClientConnectionChanged,
    );
    // PeripheralManager.connectionStateChanged is Android-only in
    // bluetooth_low_energy 6.2.1. Do not access its stream on Apple platforms.
    if (Platform.isAndroid) {
      _hostConnectionSubscription = _peripheral.connectionStateChanged.listen(
        _onHostConnectionChanged,
      );
    }
  }

  static final _serviceUuid = ble.UUID.fromString(
    '7d2ea28a-f7bd-485a-bd9d-92ad6ecfe93e',
  );
  static final _writeUuid = ble.UUID.fromString(
    '7d2ea28b-f7bd-485a-bd9d-92ad6ecfe93e',
  );
  static final _notifyUuid = ble.UUID.fromString(
    '7d2ea28c-f7bd-485a-bd9d-92ad6ecfe93e',
  );

  final int maxMessageBytes;
  late final ble.CentralManager _central;
  late final ble.PeripheralManager _peripheral;
  late final StreamSubscription<ble.GATTCharacteristicNotifiedEventArgs>
  _notificationSubscription;
  late final StreamSubscription<ble.GATTCharacteristicWriteRequestedEventArgs>
  _writeSubscription;
  late final StreamSubscription<ble.PeripheralConnectionStateChangedEventArgs>
  _clientConnectionSubscription;
  StreamSubscription<ble.CentralConnectionStateChangedEventArgs>?
  _hostConnectionSubscription;
  late final StreamSubscription<
    ble.GATTCharacteristicNotifyStateChangedEventArgs
  >
  _notifyStateSubscription;

  ble.Peripheral? _connectedPeripheral;
  ble.Central? _activeCentral;
  ble.GATTCharacteristic? _remoteWrite;
  ble.GATTCharacteristic? _remoteNotify;
  ble.GATTCharacteristic? _localWrite;
  ble.GATTCharacteristic? _localNotify;
  ble.GATTService? _localService;
  IncomingFrameHandler? _hostHandler;

  final Map<String, ble.Peripheral> _discovered = {};
  final Map<int, List<Uint8List?>> _hostFragments = {};
  final Map<int, List<Uint8List?>> _clientFragments = {};
  final Map<int, Completer<List<int>>> _pendingReplies = {};
  int _nextFrameId = 1;
  bool _exchangeInFlight = false;

  @override
  TransportKind get kind => TransportKind.bluetoothLe;

  @override
  Future<bool> isAvailable() async =>
      _central.state == ble.BluetoothLowEnergyState.poweredOn;

  void _onClientConnectionChanged(
    ble.PeripheralConnectionStateChangedEventArgs event,
  ) {
    if (event.peripheral == _connectedPeripheral &&
        event.state == ble.ConnectionState.disconnected) {
      _connectedPeripheral = null;
      _remoteWrite = null;
      _remoteNotify = null;
      for (final pending in _pendingReplies.values) {
        if (!pending.isCompleted) {
          pending.completeError(StateError('BLE peer disconnected.'));
        }
      }
      _pendingReplies.clear();
      _clientFragments.clear();
    }
  }

  void _onHostConnectionChanged(
    ble.CentralConnectionStateChangedEventArgs event,
  ) {
    if (event.central == _activeCentral &&
        event.state == ble.ConnectionState.disconnected) {
      _activeCentral = null;
      _hostFragments.clear();
    }
  }

  void _onNotifyStateChanged(
    ble.GATTCharacteristicNotifyStateChangedEventArgs event,
  ) {
    if (event.characteristic.uuid == _notifyUuid &&
        !event.state &&
        event.central == _activeCentral) {
      // iOS/macOS expose subscription state even though the plugin does not
      // expose PeripheralManager.connectionStateChanged on those platforms.
      _activeCentral = null;
      _hostFragments.clear();
    }
  }

  Future<List<BluetoothLePeer>> discoverPeers({
    Duration timeout = const Duration(seconds: 8),
  }) async {
    if (Platform.isAndroid && !await _central.authorize()) {
      throw StateError('Bluetooth scan/connect permission was not granted.');
    }
    if (!await isAvailable()) {
      throw StateError('Bluetooth is unavailable or not powered on.');
    }
    final results = <String, BluetoothLePeer>{};
    final subscription = _central.discovered.listen((event) {
      if (!event.advertisement.serviceUUIDs.contains(_serviceUuid)) return;
      final id = event.peripheral.uuid.toString();
      _discovered[id] = event.peripheral;
      results[id] = BluetoothLePeer(
        id: id,
        name: event.advertisement.name ?? 'Nearby Workday device',
        rssi: event.rssi,
      );
    });

    await _central.startDiscovery(serviceUUIDs: [_serviceUuid]);
    try {
      await Future<void>.delayed(timeout);
      return results.values.toList(growable: false);
    } finally {
      await _central.stopDiscovery();
      await subscription.cancel();
    }
  }

  /// Starts GATT peripheral service and BLE advertising. Actual data is not
  /// exposed in advertisements; only the service UUID is advertised.
  Future<void> startHost({required IncomingFrameHandler onFrame}) async {
    if (_localService != null) throw StateError('BLE host already started.');
    if (Platform.isAndroid && !await _peripheral.authorize()) {
      throw StateError('Bluetooth advertising permission was not granted.');
    }
    if (!await _isBlePoweredOn()) {
      throw StateError('Bluetooth is unavailable or not powered on.');
    }
    _hostHandler = onFrame;

    _localWrite = ble.GATTCharacteristic.mutable(
      uuid: _writeUuid,
      properties: const [ble.GATTCharacteristicProperty.write],
      permissions: const [ble.GATTCharacteristicPermission.write],
      descriptors: const [],
    );
    _localNotify = ble.GATTCharacteristic.mutable(
      uuid: _notifyUuid,
      properties: const [ble.GATTCharacteristicProperty.indicate],
      permissions: const [],
      descriptors: const [],
    );
    _localService = ble.GATTService(
      uuid: _serviceUuid,
      isPrimary: true,
      includedServices: const [],
      characteristics: [_localWrite!, _localNotify!],
    );
    try {
      await _peripheral.addService(_localService!);
      await _peripheral.startAdvertising(
        ble.Advertisement(serviceUUIDs: [_serviceUuid]),
      );
    } catch (_) {
      try {
        await _peripheral.stopAdvertising();
        await _peripheral.removeAllServices();
      } catch (_) {
        // Preserve the original native startup error.
      }
      _localService = null;
      _localWrite = null;
      _localNotify = null;
      _hostHandler = null;
      rethrow;
    }
  }

  Future<bool> _isBlePoweredOn() async {
    return _peripheral.state == ble.BluetoothLowEnergyState.poweredOn;
  }

  @override
  Future<void> connect(String peerId) async {
    final peripheral = _discovered[peerId];
    if (peripheral == null) {
      throw StateError('Peer not found. Discover BLE peers before connecting.');
    }
    await disconnect();
    await _central.connect(peripheral);
    _connectedPeripheral = peripheral;
    try {
      final services = await _central.discoverGATT(peripheral);
      ble.GATTCharacteristic? write;
      ble.GATTCharacteristic? notify;
      for (final service in services) {
        if (service.uuid != _serviceUuid) continue;
        for (final characteristic in service.characteristics) {
          if (characteristic.uuid == _writeUuid) write = characteristic;
          if (characteristic.uuid == _notifyUuid) notify = characteristic;
        }
      }
      if (write == null || notify == null) {
        throw StateError('Peer does not expose the $kAppName GATT service.');
      }
      _remoteWrite = write;
      _remoteNotify = notify;
      await _central.setCharacteristicNotifyState(
        peripheral,
        notify,
        state: true,
      );
    } catch (_) {
      await disconnect();
      rethrow;
    }
  }

  @override
  Future<List<int>> exchangeEncryptedFrames(List<int> outboundFrame) async {
    final peripheral = _connectedPeripheral;
    final characteristic = _remoteWrite;
    if (peripheral == null || characteristic == null) {
      throw StateError('Connect to a BLE peer first.');
    }
    if (_exchangeInFlight)
      throw StateError('Concurrent BLE exchanges are not allowed.');
    if (outboundFrame.isEmpty || outboundFrame.length > maxMessageBytes) {
      throw ArgumentError.value(outboundFrame.length, 'outboundFrame.length');
    }

    _exchangeInFlight = true;
    if (_nextFrameId > 0xffffffff) _nextFrameId = 1;
    final frameId = _nextFrameId++;
    final completer = Completer<List<int>>();
    _pendingReplies[frameId] = completer;
    try {
      final maxWrite = await _central.getMaximumWriteLength(
        peripheral,
        type: ble.GATTCharacteristicWriteType.withResponse,
      );
      final chunkPayload = maxWrite - 8;
      if (chunkPayload < 1) throw StateError('BLE write MTU is too small.');
      final chunks = _fragment(frameId, outboundFrame, chunkPayload);
      for (final chunk in chunks) {
        await _central.writeCharacteristic(
          peripheral,
          characteristic,
          value: chunk,
          type: ble.GATTCharacteristicWriteType.withResponse,
        );
      }
      return await completer.future.timeout(const Duration(minutes: 2));
    } finally {
      _pendingReplies.remove(frameId);
      _exchangeInFlight = false;
    }
  }

  void _onNotification(ble.GATTCharacteristicNotifiedEventArgs event) {
    final remoteNotify = _remoteNotify;
    if (remoteNotify == null ||
        event.characteristic.uuid != remoteNotify.uuid ||
        event.peripheral != _connectedPeripheral) {
      return;
    }
    final complete = _acceptFragment(_clientFragments, event.value);
    if (complete == null) return;
    final (id, payload) = complete;
    final waiter = _pendingReplies[id];
    if (waiter != null && !waiter.isCompleted) waiter.complete(payload);
  }

  void _onWriteRequested(ble.GATTCharacteristicWriteRequestedEventArgs event) {
    unawaited(_handleWrite(event));
  }

  Future<void> _handleWrite(
    ble.GATTCharacteristicWriteRequestedEventArgs event,
  ) async {
    if (event.characteristic.uuid != _writeUuid) {
      await _peripheral.respondWriteRequestWithError(
        event.request,
        error: ble.GATTError.writeNotPermitted,
      );
      return;
    }
    try {
      if (event.request.offset != 0) {
        await _peripheral.respondWriteRequestWithError(
          event.request,
          error: ble.GATTError.invalidOffset,
        );
        return;
      }
      _activeCentral ??= event.central;
      if (_activeCentral != event.central) {
        await _peripheral.respondWriteRequestWithError(
          event.request,
          error: ble.GATTError.insufficientAuthorization,
        );
        return;
      }
      await _peripheral.respondWriteRequest(event.request);
      final complete = _acceptFragment(_hostFragments, event.request.value);
      if (complete == null) return;
      final handler = _hostHandler;
      if (handler == null)
        throw StateError('BLE host frame handler is unavailable.');
      final (id, request) = complete;
      final reply = await handler(request);
      if (reply.isEmpty || reply.length > maxMessageBytes) {
        throw StateError('BLE host returned an invalid response frame.');
      }
      final central = _activeCentral;
      if (central == null) return;
      final maxNotify = await _peripheral.getMaximumNotifyLength(central);
      final fragments = _fragment(id, reply, maxNotify - 8);
      for (final fragment in fragments) {
        await _peripheral.notifyCharacteristic(
          central,
          _localNotify!,
          value: fragment,
        );
      }
    } catch (_) {
      // Do not leak frame contents into logs. The caller observes a timeout.
    }
  }

  List<Uint8List> _fragment(int id, List<int> payload, int chunkSize) {
    if (chunkSize <= 0)
      throw StateError('BLE MTU cannot carry a frame header.');
    final count = (payload.length / chunkSize).ceil();
    if (count > 65535)
      throw ArgumentError('BLE frame requires too many chunks.');
    final result = <Uint8List>[];
    for (var index = 0; index < count; index++) {
      final start = index * chunkSize;
      final end = (start + chunkSize < payload.length)
          ? start + chunkSize
          : payload.length;
      final data = payload.sublist(start, end);
      final bytes = Uint8List(8 + data.length);
      final view = ByteData.sublistView(bytes);
      view.setUint32(0, id, Endian.big);
      view.setUint16(4, index, Endian.big);
      view.setUint16(6, count, Endian.big);
      bytes.setRange(8, bytes.length, data);
      result.add(bytes);
    }
    return result;
  }

  (int, List<int>)? _acceptFragment(
    Map<int, List<Uint8List?>> assemblies,
    List<int> fragment,
  ) {
    if (fragment.length < 9) return null;
    final bytes = Uint8List.fromList(fragment);
    final view = ByteData.sublistView(bytes);
    final id = view.getUint32(0, Endian.big);
    final index = view.getUint16(4, Endian.big);
    final count = view.getUint16(6, Endian.big);
    if (count == 0 || index >= count || count > 16384) {
      assemblies.remove(id);
      return null;
    }
    // One in-flight logical message per connection; discard interleaved
    // assemblies instead of risking cross-message fragment confusion.
    assemblies.removeWhere((existingId, _) => existingId != id);
    final pieces = assemblies.putIfAbsent(
      id,
      () => List<Uint8List?>.filled(count, null),
    );
    if (pieces.length != count || pieces[index] != null) {
      assemblies.remove(id);
      return null;
    }
    if (fragment.length > 517) {
      assemblies.remove(id);
      return null;
    }
    pieces[index] = Uint8List.fromList(bytes.sublist(8));
    final accumulatedBytes = pieces.fold<int>(
      0,
      (total, piece) => total + (piece?.length ?? 0),
    );
    if (accumulatedBytes > maxMessageBytes) {
      assemblies.remove(id);
      return null;
    }
    if (pieces.every((piece) => piece != null)) {
      final builder = BytesBuilder(copy: false);
      var totalLength = 0;
      for (final piece in pieces) {
        totalLength += piece!.length;
        if (totalLength > maxMessageBytes) {
          assemblies.remove(id);
          return null;
        }
        builder.add(piece);
      }
      assemblies.remove(id);
      return (id, builder.takeBytes());
    }
    return null;
  }

  @override
  Future<void> disconnect() async {
    final peripheral = _connectedPeripheral;
    _connectedPeripheral = null;
    _remoteWrite = null;
    _remoteNotify = null;
    if (peripheral != null) {
      await _central.disconnect(peripheral);
    }
    for (final pending in _pendingReplies.values) {
      if (!pending.isCompleted) {
        pending.completeError(StateError('BLE transport disconnected.'));
      }
    }
    _pendingReplies.clear();
    _clientFragments.clear();
    _hostFragments.clear();
  }

  Future<void> stopHost() async {
    await _peripheral.stopAdvertising();
    await _peripheral.removeAllServices();
    _localService = null;
    _localWrite = null;
    _localNotify = null;
    _hostHandler = null;
    _activeCentral = null;
    _hostFragments.clear();
  }

  Future<void> dispose() async {
    await disconnect();
    await stopHost();
    await _notificationSubscription.cancel();
    await _writeSubscription.cancel();
    await _clientConnectionSubscription.cancel();
    await _hostConnectionSubscription?.cancel();
    await _notifyStateSubscription.cancel();
  }
}
