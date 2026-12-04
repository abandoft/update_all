import 'dart:async';
import 'dart:io';

import 'package:base_kit/base_kit.dart'
    show LaunchMode, getApplicationCacheDirectory, launchUrl;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'installer_download.dart';
import 'installer_piece_map.dart';

part 'installer_update.dart';
part 'play_update.dart';

/// The source and options for one [Update.start] operation.
sealed class UpdateRequest {
  const UpdateRequest();
}

/// A flexible update downloads while the app stays usable. An immediate
/// update hands control to Google Play's full-screen flow.
enum PlayUpdateMode { flexible, immediate }

/// Starts or rejoins a Google Play update of the given [mode].
final class GooglePlayUpdate extends UpdateRequest {
  const GooglePlayUpdate(this.mode);
  final PlayUpdateMode mode;
}

/// Automatic mode uses the system confirmation UI for ordinary apps and a
/// PackageInstaller session for a host granted the platform install privilege.
enum AndroidInstallMode { automatic, packageInstaller }

/// Downloads an installer or opens an iOS distribution URL.
final class InstallerUpdate extends UpdateRequest {
  InstallerUpdate(
    this.url, {
    Map<String, String> headers = const {},
    this.fileName,
    this.sha256,
    this.androidInstallMode = AndroidInstallMode.automatic,
    this.androidProviderAuthority,
    this.parallelDownloads = 1,
    this.pieces,
  }) : headers = Map.unmodifiable(headers);

  final Uri url;

  /// Sent to the original origin and its same-origin redirects.
  final Map<String, String> headers;
  final String? fileName, sha256, androidProviderAuthority;
  final AndroidInstallMode androidInstallMode;

  /// Maximum concurrent HTTP ranges, limited to eight.
  final int parallelDownloads;

  /// Verified pieces of the target APK that can be reused from the installed
  /// APK on Android. Requires [sha256] for the complete download.
  final InstallerPieceMap? pieces;
}

/// A handoff means the OS or Google Play accepted control. An installed event
/// means an installation was confirmed. A flexible download ends at readyToInstall.
enum UpdatePhase {
  unknown,
  pending,
  downloading,
  readyToInstall,
  installing,
  handedOff,
  installed,
  canceled,

  /// A previous installation failed in the store snapshot. A running
  /// operation reports its failure as an [UpdateException] on the stream.
  failed,
}

/// Progress or an outcome from either update source.
final class UpdateEvent {
  const UpdateEvent(
    this.phase, {
    this.percent,
    this.bytesDownloaded,
    this.totalBytes,
  });

  final UpdatePhase phase;

  /// Whole percentage, or null when the size or progress is unknown.
  final int? percent;
  final int? bytesDownloaded, totalBytes;

  /// Whether a start operation finishes here. The passive Play observer can
  /// continue across operations.
  bool get isTerminal => switch (phase) {
    UpdatePhase.readyToInstall ||
    UpdatePhase.handedOff ||
    UpdatePhase.installed ||
    UpdatePhase.canceled ||
    UpdatePhase.failed => true,
    _ => false,
  };
}

enum UpdateErrorKind {
  invalidRequest,
  unsupported,
  busy,
  permissionDenied,
  downloadFailed,
  checksumFailed,
  installFailed,
  noActivity,
  playService,
  internal,
}

/// Errors from update streams and update commands use the same type.
final class UpdateException implements Exception {
  const UpdateException(
    this.kind,
    this.message, {
    this.platformCode,
    this.playErrorCode,
  });

  final UpdateErrorKind kind;
  final String message;
  final String? platformCode;

  /// Original Google Play InstallErrorCode, when available.
  final int? playErrorCode;

  @override
  String toString() => 'UpdateException($kind): $message';
}

enum PlayAvailability { unknown, unavailable, available, inProgress }

