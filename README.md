# Update All

English · [中文文档](https://github.com/abandoft/update_all/blob/main/README-ZH.md)

Update a Flutter app through Google Play or distribute an installer from your own server.

| Platform | Update method |
| --- | --- |
| Android | Immediate or flexible Google Play updates, or a direct APK |
| Windows | EXE, MSI, MSIX, MSIXBundle, AppX and AppXBundle |
| Linux | Open a DEB or RPM with the system installer |
| iOS | Open a distribution page or an `itms-services` enterprise manifest |

## Update through Google Play

Choose `PlayUpdateMode.immediate` for a full-screen update or `PlayUpdateMode.flexible` to let people use the app during the download.

```dart
Future<UpdatePhase?> startPlayUpdate(PlayUpdateMode preferred) async {
  final info = await Update.checkGooglePlay();
  if (info.phase == UpdatePhase.installing ||
      info.phase == UpdatePhase.installed) {
    return info.phase;
  }

  final mode = info.activeMode ?? preferred;
  if (info.activeMode == null && !info.allowedModes.contains(mode)) return null;
  return (await Update.start(GooglePlayUpdate(mode)).last).phase;
}
```

- **Finish a flexible update.** When the result is `readyToInstall`, offer to restart the app. Call `await Update.completeGooglePlayUpdate()` when the user confirms.
- **Resume the app.** Call `Update.checkGooglePlay()` to refresh the state and available version. The result includes priority, staleness in days and failed preconditions for each mode.
- **Test a release.** Use a Play account that has acquired the app. The new build needs the same application ID and signing key, and a higher version code. [Google Play testing guide](https://developer.android.com/guide/playcore/in-app-updates/test)

## Distribute an installer

On Android, Windows and Linux, pass the installer `Uri` to `InstallerUpdate`. Supply the release's `sha256` to verify the file. A mismatch discards the download.

```dart
Future<void> installFromServer(
  Uri url,
  String sha256,
  void Function(UpdateEvent) onEvent,
) {
  final request = InstallerUpdate(url, sha256: sha256);
  return Update.start(request).forEach(onEvent);
}
```

For direct APK distribution, add the install permission under `<manifest>` in that variant's `AndroidManifest.xml`. Play builds can use the default manifest. [Google Play permission policy](https://support.google.com/googleplay/android-developer/answer/12085295)

```xml
<uses-permission android:name="android.permission.REQUEST_INSTALL_PACKAGES" />
```

## Show progress and results

The first listener on `Update.start(request)` starts the update. Multiple listeners can share the same stream.

- **Download progress.** Read `event.bytesDownloaded`, `event.totalBytes` and `event.percent`. The last two are null when the download size is unknown. Use `Update.watchGooglePlay()` to observe an ongoing Play update.
- **Cancel a download.** Call `Update.cancelDownload()` to stop the active installer download in the current Dart isolate.
- **Outcome.** Check `event.isTerminal`. A final `handedOff` means the system took over, `installed` confirms installation, and `canceled` reports cancellation.
- **Errors.** Catch `UpdateException` and read `kind`. A digest mismatch gives `UpdateErrorKind.checksumFailed`. The original Play error code is in `playErrorCode` when available.

## Installer options

| Task | Option |
| --- | --- |
| Authenticate a download | Set `headers`. Only same-origin redirects retain these headers. |
| Name a desktop package | For a URL ending in `/latest`, set `fileName` to a name with the installer extension, such as `setup.msi`. |
| Download in parallel | `parallelDownloads` defaults to 1 and allows up to 8 connections. A server that ignores ranges triggers a full download. |
| Reuse pieces of the installed APK | Pass `pieces` and the whole-file `sha256`. Supply the signed target APK size, fixed block length and ordered SHA-256 block digests in `InstallerPieceMap`. |
| Select an APK by ABI | Call `Update.getAndroidAbi()` for the device's preferred ABI. |
| Get Android install progress and results | Set `androidInstallMode` to `AndroidInstallMode.packageInstaller`. A self-update can restart the process before the result arrives. |
| Use a custom Android FileProvider | Set `androidProviderAuthority` and add `<cache-path name="installers" path="update_all/" />` to its paths XML. |

Ordinary Android apps open the system install confirmation screen by default. Privileged apps granted `INSTALL_PACKAGES` can install silently.
