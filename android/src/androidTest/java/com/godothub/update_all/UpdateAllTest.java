package com.godothub.update_all;

import android.app.Activity;
import android.app.Instrumentation;
import android.content.Context;
import android.content.ContextWrapper;
import android.content.Intent;
import android.os.Build;

import androidx.test.platform.app.InstrumentationRegistry;

import com.google.android.play.core.appupdate.AppUpdateManager;
import com.google.android.play.core.appupdate.AppUpdateOptions;
import com.google.android.play.core.appupdate.testing.FakeAppUpdateManager;
import com.google.android.play.core.install.model.AppUpdateType;
import com.google.android.play.core.install.model.InstallStatus;

import org.junit.Before;
import org.junit.Test;

import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.lang.reflect.Proxy;
import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

import io.flutter.plugin.common.BinaryMessenger;
import io.flutter.plugin.common.EventChannel;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;

import static org.junit.Assert.*;

public class UpdateAllTest {
    private final Instrumentation device = InstrumentationRegistry.getInstrumentation();
    private final Context context = device.getTargetContext();

    @Before public void resetFlow() {
        context.getSharedPreferences("com.godothub.update_all.play", Context.MODE_PRIVATE).edit().clear().commit();
    }

    private static final class Reply implements MethodChannel.Result {
        final CountDownLatch done = new CountDownLatch(1);
        Object value;
        String error;
        Object details;
        @Override public void success(Object data) { value = data; done.countDown(); }
        @Override public void error(String code, String message, Object data) {
            error = code;
            details = data;
            done.countDown();
        }
        @Override public void notImplemented() { error("UNIMPLEMENTED", null, null); }
        Object await() throws InterruptedException {
            assertTrue("Missing platform reply", done.await(10, TimeUnit.SECONDS));
            return value;
        }
    }

    private Reply call(MethodChannel.MethodCallHandler handler, String method, Object args) {
        Reply result = new Reply();
        device.runOnMainSync(() -> handler.onMethodCall(new MethodCall(method, args), result));
        return result;
    }

    @Test public void flexibleDownloadCanBeObservedBeforeCheckingAndCompletedAfterReattachment() throws Exception {
        FakeAppUpdateManager fake = new FakeAppUpdateManager(context);
        PlayUpdates play = new PlayUpdates(context, fake);
        List<Map<?, ?>> updates = new ArrayList<>();
        device.runOnMainSync(() -> {
            play.attach(new Activity());
            fake.setUpdateAvailable(23, AppUpdateType.FLEXIBLE);
            play.onListen(null, new EventChannel.EventSink() {
                public void success(Object event) { updates.add((Map<?, ?>) event); }
                public void error(String code, String msg, Object details) { fail(msg); }
                public void endOfStream() {}
            });
        });
        try {
            Map<?, ?> info = (Map<?, ?>) call(play, "check", null).await();
            assertEquals(23, info.get("availableVersionCode"));
            Reply flow = call(play, "flexible", null);
            device.waitForIdleSync();
            assertTrue(fake.isConfirmationDialogVisible());
            Reply overlap = call(play, "immediate", null);
            overlap.await();
            assertEquals("ALREADY_RUNNING", overlap.error);
            device.runOnMainSync(() -> {
                fake.userAcceptsUpdate();
                fake.downloadStarts();
                fake.setTotalBytesToDownload(8192);
                fake.setBytesDownloaded(4096);
            });
            device.waitForIdleSync();
            assertEquals(1, flow.done.getCount());
            assertEquals("flexible", ((Map<?, ?>) call(play, "check", null).await()).get("updateTypeInProgress"));
            boolean sawProgress = false;
            for (Map<?, ?> update : updates) {
                if (Long.valueOf(4096).equals(update.get("bytesDownloaded"))) sawProgress = true;
            }
            assertTrue(sawProgress);
            device.runOnMainSync(() -> {
                play.attach(new Activity());
                fake.downloadCompletes();
            });
            assertEquals("accepted", flow.await());
            assertEquals(InstallStatus.DOWNLOADED, ((Map<?, ?>) call(play, "check", null).await()).get("installStatus"));
            assertEquals("accepted", call(play, "flexible", null).await());
            Reply complete = call(play, "complete", null);
            complete.await();
            assertNull(complete.error);
            assertTrue(fake.isInstallSplashScreenVisible());
        } finally {
            device.runOnMainSync(play::close);
        }
    }

