package org.andr36oid.subsystemsetup;

import android.app.Activity;
import android.content.Intent;
import android.graphics.Color;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.os.SystemProperties;
import android.view.Gravity;
import android.view.KeyEvent;
import android.view.MotionEvent;
import android.view.WindowManager;
import android.widget.TextView;
import android.widget.Toast;

/**
 * Cover for the native PortMaster runtime. It is the last thing Android draws
 * before the port takes the display and the first thing it shows afterwards.
 * It asks init to start the broker, swallows every button (events queued while
 * Android was frozen must not reach the launcher) and closes once the broker
 * reports idle again.
 */
public class NativePortActivity extends Activity {
    private static final String STATE="sys.andr36oid.pmn.state";
    private static final String REQUEST="sys.andr36oid.pmn.request";
    private static final String ERROR="sys.andr36oid.pmn.error";
    private static final long SETTLE_MS=700;
    private final Handler handler=new Handler(Looper.getMainLooper());
    private TextView text;
    private boolean seenBusy;
    private long requested;
    private long idleSince;

    @Override public void onCreate(Bundle saved) {
        super.onCreate(saved);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        text=new TextView(this);
        text.setBackgroundColor(Color.BLACK);
        text.setTextColor(0xff808080);
        text.setGravity(Gravity.CENTER);
        text.setText("Starting port - hold Select and Start for 2 seconds to leave");
        setContentView(text);
        String spec=LaunchPortActivity.resolveSpec(getIntent());
        if(spec==null||spec.equals("ES")||spec.startsWith("TOOL:")) { finish(); return; }
        if(!"idle".equals(SystemProperties.get(STATE,"idle"))) { finish(); return; }
        try {
            SystemProperties.set("sys.andr36oid.pmn.port",spec);
            // One-launch choice of the Vulkan driver; the broker clears it and
            // refuses the launch when the console or the driver files lack it.
            String gpu=getIntent().getStringExtra("GPU");
            SystemProperties.set("sys.andr36oid.pmn.gpu","panvk".equals(gpu)?"panvk":"");
            // One drawn frame first, so the cover is what the composer keeps.
            handler.postDelayed(this::requestLaunch,300);
        } catch(RuntimeException e) { showFailure(R.string.native_port_start_failed); }
    }

    private void requestLaunch() {
        try {
            SystemProperties.set(REQUEST,"run");
        } catch(RuntimeException e) {
            showFailure(R.string.native_port_start_failed);
            return;
        }
        requested=SystemClock.uptimeMillis();
        handler.postDelayed(this::poll,250);
    }

    private void poll() {
        String state=SystemProperties.get(STATE,"idle");
        long now=SystemClock.uptimeMillis();
        if(!"idle".equals(state)) { seenBusy=true; idleSince=0; }
        else {
            // The broker clears the old error before consuming the request.
            // A fast rejection can return to idle between two polls.
            if(SystemProperties.get(REQUEST).isEmpty()) {
                switch(SystemProperties.get(ERROR)) {
                    case "low_memory":
                        showFailure(R.string.native_port_low_memory);
                        return;
                    case "panvk_device":
                        showFailure(R.string.native_port_vulkan_unsupported);
                        return;
                    case "panvk_files":
                        showFailure(R.string.native_port_vulkan_files_missing);
                        return;
                    case "start":
                        showFailure(R.string.native_port_start_failed);
                        return;
                }
            }
            if(seenBusy||now-requested>8000) {
                // Idle again: the port is over (or never started). Wait out stale input.
                if(idleSince==0) { idleSince=now; text.setText(""); }
                if(now-idleSince>=SETTLE_MS) { finishWithResult(); return; }
            }
        }
        handler.postDelayed(this::poll,250);
    }

    private void finishWithResult() {
        setResult(seenBusy?RESULT_OK:RESULT_CANCELED,new Intent());
        finish();
        overridePendingTransition(0,0);
    }

    private void showFailure(int message) {
        Toast.makeText(this,message,Toast.LENGTH_LONG).show();
        setResult(RESULT_CANCELED);
        finish();
        overridePendingTransition(0,0);
    }

    @Override public boolean dispatchKeyEvent(KeyEvent event) { return true; }
    @Override public boolean dispatchGenericMotionEvent(MotionEvent event) { return true; }
    @Override public boolean dispatchTouchEvent(MotionEvent event) { return true; }
    @Override public void onBackPressed() { }
    @Override protected void onDestroy() { handler.removeCallbacksAndMessages(null); super.onDestroy(); }
}
