import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bambu_protocol/bambu_protocol.dart';

import 'app_settings.dart';
import 'log_buffer.dart';
import 'printer_link.dart';
import 'printer_profile.dart';

/// 从设置构造中转端点; [AppSettings.relayBase] 为空 = 未启用。
HubRelayEndpoint? relayEndpointOf(AppSettings? s) {
  if (s == null || s.relayBase.isEmpty) return null;
  return HubRelayEndpoint(base: s.relayBase, token: s.relayToken);
}

/// 外网中转(hub relay): 打印机不在同一局域网时, 借道家里的 hub 服务
/// (独立 deck_hub 或 https 隧道地址)读写状态与控制命令。
///
/// 协议与 hub_page.html 完全同源: 所有请求带 `?token=`, 状态走
/// GET /api/state + WS /ws(每条消息都是完整快照), 控制走
/// POST /api/control、/api/set。hub 端零改动 —— 这些路由网页端一直在用。
class HubRelayEndpoint {
  const HubRelayEndpoint({required this.base, required this.token});

  /// 形如 `https://bambu.miller.ink` 或 `http://192.168.24.160:8787`,
  /// 不带路径与 query。
  final String base;
  final String token;

  /// 从用户粘贴的分享地址解析(网页端同款: `https://host/?token=xxx`)。
  static HubRelayEndpoint? parse(String raw) {
    final s = raw.trim();
    if (s.isEmpty) return null;
    final u = Uri.tryParse(s);
    if (u == null || (u.scheme != 'http' && u.scheme != 'https')) return null;
    if (u.host.isEmpty) return null;
    final defaultPort = u.scheme == 'https' ? 443 : 80;
    final portPart =
        (u.hasPort && u.port != defaultPort) ? ':${u.port}' : '';
    return HubRelayEndpoint(
      base: '${u.scheme}://${u.host}$portPart',
      token: u.queryParameters['token'] ?? '',
    );
  }

  String api(String path) => '$base$path?token=${Uri.encodeQueryComponent(token)}';

  /// GET + 解析 JSON, [timeout] 兜底弱网。非 200 或 body 不是 JSON → 抛。
  Future<dynamic> fetchJson(String path,
      {Duration timeout = const Duration(seconds: 8),
      HttpClient? client}) async {
    final owned = client == null;
    final hc = client ?? HttpClient()..connectionTimeout = timeout;
    try {
      final req = await hc.getUrl(Uri.parse(api(path)));
      final res = await req.close().timeout(timeout);
      if (res.statusCode != 200) {
        throw HttpException('HTTP ${res.statusCode}');
      }
      final body =
          await res.transform(utf8.decoder).join().timeout(timeout);
      return jsonDecode(body);
    } finally {
      if (owned) hc.close(force: true);
    }
  }

  /// 服务是否活着(hub 端 /api/health)。进中转前的可达性门。
  Future<bool> isAlive() async {
    try {
      final j = await fetchJson('/api/health',
          timeout: const Duration(seconds: 4));
      return j is Map && (j['hub'] == null || j['hub'] is Map);
    } catch (_) {
      return false;
    }
  }
}

/// hub 快照里 `conn` 字符串 → [BambuConnStatus]。
BambuConnStatus connFromHubLabel(Object? label) => switch (label) {
      'connected' => BambuConnStatus.connected,
      'connecting' => BambuConnStatus.connecting,
      'reconnecting' => BambuConnStatus.reconnecting,
      'error' => BambuConnStatus.error,
      _ => BambuConnStatus.disconnected,
    };

