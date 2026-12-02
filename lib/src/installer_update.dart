part of 'updates.dart';

const _apkChannel = MethodChannel('com.godothub.update_all/apk');
_InstallerJob? _activeInstaller;

Future<void> _runInstaller(
  InstallerUpdate request,
  void Function(UpdateEvent) emit,
) async {
  final platform = defaultTargetPlatform;
  if (kIsWeb ||
      !const {
        TargetPlatform.android,
        TargetPlatform.iOS,
        TargetPlatform.windows,
        TargetPlatform.linux,
      }.contains(platform)) {
    throw const UpdateException(
      UpdateErrorKind.unsupported,
      'Installer distribution is unavailable on this platform.',
    );
  }
  final uri = request.url;
  final iosManifest =
      platform == TargetPlatform.iOS && uri.scheme == 'itms-services';
  if ((!iosManifest &&
          (!(uri.isScheme('https') || uri.isScheme('http')) ||
              uri.host.isEmpty)) ||
      uri.userInfo.isNotEmpty) {
    throw const UpdateException(
      UpdateErrorKind.invalidRequest,
      'Expected an HTTP(S) installer URL or an iOS manifest link.',
    );
  }
  final desktop =
      platform == TargetPlatform.windows || platform == TargetPlatform.linux;
  final filename =
      request.fileName ??
      (desktop && uri.pathSegments.isNotEmpty
          ? uri.pathSegments.last
          : 'update.apk');
  if (filename.isEmpty ||
      filename == '.' ||
      filename == '..' ||
      filename.endsWith('.') ||
      filename.endsWith(' ') ||
      RegExp(r'[<>:"/\\|?*\x00-\x1f]').hasMatch(filename) ||
      RegExp(
        r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)',
        caseSensitive: false,
      ).hasMatch(filename)) {
    throw const UpdateException(
      UpdateErrorKind.invalidRequest,
      'Expected a single installer filename.',
    );
  }
  if (request.sha256 != null && !isSha256Checksum(request.sha256)) {
    throw const UpdateException(
      UpdateErrorKind.invalidRequest,
      'Expected a 64-digit SHA-256 checksum.',
    );
  }
  if (request.parallelDownloads < 1) {
    throw const UpdateException(
      UpdateErrorKind.invalidRequest,
      'parallelDownloads must be positive.',
    );
  }
  if (request.pieces != null && request.sha256 == null) {
    throw const UpdateException(
      UpdateErrorKind.invalidRequest,
      'Reusing APK pieces requires the SHA-256 of the complete target.',
    );
  }

  if (desktop) {
    final formats = platform == TargetPlatform.windows
        ? const ['.exe', '.msi', '.msix', '.msixbundle', '.appx', '.appxbundle']
        : const ['.deb', '.rpm'];
    if (!formats.any(filename.toLowerCase().endsWith)) {
      throw const UpdateException(
        UpdateErrorKind.invalidRequest,
        'Expected a system installer package.',
      );
    }
  }
  if (_activeInstaller != null) {
    throw const UpdateException(
      UpdateErrorKind.busy,
      'An installer update is already running.',
    );
  }
  final job = _InstallerJob(emit);
  _activeInstaller = job;
  try {
    final result = await job.run(request, platform, filename);
    emit(result);
  } finally {
    _activeInstaller = null;
    job.finished.complete();
  }
}

class _InstallerJob {
  _InstallerJob(this.emit);
  final void Function(UpdateEvent) emit;
  final finished = Completer<void>();
  InstallerDownload? download;
  bool canceled = false;
  bool installing = false;
  int? lastPercent;
  int receivedBytes = 0;

  Future<void> cancel() async {
    if (installing) return;
    canceled = true;
    download?.cancel();
    await finished.future;
  }

  void progress(int bytes, int? total) {
    final percent = total != null && total > 0
        ? (100 * bytes ~/ total).clamp(0, 100)
        : null;
    final unchanged =
        percent == lastPercent && (percent != null || receivedBytes == bytes);
    receivedBytes = bytes;
    if (unchanged) return;
    lastPercent = percent;
    emit(
      UpdateEvent(
        UpdatePhase.downloading,
        bytesDownloaded: bytes,
        totalBytes: total,
        percent: percent,
      ),
    );
  }

