import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bambu_protocol/bambu_protocol.dart';
import 'package:deck/data/hub_relay.dart';
import 'package:deck/data/printer_profile.dart';
import 'package:flutter_test/flutter_test.dart';

/// 外网中转 (hub relay 2026-12-04): 端点解析、hub 快照 → BambuState 映射、
/// 以及对假 hub (本地 HttpServer) 的整链路联调。
void main() {
  test('parse 拆出 base 与 token', () {
    final ep = HubRelayEndpoint.parse('https://bambu.miller.ink/?token=abc123');
    expect(ep, isNotNull);
    expect(ep!.base, 'https://bambu.miller.ink');
    expect(ep.token, 'abc123');
    expect(ep.api('/api/state'),
        'https://bambu.miller.ink/api/state?token=abc123');

    // 非默认端口保留; 空串/裸 host 拒绝。
    final lan = HubRelayEndpoint.parse('http://192.168.24.160:8787/');
    expect(lan!.base, 'http://192.168.24.160:8787');
    expect(lan.token, '');
    expect(HubRelayEndpoint.parse(''), isNull);
    expect(HubRelayEndpoint.parse('bambu.miller.ink'), isNull);
  });

  test('hub 快照映射回 BambuState (含 HMS ecode 还原)', () {
    final s = stateFromHubJson({
      'gcode': 'RUNNING',
      'printing': true,
      'progress': 42,
      'remainingMinutes': 17,
      'layerNum': 120,
      'totalLayers': 300,
      'nozzleTemp': 220.0,
      'nozzleTarget': 220.0,
      'bedTemp': 55.0,
      'bedTarget': 55.0,
      'chamberTemp': 31.0,
      'speedLevel': 2,
      'light': true,
      'stgCur': 7,
      'wifi': -51,
      'ip': '192.168.100.111',
      'printError': 0,
      'fans': {'cooling': 80, 'aux': 10, 'chamber': 0},
      'hms': [
        // HMS_0300-0200-0002-0005 → attr 0x03000200, code 0x00020005
        'HMS_0300-0200-0002-0005',
      ].map((e) => {'code': e}).toList(),
      'ams': {
        'activeId': 0,
        'activeIndex': 1,
        'units': [
          {
            'id': 0,
            'humidity': 3,
            'humidityRaw': 40,
            'temp': 28.5,
            'dry': false,
            'trays': [
              {'present': true, 'color': '#ff8800', 'type': 'PLA', 'remain': 60},
              {'present': false, 'type': '', 'remain': -1},
            ],
          }
        ],
        'vt': {'present': true, 'color': '#00ff00', 'type': 'PETG', 'remain': 90},
      },
    });
    expect(s.gcodeState, GcodeState.running);
    expect(s.printing, isTrue);
    expect(s.progress, 42);
    expect(s.nozzleTemp, 220.0);
    expect(s.fans.cooling, 80);
    expect(s.speedLevel, 2);
    expect(s.lightState, 1);
    expect(s.wifiSignal, -51);
    expect(s.localIp, '192.168.100.111');
    expect(s.hms, hasLength(1));
    expect(s.hms.first.attr, 0x03000200);
    expect(s.hms.first.code, 0x00020005);
    expect(s.hms.first.severity, HmsSeverity.serious);
    final ams = s.ams!;
    expect(ams.activeTrayId, 0);
    expect(ams.activeTrayIndex, 1);
    expect(ams.units.single.humidity, 3);
    expect(ams.units.single.trays.first.colorRrggbb, 0xff8800);
    expect(ams.units.single.trays.first.type, 'PLA');
    expect(ams.vtTray!.present, isTrue);
    expect(ams.present, isTrue);
  });

  test('HubRelayLink 对假 hub: 状态/命令整链路', () async {
    final stateJson = {
      'gcode': 'RUNNING',
      'progress': 7,
      'speedLevel': 1,
      'light': false,
      'hms': <Object>[],
    };
    final commands = <Map>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final base = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      if (req.uri.path == '/api/health') {
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({'version': 'test', 'hub': {}}));
        await req.response.close();
      } else if (req.uri.path == '/api/state') {
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'printers': [
            {'id': 'p1', 'name': 'p1', 'mode': 'lan', 'conn': 'connected',
             'state': stateJson},
          ],
        }));
        await req.response.close();
      } else if (req.uri.path == '/api/control' && req.method == 'POST') {
        final body =
            jsonDecode(await utf8.decoder.bind(req).join()) as Map;
        commands.add(body);
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({'ok': true, 'command': body['command']}));
        await req.response.close();
      } else if (req.uri.path == '/ws') {
        final ws = await WebSocketTransformer.upgrade(req);
        ws.add(jsonEncode({
          'printers': [
            {'id': 'p1', 'conn': 'connected', 'state': stateJson},
          ],
        }));
        // 保持连接: 客户端 25s 心跳超时之前测试早已结束。
        await ws.drain<void>().catchError((_) {});
      } else {
        req.response.statusCode = 404;
        await req.response.close();
      }
    });

    final ep = HubRelayEndpoint.parse('$base/?token=t')!;
    expect(await ep.isAlive(), isTrue);

    final profile = PrinterProfile(
        id: 'p1', name: 'p1', mode: PrinterMode.lan, serial: 'S', ip: '');
    final link = HubRelayLink(ep, profile);
    final statuses = <BambuConnStatus>[];
    final sub = link.status.listen(statuses.add);
    final states = <BambuState>[];
    final statesSub = link.states.listen(states.add);
    await link.connect();

    // GET /api/state 与 WS 首帧都会推同一份快照, 等任意一帧即可。
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (states.isEmpty && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(states, isNotEmpty, reason: '5s 内应收到至少一帧状态');
    final st = states.first;
    expect(st.progress, 7);
    expect(statuses.contains(BambuConnStatus.connected), isTrue,
        reason: 'statuses=$statuses');

    expect(await link.pause(), isTrue);
    expect(await link.resume(), isTrue);
    expect(commands, [
      {'printer': 'p1', 'command': 'pause'},
      {'printer': 'p1', 'command': 'resume'},
    ]);
    expect((await link.setSpeedChecked(2)).sent, isFalse); // 假 hub 无 /api/set

    await sub.cancel();
    await statesSub.cancel();
    link.dispose();
    await server.close(force: true);
  });
}
