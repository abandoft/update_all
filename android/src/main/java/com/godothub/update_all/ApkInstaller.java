package com.godothub.update_all;

import android.Manifest;
import android.app.Activity;
import android.app.PendingIntent;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageInfo;
import android.content.pm.PackageInstaller;
import android.content.pm.PackageManager;
import android.net.Uri;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.util.SparseArray;

import androidx.core.content.FileProvider;

import java.io.File;
import java.io.FileInputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.util.Arrays;
import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.plugin.common.MethodChannel.Result;

final class ApkInstaller implements MethodChannel.MethodCallHandler {
    // Accessed on the Android main thread, including manifest receiver callbacks.
    private static final SparseArray<ApkInstaller> sessions = new SparseArray<>();
    private final Context context;
    private final MethodChannel channel;
    private final Handler main = new Handler(Looper.getMainLooper());
    private final ExecutorService writer = Executors.newSingleThreadExecutor();
    private final PackageInstaller installer;
    private final File directory;
    private int sessionId = -1;
    private File source;
    private Result pending;
    Activity activity;

    ApkInstaller(Context context, MethodChannel channel) {
        this.context = context;
        this.channel = channel;
        directory = new File(context.getCacheDir(), "update_all");
        installer = context.getPackageManager().getPackageInstaller();
    }

    @Override public void onMethodCall(MethodCall call, Result result) {
        try {
            switch (call.method) {
                case "abi":
                    result.success(Build.SUPPORTED_ABIS.length > 0 ? Build.SUPPORTED_ABIS[0] : null);
                    break;
                case "baseApk":
                    result.success(context.getApplicationInfo().sourceDir);
                    break;
                case "directory":
                    checkPermission();
                    result.success(directory.getCanonicalPath());
                    break;
                case "install":
                    install(call, result);
                    break;
                default: result.notImplemented();
            }
        } catch (SecurityException error) {
            result.error("PERMISSION_DENIED", error.getMessage(), null);
        } catch (Exception error) {
            result.error("INSTALL_ERROR", error.getMessage(), null);
        }
    }

    private boolean privileged() {
        return context.checkCallingOrSelfPermission(Manifest.permission.INSTALL_PACKAGES)
                == PackageManager.PERMISSION_GRANTED;
    }

    @SuppressWarnings("deprecation")
    private void checkPermission() throws PackageManager.NameNotFoundException {
        if (privileged()) return;
        PackageInfo info = context.getPackageManager().getPackageInfo(context.getPackageName(),
                PackageManager.GET_PERMISSIONS);
        if (info.requestedPermissions == null ||
                !Arrays.asList(info.requestedPermissions).contains(Manifest.permission.REQUEST_INSTALL_PACKAGES)) {
            throw new SecurityException("This distribution does not request APK installation");
        }
        // Android's installer presents the per-source settings screen and retains the pending APK.
    }

    @SuppressWarnings("deprecation")
    private void install(MethodCall call, Result result) throws Exception {
        checkPermission();
        String path = call.argument("path");
        if (path == null) throw new IOException("Missing installer path");
        File file = new File(path).getCanonicalFile();
        if (!file.isFile() || !file.getPath().startsWith(directory.getCanonicalPath() + File.separator)) {
            throw new IOException("Installer is outside the update cache");
        }
        if (pending != null) {
            result.error("ALREADY_RUNNING", "An APK session is already active", null);
            return;
        }
        if (Boolean.TRUE.equals(call.argument("session")) || privileged()) {
            startSession(file, result);
            return;
        }
        String authority = call.argument("authority");
        if (authority == null) authority = context.getPackageName() + ".update_all.files";
        Uri uri = FileProvider.getUriForFile(context, authority, file);
        Intent intent = Build.VERSION.SDK_INT >= 24 ? new Intent(Intent.ACTION_INSTALL_PACKAGE, uri)
                : new Intent(Intent.ACTION_VIEW).setDataAndType(uri, "application/vnd.android.package-archive");
        intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        if (activity != null) activity.startActivity(intent);
        else context.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
        result.success("launched");
    }

