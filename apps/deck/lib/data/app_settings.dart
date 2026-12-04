import 'dart:convert';

import 'printer_profile.dart';

/// Kiosk rotation policy (PRD FR-6 自动轮换).
enum KioskMode {
  /// Normal navigation - no auto-rotate.
  off('轮播关'),

  /// Cycle every printer evenly.
  cycle('循环轮播'),

  /// Stay on printing printers; idle ones only get a slow pass.
  printingFirst('优先打印中');

  const KioskMode(this.label);
  final String label;

  KioskMode get next => KioskMode.values[(index + 1) % KioskMode.values.length];
}

/// 列表排序方式 (打印机列表 / 摄像头墙 2026-10-27)。manual = 存储顺序
/// (手动拖动得出的顺序); 其余是对该顺序的实时排序视图, 不改存储。
enum ListSortMode {
  manual('手动拖动'),
  name('按名称'),
  type('按类型'),
  addedTime('按加入时间');

  const ListSortMode(this.label);
  final String label;
}

/// User preferences (PRD FR-10). JSON blob in the same OS secure store as
/// the printer list; everything defaults on so first run needs no setup.
class AppSettings {
  const AppSettings({
    this.notifyOnFinish = true,
    this.notifyOnError = true,
    this.kioskMode = KioskMode.off,
    this.kioskRotateSec = 15,
    this.builtinCamDefault = true,
    this.cameraMuted = false,
    this.ezvizAppKey = '',
    this.ezvizAppSecret = '',
    this.visionEnabled = false,
    this.visionBaseUrl = 'https://open.bigmodel.cn/api/paas/v4',
    this.visionApiKey = '',
    this.visionModel = 'glm-4v-flash',
    this.visionFallbackBaseUrl =
        'https://token-plan.cn-beijing.maas.aliyuncs.com/compatible-mode/v1',
    this.visionFallbackApiKey = '',
    this.visionFallbackModel = 'qwen3.8-flash',
    this.visionIntervalSec = 60,
    this.visionAutoPause = false,
    this.hubEnabled = false,
    this.hubPort = 8787,
    this.hubToken = '',
    this.helperUrl = '',
    this.helperToken = '',
    this.relayBase = '',
    this.relayToken = '',
    this.printerSortMode = ListSortMode.manual,
    this.cameraSortMode = ListSortMode.manual,
  });

  final bool notifyOnFinish;
  final bool notifyOnError;
  final KioskMode kioskMode;
  final int kioskRotateSec;

  /// Global built-in-camera default. Printers whose [PrinterProfile.builtinCam]
  /// is `follow` (the default tri-state) inherit this.
  final bool builtinCamDefault;

  /// Mute state for RTSP camera audio; the tile speaker toggle writes the
  /// same field, so the choice survives restarts (反馈 2026-10-20).
  final bool cameraMuted;

  /// EZVIZ open-platform credentials (萤石云端导入 2026-10-20): the AppKey/
  /// AppSecret pair from open.ys7.com, persisted with the rest of the
  /// settings in the OS secure store. The accessToken is fetched on demand
  /// and never stored - it expires in 7 days anyway.
  final String ezvizAppKey;
  final String ezvizAppSecret;

  /// Vision guard (大模型识别监控画面 2026-10-20): any OpenAI-compatible
  /// vision endpoint. glm-4v-flash (智谱) is the default - it is free and
  /// reads Chinese prompts well. The guard only runs while this is enabled
  /// AND a key is present.
  final bool visionEnabled;
  final String visionBaseUrl;
  final String visionApiKey;
  final String visionModel;

  /// 备用视觉模型 (2026-10-29): 主用 429/超时/挂掉时自动换这一条继续判读。
  /// 默认接阿里云百炼 —— 与智谱不是同一家网关，一边出问题另一边通常还在。
  /// [visionFallbackApiKey] 为空 = 不启用备用。
  final String visionFallbackBaseUrl;
  final String visionFallbackApiKey;
  final String visionFallbackModel;

  final int visionIntervalSec;

  /// Auto-pause a print the model flagged as abnormal (suspected 炒面/空打).
  final bool visionAutoPause;