    @Test public void newEngineRejoinsAFlexibleDownloadWithoutNewConsent() throws Exception {
        FakeAppUpdateManager fake = new FakeAppUpdateManager(context);
        PlayUpdates first = new PlayUpdates(context, fake);
        device.runOnMainSync(() -> {
            first.attach(new Activity());
            fake.setUpdateAvailable(24, AppUpdateType.FLEXIBLE);
        });
        Reply oldDownload = call(first, "flexible", null);
        device.waitForIdleSync();
        device.runOnMainSync(() -> {
            fake.userAcceptsUpdate();
            fake.downloadStarts();
            first.close();
        });
        oldDownload.await();
        PlayUpdates next = new PlayUpdates(context, fake);
        try {
            Map<?, ?> info = (Map<?, ?>) call(next, "check", null).await();
            assertEquals("flexible", info.get("updateTypeInProgress"));
            Reply wrongType = call(next, "immediate", null);
            wrongType.await();
            assertEquals("UPDATE_IN_PROGRESS", wrongType.error);
            Reply download = call(next, "flexible", null);
            device.waitForIdleSync();
            assertFalse(fake.isConfirmationDialogVisible());
            device.runOnMainSync(fake::downloadCompletes);
            assertEquals("accepted", download.await());
        } finally {
            device.runOnMainSync(next::close);
        }
    }

    @Test public void immediateUpdateResumesOnItsHostAfterEngineRecreation() throws Exception {
        FakeAppUpdateManager fake = new FakeAppUpdateManager(context);
        List<Integer> launches = new ArrayList<>();
        AppUpdateManager observed = (AppUpdateManager) Proxy.newProxyInstance(
                AppUpdateManager.class.getClassLoader(), new Class<?>[]{AppUpdateManager.class},
                (proxy, method, args) -> {
                    if (method.getName().equals("startUpdateFlow")) {
                        launches.add(((AppUpdateOptions) args[2]).appUpdateType());
                    }
                    return method.invoke(fake, args);
                });
        PlayUpdates first = new PlayUpdates(context, observed);
        device.runOnMainSync(() -> {
            first.attach(new Activity());
            fake.setUpdateAvailable(25, AppUpdateType.IMMEDIATE);
        });
        assertEquals("accepted", call(first, "immediate", null).await());
        device.runOnMainSync(() -> {
            fake.userAcceptsUpdate();
            fake.downloadStarts();
            first.close();
        });
        PlayUpdates next = new PlayUpdates(context, observed);
        try {
            Map<?, ?> info = (Map<?, ?>) call(next, "check", null).await();
            assertEquals("immediate", info.get("updateTypeInProgress"));
            device.runOnMainSync(() -> {
                next.attach(new Activity());
                next.onActivityResumed(new Activity());
            });
            device.waitForIdleSync();
            assertEquals(1, launches.size());
            device.runOnMainSync(() -> next.onActivityResumed(next.activity));
            device.waitForIdleSync();
            assertEquals(2, launches.size());
            assertEquals(Integer.valueOf(AppUpdateType.IMMEDIATE), launches.get(1));
        } finally {
            device.runOnMainSync(next::close);
        }
    }

    @Test public void playOmitsTheVersionCodeWhenNoUpdateIsAvailable() throws Exception {
        FakeAppUpdateManager fake = new FakeAppUpdateManager(context);
        PlayUpdates play = new PlayUpdates(context, fake);
        try {
            device.runOnMainSync(fake::setUpdateNotAvailable);
            Map<?, ?> info = (Map<?, ?>) call(play, "check", null).await();
            assertNull(info.get("availableVersionCode"));
        } finally {
            device.runOnMainSync(play::close);
        }
    }

    @Test public void playTaskFailureCarriesTheOriginalInstallCodeAndCanBeRetried() throws Exception {
        FakeAppUpdateManager fake = new FakeAppUpdateManager(context);
        PlayUpdates play = new PlayUpdates(context, fake);
        device.runOnMainSync(() -> {
            play.attach(new Activity());
            fake.setInstallErrorCode(-10);
        });
        try {
            Reply failed = call(play, "immediate", null);
            failed.await();
            assertEquals("PLAY_ERROR", failed.error);
            assertEquals(-10, failed.details);
            device.runOnMainSync(() -> {
                fake.setInstallErrorCode(0);
                fake.setUpdateAvailable(42, AppUpdateType.IMMEDIATE);
            });
            assertEquals("accepted", call(play, "immediate", null).await());
            assertTrue(fake.isImmediateFlowVisible());
        } finally {
            device.runOnMainSync(play::close);
        }
    }

