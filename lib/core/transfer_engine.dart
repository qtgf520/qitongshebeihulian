import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'throttle.dart';

/// 单次传输结果。
class TransferOutcome {
  const TransferOutcome({
    required this.ok,
    required this.bytes,
    required this.message,
    this.partial = false,
  });

  final bool ok;

  /// 本次链路累计处理的字节数（续传时为已落盘总字节）。
  final int bytes;
  final String message;

  /// 对端只收了一部分（需要继续续传）。
  final bool partial;

  static TransferOutcome fail(String msg, {int bytes = 0}) =>
      TransferOutcome(ok: false, bytes: bytes, message: msg);
}

/// 传输引擎：把「发文件 / 收文件」的脏活从 MeshController 里抽出来。
///
/// 为什么单独成文件：
/// - v1.4.0 只在 Windows 端 Go 里做了续传，Android 端 `pushFile` 还是裸流直推，
///   两端能力不对称；这里给出 Dart 版等价实现，两端行为对齐。
/// - 限速、退避、续传偏移查询三件事互相咬合，塞进 MeshController 会让 1500 行的
///   状态中枢继续膨胀，拆出来更好测、更好改。
///
/// 设计取舍：
/// - 不做分片并发（多连接抢同一文件会互相覆盖 .part，收益低风险高）；
/// - 退避序列 1s/2s/4s，最多 4 轮，每轮重新查对端真实偏移，绝不假设自己记得的进度；
/// - 每个 chunk 先 `acquire` 令牌再写，保证稳态速率不超过配置值。
class TransferEngine {
  TransferEngine._();

  static final TransferEngine instance = TransferEngine._();

  /// 查询对端已收到的偏移量。
  ///
  /// 返回 `null` 表示对端不支持该接口（老版本）——调用方应退回整包直传。
  Future<Map<String, dynamic>?> uploadStatus({
    required String host,
    required int port,
    required String name,
    Duration timeout = const Duration(seconds: 6),
  }) async {
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final uri = Uri.parse(
        'http://$host:$port/api/upload-status'
        '?name=${Uri.encodeQueryComponent(name)}',
      );
      final req = await client.getUrl(uri).timeout(timeout);
      final resp = await req.close().timeout(timeout);
      if (resp.statusCode != HttpStatus.ok) return null;
      final body = await resp.transform(utf8.decoder).join();
      final decoded = jsonDecode(body);
      if (decoded is! Map) return null;
      return decoded.map((k, v) => MapEntry(k.toString(), v));
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// 把本地文件推送到对端，支持断点续传 + 限速 + 退避重试。
  ///
  /// [onProgress] 会被高频调用（每 chunk 一次），调用方需自行节流 UI 刷新。
  /// [cancelled] 返回 true 时尽快中断（每 chunk 检查一次）。
  Future<TransferOutcome> sendFile({
    required File local,
    required String name,
    required String host,
    required int port,
    TokenBucket? bucket,
    void Function(int done, int total)? onProgress,
    bool Function()? cancelled,
    int maxAttempts = 4,
  }) async {
    final total = await local.length();
    if (total <= 0) {
      return TransferOutcome.fail('本地文件为空或不存在');
    }

    // 先问对端进度：已完整存在就直接收工，避免重复传输。
    var offset = 0;
    final st0 = await uploadStatus(host: host, port: port, name: name);
    if (st0 != null) {
      if (st0['finalized'] == true) {
        onProgress?.call(total, total);
        return TransferOutcome(ok: true, bytes: total, message: '对端已存在同名文件，跳过');
      }
      if (st0['exists'] == true) {
        offset = int.tryParse('${st0['size']}') ?? 0;
        if (offset > total) offset = 0;
      }
    }

    var lastError = '';
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      if (cancelled?.call() == true) {
        return TransferOutcome.fail('已取消', bytes: offset);
      }
      try {
        final res = await _sendOnce(
          local: local,
          name: name,
          host: host,
          port: port,
          total: total,
          offset: offset,
          bucket: bucket,
          onProgress: onProgress,
          cancelled: cancelled,
        );
        if (res.ok) return res;
        lastError = res.message;
        offset = res.bytes;
      } catch (e) {
        lastError = '$e';
      }

      if (attempt >= maxAttempts - 1) break;
      // 退避：1s / 2s / 4s，同时重新核对对端真实偏移（不信任内存里的进度）。
      await Future<void>.delayed(Duration(seconds: 1 << attempt));
      final st = await uploadStatus(host: host, port: port, name: name);
      if (st != null) {
        if (st['finalized'] == true) {
          onProgress?.call(total, total);
          return TransferOutcome(ok: true, bytes: total, message: '对端已收齐');
        }
        offset = int.tryParse('${st['size']}') ?? offset;
        if (offset > total) offset = 0;
      }
    }
    return TransferOutcome.fail(lastError.isEmpty ? '传输失败' : lastError, bytes: offset);
  }

