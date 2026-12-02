import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:update_all/update_all.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const methods = MethodChannel('com.godothub.update_all/play');
  const events = EventChannel('com.godothub.update_all/playProgress');
  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.android);
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(methods, null);
    messenger.setMockStreamHandler(events, null);
  });

  test(
    'store snapshots express every Google install status in the unified phases',
    () async {
      var status = 0;
      messenger.setMockMethodCallHandler(
        methods,
        (_) async => {
          'updateAvailability': 3,
          'installStatus': status,
          'packageName': 'publisher.app',
          'immediateAllowed': false,
          'flexibleAllowed': false,
          'updatePriority': 0,
          'bytesDownloaded': 0,
          'totalBytesToDownload': 0,
        },
      );
      for (final entry in {
        0: UpdatePhase.unknown,
        1: UpdatePhase.pending,
        2: UpdatePhase.downloading,
        3: UpdatePhase.installing,
        4: UpdatePhase.installed,
        5: UpdatePhase.failed,
        6: UpdatePhase.canceled,
        11: UpdatePhase.readyToInstall,
        999: UpdatePhase.unknown,
      }.entries) {
        status = entry.key;
        expect((await Update.checkGooglePlay()).phase, entry.value);
      }
    },
  );

  test('unsupported platforms receive a typed listener error', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await expectLater(
      Update.watchGooglePlay().first,
      throwsA(
        isA<UpdateException>().having(
          (e) => e.kind,
          'kind',
          UpdateErrorKind.unsupported,
        ),
      ),
    );
  });

  test(
    'returns Play metadata, including future status values, preconditions and byte counts',
    () async {
      messenger.setMockMethodCallHandler(
        methods,
        (call) async => {
          'updateAvailability': 3,
          'updateTypeInProgress': 'immediate',
          'installStatus': 999,
          'immediateAllowed': true,
          'flexibleAllowed': false,
          'immediatePreconditions': [],
          'flexiblePreconditions': [4],
          'availableVersionCode': 17,
          'packageName': 'example',
          'clientVersionStalenessDays': null,
          'updatePriority': 3,
          'bytesDownloaded': 4000000000,
          'totalBytesToDownload': 5000000000,
        },
      );
      final snapshot = await Update.checkGooglePlay();
      expect(snapshot.allowedModes, {PlayUpdateMode.immediate});
      expect(snapshot.failedPreconditions[PlayUpdateMode.flexible], [4]);
      expect(snapshot.failedPreconditions[PlayUpdateMode.immediate], isEmpty);
      expect(
        snapshot.failedPreconditions[PlayUpdateMode.flexible]!.clear,
        throwsUnsupportedError,
      );
      expect(snapshot.activeMode, PlayUpdateMode.immediate);
      expect(snapshot.availability, PlayAvailability.inProgress);
      expect(snapshot.phase, UpdatePhase.unknown);
      expect(snapshot.priority, 3);
      expect(snapshot.packageName, 'example');
      expect(snapshot.versionCode, 17);
      expect(snapshot.stalenessDays, isNull);
      expect(snapshot.bytesDownloaded, 4000000000);
      expect(snapshot.totalBytes, 5000000000);
    },
  );

  test(
    'a flexible operation and a passive observer share progress and finish the download once',
    () async {
      final ready = Completer<MockStreamHandlerEventSink>();
      final result = Completer<String>();
      final calls = <String>[];
      messenger.setMockStreamHandler(
        events,
        MockStreamHandler.inline(onListen: (_, sink) => ready.complete(sink)),
      );
      messenger.setMockMethodCallHandler(methods, (call) async {
        calls.add(call.method);
        if (call.method == 'flexible') return result.future;
        if (call.method == 'complete') return null;
        throw StateError(call.method);
      });
      final stream = Update.start(
        const GooglePlayUpdate(PlayUpdateMode.flexible),
      );
      await Future<void>.delayed(Duration.zero);
      expect(calls, isEmpty);
      final seen = <UpdateEvent>[];
      final done = stream.forEach(seen.add);
      final other = stream.last;
      final observed = Update.watchGooglePlay().take(3).toList();
      final sink = await ready.future;
      for (final (status, bytes) in [(1, 0), (2, 25), (11, 100)]) {
        sink.success({
          'installStatus': status,
          'bytesDownloaded': bytes,
          'totalBytesToDownload': 100,
        });
      }
      expect((await observed).last.phase, UpdatePhase.readyToInstall);
      expect(seen.where((e) => e.isTerminal), isEmpty);
      result.complete('accepted');
      await done;
      expect((await other).phase, UpdatePhase.readyToInstall);
      expect(seen.map((e) => e.phase), [
        UpdatePhase.pending,
        UpdatePhase.downloading,
        UpdatePhase.readyToInstall,
      ]);
      expect(seen[1].percent, 25);
      expect(seen[1].bytesDownloaded, 25);
      expect(seen[1].totalBytes, 100);
      await Update.completeGooglePlayUpdate();
      expect(calls, ['flexible', 'complete']);
    },
  );

  test(
    'immediate updates distinguish handoff, denial and failure and preserve Play errors',
    () async {
      const request = GooglePlayUpdate(PlayUpdateMode.immediate);
      var result = 'accepted';
      messenger.setMockMethodCallHandler(methods, (call) async {
        if (call.method == 'immediate') return result;
        throw PlatformException(
          code: 'PLAY_ERROR',
          message: 'Play unavailable',
          details: -9,
        );
      });
      expect((await Update.start(request).single).phase, UpdatePhase.handedOff);
      result = 'canceled';
      expect((await Update.start(request).single).phase, UpdatePhase.canceled);
      result = 'failed';
      await expectLater(
        Update.start(request).last,
        throwsA(
          isA<UpdateException>().having(
            (e) => e.kind,
            'kind',
            UpdateErrorKind.installFailed,
          ),
        ),
      );
      final error = throwsA(
        isA<UpdateException>()
            .having((e) => e.kind, 'kind', UpdateErrorKind.playService)
            .having((e) => e.platformCode, 'platformCode', 'PLAY_ERROR')
            .having((e) => e.playErrorCode, 'playErrorCode', -9),
      );
      await expectLater(Update.checkGooglePlay(), error);
      await expectLater(Update.completeGooglePlayUpdate(), error);
    },
  );

  test(
    'a passive Play listener exposes a typed install error before any check',
    () async {
      messenger.setMockStreamHandler(
        events,
        MockStreamHandler.inline(
          onListen: (_, sink) => sink.success({
            'installStatus': 5,
            'installErrorCode': -6,
            'bytesDownloaded': 0,
            'totalBytesToDownload': 0,
          }),
        ),
      );
      await expectLater(
        Update.watchGooglePlay().first,
        throwsA(
          isA<UpdateException>()
              .having((e) => e.kind, 'kind', UpdateErrorKind.installFailed)
              .having((e) => e.playErrorCode, 'playErrorCode', -6),
        ),
      );
    },
  );

  test('a failed flexible flow closes with a typed error', () async {
    messenger.setMockStreamHandler(
      events,
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
    messenger.setMockMethodCallHandler(methods, (_) async => 'failed');
    await expectLater(
      Update.start(const GooglePlayUpdate(PlayUpdateMode.flexible)).last,
      throwsA(
        isA<UpdateException>().having(
          (e) => e.kind,
          'kind',
          UpdateErrorKind.installFailed,
        ),
      ),
    );
  });

  test(
    'progress and status listeners share a single native subscription',
    () async {
      final ready = Completer<MockStreamHandlerEventSink>();
      messenger.setMockStreamHandler(
        events,
        MockStreamHandler.inline(onListen: (_, sink) => ready.complete(sink)),
      );
      final progress = Update.watchGooglePlay().first;
      final status = Update.watchGooglePlay()
          .map((event) => event.phase)
          .take(2)
          .toList();
      final sink = await ready.future;
      sink.success({
        'installStatus': 2,
        'bytesDownloaded': 25,
        'totalBytesToDownload': 100,
      });
      sink.success({
        'installStatus': 2,
        'bytesDownloaded': 50,
        'totalBytesToDownload': 100,
      });
      expect((await progress).percent, 25);
      expect(await status, [UpdatePhase.downloading, UpdatePhase.downloading]);
    },
  );
}
