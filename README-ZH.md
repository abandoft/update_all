# Update All

[English](https://github.com/abandoft/update_all) · 中文文档

在 Flutter 应用中通过 Google Play 更新，或从自己的服务器分发安装包。

| 平台 | 更新方式 |
| --- | --- |
| Android | Google Play 即时更新、灵活更新，或直发 APK |
| Windows | EXE、MSI、MSIX、MSIXBundle、AppX、AppXBundle |
| Linux | 通过系统安装器打开 DEB 或 RPM |
| iOS | 打开分发页面或 `itms-services` 企业分发清单 |

## 通过 Google Play 更新

选择 `PlayUpdateMode.immediate` 打开全屏更新，或选择 `PlayUpdateMode.flexible` 让用户在下载时继续使用应用。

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

- **下载就绪**　灵活更新返回 `readyToInstall` 后，提示用户重启。用户确认后调用 `await Update.completeGooglePlayUpdate()`。
- **回到前台**　用 `Update.checkGooglePlay()` 刷新状态和可用版本。返回值还提供优先级、更新可用天数和各模式未满足的条件。
- **测试**　使用已从 Play 获取该应用的账号。新包须使用相同的应用 ID 和签名，并提高版本代码。[Google Play 测试指南](https://developer.android.com/guide/playcore/in-app-updates/test)

## 从服务器分发安装包

在 Android、Windows 和 Linux 上，将安装包的 `Uri` 传给 `InstallerUpdate`。可用发布服务提供的 `sha256` 校验整包，校验失败会丢弃文件。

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

Android 直发 APK 时，在该渠道的 `AndroidManifest.xml` 的 `<manifest>` 下添加安装权限。Play 渠道可使用默认清单。[Google Play 权限说明](https://support.google.com/googleplay/android-developer/answer/12085295)

```xml
<uses-permission android:name="android.permission.REQUEST_INSTALL_PACKAGES" />
```

## 显示进度与结果

首次监听 `Update.start(request)` 返回的流时会启动更新。同一条流上的监听者共享这次更新。

- **下载进度**　读取 `event.bytesDownloaded`、`event.totalBytes` 和 `event.percent`。下载总量未知时，后两项为 `null`。用 `Update.watchGooglePlay()` 也可监听已有的 Play 更新。
- **取消下载**　调用 `Update.cancelDownload()` 取消当前 Dart isolate 中的安装包下载。
- **结果**　用 `event.isTerminal` 判断本次操作是否结束。`handedOff` 表示系统已接手，`installed` 表示已确认安装，`canceled` 表示已取消。
- **错误**　捕获 `UpdateException` 后读取 `kind`。整包校验失败为 `UpdateErrorKind.checksumFailed`，Play 返回的原始错误码在 `playErrorCode` 中。

## 安装包选项

| 需求 | 用法 |
| --- | --- |
| 下载鉴权 | 用 `headers` 设置请求头。仅同源重定向会继续携带这些头。 |
| 指定桌面安装包名 | 下载地址以 `/latest` 结尾时，用 `fileName` 指定文件名，例如 `setup.msi`。 |
| 分段下载 | `parallelDownloads` 默认为 1，最多 8 个连接。服务器忽略 Range 时改为完整下载。 |
| 复用已安装 APK 的数据块 | 传入 `pieces` 和整包 `sha256`。`InstallerPieceMap` 需要签名后的目标 APK 大小、固定块长和按文件顺序排列的各块 SHA-256。 |
| 按 ABI 选择 APK | 用 `Update.getAndroidAbi()` 获取设备首选 ABI。 |
| 接收 Android 安装进度和结果 | 将 `androidInstallMode` 设为 `AndroidInstallMode.packageInstaller`。自更新可能在结果送达前重启进程。 |
| 自定义 Android FileProvider | 设置 `androidProviderAuthority`，在路径 XML 中加入 `<cache-path name="installers" path="update_all/" />`。 |

普通 Android 应用默认打开系统安装确认界面。系统已授予 `INSTALL_PACKAGES` 的特权应用可静默安装。
