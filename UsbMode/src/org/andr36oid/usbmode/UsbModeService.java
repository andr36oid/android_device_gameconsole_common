package org.andr36oid.usbmode;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.os.Handler;
import android.os.IBinder;
import android.util.Log;
import android.widget.Toast;

/**
 * Runs while the OTG port is a device for a computer. The moment a charger is plugged into the
 * other port it switches the port back to accessories and says why.
 *
 * The kernel does the switch itself within a few milliseconds (the usb2 phy watches the charger,
 * see rockchip,host-while-charging), so this service is the second line and the messenger: it
 * reacts to Android's battery status, which healthd updates from the charger's uevent, and
 * shows the toast and a notification. A manifest receiver for ACTION_POWER_CONNECTED would not
 * be woken for this app (background broadcast limits), so the watch lives in a foreground
 * service with a registered receiver.
 */
public class UsbModeService extends Service {

    private static final String TAG = "UsbModeService";

    private static final String CHANNEL_ON = "usb_device_mode";
    private static final String CHANNEL_ALERT = "usb_device_mode_alert";
    private static final int ID_ON = 1;
    private static final int ID_ALERT = 2;

    private final Handler mHandler = new Handler();
    private final Runnable mPoll = new Runnable() {
        @Override
        public void run() {
            check();
            mHandler.postDelayed(this, 500);
        }
    };

    private static final String STOP_PC = "org.andr36oid.usbmode.STOP_PC";
    private String mPcStatus;
    private UsbMode mUsbMode;
    private boolean mRegistered, mIdleStop;
    private String mLocalInterface = "";
    private android.os.INetworkManagementService management() {
        return android.os.INetworkManagementService.Stub.asInterface(android.os.ServiceManager.getService("network_management"));
    }
    private void clearLink() {
        if (!mLocalInterface.isEmpty()) try { management().removeInterfaceFromLocalNetwork(mLocalInterface); }
        catch (android.os.RemoteException | RuntimeException e) { }
        mLocalInterface = "";
    }
    private void link() {
        String iface = android.os.SystemProperties.get(UsbDeviceControl.PREFIX + "net_iface");
        if (!UsbDriveControl.busy() || (UsbDeviceControl.functions() & (UsbFunctions.NETWORK | UsbFunctions.RNDIS)) == 0) iface = "";
        if (iface.equals(mLocalInterface)) return;
        clearLink();
        if (iface.matches("(ar36n|ar36r)[0-9]+")) try {
            management().addInterfaceToLocalNetwork(iface,java.util.Collections.singletonList(
                    new android.net.RouteInfo(new android.net.IpPrefix("192.168.36.0/24"),null,iface)));
            mLocalInterface = iface;
        } catch (android.os.RemoteException | RuntimeException e) { Log.w(TAG,"Cannot register console cable route",e); }
    }
    private android.os.PowerManager.WakeLock mWakeLock;

    private final BroadcastReceiver mReceiver = new BroadcastReceiver() {
        @Override
        public void onReceive(Context context, Intent intent) {
            check();
        }
    };

    @Override
    public void onCreate() {
        super.onCreate();
        mUsbMode = new UsbMode(this);
        createChannels();
        mWakeLock = getSystemService(android.os.PowerManager.class).newWakeLock(
                android.os.PowerManager.PARTIAL_WAKE_LOCK, "UsbMode:session");
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        mIdleStop = false;
        if (intent == null && !UsbDriveControl.pcActive()) UsbDriveControl.stop();
        if (intent != null && STOP_PC.equals(intent.getAction()) && UsbDriveControl.pcActive()) {
            UsbDriveControl.stop();
        }
        startForeground(ID_ON, ongoing());
        if (UsbDriveControl.busy() && !mWakeLock.isHeld()) mWakeLock.acquire();
        if (!mRegistered) {
            final IntentFilter filter = new IntentFilter();
            filter.addAction(Intent.ACTION_POWER_CONNECTED);
            // Sticky: delivered right away, so a charger that is already in is caught too.
            filter.addAction(Intent.ACTION_BATTERY_CHANGED);
            registerReceiver(mReceiver, filter);
            mRegistered = true;
        }
        mHandler.removeCallbacks(mPoll);
        mHandler.post(mPoll);
        return START_STICKY;
    }

    @Override
    public void onDestroy() {
        mHandler.removeCallbacks(mPoll);
        clearLink();
        // Idle teardown may arrive after the next create-and-use request was submitted.
        if (!mIdleStop && !UsbDriveControl.pcActive()) UsbDriveControl.stop();
        if (mWakeLock.isHeld()) mWakeLock.release();
        if (mRegistered) {
            unregisterReceiver(mReceiver);
            mRegistered = false;
        }
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }

