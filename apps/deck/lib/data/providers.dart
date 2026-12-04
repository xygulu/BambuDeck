import 'dart:async';

import 'package:bambu_protocol/bambu_protocol.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'cloud_api.dart';
import 'hub_relay.dart';
import 'hub_server.dart';
import 'lan_printer_probe.dart'
    show
        applyLanIps,
        discoverLanPrinterIps,
        lanPrinterAccepts,
        promotableLanIp;
import 'log_buffer.dart';
import 'dart:io' show Socket;
import 'print_events.dart';
import 'printer_link.dart';
import 'printer_profile.dart';
import 'settings_providers.dart';
import 'vision_guard.dart';

export 'printer_link.dart';

/// Composition root bindings - overridden in main.dart (secure storage) and
/// tests (in-memory stores, fake links).
final storeProvider = Provider<PrinterStore>(
    (ref) => throw UnimplementedError('override storeProvider in main()'));

final cloudApiProvider = Provider<CloudApi>((ref) => HttpCloudApi());

/// Connection factory seam: the app binds MQTT; tests bind fakes.
typedef PrinterLinkFactory = PrinterLink Function(PrinterProfile profile);

/// MQTT 命令签名私钥(见 bambu_signing.dart)。App 走未签名直发(依赖打印机
/// 开发者模式,签名补不了 url_enc 加密 + app_cert_install,换盘 2026-10-21),
/// 故保持 null;仅将来实现完整加密签名链路时才需要装载。
String? bambuSigningKeyPem;

final printerLinkFactoryProvider = Provider<PrinterLinkFactory>((ref) =>
    (profile) => MqttPrinterLink(profile, signingKeyPem: bambuSigningKeyPem));

/// The configured printer list (profiles only - live state lives in
/// [connectionProvider]).
class PrintersNotifier extends AsyncNotifier<List<PrinterProfile>> {
  @override
  Future<List<PrinterProfile>> build() async {
    final store = ref.watch(storeProvider);
    return store.load();
  }

  Future<void> add(PrinterProfile profile) async {
    final store = ref.read(storeProvider);
    state = AsyncData([...state.valueOrNull ?? [], profile]);
    await store.save(state.valueOrNull ?? []);
  }

  Future<void> remove(String id) async {
    final store = ref.read(storeProvider);
    // 显式删除 → 记墓碑(2026-11-03)。导出时只有墓碑里的那台才允许从
    // hub.json 消失;存储层降级导致的「读不到」不会被当成删除。
    final gone = (state.valueOrNull ?? []).where((p) => p.id == id).firstOrNull;
    if (gone != null && store is TombstoneStore) {
      await (store as TombstoneStore).addTombstone(gone.serial.trim().isNotEmpty
          ? 's:${gone.serial.trim()}'
          : 'i:${gone.id}');
    }
    state = AsyncData(
        (state.valueOrNull ?? []).where((p) => p.id != id).toList());
    await store.save(state.valueOrNull ?? []);
  }

  /// Config import (FR-10 backup): swaps the whole list, dropping live
  /// connections via the per-id watch in ConnectionNotifier.build.
  Future<void> replaceAll(List<PrinterProfile> printers) async {
    final store = ref.read(storeProvider);
    state = AsyncData(List.of(printers));
    await store.save(state.valueOrNull ?? []);
  }

  PrinterProfile? byId(String id) {
    final list = state.valueOrNull ?? const [];
    for (final p in list) {
      if (p.id == id) return p;
    }
    return null;
  }
}

/// 云端添加的打印机缺 IP 时跑一次 LAN 发现 (SSDP → 8883 扫网+访问码认证),
/// 命中就补 IP 并把云模式升级为 LAN 直连 —— 机内画面、秒级控制、换盘都
/// 依赖直连 (2026-10-31)。无目标或没扫到时不动清单; 有变化经 [replaceAll]
/// 落盘, ConnectionNotifier 按 connectionKey 自动重连。返回是否有变化。
Future<bool> backfillLanIps(PrintersNotifier notifier, List<PrinterProfile> current,
    {void Function(String)? log}) async {
  // 缺 IP / IP 已过期(换网) 由发现内部判定; 这里不再预筛。
  final hits = await discoverLanPrinterIps(current, log: log);
  final next = applyLanIps(current, hits);
  if (next == null) return false;
  await notifier.replaceAll(next);
  for (final p in next) {
    if (p.ip.isNotEmpty && current.firstWhere((q) => q.id == p.id).ip.isEmpty) {
      log?.call('[LAN 发现] ${p.name} → ${p.ip} (LAN 直连)');
    }
  }
  return true;
}

