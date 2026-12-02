package com.godothub.update_all;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageInstaller;
import android.os.Build;

public final class InstallResultReceiver extends BroadcastReceiver {
    static String action(Context context) { return context.getPackageName() + ".update_all.INSTALL_RESULT"; }

    @Override @SuppressWarnings("deprecation")
    public void onReceive(Context context, Intent intent) {
        if (!action(context).equals(intent.getAction())) return;
        int id = intent.getIntExtra(PackageInstaller.EXTRA_SESSION_ID, -1);
        ApkInstaller owner = ApkInstaller.forSession(id);
        int status = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE);
        if (status == PackageInstaller.STATUS_PENDING_USER_ACTION) {
            try {
                Intent confirmation = intent.getParcelableExtra(Intent.EXTRA_INTENT);
                if (confirmation == null) throw new IllegalStateException("Missing Android installer confirmation");
                if (owner != null && owner.activity != null) owner.activity.startActivity(confirmation);
                else context.startActivity(confirmation.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
            } catch (RuntimeException error) {
                if (owner != null) owner.finish(null, "INSTALL_ERROR", error.getMessage());
            }
            return;
        }
        if (owner == null) return; // A successful self-update may already have restarted the process.
        switch (status) {
            case PackageInstaller.STATUS_SUCCESS: owner.finish("installed", null, null); break;
            case PackageInstaller.STATUS_FAILURE_ABORTED: owner.finish("canceled", null, null); break;
            default:
                boolean denied = status == PackageInstaller.STATUS_FAILURE_BLOCKED &&
                        Build.VERSION.SDK_INT >= 26 && !context.getPackageManager().canRequestPackageInstalls();
                owner.finish(null, denied ? "PERMISSION_DENIED" : "INSTALL_ERROR",
                        intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE));
        }
    }
}