    private void check() {
        if (UsbDriveControl.pcActive()) {
            if (mUsbMode.chargingBlocksDevice()) UsbDriveControl.stop();
            String status = PcNetwork.status(this);
            if (!status.equals(mPcStatus)) {
                mPcStatus = status;
                getSystemService(NotificationManager.class).notify(ID_ON, ongoing());
            }
            return;
        }
        if (mPcStatus != null) {
            mPcStatus = null;
            getSystemService(NotificationManager.class).notify(ID_ON, ongoing());
        }
        if (UsbDriveControl.working()) return;
        link();
        if (!UsbDriveControl.busy() && mWakeLock.isHeld()) mWakeLock.release();
        final boolean device = mUsbMode.isDevice();
        if (device && !mUsbMode.wasDeviceThisBoot()) mUsbMode.setDeviceMarker(true);
        if (mUsbMode.chargingBlocksDevice()) {
            UsbDriveControl.stop();
            // The kernel has usually switched the port back already; make sure, then tell.
            final boolean wasDevice = device || mUsbMode.wasDeviceThisBoot();
            if (wasDevice) {
                mUsbMode.setDevice(false);
                Log.w(TAG, "Charger plugged in while connected to a computer, switched back");
                Toast.makeText(this, R.string.charging_toast, Toast.LENGTH_LONG).show();
                getSystemService(NotificationManager.class).notify(ID_ALERT, alert());
            }
            stopSelf();
        } else if (!device && !UsbDriveControl.busy()) {
            // Switched back some other way (shell, or a restart of this app's process).
            mUsbMode.setDeviceMarker(false);
            mIdleStop = true;
            stopSelf();
        }
    }

    private void createChannels() {
        final NotificationManager nm = getSystemService(NotificationManager.class);
        final NotificationChannel on = new NotificationChannel(CHANNEL_ON,
                getString(R.string.channel_on), NotificationManager.IMPORTANCE_LOW);
        final NotificationChannel alert = new NotificationChannel(CHANNEL_ALERT,
                getString(R.string.channel_alert), NotificationManager.IMPORTANCE_HIGH);
        nm.createNotificationChannel(on);
        nm.createNotificationChannel(alert);
    }

    private PendingIntent openScreen() {
        return PendingIntent.getActivity(this, 0, new Intent(this,
                UsbDriveControl.busy() && !UsbDriveControl.working() && !UsbDriveControl.pcActive() ? ControllerSessionActivity.class : UsbDriveActivity.class)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK), PendingIntent.FLAG_IMMUTABLE);
    }

    private Notification ongoing() {
        if (UsbDriveControl.pcActive()) {
            PendingIntent stop = PendingIntent.getService(this, 0,
                    new Intent(this, UsbModeService.class).setAction(STOP_PC), PendingIntent.FLAG_IMMUTABLE);
            return new Notification.Builder(this, CHANNEL_ON)
                    .setSmallIcon(R.drawable.ic_usb_device_emulator)
                    .setContentTitle(getString(R.string.usb_pc_title))
                    .setContentText(mPcStatus == null ? getString(R.string.usb_pc_wait) : mPcStatus)
                    .setContentIntent(openScreen())
                    .addAction(new Notification.Action.Builder(null, getString(R.string.usb_device_stop), stop).build())
                    .setOnlyAlertOnce(true).setOngoing(true).setShowWhen(false).build();
        }
        final boolean working = UsbDriveControl.working();
        return new Notification.Builder(this, CHANNEL_ON)
                .setSmallIcon(R.drawable.ic_usb_device_emulator)
                .setContentTitle(getString(R.string.usb_device_title))
                .setContentText(getString(working ? R.string.usb_virtual_working : R.string.usb_emulator_session_hint))
                .setStyle(new Notification.BigTextStyle()
                        .bigText(getString(working ? R.string.usb_virtual_working : R.string.usb_emulator_session_hint)))
                .setContentIntent(openScreen())
                .setOngoing(true)
                .setShowWhen(false)
                .build();
    }

    private Notification alert() {
        return new Notification.Builder(this, CHANNEL_ALERT)
                .setSmallIcon(R.drawable.ic_usb_device_emulator)
                .setContentTitle(getString(R.string.notification_alert_title))
                .setContentText(getString(R.string.notification_alert_text))
                .setStyle(new Notification.BigTextStyle()
                        .bigText(getString(R.string.notification_alert_text)))
                .setContentIntent(openScreen())
                .setAutoCancel(true)
                .build();
    }
}
