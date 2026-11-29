import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'camera_profile.dart';
import 'ezviz_cloud.dart';
import 'ezviz_session.dart';

/// 萤石云端取流 (直接读云端 2026-11-03).
///
/// A cloud camera ([CameraSourceType.ezviz]) is identified by its serial
/// alone; its playback address is a signed FLV/HLS live address from the
/// EZVIZ open platform that **expires** (we request 5 minutes of
/// validity). This cache resolves one per serial on demand, hands out
/// only unexpired entries via [cached], and refetches when a consumer
/// reports the stream dead ([markFailed]) - the App 画面块 and the hub
/// web relay both heal through it without persisting anything to disk.
class EzvizStreamCache {
  EzvizStreamCache({
    required this.session,
    this.ttl = const Duration(minutes: 4),
    this.expireSeconds = 300,
    this.log,
    this.playlistReader,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final EzvizSession session;
  final Duration ttl;
  final int expireSeconds;
  final void Function(String line)? log;

  /// Test seam: reads the HLS playlist body; defaults to a real GET.
  final Future<String?> Function(Uri url)? playlistReader;
  final DateTime Function() _now;

  final _entries = <String, _Entry>{};
  final _pending = <String, Future<String?>>{};
  final _lastForceFetch = <String, DateTime>{};
  final _lastEncryptOff = <String, DateTime>{};

  /// How soon after a failure another forced refetch may run - mpv fires
  /// several error events for one dead stream, and a device that is
  /// offline would otherwise be polled once per error.
  static const _forceMinInterval = Duration(seconds: 15);

  /// 同一个序列号两次自动关闭视频加密的最小间隔 - 平台侧真关掉之前不反复
  /// 打这个写接口; 萤石App 若过几天又打开开关, 超过这个间隔就会自愈。
  static const _encryptOffMinInterval = Duration(minutes: 10);

  /// 一头撞在平台额度上的错误码: 换协议/重试都没用, 只能等额度恢复或换源。
  static const _fatalCodes = {'60019', '9048', '9049'};

  /// 解析失败后的冷却: 网页端的画面挂载每次重连都会重新问一次, 平台接口
  /// 频率才 20 次/分钟 —— 失败的串号在冷却期内直接回上次的结果, 不重打。
  static const _failCooldown = Duration(seconds: 60);
  final _failures = <String, ({Object error, DateTime at})>{};

  /// The current address for [serial], or null when there is none or it
  /// has aged past [ttl] (the platform expires it shortly after; handing
  /// out a dead address just burns the consumer's retry budget).
  String? cached(String serial) {
    final e = _entries[serial];
    if (e == null) return null;
    if (_now().difference(e.fetchedAt) >= ttl) return null;
    return e.url;
  }

  /// Resolves (or reuses) the live address for [serial]. Concurrent calls
  /// share one request; [force] bypasses the TTL - used on mount and on
  /// stream failure, still rate-limited by [_forceMinInterval].
  Future<String?> fetch(String serial, {bool force = false}) {
    serial = serial.trim();
    if (serial.isEmpty) return Future.value(null);
    final e = _entries[serial];
    if (!force && e != null && _now().difference(e.fetchedAt) < ttl) {
      return Future.value(e.url);
    }
    if (!force && _coolingDown(serial)) return Future.value(null);
    if (force) {
      final last = _lastForceFetch[serial];
      if (last != null && _now().difference(last) < _forceMinInterval) {
        // Inside the throttle window: an expired address is worthless, so
        // report none - the consumer retries and the next window fetches.
        return Future.value(cached(serial));
      }
      _lastForceFetch[serial] = _now();
    }
    return _flight(serial).catchError((Object err) {
      log?.call('[ezviz] $serial 取流地址失败: $err');
      return null;
    });
  }

  /// 冷却期内的失败结果 (null = 没有, 可以真去解析)。
  bool _coolingDown(String serial) {
    final f = _failures[serial];
    if (f == null) return false;
    if (_now().difference(f.at) >= _failCooldown) {
      _failures.remove(serial);
      return false;
    }
    return true;
  }

  /// Single-flight resolution shared by [fetch] and [fetchOrThrow].
  /// 注意这里不能用 `_pending[serial] ??= ...whenComplete(() => _pending.remove(...))`:
  /// map 的值就是 Future 本身, 箭头闭包会把 remove 返回的**那条 Future**交给
  /// whenComplete, 而 whenComplete 会 await 回调返回的 Future —— 等于 future
  /// 等它自己的完成, 永久挂死 (dart run/flutter test 双双实测)。块体返回 void
  /// 才安全; 单飞也改成显式判重, 不用 ??=。这条 future 会把解析错误抛给调用方,
  /// [fetch] 在外面接住转 null, [fetchOrThrow] 原样放行。
  Future<String?> _flight(String serial) {
    final existing = _pending[serial];
    if (existing != null) return existing;
    final Future<String?> f = () async {
      try {
        return await _resolve(serial);
      } catch (e) {
        // 失败也记下来: [fetch] 和 [fetchOrThrow] 两条路都要按冷却期退避。
        _failures[serial] = (error: e, at: _now());
        rethrow;
      } finally {
        _pending.remove(serial);
      }
    }();
    _pending[serial] = f;
    return f;
  }

  /// Stream died - drop the cached address and pull a fresh one so the
  /// next [fetch] (or relay retry) reconnects with a valid signature.
  void invalidate(String serial) {
    _entries.remove(serial.trim());
  }

  /// Like [fetch] but rethrows the resolution error - 导入界面要把「加密已开启」
  /// 这类平台原因直接摆给用户 (泛泛的「取流失败」没法行动)。
  Future<String?> fetchOrThrow(String serial) {
    serial = serial.trim();
    if (serial.isEmpty) return Future.value(null);
    final e = _entries[serial];
    if (e != null && _now().difference(e.fetchedAt) < ttl) {
      return Future.value(e.url);
    }
    if (_coolingDown(serial)) {
      final f = _failures[serial];
      if (f != null) return Future.error(f.error);
    }
    return _flight(serial);
  }

  Future<String?> _resolve(String serial) async {
    // 协议顺序 (2026-11-29): 萤石 FLV 网关开始对老设备一律回 404 —— 地址接口
    // 仍然 200, 只有真去拉流才炸; 而网页端的 ffmpeg 只认 http/rtsp, RTMP 会被
    // 当「不支持的源」丢回黑屏。所以 HLS (https) 固定优先, FLV 排后面兜底
    // (以前按断流次数在两者间来回切, 一翻到 FLV 就再也回不来)。
    const order = [2, 4];
    final url = await session.run<String>((token) async {
      Object? lastError;
      for (final protocol in order) {
        try {
          return await _live(token, serial, protocol: protocol);
        } on EzvizApiException catch (e) {
          // 平台侧的硬拒绝换协议也一样 (加密已开启 / 套餐额度已失效),
          // 直接把那条更可行动的抛出去。
          if (_fatalCodes.contains(e.code)) rethrow;
          lastError = e;
        }
      }
      throw lastError!;
    });
    _entries[serial] = _Entry(url: url, fetchedAt: _now());
    _failures.remove(serial);
    log?.call('[ezviz] $serial 取流地址已刷新 '
        '(${Uri.parse(url).scheme}, ${Uri.parse(url).host})');
    return url;
  }

  /// One live-address call, healing 60019 加密已开启: a device with 视频加密
  /// switched on refuses *every* cloud stream, so the fix is the platform's
  /// encrypt/off followed by one retry (用户 2026-11-03 同意自动关闭).
  /// 萤石App 过几天可能又把开关打开, 所以按 [_encryptOffMinInterval] 节流
  /// 重试, 而不是只做一次。
  Future<String> _live(String token, String serial,
      {required int protocol}) async {
    Future<String> call({int supportH265 = 0}) =>
        session.client.liveAddress(token, serial,
            protocol: protocol,
            quality: 1,
            expireSeconds: expireSeconds,
            supportH265: supportH265);
    try {
      return await _guard(await call());
    } on EzvizApiException catch (e) {
      // H.265 智能编码设备: 不带 supportH265=1 平台直接拒(「视频编码类型
      // 非 H264」)。media_kit 能解 H.265, 带参重试一次即可 (2026-11-03)。
      if (e.code != '60019') {
        if (e.message.contains('H264') || e.message.contains('H265')) {
          return _guard(await call(supportH265: 1));
        }
        rethrow;
      }
      final last = _lastEncryptOff[serial];
      if (last != null && _now().difference(last) < _encryptOffMinInterval) {
        rethrow;
      }
      _lastEncryptOff[serial] = _now();
      log?.call('[ezviz] $serial 视频加密已开启, 尝试自动关闭');
      try {
        await session.client.encryptOff(token, serial);
      } on EzvizApiException catch (off) {
        // 平台可能要设备验证码才让关 (20010) - 这时只能引导用户去App里关。
        throw EzvizApiException(
            '60019',
            '视频加密已开启, 自动关闭失败(${off.message})'
                '——请在萤石App该摄像头设置里关闭视频加密');
      }
      return _guard(await call());
    }
  }

  /// 地址接口对「其实取不到流」照样回 200: 套餐额度失效时媒体网关只在内容里
  /// 塞一段 4 秒的 `ErrCode/9048_0.ts` 错误片 (2026-11-29 实测: 两台摄像头都
  /// 只回这个, `/live/video/list` 并发为 0)。播放器会把它当正常流反复重连,
  /// 一晚上白打几百次接口。取到地址顺手读一眼清单, 是错误卡就把原因抛出去。
  Future<String> _guard(String url) async {
    final u = Uri.tryParse(url);
    if (u == null || !u.path.endsWith('.m3u8')) return url;
    String? body;
    try {
      body = await (playlistReader ?? _httpGet)(u);
    } catch (_) {
      return url; // 探测本身失败不该连累播放
    }
    final code = body == null ? null : _errCodeOf(body);
    if (code == null) return url;
    throw EzvizApiException(code, _errText(code));
  }

  static String? _errCodeOf(String playlist) =>
      RegExp(r'ErrCode/(\d+)').firstMatch(playlist)?.group(1);

  static String _errText(String code) => switch (code) {
        '9048' => '开放平台并发路数已用满或套餐额度失效'
            '(免费套餐 120 天到期后取流就会被切断), 改用本地 RTSP 更稳',
        '9049' => '开放平台带宽超限 (免费套餐 1 Mbps)',
        _ => '平台拒绝取流 ($code)',
      };

  static Future<String?> _httpGet(Uri url) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8);
    try {
      final resp = await (await client.getUrl(url))
          .close()
          .timeout(const Duration(seconds: 8));
      if (resp.statusCode != 200) return null;
      return await resp
          .transform(const Utf8Decoder(allowMalformed: true))
          .join()
          .timeout(const Duration(seconds: 8));
    } finally {
      client.close(force: true);
    }
  }
}

class _Entry {
  const _Entry({required this.url, required this.fetchedAt});

  final String url;
  final DateTime fetchedAt;
}
