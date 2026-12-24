package org.andr36oid.usbmode;

import android.app.Application;

/** A new app process must never inherit another process's drive session. */
public class UsbDriveApp extends Application {
    @Override
    public void onCreate() {
        super.onCreate();
        // The network-only gadget survives a game system stopping Android.
        if (UsbDriveControl.pcActive()) {
            startForegroundService(new android.content.Intent(this, UsbModeService.class));
        } else {
            UsbDriveControl.stop();
        }
        UsbDeviceLock.restore(this);
    }
}