/// Eligibility for each Play update mode and the last install state.
final class PlayUpdateInfo {
  const PlayUpdateInfo._({
    required this.availability,
    required this.activeMode,
    required this.phase,
    required this.allowedModes,
    required this.failedPreconditions,
    required this.versionCode,
    required this.packageName,
    required this.stalenessDays,
    required this.priority,
    required this.bytesDownloaded,
    required this.totalBytes,
  });

  final PlayAvailability availability;
  final PlayUpdateMode? activeMode;
  final UpdatePhase phase;
  final Set<PlayUpdateMode> allowedModes;

  /// A missing entry means Play supplied no precondition list for that mode.
  final Map<PlayUpdateMode, List<int>> failedPreconditions;
  final int? versionCode, stalenessDays;
  final String packageName;
  final int priority, bytesDownloaded, totalBytes;
}

/// Starts updates from either source and exposes source-specific commands.
abstract final class Update {
  /// Listening starts one operation. Its listeners share a broadcast stream.
  /// A successful stream ends with one terminal event. Operational failures
  /// end it with [UpdateException]. Unsubscribing only stops observation.
  static Stream<UpdateEvent> start(UpdateRequest request) {
    late final StreamController<UpdateEvent> events;
    var started = false;
    Future<void> run() async {
      try {
        switch (request) {
          case InstallerUpdate():
            await _runInstaller(request, events.add);
          case GooglePlayUpdate():
            await _runPlay(request.mode, events.add);
        }
      } catch (error, stack) {
        events.addError(_exception(error), stack);
      } finally {
        await events.close();
      }
    }

    events = StreamController<UpdateEvent>.broadcast(
      onListen: () {
        if (!started) {
          started = true;
          unawaited(run());
        }
      },
    );
    return events.stream;
  }

  /// Google Play controls release availability. For installer URLs the
  /// publisher selects the target version before calling [start].
  static Future<PlayUpdateInfo> checkGooglePlay() => _command(_checkPlay);

  /// Observes Play even when an update started in a previous app session.
  static Stream<UpdateEvent> watchGooglePlay() =>
      _supportsPlay ? _playProgress : Stream.error(_playUnavailable);

  /// Asks Play to install a flexible update that is ready to install.
  static Future<void> completeGooglePlayUpdate() =>
      _command(() => _invokePlay<void>('complete'));

  /// Cancels the active installer download in this isolate and waits for cleanup.
  static Future<void> cancelDownload() async => _activeInstaller?.cancel();

  /// Preferred Android ABI for selecting a split APK, or null elsewhere.
  static Future<String?> getAndroidAbi() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return null;
    return _command(() => _apkChannel.invokeMethod<String>('abi'));
  }

  static Future<T> _command<T>(Future<T> Function() action) async {
    try {
      return await action();
    } catch (error, stack) {
      Error.throwWithStackTrace(_exception(error), stack);
    }
  }
}

UpdateException _exception(
  Object error, {
  UpdateErrorKind fallback = UpdateErrorKind.internal,
}) {
  if (error is UpdateException) return error;
  if (error is MissingPluginException) {
    return UpdateException(
      UpdateErrorKind.unsupported,
      error.message ?? 'Platform implementation unavailable.',
    );
  }
  if (error is PlatformException) {
    final kind = switch (error.code) {
      'UNSUPPORTED' => UpdateErrorKind.unsupported,
      'ALREADY_RUNNING' || 'UPDATE_IN_PROGRESS' => UpdateErrorKind.busy,
      'NO_ACTIVITY' => UpdateErrorKind.noActivity,
      'PERMISSION_DENIED' => UpdateErrorKind.permissionDenied,
      'PLAY_ERROR' || 'TASK_CANCELED' => UpdateErrorKind.playService,
      'INSTALL_ERROR' => UpdateErrorKind.installFailed,
      _ => fallback,
    };
    return UpdateException(
      kind,
      error.message ?? error.code,
      platformCode: error.code,
      playErrorCode: kind == UpdateErrorKind.playService && error.details is int
          ? error.details as int
          : null,
    );
  }
  return UpdateException(fallback, error.toString());
}
