import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';

import 'installer_piece_map.dart';

class DownloadCanceled implements Exception {}

class ChecksumFailure implements Exception {
  const ChecksumFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Each instance owns its connections and writes only inside one private job directory.
class InstallerDownload {
  InstallerDownload(this.url, this.headers, this.onProgress);

  final Uri url;
  final Map<String, String> headers;
  final void Function(int received, int? total) onProgress;
  static const _timeout = Duration(seconds: 30);
  HttpClient? _client;
  bool _canceled = false;

  void cancel() {
    _canceled = true;
    _client?.close(force: true);
  }

  void checkCanceled() {
    if (_canceled) throw DownloadCanceled();
  }

  HttpClient _connect() {
    checkCanceled();
    return _client = HttpClient()
      ..connectionTimeout = _timeout
      ..autoUncompress = false;
  }

  Future<HttpClientResponse> _request(
    String method, {
    String? range,
    String? validator,
  }) async {
    var uri = url;
    var sendHeaders = true;
    for (var redirects = 0; redirects <= 5; redirects++) {
      checkCanceled();
      final request = await _client!.openUrl(method, uri).timeout(_timeout);
      request.followRedirects = false;
      if (sendHeaders) headers.forEach(request.headers.set);
      if (range != null || method == 'HEAD') {
        request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      }
      request.headers.removeAll(HttpHeaders.rangeHeader);
      request.headers.removeAll(HttpHeaders.ifRangeHeader);
      if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
      if (validator != null) {
        request.headers.set(HttpHeaders.ifRangeHeader, validator);
      }
      final response = await request.close().timeout(_timeout);
      if (!response.isRedirect) return response;
      final location = response.headers.value(HttpHeaders.locationHeader);
      await response.listen(null).cancel();
      if (location == null) {
        throw const HttpException('Redirect without Location');
      }
      final next = uri.resolve(location);
      if (!(next.isScheme('https') ||
              (uri.isScheme('http') && next.isScheme('http'))) ||
          next.host.isEmpty ||
          next.userInfo.isNotEmpty) {
        throw const HttpException('Invalid installer redirect');
      }
      sendHeaders = sendHeaders && uri.origin == next.origin;
      uri = next;
    }
    throw const HttpException('Too many installer redirects');
  }

  Stream<List<int>> _body(HttpClientResponse response) {
    final encoding = response.headers.value(HttpHeaders.contentEncodingHeader);
    if (encoding != null && encoding.toLowerCase() != 'identity') {
      throw const HttpException(
        'Unsupported encoding for this installer response',
      );
    }
    return response.timeout(_timeout);
  }

  Future<void> _append(
    Stream<List<int>> data,
    RandomAccessFile output,
    int? expected,
    void Function(int) progress,
  ) async {
    var bytes = 0;
    await for (final chunk in data) {
      checkCanceled();
      bytes += chunk.length;
      if (expected != null && bytes > expected) {
        throw const HttpException('Oversized response');
      }
      await output.writeFrom(chunk);
      progress(chunk.length);
    }
    if (bytes == 0 || (expected != null && bytes != expected)) {
      throw const HttpException('Incomplete installer download');
    }
  }

  Future<void> _save(
    Stream<List<int>> data,
    File file,
    int? expected,
    void Function(int) progress,
  ) async {
    final output = await file.open(mode: FileMode.write);
    try {
      await _append(data, output, expected, progress);
    } finally {
      await output.close();
    }
  }

  Future<HttpClientResponse> _range(
    int start,
    int end,
    int size, {
    String? validator,
  }) async {
    final response = await _request(
      'GET',
      range: 'bytes=$start-$end',
      validator: validator,
    );
    if (response.statusCode != HttpStatus.partialContent ||
        response.headers.value(HttpHeaders.contentRangeHeader) !=
            'bytes $start-$end/$size' ||
        (validator != null &&
            response.headers.value(HttpHeaders.etagHeader) != validator)) {
      throw const HttpException('Server changed or ignored an installer range');
    }
    return response;
  }

  Future<void> _single(File file) async {
    final response = await _request('GET');
    if (response.statusCode != HttpStatus.ok) {
      throw HttpException(
        'Installer request returned HTTP ${response.statusCode}',
      );
    }
    final encoding = response.headers
        .value(HttpHeaders.contentEncodingHeader)
        ?.toLowerCase();
    final compressed = encoding == 'gzip' || encoding == 'x-gzip';
    final data = compressed
        ? gzip.decoder.bind(response.timeout(_timeout))
        : _body(response);
    // Content-Length measures the compressed representation on the wire.
    final size = compressed || response.contentLength < 0
        ? null
        : response.contentLength;
    var bytes = 0;
    onProgress(0, size);
    await _save(data, file, size, (count) => onProgress(bytes += count, size));
  }

