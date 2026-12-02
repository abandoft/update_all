import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:update_all/update_all.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

class _LocalNetwork extends HttpOverrides {}

class _Cache extends PathProviderPlatform {
  _Cache(this.directory);
  final Directory directory;
  @override
  Future<String> getApplicationCachePath() async => directory.path;
}

class _Launcher extends UrlLauncherPlatform {
  final urls = <Uri>[];
  @override
  Null get linkDelegate => null;
  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    urls.add(Uri.parse(url));
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const platform = MethodChannel('com.godothub.update_all/apk');
  final content = List.generate(4099, (i) => i % 251);
  late Directory cache;
  late HttpServer server;
  late String url;
  late List<List<int>> installed;
  late List<MethodCall> calls;

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    cache = await Directory.systemTemp.createTemp('update-all-test-');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    url = 'http://127.0.0.1:${server.port}/installer';
    installed = [];
    calls = [];
    messenger.setMockMethodCallHandler(platform, (call) async {
      calls.add(call);
      if (call.method == 'abi') return 'arm64-v8a';
      if (call.method == 'directory') return cache.path;
      if (call.method == 'baseApk') return '${cache.path}/installed.apk';
      final file = File(call.arguments['path'] as String);
      installed.add(await file.readAsBytes());
      return call.arguments['session'] == true ? 'installed' : 'launched';
    });
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(platform, null);
    debugDefaultTargetPlatformOverride = null;
    await server.close(force: true);
    await cache.delete(recursive: true);
  });

  Matcher failsWith(UpdateErrorKind kind) =>
      throwsA(isA<UpdateException>().having((e) => e.kind, 'kind', kind));

  Future<List<UpdateEvent>> run({
    String? checksum,
    int connections = 1,
    bool session = false,
    InstallerPieceMap? pieces,
  }) => HttpOverrides.runWithHttpOverrides(
    () => Update.start(
      InstallerUpdate(
        Uri.parse(url),
        headers: const {'X-Release': 'beta'},
        fileName: 'release.apk',
        androidProviderAuthority: 'sample.files',
        androidInstallMode: session
            ? AndroidInstallMode.packageInstaller
            : AndroidInstallMode.automatic,
        sha256: checksum,
        parallelDownloads: connections,
        pieces: pieces,
      ),
    ).toList(),
    _LocalNetwork(),
  );

  InstallerPieceMap pieceMap(List<int> target) => InstallerPieceMap(
    size: target.length,
    pieceLength: 4,
    hashes: [
      for (var i = 0; i < target.length; i += 4)
        sha256
            .convert(target.sublist(i, (i + 4).clamp(0, target.length)))
            .toString(),
    ],
  );

  test(
    'installer request shares one session and reports decoded bytes of an unknown size',
    () async {
      var downloads = 0;
      server.listen((request) async {
        downloads++;
        expect(request.headers.value('X-Release'), 'stable');
        final data = gzip.encode(content);
        request.response.headers.set('Content-Encoding', 'gzip');
        request.response.contentLength = data.length;
        request.response.add(data);
        await request.response.close();
      });
      final headers = {'X-Release': 'stable'};
      final request = InstallerUpdate(
        Uri.parse(url),
        headers: headers,
        sha256: sha256.convert(content).toString(),
        fileName: 'sample.apk',
        androidProviderAuthority: 'publisher.files',
        androidInstallMode: AndroidInstallMode.packageInstaller,
      );
      headers.clear();
      await HttpOverrides.runWithHttpOverrides(() async {
        final stream = Update.start(request);
        await Future<void>.delayed(Duration.zero);
        expect(calls, isEmpty);
        expect(stream.isBroadcast, isTrue);
        final events = stream.toList();
        final last = stream.last;
        final all = await events;
        expect((await last).phase, UpdatePhase.installed);
        expect(all.where((e) => e.isTerminal), hasLength(1));
        final progress = all.where((e) => e.phase == UpdatePhase.downloading);
        expect(
          progress.any(
            (e) =>
                (e.bytesDownloaded ?? 0) > 0 &&
                e.totalBytes == null &&
                e.percent == null,
          ),
          isTrue,
        );
        expect(progress.last.bytesDownloaded, content.length);
        expect(progress.last.totalBytes, content.length);
        expect(progress.last.percent, 100);
      }, _LocalNetwork());
      expect(downloads, 1);
      final args = calls.singleWhere((c) => c.method == 'install').arguments;
      expect(args['authority'], 'publisher.files');
      expect(args['session'], true);
      expect(args['path'], endsWith('/sample.apk'));
      expect(installed.single, content);
      expect(await Update.getAndroidAbi(), 'arm64-v8a');
    },
  );

  test(
    'a verified piece map can hand off the installer using only the installed APK',
    () async {
      var requests = 0;
      server.listen((request) async {
        requests++;
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      });
      await File('${cache.path}/installed.apk').writeAsBytes(content);
      final digest = sha256.convert(content).toString();
      final request = InstallerUpdate(
        Uri.parse(url),
        sha256: digest,
        pieces: InstallerPieceMap(
          size: content.length,
          pieceLength: content.length,
          hashes: [digest],
        ),
      );
      final result = await HttpOverrides.runWithHttpOverrides(
        () => Update.start(request).last,
        _LocalNetwork(),
      );
      expect(result.phase, UpdatePhase.handedOff);
      expect(requests, 0);
      expect(calls.map((call) => call.method), [
        'directory',
        'baseApk',
        'install',
      ]);
      expect(calls.last.arguments['session'], isFalse);
      expect(installed.single, content);
    },
  );

  test(
    'unified API reports invalid input, checksum mismatch and unsupported platforms as typed errors',
    () async {
      server.listen((request) async {
        request.response.add(content);
        await request.response.close();
      });
      Future<void> expectError(InstallerUpdate request, UpdateErrorKind kind) =>
          HttpOverrides.runWithHttpOverrides(
            () => expectLater(
              Update.start(request).last,
              throwsA(
                isA<UpdateException>().having((e) => e.kind, 'kind', kind),
              ),
            ),
            _LocalNetwork(),
          );
      await expectError(
        InstallerUpdate(Uri.file('/bad')),
        UpdateErrorKind.invalidRequest,
      );
      expect(calls, isEmpty);
      await expectError(
        InstallerUpdate(Uri.parse(url), sha256: '0' * 64),
        UpdateErrorKind.checksumFailed,
      );
      expect(installed, isEmpty);
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      await expectError(
        InstallerUpdate(Uri.parse(url)),
        UpdateErrorKind.unsupported,
      );
    },
  );

  test(
    'installer cancellation and a competing request have different outcomes',
    () async {
      final connected = Completer<void>();
      final release = Completer<void>();
      server.listen((request) async {
        connected.complete();
        await release.future;
        await request.response.close();
      });
      await HttpOverrides.runWithHttpOverrides(() async {
        final request = InstallerUpdate(Uri.parse(url));
        final last = Update.start(request).last;
        try {
          await connected.future;
          await expectLater(
            Update.start(request).last,
            throwsA(
              isA<UpdateException>().having(
                (e) => e.kind,
                'kind',
                UpdateErrorKind.busy,
              ),
            ),
          );
          await Update.cancelDownload();
          expect((await last).phase, UpdatePhase.canceled);
          expect(installed, isEmpty);
        } finally {
          release.complete();
        }
      }, _LocalNetwork());
    },
  );

  test(
    'reuses reordered APK pieces and fetches only contiguous missing bytes',
    () async {
      final base = File('${cache.path}/installed.apk');
      await base.writeAsBytes([5, 6, 7, 8, 1, 2, 3, 4]);
      final target = [
        1,
        2,
        3,
        4,
        13,
        14,
        15,
        16,
        17,
        18,
        19,
        20,
        5,
        6,
        7,
        8,
        21,
        22,
      ];
      final ranges = <String>[];
      server.listen((req) async {
        final range = req.headers.value('range')!;
        ranges.add(range);
        final bounds = range.substring(6).split('-').map(int.parse).toList();
        req.response.statusCode = 206;
        req.response.headers.set(
          'Content-Range',
          'bytes ${bounds.first}-${bounds.last}/${target.length}',
        );
        req.response.add(target.sublist(bounds.first, bounds.last + 1));
        await req.response.close();
      });
      final events = await run(
        pieces: pieceMap(target),
        checksum: sha256.convert(target).toString(),
      );
      expect(ranges, ['bytes=4-11', 'bytes=16-17']);
      expect(events.last.phase, UpdatePhase.handedOff);
      expect(installed.single, target);
    },
  );

  test('a stale piece map falls back to a verified full file', () async {
    final base = [1, 2, 3, 4];
    await File('${cache.path}/installed.apk').writeAsBytes(base);
    final target = [5, 6, 7, 8];
    var fullRequests = 0;
    server.listen((req) async {
      expect(req.headers.value('range'), isNull);
      fullRequests++;
      req.response.add(target);
      await req.response.close();
    });
    await expectLater(
      run(pieces: pieceMap(base)),
      failsWith(UpdateErrorKind.invalidRequest),
    );
    expect(
      (await run(
        pieces: pieceMap(base),
        checksum: sha256.convert(target).toString(),
      )).last.phase,
      UpdatePhase.handedOff,
    );
    await expectLater(
      run(pieces: pieceMap(base), checksum: '0' * 64),
      failsWith(UpdateErrorKind.checksumFailed),
    );
    expect(fullRequests, 2);
    expect(installed, [target]);
  });

  test('a failed base APK lookup still permits a verified update', () async {
    messenger.setMockMethodCallHandler(platform, (call) async {
      if (call.method == 'directory') return cache.path;
      if (call.method == 'baseApk') {
        throw PlatformException(code: 'INSTALL_ERROR');
      }
      installed.add(await File(call.arguments['path']).readAsBytes());
      return 'launched';
    });
    server.listen((req) async {
      expect(req.headers.value('range'), isNull);
      req.response.add(content);
      await req.response.close();
    });
    final events = await run(
      pieces: pieceMap(content),
      checksum: sha256.convert(content).toString(),
    );
    expect(events.last.phase, UpdatePhase.handedOff);
    expect(installed, [content]);
  });

  test('missing APK permission stops the job before downloading', () async {
    messenger.setMockMethodCallHandler(platform, (call) async {
      expect(call.method, 'directory');
      throw PlatformException(code: 'PERMISSION_DENIED');
    });
    await expectLater(
      run(),
      throwsA(
        isA<UpdateException>()
            .having((e) => e.kind, 'kind', UpdateErrorKind.permissionDenied)
            .having((e) => e.platformCode, 'platformCode', 'PERMISSION_DENIED'),
      ),
    );
    expect(await cache.list().toList(), isEmpty);
  });

  test(
    'refuses unsafe paths and malformed digests before making a request',
    () async {
      expect(await Update.getAndroidAbi(), 'arm64-v8a');
      for (final name in [
        '../outside',
        r'..\outside',
        '..',
        '',
        'D:setup',
        'aux.msi',
      ]) {
        await expectLater(
          Update.start(InstallerUpdate(Uri.parse(url), fileName: name)).last,
          failsWith(UpdateErrorKind.invalidRequest),
        );
      }
      await expectLater(
        run(checksum: 'x'),
        failsWith(UpdateErrorKind.invalidRequest),
      );
      await expectLater(
        run(connections: 0),
        failsWith(UpdateErrorKind.invalidRequest),
      );
      await expectLater(
        Update.start(InstallerUpdate(Uri.file('/tmp/setup'))).last,
        failsWith(UpdateErrorKind.invalidRequest),
      );
      expect(calls.map((call) => call.method), ['abi']);
    },
  );

  test(
    'authenticates, downloads bounded ranges and verifies the assembled installer',
    () async {
      final ranges = <String>[];
      server.listen((req) async {
        expect(req.headers.value('X-Release'), 'beta');
        final res = req.response;
        res.headers.set('ETag', '"build-7"');
        if (req.method == 'HEAD') {
          res.headers.set('Accept-Ranges', 'bytes');
          res.contentLength = content.length;
        } else {
          final range = req.headers.value('range')!;
          ranges.add(range);
          expect(req.headers.value('if-range'), '"build-7"');
          final bounds = range.substring(6).split('-').map(int.parse).toList();
          res.statusCode = 206;
          res.headers.set(
            'Content-Range',
            'bytes ${bounds.first}-${bounds.last}/${content.length}',
          );
          res.add(content.sublist(bounds.first, bounds.last + 1));
        }
        await res.close();
      });
      final events = await run(
        connections: 12,
        checksum: sha256.convert(content).toString().toUpperCase(),
        session: true,
      );
      expect(ranges.toSet(), hasLength(8));
      expect(installed.single, content);
      expect(calls.last.arguments['authority'], 'sample.files');
      expect(calls.last.arguments['path'], endsWith('/release.apk'));
      expect(events.last.phase, UpdatePhase.installed);
      expect(events.first.percent, isNull);
      expect(events.any((event) => event.percent == 100), isTrue);
      expect(events.last.percent, isNull);
      expect(await cache.list().toList(), isEmpty);
    },
  );

  test(
    'falls back to one full GET when a CDN ignores the requested ranges',
    () async {
      var full = 0;
      server.listen((req) async {
        final res = req.response;
        if (req.method == 'HEAD') {
          res.headers.set('Accept-Ranges', 'bytes');
          res.headers.set('ETag', '"first"');
          res.contentLength = content.length;
        } else if (req.headers.value('range') != null) {
          res.add([9]);
        } else {
          full++;
          res.add(content);
        }
        await res.close();
      });
      final events = await run(connections: 3);
      expect(full, 1);
      expect(installed.single, content);
      expect(events.last.phase, UpdatePhase.handedOff);
      expect(await File(calls.last.arguments['path']).exists(), isTrue);
    },
  );

  test(
    'retries mixed ranges once and verifies the full response before handoff',
    () async {
      var full = 0;
      var ranges = 0;
      final stale = List.filled(content.length, 0);
      server.listen((req) async {
        final res = req.response;
        final range = req.headers.value('range');
        if (req.method == 'HEAD') {
          res.headers.set('Accept-Ranges', 'bytes');
          res.contentLength = content.length;
        } else if (range != null) {
          final bounds = range.substring(6).split('-').map(int.parse).toList();
          res.statusCode = 206;
          res.headers.set(
            'Content-Range',
            'bytes ${bounds.first}-${bounds.last}/${content.length}',
          );
          res.add(stale.sublist(bounds.first, bounds.last + 1));
          ranges++;
        } else {
          res.add(full++ == 0 ? content : stale);
        }
        await res.close();
      });
      final checksum = sha256.convert(content).toString();
      final first = await run(checksum: checksum, connections: 2);
      await expectLater(
        run(checksum: checksum, connections: 2),
        failsWith(UpdateErrorKind.checksumFailed),
      );
      expect(first.last.phase, UpdatePhase.handedOff);
      expect(installed, [content]);
      expect(ranges, 4);
      expect(full, 2);
    },
  );

  test(
    'closes on HTTP and checksum errors, discards partial files and permits retry',
    () async {
      var attempts = 0;
      server.listen((req) async {
        if (attempts++ == 0) req.response.statusCode = 404;
        req.response.add(content);
        await req.response.close();
      });
      await expectLater(run(), failsWith(UpdateErrorKind.downloadFailed));
      await expectLater(
        run(checksum: '0' * 64),
        failsWith(UpdateErrorKind.checksumFailed),
      );
      expect(installed, isEmpty);
      expect(await cache.list().toList(), isEmpty);
      expect((await run()).last.phase, UpdatePhase.handedOff);
      expect(installed.single, content);
    },
  );

  test(
    'cancel interrupts the active request and competing callers cannot replace it',
    () async {
      final connected = Completer<void>();
      final release = Completer<void>();
      server.listen((req) async {
        if (!connected.isCompleted) {
          connected.complete();
          await release.future;
        }
        req.response.add(content);
        await req.response.close();
      });
      final first = run();
      await connected.future;
      await expectLater(run(), failsWith(UpdateErrorKind.busy));
      await Update.cancelDownload();
      try {
        expect(
          (await first.timeout(const Duration(seconds: 3))).last.phase,
          UpdatePhase.canceled,
        );
      } finally {
        release.complete();
      }
      expect(installed, isEmpty);
      expect(await cache.list().toList(), isEmpty);
      expect((await run()).last.phase, UpdatePhase.handedOff);
    },
  );

  test(
    'session progress and installer failure are distinct from a successful handoff',
    () async {
      server.listen((req) async {
        req.response.add(content);
        await req.response.close();
      });
      messenger.setMockMethodCallHandler(platform, (call) async {
        if (call.method == 'directory') return cache.path;
        await messenger.handlePlatformMessage(
          platform.name,
          platform.codec.encodeMethodCall(
            MethodCall('installProgress', {
              'path': call.arguments['path'],
              'percent': 51,
            }),
          ),
          null,
        );
        throw PlatformException(
          code: 'INSTALL_ERROR',
          message: 'Installer rejected the APK',
        );
      });
      final events = <UpdateEvent>[];
      await HttpOverrides.runWithHttpOverrides(
        () => expectLater(
          Update.start(
            InstallerUpdate(
              Uri.parse(url),
              androidInstallMode: AndroidInstallMode.packageInstaller,
            ),
          ).forEach(events.add),
          failsWith(UpdateErrorKind.installFailed),
        ),
        _LocalNetwork(),
      );
      final progress = events.singleWhere(
        (event) => event.phase == UpdatePhase.installing,
      );
      expect(progress.percent, 51);
      expect(progress.isTerminal, isFalse);
      expect(events.any((e) => e.isTerminal), isFalse);
      expect(await cache.list().toList(), isEmpty);
    },
  );

  test(
    'desktop packages and iOS distribution links reach the platform launcher',
    () async {
      final oldCache = PathProviderPlatform.instance;
      final oldLauncher = UrlLauncherPlatform.instance;
      final launcher = _Launcher();
      PathProviderPlatform.instance = _Cache(cache);
      UrlLauncherPlatform.instance = launcher;
      addTearDown(() {
        PathProviderPlatform.instance = oldCache;
        UrlLauncherPlatform.instance = oldLauncher;
      });
      server.listen((req) async {
        req.response.add(content);
        await req.response.close();
      });
      for (final entry in {
        TargetPlatform.windows: 'release.msix',
        TargetPlatform.linux: 'release.deb',
      }.entries) {
        debugDefaultTargetPlatformOverride = entry.key;
        final events = await HttpOverrides.runWithHttpOverrides(
          () => Update.start(
            InstallerUpdate(Uri.parse(url), fileName: entry.value),
          ).toList(),
          _LocalNetwork(),
        );
        expect(events.last.phase, UpdatePhase.handedOff);
        expect(await File.fromUri(launcher.urls.last).readAsBytes(), content);
      }
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      const manifest =
          'itms-services://?action=download-manifest&url=https%3A%2F%2Fexample.org%2Fapp.plist';
      expect(
        (await Update.start(InstallerUpdate(Uri.parse(manifest))).single).phase,
        UpdatePhase.handedOff,
      );
      expect(launcher.urls.last, Uri.parse(manifest));
      expect(calls, isEmpty);
    },
  );

  test(
    'drops custom credentials when an installer redirects across origins',
    () async {
      final cdn = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => cdn.close(force: true));
      server.listen(
        (req) => req.response.redirect(
          Uri.parse('http://127.0.0.1:${cdn.port}/release.apk'),
        ),
      );
      cdn.listen((req) async {
        expect(req.headers.value('X-Release'), isNull);
        req.response.add(content);
        await req.response.close();
      });
      expect((await run()).last.phase, UpdatePhase.handedOff);
    },
  );

  test(
    'cancel closes every range connection and a retry can start as soon as it returns',
    () async {
      final downloading = Completer<void>();
      final releaseServer = Completer<void>();
      var ranges = 0;
      var full = 0;
      server.listen((req) async {
        final response = req.response;
        if (req.method == 'HEAD') {
          response.headers.set('Accept-Ranges', 'bytes');
          response.headers.set('ETag', '"test"');
          response.contentLength = content.length;
        } else if (req.headers.value('range') != null) {
          if (++ranges == 3) downloading.complete();
          await releaseServer.future;
        } else {
          full++;
          response.add(content);
        }
        await response.close();
      });
      final first = run(connections: 3);
      try {
        await downloading.future.timeout(const Duration(seconds: 10));
        await Update.cancelDownload().timeout(const Duration(seconds: 5));
        final retry = run();
        expect((await first).last.phase, UpdatePhase.canceled);
        expect((await retry).last.phase, UpdatePhase.handedOff);
        expect(full, 1);
        expect(installed, [content]);
      } finally {
        releaseServer.complete();
      }
    },
  );
}