  Future<TransferOutcome> _sendOnce({
    required File local,
    required String name,
    required String host,
    required int port,
    required int total,
    required int offset,
    TokenBucket? bucket,
    void Function(int done, int total)? onProgress,
    bool Function()? cancelled,
  }) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    var sent = offset;
    try {
      final uri = Uri.parse(
        'http://$host:$port/api/upload'
        '?name=${Uri.encodeQueryComponent(name)}'
        '${offset > 0 ? '&offset=$offset' : ''}',
      );
      final req = await client.postUrl(uri).timeout(const Duration(seconds: 10));
      req.headers.set('x-qtlink-rev', '1');
      req.headers.set('x-qtlink-total', '$total');
      req.headers.contentType = ContentType.binary;
      req.contentLength = total - offset;

      await for (final chunk in local.openRead(offset)) {
        if (cancelled?.call() == true) {
          // 中断时保留 .part（服务端不删），下一轮从真实偏移续传。
          client.close(force: true);
          return TransferOutcome.fail('已取消', bytes: sent);
        }
        if (bucket != null) await bucket.acquire(chunk.length);
        req.add(chunk);
        sent += chunk.length;
        onProgress?.call(sent, total);
      }
      final resp = await req.close().timeout(const Duration(seconds: 60));
      final body = await resp.transform(const SystemEncoding().decoder).join();
      if (resp.statusCode >= 200 && resp.statusCode < 300) {
        var partial = false;
        var got = sent;
        try {
          final d = jsonDecode(body);
          if (d is Map) {
            partial = d['partial'] == true;
            got = int.tryParse('${d['size']}') ?? sent;
          }
        } catch (_) {}
        if (partial) {
          // 对端未收满（连接被中途掐断或 total 不匹配）：交给外层重试续传。
          return TransferOutcome(
            ok: false,
            bytes: got,
            message: '对端未收满（$got/$total）',
            partial: true,
          );
        }
        onProgress?.call(total, total);
        return TransferOutcome(ok: true, bytes: got, message: '发送成功');
      }
      return TransferOutcome.fail(
        'HTTP ${resp.statusCode} ${body.trim()}',
        bytes: sent,
      );
    } finally {
      client.close(force: true);
    }
  }

  /// 从对端拉取文件到本地临时文件（支持 Range 续传 + 限速）。
  ///
  /// 续传临时文件名必须确定：`<名字>.dlpart`，这样中断后用同一 [partFile]
  /// 继续追加。调用方负责在成功后把 partFile 交给 store 正式落盘。
  Future<TransferOutcome> recvFile({
    required File partFile,
    required String name,
    required String host,
    required int port,
    TokenBucket? bucket,
    void Function(int done, int total)? onProgress,
    bool Function()? cancelled,
    int maxAttempts = 3,
  }) async {
    var offset = 0;
    try {
      if (await partFile.exists()) offset = await partFile.length();
    } catch (_) {
      offset = 0;
    }

    var lastError = '';
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      if (cancelled?.call() == true) {
        return TransferOutcome.fail('已取消', bytes: offset);
      }
      try {
        final res = await _recvOnce(
          partFile: partFile,
          name: name,
          host: host,
          port: port,
          offset: offset,
          bucket: bucket,
          onProgress: onProgress,
          cancelled: cancelled,
        );
        if (res.ok) return res;
        lastError = res.message;
        offset = res.bytes;
      } catch (e) {
        lastError = '$e';
      }
      // 重新读取真实已下载长度，避免内存值与磁盘不一致。
      try {
        if (await partFile.exists()) offset = await partFile.length();
      } catch (_) {}
      if (attempt >= maxAttempts - 1) break;
      await Future<void>.delayed(Duration(seconds: 1 << attempt));
    }
    return TransferOutcome.fail(lastError.isEmpty ? '下载失败' : lastError, bytes: offset);
  }

  Future<TransferOutcome> _recvOnce({
    required File partFile,
    required String name,
    required String host,
    required int port,
    required int offset,
    TokenBucket? bucket,
    void Function(int done, int total)? onProgress,
    bool Function()? cancelled,
  }) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    IOSink? opened;
    try {
      final uri = Uri.parse(
        'http://$host:$port/api/download'
        '?name=${Uri.encodeQueryComponent(name)}',
      );
      final req = await client.getUrl(uri).timeout(const Duration(seconds: 10));
      if (offset > 0) {
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=$offset-');
      }
      final resp = await req.close().timeout(const Duration(seconds: 20));

      var trim = offset;
      if (resp.statusCode == HttpStatus.ok && offset > 0) {
        // 对端不支持 Range：只能整包重下，把 .part 清零。
        trim = 0;
        try {
          if (await partFile.exists()) await partFile.delete();
        } catch (_) {}
      } else if (resp.statusCode == HttpStatus.requestedRangeNotSatisfiable) {
        // 416：本地 .part 已经 >= 对端文件大小，视为已完成。
        final total = _totalFromContentRange(resp);
        if (total != null && offset >= total) {
          onProgress?.call(offset, total);
          return TransferOutcome(ok: true, bytes: offset, message: '已下载完整');
        }
        return TransferOutcome.fail('对端拒绝续传（416）', bytes: offset);
      } else if (resp.statusCode != HttpStatus.ok &&
          resp.statusCode != HttpStatus.partialContent) {
        return TransferOutcome.fail('HTTP ${resp.statusCode}', bytes: offset);
      }

      final total = _totalFromContentRange(resp) ??
          (resp.contentLength > 0 ? resp.contentLength + trim : 0);

      final sink = partFile.openWrite(
        mode: trim > 0 ? FileMode.append : FileMode.write,
      );
      opened = sink;
      var got = trim;
      await for (final chunk in resp) {
        if (cancelled?.call() == true) {
          await sink.flush();
          await sink.close();
          opened = null;
          return TransferOutcome.fail('已取消', bytes: got);
        }
        if (bucket != null) await bucket.acquire(chunk.length);
        sink.add(chunk);
        got += chunk.length;
        onProgress?.call(got, total);
      }
      await sink.flush();
      await sink.close();
      opened = null;

      if (total > 0 && got < total) {
        return TransferOutcome(
          ok: false,
          bytes: got,
          message: '未收满（$got/$total）',
          partial: true,
        );
      }
      return TransferOutcome(ok: true, bytes: got, message: '下载成功');
    } finally {
      try {
        await opened?.close();
      } catch (_) {}
      client.close(force: true);
    }
  }

  /// 从 `Content-Range: bytes a-b/total` 里取出总长度。
  int? _totalFromContentRange(HttpClientResponse resp) {
    final raw = resp.headers.value('content-range');
    if (raw == null) return null;
    final slash = raw.lastIndexOf('/');
    if (slash < 0) return null;
    final tail = raw.substring(slash + 1).trim();
    if (tail == '*') return null;
    return int.tryParse(tail);
  }
}