  Future<bool> _ranges(File file, int connections, bool hasChecksum) async {
    final probe = await _request('HEAD');
    final size = probe.contentLength;
    final etag = probe.headers.value(HttpHeaders.etagHeader);
    final validator = etag != null && etag.startsWith('"') ? etag : null;
    final supported =
        probe.statusCode == HttpStatus.ok &&
        size >= connections &&
        probe.headers.value(HttpHeaders.acceptRangesHeader)?.toLowerCase() ==
            'bytes' &&
        (validator != null || hasChecksum);
    await probe.drain<void>().timeout(_timeout);
    if (!supported) return false;

    var received = 0;
    final parts = List.generate(
      connections,
      (i) => File('${file.path}.parts/$i'),
    );
    await parts.first.parent.create();
    Future<void> fetch(int i) async {
      final start = size * i ~/ connections;
      final end = size * (i + 1) ~/ connections - 1;
      try {
        final response = await _range(start, end, size, validator: validator);
        await _save(
          _body(response),
          parts[i],
          end - start + 1,
          (count) => onProgress(received += count, size),
        );
      } catch (_) {
        // Wake the other readers before waiting for all part files to close.
        _client?.close(force: true);
        rethrow;
      }
    }

    await Future.wait([for (var i = 0; i < parts.length; i++) fetch(i)]);
    final output = file.openWrite();
    try {
      for (final part in parts) {
        checkCanceled();
        await output.addStream(part.openRead());
      }
    } finally {
      await output.close();
    }
    return true;
  }

  Stream<List<int>> _readPiece(RandomAccessFile base, int length) async* {
    var remaining = length;
    while (remaining > 0) {
      checkCanceled();
      final chunk = await base.read(math.min(remaining, 64 * 1024));
      if (chunk.isEmpty) {
        throw const FileSystemException('Installed APK changed during update');
      }
      remaining -= chunk.length;
      yield chunk;
    }
  }

  Future<bool> _reuseInstalled(
    File target,
    File base,
    InstallerPieceMap pieces,
  ) async {
    final source = await base.open();
    try {
      final oldSize = await source.length();
      final wanted = pieces.hashes.toSet();
      final offsets = <String, int>{};
      for (var offset = 0; offset < oldSize; offset += pieces.pieceLength) {
        final length = math.min(pieces.pieceLength, oldSize - offset);
        final hash = (await sha256.bind(_readPiece(source, length)).first)
            .toString();
        if (wanted.remove(hash)) offsets[hash] = offset;
        if (wanted.isEmpty) break;
      }
      if (offsets.isEmpty) return false;

      final output = await target.open(mode: FileMode.write);
      var received = 0;
      try {
        var i = 0;
        while (i < pieces.hashes.length) {
          checkCanceled();
          final start = i * pieces.pieceLength;
          final local = offsets[pieces.hashes[i++]];
          // Fetch adjacent missing pieces in one request.
          if (local == null) {
            while (i < pieces.hashes.length &&
                !offsets.containsKey(pieces.hashes[i])) {
              i++;
            }
          }
          final end = math.min(i * pieces.pieceLength, pieces.size);
          final Stream<List<int>> data;
          if (local == null) {
            data = _body(await _range(start, end - 1, pieces.size));
          } else {
            await source.setPosition(local);
            data = _readPiece(source, end - start);
          }
          await _append(
            data,
            output,
            end - start,
            (n) => onProgress(received += n, pieces.size),
          );
        }
      } finally {
        await output.close();
      }
      return true;
    } finally {
      await source.close();
    }
  }

  Future<void> _verify(File file, String checksum) async {
    final bytes = file.openRead().map((chunk) {
      checkCanceled();
      return chunk;
    });
    final Digest digest;
    try {
      digest = await sha256.bind(bytes).first;
    } on FileSystemException catch (error) {
      throw ChecksumFailure(error.toString());
    }
    if (digest.toString() != checksum.toLowerCase()) {
      throw const ChecksumFailure(
        'The downloaded installer has a different SHA-256 checksum.',
      );
    }
  }

  Future<void> write(
    File file, {
    required int connections,
    String? checksum,
    File? installedApk,
    InstallerPieceMap? pieces,
  }) async {
    _connect();
    try {
      if (installedApk != null && pieces != null && checksum != null) {
        try {
          if (await _reuseInstalled(file, installedApk, pieces)) {
            await _verify(file, checksum);
            return;
          }
        } on IOException {
          // A changed base or a server without ranges can still supply the full APK.
        } on ChecksumFailure {
          // A stale piece map must never prevent fetching the verified full APK.
        } on TimeoutException {
          // Retry with the normal download path.
        }
        _client?.close(force: true);
        _connect();
      }
      if (connections > 1) {
        try {
          final assembled = await _ranges(
            file,
            connections.clamp(1, 8),
            checksum != null,
          );
          if (assembled) {
            if (checksum != null) await _verify(file, checksum);
            return;
          }
        } on IOException {
          // CDNs may reject HEAD or ignore Range even after advertising support.
        } on ChecksumFailure {
          // Ranges may come from different revisions. Retry one complete response.
        } on TimeoutException {
          // Retry the whole object once.
        } finally {
          final parts = Directory('${file.path}.parts');
          if (await parts.exists()) await parts.delete(recursive: true);
        }
        _client?.close(force: true);
        _connect();
      }
      await _single(file);
      checkCanceled();
      if (checksum != null) await _verify(file, checksum);
      checkCanceled();
    } finally {
      _client?.close(force: true);
      _client = null;
    }
  }
}