final printersProvider =
    AsyncNotifierProvider<PrintersNotifier, List<PrinterProfile>>(
        PrintersNotifier.new);

/// Reactive single-printer lookup: watches the list and returns the profile
/// with [id], or null while the list is loading / once it is removed. Widgets
/// must use this (via `printersProvider.select`) instead of
/// `printersProvider.notifier.byId(id)` - the notifier listenable does not
/// rebuild on list changes, so a cosmetic edit (机内画面 toggle) would leave
/// the switch and camera tiles stale.
PrinterProfile? printerByIdOf(List<PrinterProfile>? list, String id) {
  if (list == null) return null;
  for (final p in list) {
    if (p.id == id) return p;
  }
  return null;
}

/// Live connection state for one printer (keyed by profile id).
class PrinterConnection {
  const PrinterConnection({
    this.status = BambuConnStatus.disconnected,
    this.state,
    this.lastError,
    this.viaHub = false,
  });

  final BambuConnStatus status;
  final BambuState? state;
  final String? lastError;

  /// 状态/命令/画面正借道 hub 中转 (打印机不在同一局域网, 外网自动切换)。
  final bool viaHub;

  PrinterConnection copyWith({
    BambuConnStatus? status,
    BambuState? state,
    String? lastError,
    bool? viaHub,
  }) =>
      PrinterConnection(
        status: status ?? this.status,
        state: state ?? this.state,
        lastError: lastError ?? this.lastError,
        viaHub: viaHub ?? this.viaHub,
      );

  bool get live =>
      status == BambuConnStatus.connected ||
      status == BambuConnStatus.connecting ||
      status == BambuConnStatus.reconnecting;
}

class ConnectionNotifier extends FamilyNotifier<PrinterConnection, String> {
  PrinterLink? _link;
  StreamSubscription<BambuState>? _stateSub;
  StreamSubscription<BambuConnStatus>? _statusSub;

  /// 外网中转 (hub relay): false = 局域网直连, true = 借道 hub。
  bool _relay = false;
  Timer? _relayEnter; // 直连判死后的延迟切换(一次性)
  Timer? _directProbe; // 中转态下周期性试探直连恢复

  /// Last connection key we wired up; cosmetic edits (name / builtinCam /
  /// model) change the profile object identity and re-run [build], but only
  /// a key change tears down the live link and reconnects.
  (String, String, String, String, CloudRegion, String, String)? _lastConnKey;

  /// Latest connection state, mirrored in a field so [build] can return it
  /// on a no-op rebuild. Riverpod forbids reading `state` inside [build]
  /// (it is uninitialized there), so the cosmetic-edit path must not
  /// `return state` - that threw "Tried to read the state of an
  /// uninitialized provider" and red-screened the app (机内画面 2026-10-20).
  PrinterConnection _current =
      const PrinterConnection(status: BambuConnStatus.disconnected);

  /// 已验证过 / 验证失败的打印机自报 IP,避免状态帧每几秒重探一次。
  final Set<String> _promotionTried = {};

  @override
  PrinterConnection build(String arg) {
    final profile = ref.watch(printersProvider
        .select((list) => list.valueOrNull?.firstWhere((p) => p.id == arg)));

    // Profile gone (removed / still loading): idle.
    if (profile == null) {
      _teardown();
      _cancelRelayTimers();
      _lastConnKey = null;
      _current = const PrinterConnection(status: BambuConnStatus.disconnected);
      return _current;
    }

    ref.onDispose(_teardown);

    // Only connection-relevant fields reconnect. A cosmetic edit must NOT
    // rebuild the page (toggling 机内画面 was reconnecting the whole MQTT
    // link and refreshing the monitor - 反馈 2026-10-20).
    if (profile.connectionKey == _lastConnKey) {
      return _current;
    }
    _lastConnKey = profile.connectionKey;
    // 连接要素变了(ip/访问码/模式): 回到直连起点, 中转交给判死流程重进。
    _relay = false;
    _cancelRelayTimers();
    _teardown();
    _connect(profile);
    _current = const PrinterConnection(status: BambuConnStatus.connecting);
    return _current;
  }