/// hub `_stateJson` → [BambuState]。缺省值与 hub 端序列化一一对应;
/// 摄像头/HMS 说明等装饰字段在这里不需要。
BambuState stateFromHubJson(Map<dynamic, dynamic> j) {
  int i(Object? v) => v is num ? v.toInt() : int.tryParse('$v') ?? 0;
  double d(Object? v) => v is num ? v.toDouble() : double.tryParse('$v') ?? 0;
  final fans = j['fans'];
  final hmsJson = j['hms'];
  final amsJson = j['ams'];
  return BambuState(
    updatedAt: DateTime.now(),
    gcodeState: GcodeState.fromRaw('${j['gcode'] ?? ''}'),
    progress: i(j['progress']),
    remainingMinutes: i(j['remainingMinutes']),
    stgCur: i(j['stgCur']),
    nozzleTemp: d(j['nozzleTemp']),
    nozzleTarget: d(j['nozzleTarget']),
    bedTemp: d(j['bedTemp']),
    bedTarget: d(j['bedTarget']),
    chamberTemp: d(j['chamberTemp']),
    fans: FanSpeeds(
      cooling: i(fans is Map ? fans['cooling'] : null),
      aux: i(fans is Map ? fans['aux'] : null),
      chamber: i(fans is Map ? fans['chamber'] : null),
    ),
    subtaskName: '${j['subtaskName'] ?? ''}',
    layerNum: i(j['layerNum']),
    totalLayers: i(j['totalLayers']),
    wifiSignal: j['wifi'] == null ? null : i(j['wifi']),
    localIp: '${j['ip'] ?? ''}',
    speedLevel: i(j['speedLevel']),
    doorOpen: j['doorOpen'] is bool ? j['doorOpen'] as bool : null,
    lightState: j['light'] == true ? 1 : 0,
    printError: i(j['printError']),
    hms: [
      if (hmsJson is List)
        for (final h in hmsJson) if (h is Map) _hmsFromHub(h),
    ],
    ams: amsJson is Map ? _amsFromHub(amsJson) : null,
  );
}

/// hub 端把 HMS 编码成官方 ecode 串(`HMS_0300-0200-0002-0005`),
/// 原样还原回 attr+code, severity 由 [HmsEntry] 自己推导。
HmsEntry _hmsFromHub(Map h) {
  final hex = '${h['code'] ?? ''}'.replaceAll(RegExp(r'[^0-9a-fA-F]'), '');
  if (hex.length >= 16) {
    return HmsEntry(
      attr: int.parse(hex.substring(0, 8), radix: 16),
      code: int.parse(hex.substring(8, 16), radix: 16),
    );
  }
  final c = h['code'] is num
      ? (h['code'] as num).toInt()
      : int.tryParse('${h['code']}') ?? 0;
  return HmsEntry(attr: 0, code: c);
}

AmsState _amsFromHub(Map j) {
  final units = j['units'];
  return AmsState(
    activeTrayId: j['activeId'] is num ? (j['activeId'] as num).toInt() : null,
    activeTrayIndex:
        j['activeIndex'] is num ? (j['activeIndex'] as num).toInt() : null,
    units: [
      if (units is List)
        for (final u in units)
          if (u is Map)
            AmsUnit(
              id: u['id'] is num ? (u['id'] as num).toInt() : 0,
              humidity: u['humidity'] is num ? (u['humidity'] as num).toInt() : 0,
              humidityRaw:
                  u['humidityRaw'] is num ? (u['humidityRaw'] as num).toInt() : 0,
              tempC: u['temp'] is num ? (u['temp'] as num).toDouble() : 0,
              dryRemainMin: u['dry'] == true ? 1 : 0,
              trays: [
                if (u['trays'] is List)
                  for (final t in u['trays'])
                    if (t is Map) _trayFromHub(t),
              ],
            ),
    ],
    vtTray: j['vt'] is Map ? _trayFromHub(j['vt']) : null,
  );
}

AmsTray _trayFromHub(Map t) {
  final color = '${t['color'] ?? ''}';
  return AmsTray(
    present: t['present'] == true,
    colorRrggbb: color.length == 7 && color.startsWith('#')
        ? int.tryParse(color.substring(1), radix: 16)
        : null,
    type: '${t['type'] ?? ''}',
    remain: t['remain'] is num ? (t['remain'] as num).toInt() : -1,
  );
}

/// 一台打印机的 hub 中转链路: 实现 [PrinterLink], ConnectionNotifier 在
/// 直连判死时用它替换 MQTT 链路, 命令与状态对上层完全透明。
class HubRelayLink implements PrinterLink {
  HubRelayLink(this._ep, this.profile);

  final HubRelayEndpoint _ep;
  final PrinterProfile profile;

  final _states = StreamController<BambuState>.broadcast();
  final _status = StreamController<BambuConnStatus>.broadcast();
  final HttpClient _http = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  WebSocket? _ws;
  var _closed = false;

  @override
  Stream<BambuState> get states => _states.stream;

  @override
  Stream<BambuConnStatus> get status => _status.stream;