    @Test public void providerIsMergedAndMisconfiguredAuthorityReturnsAnError() throws Exception {
        ApkInstaller apk = new ApkInstaller(context, null);
        Intent[] launched = new Intent[1];
        device.runOnMainSync(() -> apk.activity = new Activity() {
            @Override public void startActivity(Intent intent) { launched[0] = intent; }
        });
        File directory = new File((String) call(apk, "directory", null).await());
        directory.mkdirs();
        File sample = File.createTempFile("update", ".apk", directory);
        try {
            try (FileOutputStream file = new FileOutputStream(sample)) { file.write(42); }
            Map<String, Object> args = new HashMap<>();
            args.put("path", sample.getPath());
            args.put("authority", "missing.provider");
            Reply invalid = call(apk, "install", args);
            invalid.await();
            assertEquals("INSTALL_ERROR", invalid.error);
            args.remove("authority");
            assertEquals("launched", call(apk, "install", args).await());
            assertEquals(Build.VERSION.SDK_INT >= 24 ? Intent.ACTION_INSTALL_PACKAGE : Intent.ACTION_VIEW,
                    launched[0].getAction());
            assertEquals(context.getPackageName() + ".update_all.files", launched[0].getData().getAuthority());
            assertTrue((launched[0].getFlags() & Intent.FLAG_GRANT_READ_URI_PERMISSION) != 0);
            try (InputStream read = context.getContentResolver().openInputStream(launched[0].getData())) {
                assertEquals(42, read.read());
            }
            assertEquals(Build.SUPPORTED_ABIS[0], call(apk, "abi", null).await());
            assertTrue(new File((String) call(apk, "baseApk", null).await()).isFile());
        } finally {
            sample.delete();
            device.runOnMainSync(apk::close);
        }
    }

    @Test public void detachedActivityCanHandOffAnApkUsingTheApplicationContext() throws Exception {
        Intent[] launched = new Intent[1];
        ApkInstaller apk = new ApkInstaller(new ContextWrapper(context) {
            @Override public void startActivity(Intent intent) { launched[0] = intent; }
        }, null);
        File directory = new File((String) call(apk, "directory", null).await());
        directory.mkdirs();
        File sample = File.createTempFile("update", ".apk", directory);
        try {
            Map<String, Object> args = new HashMap<>();
            args.put("path", sample.getPath());
            assertEquals("launched", call(apk, "install", args).await());
            assertTrue((launched[0].getFlags() & Intent.FLAG_ACTIVITY_NEW_TASK) != 0);
            assertTrue((launched[0].getFlags() & Intent.FLAG_GRANT_READ_URI_PERMISSION) != 0);
        } finally {
            sample.delete();
            device.runOnMainSync(apk::close);
        }
    }

    @Test public void corruptApkReturnsSessionFailureThroughTheManifestReceiver() throws Exception {
        List<String> callbacks = new ArrayList<>();
        BinaryMessenger messenger = new BinaryMessenger() {
            @Override public void send(String name, ByteBuffer message) { callbacks.add(name); }
            @Override public void send(String name, ByteBuffer message, BinaryReply reply) { callbacks.add(name); }
            @Override public void setMessageHandler(String name, BinaryMessageHandler handler) {}
        };
        ApkInstaller apk = new ApkInstaller(context, new MethodChannel(messenger, "progress"));
        File directory = new File((String) call(apk, "directory", null).await());
        directory.mkdirs();
        File sample = File.createTempFile("invalid", ".apk", directory);
        try {
            try (FileOutputStream stream = new FileOutputStream(sample)) { stream.write(new byte[128]); }
            Map<String, Object> args = new HashMap<>();
            args.put("path", sample.getPath());
            args.put("session", true);
            Reply result = call(apk, "install", args);
            result.await();
            assertEquals("INSTALL_ERROR", result.error);
            assertTrue(callbacks.contains("progress"));
        } finally {
            sample.delete();
            device.runOnMainSync(apk::close);
        }
    }
}