  /// Web access (服务端和网页端 2026-10-20): when on, the app serves a
  /// monitoring page (printers + live MJPEG views) on the LAN. All
  /// non-page routes require the [hubToken]; it is generated on first
  /// enable and shown in settings for the shareable URL.
  final bool hubEnabled;
  final int hubPort;
  final String hubToken;

  /// 打印/控制服务（bconnect_service.py）的网络地址与令牌。
  ///
  /// 留空 = 用本机 `~/.bambudeck/helper.json`（Mac 上跑的 app 默认就这样）。
  /// 手机/平板没有这个文件，填 `http://<Mac 的 IP>:8799` + 服务令牌即可：
  /// 自动化仍然在那台 Mac 上执行，App 只是通过网络调用它。
  final String helperUrl;
  final String helperToken;

  /// 外网中转 (hub relay 2026-12-04): hub 服务的地址与令牌。打印机不在
  /// 同一局域网时, LAN 直连判死会自动借道这里读写状态/命令/画面。
  /// [relayBase] 形如 `https://bambu.miller.ink`, [relayToken] 是 hub 的
  /// 访问令牌 (设置页粘贴完整分享地址会自动拆开存)。两个都留空 = 关闭。
  final String relayBase;
  final String relayToken;

  /// 打印机列表 / 摄像头墙的排序方式 (2026-10-27)。
  final ListSortMode printerSortMode;
  final ListSortMode cameraSortMode;

  AppSettings copyWith({
    bool? notifyOnFinish,
    bool? notifyOnError,
    KioskMode? kioskMode,
    int? kioskRotateSec,
    bool? builtinCamDefault,
    bool? cameraMuted,
    String? ezvizAppKey,
    String? ezvizAppSecret,
    bool? visionEnabled,
    String? visionBaseUrl,
    String? visionApiKey,
    String? visionModel,
    String? visionFallbackBaseUrl,
    String? visionFallbackApiKey,
    String? visionFallbackModel,
    int? visionIntervalSec,
    bool? visionAutoPause,
    bool? hubEnabled,
    int? hubPort,
    String? hubToken,
    String? helperUrl,
    String? helperToken,
    String? relayBase,
    String? relayToken,
    ListSortMode? printerSortMode,
    ListSortMode? cameraSortMode,
  }) =>
      AppSettings(
        notifyOnFinish: notifyOnFinish ?? this.notifyOnFinish,
        notifyOnError: notifyOnError ?? this.notifyOnError,
        kioskMode: kioskMode ?? this.kioskMode,
        kioskRotateSec: kioskRotateSec ?? this.kioskRotateSec,
        builtinCamDefault: builtinCamDefault ?? this.builtinCamDefault,
        cameraMuted: cameraMuted ?? this.cameraMuted,
        ezvizAppKey: ezvizAppKey ?? this.ezvizAppKey,
        ezvizAppSecret: ezvizAppSecret ?? this.ezvizAppSecret,
        visionEnabled: visionEnabled ?? this.visionEnabled,
        visionBaseUrl: visionBaseUrl ?? this.visionBaseUrl,
        visionApiKey: visionApiKey ?? this.visionApiKey,
        visionModel: visionModel ?? this.visionModel,
        visionFallbackBaseUrl:
            visionFallbackBaseUrl ?? this.visionFallbackBaseUrl,
        visionFallbackApiKey:
            visionFallbackApiKey ?? this.visionFallbackApiKey,
        visionFallbackModel:
            visionFallbackModel ?? this.visionFallbackModel,
        visionIntervalSec: visionIntervalSec ?? this.visionIntervalSec,
        visionAutoPause: visionAutoPause ?? this.visionAutoPause,
        hubEnabled: hubEnabled ?? this.hubEnabled,
        hubPort: hubPort ?? this.hubPort,
        hubToken: hubToken ?? this.hubToken,
        helperUrl: helperUrl ?? this.helperUrl,
        helperToken: helperToken ?? this.helperToken,
        relayBase: relayBase ?? this.relayBase,
        relayToken: relayToken ?? this.relayToken,
        printerSortMode: printerSortMode ?? this.printerSortMode,
        cameraSortMode: cameraSortMode ?? this.cameraSortMode,
      );

