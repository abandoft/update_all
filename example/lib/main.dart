// Flutter 3.35 ships Material in the SDK.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:update_all/update_all.dart';

void main() => runApp(const MaterialApp(home: UpdateExample()));

class UpdateExample extends StatefulWidget {
  const UpdateExample({super.key});

  @override
  State<UpdateExample> createState() => _UpdateExampleState();
}

class _UpdateExampleState extends State<UpdateExample> {
  String _url = '';
  String _sha256 = '';
  String _message = '';
  bool _busy = false;
  bool _canCancel = false;
  bool _readyToRestart = false;

  Future<void> _perform(String message, Future<void> Function() action) async {
    setState(() {
      _busy = true;
      _message = message;
    });
    try {
      await action();
    } on UpdateException catch (error) {
      _message = switch (error.kind) {
        UpdateErrorKind.checksumFailed => '安装包的 SHA-256 与输入的摘要不一致。',
        UpdateErrorKind.permissionDenied => '当前应用没有 APK 安装权限。',
        _ => error.message,
      };
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _canCancel = false;
        });
      }
    }
  }

  Future<void> _checkPlay() => _perform('正在查询 Google Play…', () async {
    final info = await Update.checkGooglePlay();
    if (!mounted) return;
    if (info.phase == UpdatePhase.installing ||
        info.phase == UpdatePhase.installed) {
      _message = 'Google Play 已接手安装。';
      return;
    }
    if (info.activeMode != PlayUpdateMode.immediate &&
        info.phase == UpdatePhase.readyToInstall) {
      _readyToRestart = true;
      _message = '新版本已下载，可以重启应用。';
      return;
    }
    final mode = info.activeMode ?? info.allowedModes.firstOrNull;
    if (mode == null) {
      _message = 'Google Play 当前没有可用更新。';
      return;
    }
    await _start(GooglePlayUpdate(mode));
  });

  Future<void> _restart() => _perform('正在安装…', () async {
    await Update.completeGooglePlayUpdate();
    _readyToRestart = false;
    _message = 'Google Play 已接手安装。';
  });

  Future<void> _download() => _perform('正在连接…', () async {
    final url = Uri.tryParse(_url);
    if (url == null) {
      _message = '请输入有效的安装包地址。';
      return;
    }
    await _start(
      InstallerUpdate(url, sha256: _sha256.isEmpty ? null : _sha256),
    );
  });

  Future<void> _start(UpdateRequest request) async {
    await for (final event in Update.start(request)) {
      if (!mounted) return;
      setState(() {
        _canCancel =
            request is InstallerUpdate &&
            event.phase == UpdatePhase.downloading;
        if (event.phase == UpdatePhase.readyToInstall) _readyToRestart = true;
        _message = switch (event.phase) {
          UpdatePhase.unknown || UpdatePhase.pending => '正在等待更新…',
          UpdatePhase.downloading =>
            event.percent == null ? '正在下载…' : '已下载 ${event.percent}%',
          UpdatePhase.readyToInstall => '新版本已下载，可以重启应用。',
          UpdatePhase.installing => '正在安装…',
          UpdatePhase.handedOff =>
            request is GooglePlayUpdate ? 'Google Play 已接手更新。' : '已打开系统安装器。',
          UpdatePhase.installed => '安装完成。',
          UpdatePhase.canceled => '已取消更新。',
          UpdatePhase.failed => '更新失败。',
        };
      });
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('应用更新')),
    body: ListView(
      padding: const EdgeInsets.all(16),
      children: [
        FilledButton(
          onPressed: _busy ? null : (_readyToRestart ? _restart : _checkPlay),
          child: Text(_readyToRestart ? '重启并更新' : '检查 Google Play 更新'),
        ),
        const SizedBox(height: 24),
        TextField(
          enabled: !_busy,
          keyboardType: TextInputType.url,
          decoration: const InputDecoration(labelText: 'APK 地址'),
          onChanged: (value) => setState(() => _url = value.trim()),
        ),
        TextField(
          enabled: !_busy,
          decoration: const InputDecoration(labelText: 'SHA-256（可选）'),
          onChanged: (value) => _sha256 = value.trim(),
        ),
        const SizedBox(height: 12),
        OutlinedButton(
          onPressed: _busy || _url.isEmpty ? null : _download,
          child: const Text('下载 APK'),
        ),
        if (_canCancel)
          TextButton(
            onPressed: Update.cancelDownload,
            child: const Text('取消下载'),
          ),
        if (_message.isNotEmpty) Text(_message),
      ],
    ),
  );
}