    @SuppressWarnings("deprecation")
    private void startSession(File file, Result result) throws IOException, PackageManager.NameNotFoundException {
        // Refuse a session that could never receive consent or a terminal result.
        context.getPackageManager().getReceiverInfo(new ComponentName(context, InstallResultReceiver.class), 0);
        PackageInstaller.SessionParams params = new PackageInstaller.SessionParams(
                PackageInstaller.SessionParams.MODE_FULL_INSTALL);
        params.setSize(file.length());
        if (Build.VERSION.SDK_INT >= 31 && privileged()) {
            params.setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED);
        }
        final int id = installer.createSession(params);
        sessionId = id;
        pending = result;
        source = file;
        sessions.put(id, this);
        try {
            installer.registerSessionCallback(callback, main);
            writer.execute(() -> copyAndCommit(id, file));
            progress(null);
        } catch (RuntimeException error) {
            abandon(id);
            finish(null, "INSTALL_ERROR", error.getMessage());
        }
    }

    private void copyAndCommit(int id, File file) {
        try (PackageInstaller.Session session = installer.openSession(id)) {
            try (FileInputStream input = new FileInputStream(file);
                 OutputStream output = session.openWrite("base.apk", 0, file.length())) {
                byte[] buffer = new byte[64 * 1024];
                int count;
                while ((count = input.read(buffer)) != -1) {
                    if (Thread.currentThread().isInterrupted()) throw new IOException("Installer detached");
                    output.write(buffer, 0, count);
                }
                session.fsync(output);
            }
            Intent status = new Intent(context, InstallResultReceiver.class)
                    .setAction(InstallResultReceiver.action(context))
                    .putExtra(PackageInstaller.EXTRA_SESSION_ID, id);
            int flags = PendingIntent.FLAG_UPDATE_CURRENT;
            if (Build.VERSION.SDK_INT >= 31) flags |= PendingIntent.FLAG_MUTABLE;
            PendingIntent receipt = PendingIntent.getBroadcast(context, id, status, flags);
            if (Thread.currentThread().isInterrupted()) throw new IOException("Installer detached");
            session.commit(receipt.getIntentSender());
        } catch (Exception error) {
            abandon(id);
            main.post(() -> {
                if (sessionId == id) finish(null, error instanceof SecurityException ?
                        "PERMISSION_DENIED" : "INSTALL_ERROR", error.getMessage());
            });
        }
    }

    private void abandon(int id) {
        try {
            installer.abandonSession(id);
        } catch (RuntimeException ignored) {
            // Android may have already disposed of a finalized session.
        }
    }

    private final PackageInstaller.SessionCallback callback = new PackageInstaller.SessionCallback() {
        @Override public void onProgressChanged(int id, float fraction) {
            if (sessionId == id) progress(Math.round(fraction * 100));
        }
        @Override public void onCreated(int id) {}
        @Override public void onBadgingChanged(int id) {}
        @Override public void onActiveChanged(int id, boolean active) {}
        // The explicit broadcast includes the reason for failure or cancellation.
        @Override public void onFinished(int id, boolean success) {}
    };

    private void progress(Integer percent) {
        Map<String, Object> event = new HashMap<>();
        event.put("path", source.getPath());
        event.put("percent", percent);
        channel.invokeMethod("installProgress", event);
    }

    static ApkInstaller forSession(int id) { return sessions.get(id); }

    void finish(String outcome, String error, String message) {
        if (pending == null) return;
        sessions.remove(sessionId);
        sessionId = -1;
        installer.unregisterSessionCallback(callback);
        Result result = pending;
        pending = null;
        source = null;
        if (error == null) result.success(outcome);
        else result.error(error, message, null);
    }

    void close() {
        activity = null;
        if (!writer.shutdownNow().isEmpty() && sessionId != -1) abandon(sessionId);
        finish(null, "DETACHED", "Flutter engine detached from the installer");
    }
}
