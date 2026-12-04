import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

/// hub 的 `/stream/<cameraId>` 多路 MJPEG(multipart/x-mixed-replace)客户端。
///
/// 中转模式下打印机不在本地, A1 的 TLS :6000 直连不可达; hub 已经替我们
/// 拉了画面并以标准 multipart MJPEG 吐出。这里不解析 boundary —— 直接在
/// 字节流里找完整 JPEG(FF D8 … FF D9)逐帧吐出, 对任何 boundary 写法都
/// 成立, 也天然跳过每段的头部。
class HubMjpegFeed {
  HubMjpegFeed(this.url);

  final String url;

  final _frames = StreamController<Uint8List>.broadcast();
  final _errors = StreamController<String>.broadcast();
  HttpClient? _http;
  var _closed = false;
  Stream<Uint8List> get frames => _frames.stream;
  Stream<String> get errors => _errors.stream;

  void start() {
    unawaited(_run());
  }

  Future<void> _run() async {
    var backoff = 2;
    while (!_closed) {
      HttpClient? hc;
      try {
        hc = HttpClient()..connectionTimeout = const Duration(seconds: 8);
        _http = hc;
        final req = await hc.getUrl(Uri.parse(url));
        final res = await req.close().timeout(const Duration(seconds: 10));
        if (res.statusCode != 200) {
          throw HttpException('HTTP ${res.statusCode}');
        }
        backoff = 2;
        final parser = _JpegSplitter(_frames.add);
        await for (final chunk in res) {
          if (_closed) return;
          parser.feed(chunk);
        }
        throw StateError('stream ended');
      } catch (e) {
        if (_closed) return;
        _errors.add('$e');
      } finally {
        hc?.close(force: true);
        _http = null;
      }
      try {
        await Future<void>.delayed(Duration(seconds: backoff));
      } on StateError {
        return;
      }
      backoff = backoff >= 8 ? 8 : backoff + 2;
    }
  }

  void dispose() {
    if (_closed) return;
    _closed = true;
    _http?.close(force: true);
    _frames.close();
    _errors.close();
  }
}

/// 增量字节缓冲, 抠出所有完整 JPEG 帧。帧头帧尾用 SOI/EOI 标记扫描;
/// EOI(FF D9) 之后若紧跟数据则截断缓冲, 防止长流内存膨胀。
class _JpegSplitter {
  _JpegSplitter(this.onFrame);

  final void Function(Uint8List frame) onFrame;
  var _buffered = <int>[];

  void feed(List<int> chunk) {
    _buffered.addAll(chunk);
    while (true) {
      final soi = _find(_buffered, 0, [0xFF, 0xD8]);
      if (soi < 0) {
        // 没有 SOI: 最多留 3 字节尾部(可能被截断的标记), 其余丢弃。
        if (_buffered.length > 3) {
          _buffered = _buffered.sublist(_buffered.length - 3);
        }
        return;
      }
      final eoi = _find(_buffered, soi + 2, [0xFF, 0xD9]);
      if (eoi < 0) {
        if (soi > 0) _buffered = _buffered.sublist(soi);
        return; // 帧还没收完
      }
      final frame = Uint8List.fromList(_buffered.sublist(soi, eoi + 2));
      _buffered = _buffered.sublist(eoi + 2);
      onFrame(frame);
    }
  }

  static int _find(List<int> data, int from, List<int> mark) {
    for (var i = from; i + mark.length <= data.length; i++) {
      var hit = true;
      for (var k = 0; k < mark.length; k++) {
        if (data[i + k] != mark[k]) {
          hit = false;
          break;
        }
      }
      if (hit) return i;
    }
    return -1;
  }
}
