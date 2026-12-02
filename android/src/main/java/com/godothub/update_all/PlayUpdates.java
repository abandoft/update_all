package com.godothub.update_all;

import android.app.Activity;
import android.app.Application;
import android.content.Context;
import android.content.SharedPreferences;
import android.os.Bundle;

import com.google.android.gms.tasks.Task;
import com.google.android.play.core.appupdate.AppUpdateInfo;
import com.google.android.play.core.appupdate.AppUpdateManager;
import com.google.android.play.core.appupdate.AppUpdateOptions;
import com.google.android.play.core.install.InstallException;
import com.google.android.play.core.install.InstallState;
import com.google.android.play.core.install.InstallStateUpdatedListener;
import com.google.android.play.core.install.model.AppUpdateType;
import com.google.android.play.core.install.model.InstallStatus;
import com.google.android.play.core.install.model.UpdateAvailability;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.Map;

import io.flutter.plugin.common.EventChannel;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.plugin.common.MethodChannel.Result;

final class PlayUpdates implements MethodChannel.MethodCallHandler, EventChannel.StreamHandler,
        Application.ActivityLifecycleCallbacks {
    private static final AppUpdateOptions IMMEDIATE = AppUpdateOptions.defaultOptions(AppUpdateType.IMMEDIATE);
    private static final AppUpdateOptions FLEXIBLE = AppUpdateOptions.defaultOptions(AppUpdateType.FLEXIBLE);
    private final AppUpdateManager manager;
    private final Application application;
    private final SharedPreferences flow;
    private final InstallStateUpdatedListener listener = this::onState;
    private EventChannel.EventSink events;
    private boolean registered;
    private boolean closed;
    private long revision;
    private long launchAttempt;
    private long resumeCheck;
    private Result pending;
    private boolean flexible;
    Activity activity;

    PlayUpdates(Context context, AppUpdateManager manager) {
        this.manager = manager;
        application = (Application) context.getApplicationContext();
        flow = application.getSharedPreferences("com.godothub.update_all.play", Context.MODE_PRIVATE);
        application.registerActivityLifecycleCallbacks(this);
    }

    private int ongoingType(AppUpdateInfo info) {
        int status = info.installStatus();
        if (info.updateAvailability() == UpdateAvailability.DEVELOPER_TRIGGERED_UPDATE_IN_PROGRESS) {
            if (flow.contains("type") && flow.getInt("version", -1) == info.availableVersionCode()) {
                return flow.getInt("type", AppUpdateType.IMMEDIATE);
            }
            return status == InstallStatus.DOWNLOADED ? AppUpdateType.FLEXIBLE : AppUpdateType.IMMEDIATE;
        }
        if (status == InstallStatus.DOWNLOADED || status == InstallStatus.PENDING ||
                status == InstallStatus.DOWNLOADING) return AppUpdateType.FLEXIBLE;
        return -1;
    }

    private static Integer errorCode(Exception error) {
        return error instanceof InstallException ? ((InstallException) error).getErrorCode() : null;
    }

    private static Map<String, Object> progress(int status, long received, long total, int error) {
        Map<String, Object> data = new HashMap<>();
        data.put("installStatus", status);
        data.put("bytesDownloaded", received);
        data.put("totalBytesToDownload", total);
        data.put("installErrorCode", error);
        return data;
    }

    private Map<String, Object> snapshot(AppUpdateInfo info) {
        Map<String, Object> data = progress(info.installStatus(), info.bytesDownloaded(), info.totalBytesToDownload(), 0);
        int availability = info.updateAvailability();
        boolean hasUpdate = availability == UpdateAvailability.UPDATE_AVAILABLE ||
                availability == UpdateAvailability.DEVELOPER_TRIGGERED_UPDATE_IN_PROGRESS;
        data.put("updateAvailability", availability);
        int type = ongoingType(info);
        if (type != -1) data.put("updateTypeInProgress", type == AppUpdateType.IMMEDIATE ? "immediate" : "flexible");
        data.put("availableVersionCode", hasUpdate ? info.availableVersionCode() : null);
        data.put("packageName", info.packageName());
        data.put("updatePriority", info.updatePriority());
        data.put("clientVersionStalenessDays", info.clientVersionStalenessDays());
        data.put("immediateAllowed", info.isUpdateTypeAllowed(IMMEDIATE));
        data.put("flexibleAllowed", info.isUpdateTypeAllowed(FLEXIBLE));
        data.put("immediatePreconditions", new ArrayList<>(info.getFailedUpdatePreconditions(IMMEDIATE)));
        data.put("flexiblePreconditions", new ArrayList<>(info.getFailedUpdatePreconditions(FLEXIBLE)));
        return data;
    }

    @Override public void onMethodCall(MethodCall call, Result result) {
        try {
            switch (call.method) {
                case "check":
                    manager.getAppUpdateInfo().addOnCompleteListener(task -> {
                        if (closed) return;
                        if (task.isSuccessful()) result.success(snapshot(task.getResult()));
                        else taskError(result, task);
                    });
                    break;
                case "complete":
                    manager.completeUpdate().addOnCompleteListener(task -> {
                        if (closed) return;
                        if (task.isSuccessful()) result.success(null);
                        else taskError(result, task);
                    });
                    break;
                case "immediate": start(false, result); break;
                case "flexible": start(true, result); break;
                default: result.notImplemented();
            }
        } catch (RuntimeException error) {
            if (pending == result) clearPending();
            result.error("PLAY_ERROR", error.getMessage(), errorCode(error));
        }
    }

    private static void taskError(Result result, Task<?> task) {
        Exception error = task.getException();
        result.error(task.isCanceled() ? "TASK_CANCELED" : "PLAY_ERROR",
                error == null ? "Google Play canceled the request" : error.getMessage(), errorCode(error));
    }

    private void start(boolean isFlexible, Result result) {
        if (pending != null) {
            result.error("ALREADY_RUNNING", "A Play update is already in progress", null);
            return;
        }
        pending = result;
        flexible = isFlexible;
        launchAttempt++;
        updateRegistration();
        // AppUpdateInfo can be consumed only once. Fetch again for every attempt.
        manager.getAppUpdateInfo().addOnCompleteListener(task -> {
            if (pending != result) return;
            if (!task.isSuccessful()) {
                taskError(clearPending(), task);
                return;
            }
            AppUpdateInfo info = task.getResult();
            int ongoing = ongoingType(info);
            if (ongoing != -1 && ongoing != (isFlexible ? AppUpdateType.FLEXIBLE : AppUpdateType.IMMEDIATE)) {
                clearPending().error("UPDATE_IN_PROGRESS", "A different Play update type is in progress", null);
                return;
            }
            if (flexible) {
                if (info.installStatus() == InstallStatus.DOWNLOADED) {
                    clearPending().success("accepted");
                    return;
                }
                if (info.installStatus() == InstallStatus.PENDING || info.installStatus() == InstallStatus.DOWNLOADING) return;
            }
            if (activity == null) {
                clearPending().error("NO_ACTIVITY", "A foreground activity is required for Play consent", null);
                return;
            }
            launch(info, isFlexible, result);
        });
    }

    private void launch(AppUpdateInfo info, boolean isFlexible, Result result) {
        long attempt = ++launchAttempt;
        int version = info.availableVersionCode();
        int type = isFlexible ? AppUpdateType.FLEXIBLE : AppUpdateType.IMMEDIATE;
        boolean newFlow = info.updateAvailability() == UpdateAvailability.UPDATE_AVAILABLE;
        flow.edit().putInt("type", type).putInt("version", version).apply();
        try {
            manager.startUpdateFlow(info, activity, isFlexible ? FLEXIBLE : IMMEDIATE)
                    .addOnCompleteListener(task -> {
                        if (closed || launchAttempt != attempt || pending != result) return;
                        if (!task.isSuccessful()) {
                            if (newFlow) forgetFlow(version, type);
                            if (result != null) taskError(clearPending(), task);
                        } else if (task.getResult() != Activity.RESULT_OK) {
                            forgetFlow(version, type);
                            if (result != null) clearPending().success(
                                    task.getResult() == Activity.RESULT_CANCELED ? "canceled" : "failed");
                        } else if (!isFlexible && result != null) {
                            clearPending().success("accepted");
                        }
                        // A flexible request finishes when the downloaded state arrives.
                    });
        } catch (RuntimeException error) {
            if (newFlow) forgetFlow(version, type);
            if (result != null) clearPending().error("PLAY_ERROR", error.getMessage(), errorCode(error));
        }
    }

    private void forgetFlow(int version, int type) {
        if (flow.getInt("version", -1) == version && flow.getInt("type", -1) == type) {
            flow.edit().clear().apply();
        }
    }

    @Override public void onActivityResumed(Activity host) {
        if (activity != host || flow.getInt("type", -1) != AppUpdateType.IMMEDIATE) return;
        if (pending != null && flexible) return;
        long check = ++resumeCheck;
        long attempt = launchAttempt;
        int version = flow.getInt("version", -1);
        manager.getAppUpdateInfo().addOnSuccessListener(info -> {
            if (closed || host != activity || check != resumeCheck || attempt != launchAttempt) return;
            if (info.updateAvailability() == UpdateAvailability.DEVELOPER_TRIGGERED_UPDATE_IN_PROGRESS &&
                    info.availableVersionCode() == version) {
                launch(info, false, pending);
            } else if (pending == null) {
                forgetFlow(version, AppUpdateType.IMMEDIATE);
            }
        });
    }

    @Override public void onActivityPaused(Activity host) { if (host == activity) resumeCheck++; }
    @Override public void onActivityCreated(Activity host, Bundle state) {}
    @Override public void onActivityStarted(Activity host) {}
    @Override public void onActivityStopped(Activity host) {}
    @Override public void onActivitySaveInstanceState(Activity host, Bundle state) {}
    @Override public void onActivityDestroyed(Activity host) {}

    private void onState(InstallState state) {
        revision++;
        if (events != null) events.success(progress(state.installStatus(), state.bytesDownloaded(),
                state.totalBytesToDownload(), state.installErrorCode()));
        settleFlexible(state.installStatus(), state.installErrorCode());
    }

    private void settleFlexible(int status, int error) {
        if (pending == null || !flexible) return;
        switch (status) {
            case InstallStatus.DOWNLOADED: clearPending().success("accepted"); break;
            case InstallStatus.CANCELED: clearPending().success("canceled"); break;
            case InstallStatus.FAILED: clearPending().error("PLAY_ERROR", "Flexible download failed", error); break;
            default: break;
        }
    }

    private Result clearPending() {
        Result result = pending;
        pending = null;
        updateRegistration();
        return result;
    }

    private void updateRegistration() {
        boolean needed = events != null || (pending != null && flexible);
        if (registered == needed) return;
        if (needed) manager.registerListener(listener);
        else manager.unregisterListener(listener);
        registered = needed;
    }

    @Override public void onListen(Object arguments, EventChannel.EventSink sink) {
        events = sink;
        Task<AppUpdateInfo> initial;
        try {
            updateRegistration();
            initial = manager.getAppUpdateInfo();
        } catch (RuntimeException error) {
            events = null;
            updateRegistration();
            sink.error("PLAY_ERROR", error.getMessage(), errorCode(error));
            return;
        }
        long atSubscribe = revision;
        initial.addOnCompleteListener(task -> {
            if (events != sink || atSubscribe != revision) return;
            if (task.isSuccessful()) {
                AppUpdateInfo info = task.getResult();
                sink.success(progress(info.installStatus(), info.bytesDownloaded(), info.totalBytesToDownload(), 0));
            } else {
                Exception error = task.getException();
                sink.error("PLAY_ERROR", error == null ? "Play state unavailable" : error.getMessage(), errorCode(error));
            }
        });
    }

    @Override public void onCancel(Object arguments) {
        events = null;
        updateRegistration();
    }

    void attach(Activity host) {
        activity = host;
        if (pending == null || !flexible) return;
        Result waiting = pending;
        manager.getAppUpdateInfo().addOnSuccessListener(info -> {
            if (pending == waiting) settleFlexible(info.installStatus(), 0);
        });
    }

    void detachActivity() {
        activity = null;
        if (pending != null) clearPending().error("NO_ACTIVITY", "The update activity was detached", null);
    }

    void close() {
        closed = true;
        application.unregisterActivityLifecycleCallbacks(this);
        events = null;
        detachActivity();
        updateRegistration();
    }
}