  Map<String, dynamic> toJson() => {
        'notifyOnFinish': notifyOnFinish,
        'notifyOnError': notifyOnError,
        'kioskMode': kioskMode.name,
        'kioskRotateSec': kioskRotateSec,
        'builtinCamDefault': builtinCamDefault,
        'cameraMuted': cameraMuted,
        'ezvizAppKey': ezvizAppKey,
        'ezvizAppSecret': ezvizAppSecret,
        'visionEnabled': visionEnabled,
        'visionBaseUrl': visionBaseUrl,
        'visionApiKey': visionApiKey,
        'visionModel': visionModel,
        'visionFallbackBaseUrl': visionFallbackBaseUrl,
        'visionFallbackApiKey': visionFallbackApiKey,
        'visionFallbackModel': visionFallbackModel,
        'visionIntervalSec': visionIntervalSec,
        'visionAutoPause': visionAutoPause,
        'hubEnabled': hubEnabled,
        'hubPort': hubPort,
        'hubToken': hubToken,
        'helperUrl': helperUrl,
        'helperToken': helperToken,
        'relayBase': relayBase,
        'relayToken': relayToken,
        'printerSortMode': printerSortMode.name,
        'cameraSortMode': cameraSortMode.name,
      };

  factory AppSettings.fromJson(Map<String, dynamic> j) => AppSettings(
        notifyOnFinish: j['notifyOnFinish'] as bool? ?? true,
        notifyOnError: j['notifyOnError'] as bool? ?? true,
        kioskMode: KioskMode.values.firstWhere((m) => m.name == j['kioskMode'],
            orElse: () => KioskMode.off),
        kioskRotateSec: j['kioskRotateSec'] as int? ?? 15,
        builtinCamDefault: j['builtinCamDefault'] as bool? ?? true,
        cameraMuted: j['cameraMuted'] as bool? ?? false,
        ezvizAppKey: j['ezvizAppKey'] as String? ?? '',
        ezvizAppSecret: j['ezvizAppSecret'] as String? ?? '',
        visionEnabled: j['visionEnabled'] as bool? ?? false,
        visionBaseUrl: j['visionBaseUrl'] as String? ??
            'https://open.bigmodel.cn/api/paas/v4',
        visionApiKey: j['visionApiKey'] as String? ?? '',
        visionModel: j['visionModel'] as String? ?? 'glm-4v-flash',
        visionFallbackBaseUrl: j['visionFallbackBaseUrl'] as String? ??
            'https://token-plan.cn-beijing.maas.aliyuncs.com/compatible-mode/v1',
        visionFallbackApiKey: j['visionFallbackApiKey'] as String? ?? '',
        visionFallbackModel: j['visionFallbackModel'] as String? ??
            'qwen3.8-flash',
        visionIntervalSec: j['visionIntervalSec'] as int? ?? 60,
        visionAutoPause: j['visionAutoPause'] as bool? ?? false,
        hubEnabled: j['hubEnabled'] as bool? ?? false,
        hubPort: j['hubPort'] as int? ?? 8787,
        hubToken: j['hubToken'] as String? ?? '',
        helperUrl: j['helperUrl'] as String? ?? '',
        helperToken: j['helperToken'] as String? ?? '',
        relayBase: j['relayBase'] as String? ?? '',
        relayToken: j['relayToken'] as String? ?? '',
        printerSortMode: ListSortMode.values.firstWhere(
            (m) => m.name == j['printerSortMode'],
            orElse: () => ListSortMode.manual),
        cameraSortMode: ListSortMode.values.firstWhere(
            (m) => m.name == j['cameraSortMode'],
            orElse: () => ListSortMode.manual),
      );
}

/// Persistence boundary; overridable in tests (same fake as PrinterStore).
abstract class SettingsStore {
  Future<AppSettings> load();
  Future<void> save(AppSettings s);
}

class SecureSettingsStore implements SettingsStore {
  SecureSettingsStore({required this.storage});

  static const _key = 'bambudeck.settings';

  final SecureStorageAdapter storage;

  @override
  Future<AppSettings> load() async {
    final raw = await storage.read(_key);
    if (raw == null || raw.isEmpty) return const AppSettings();
    try {
      return AppSettings.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } on FormatException {
      return const AppSettings();
    }
  }

  @override
  Future<void> save(AppSettings s) =>
      storage.write(_key, jsonEncode(s.toJson()));
}
