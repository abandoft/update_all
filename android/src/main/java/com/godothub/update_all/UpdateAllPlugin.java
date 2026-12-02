package com.godothub.update_all;

import android.app.Activity;
import android.content.Context;

import com.google.android.play.core.appupdate.AppUpdateManager;
import com.google.android.play.core.appupdate.AppUpdateManagerFactory;

import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.embedding.engine.plugins.activity.ActivityAware;
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding;
import io.flutter.plugin.common.EventChannel;
import io.flutter.plugin.common.MethodChannel;

public final class UpdateAllPlugin implements FlutterPlugin, ActivityAware {
    private static final String PREFIX = "com.godothub.update_all/";
    private final AppUpdateManager testManager;
    private MethodChannel playChannel;
    private MethodChannel apkChannel;
    private EventChannel progressChannel;
    private PlayUpdates play;
    private ApkInstaller apk;

    public UpdateAllPlugin() { this(null); }

    /** Allows an Android test host to supply Google's FakeAppUpdateManager. */
    public UpdateAllPlugin(AppUpdateManager manager) { testManager = manager; }

    @Override public void onAttachedToEngine(FlutterPluginBinding binding) {
        Context context = binding.getApplicationContext();
        play = new PlayUpdates(context, testManager != null ? testManager : AppUpdateManagerFactory.create(context));
        playChannel = new MethodChannel(binding.getBinaryMessenger(), PREFIX + "play");
        playChannel.setMethodCallHandler(play);
        progressChannel = new EventChannel(binding.getBinaryMessenger(), PREFIX + "playProgress");
        progressChannel.setStreamHandler(play);
        apkChannel = new MethodChannel(binding.getBinaryMessenger(), PREFIX + "apk");
        apk = new ApkInstaller(context, apkChannel);
        apkChannel.setMethodCallHandler(apk);
    }

    @Override public void onAttachedToActivity(ActivityPluginBinding binding) {
        Activity activity = binding.getActivity();
        play.attach(activity);
        apk.activity = activity;
    }

    @Override public void onDetachedFromActivityForConfigChanges() {
        play.activity = null;
        apk.activity = null;
    }

    @Override public void onReattachedToActivityForConfigChanges(ActivityPluginBinding binding) {
        onAttachedToActivity(binding);
    }

    @Override public void onDetachedFromActivity() {
        onDetachedFromActivityForConfigChanges();
        play.detachActivity();
    }

    @Override public void onDetachedFromEngine(FlutterPluginBinding binding) {
        play.close();
        apk.close();
        playChannel.setMethodCallHandler(null);
        progressChannel.setStreamHandler(null);
        apkChannel.setMethodCallHandler(null);
    }
}