  Future<void> _connect(PrinterProfile profile) async {
    final ep = _relay ? _relayEndpoint : null;
    if (ep == null) _relay = false;
    final link = ep != null
        ? HubRelayLink(ep, profile)
        : ref.read(printerLinkFactoryProvider)(profile);
    _link = link;
    _statusSub = link.status.listen((s) {
      _current = _current.copyWith(status: s, viaHub: _relay);
      state = _current;
      _watchRelay(profile, s);
    });
    _stateSub = link.states.listen((s) {
      final prev = _current.state;
      // 腔灯状态变化落日志: 显示跟不上实物时先看这里 (2026-11-03 反馈
      // 「开关没变化」), 免得再靠截图考古。
      if (prev?.lightState != s.lightState) {
        LogBuffer.instance.add(
            '[腔灯] ${profile.name}: ${prev?.lightState ?? "-"} -> ${s.lightState}');
      }
      _current = _current.copyWith(state: s, lastError: null);
      state = _current;
      printEvents.observe(profile, prev, s);
      visionGuard.observeState(profile, s);
      hubServer.observeState(profile, s);
      unawaited(_maybePromoteLan(profile, s));
    });
    await link.connect();
  }

  void _teardown() {
    _stateSub?.cancel();
    _statusSub?.cancel();
    _stateSub = null;
    _statusSub = null;
    _link?.dispose();
    _link = null;
  }

  // -- 外网中转 (hub relay) ------------------------------------------------
  //
  // LAN 直连持续不连通(人在外网/打印机换 IP 未自愈)且 hub 可达时, 15 秒后
  // 切 hub 中转: 状态、命令、机内画面全部走 hub 的 HTTP/WS。中转态每 60 秒
  // 试探一次直连(8883 TCP), 通了自动切回。云模式打印机不参与 —— 它在外网
  // 本来就能监控。

  HubRelayEndpoint? get _relayEndpoint {
    final s = ref.read(appSettingsProvider).valueOrNull;
    return relayEndpointOf(s);
  }

  void _watchRelay(PrinterProfile profile, BambuConnStatus s) {
    if (profile.mode != PrinterMode.lan) return;
    if (_relay) {
      // 中转连上了: 开始周期性试探直连恢复。
      if (s == BambuConnStatus.connected) _scheduleDirectProbe(profile);
      return;
    }
    if (s == BambuConnStatus.connected) {
      _relayEnter?.cancel();
      _relayEnter = null;
      return;
    }
    // 还没连上(重试中/判死): 起一次 15s 延时, 期间连上了就取消。
    if (_relayEnter == null && _relayEndpoint != null) {
      _relayEnter = Timer(const Duration(seconds: 15), () {
        _relayEnter = null;
        unawaited(_enterRelayIfPossible(profile));
      });
    }
  }

  Future<void> _enterRelayIfPossible(PrinterProfile profile) async {
    final ep = _relayEndpoint;
    if (ep == null || _relay || _link is! MqttPrinterLink) return;
    if (!await ep.isAlive()) return; // hub 也不可达: 留在直连, 失败会再触发
    LogBuffer.instance.add('[中转] ${profile.name}: 直连不可达, 切 hub 中转');
    _relay = true;
    await _reconnect(profile);
  }

  void _scheduleDirectProbe(PrinterProfile profile) {
    _directProbe ??= Timer.periodic(const Duration(seconds: 60), (_) {
      unawaited(_probeDirectAndMaybeSwitch(profile));
    });
  }

  Future<void> _probeDirectAndMaybeSwitch(PrinterProfile profile) async {
    final ip = profile.ip.trim();
    if (ip.isEmpty || !_relay) {
      _directProbe?.cancel();
      _directProbe = null;
      return;
    }
    try {
      final sock = await Socket.connect(ip, 8883,
          timeout: const Duration(seconds: 3));
      sock.destroy();
    } catch (_) {
      return; // 直连仍不通, 维持中转
    }
    LogBuffer.instance.add('[中转] ${profile.name}: 直连恢复, 切回局域网直连');
    _cancelRelayTimers();
    _relay = false;
    await _reconnect(profile);
  }

  void _cancelRelayTimers() {
    _relayEnter?.cancel();
    _relayEnter = null;
    _directProbe?.cancel();
    _directProbe = null;
  }

  Future<void> _reconnect(PrinterProfile profile) async {
    _teardown();
    await _connect(profile);
  }

