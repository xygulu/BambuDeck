import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../core/theme.dart';
import '../data/bambu_mjpeg_hub.dart';
import '../data/hub_mjpeg_feed.dart';
import '../data/log_buffer.dart';

/// Live view for the A1/P1-family built-in camera: MJPEG frames pushed
/// over TLS :6000. Decodes are capped to ~15 fps - the printer pushes
/// faster than a monitoring tile needs to redraw.
///
/// 帧从 [BambuMjpegHub] 拿, 不是自己开连接: 打印机那边只认一个客户端,
/// App 和网页各开一条会互相踢 (见 [BambuMjpegHub] 的说明)。
///
/// 中转模式([streamUrl] 非空)则不碰打印机: 帧来自 hub 的
/// `/stream/<cameraId>` multipart MJPEG, 外网也能看。
class MjpegTile extends StatefulWidget {
  const MjpegTile({
    super.key,
    required this.host,
    this.port = 6000,
    required this.username,
    required this.password,
    this.label,
    this.streamUrl,
  });

  final String host;
  final int port;
  final String username;
  final String password;
  final String? label;

  /// 非空时走 hub 中转码流(完整 URL, 已带 token), host/port 无效。
  final String? streamUrl;

  @override
  State<MjpegTile> createState() => _MjpegTileState();
}

class _MjpegTileState extends State<MjpegTile> {
  SharedBambuMjpeg? _shared;
  HubMjpegFeed? _feed;
  StreamSubscription<Uint8List>? _sub;
  StreamSubscription<String>? _errSub;
  Uint8List? _jpeg;
  String? _error;
  DateTime _lastPaint = DateTime.fromMillisecondsSinceEpoch(0);
  bool _reconnecting = false;

  static const _minFrameInterval = Duration(milliseconds: 66);

  void _close() {
    _sub?.cancel();
    _sub = null;
    _errSub?.cancel();
    _errSub = null;
    _shared?.release();
    _shared = null;
    _feed?.dispose();
    _feed = null;
  }

  void _open() {
    _close();
    Stream<Uint8List> frames;
    Stream<String> errors;
    Uint8List? latest;
    String? initialError;
    final relay = widget.streamUrl;
    if (relay != null && relay.isNotEmpty) {
      final feed = HubMjpegFeed(relay)..start();
      _feed = feed;
      frames = feed.frames;
      errors = feed.errors;
      latest = null;
      initialError = null;
    } else {
      final shared = BambuMjpegHub.instance.acquire(
          widget.host, widget.port, widget.username, widget.password);
      _shared = shared;
      frames = shared.frames;
      errors = shared.errors;
      latest = shared.latest;
      initialError = shared.error;
    }
    _jpeg = latest ?? _jpeg;
    _reconnecting = false;
    _error = _jpeg == null ? initialError : null;
    _sub = frames.listen(_onFrame);
    _errSub = errors.listen((msg) {
      // 连接层自己会重试; 画面出来过就只在角上标「重连中」。
      LogBuffer.instance.add('[${widget.label ?? "摄像头"}] MJPEG: $msg');
      if (!mounted) return;
      setState(() {
        if (_jpeg == null) {
          _error = msg;
        } else {
          _reconnecting = true;
        }
      });
    });
    if (mounted) setState(() {});
  }

  void _onFrame(Uint8List jpeg) {
    final now = DateTime.now();
    if (now.difference(_lastPaint) < _minFrameInterval) return;
    _lastPaint = now;
    if (!mounted) return;
    setState(() {
      _jpeg = jpeg;
      _reconnecting = false;
      _error = null;
    });
  }

  @override
  void initState() {
    super.initState();
    _open();
  }

  @override
  void didUpdateWidget(MjpegTile old) {
    super.didUpdateWidget(old);
    if (old.host != widget.host ||
        old.port != widget.port ||
        old.username != widget.username ||
        old.password != widget.password ||
        old.streamUrl != widget.streamUrl) {
      _open();
    }
  }

  @override
  void dispose() {
    _close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final jpeg = _jpeg;
    return Stack(
      fit: StackFit.expand,
      children: [
        Container(color: Colors.black),
        if (jpeg != null)
          Image.memory(
            jpeg,
            gaplessPlayback: true,
            fit: BoxFit.contain,
          )
        else if (_error != null)
          _overlay(_error!, retry: true)
        else
          const Center(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              CircularProgressIndicator(),
              SizedBox(height: 8),
              Text('连接打印机摄像头…',
                  style: TextStyle(
                      fontSize: 12, color: DeckColors.textSecondary)),
            ]),
          ),
        if (jpeg != null && _reconnecting)
          const Align(
            alignment: Alignment.topRight,
            child: Padding(
              padding: EdgeInsets.all(6),
              child: _Chip(text: '重连中…'),
            ),
          ),
        if (widget.label != null && widget.label!.isNotEmpty)
          Align(
            alignment: Alignment.bottomLeft,
            child: Padding(
              padding: const EdgeInsets.all(6),
              child: _Chip(text: widget.label!),
            ),
          ),
      ],
    );
  }

  Widget _overlay(String message, {bool retry = false}) => Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(message,
              textAlign: TextAlign.center,
              style: const TextStyle(
                  fontSize: 12, color: DeckColors.textSecondary)),
          if (retry) ...[
            const SizedBox(height: 8),
            IconButton(
              onPressed: _open,
              icon: const Icon(Icons.refresh),
              tooltip: '重连',
            ),
          ],
        ]),
      );
}

class _Chip extends StatelessWidget {
  const _Chip({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.55),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Text(text,
            style: const TextStyle(fontSize: 11, color: Colors.white)),
      );
}
