part of 'updates.dart';

const _playMethods = MethodChannel('com.godothub.update_all/play');
const _playEvents = EventChannel('com.godothub.update_all/playProgress');
const _playUnavailable = UpdateException(
  UpdateErrorKind.unsupported,
  'Google Play updates require Android.',
);

bool get _supportsPlay =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

Future<T?> _invokePlay<T>(String method) async {
  if (!_supportsPlay) throw _playUnavailable;
  return _playMethods.invokeMethod<T>(method);
}

UpdatePhase _playPhase(Object? status) => switch (status) {
  1 => UpdatePhase.pending,
  2 => UpdatePhase.downloading,
  3 => UpdatePhase.installing,
  4 => UpdatePhase.installed,
  5 => UpdatePhase.failed,
  6 => UpdatePhase.canceled,
  11 => UpdatePhase.readyToInstall,
  _ => UpdatePhase.unknown,
};

Future<PlayUpdateInfo> _checkPlay() async {
  final data = (await _invokePlay<Map<Object?, Object?>>('check'))!;
  final preconditions = <PlayUpdateMode, List<int>>{};
  final allowed = <PlayUpdateMode>{};
  for (final mode in PlayUpdateMode.values) {
    if (data['${mode.name}Allowed'] == true) allowed.add(mode);
    if (data['${mode.name}Preconditions'] case final List codes) {
      preconditions[mode] = List<int>.unmodifiable(codes.cast<int>());
    }
  }
  return PlayUpdateInfo._(
    availability: switch (data['updateAvailability']) {
      1 => PlayAvailability.unavailable,
      2 => PlayAvailability.available,
      3 => PlayAvailability.inProgress,
      _ => PlayAvailability.unknown,
    },
    phase: _playPhase(data['installStatus']),
    activeMode: switch (data['updateTypeInProgress']) {
      'immediate' => PlayUpdateMode.immediate,
      'flexible' => PlayUpdateMode.flexible,
      _ => null,
    },
    allowedModes: Set.unmodifiable(allowed),
    failedPreconditions: Map.unmodifiable(preconditions),
    versionCode: data['availableVersionCode'] as int?,
    packageName: data['packageName'] as String,
    stalenessDays: data['clientVersionStalenessDays'] as int?,
    priority: data['updatePriority'] as int,
    bytesDownloaded: data['bytesDownloaded'] as int,
    totalBytes: data['totalBytesToDownload'] as int,
  );
}

// The event channel has a single native listener shared by observers and flows.
final _playProgress = _playEvents
    .receiveBroadcastStream()
    .map((event) {
      final data = event as Map<Object?, Object?>;
      final phase = _playPhase(data['installStatus']);
      if (phase == UpdatePhase.failed) {
        throw UpdateException(
          UpdateErrorKind.installFailed,
          'Google Play reported a failed install.',
          playErrorCode: data['installErrorCode'] as int?,
        );
      }
      final bytes = data['bytesDownloaded'] as int;
      final total = data['totalBytesToDownload'] as int;
      return UpdateEvent(
        phase,
        percent: total > 0 ? (100 * bytes ~/ total).clamp(0, 100) : null,
        bytesDownloaded: bytes,
        totalBytes: total > 0 ? total : null,
      );
    })
    .handleError((Object error, StackTrace stack) {
      Error.throwWithStackTrace(_exception(error), stack);
    });

Future<void> _runPlay(
  PlayUpdateMode mode,
  void Function(UpdateEvent) emit,
) async {
  if (!_supportsPlay) throw _playUnavailable;
  StreamSubscription<UpdateEvent>? progress;
  try {
    if (mode == PlayUpdateMode.flexible) {
      progress = _playProgress.listen(
        (event) {
          if (event.phase == UpdatePhase.pending ||
              event.phase == UpdatePhase.downloading) {
            emit(event);
          }
        },
        onError: (Object _) {
          // The method result reports the outcome even when observation fails.
        },
      );
    }
    final result = await _invokePlay<String>(mode.name);
    final phase = switch (result) {
      'accepted' =>
        mode == PlayUpdateMode.flexible
            ? UpdatePhase.readyToInstall
            : UpdatePhase.handedOff,
      'canceled' => UpdatePhase.canceled,
      _ => throw const UpdateException(
        UpdateErrorKind.installFailed,
        'Google Play could not start the update.',
      ),
    };
    emit(UpdateEvent(phase));
  } finally {
    await progress?.cancel();
  }
}