  /// 云模式打印机的状态帧自带局域网 IP(`net.info[].ip`)。用访问码做一次
  /// LAN MQTT 认证,通了才把打印机的 IP 补上并升级成局域网直连 —— 机内
  /// 摄像头因此马上有地址可播(2026-11-09: 手机上云端添加的打印机摄像头
  /// 不该永远等扫网)。
  ///
  /// 认证不通过(异地 / 路由器隔离)就维持云模式,不做任何改动: 云端监控
  /// 照常,免得把还能用的云连接换成不可达的 LAN。
  Future<void> _maybePromoteLan(PrinterProfile profile, BambuState s) async {
    final ip = promotableLanIp(profile, s.localIp);
    if (ip == null || !_promotionTried.add(ip)) return;
    try {
      if (!await lanPrinterAccepts(ip, profile.accessCode, const Duration(seconds: 3))) {
        return;
      }
    } catch (_) {
      return;
    }
    final list = ref.read(printersProvider).valueOrNull;
    if (list == null) return;
    final current = list.where((p) => p.id == profile.id).toList();
    if (current.isEmpty ||
        current.single.mode != PrinterMode.cloud ||
        current.single.ip.trim().isNotEmpty) {
      return;
    }
    await ref.read(printersProvider.notifier).replaceAll([
      for (final p in list)
        p.id == profile.id
            ? p.copyWith(ip: ip, mode: PrinterMode.lan)
            : p,
    ]);
    LogBuffer.instance.add(
        '[LAN 发现] ${profile.name} 上报地址 $ip, 认证通过, 已转局域网直连');
  }

  // -- commands (no-ops when disconnected) ----------------------------------

  Future<bool> pause() => _link?.pause() ?? Future.value(false);
  Future<bool> resume() => _link?.resume() ?? Future.value(false);
  Future<bool> stop() => _link?.stop() ?? Future.value(false);
  Future<bool> setSpeed(int level) => setSpeedConfirmed(level)
      .then((r) => r.sent, onError: (_) => false);

  /// 调速 + 等打印机确认（纯逻辑见 printer_link.dart 的 [confirmSpeedLevel]）。
  Future<({bool sent, bool confirmed, String? note})> setSpeedConfirmed(
      int level) async {
    final link = _link;
    if (link == null) return (sent: false, confirmed: false, note: null);
    return confirmSpeedLevel(link, level, state: () => _current.state);
  }

  /// 等打印机状态帧里的 spd_lvl 变成 level。
  ///
  /// 走 Bambu Connect 调速时用它做权威确认: Connect 界面上那个百分比是
  /// 云端绕一圈回来的(实测 2~20 秒)，局域网状态帧是打印机直报的(秒级)。
  Future<bool> awaitSpeed(int level,
          {Duration within = const Duration(seconds: 10)}) =>
      awaitSpeedLevel(level, () => _current.state, within: within);
  /// 腔灯开关 + 等打印机回报（见 printer_link.dart 的 [confirmLightState]）。
  /// 只发命令不管回报的话, 固件不主动送 `lights_report` 时开关会永远停在
  /// 旧值(反馈 2026-11-03)。
  Future<bool> setLight(bool on) async {
    final link = _link;
    if (link == null) return false;
    final r = await confirmLightState(link, on, state: () => _current.state);
    return r.sent;
  }
  Future<bool> refresh() => _link?.refresh() ?? Future.value(false);
  Future<bool> printProjectFile({
    required String url,
    String param = 'Metadata/plate_1.gcode',
    String md5 = '',
    String name = 'BambuDeck',
    ({int amsId, int slot})? ams,
  }) =>
      _link?.printProjectFile(
          url: url,
          param: param,
          md5: md5,
          name: name,
          ams: ams) ??
      Future.value(false);
}

final connectionProvider = NotifierProvider.family<ConnectionNotifier,
    PrinterConnection, String>(ConnectionNotifier.new);

/// Cover (plate preview) URL of a printer's latest cloud task - the same
/// picture Bambu Handy shows (反馈 2026-10-20). Keyed by (profile, task):
/// a new job name refetches. Null for LAN-only profiles (no token) or
/// when the account has no covered task; failures degrade to null, the
/// preview is best-effort decoration, never an error surface.
final taskCoverProvider =
    FutureProvider.family<String?, (String, String)>((ref, key) async {
  final (profileId, _) = key;
  final printers = ref.watch(printersProvider).valueOrNull ?? const [];
  PrinterProfile? profile;
  for (final p in printers) {
    if (p.id == profileId) profile = p;
  }
  if (profile == null || profile.token.isEmpty || profile.serial.isEmpty) {
    return null;
  }
  try {
    return await fetchCloudTaskCover(
        profile.token, profile.region, profile.serial);
  } catch (_) {
    return null;
  }
});