  @override
  Future<void> connect() async {
    _status.add(BambuConnStatus.connecting);
    unawaited(_run());
  }

  Future<void> _run() async {
    var backoff = 2;
    while (!_closed) {
      try {
        final snap = await _ep.fetchJson('/api/state', client: _http);
        if (_closed) return;
        if (snap is Map) _applySnapshot(snap);
        await _listenWs();
      } catch (_) {
        if (_closed) return;
        _status.add(BambuConnStatus.reconnecting);
      }
      // 快照/WS 断了就退避重试; hub 恢复后自动续上。
      try {
        await Future<void>.delayed(Duration(seconds: backoff));
      } on StateError {
        return;
      }
      backoff = backoff >= 8 ? 8 : backoff + 2;
    }
  }

  Future<void> _listenWs() async {
    final base = _ep.base.replaceFirst('http', 'ws');
    final ws = await WebSocket.connect('$base/ws?token=${_ep.token}')
        .timeout(const Duration(seconds: 8));
    _ws = ws;
    // dart:io 的 WebSocket 本身就是 Stream; 25s 无消息视为死链重连
    // (hub 每 10s 有心跳, 正常永远打不满)。
    await for (final msg in ws.timeout(const Duration(seconds: 25))) {
      if (msg is String) {
        final j = jsonDecode(msg);
        if (j is Map) _applySnapshot(j);
      }
    }
  }

  void _applySnapshot(Map snap) {
    final printers = snap['printers'];
    if (printers is! List) return;
    Map? mine;
    for (final p in printers) {
      if (p is Map && (p['id'] == profile.id || p['name'] == profile.name)) {
        mine = p;
      }
    }
    if (mine == null) {
      _status.add(BambuConnStatus.disconnected);
      return;
    }
    _status.add(connFromHubLabel(mine['conn']));
    final st = mine['state'];
    if (st is Map) _states.add(stateFromHubJson(st));
  }

  Future<bool> _post(String path, Map<String, dynamic> body) async {
    if (_closed) return false;
    try {
      final req = await _http
          .postUrl(Uri.parse(_ep.api(path)))
          .timeout(const Duration(seconds: 8));
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(body));
      final res = await req.close().timeout(const Duration(seconds: 15));
      final ok = res.statusCode == 200;
      if (ok) {
        final body = await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 10));
        final j = jsonDecode(body);
        return j is Map && j['ok'] == true;
      }
      return false;
    } catch (e) {
      LogBuffer.instance.add('[中转] ${profile.name} 命令失败: $e');
      return false;
    }
  }

  @override
  Future<bool> pause() =>
      _post('/api/control', {'printer': profile.id, 'command': 'pause'});
  @override
  Future<bool> resume() =>
      _post('/api/control', {'printer': profile.id, 'command': 'resume'});
  @override
  Future<bool> stop() =>
      _post('/api/control', {'printer': profile.id, 'command': 'stop'});
  @override
  Future<bool> setSpeed(int level) =>
      _post('/api/set', {'printer': profile.id, 'speed': level});

  /// 中转通道没有固件回执, accepted 留 null: 上层的 confirmSpeedLevel 会
  /// 通过状态帧(WS 推送)自行核对档位。
  @override
  Future<({bool sent, bool? accepted, String? reason})> setSpeedChecked(
          int level) async =>
      (sent: await setSpeed(level), accepted: null, reason: null);

  @override
  Future<bool> setLight(bool on) =>
      _post('/api/set', {'printer': profile.id, 'light': on});

  @override
  Future<bool> refresh() async {
    try {
      final snap = await _ep.fetchJson('/api/state', client: _http);
      if (snap is Map) _applySnapshot(snap);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 中转不派单(3mf 上传走的是 helper 直连, 远端没有)。
  @override
  Future<bool> printProjectFile({
    required String url,
    String param = 'Metadata/plate_1.gcode',
    String md5 = '',
    String name = 'BambuDeck',
    ({int amsId, int slot})? ams,
  }) async {
    LogBuffer.instance.add('[中转] ${profile.name}: 派单不支持在中转通道执行');
    return false;
  }

  @override
  void dispose() {
    if (_closed) return;
    _closed = true;
    _ws?.close();
    _http.close(force: true);
    _status.close();
    _states.close();
  }
}