  Future<Directory> _jobDirectory(bool android) async {
    final root = android
        ? Directory((await _apkChannel.invokeMethod<String>('directory'))!)
        : Directory(
            '${(await getApplicationCacheDirectory()).path}/update_all',
          );
    await root.create(recursive: true);
    // A handed-off file must outlive the caller, including an unknown-source settings round trip.
    final cutoff = DateTime.now().subtract(const Duration(days: 2));
    await for (final entry in root.list(followLinks: false)) {
      if (entry is Directory &&
          entry.uri.pathSegments
              .where((s) => s.isNotEmpty)
              .last
              .startsWith('job-')) {
        try {
          if ((await entry.stat()).modified.isBefore(cutoff)) {
            await entry.delete(recursive: true);
          }
        } on FileSystemException {
          // Another engine or the OS may already have reclaimed this cache entry.
        }
      }
    }
    return root.createTemp('job-');
  }

  Future<UpdateEvent> _androidInstall(
    File file,
    String? authority,
    bool session,
  ) async {
    final receivesProgress = ServicesBinding.rootIsolateToken != null;
    if (receivesProgress) {
      _apkChannel.setMethodCallHandler((call) async {
        if (call.method == 'installProgress' &&
            call.arguments['path'] == file.path) {
          emit(
            UpdateEvent(
              UpdatePhase.installing,
              percent: call.arguments['percent'] as int?,
            ),
          );
        }
      });
    }
    try {
      final outcome = await _apkChannel.invokeMethod<String>('install', {
        'path': file.path,
        'authority': authority,
        'session': session,
      });
      return switch (outcome) {
        'launched' => const UpdateEvent(UpdatePhase.handedOff),
        'installed' => const UpdateEvent(UpdatePhase.installed),
        'canceled' => const UpdateEvent(UpdatePhase.canceled),
        _ => throw const UpdateException(
          UpdateErrorKind.installFailed,
          'Unknown Android installer result',
        ),
      };
    } finally {
      if (receivesProgress) _apkChannel.setMethodCallHandler(null);
    }
  }

  Future<UpdateEvent> _openInstaller(Uri uri) async {
    if (await launchUrl(uri, mode: LaunchMode.externalApplication)) {
      return const UpdateEvent(UpdatePhase.handedOff);
    }
    throw const UpdateException(
      UpdateErrorKind.installFailed,
      'Unable to open the system installer.',
    );
  }

  Future<UpdateEvent> run(
    InstallerUpdate request,
    TargetPlatform platform,
    String filename,
  ) async {
    Directory? work;
    var keepFile = false;
    var failure = UpdateErrorKind.internal;
    try {
      if (platform == TargetPlatform.iOS) {
        installing = true;
        failure = UpdateErrorKind.installFailed;
        return await _openInstaller(request.url);
      }
      final android = platform == TargetPlatform.android;
      work = await _jobDirectory(android);
      if (canceled) throw DownloadCanceled();
      final file = File('${work.path}/$filename');
      failure = UpdateErrorKind.downloadFailed;
      emit(const UpdateEvent(UpdatePhase.downloading, bytesDownloaded: 0));
      final transfer = download = InstallerDownload(
        request.url,
        request.headers,
        progress,
      );
      String? base;
      if (android && request.pieces != null) {
        try {
          base = await _apkChannel.invokeMethod<String>('baseApk');
        } on PlatformException {
          // The installed APK is optional. The full download uses the same digest.
        }
      }
      await transfer.write(
        file,
        connections: request.parallelDownloads,
        checksum: request.sha256,
        installedApk: base == null ? null : File(base),
        pieces: request.pieces,
      );
      if (canceled) throw DownloadCanceled();
      progress(receivedBytes, receivedBytes);
      installing = true;
      failure = UpdateErrorKind.installFailed;
      final result = android
          ? await _androidInstall(
              file,
              request.androidProviderAuthority,
              request.androidInstallMode == AndroidInstallMode.packageInstaller,
            )
          : await _openInstaller(file.uri);
      keepFile = result.phase == UpdatePhase.handedOff;
      return result;
    } on ChecksumFailure catch (error) {
      throw UpdateException(UpdateErrorKind.checksumFailed, error.toString());
    } catch (error, stack) {
      if (canceled || error is DownloadCanceled) {
        return const UpdateEvent(UpdatePhase.canceled);
      }
      Error.throwWithStackTrace(_exception(error, fallback: failure), stack);
    } finally {
      if (!keepFile && work != null) {
        try {
          await work.delete(recursive: true);
        } on FileSystemException {
          // The next run can reclaim an orphaned job.
        }
      }
    }
  }
}
