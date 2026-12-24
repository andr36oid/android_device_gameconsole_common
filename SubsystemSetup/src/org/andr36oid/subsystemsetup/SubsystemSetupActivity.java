package org.andr36oid.subsystemsetup;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.ComponentName;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.res.ColorStateList;
import android.graphics.Color;
import android.graphics.Typeface;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.text.TextUtils;
import android.text.format.Formatter;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.KeyEvent;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.CheckBox;
import android.widget.FrameLayout;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;
import org.andr36oid.hints.HintBar;
import org.json.JSONArray;
import org.json.JSONObject;
import java.io.File;
import java.io.OutputStream;
import java.io.RandomAccessFile;
import java.nio.charset.StandardCharsets;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.EnumMap;
import java.util.HashMap;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/** Stable controller-first screens. Only the broker decides whether Linux is ready. */
public class SubsystemSetupActivity extends Activity {
    static final String P="sys.andr36oid.subsystem.";
    static final String SELECT="persist.sys.andr36oid.subsystem.selected";
    static final String EXTRA_LAUNCH="launch";
    static final String EXTRA_PORT_SOURCE="port_source";
    static final String EXTRA_PORT_LAUNCH="port_launch";
    /** One-shot token proving an in-process entry (not a third-party app) sent the launch. */
    static final String EXTRA_LAUNCH_TOKEN="launch_token";
    private static volatile String sLaunchToken;
    static String mintLaunchToken(){String t=Long.toHexString(new java.security.SecureRandom().nextLong());sLaunchToken=t;return t;}
    private static boolean consumeLaunchToken(String t){String want=sLaunchToken;sLaunchToken=null;return want!=null&&want.equals(t);}
    private static final int SAVE_LOG=41;
    private enum Screen { SPLASH, HOME, SETUP, PROGRESS, FAILED, LOGS, HISTORY, HISTORY_DETAIL, SETTINGS, IMAGES, CONTAINER, OPTIMIZE, SYNC, ADVANCED, STORAGE, FOLDERS, PICKER, ADD, UPDATE, UPDATING }
    private final Handler handler=new Handler(Looper.getMainLooper());
    private final ExecutorService io=Executors.newSingleThreadExecutor();
    private final Runnable poll=this::refresh;
    /** The page an install began from, and how it ended: Done goes back there (Add) or on to the containers. */
    private Screen relReturn;private boolean relEndedOk;private ReleaseSource focusAdded;
    private final EnumMap<Screen,Page> pages=new EnumMap<>(Screen.class);
    private final ArrayDeque<Screen> history=new ArrayDeque<>();
    private final Map<String,Row> imageRows=new LinkedHashMap<>();
    private final Map<String,Row> archiveRows=new LinkedHashMap<>();
    private final List<Setting> settings=new ArrayList<>();
    private final List<Image> images=new ArrayList<>();
    private final List<SubsystemBackend.Archive> archives=new ArrayList<>();
    private SubsystemBackend backend;
    private FrameLayout host;
    private HintBar hints;
    private TextView handoverNetworkHint;
    private TextView statusText,statusDot,splashMessage,setupStep,setupTitle,setupBody,setupInfo;
    private TextView failTitle,failCause,failHint;
    /** A start this screen asked for: when (wall clock), what, and whether the player came from the launcher. */
    private long launchAskedAt,launchEndedAt;private boolean awaitingLaunch,launchFromOutside;private String launchLabel="",failedAttempt="";
    private TextView progressTitle,progressPhase,progressDescription,progressDetail,progressElapsed,progressNote,logStatus,logText,optimizeInfo,optimizeResult,imagesEmpty;
    private final OptimizeProgress optimizeProgress=new OptimizeProgress();
    private ProgressBar workBar;
    private ScrollView logScroll;
    private LinearLayout imageList,splashActions,historyList;
    private final List<StartHistory.Entry> startHistory=new ArrayList<>();
    private final Map<String,Row> historyRows=new LinkedHashMap<>();
    private String attemptId="";
    private TextView historyEmpty,attemptHeading,attemptTimeline;
    private Row setupReadyRow,playRow,optimizeRow,imagesRow,setupContinue,keepRow,optimizeAction,recoverRow;
    private Screen screen,restoreScreen;
    private String containerId="",onceContainer="";
    private TextView containerHeading,containerDescription,setupNetworkHint,progressNetworkHint,backgroundHome;
    private Row containerStart,containerDefault,containerRename,containerUpdate,containerRemoveFull,containerRetroArch,containerBoot,containerMemory,containerCpu,containerShell,containerRemove,containerWeb;
    private String startingContainerName="";
    private boolean handoverOffline;
    private String releaseContainerId="";
    private Row bootChoiceRow,bootOpenRow,bootMenuRow;
    private Snapshot snapshot=new Snapshot(),cachedSnapshot;
    private String backgroundToken="";
    private long backgroundRequestedAt;
    private boolean backgroundPending;
    private String log="",optLog="",version="",latestLog="",exportLog="",launchTarget="";
    private String scanBaseline="",observedDone="",requestDone="",pendingVerb="",deferredRequest="";
    private long overlays,scanAt,requestedAt;
    private int setupIndex;
    private ReleaseUpdate release;
    private OpenWrtDownload openwrt;
    private ReleaseSource releaseSource=ReleaseSource.DARKOS;
    private final Map<ReleaseSource,ReleaseUpdate.Offer> sourceOffers=new EnumMap<>(ReleaseSource.class);
    private final Map<ReleaseSource,String> sourceErrors=new EnumMap<>(ReleaseSource.class);
    private final Map<ReleaseSource,Row> sourceRows=new EnumMap<>(ReleaseSource.class);
    private boolean sourcesChecking;
    private ReleaseUpdate.State relState=new ReleaseUpdate.State();
    private ReleaseUpdate.Installed relInstalled=new ReleaseUpdate.Installed();
    private ReleaseUpdate.Offer relOffer;
    private String relCheckError="";
    private boolean relChecking,relChecked;
    private Row relCheckRow,relInstallRow,relHomeRow,relSetupRow,relDoneRow,relLogRow;
    private TextView relInstalledText,relStoredText,relTitle,relDetail,relNote,relMessage;
    private final TextView[] relSteps=new TextView[4];
    private ProgressBar relBar;
    private Button relCancel;
    private boolean portLaunch;
    private boolean resumed,reading,initialResolved,scanWaiting,scanAttempted,pending,wasBusy,wasCleanupFailed,keepOriginal,tailOptimization,followLog=true;

    static final class Image {
        final String id,name,path; final long original,optimized;
        final ContainerCatalog.Entry container;
        final BackgroundContainerStatus background;
        Image(ContainerCatalog.Entry entry) { this(entry,BackgroundContainerStatus.unknown(entry.id)); }
        Image(ContainerCatalog.Entry entry,BackgroundContainerStatus status) {
            background=status;
            container=entry;id=entry.id;name=entry.displayName;path=entry.location;
            original=entry.originalBytes;optimized=entry.optimizedBytes;
        }
        boolean running() { return "background".equals(container.kind)?background.busy():container.running(); }
    }
    /** Read property state off the UI thread, including the resolver's publication guard. */
    private static final class Snapshot {
        final Map<String,String> values=new HashMap<>();
        boolean stable;
        Snapshot() { }
        String value(String key) {String v=values.get(key);return v==null?"":v;}
        boolean ready() {return "1".equals(value("ready"))&&"1".equals(value("image"));}
        boolean available() {return "1".equals(value("image"));}
        // Storage calls report progress in their own page, like the image scan.
        private boolean foreground(String op) {return !op.isEmpty()&&!"scan".equals(op)&&!"mounts".equals(op);}
        boolean busy() {return foreground(value("operation"))||"running".equals(value("session"));}
        boolean working() {return busy()||foreground(value("request"));}
        boolean settled() {
            if(!stable||number(value("resolve_seq"))<=0||!value("resolve_seq").equals(value("resolve_guard")))return false;
            switch(value("resolve_state")) {
                case "ready_plain":case "ready_erofs":case "fallback_plain":
                    return available()&&!value("resolved").isEmpty();
                case "no_image":case "selected_missing":case "invalid_image":return !available();
                default:return false;
            }
        }
        static Snapshot read() {
            Snapshot s=new Snapshot();String beforeOperation=get(P+"operation"),guard=get(P+"resolve_guard");
            for(String key:new String[]{"ready","image","operation","request","session","resolved","resolve_selection","resolve_state","resolve_seq",
                    "done_seq","result","provisioning","opt_state","opt_bytes","opt_total","opt_elapsed",
                    "opt_free","opt_available","opt_required","opt_job","launch_error","opt_error","select_error"}) s.values.put(key,get(P+key));
            s.values.put("resolve_guard",guard);
            s.stable=guard.equals(get(P+"resolve_guard"))&&!guard.endsWith(":writing")&&
                    beforeOperation.equals(s.value("operation"))&&beforeOperation.equals(get(P+"operation"));
            return s;
        }
    }
    static long number(String s) {try{return Long.parseLong(s.trim());}catch(RuntimeException e){return 0;}}
    static String get(String key) {return SubsystemBackend.get(key);}
    static void put(String key,String value) {if(!SubsystemBackend.set(key,value))throw new IllegalStateException(key);}
    static boolean isReady() {return "1".equals(get(P+"ready"))&&"1".equals(get(P+"image"));}
    static void updateLauncher(Activity context) {updateLauncher((android.content.Context)context);}
    static void updateLauncher(android.content.Context context) {
        // One launcher entry (see DaijishouPlayerLauncher), shown only while the broker
        // has an image: a console that cannot hold dArkOSen (a small eMMC install) gets
        // no EmulationStation icon, and setup stays reachable from Settings > System.
        // Decided again at every start and settings update, so a state kept in /data
        // cannot hide it for good; an unfinished scan (empty) changes nothing.
        final String image=SubsystemBackend.get(SubsystemBackend.IMAGE);
        if(image.isEmpty())return;
        final android.content.ComponentName entry=new android.content.ComponentName(
                context.getPackageName(),"org.andr36oid.subsystemsetup.DaijishouPlayerLauncher");
        final int state="0".equals(image)
                ?android.content.pm.PackageManager.COMPONENT_ENABLED_STATE_DISABLED
                :android.content.pm.PackageManager.COMPONENT_ENABLED_STATE_DEFAULT;
        final android.content.pm.PackageManager pm=context.getPackageManager();
        try {
            if(pm.getComponentEnabledSetting(entry)!=state)
                pm.setComponentEnabledSetting(entry,state,android.content.pm.PackageManager.DONT_KILL_APP);
        } catch(RuntimeException ignored) { }
    }
    @Override public void onCreate(Bundle saved) {
        super.onCreate(saved);
        setContentView(R.layout.subsystem_shell);
        backend=new SubsystemBackend(this);release=new ReleaseUpdate(this);openwrt=new OpenWrtDownload(this);
        hints=HintBar.attachDefault(this);
        host=findViewById(R.id.screen_host);statusText=findViewById(R.id.status_text);statusDot=findViewById(R.id.status_dot);
        if(saved!=null) {
            try {restoreScreen=Screen.valueOf(saved.getString("screen","HOME"));}catch(IllegalArgumentException ignored) { }
            if(restoreScreen==Screen.FOLDERS)restoreScreen=Screen.STORAGE;
            if(restoreScreen==Screen.PICKER)restoreScreen=Screen.ADVANCED;
            advancedRootfs=saved.getString("advanced_rootfs","");advancedHandoff=saved.getBoolean("advanced_handoff",true);
            setupIndex=saved.getInt("setup_step",0);keepOriginal=saved.getBoolean("keep_original");
            pending=saved.getBoolean("pending");pendingVerb=saved.getString("pending_verb","");
            deferredRequest=saved.getString("deferred_request","");
            requestedAt=saved.getLong("requested_at");requestDone=saved.getString("request_done","");
            handoverOffline=saved.getBoolean("handover_offline",false);
            startingContainerName=saved.getString("starting_container_name","");
            launchTarget=saved.getString("launch_target","");portLaunch=saved.getBoolean("port_launch");
            exportLog=saved.getString("export_log","");attemptId=saved.getString("attempt_id","");
            launchAskedAt=saved.getLong("launch_asked_at");launchLabel=saved.getString("launch_label","");launchFromOutside=saved.getBoolean("launch_from_outside");
            awaitingLaunch=saved.getBoolean("awaiting_launch");failedAttempt=saved.getString("failed_attempt","");
            containerId=saved.getString("container_id","");
        } else {
            if(getIntent().getBooleanExtra("containers",false))restoreScreen=Screen.IMAGES;
            // The activity is exported only for Settings' IA_SETTINGS injection, which
            // carries no extras. A launch spec reaches the broker-privileged handoff, so
            // honor it only when it carries a one-shot token minted by an in-process
            // entry (LaunchPortActivity/EmulationStationActivity/RetroArchActivity). A
            // third-party app cannot read our process memory to forge the token, so it
            // cannot trigger a handoff. getLaunchedFromUid() does not exist on API 30.
            String launch=getIntent().getStringExtra(EXTRA_LAUNCH);
            boolean port=getIntent().getBooleanExtra(EXTRA_PORT_LAUNCH,false);
            if(launch!=null&&!consumeLaunchToken(getIntent().getStringExtra(EXTRA_LAUNCH_TOKEN))){launch=null;port=false;}
            launchTarget=launch==null?"":launch;
            portLaunch=port;
        }
        observedDone=get(P+"done_seq");
        // Construct all screens exactly once. No route rebuilds in the polling path.
        buildSplash();buildHome();buildSetup();buildProgress();buildFailure();buildLogs();buildHistory();buildSettings();buildImages();buildContainer();buildOptimize();buildSync();buildAdvanced();buildPicker();buildAdd();buildUpdate();buildUpdating();
        if(saved!=null&&saved.containsKey("games_draft")) {
            storage.draft.restore(saved.getString("games_draft"));
            storage.retained=true;
        }
        switchScreen(Screen.SPLASH);
        // An active operation owns the storage lock, so do not issue a competing scan.
        Snapshot opening=Snapshot.read();
        if(opening.stable)applySnapshot(opening,new ArrayList<>(),"","","",0);
        if(saved!=null&&!deferredRequest.isEmpty())postBrokerRequest(deferredRequest);
        // A settled resolver already describes the correct page. Refresh its
        // catalog in the background; direct handoffs have already entered Progress.
        if(!isBusy())handler.post(this::requestScan);
    }
    @Override protected void onSaveInstanceState(Bundle out) {
        super.onSaveInstanceState(out);
        if(storage.retained)out.putString("games_draft",storage.draft.snapshot().toString());
        out.putString("advanced_rootfs",advancedRootfs);out.putBoolean("advanced_handoff",advancedHandoff);
        out.putString("screen",screen.name());out.putInt("setup_step",setupIndex);out.putBoolean("keep_original",keepOriginal);
        out.putBoolean("pending",pending);out.putString("pending_verb",pendingVerb);out.putString("deferred_request",deferredRequest);out.putLong("requested_at",requestedAt);
        out.putBoolean("handover_offline",handoverOffline);out.putString("starting_container_name",startingContainerName);
        out.putString("request_done",requestDone);out.putString("launch_target",launchTarget);out.putBoolean("port_launch",portLaunch);
        out.putString("attempt_id",attemptId);out.putString("export_log",exportLog);out.putString("container_id",containerId);
        out.putLong("launch_asked_at",launchAskedAt);out.putString("launch_label",launchLabel);out.putBoolean("launch_from_outside",launchFromOutside);
        out.putBoolean("awaiting_launch",awaitingLaunch);out.putString("failed_attempt",failedAttempt);
    }
    @Override protected void onResume() {super.onResume();resumed=true;handler.removeCallbacks(poll);handler.post(poll);}
    @Override protected void onPause() {resumed=false;handler.removeCallbacks(poll);handler.removeCallbacks(holdFire);holdTarget=null;super.onPause();}
    @Override protected void onDestroy() {handler.removeCallbacksAndMessages(null);io.shutdownNow();super.onDestroy();}
    @Override public void onBackPressed() {
        if(screen==Screen.FOLDERS){storage.up();return;}
        if(screen==Screen.STORAGE){storage.back();return;}
        if(screen==Screen.FAILED){closeFailure();return;}
        if(screen==Screen.SETUP&&setupIndex>0) {setupIndex--;updateSetup();return;}
        if(screen==Screen.PICKER&&!pickerPath.isEmpty()) {pickerUp();return;}
        if(screen==Screen.UPDATING) {if(relState.finished)finishRelease();else if(relState.cancellable)confirmCancelRelease();return;}
        if(!history.isEmpty()) {
            Screen previous=history.pop();
            if(previous==Screen.PROGRESS&&!isBusy())previous=idleScreen();
            switchScreen(previous);return;
        }
        if(screen!=Screen.HOME&&screen!=Screen.PROGRESS&&screen!=Screen.SPLASH) {
            switchScreen(initialResolved?Screen.HOME:Screen.SPLASH);return;
        }
        super.onBackPressed();
    }
    static String tail(String path,int bytes) {
        try(RandomAccessFile f=new RandomAccessFile(path,"r")) {
            int n=(int)Math.min(f.length(),bytes);byte[] b=new byte[n];f.seek(f.length()-n);f.readFully(b);
            return new String(b,StandardCharsets.UTF_8).trim();
        }catch(Exception e){return "";}
    }
    /** The most recent non-blank line of the broker boot log, for the progress screen. */
    private String lastLogLine() {
        if(log.isEmpty())return "";
        String[] lines=log.split("\n");
        for(int i=lines.length-1;i>=0;i--) {String line=lines[i].trim();if(!line.isEmpty())return line;}
        return "";
    }
    private void refresh() {
        if(!resumed||reading)return;
        reading=true;
        io.execute(()->{
            List<Image> found=new ArrayList<>();
            String catalog="/data/local/tmp/portmaster/containers.tsv";
            if(!new File(catalog).isFile())catalog="/data/local/tmp/portmaster/images.tsv";
            for(ContainerCatalog.Entry entry:ContainerCatalog.parseLines(tail(catalog,524288)))found.add(new Image(entry,"background".equals(entry.kind)?backend.backgroundStatus(entry.id):BackgroundContainerStatus.unknown(entry.id)));
            String boot=tail("/data/local/tmp/portmaster/boot.log",65536);
            String optimization=tail("/data/local/tmp/portmaster/optimize.log",65536);
            String ver=tail("/data/local/tmp/portmaster/version.txt",1024);
            long used=number(tail("/data/local/tmp/portmaster/overlay-bytes",64));
            List<StartHistory.Entry> foundHistory=StartHistory.read(StartHistory.DIRECTORY);
            List<SubsystemBackend.Archive> foundArchives=backend.archives();
            ReleaseUpdate.State updating=openwrt.active()?openwrt.poll():release.poll();
            ReleaseUpdate.Installed have=ReleaseUpdate.installed();
            Snapshot next=Snapshot.read();
            next.values.put("android_online",backend.online()?"1":"0");
            handler.post(()->{
                reading=false;if(isDestroyed())return;
                relState=updating;relInstalled=have;startHistory.clear();startHistory.addAll(foundHistory);updateHistory();
                if(next.stable){archives.clear();archives.addAll(foundArchives);applySnapshot(next,found,boot,optimization,ver,used);}
                pollBackgroundRequest();
                retryScanIfTimedOut();
                if(resumed)handler.postDelayed(poll,1000);
            });
        });
    }
    private void applySnapshot(Snapshot next,List<Image> found,String boot,String optimization,String ver,long used) {
        snapshot=next;images.clear();images.addAll(found);log=boot;optLog=optimization;version=ver;overlays=used;
        String done=snapshot.value("done_seq");
        boolean failed=false;
        if(!done.equals(observedDone)) {
            observedDone=done;
            String result=snapshot.value("result");
            failed=!result.isEmpty()&&!"done".equals(result)&&!"0".equals(result);
        }
        // The update page reports its own failures; the worker's log is one press away there.
        if(relState.active)failed=false;
        if(pending&&(snapshot.busy()||!requestDone.equals(done)))pending=false;
        // A start waits for a scan that is running, up to a minute.
        if(pending&&SystemClock.elapsedRealtime()-requestedAt>70000) {pending=false;failed=true;}
        boolean cleanupFailed="cleanup_failed".equals(snapshot.value("session"));
        if(next.settled())cachedSnapshot=next;
        boolean scanFinished=scanWaiting&&next.settled()&&!scanBaseline.equals(next.value("resolve_seq"))&&
                !"scan".equals(next.value("operation"));
        if(scanFinished)scanWaiting=false;
        // Atomic on-disk rows remain useful while a new property publication
        // is pending. Do not hide them behind the opening spinner. An automatic
        // launch intent still waits for the live resolver, as before.
        boolean knownCatalog=!found.isEmpty()&&launchTarget.isEmpty();
        if(!initialResolved&&(snapshot.working()||pending||snapshot.settled()||failed||cleanupFailed||knownCatalog)) {
            initialResolved=true;
            Screen destination=failed||cleanupFailed?failurePage():relState.active?Screen.UPDATING:isBusy()?Screen.PROGRESS:
                    !snapshot.settled()&&knownCatalog?Screen.IMAGES:idleScreen();
            // Resolve launcher intents before exposing Home. request() paints
            // Progress before posting the broker trigger to the next frame.
            if(!launchTarget.isEmpty()&&snapshot.ready()&&!launchBusy()) {
                String target=launchTarget;launchTarget="";launchFromOutside=true;launch(target,false);
                destination=isBusy()?Screen.PROGRESS:Screen.LOGS;
            } else if(!isBusy()&&!relState.active&&restoreScreen!=null&&restoreScreen!=Screen.SPLASH&&restoreScreen!=Screen.PROGRESS&&restoreScreen!=Screen.UPDATING) {
                destination=restoreScreen==Screen.SETUP&&snapshot.ready()?Screen.HOME:restoreScreen;
            }
            if(screen==Screen.SPLASH)switchScreen(destination);
            restoreScreen=null;launchTarget=heldLaunch(launchTarget,snapshot.ready(),launchBusy());if(launchTarget.isEmpty())portLaunch=false;
        }
        // A game asked for while the broker was busy (Play right after switching the system) starts once it is free.
        if(initialResolved&&(failed||cleanupFailed)){launchTarget="";portLaunch=false;}
        if(initialResolved&&launchNow(launchTarget,snapshot.ready(),launchBusy(),relState.active)) {
            String target=launchTarget;launchTarget="";launchFromOutside=true;launch(target,false);
            if(screen!=Screen.PROGRESS&&isBusy()){history.clear();switchScreen(Screen.PROGRESS);}
        }
        // No cached publication yet (or the opening operation ended before our
        // first poll). Only this case needs the neutral opening spinner.
        if(!initialResolved&&!scanAttempted&&!snapshot.working()&&!pending)requestScan();
        boolean busy=isBusy();
        if(initialResolved&&relState.active) {
            if(screen!=Screen.UPDATING&&screen!=Screen.LOGS){relReturn=screen;history.clear();switchScreen(Screen.UPDATING);}
        } else if(initialResolved) {
            if(screen==Screen.UPDATING){history.clear();Screen back=relReturn==Screen.ADD?(relEndedOk?Screen.IMAGES:Screen.ADD):Screen.UPDATE;relReturn=null;
                if(back==Screen.IMAGES){focusAdded=releaseSource;Image added=installedSystem(releaseSource);Row row=added==null?null:imageRows.get(added.id);if(row!=null){pages.get(Screen.IMAGES).focus=row;focusAdded=null;}}
                if(back==Screen.ADD)updateAdd();switchScreen(back);}
            else if(failed||(cleanupFailed&&!wasCleanupFailed)) {
                if(failed)toast(R.string.asl_failed);
                if(screen!=failurePage())open(failurePage());
            } else if(busy&&!wasBusy&&screen!=Screen.PROGRESS) {
                history.clear();switchScreen(Screen.PROGRESS);
            } else if(!busy&&wasBusy&&screen==Screen.PROGRESS) {
                if(launchAskedAt>0){awaitingLaunch=true;launchEndedAt=SystemClock.elapsedRealtime();}
                else {history.clear();switchScreen(idleScreen());}
            } else if(snapshot.ready()&&screen==Screen.SETUP) {
                history.clear();switchScreen(Screen.HOME);
            }
        }
        if(awaitingLaunch&&!busy)settleLaunch();
        wasBusy=busy;wasCleanupFailed=cleanupFailed;
        updateLauncher(this);
        updateViews();
    }
    private boolean isBusy() {return pending||snapshot.working();}
    /** Busy for a start: also while the broker has not yet prepared the system just switched to (night 14, Ultra). */
    private boolean launchBusy() {return isBusy()||selectionPending(get(SELECT),snapshot.value("resolve_selection"));}
    /**
     * The saved selection is not the one the broker last prepared: right after a switch the old system still reads
     * ready while its replacement is prepared as a scan, and Play would start the system switched away from.
     */
    static boolean selectionPending(String selected,String preparedFor) {
        return selected!=null&&!selected.isEmpty()&&!selected.equals(preparedFor);
    }
    /** What is still to start after the first look: a game asked for while the broker is busy waits for it. */
    static String heldLaunch(String target,boolean ready,boolean busy) {
        return target==null||target.isEmpty()||!busy?"":target;
    }
    /** Whether a held game starts now: the system is ready, nothing else runs and no update is on. */
    static boolean launchNow(String target,boolean ready,boolean busy,boolean updating) {
        return target!=null&&!target.isEmpty()&&ready&&!busy&&!updating;
    }
    private Screen idleScreen() {return snapshot.ready()?Screen.HOME:Screen.SETUP;}
    private Image selected() {
        String wanted=get(SELECT),resolved=snapshot.value("resolved");
        for(Image image:images)if(image.container.isDefault)return image;
        for(Image image:images)if(image.id.equals(wanted))return image;
        if(!wanted.isEmpty())return null;
        for(Image image:images)if(image.id.equals(resolved)&&!ReleaseSource.explicitDefaultOnly(image.container.system))return image;
        for(Image image:images)if(!ReleaseSource.explicitDefaultOnly(image.container.system))return image;
        return null;
    }
    private String size(long value) {return Formatter.formatFileSize(this,value);}
    private String optBytes(long value) {return OptimizeProgress.bytes(value,Locale.getDefault(),getString(R.string.ss_unit_gb),getString(R.string.ss_unit_mb));}
    private String info() {
        Image image=selected();if(image==null)return getString(R.string.asl_empty);
        return getString(R.string.asl_info,image.name,image.path,size(image.original),size(image.optimized),size(overlays),version.isEmpty()?image.name:version);
    }
    private void updateViews() {
        int status=!initialResolved||(!snapshot.settled()&&scanWaiting)?R.string.ss_checking:isBusy()?R.string.ss_working:snapshot.ready()?R.string.asl_ready:R.string.ss_not_setup;
        setText(statusText,getString(status));
        setText(statusDot,initialResolved&&!snapshot.ready()&&!isBusy()?"○":"●");
        statusDot.setTextColor(color(android.R.attr.colorAccent));
        Image image=selected();
        playRow.title(snapshot.ready()&&image!=null?getString(R.string.ct_start_named,image.name):getString(R.string.ss_setup));
        playRow.subtitle(image!=null&&!image.container.usable?getString(R.string.ct_unusable):getString(snapshot.ready()?R.string.ct_default_note:R.string.ct_setup_note));
        playRow.setEnabled(!isBusy()&&(image==null||image.container.usable));
        List<String> runningNames=new ArrayList<>();
        for(Image runningImage:images)if("background".equals(runningImage.container.kind)&&runningImage.background.fresh&&"running".equals(runningImage.background.state))runningNames.add(runningImage.name);
        setText(backgroundHome,runningNames.isEmpty()?"":getString(runningNames.size()==1?R.string.bg_home_running:R.string.bg_home_running_many,android.text.TextUtils.join(", ",runningNames)));
        backgroundHome.setVisibility(runningNames.isEmpty()?View.GONE:View.VISIBLE);
        boolean optimized=alreadyOptimized(),optFailed=optimizeFailed();
        String optResult=optimized?getString(R.string.ss_already_optimized):"";
        if(optFailed)optResult+=(optResult.isEmpty()?"":"\n")+optimizeFailure();
        optimizeRow.subtitle(optResult.isEmpty()?getString(R.string.ss_optimize_note):optResult.replace('\n',' '));
        optimizeRow.setEnabled((snapshot.available()||image!=null||optFailed)&&!isBusy());
        imagesRow.subtitle(image==null?getString(R.string.ct_containers_note):image.name);
        updateSetup();updateProgress();updateImages();updateContainer();updateSettings();updateRelease();updateAdd();
        setText(optimizeInfo,info());
        keepRow.subtitle(getString(keepOriginal?R.string.ss_on:R.string.ss_off));keepRow.setSelected(keepOriginal);
        setText(optimizeResult,optResult);optimizeResult.setVisibility(optResult.isEmpty()?View.GONE:View.VISIBLE);
        optimizeAction.title(optimized?R.string.ss_already_optimized:optFailed?R.string.ss_retry_optimize:R.string.ss_optimize);
        optimizeAction.setEnabled(image!=null&&image.original>0&&!optimized&&!isBusy());
        keepRow.setEnabled(!optimized&&!isBusy());
        String diagnostics=getString(R.string.ss_diagnostics)+"\n"+getString(R.string.ss_diagnostic_values,
                snapshot.value("session"),snapshot.value("resolve_state"),snapshot.value("operation"),
                snapshot.value("launch_error"),snapshot.value("opt_error"),snapshot.value("select_error"))+
                "\n\n"+getString(R.string.ss_image_details)+"\n"+info();
        String boot="\n\n"+getString(R.string.ss_boot_section)+"\n"+(log.isEmpty()?getString(R.string.subsystem_log_waiting):log);
        String optimization="\n\n"+getString(R.string.ss_opt_section)+"\n"+optLog;
        // Keep the most recent operation's log last, including its completion,
        // rather than jumping to an older log as soon as the operation clears.
        String activeOp=pending?pendingVerb:snapshot.value("operation");
        if("optimize".equals(activeOp))tailOptimization=true;
        else if("run".equals(activeOp)||"running".equals(snapshot.value("session")))tailOptimization=false;
        latestLog=diagnostics+(tailOptimization?boot+optimization:optimization+boot);
        if(followLog||logText.getText().length()==0)updateLogText();
        updateLogStatus();
        showControl(recoverRow,"cleanup_failed".equals(snapshot.value("session")),logScroll);
    }
    private void open(Screen next) {if(screen==next)return;history.push(screen);switchScreen(next);}
    /** Visibility and focus change only on navigation or a real operation transition. */
    private void switchScreen(Screen next) {
        if(screen==next)return;
        if(next!=Screen.IMAGES)focusAdded=null;
        Page old=pages.get(screen);
        if(old!=null) {View focus=getCurrentFocus();if(focus!=null&&isInside(focus,old.root))old.focus=focus;old.root.setVisibility(View.GONE);}
        Screen from=screen;
        screen=next;Page page=pages.get(next);page.root.setVisibility(View.VISIBLE);
        storage.entered(next,from);
        if(next==Screen.LOGS) {
            hints.set("A",getString(R.string.ss_copy_save),"B",getString(R.string.andr36oid_hint_back));
            hints.setLeading(getString(R.string.ss_log_keys));
            if(followLog)updateLogText();
        } else if(next==Screen.HISTORY||next==Screen.HISTORY_DETAIL) {
            hints.set("A",getString(R.string.cth_details),"Y",getString(R.string.cth_full_log),"X",getString(R.string.cth_save),"B",getString(R.string.andr36oid_hint_back));
            hints.setLeading(null);
        } else if(next==Screen.IMAGES) {
            hints.set("A",getString(R.string.ct_open),"X",getString(R.string.ct_start_once),"B",getString(R.string.andr36oid_hint_back));
            hints.setLeading(null);
        } else {
            hints.set("A",getString(R.string.andr36oid_hint_select),"B",getString(R.string.andr36oid_hint_back));
            hints.setLeading(null);
        }
        handler.post(()->{
            if(isDestroyed()||screen!=next)return;
            if(page.focus!=null&&page.focus.isShown()&&page.focus.isEnabled())page.focus.requestFocus();
            else focusFirst(page.root);
            if(next==Screen.LOGS&&followLog)logScroll.fullScroll(View.FOCUS_DOWN);
        });
    }
    private static boolean isInside(View view,View ancestor) {
        while(view!=null) {if(view==ancestor)return true;view=view.getParent() instanceof View?(View)view.getParent():null;}return false;
    }
    private boolean focusFirst(View view) {
        if(view.getVisibility()!=View.VISIBLE||!view.isEnabled())return false;
        if(view.isFocusable())return view.requestFocus();
        if(view instanceof ViewGroup) {ViewGroup group=(ViewGroup)view;for(int i=0;i<group.getChildCount();i++)if(focusFirst(group.getChildAt(i)))return true;}
        return false;
    }
    private final class Page {
        final LinearLayout root,column;
        View focus;
        Page(Screen key,boolean scroll) {
            root=column();root.setVisibility(View.GONE);host.addView(root,new FrameLayout.LayoutParams(-1,-1));
            if(scroll) {
                ScrollView scroller=new ScrollView(SubsystemSetupActivity.this);scroller.setFillViewport(true);
                scroller.setClipToPadding(false);scroller.setFocusable(false);
                root.addView(scroller,new LinearLayout.LayoutParams(-1,-1));
                column=column();scroller.addView(column,new ScrollView.LayoutParams(-1,-2));
            } else column=root;
            pages.put(key,this);
        }
        void heading(int title,int note) {
            TextView heading=text(getString(title),22,true);heading.setAccessibilityHeading(true);
            column.addView(heading,lp(-1,-2,0,0,0,2));
            if(note!=0)column.addView(secondary(getString(note),12),lp(-1,-2,0,0,0,8));
        }
    }
    private void buildSplash() {
        Page p=new Page(Screen.SPLASH,false);p.column.setGravity(Gravity.CENTER);
        ProgressBar spinner=new ProgressBar(this);spinner.setIndeterminateTintList(accent());
        p.column.addView(spinner,new LinearLayout.LayoutParams(dp(32),dp(32)));
        splashMessage=secondary(getString(R.string.ss_phase_scan),14);splashMessage.setGravity(Gravity.CENTER);
        p.column.addView(splashMessage,lp(-1,-2,0,16,0,12));
        splashActions=column();splashActions.setVisibility(View.GONE);p.column.addView(splashActions,new LinearLayout.LayoutParams(-1,-2));
        row(splashActions,"↻",R.string.asl_scan,"",this::retryScan);
        row(splashActions,"≡",R.string.cth_title,"",()->open(Screen.HISTORY)).chevron();
    }
    private void buildHome() {
        Page p=new Page(Screen.HOME,true);
        playRow=row(p.column,"▶",R.string.ss_play,getString(R.string.ct_default_note),()->{
            if(!snapshot.ready()){setupIndex=0;updateSetup();open(Screen.SETUP);return;}
            launch("ES",true);
        });
        backgroundHome=secondary("",12);backgroundHome.setVisibility(View.GONE);
        p.column.addView(backgroundHome,lp(-1,-2,0,0,0,8));
        imagesRow=row(p.column,"▣",R.string.ct_containers,getString(R.string.ct_containers_note),()->open(Screen.IMAGES)).chevron();
        relHomeRow=row(p.column,"⇩",R.string.ct_add,"",()->open(Screen.ADD)).chevron();
        row(p.column,"⚙",R.string.ss_settings,getString(R.string.ss_settings_note),()->open(Screen.SETTINGS)).chevron();
        row(p.column,"≡",R.string.cth_title,getString(R.string.cth_note),()->open(Screen.HISTORY)).chevron();
    }
    private void buildSetup() {
        Page p=new Page(Screen.SETUP,true);
        setupStep=secondary("",12);setupStep.setTextColor(color(android.R.attr.colorAccent));
        p.column.addView(setupStep,lp(-1,-2,0,0,0,6));
        setupTitle=text("",22,true);setupTitle.setAccessibilityHeading(true);p.column.addView(setupTitle,lp(-1,-2,0,0,0,8));
        setupBody=secondary("",14);p.column.addView(setupBody,lp(-1,-2,0,0,0,8));
        setupInfo=secondary("",12);p.column.addView(setupInfo,lp(-1,-2,0,0,0,12));
        setupNetworkHint=secondary(getString(R.string.ct_network_hint),12);p.column.addView(setupNetworkHint,lp(-1,-2,0,0,0,12));
        setupReadyRow=toggle(p.column,R.string.ss_prestage_title,SubsystemBackend.PRESTAGE,false);
        setupContinue=row(p.column,"→",R.string.subsystem_continue,"",()->{
            if(setupIndex<3){setupIndex++;updateSetup();pages.get(Screen.SETUP).focus=setupContinue;}
            else launch("SETUP",false);
        });
        relSetupRow=row(p.column,"⇩",R.string.ct_add,getString(R.string.ct_add_note),()->open(Screen.ADD)).chevron();
        row(p.column,"↻",R.string.asl_scan,getString(R.string.ss_images_note),this::retryScan);
        row(p.column,"▣",R.string.ct_containers,getString(R.string.ct_containers_note),()->open(Screen.IMAGES)).chevron();
        row(p.column,"⚙",R.string.asl_advanced,getString(R.string.ss_advanced_note),()->open(Screen.ADVANCED)).chevron();
        updateSetup();
    }
    private void updateSetup() {
        setText(setupStep,getString(R.string.subsystem_step_count,setupIndex+1,4));
        int title=setupIndex==0?R.string.subsystem_welcome:setupIndex==1?R.string.subsystem_image_title:setupIndex==2?R.string.ss_prestage_title:R.string.ss_setup_review;
        int body=setupIndex==0?R.string.subsystem_intro:setupIndex==1?R.string.asl_missing:setupIndex==2?R.string.ss_prestage_summary:R.string.asl_setup_body;
        setText(setupTitle,getString(title));setText(setupBody,getString(body));
        setText(setupInfo,setupIndex==3?getString(R.string.asl_perf_note):setupIndex==2?"":
                setupIndex==1?(scanWaiting?getString(R.string.ss_phase_scan):selected()==null?getString(R.string.asl_empty):selected().name):getString(R.string.subsystem_step_ports_summary));
        setupNetworkHint.setVisibility(setupIndex==3?View.VISIBLE:View.GONE);
        if(setupReadyRow!=null)setupReadyRow.setVisibility(setupIndex==2?View.VISIBLE:View.GONE);
        setupContinue.title(setupIndex==3?R.string.asl_start_setup:setupIndex==1&&snapshot.available()?R.string.ss_setup_next:R.string.subsystem_continue);
        setupContinue.setEnabled((setupIndex==0||snapshot.available())&&!isBusy());
    }
    private void buildProgress() {
        Page p=new Page(Screen.PROGRESS,false);
        LinearLayout center=column();center.setGravity(Gravity.CENTER);
        p.column.addView(center,new LinearLayout.LayoutParams(-1,0,1));
        progressTitle=text(getString(R.string.ct_starting),24,true);progressTitle.setGravity(Gravity.CENTER);progressTitle.setAccessibilityHeading(true);
        center.addView(progressTitle,lp(-1,-2,0,0,0,14));
        handoverNetworkHint=secondary(getString(R.string.ct_network_hint),12);handoverNetworkHint.setGravity(Gravity.CENTER);handoverNetworkHint.setVisibility(View.GONE);
        center.addView(handoverNetworkHint,lp(-1,-2,0,0,0,12));
        progressPhase=secondary("",16);progressPhase.setGravity(Gravity.CENTER);progressPhase.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        center.addView(progressPhase,lp(-1,-2,0,0,0,12));
        progressDescription=secondary("",13);progressDescription.setGravity(Gravity.CENTER);progressDescription.setVisibility(View.GONE);
        center.addView(progressDescription,lp(-1,-2,0,0,0,12));
        workBar=new ProgressBar(this,null,android.R.attr.progressBarStyleHorizontal);workBar.setMax(100);workBar.setIndeterminate(true);
        workBar.setProgressTintList(accent());workBar.setIndeterminateTintList(accent());
        center.addView(workBar,lp(-1,dp(12),32,0,32,12));
        progressDetail=secondary("",13);progressDetail.setGravity(Gravity.CENTER);center.addView(progressDetail,lp(-1,-2,0,0,0,10));
        progressElapsed=secondary("",13);progressElapsed.setGravity(Gravity.CENTER);progressElapsed.setVisibility(View.GONE);
        center.addView(progressElapsed,lp(-1,-2,0,0,0,10));
        progressNote=secondary(getString(R.string.ss_progress_note),12);progressNote.setGravity(Gravity.CENTER);
        center.addView(progressNote,new LinearLayout.LayoutParams(-1,-2));
        progressNetworkHint=secondary(getString(R.string.ct_network_hint),12);progressNetworkHint.setGravity(Gravity.CENTER);
        center.addView(progressNetworkHint,lp(-1,-2,0,8,0,0));
        LinearLayout actions=new LinearLayout(this);actions.setGravity(Gravity.CENTER);p.column.addView(actions,new LinearLayout.LayoutParams(-1,-2));
        Button logs=button(R.string.cth_title,()->open(Screen.HISTORY),true);actions.addView(logs,new LinearLayout.LayoutParams(0,dp(48),1));
    }
    private void updateProgress() {
        String op=pending?pendingVerb:snapshot.value("operation");
        if(op.isEmpty())op=snapshot.value("request");
        boolean optimize="optimize".equals(op),unpack="unpack".equals(op),running="running".equals(snapshot.value("session"));
        progressNetworkHint.setVisibility(unpack||"1".equals(snapshot.value("provisioning"))||"SETUP".equals(get(SubsystemBackend.PORT))?View.VISIBLE:View.GONE);
        boolean handoff=!optimize&&!unpack&&("run".equals(op)||running)&&!"0".equals(get(SubsystemBackend.HANDOFF));
        handoverNetworkHint.setVisibility(HandoverHint.show(handoff,handoverOffline)?View.VISIBLE:View.GONE);
        setText(progressTitle,getString(optimize?R.string.ss_optimize:unpack?R.string.ss_extract:handoff?R.string.ss_progress:running?R.string.ss_running:"run".equals(op)&&"1".equals(snapshot.value("provisioning"))?R.string.subsystem_provisioning:R.string.ss_progress));
        if(!optimize&&!unpack){
            String label=startingContainerName;
            if(label.isEmpty())for(Image image:images)if(image.id.equals(snapshot.value("resolved"))){label=image.name;break;}
            if(label.isEmpty()){Image image=selected();if(image!=null)label=image.name;}
            // Before the handover Android is still on screen, so the system is still starting.
            boolean shownRunning=running&&!handoff;
            setText(progressTitle,label.isEmpty()?getString(R.string.ct_starting):getString(shownRunning?R.string.ct_running_named:R.string.ct_starting_named,label));
        }
        progressDescription.setVisibility(optimize||unpack?View.VISIBLE:View.GONE);
        progressElapsed.setVisibility(optimize||unpack?View.VISIBLE:View.GONE);
        workBar.setVisibility(View.VISIBLE);
        if(unpack) {
            String phase=pending?"preparing":snapshot.value("opt_state");
            long done=pending?0:number(snapshot.value("opt_bytes")),total=pending?0:number(snapshot.value("opt_total"));
            long elapsed=pending?0:Math.max(0,number(snapshot.value("opt_elapsed")));
            int step=unpackStep(phase);
            if(phase.isEmpty())step=1;
            // Only the real end phases are terminal; an unrecognized phase stays neutral.
            boolean terminal="done".equals(phase)||"interrupted".equals(phase)||"failed".equals(phase);
            boolean determinate="extracting".equals(phase)&&total>0;
            if(workBar.isIndeterminate()==determinate)workBar.setIndeterminate(!determinate);
            if(determinate)workBar.setProgress(OptimizeProgress.percent(done,total));
            String detail="";
            if("extracting".equals(phase)&&total>0)detail=getString(R.string.ss_opt_bytes,OptimizeProgress.percent(done,total),
                    optBytes(done),optBytes(total));
            if(terminal) {
                workBar.setVisibility(View.GONE);
                boolean success="done".equals(phase),interrupted="interrupted".equals(phase);
                setText(progressPhase,getString(success?R.string.ss_extract_done:interrupted?R.string.ss_opt_interrupted:R.string.ss_opt_failed_title));
                setText(progressDescription,success?getString(R.string.ss_extract_done_description):interrupted?
                        getString(R.string.subsystem_optimize_interrupted):optimizeFailure());
                if(!success&&!snapshot.value("opt_job").isEmpty())detail=getString(R.string.ss_opt_job,snapshot.value("opt_job"));
            } else if(step>0) {
                int[] names={R.string.ss_opt_preparing,R.string.ss_extract_extracting,R.string.ss_opt_verifying,R.string.ss_opt_saving};
                int[] descriptions={R.string.ss_extract_preparing_description,R.string.ss_extract_extracting_description,
                        R.string.ss_opt_verifying_description,R.string.ss_extract_saving_description};
                setText(progressPhase,getString(R.string.ss_opt_step,step,getString(names[step-1])));
                setText(progressDescription,getString(descriptions[step-1]));
            } else {
                // Unrecognized, non-terminal phase: keep a neutral working state.
                setText(progressPhase,getString(R.string.ss_working));
                progressDescription.setVisibility(View.GONE);
            }
            setText(progressDetail,detail);progressDetail.setVisibility(detail.isEmpty()?View.GONE:View.VISIBLE);
            progressDetail.setTextColor(color(android.R.attr.textColorSecondary));
            setText(progressElapsed,getString(R.string.ss_opt_elapsed,OptimizeProgress.elapsed(elapsed)));
        } else if(optimize) {
            String phase=pending?"preparing":snapshot.value("opt_state");
            long done=pending?0:number(snapshot.value("opt_bytes")),total=pending?0:number(snapshot.value("opt_total"));
            long elapsed=pending?0:Math.max(0,number(snapshot.value("opt_elapsed")));
            int step=OptimizeProgress.step(phase);
            // An empty state is possible while the service acknowledges a request.
            if(phase.isEmpty())step=1;
            // Only the real end phases are terminal; an unrecognized phase stays neutral.
            boolean terminal="done".equals(phase)||"interrupted".equals(phase)||"failed".equals(phase);
            boolean determinate="building".equals(phase)&&total>0;
            if(workBar.isIndeterminate()==determinate)workBar.setIndeterminate(!determinate);
            if(determinate)workBar.setProgress(OptimizeProgress.percent(done,total));
            // Feed every phase/poll, including building at zero bytes, so ETA
            // warms up from a local building baseline and resets on phase exit.
            long eta=optimizeProgress.remaining(snapshot.value("opt_job"),phase,done,total,elapsed);
            String detail="";
            if("building".equals(phase)) {
                String estimate;
                if(eta<0)estimate=getString(R.string.ss_opt_estimating);
                else if(eta<60)estimate=getString(R.string.ss_opt_eta_under_minute);
                else {long m=OptimizeProgress.minutes(eta);estimate=getResources().getQuantityString(R.plurals.ss_opt_eta_minutes,(int)m,m);}
                detail=determinate?getString(R.string.ss_opt_bytes,OptimizeProgress.percent(done,total),
                        optBytes(done),optBytes(total))+"\n"+estimate:estimate;
            }
            if(terminal) {
                workBar.setVisibility(View.GONE);
                boolean success="done".equals(phase),interrupted="interrupted".equals(phase);
                setText(progressPhase,getString(success?R.string.ss_opt_done:interrupted?R.string.ss_opt_interrupted:R.string.ss_opt_failed_title));
                setText(progressDescription,success?getString(R.string.ss_opt_done_description):interrupted?
                        getString(R.string.subsystem_optimize_interrupted):optimizeFailure());
                if(!success&&!snapshot.value("opt_job").isEmpty())detail=getString(R.string.ss_opt_job,snapshot.value("opt_job"));
            } else if(step>0) {
                int[] names={R.string.ss_opt_preparing,R.string.ss_opt_converting,R.string.ss_opt_verifying,R.string.ss_opt_saving};
                int[] descriptions={R.string.ss_opt_preparing_description,R.string.ss_opt_converting_description,
                        R.string.ss_opt_verifying_description,R.string.ss_opt_saving_description};
                setText(progressPhase,getString(R.string.ss_opt_step,step,getString(names[step-1])));
                setText(progressDescription,getString(descriptions[step-1]));
            } else {
                // Unrecognized, non-terminal phase: keep a neutral working state.
                setText(progressPhase,getString(R.string.ss_working));
                progressDescription.setVisibility(View.GONE);
            }
            setText(progressDetail,detail);progressDetail.setVisibility(detail.isEmpty()?View.GONE:View.VISIBLE);
            progressDetail.setTextColor(color(android.R.attr.textColorSecondary));
            setText(progressElapsed,getString(R.string.ss_opt_elapsed,OptimizeProgress.elapsed(elapsed)));
        } else {
            optimizeProgress.reset();
            progressDetail.setVisibility(View.VISIBLE);
            if(!workBar.isIndeterminate())workBar.setIndeterminate(true);
            int phase=handoff?R.string.ss_phase_run:pending?R.string.ss_phase_waiting:running?R.string.subsystem_session_running:
                    "select".equals(op)?R.string.ss_phase_select:"stop".equals(op)||"recover".equals(op)?R.string.ss_phase_stop:R.string.ss_phase_run;
            setText(progressPhase,getString(phase));
            // First-boot provisioning is one long silent step; show the live tail of
            // the broker log so it is clearly working and not hung.
            String last="1".equals(snapshot.value("provisioning"))?lastLogLine():"";
            if(!last.isEmpty()) {
                setText(progressDetail,last);
                progressDetail.setTextColor(color(android.R.attr.textColorSecondary));
            } else {
                setText(progressDetail,getString(handoff?R.string.ss_handoff_warning:running?R.string.asl_hotkey_help:R.string.ss_progress_note));
                progressDetail.setTextColor(color(handoff?android.R.attr.textColorPrimary:android.R.attr.textColorSecondary));
            }
        }
        setText(progressNote,getString(optimize?R.string.subsystem_optimize_time:unpack?R.string.ss_extract_note:R.string.asl_perf_note));
        if(optimize&&(pending||"preparing".equals(snapshot.value("opt_state")))) {
            String available=snapshot.value("opt_available");
            if(available.isEmpty())available=snapshot.value("opt_free");
            long required=number(snapshot.value("opt_required"));
            if(!pending&&!available.isEmpty()&&required>0)setText(progressNote,getString(R.string.ss_opt_space,
                    optBytes(number(available)),optBytes(required))+
                    "\n"+getString(R.string.subsystem_optimize_time));
        }
    }

    /** A start that failed while this screen was up: what, why and what to do, until the player says OK. */
    private void buildFailure() {
        Page p=new Page(Screen.FAILED,false);
        LinearLayout center=column();center.setGravity(Gravity.CENTER);
        p.column.addView(center,new LinearLayout.LayoutParams(-1,0,1));
        failTitle=text("",24,true);failTitle.setGravity(Gravity.CENTER);failTitle.setAccessibilityHeading(true);
        center.addView(failTitle,lp(-1,-2,0,0,0,16));
        failCause=text("",16,false);failCause.setGravity(Gravity.CENTER);failCause.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        center.addView(failCause,lp(-1,-2,24,0,24,12));
        failHint=secondary("",14);failHint.setGravity(Gravity.CENTER);center.addView(failHint,lp(-1,-2,24,0,24,0));
        LinearLayout actions=new LinearLayout(this);actions.setGravity(Gravity.CENTER);p.column.addView(actions,new LinearLayout.LayoutParams(-1,-2));
        Button ok=button(android.R.string.ok,this::closeFailure,true);actions.addView(ok,new LinearLayout.LayoutParams(0,dp(48),1));
        Button logs=button(R.string.cth_title,()->{attemptId=failedAttempt;open(Screen.HISTORY_DETAIL);updateAttemptDetails();},false);
        actions.addView(logs,lp(0,dp(48),12,0,0,0));((LinearLayout.LayoutParams)logs.getLayoutParams()).weight=1;
        p.focus=ok;
    }
    private void settleLaunch() {
        StartHistory.Entry e=startHistory.isEmpty()?null:startHistory.get(0);
        LaunchResult.Verdict verdict=LaunchResult.decide(launchAskedAt,e==null?-1:e.started,e==null?"":e.outcome,
                SystemClock.elapsedRealtime()-launchEndedAt);
        if(verdict==LaunchResult.Verdict.WAIT)return;
        awaitingLaunch=false;launchAskedAt=0;
        if(verdict==LaunchResult.Verdict.FAILED&&e!=null){showFailure(e);return;}
        if(screen==Screen.PROGRESS){history.clear();switchScreen(idleScreen());}
    }
    private void showFailure(StartHistory.Entry e) {
        failedAttempt=e.id;
        getSharedPreferences("subsystem_setup",MODE_PRIVATE).edit().putString("failure_notified",e.id).apply();
        setText(failTitle,launchLabel.isEmpty()?getString(R.string.sf_title):getString(R.string.sf_title_named,launchLabel));
        setText(failCause,StartHistory.cause(this,e));
        String hint=StartHistory.hint(this,e);setText(failHint,hint);failHint.setVisibility(hint.isEmpty()?View.GONE:View.VISIBLE);
        history.clear();switchScreen(Screen.FAILED);
    }
    /** OK: back to where the player started it - the launcher for a game or port, else Home. */
    private void closeFailure() {
        failedAttempt="";
        if(launchFromOutside){launchFromOutside=false;finish();return;}
        history.clear();switchScreen(idleScreen());
    }
    private Screen failurePage() {return startHistory.isEmpty()?Screen.LOGS:Screen.HISTORY;}
    private void buildHistory() {
        Page p=new Page(Screen.HISTORY,true);p.heading(R.string.cth_title,R.string.cth_note);
        historyEmpty=secondary(getString(R.string.cth_empty),14);p.column.addView(historyEmpty,lp(-1,-2,0,8,0,8));
        historyList=column();p.column.addView(historyList,new LinearLayout.LayoutParams(-1,-2));
        row(p.column,"≡",R.string.cth_full_log,"",()->open(Screen.LOGS)).chevron();
        Page detail=new Page(Screen.HISTORY_DETAIL,true);
        attemptHeading=text("",22,true);attemptHeading.setAccessibilityHeading(true);detail.column.addView(attemptHeading,lp(-1,-2,0,0,0,12));
        attemptTimeline=text("",14,false);detail.column.addView(attemptTimeline,lp(-1,-2,0,0,0,12));
        row(detail.column,"≡",R.string.cth_full_log,"",()->open(Screen.LOGS)).chevron();
        row(detail.column,"⇩",R.string.cth_save,"",this::saveAttemptReport);
    }
    private StartHistory.Entry currentAttempt() {
        if(screen==Screen.HISTORY){View focus=getCurrentFocus();for(Map.Entry<String,Row> row:historyRows.entrySet())if(row.getValue()==focus){attemptId=row.getKey();break;}}
        for(StartHistory.Entry e:startHistory)if(e.id.equals(attemptId))return e;
        return startHistory.isEmpty()?null:startHistory.get(0);
    }
    private String attemptTrigger(StartHistory.Entry e) {
        switch(e.trigger){case "boot":return getString(R.string.cth_trigger_boot);case "start_held":return getString(R.string.cth_trigger_start);case "start_menu":return getString(R.string.cth_trigger_menu);case "adb":return getString(R.string.cth_trigger_adb);default:return getString(R.string.cth_trigger_app);}
    }
    private String attemptSummary(StartHistory.Entry e) {
        if(e.failed())return getString(R.string.cth_stopped,e.failingStep,StartHistory.step(this,e.failingStep))+"\n"+StartHistory.cause(this,e)+hintLine(e)+"\n"+getString("android_running".equals(e.action)?R.string.cth_android_kept:R.string.cth_android);
        if("cancelled".equals(e.outcome))return getString(R.string.cth_cancelled);
        if(e.live())return getString(R.string.cth_running,StartHistory.clock(e.runtime()));
        if(e.interrupted())return getString(R.string.cth_incomplete);
        String end=getString("background_stop".equals(e.endedBy)?R.string.cth_background_stopped:"system_exit".equals(e.endedBy)?R.string.cth_system_exit:"power_off".equals(e.endedBy)?R.string.cth_power_off:"reboot".equals(e.endedBy)?R.string.cth_reboot:"diagnostic_guard".equals(e.endedBy)?R.string.cth_diagnostic:R.string.cth_back_android);
        return getString(R.string.cth_ran,StartHistory.clock(e.runtime()),end);
    }
    private String hintLine(StartHistory.Entry e){String hint=StartHistory.hint(this,e);return hint.isEmpty()?"":"\n"+hint;}
    private void updateHistory() {
        Map<String,StartHistory.Entry> wanted=new LinkedHashMap<>();for(StartHistory.Entry e:startHistory)wanted.put(e.id,e);
        Iterator<Map.Entry<String,Row>> iterator=historyRows.entrySet().iterator();
        while(iterator.hasNext()){Map.Entry<String,Row> row=iterator.next();if(!wanted.containsKey(row.getKey())){historyList.removeView(row.getValue());iterator.remove();}}
        int rowIndex=0;
        for(StartHistory.Entry e:startHistory){Row r=historyRows.get(e.id);
            if(r==null){final String id=e.id;r=new Row(e.failed()?"✕":e.interrupted()?"!":e.live()?"◐":"✓","","",()->{attemptId=id;open(Screen.HISTORY_DETAIL);updateAttemptDetails();});
                r.detail.setSingleLine(false);r.detail.setMaxLines(6);r.setMinimumHeight(dp(112));historyRows.put(e.id,r);historyList.addView(r,rowIndex,lp(-1,-2,0,0,0,6));}
            String when=java.text.DateFormat.getDateTimeInstance(java.text.DateFormat.SHORT,java.text.DateFormat.SHORT).format(new java.util.Date(e.started));
            r.title(getString(R.string.cth_when,when,e.name,attemptTrigger(e)));r.subtitle(attemptSummary(e));
            r.glyphView.setText(e.failed()?"✕":e.interrupted()?"!":e.live()?"◐":"✓");rowIndex++;}
        historyEmpty.setVisibility(startHistory.isEmpty()?View.VISIBLE:View.GONE);
        updateAttemptDetails();
    }
    private String attemptDetails(StartHistory.Entry e) {
        StringBuilder text=new StringBuilder(attemptSummary(e)).append("\n\n");
        List<org.json.JSONObject> steps=new ArrayList<>();for(int i=0;i<e.steps.length();i++){org.json.JSONObject step=e.steps.optJSONObject(i);if(step!=null)steps.add(step);}
        steps.sort(java.util.Comparator.comparingLong(v->v.optLong("start_ms")));
        for(org.json.JSONObject step:steps){long end=step.optLong("end_ms");
            text.append(StartHistory.clock(step.optLong("start_ms"))).append(end>0?" - "+StartHistory.clock(end):"").append("  ")
                .append(StartHistory.step(this,step.optInt("number"))).append("\n");}
        if(e.reconstructed)text.append("\n").append(getString(R.string.cth_reconstructed)).append("\n");
        if(e.notes!=null)for(int i=0;i<e.notes.length();i++)text.append("\n").append(StartHistory.note(this,e.notes.optString(i)));
        if(e.raw!=null&&e.raw.length()>0){text.append("\n\n").append(getString(R.string.cth_last_lines)).append("\n");for(int i=0;i<e.raw.length();i++)text.append(e.raw.optString(i)).append("\n");}
        return text.toString();
    }
    private void updateAttemptDetails() {StartHistory.Entry e=currentAttempt();setText(attemptHeading,e==null?getString(R.string.cth_title):e.name);setText(attemptTimeline,e==null?getString(R.string.cth_empty):attemptDetails(e));}
    private void saveAttemptReport() {
        StartHistory.Entry e=currentAttempt();if(e==null)return;
        exportLog=e.name+"\n"+attemptDetails(e)+"\n\n"+e.rawJson;
        Intent intent=new Intent(Intent.ACTION_CREATE_DOCUMENT).setType("text/plain").addCategory(Intent.CATEGORY_OPENABLE).putExtra(Intent.EXTRA_TITLE,"container-start-"+e.id+".txt");
        try{startActivityForResult(intent,SAVE_LOG);}catch(RuntimeException error){toast(R.string.ss_save_failed);}
    }

    private void buildLogs() {
        Page p=new Page(Screen.LOGS,false);
        TextView heading=text(getString(R.string.ss_logs),20,true);heading.setAccessibilityHeading(true);
        p.column.addView(heading,lp(-1,-2,0,0,0,3));
        logStatus=secondary("",12);p.column.addView(logStatus,lp(-1,-2,0,0,0,8));
        logScroll=new ScrollView(this);logScroll.setFillViewport(true);logScroll.setFocusable(true);logScroll.setFocusableInTouchMode(true);
        logScroll.setDescendantFocusability(ViewGroup.FOCUS_BLOCK_DESCENDANTS);
        logScroll.setBackgroundColor(getColor(R.color.subsystem_console_background));
        logScroll.setForeground(getDrawable(R.drawable.subsystem_console_focus));
        logScroll.setPadding(dp(12),dp(8),dp(12),dp(8));logScroll.setContentDescription(getString(R.string.subsystem_boot_log));
        p.column.addView(logScroll,new LinearLayout.LayoutParams(-1,0,1));
        logText=text("",12,false);logText.setTypeface(Typeface.MONOSPACE);logText.setTextColor(getColor(R.color.subsystem_console_text));
        logText.setLineSpacing(0,1.12f);logScroll.addView(logText,new ScrollView.LayoutParams(-1,-2));
        logScroll.setOnClickListener(v->copySaveLog());
        logScroll.setOnFocusChangeListener((v,focused)->{if(focused&&screen==Screen.LOGS)setLogHints(false);});
        logScroll.setOnTouchListener((v,event)->{if(event.getActionMasked()==MotionEvent.ACTION_DOWN)setFollowLog(false);return false;});
        logScroll.setOnScrollChangeListener((v,x,y,oldX,oldY)->{
            if(!followLog&&logText.getHeight()>0&&y>=logText.getHeight()-logScroll.getHeight()+logScroll.getPaddingTop()+logScroll.getPaddingBottom())setFollowLog(true);
        });
        p.column.addView(secondary(getString(R.string.ss_log_tail_note),11),lp(-1,-2,0,5,0,0));
        recoverRow=row(p.column,"↻",R.string.asl_recover,getString(R.string.subsystem_cleanup_failed),()->request("stop"));
        recoverRow.setOnFocusChangeListener((v,focused)->{
            recoverRow.updateRail();if(focused&&screen==Screen.LOGS)setLogHints(true);
        });
        recoverRow.setVisibility(View.GONE);p.focus=logScroll;
    }
    private void updateLogText() {
        if(latestLog.contentEquals(logText.getText()))return;
        setText(logText,latestLog);
        if(screen==Screen.LOGS&&followLog)logScroll.post(()->{if(screen==Screen.LOGS&&followLog)logScroll.fullScroll(View.FOCUS_DOWN);});
    }
    private void updateLogStatus() {setText(logStatus,getString(R.string.ss_log_status,getString(R.string.ss_log_source),getString(followLog?R.string.ss_log_following:R.string.ss_log_paused)));}
    private void setLogHints(boolean recovery) {hints.set("A",getString(recovery?R.string.asl_recover:R.string.ss_copy_save),"B",getString(R.string.andr36oid_hint_back));}
    private void setFollowLog(boolean follow) {followLog=follow;updateLogStatus();if(follow){updateLogText();logScroll.post(()->logScroll.fullScroll(View.FOCUS_DOWN));}}
    private void pageLog(boolean down) {
        setFollowLog(false);int amount=Math.max(dp(32),logScroll.getHeight()-dp(32));
        logScroll.scrollBy(0,down?amount:-amount);
        if(down&&logScroll.getScrollY()>=logText.getHeight()-logScroll.getHeight()+logScroll.getPaddingTop()+logScroll.getPaddingBottom())setFollowLog(true);
    }
    private void copySaveLog() {
        exportLog=logText.getText().toString();
        showDialog(new AlertDialog.Builder(this).setTitle(R.string.ss_logs)
            .setItems(new CharSequence[]{getString(R.string.ss_copy),getString(R.string.ss_save)},(dialog,which)->{
                if(which==0) {
                    ClipboardManager clipboard=(ClipboardManager)getSystemService(CLIPBOARD_SERVICE);
                    clipboard.setPrimaryClip(ClipData.newPlainText(getString(R.string.ss_logs),exportLog));toast(R.string.ss_copied);
                } else {
                    Intent intent=new Intent(Intent.ACTION_CREATE_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE).setType("text/plain")
                        .putExtra(Intent.EXTRA_TITLE,"darkosen-log-"+System.currentTimeMillis()+".txt");
                    try{startActivityForResult(intent,SAVE_LOG);}catch(RuntimeException e){toast(R.string.ss_save_failed);}
                }
            }).setNegativeButton(android.R.string.cancel,null));
    }
    @Override protected void onActivityResult(int requestCode,int resultCode,Intent data) {
        super.onActivityResult(requestCode,resultCode,data);
        if(requestCode!=SAVE_LOG||resultCode!=RESULT_OK||data==null||data.getData()==null)return;
        final android.net.Uri uri=data.getData();final String content=exportLog.isEmpty()?logText.getText().toString():exportLog;
        io.execute(()->{
            boolean saved=false;
            try(OutputStream output=getContentResolver().openOutputStream(uri,"wt")) {
                if(output!=null){output.write(content.getBytes(StandardCharsets.UTF_8));saved=true;}
            }catch(Exception ignored) { }
            final boolean success=saved;
            handler.post(()->{if(!isDestroyed())Toast.makeText(this,success?getString(R.string.ss_saved,uri.getLastPathSegment()):getString(R.string.ss_save_failed),Toast.LENGTH_LONG).show();});
        });
    }
    private void buildSettings() {
        Page p=new Page(Screen.SETTINGS,true);p.heading(R.string.ss_settings,R.string.ss_settings_note);
        toggle(p.column,R.string.ss_prestage_title,SubsystemBackend.PRESTAGE,false);
        toggle(p.column,R.string.asl_mute,"persist.andr36oid.subsystem.mute",false);
        toggle(p.column,R.string.asl_close_apps_for_freeze,"persist.andr36oid.subsystem.close_apps_for_freeze",true);
        // The launcher's "Play in dArkOS" and its "RetroArch (game system)" players need this switch, so it shows
        // always (2026-12-15: it was hidden with Daijishou gone, and the refusal pointed at a row nobody could see)
        toggle(p.column,R.string.asl_daijishou_cores,SubsystemBackend.DAIJISHOU_CORES,false);
        // The image no longer ships Daijishou: its tools row only matters if someone installed it
        if(daijishouInstalled()){
            toggle(p.column,R.string.asl_daijishou_tools,SubsystemBackend.DAIJISHOU_TOOLS,true);
        }
        toggle(p.column,R.string.asl_hotkeys,"persist.andr36oid.subsystem.hotkeys",true);
        // On: A confirms and B goes back, as in Android; off: B confirms, as dArkOSen ships (applied at the next start)
        toggle(p.column,R.string.asl_confirm_a,"persist.andr36oid.subsystem.confirm_a",true);
        choose(p.column,R.string.asl_retries,"persist.andr36oid.subsystem.retries",new String[]{"1","2","3","4","5"},"3");
        choose(p.column,R.string.asl_audio_rate,"persist.andr36oid.subsystem.rate",new String[]{"44100","48000"},"44100");
        choose(p.column,R.string.asl_audio_buffer,"persist.andr36oid.subsystem.buffer",new String[]{"2048","4096","8192"},"4096");
        row(p.column,"⇄",R.string.asl_sync,getString(R.string.ss_sync_note),()->open(Screen.SYNC)).chevron();
        row(p.column,"⚙",R.string.asl_advanced,getString(R.string.ss_advanced_note),()->open(Screen.ADVANCED)).chevron();
    }
    private boolean daijishouInstalled() {
        try{getPackageManager().getPackageInfo("com.magneticchen.daijishou",0);return true;}
        catch(PackageManager.NameNotFoundException e){return false;}
    }
    private void buildSync() {
        Page p=new Page(Screen.SYNC,true);p.heading(R.string.asl_sync,R.string.ss_sync_note);
        p.column.addView(secondary(getString(R.string.asl_sync_note),13),lp(-1,-2,0,0,0,10));
        toggle(p.column,R.string.asl_sync,"persist.andr36oid.subsystem_autosync",true);
        String[] fields={"favorite","playcount","lastplayed","desc","art","retroarch"};
        int[] labels={R.string.asl_sync_favorite,R.string.asl_sync_playcount,R.string.asl_sync_lastplayed,R.string.asl_sync_desc,R.string.asl_sync_art,R.string.asl_sync_ra};
        for(int i=0;i<fields.length;i++)toggle(p.column,labels[i],"persist.andr36oid.sync."+fields[i],i!=5);
    }
    private final class Setting {
        final Row row;final String key,defaultValue;final boolean toggle;
        Setting(Row row,String key,String defaultValue,boolean toggle) {this.row=row;this.key=key;this.defaultValue=defaultValue;this.toggle=toggle;}
        String value(){String value=get(key);return value.isEmpty()?defaultValue:value;}
        void update(){
            String value=value();boolean on="1".equals(value);
            String summary=toggle?getString(on?R.string.ss_on:R.string.ss_off):value;
            if(SubsystemBackend.PRESTAGE.equals(key))summary=getString(R.string.ss_prestage_summary)+"\n"+summary;
            row.subtitle(summary);
            if(toggle) {
                setText(row.glyphView,on?"●":"○");
                row.glyphView.setTextColor(color(on?android.R.attr.colorAccent:android.R.attr.textColorSecondary));
                row.detail.setTextColor(color(on?android.R.attr.colorAccent:android.R.attr.textColorSecondary));
            }
        }
    }
    private Row toggle(LinearLayout parent,int label,String key,boolean defaultOn) {
        Row row=row(parent,"○",label,"",()->{
            String current=get(key);boolean on=current.isEmpty()?defaultOn:"1".equals(current);
            put(key,on?"0":"1");
            if(SubsystemBackend.PRESTAGE.equals(key)) {
                PrestageJob.schedule(this);SubsystemBackend.requestPrestage(!on);
            }
            updateLauncher(this);updateSettings();
        });
        if(SubsystemBackend.PRESTAGE.equals(key)) {
            row.detail.setSingleLine(false);row.detail.setMaxLines(3);
            ViewGroup.LayoutParams params=row.getLayoutParams();params.height=dp(96);row.setLayoutParams(params);
        }
        settings.add(new Setting(row,key,defaultOn?"1":"0",true));
        return row;
    }
    private void choose(LinearLayout parent,int label,String key,String[] values,String defaultValue) {
        Row row=row(parent,"≋",label,"",()->{
            String current=get(key);if(current.isEmpty())current=defaultValue;
            int index=Arrays.asList(values).indexOf(current);
            showDialog(new AlertDialog.Builder(this).setTitle(label).setSingleChoiceItems(values,index,(dialog,which)->{
                try{put(key,values[which]);updateSettings();}catch(RuntimeException e){toast(R.string.subsystem_setting_failed);}dialog.dismiss();
            }).setNegativeButton(android.R.string.cancel,null));
        });
        settings.add(new Setting(row,key,defaultValue,false));
    }
    private void updateSettings() {for(Setting setting:settings)setting.update();}
    private void buildImages() {
        Page p=new Page(Screen.IMAGES,true);p.heading(R.string.ct_containers,R.string.ct_containers_note);
        bootChoiceRow=row(p.column,"⏻",R.string.ct_boot_choice,"",this::chooseBootContainer);
        bootOpenRow=row(p.column,"▶",R.string.ct_open,"",this::chooseBootTarget);
        bootMenuRow=row(p.column,"☷",R.string.ct_boot_menu,"",()->{if(!isBusy()){put("persist.andr36oid.subsystem.boot_menu","1".equals(get("persist.andr36oid.subsystem.boot_menu"))?"0":"1");updateBootChoice();}});
        imagesEmpty=secondary(getString(R.string.asl_empty),14);p.column.addView(imagesEmpty,lp(-1,-2,0,0,0,12));
        imageList=column();p.column.addView(imageList,new LinearLayout.LayoutParams(-1,-2));
        row(p.column,"＋",R.string.ct_add,"",this::openAdd).chevron();
        row(p.column,"↻",R.string.ct_look_again,"",this::retryScan);
    }
    private final java.util.Set<String> removing=new java.util.HashSet<>();
    private java.util.Set<String> imageIds(){java.util.Set<String> ids=new java.util.HashSet<>();for(Image image:images)ids.add(image.id);return ids;}
    /** After a removal: back to the list the container page came from (not a new history entry for the removed page). */
    private long removedAt;
    private void removedContainer(String id){removing.add(id);removedAt=SystemClock.uptimeMillis();if(!history.isEmpty()&&history.peek()==Screen.IMAGES)history.pop();switchScreen(Screen.IMAGES);updateImages();}
    /** Reconcile catalog membership only; existing image rows and their focus survive polls. */
    private void updateImages() {
        updateBootChoice();
        Map<String,Image> current=new LinkedHashMap<>();for(Image image:images)if(!removing.contains(image.id))current.put(image.id,image);
        // A removed container leaves the list at once; the next scan that no longer reports it ends the wait.
        removing.retainAll(imageIds());if(SystemClock.uptimeMillis()-removedAt>60000)removing.clear();/* a removal the broker refused shows again */
        Iterator<Map.Entry<String,Row>> iterator=imageRows.entrySet().iterator();
        boolean lostFocus=false;
        while(iterator.hasNext()) {
            Map.Entry<String,Row> entry=iterator.next();
            if(!current.containsKey(entry.getKey())) {lostFocus|=entry.getValue().hasFocus();imageList.removeView(entry.getValue());iterator.remove();}
        }
        Image active=selected();int index=0;
        for(Image image:current.values()) {
            Row row=imageRows.get(image.id);
            if(row==null) {
                final String id=image.id;
                row=new Row("▣",image.name,"",()->{containerId=id;updateContainer();open(Screen.CONTAINER);checkSources();});
                imageRows.put(id,row);imageList.addView(row,index,lp(-1,dp(52),0,0,0,4));
            }
            ContainerCatalog.Entry entry=image.container;
            row.title(image.name);
            boolean selected=entry.isDefault||active!=null&&active.id.equals(image.id);row.setSelected(selected);
            row.glyphView.setText(selected?"★":"background".equals(entry.kind)?"◐":"▣");
            String kind=getString("background".equals(entry.kind)?R.string.ct_background:R.string.ct_fullscreen);
            String place=getString("partition".equals(entry.place)?R.string.ct_partition:"games".equals(entry.place)?R.string.ct_games_card:R.string.ct_internal);
            row.subtitle(!entry.usable?getString(R.string.ct_unusable):("other".equals(entry.system)?getString(R.string.ct_other_system)+" - ":"")+kind+" - "+place+" - "+size(entry.systemBytes()));
            row.tag("orphaned".equals(image.background.state)?getString(R.string.bg_needs_stop):image.running()?getString(R.string.ct_running):selected?getString(R.string.ct_default):"updating".equals(entry.state)?getString(R.string.ct_updating):"");
            row.setEnabled(!isBusy());index++;
            // the system an install just added takes the focus once its row is there
            if(focusAdded!=null&&focusAdded.system.equals(entry.system)&&screen==Screen.IMAGES&&row.isEnabled()){focusAdded=null;final Row added=row;handler.post(()->{if(added.isShown())added.requestFocus();});}
        }
        // Copied-but-unextracted release archives sit below any images in the same
        // picker; selecting one extracts it into darkosen.img (confirm first).
        Map<String,SubsystemBackend.Archive> currentArchives=new LinkedHashMap<>();
        for(SubsystemBackend.Archive archive:archives)currentArchives.put(archive.name,archive);
        Iterator<Map.Entry<String,Row>> archiveIterator=archiveRows.entrySet().iterator();
        while(archiveIterator.hasNext()) {
            Map.Entry<String,Row> entry=archiveIterator.next();
            if(!currentArchives.containsKey(entry.getKey())) {lostFocus|=entry.getValue().hasFocus();imageList.removeView(entry.getValue());archiveIterator.remove();}
        }
        for(SubsystemBackend.Archive archive:currentArchives.values()) {
            Row row=archiveRows.get(archive.name);
            if(row==null) {
                final SubsystemBackend.Archive pick=archive;
                row=new Row("⇩",archive.display,"",()->confirmExtract(pick));
                archiveRows.put(archive.name,row);imageList.addView(row,index,lp(-1,dp(52),0,0,0,4));
            }
            row.title(archive.display);row.subtitle(getString(R.string.ss_extract_summary,size(archive.size)));row.setEnabled(!isBusy());index++;
        }
        imagesEmpty.setVisibility(images.isEmpty()&&archives.isEmpty()?View.VISIBLE:View.GONE);
        if(lostFocus&&screen==Screen.IMAGES)focusFirst(pages.get(Screen.IMAGES).root);
    }
    private Image bootContainer() {
        String id=get(SubsystemBackend.BOOT_CONTAINER);
        if(id.isEmpty())return selected();
        for(Image image:images)if(image.id.equals(id))return image;
        return null;
    }
    private void updateBootChoice() {
        boolean enabled="subsystem".equals(get(SubsystemBackend.DEFAULT));
        String id=get(SubsystemBackend.BOOT_CONTAINER);Image image=bootContainer();
        bootChoiceRow.subtitle(!enabled?getString(R.string.ct_android):id.isEmpty()?getString(R.string.ct_boot_default):
                image==null?getString(R.string.ct_unavailable):image.name);
        bootChoiceRow.setEnabled(!isBusy());
        boolean menuOn="1".equals(get("persist.andr36oid.subsystem.boot_menu"));
        String menuText=getString(menuOn?R.string.ss_on:R.string.ss_off);
        if(menuOn && "skipped".equals(get("sys.andr36oid.subsystem.boot_menu_state"))) {
            String reason=get("sys.andr36oid.subsystem.boot_menu_detail");int message=R.string.ct_boot_menu_failed;
            if("apps_incomplete".equals(reason)||"setup_incomplete".equals(reason))message=R.string.ct_boot_menu_setup;
            else if("setup_certificate".equals(reason))message=R.string.ct_boot_menu_android_once;
            else if(reason.startsWith("parental_policy"))message=R.string.ct_boot_menu_parental;
            else if("previous_cleanup".equals(reason)||"storage_busy".equals(reason))message=R.string.ct_boot_menu_storage;
            menuText+=" - "+getString(message);
        }
        bootMenuRow.subtitle(menuText);bootMenuRow.setEnabled(!isBusy());
        bootOpenRow.setVisibility(enabled&&image!=null&&image.container.hasPortMaster?View.VISIBLE:View.GONE);
        bootOpenRow.subtitle(getString("PM".equals(SubsystemBackend.defaultTarget())?R.string.subsystem_target_pm:R.string.subsystem_target_es));
        bootOpenRow.setEnabled(!isBusy());
    }
    private void chooseBootContainer() {
        ArrayList<String> labels=new ArrayList<>(),ids=new ArrayList<>();
        labels.add(getString(R.string.ct_android));ids.add("android");
        Image current=selected();
        labels.add(getString(R.string.ct_boot_default)+(current==null?"":" - "+current.name));ids.add("");
        for(Image image:images)if(image.container.usable&&"fullscreen".equals(image.container.kind)){labels.add(image.name);ids.add(image.id);}
        String chosen="subsystem".equals(get(SubsystemBackend.DEFAULT))?get(SubsystemBackend.BOOT_CONTAINER):"android";
        TextView hint=secondary(getString(R.string.ct_boot_start_hint),14);
        hint.setPadding(dp(24),dp(12),dp(24),dp(8));
        showDialog(new AlertDialog.Builder(this).setTitle(R.string.ct_boot_choice)
            .setSingleChoiceItems(labels.toArray(new String[0]),ids.indexOf(chosen),(dialog,which)->{
                String id=ids.get(which);
                // Save the id first so enabling cannot launch an older pinned choice.
                boolean ok=SubsystemBackend.saveBootChoice(id);
                if(!ok)toast(R.string.subsystem_setting_failed);
                updateBootChoice();dialog.dismiss();
            }).setView(hint)
            .setNegativeButton(android.R.string.cancel,null));
    }
    private void chooseBootTarget() {
        String[] labels={getString(R.string.subsystem_target_es),getString(R.string.subsystem_target_pm)};
        showDialog(new AlertDialog.Builder(this).setTitle(R.string.ct_open).setSingleChoiceItems(labels,
            "PM".equals(SubsystemBackend.defaultTarget())?1:0,(dialog,which)->{
                if(!SubsystemBackend.set(SubsystemBackend.DEFAULT_TARGET,which==1?"PM":"ES"))toast(R.string.subsystem_setting_failed);
                updateBootChoice();dialog.dismiss();
            }).setNegativeButton(android.R.string.cancel,null));
    }
    private Image currentContainer() {
        for(Image image:images)if(image.id.equals(containerId))return image;
        return null;
    }
    private String containerSummary(ContainerCatalog.Entry entry) {
        if(!entry.usable)return getString(R.string.ct_unusable);
        String kind=getString("background".equals(entry.kind)?R.string.ct_background:R.string.ct_fullscreen);
        String place=getString("partition".equals(entry.place)?R.string.ct_partition:"games".equals(entry.place)?R.string.ct_games_card:R.string.ct_internal);
        return kind+" - "+place;
    }
    private void buildContainer() {
        Page p=new Page(Screen.CONTAINER,true);
        containerHeading=text("",22,true);containerHeading.setAccessibilityHeading(true);
        p.column.addView(containerHeading,lp(-1,-2,0,0,0,2));
        containerDescription=secondary("",12);p.column.addView(containerDescription,lp(-1,-2,0,0,0,8));
        containerStart=row(p.column,"▶",R.string.ct_start_now,"",()->{Image image=currentContainer();if(image!=null)startOnce(image);});
        containerDefault=row(p.column,"★",R.string.ct_make_default,"",()->{Image image=currentContainer();if(image!=null)select(image);});
        containerUpdate=row(p.column,"⟳",R.string.rel_update,"",()->{Image image=currentContainer();if(image!=null){openUpdate(image);if(releaseWanted())confirmRelease();else checkRelease();}});
        containerBoot=row(p.column,"⟳",R.string.bg_boot,"",()->{Image image=currentContainer();if(image!=null)backgroundAction("boot",image.background.fresh&&image.background.autostart||!image.background.fresh&&image.container.startAtBoot?"0":"1");});
        containerMemory=row(p.column,"▤",R.string.bg_memory,"",this::chooseBackgroundMemory);
        containerCpu=row(p.column,"▤",R.string.bg_cpu,"",this::chooseBackgroundCpu);
        containerShell=row(p.column,">_",R.string.bg_shell,"",this::backgroundShell);
        containerWeb=row(p.column,"◎",R.string.ct_openwrt_web,"",()->{Image image=currentContainer();if(image!=null&&!image.background.address.isEmpty())try{startActivity(new Intent(Intent.ACTION_VIEW,android.net.Uri.parse("http://"+image.background.address+"/")));}catch(android.content.ActivityNotFoundException error){toast(R.string.ct_no_browser);}});
        containerRename=row(p.column,"✎",R.string.ct_rename,"",this::renameContainer);
        containerRemove=row(p.column,"✕",R.string.bg_remove,"",()->toast(R.string.bg_hold_remove));
        containerRemove.setOnLongClickListener(view->{confirmBackgroundRemove();return true;});
        containerRetroArch=row(p.column,"⇄",R.string.ct_share_retroarch,"",this::toggleContainerRetroArch);
        containerRemoveFull=row(p.column,"✕",R.string.ct_remove,"",()->toast(R.string.ct_hold_remove));
        containerRemoveFull.setOnLongClickListener(view->{confirmFullScreenRemove();return true;});
    }
    private void updateContainer() {
        Image image=currentContainer();
        setText(containerHeading,image==null?getString(R.string.ct_containers):image.name);
        setText(containerDescription,image==null?getString(R.string.ct_unavailable):containerSummary(image.container));
        boolean background=image!=null&&"background".equals(image.container.kind);
        containerStart.title(getString(background&&image.running()?R.string.bg_stop:R.string.ct_start_now));
        containerStart.setVisibility(image!=null&&!image.container.usable?View.GONE:View.VISIBLE);
        containerStart.setEnabled(image!=null&&image.container.usable&&(background||!image.running())&&!isBusy()&&!backgroundPending);
        for(Row row:new Row[]{containerBoot,containerMemory,containerCpu,containerShell,containerRemove})row.setVisibility(background?View.VISIBLE:View.GONE);
        containerWeb.setVisibility(background&&"openwrt".equals(image.container.system)&&image.background.shellAvailable()&&!image.background.address.isEmpty()?View.VISIBLE:View.GONE);
        if(background)containerWeb.subtitle(image.background.address);
        if(background){
            boolean boot=image.background.fresh?image.background.autostart:image.container.startAtBoot;
            containerBoot.subtitle(getString(boot?R.string.bg_on:R.string.bg_off));containerBoot.setEnabled(!isBusy()&&!backgroundPending);
            containerMemory.subtitle(getString(R.string.bg_memory_value,image.background.fresh?image.background.memoryMb:image.container.memoryMb));containerMemory.setEnabled(!image.running()&&!isBusy()&&!backgroundPending);
            containerCpu.subtitle(getString(R.string.bg_cpu_value,image.background.fresh?image.background.cpuPercent:image.container.cpuPercent));containerCpu.setEnabled(!image.running()&&!isBusy()&&!backgroundPending);
            containerShell.setEnabled(image.background.shellAvailable()&&!isBusy());containerRemove.setEnabled(!image.running()&&!isBusy()&&!backgroundPending);
            if(image.background.fresh&&!image.background.error.isEmpty())containerDescription.append("\n"+image.background.error);
        }
        containerStart.subtitle(image!=null&&"background".equals(image.container.kind)&&!"1".equals(snapshot.value("android_online"))?getString(R.string.ct_network_hint):"");
        containerDefault.setVisibility(image==null||!image.container.usable||image.container.isDefault||"background".equals(image.container.kind)?View.GONE:View.VISIBLE);
        ReleaseSource updateSource=image==null?null:ReleaseSource.forSystem(image.container.system);
        ReleaseUpdate.Offer update=updateSource==null?null:sourceOffers.get(updateSource);
        boolean newer=image!=null&&update!=null&&ReleaseUpdate.newer(update,ReleaseUpdate.forSource(relInstalled,updateSource,image.container));
        containerUpdate.setVisibility(newer?View.VISIBLE:View.GONE);
        if(newer){containerUpdate.title(getString(R.string.ct_update_available,update.darkosen));containerUpdate.setEnabled(!isBusy()&&!image.container.running());}
        containerDefault.setEnabled(image!=null&&!isBusy());containerRename.setEnabled(image!=null&&!isBusy());
        containerRemoveFull.setVisibility(image!=null&&"fullscreen".equals(image.container.kind)?View.VISIBLE:View.GONE);
        containerRemoveFull.setEnabled(image!=null&&!image.container.running()&&!isBusy());
        // The share works on the ArkOS family's /home/ark/.config/retroarch; MustardOS and Debian keep RetroArch elsewhere or not at all.
        boolean arkHome=image!=null&&!"mustardos".equals(image.container.system)&&!"debian".equals(image.container.system);
        containerRetroArch.setVisibility(image!=null&&"fullscreen".equals(image.container.kind)&&arkHome?View.VISIBLE:View.GONE);
        containerRetroArch.subtitle(image!=null&&image.container.shareRetroArch?getString(R.string.ss_on):getString(R.string.ss_off));
        containerRetroArch.setEnabled(image!=null&&"stopped".equals(image.container.state)&&!isBusy());
    }
    private void toggleContainerRetroArch() {
        Image image=currentContainer();if(image==null||isBusy()||image.container.running())return;
        io.execute(()->{
            try{
                if(!image.container.shareRetroArch&&!SubsystemBackend.set("persist.andr36oid.sync.retroarch","1"))throw new java.io.IOException("sharing setting");
                String token=SubsystemBackend.containerRequest(this,image.id,"retroarch_sync",image.container.shareRetroArch?"0":"1");
                handler.post(()->{if(isDestroyed())return;try{put(P+"container_edit",token);request("select");}catch(RuntimeException error){toast(R.string.asl_failed);}});
            }catch(java.io.IOException|RuntimeException error){handler.post(()->toast(R.string.asl_failed));}
        });
    }
    private void startOnce(Image image) {
        if(isBusy()||!image.container.usable)return;
        if("background".equals(image.container.kind)){containerId=image.id;backgroundAction(image.running()?"bg_stop":"bg_start","");return;}
        if(image.running())return;
        showDialog(new AlertDialog.Builder(this).setTitle(image.name).setMessage(R.string.ss_handoff_warning)
            .setPositiveButton(R.string.ct_start_now,(d,w)->{onceContainer=image.id;launch("ES",false);})
            .setNegativeButton(android.R.string.cancel,null));
    }
    private void confirmFullScreenRemove() {
        Image image=currentContainer();if(image==null||isBusy()||image.container.running())return;
        if(image.container.isDefault&&images.size()>1){toast(R.string.ct_choose_default_first);return;}
        showDialog(new AlertDialog.Builder(this).setTitle(R.string.ct_remove).setMessage(getString(R.string.ct_remove_confirm,image.name))
            .setPositiveButton(android.R.string.ok,(dialog,which)->io.execute(()->{
                try{String token=SubsystemBackend.containerRequest(this,image.id,"remove","");handler.post(()->{put(P+"container_edit",token);request("select");removedContainer(image.id);});}
                catch(java.io.IOException|RuntimeException error){handler.post(()->toast(R.string.asl_failed));}
            })).setNegativeButton(android.R.string.cancel,null));
    }
    private void backgroundAction(String action,String value) {
        Image image=currentContainer();if(image==null||isBusy()||backgroundPending)return;
        backgroundPending=true;backgroundToken="";backgroundRequestedAt=SystemClock.elapsedRealtime();updateContainer();
        io.execute(()->{
            try{
                String token=SubsystemBackend.containerRequest(this,image.id,action,value);
                handler.post(()->{if(isDestroyed())return;try{backgroundToken=token;put(P+"container_edit",token);put(SubsystemBackend.REQUEST,"select");}catch(RuntimeException error){backgroundPending=false;toast(R.string.asl_failed);updateContainer();}});
            }catch(java.io.IOException|RuntimeException error){handler.post(()->{backgroundPending=false;toast(R.string.asl_failed);updateContainer();});}
        });
    }
    private void pollBackgroundRequest(){
        if(!backgroundPending)return;
        if(!backgroundToken.isEmpty()&&backgroundToken.equals(get(P+"bg_done_token"))){
            backgroundPending=false;if(!"0".equals(get(P+"bg_error")))toast(R.string.asl_failed);updateContainer();
        }else if(SystemClock.elapsedRealtime()-backgroundRequestedAt>120000){backgroundPending=false;toast(R.string.asl_failed);updateContainer();}
    }
    private void chooseBackgroundMemory(){
        Image image=currentContainer();if(image==null||image.running()||isBusy())return;
        int[] limits={64,128,256,384,512};String[] labels=new String[limits.length];for(int i=0;i<limits.length;i++)labels[i]=getString(R.string.bg_memory_value,limits[i]);
        int selected=2;for(int i=0;i<limits.length;i++)if(limits[i]==image.container.memoryMb)selected=i;
        showDialog(new AlertDialog.Builder(this).setTitle(R.string.bg_memory).setSingleChoiceItems(labels,selected,(dialog,which)->{dialog.dismiss();backgroundAction("memory_mb",Integer.toString(limits[which]));}).setNegativeButton(android.R.string.cancel,null));
    }
    private void chooseBackgroundCpu(){
        Image image=currentContainer();if(image==null||image.running()||isBusy())return;
        int[] limits={10,25,50,100,200};String[] labels=new String[limits.length];for(int i=0;i<limits.length;i++)labels[i]=getString(R.string.bg_cpu_value,limits[i]);
        int selected=2;for(int i=0;i<limits.length;i++)if(limits[i]==image.container.cpuPercent)selected=i;
        showDialog(new AlertDialog.Builder(this).setTitle(R.string.bg_cpu).setSingleChoiceItems(labels,selected,(dialog,which)->{dialog.dismiss();backgroundAction("cpu_percent",Integer.toString(limits[which]));}).setNegativeButton(android.R.string.cancel,null));
    }
    private void confirmBackgroundRemove(){
        Image image=currentContainer();if(image==null||image.running()||isBusy())return;
        showDialog(new AlertDialog.Builder(this).setTitle(R.string.bg_remove).setMessage(getString(R.string.bg_remove_confirm,image.name)).setPositiveButton(android.R.string.ok,(dialog,which)->{backgroundAction("bg_remove","");removedContainer(image.id);}).setNegativeButton(android.R.string.cancel,null));
    }
    private void backgroundShell(){
        Image image=currentContainer();if(image==null||!image.background.shellAvailable())return;
        String command=SubsystemBackend.backgroundShellCommand(image.id);
        showDialog(new AlertDialog.Builder(this).setTitle(R.string.bg_shell).setMessage(getString(R.string.bg_shell_command)+"\n\n"+command).setPositiveButton(R.string.bg_copy,(dialog,which)->{android.content.ClipboardManager clipboard=getSystemService(android.content.ClipboardManager.class);if(clipboard!=null)clipboard.setPrimaryClip(android.content.ClipData.newPlainText(getString(R.string.bg_shell),command));}).setNegativeButton(android.R.string.cancel,null));
    }
    private void renameContainer() {
        Image image=currentContainer();if(image==null||isBusy())return;
        EditText name=new EditText(this);name.setSingleLine(true);name.setText(image.name);name.selectAll();
        showDialog(new AlertDialog.Builder(this).setTitle(R.string.ct_rename).setView(name)
            .setPositiveButton(android.R.string.ok,(d,w)->{
                final String value;
                try{value=ContainerCatalog.encodeName(name.getText().toString());}
                catch(IllegalArgumentException error){toast(R.string.ct_invalid_name);return;}
                if("background".equals(image.container.kind)){backgroundAction("name_hex",value);return;}
                io.execute(()->{
                    try{
                        String token=SubsystemBackend.containerRequest(this,image.id,"name_hex",value);
                        handler.post(()->{if(isDestroyed())return;try{put(P+"container_edit",token);request("select");}catch(RuntimeException error){toast(R.string.asl_failed);}});
                    }catch(java.io.IOException|RuntimeException error){handler.post(()->toast(R.string.asl_failed));}
                });
            }).setNegativeButton(android.R.string.cancel,null));
    }
    private void confirmExtract(SubsystemBackend.Archive archive) {
        if(isBusy())return;
        showDialog(new AlertDialog.Builder(this).setTitle(archive.display)
            .setMessage(getString(R.string.ss_extract_confirm,size(archive.size)))
            .setPositiveButton(R.string.ss_extract,(dialog,which)->{
                put(P+"unp_source",archive.name);
                put(P+"unp_request_id",UUID.randomUUID().toString().replace("-","").substring(0,16));
                request("unpack");
            })
            .setNegativeButton(android.R.string.cancel,null));
    }

    private Image installedSystem(ReleaseSource source) {
        Image first=null;for(Image image:images)if(source.system.equals(image.container.system)){
            if(image.container.isDefault)return image;if(first==null)first=image;
        }return first;
    }
    private ReleaseUpdate.Installed releaseInstalled() {
        Image image=installedSystem(releaseSource);
        if(!releaseContainerId.isEmpty()){image=null;for(Image item:images)if(item.id.equals(releaseContainerId)&&item.container.system.equals(releaseSource.system)){image=item;break;}}
        return ReleaseUpdate.forSource(relInstalled,releaseSource,image==null?null:image.container);
    }
    private void openUpdate(Image image) {
        ReleaseSource source=image==null?ReleaseSource.DARKOS:ReleaseSource.forSystem(image.container.system);
        if(source==null){toast(R.string.ct_no_download_source);return;}
        releaseSource=source;releaseContainerId=image==null?"":image.id;relOffer=sourceOffers.get(source);relChecked=relOffer!=null;relCheckError="";
        updateRelease();open(Screen.UPDATE);
    }
    private void buildAdd() {
        Page p=new Page(Screen.ADD,true);p.heading(R.string.ct_add,R.string.ct_add_note);
        for(ReleaseSource source:ReleaseSource.values()){
            Row r=new Row(source==ReleaseSource.DARKOS?"●":"○",source==ReleaseSource.ARKOS?getString(R.string.ct_arkos_legacy_label):source==ReleaseSource.MUSTARDOS?getString(R.string.ct_mustardos_label):source.label,"",()->pickSource(source));
            sourceRows.put(source,r);p.column.addView(r,lp(-1,dp(64),0,0,0,4));
            if(source==ReleaseSource.DARKOS)p.focus=r;
        }
        row(p.column,"◐",R.string.ct_openwrt,getString(R.string.ct_openwrt_background)+" - "+OpenWrtDownload.VERSION+" - "+size(OpenWrtDownload.DOWNLOAD_BYTES),this::confirmOpenWrt);
        row(p.column,"▢",R.string.ct_from_file,"",()->{importSystem="other";chooseRootFile();}).chevron();
    }
    private void confirmOpenWrt() {
        if(isBusy()||relState.active)return;
        for(Image image:images)if("openwrt".equals(image.container.system)){containerId=image.id;open(Screen.CONTAINER);return;}
        if(!OpenWrtDownload.squashfsAvailable()){showDialog(new AlertDialog.Builder(this).setMessage(R.string.ct_openwrt_prepared).setPositiveButton(R.string.ct_from_file,(d,w)->{importSystem="openwrt";chooseRootFile();}).setNegativeButton(android.R.string.cancel,null));return;}
        showDialog(new AlertDialog.Builder(this).setTitle(R.string.ct_openwrt).setMessage(getString(R.string.ct_openwrt_confirm,size(OpenWrtDownload.DOWNLOAD_BYTES),size(OpenWrtDownload.REQUIRED)))
            .setPositiveButton(R.string.rel_install,(d,w)->io.execute(()->{String error=openwrt.start();handler.post(()->{if(!error.isEmpty())toast(releaseError(error));handler.removeCallbacks(poll);handler.post(poll);});})).setNegativeButton(android.R.string.cancel,null));
    }
    private void openAdd() {releaseSource=ReleaseSource.DARKOS;updateAdd();open(Screen.ADD);checkSources();}
    private String importSystem="other";
    private void chooseRootFile() {
        if(!"1".equals(get(P+"background_available"))&&!new File("/system/bin/andr36oid-container-init.sh").isFile()){toast(R.string.ct_background_unavailable);return;}
        pickerPath="";pickerForContainer=true;open(Screen.PICKER);loadPicker();
    }
    /**
     * A whole-card image (a partition table first, no file system at its start) is a game system such as
     * dArkOS4Clone, not a root filesystem: the background import refuses it every time (main tracker issue 31).
     */
    static boolean wholeCardImage(File file) {
        try(RandomAccessFile in=new RandomAccessFile(file,"r")){
            byte[] b=new byte[2048];in.readFully(b);
            boolean table=(b[510]&0xff)==0x55&&(b[511]&0xff)==0xaa;
            boolean erofs=(b[1024]&0xff)==0xe2&&(b[1025]&0xff)==0xe1&&(b[1026]&0xff)==0xf5&&(b[1027]&0xff)==0xe0;
            boolean ext4=(b[1024+0x38]&0xff)==0x53&&(b[1024+0x39]&0xff)==0xef;
            boolean squashfs=b[0]=='h'&&b[1]=='s'&&b[2]=='q'&&b[3]=='s';
            return table&&!erofs&&!ext4&&!squashfs;
        }catch(java.io.IOException|RuntimeException e){return false;}
    }
    private void confirmRootImport(File file) {
        if(!"other".equals(importSystem)){askRootImport(file);return;}
        io.execute(()->{
            boolean card=wholeCardImage(file);
            handler.post(()->{
                if(isDestroyed())return;
                if(card)showDialog(new AlertDialog.Builder(this).setTitle(file.getName()).setMessage(R.string.ct_import_card_image).setPositiveButton(android.R.string.ok,null));
                else askRootImport(file);
            });
        });
    }
    private void askRootImport(File file) {
        showDialog(new AlertDialog.Builder(this).setTitle(file.getName()).setMessage(R.string.ct_import_confirm)
            .setPositiveButton(R.string.ct_add,(dialog,which)->io.execute(()->{
                try{String token=SubsystemBackend.importContainer(this,file,importSystem,"openwrt".equals(importSystem)?OpenWrtDownload.VERSION:"","openwrt".equals(importSystem)?"OpenWrt "+OpenWrtDownload.VERSION:file.getName());handler.post(()->{backgroundPending=true;backgroundToken=token;backgroundRequestedAt=SystemClock.elapsedRealtime();put(P+"container_edit",token);put(SubsystemBackend.REQUEST,"select");updateContainer();});}
                catch(java.io.IOException|RuntimeException e){handler.post(()->toast(R.string.ct_import_failed));}
            })).setNegativeButton(android.R.string.cancel,null));
    }
    private void checkSources() {
        if(sourcesChecking)return;sourcesChecking=true;updateAdd();
        new Thread(()->{
            Map<ReleaseSource,ReleaseUpdate.Offer> offers=new EnumMap<>(ReleaseSource.class);
            Map<ReleaseSource,String> errors=new EnumMap<>(ReleaseSource.class);
            for(ReleaseSource source:ReleaseSource.values())try{ReleaseUpdate.Offer offer=release.check(source);if(offer!=null)offers.put(source,offer);else errors.put(source,"none");}
                catch(java.io.IOException|RuntimeException error){
                    // Say why in the log (a GitHub refusal reads "server answered 403"), and tell
                    // no connection apart from a server that refused or broke the answer.
                    String why=backend.online()?"server":"offline";
                    android.util.Log.w("SubsystemSetup","Release check for "+source.name()+" failed ("+why+")",error);
                    errors.put(source,why);}
            handler.post(()->{if(isDestroyed())return;sourceOffers.clear();sourceOffers.putAll(offers);sourceErrors.clear();sourceErrors.putAll(errors);sourcesChecking=false;updateAdd();});
        },"container-sources").start();
    }
    private void updateAdd() {
        for(ReleaseSource source:ReleaseSource.values()){
            Row r=sourceRows.get(source);if(r==null)continue;r.glyphView.setText(source==releaseSource?"●":"○");
            Image installed=installedSystem(source);ReleaseUpdate.Offer offer=sourceOffers.get(source);
            String note=source==ReleaseSource.DARKOS?getString(R.string.ct_recommended):source==ReleaseSource.DARKOSEN?getString(R.string.ct_last_free):"";
            if(installed!=null)note=(note.isEmpty()?"":note+" - ")+getString(R.string.ct_installed);
            if(offer!=null)note=(note.isEmpty()?"":note+" - ")+offer.darkosen+" - "+size(offer.downloadSize);
            else if(sourcesChecking)note=(note.isEmpty()?"":note+" - ")+getString(R.string.rel_checking);
            // Not disabled while the check runs: a disabled row loses the focus, and the page would jump to its end.
            r.subtitle(note);r.setEnabled(!isBusy());
        }
    }
    private void pickSource(ReleaseSource source) {
        if(sourcesChecking){toast(R.string.rel_checking);return;}
        releaseSource=source;Image existing=installedSystem(source);releaseContainerId=existing==null?"":existing.id;updateAdd();relOffer=sourceOffers.get(source);relChecked=relOffer!=null;
        if(relOffer==null){
            String why=sourceErrors.get(source);checkSources();
            toast("offline".equals(why)?R.string.rel_offline:"server".equals(why)?R.string.rel_server:"none".equals(why)?R.string.rel_nothing:R.string.ct_source_unavailable);
            return;}
        if(!ReleaseUpdate.newer(relOffer,releaseInstalled())){toast(R.string.ct_already_current);return;}
        confirmRelease();
    }

    private void buildUpdate() {
        Page p=new Page(Screen.UPDATE,true);p.heading(R.string.ct_download_title,R.string.ct_download_note);
        relInstalledText=text("",15,true);p.column.addView(relInstalledText,lp(-1,-2,0,4,0,2));
        relStoredText=secondary("",13);p.column.addView(relStoredText,lp(-1,-2,0,0,0,12));
        relCheckRow=row(p.column,"↻",R.string.rel_check,"",this::checkRelease);
        relInstallRow=row(p.column,"⇩",R.string.rel_install,"",this::confirmRelease);
        p.column.addView(secondary(getString(R.string.ct_release_keep),12),lp(-1,-2,0,8,0,0));
    }
    private void buildUpdating() {
        Page p=new Page(Screen.UPDATING,false);
        LinearLayout center=column();center.setGravity(Gravity.CENTER_VERTICAL);
        p.column.addView(center,new LinearLayout.LayoutParams(-1,0,1));
        relTitle=text("",22,true);relTitle.setAccessibilityHeading(true);center.addView(relTitle,lp(-1,-2,0,0,0,12));
        for(int i=0;i<4;i++){relSteps[i]=text("",15,false);center.addView(relSteps[i],lp(-1,-2,8,2,0,2));}
        relBar=new ProgressBar(this,null,android.R.attr.progressBarStyleHorizontal);relBar.setMax(1000);
        relBar.setProgressTintList(accent());relBar.setIndeterminateTintList(accent());
        center.addView(relBar,lp(-1,dp(12),8,14,8,6));
        relDetail=secondary("",13);relDetail.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);center.addView(relDetail,lp(-1,-2,8,0,0,10));
        center.addView(secondary(getString(R.string.ct_network_hint),12),lp(-1,-2,8,0,8,10));
        relMessage=text("",14,false);relMessage.setVisibility(View.GONE);center.addView(relMessage,lp(-1,-2,8,0,8,10));
        relNote=secondary(getString(R.string.rel_stay_on),12);center.addView(relNote,lp(-1,-2,8,0,8,0));
        relDoneRow=row(p.column,"✓",R.string.rel_done,"",this::finishRelease);
        relLogRow=row(p.column,"≡",R.string.ss_view_log,"",()->open(Screen.LOGS)).chevron();
        relCancel=button(R.string.rel_cancel,this::confirmCancelRelease,false);p.column.addView(relCancel,lp(-1,dp(48),0,0,0,0));
    }
    private String releaseName(String darkosen,long revision) {
        // 11112026 reads as a date: show it as one, with the revision only when it matters.
        String date=darkosen.matches("[0-9]{8}")?darkosen.substring(4)+"-"+darkosen.substring(0,2)+"-"+darkosen.substring(2,4):darkosen;
        return revision>1?getString(R.string.rel_name_revision,date,revision):date;
    }
    private int releaseError(String code) {
        return releaseError(code,false);
    }
    private int releaseError(String code, boolean hadPrevious) {
        switch(code) {
            case "battery":return R.string.rel_e_battery;
            case "download":case "download_invalid":case "unpack_failed":return R.string.rel_e_download;
            case "no_space":case "file_limit":return R.string.rel_e_space;
            case "card_unavailable":return R.string.rel_e_card;
            case "incompatible_build":case "tool_missing":return R.string.rel_e_system;
            case "busy":case "recovery_pending":return R.string.ct_release_busy;
            case "interrupted":return hadPrevious?R.string.rel_e_stopped:R.string.rel_e_first_stopped;
            case "power_hold":return R.string.rel_e_power;
            case "output_exists":return R.string.rel_e_exists;
            case "setup_failed":return hadPrevious?R.string.rel_e_setup:R.string.rel_e_first_setup;
            case "partition_invalid":return R.string.ct_release_slot;
            default:return R.string.rel_e_other;
        }
    }
    private void checkRelease() {
        if(relChecking||relState.active)return;
        relChecking=true;relCheckError="";updateRelease();
        final ReleaseSource requestedSource=releaseSource;
        // Not the polling thread: a slow network must not freeze the rest of the page.
        new Thread(()->{
            ReleaseUpdate.Offer found=null;String error="";
            try{found=release.check(requestedSource);if(found==null)error="none";}
            catch(java.io.IOException|RuntimeException e){error=snapshotOnline()?"server":"offline";}
            final ReleaseUpdate.Offer offer=found;final String problem=error;
            handler.post(()->{if(isDestroyed())return;relChecking=false;if(releaseSource!=requestedSource){updateRelease();return;}relChecked=true;relOffer=offer;relCheckError=problem;updateRelease();
                if(offer!=null&&relInstallRow.isShown()&&screen==Screen.UPDATE)relInstallRow.requestFocus();});
        },"release-check").start();
    }
    private boolean snapshotOnline() {
        android.net.ConnectivityManager cm=getSystemService(android.net.ConnectivityManager.class);
        android.net.NetworkCapabilities caps=cm==null?null:cm.getNetworkCapabilities(cm.getActiveNetwork());
        return caps!=null&&caps.hasCapability(android.net.NetworkCapabilities.NET_CAPABILITY_VALIDATED);
    }
    private boolean releaseWanted() {return relOffer!=null&&ReleaseUpdate.newer(relOffer,releaseInstalled());}
    private void confirmRelease() {
        if(relOffer==null||isBusy()||relState.active)return;
        final ReleaseUpdate.Offer offer=relOffer;
        final ReleaseUpdate.Installed target=releaseInstalled();
        String where=getString(ReleaseUpdate.usePartition(offer,target)?R.string.ct_release_to_partition:R.string.ct_release_to_card,ReleaseSource.label(offer.distribution));
        AlertDialog.Builder dialog=new AlertDialog.Builder(this).setTitle(getString(R.string.ct_release_confirm,ReleaseSource.label(offer.distribution),releaseName(offer.darkosen,offer.revision)));
        String sizes=getString(R.string.rel_confirm,size(offer.downloadSize),size(ReleaseUpdate.required(offer)),where);
        if(ReleaseUpdate.canReplace(offer,target)){
            String old=ReleaseSource.label(target.partitionDistribution);
            dialog.setMessage(sizes+"\n\n"+getString(R.string.ct_release_replace_hint,old))
                .setPositiveButton(R.string.ct_release_keep_both,(d,which)->startRelease(offer,target,false))
                .setNeutralButton(getString(R.string.ct_release_replace,old),(d,which)->confirmReplace(offer,target,old));
        }else dialog.setMessage(sizes).setPositiveButton(R.string.rel_install,(d,which)->startRelease(offer,target,false));
        showDialog(dialog.setNegativeButton(android.R.string.cancel,null));
    }
    private void confirmReplace(ReleaseUpdate.Offer offer,ReleaseUpdate.Installed target,String old) {
        String fresh=ReleaseSource.label(offer.distribution);
        showDialog(new AlertDialog.Builder(this).setTitle(getString(R.string.ct_release_replace_title,old,fresh))
            .setMessage(getString(R.string.ct_release_replace_text,old,fresh))
            .setPositiveButton(getString(R.string.ct_release_replace,old),(d,which)->startRelease(offer,target,true))
            .setNegativeButton(android.R.string.cancel,null),true);
    }
    private void startRelease(ReleaseUpdate.Offer offer,ReleaseUpdate.Installed target,boolean replace) {
        io.execute(()->{
            String problem=release.start(offer,target,replace);
            handler.post(()->{if(isDestroyed())return;
                if(!problem.isEmpty()){showDialog(new AlertDialog.Builder(this).setMessage(releaseError(problem)).setPositiveButton(android.R.string.ok,null));return;}
                handler.removeCallbacks(poll);handler.post(poll);});
        });
    }
    private void confirmCancelRelease() {
        if(!relState.active||relState.finished||!relState.cancellable)return;
        showDialog(new AlertDialog.Builder(this).setMessage(R.string.rel_cancel_confirm)
            .setPositiveButton(R.string.rel_cancel,(dialog,which)->io.execute(()->{if(openwrt.active())openwrt.cancel();else release.cancel();handler.post(()->{handler.removeCallbacks(poll);handler.post(poll);});}))
            .setNegativeButton(R.string.rel_continue,null),true);
    }
    private void finishRelease() {
        relEndedOk=relState.finished&&relState.success;
        io.execute(()->{if(openwrt.active())openwrt.acknowledge();else release.acknowledge();handler.post(()->{if(isDestroyed())return;relChecked=false;relOffer=null;handler.removeCallbacks(poll);handler.post(poll);requestScan();});});
    }
    private void updateRelease() {
        ReleaseUpdate.Installed have=releaseInstalled();
        String installed=!have.present()?getString(R.string.ct_release_none,ReleaseSource.label(have.distribution)):have.release()?getString(R.string.rel_installed,releaseName(have.darkosen,have.revision)):getString(R.string.ct_release_own);
        setText(relInstalledText,installed);
        setText(relStoredText,!have.present()?getString(have.partition?R.string.rel_has_partition:R.string.rel_no_partition)
                :getString("partition".equals(have.transport)?R.string.rel_on_partition:R.string.rel_on_card));
        relHomeRow.subtitle(installed);
        relSetupRow.setVisibility(snapshot.available()?View.GONE:View.VISIBLE);
        boolean wanted=releaseWanted();
        relCheckRow.subtitle(relChecking?getString(R.string.rel_checking):!relCheckError.isEmpty()?getString("offline".equals(relCheckError)?R.string.rel_offline:"none".equals(relCheckError)?R.string.rel_nothing:R.string.rel_server)
                :!relChecked?"":wanted?getString(R.string.rel_available,releaseName(relOffer.darkosen,relOffer.revision),size(relOffer.downloadSize))
                :getString(have.release()?R.string.rel_newest:R.string.rel_own_kept));
        relCheckRow.setEnabled(!isBusy());relCheckRow.setAlpha(relChecking||isBusy()?0.45f:1f);/* stays focusable while checking; checkRelease ignores a second press */
        showControl(relInstallRow,wanted&&!relChecking,relCheckRow);
        if(wanted){relInstallRow.title(have.present()?R.string.rel_update:R.string.rel_install);
            relInstallRow.subtitle(getString(ReleaseUpdate.needsNewerSystem(relOffer)?R.string.rel_e_system:R.string.rel_install_note));
            relInstallRow.setEnabled(!isBusy()&&!ReleaseUpdate.needsNewerSystem(relOffer));}
        ReleaseUpdate.State st=relState;
        getWindow().setFlags(st.active&&!st.finished?android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON:0,android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        if(!st.active)return;
        String name=ReleaseSource.label(st.distribution)+" "+releaseName(st.version,1);
        setText(relTitle,st.finished?getString(st.success?R.string.ct_release_result_ok:R.string.ct_release_result_failed,name):getString(R.string.ct_release_working,name));
        int[] labels={R.string.rel_step_download,R.string.rel_step_check,R.string.rel_step_write,R.string.rel_step_finish};
        for(int i=0;i<4;i++) {
            boolean past=i<st.step||(st.finished&&st.success),now=i==st.step&&!st.finished,bad=i==st.step&&st.finished&&!st.success;
            setText(relSteps[i],(past?"✓  ":now?"●  ":bad?"✕  ":"○  ")+getString(labels[i]));
            relSteps[i].setTextColor(color(now||bad?android.R.attr.textColorPrimary:android.R.attr.textColorSecondary));
            relSteps[i].setTypeface(Typeface.create(now?"sans-serif-medium":"sans-serif",Typeface.NORMAL));
        }
        boolean counted=st.total>0&&!st.finished;
        relBar.setVisibility(st.finished?View.GONE:View.VISIBLE);relBar.setIndeterminate(!counted);
        if(counted)relBar.setProgress((int)Math.min(1000,st.done*1000/st.total));
        setText(relDetail,counted?getString(R.string.rel_bytes,size(Math.min(st.done,st.total)),size(st.total)):"");
        relDetail.setVisibility(st.finished?View.GONE:View.VISIBLE);
        relMessage.setVisibility(st.finished?View.VISIBLE:View.GONE);
        if(st.finished)setText(relMessage,getString(!st.success?releaseError(st.error,st.hadPrevious):"openwrt".equals(st.distribution)?R.string.ct_openwrt_ready:st.storedAsFile?R.string.ct_release_ok_card:R.string.rel_ok));
        relNote.setVisibility(st.finished?View.GONE:View.VISIBLE);
        setText(relNote,getString(st.step>=ReleaseUpdate.WRITING?R.string.rel_no_power_off:R.string.rel_stay_on));
        // Done shows before Stop goes, so a focused Stop hands its focus to a row that is there.
        if(st.finished){showControl(relDoneRow,true,relCancel);showControl(relCancel,false,relDoneRow);}
        else{showControl(relCancel,st.cancellable,relDoneRow);showControl(relDoneRow,false,relCancel);}
        showControl(relLogRow,st.finished&&!st.success,relDoneRow);
    }
    private void buildOptimize() {
        Page p=new Page(Screen.OPTIMIZE,true);p.heading(R.string.ss_optimize,R.string.ss_optimize_note);
        p.column.addView(secondary(getString(R.string.asl_optimize_body),13),lp(-1,-2,0,0,0,10));
        optimizeResult=text("",16,true);optimizeResult.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        p.column.addView(optimizeResult,lp(-1,-2,0,0,0,12));
        optimizeInfo=secondary("",12);p.column.addView(optimizeInfo,lp(-1,-2,0,0,0,12));
        keepRow=row(p.column,"○",R.string.asl_keep_original,"",()->{keepOriginal=!keepOriginal;keepRow.setSelected(keepOriginal);keepRow.subtitle(getString(keepOriginal?R.string.ss_on:R.string.ss_off));});
        optimizeAction=row(p.column,"↗",R.string.ss_optimize,getString(R.string.subsystem_optimize_time),()->{
            Image image=selected();if(image==null||alreadyOptimized())return;
            put(P+"opt_source",image.id);put(P+"opt_keep",keepOriginal?"1":"0");
            put(P+"opt_request_id",UUID.randomUUID().toString().replace("-","").substring(0,16));request("optimize");
        });
        row(p.column,"≡",R.string.ss_view_log,getString(R.string.ss_logs_note),()->open(Screen.LOGS)).chevron();
    }
    private boolean alreadyOptimized() {
        Image image=selected();
        return "ready_erofs".equals(snapshot.value("resolve_state"))||(image!=null&&image.optimized>0);
    }
    private static int unpackStep(String phase) {
        switch(phase) {
            case "preparing":return 1;
            case "extracting":return 2;
            case "verifying":return 3;
            case "publishing":return 4;
            default:return 0;
        }
    }
    private boolean optimizeFailed() {return "failed".equals(snapshot.value("opt_state"))||!snapshot.value("opt_error").isEmpty();}
    private String optimizeFailure() {
        String error=snapshot.value("opt_error");
        int message;
        switch(error) {
            case "io_error":message=R.string.ss_opt_error_io;break;
            case "no_space":case "data_space":case "file_limit":message=R.string.ss_opt_error_space;break;
            case "no_card":case "no_image":case "selected_missing":message=R.string.ss_opt_error_missing;break;
            case "invalid_image":case "source_changed":message=R.string.ss_opt_error_source;break;
            case "interrupted":message=R.string.ss_opt_error_interrupted;break;
            case "verify_failed":message=R.string.ss_opt_error_verify;break;
            case "mkfs_failed":case "tool_missing":message=R.string.ss_opt_error_tool;break;
            case "output_exists":message=R.string.ss_opt_error_output;break;
            case "power_hold":message=R.string.ss_opt_error_power;break;
            case "source_remove_failed":message=R.string.ss_opt_error_remove;break;
            case "name_too_long":message=R.string.ss_opt_error_name;break;
            case "already_optimized":message=R.string.ss_already_optimized;break;
            case "invalid_archive":case "no_image_inside":message=R.string.ss_extract_error_archive;break;
            case "incomplete_archive":message=R.string.ss_extract_error_incomplete;break;
            case "extract_failed":message=R.string.ss_extract_error_failed;break;
            default:message=R.string.ss_opt_error_unknown;
        }
        return getString(R.string.ss_opt_failed,getString(message),error.isEmpty()?"unknown":error);
    }
    // Advanced: another rootfs image, headless mode, native init. Same rows as every
    // other page; the choices apply to launches started from this page only.
    private String advancedRootfs="",pickerPath="";
    private boolean advancedHandoff=true,pickerForContainer;
    private int pickerGeneration;
    private List<File> pickerRoots=new ArrayList<>();
    private Row advancedImage,advancedDisplay,advancedHold;
    private TextView advancedNote,pickerWhere,pickerMessage;
    private LinearLayout pickerList;
    private static final String EXIT_HOLD="persist.andr36oid.subsystem.exit_hold_ms";
    private static final String[] EXIT_HOLD_VALUES={"1200","2000","3000","4000","5000","6000"};
    private static final int[] EXIT_HOLD_LABELS={R.string.subsystem_exit_hold_default,R.string.subsystem_exit_hold_two,R.string.subsystem_exit_hold_three,
            R.string.subsystem_exit_hold_four,R.string.subsystem_exit_hold_five,R.string.subsystem_exit_hold_six};
    /** Games storage owns its draft until a confirmed save or discard. */
    private Storage storage;
    private final class Storage {
        final MountSettings api=new MountSettings(getApplicationContext());
        final MountDraft draft=new MountDraft(getResources());
        final Page editor=new Page(Screen.STORAGE,true),picker=new Page(Screen.FOLDERS,true);
        final LinearLayout rows=column(),folders=column();
        final TextView problems=secondary("",13),previous=secondary("",13),where=secondary("",13);
        final Row entry;
        int generation,editing;
        String target,card,label,path;
        boolean writing,needsRead,retained;
        final List<Runnable> views=new ArrayList<>();

        Storage(LinearLayout advanced) {
            entry=row(advanced,"⛁",R.string.games_storage,draft.summary(),()->open(Screen.STORAGE)).chevron();
            editor.heading(R.string.games_storage,R.string.games_storage_note);
            editor.column.addView(rows,lp(-1,-2,0,0,0,0));
            editor.column.addView(problems,lp(-1,-2,0,6,0,0));
            editor.column.addView(previous,lp(-1,-2,0,6,0,0));
            picker.heading(R.string.games_folder,0);
            where.setTextColor(color(android.R.attr.colorAccent));
            picker.column.addView(where,lp(-1,-2,0,0,0,8));
            picker.column.addView(folders,lp(-1,-2,0,0,0,0));
        }

        // Navigation, edits and retries invalidate outstanding previews and directory listings.
        void request(java.util.function.Supplier<JSONObject> work,java.util.function.Consumer<JSONObject> done) {
            final int token=++generation;
            io.execute(()->{
                JSONObject result=work.get();
                handler.post(()->{if(!isDestroyed()&&generation==token)done.accept(result);});
            });
        }
        void entered(Screen next,Screen from) {
            if(next==Screen.ADVANCED) {
                request(api::readMounts,r->{
                    if(draft.read(r,retained))entry.subtitle(draft.summary());
                    else entry.subtitle("invalid".equals(r.optString("status"))?getString(R.string.games_attention):draft.error(r));
                });
            } else if(next==Screen.STORAGE&&from!=Screen.FOLDERS) {
                read(retained,"");
            }
        }
        void notice(String text) {
            Toast.makeText(SubsystemSetupActivity.this,text,Toast.LENGTH_LONG).show();
        }
        void read(boolean keep,String cause) {
            needsRead=true;
            rows.removeAllViews();
            setText(problems,getString(R.string.subsystem_checking));
            setText(previous,"");
            request(api::readMounts,r->{
                if(!draft.read(r,keep)) {
                    String error=draft.error(r);
                    entry.subtitle("invalid".equals(r.optString("status"))?getString(R.string.games_attention):error);
                    setText(problems,error);
                    add(rows,"↻",getString(R.string.games_try_again),"",()->read(keep,cause)).requestFocus();
                    return;
                }
                needsRead=false;
                entry.subtitle(draft.summary());
                render();
                if("io".equals(cause)) {
                    showDialog(new AlertDialog.Builder(SubsystemSetupActivity.this)
                            .setTitle(draft.dirty()?R.string.games_still_unsaved:R.string.games_saved)
                            .setMessage(getString(R.string.games_now_saved,draft.savedList())).setPositiveButton(android.R.string.ok,null));
                } else if("stale".equals(cause))notice(getString(MountDraft.CHANGED));
                if(draft.dirty())preview(false);
            });
        }
        Row add(LinearLayout parent,String icon,String title,String detail,Runnable action) {
            Row row=new Row(icon,title,detail,action);
            if(detail.isEmpty())row.detail.setVisibility(View.GONE);
            parent.addView(row,lp(-1,dp(52),0,0,0,4));
            return row;
        }
        void view(String target,int index) {
            Row row=add(rows,"⛁",draft.title(target),draft.subtitle(index,target),
                    ()->actions(target,index)).chevron();
            views.add(()->row.subtitle(draft.subtitle(index,target)));
        }
        void render() {
            retained=draft.dirty();
            rows.removeAllViews();
            views.clear();
            if(retained)add(rows,"✓",getString(R.string.games_save),"",()->save(false));
            int first=draft.index(MountDraft.PRIMARY),second=draft.index(MountDraft.SECONDARY);
            view(MountDraft.PRIMARY,first);
            view(MountDraft.SECONDARY,second);
            for(int i=0;i<draft.size();i++)if(i!=first&&i!=second)view(draft.target(i),i);
            add(rows,"+",getString(R.string.games_add_folder),"",()->choose(null,-1)).chevron();
            if(draft.size()>0)add(rows,"↻",getString(R.string.games_back_automatic),"",()->showDialog(
                    new AlertDialog.Builder(SubsystemSetupActivity.this).setTitle(R.string.games_remove_all)
                    .setNegativeButton(android.R.string.cancel,null)
                    .setPositiveButton(R.string.games_remove,(d,w)->{
                        draft.clear();
                        render();
                        save(false);
                    }),true));
            setText(problems,draft.issues());
            setText(previous,draft.lastStart());
            editor.focus=rows.getChildAt(0);
            editor.focus.requestFocus();
        }
        void changed() {
            render();
            preview(true);
        }
        void preview(boolean canRecover) {
            String revision=draft.revision;
            JSONArray list=draft.snapshot();
            setText(problems,getString(R.string.subsystem_checking));
            request(()->api.previewMounts(revision,list),r->{
                // Only one recovery attempt per edit, even if the broker stays unavailable.
                if(canRecover&&MountDraft.reread(r)) {read(true,r.optString("status"));return;}
                validate(r);
            });
        }
        boolean validate(JSONObject r) {
            String status=r.optString("status");
            if("ok".equals(status)||"invalid".equals(status)&&r.optJSONArray("rules")!=null) {
                draft.preview(r);
                // Keep focus on the row the player moved to while waiting.
                for(Runnable update:views)update.run();
                setText(problems,draft.issues());
                setText(previous,draft.lastStart());
                return true;
            }
            String error=draft.error(r);
            setText(problems,error);
            notice(error);
            return false;
        }
        void save(boolean leave) {
            if(writing||needsRead)return;
            writing=true;
            String revision=draft.revision;
            JSONArray list=draft.snapshot();
            rows.setVisibility(View.GONE);
            setText(problems,getString(R.string.games_saving));
            request(()->api.replaceMounts(revision,list),r->{
                writing=false;
                rows.setVisibility(View.VISIBLE);
                if(draft.saved(r)) {
                    entry.subtitle(draft.summary());
                    toast(R.string.games_saved);
                    render();
                    if(leave)finishEditing();
                } else if(MountDraft.reread(r))read(true,r.optString("status"));
                else {
                    render();
                    if(validate(r))notice(draft.issues());
                }
            });
        }
        void finishEditing() {
            retained=false;
            if(history.peek()==Screen.ADVANCED)history.pop();
            switchScreen(Screen.ADVANCED);
        }
        void back() {
            if(writing)return;
            if(!retained){finishEditing();return;}
            String reviewed=draft.revision;
            showDialog(new AlertDialog.Builder(SubsystemSetupActivity.this).setTitle(R.string.games_save_changes)
                    .setPositiveButton(R.string.games_save,(d,w)->{
                        if(needsRead)read(true,"");
                        else if(!draft.revision.equals(reviewed))notice(getString(MountDraft.CHANGED));
                        else save(true);
                    })
                    .setNeutralButton(R.string.games_discard,(d,w)->finishEditing())
                    .setNegativeButton(android.R.string.cancel,null),true);
        }
        void actions(String target,int index) {
            boolean root=MountDraft.PRIMARY.equals(target)||MountDraft.SECONDARY.equals(target);
            String[] options={getString(R.string.games_change_folder),
                    getString(root?R.string.games_use_automatic:R.string.games_remove)};
            showDialog(new AlertDialog.Builder(SubsystemSetupActivity.this).setTitle(draft.title(target))
                    .setItems(options,(d,w)->{
                        if(w==0)choose(target,index);
                        else if(index>=0){draft.remove(index);changed();}
                    }).setNegativeButton(android.R.string.cancel,null));
        }
        void choose(String destination,int index) {
            List<JSONObject> cards=draft.cards();
            if(cards.isEmpty()){notice(draft.reason("storage_unavailable"));return;}
            String[] names=new String[cards.size()];
            for(int i=0;i<names.length;i++)names[i]=draft.cardText(cards.get(i));
            showDialog(new AlertDialog.Builder(SubsystemSetupActivity.this).setTitle(R.string.games_choose_card)
                    .setSingleChoiceItems(names,-1,(d,w)->{
                        d.dismiss();
                        target=destination;
                        editing=index;
                        card=cards.get(w).optString("cardId");
                        label=draft.label(cards.get(w));
                        open(Screen.FOLDERS);
                        browse("");
                    }).setNegativeButton(android.R.string.cancel,null));
        }
        void browse(String folder) {
            path=folder;
            folders.removeAllViews();
            setText(where,label+"/"+folder+" - "+getString(R.string.subsystem_checking));
            String id=card;
            request(()->api.listMountFolders(id,folder),r->{
                setText(where,label+"/"+folder);
                if("ok".equals(r.optString("status"))) {
                    add(folders,"✓",getString(R.string.games_use_folder),"",()->{if(target==null)destination();else use(target);});
                    if(!folder.isEmpty())add(folders,"↑","..","",this::up);
                    for(String name:MountDraft.folders(r))
                        add(folders,"▣",name,"",()->browse(folder.isEmpty()?name:folder+"/"+name)).chevron();
                } else {
                    add(folders,"↻",getString(R.string.games_try_again),draft.error(r),()->browse(folder));
                    if(!folder.isEmpty())add(folders,"↑","..","",this::up);
                }
                picker.focus=folders.getChildAt(0);
                picker.focus.requestFocus();
            });
        }
        void up() {
            if(!path.isEmpty()) {browse(path.substring(0,Math.max(0,path.lastIndexOf('/'))));return;}
            ++generation;
            switchScreen(history.pop());
            if(retained)preview(true);
        }
        void destination() {
            List<String> choices=draft.targets();
            int count=choices.size();
            choices.add(getString(R.string.games_inside_choice));
            choices.add(getString(R.string.games_other_choice));
            showDialog(new AlertDialog.Builder(SubsystemSetupActivity.this).setTitle(R.string.games_add_folder)
                    .setItems(choices.toArray(new String[0]),(d,w)->{
                        if(w<count)use(choices.get(w));
                        else typePath(w==count);
                    }).setNegativeButton(android.R.string.cancel,null));
        }
        void typePath(boolean inside) {
            EditText name=new EditText(SubsystemSetupActivity.this);
            name.setSingleLine(true);
            name.setHint(inside?R.string.games_inside_hint:R.string.games_other_hint);
            showDialog(new AlertDialog.Builder(SubsystemSetupActivity.this)
                    .setTitle(inside?R.string.games_inside:R.string.games_other).setView(name)
                    .setPositiveButton(android.R.string.ok,(d,w)->{
                        String path=name.getText().toString();
                        if(!path.isEmpty())use(inside?"/roms/"+path:path);
                    }).setNegativeButton(android.R.string.cancel,null));
        }
        void use(String destination) {
            draft.edit(editing,card,path,destination);
            switchScreen(history.pop());
            changed();
        }
    }

    private void buildAdvanced() {
        Page p=new Page(Screen.ADVANCED,true);p.heading(R.string.asl_advanced,R.string.ss_advanced_note);
        storage=new Storage(p.column);
        // Converting an image on the console is only for an image the user brought
        // themselves: the dArkOSen we offer for download is already converted.
        optimizeRow=row(p.column,"↗",R.string.ss_optimize,getString(R.string.ss_optimize_note),()->open(Screen.OPTIMIZE)).chevron();
        advancedImage=row(p.column,"▣",R.string.subsystem_rootfs,"",()->showDialog(new AlertDialog.Builder(this).setTitle(R.string.subsystem_rootfs)
            .setItems(new CharSequence[]{getString(R.string.subsystem_choose_image),getString(R.string.subsystem_automatic_image)},(d,w)->{
                if(w==0){pickerForContainer=false;pickerPath="";open(Screen.PICKER);loadPicker();}else{advancedRootfs="";updateAdvanced();}
            }).setNegativeButton(android.R.string.cancel,null)));
        advancedDisplay=row(p.column,"◐",R.string.subsystem_display_mode,"",()->showDialog(new AlertDialog.Builder(this).setTitle(R.string.subsystem_display_mode)
            .setSingleChoiceItems(new CharSequence[]{getString(R.string.subsystem_full_handoff),getString(R.string.subsystem_keep_android)},advancedHandoff?0:1,(d,w)->{
                advancedHandoff=w==0;updateAdvanced();d.dismiss();
            }).setNegativeButton(android.R.string.cancel,null)));
        advancedHold=row(p.column,"≋",R.string.subsystem_exit_hold,"",()->{
            CharSequence[] labels=new CharSequence[EXIT_HOLD_LABELS.length];for(int i=0;i<labels.length;i++)labels[i]=getString(EXIT_HOLD_LABELS[i]);
            showDialog(new AlertDialog.Builder(this).setTitle(R.string.subsystem_exit_hold).setMessage(null)
                .setSingleChoiceItems(labels,exitHoldIndex(),(d,w)->{
                    try{put(EXIT_HOLD,EXIT_HOLD_VALUES[w]);}catch(RuntimeException e){toast(R.string.subsystem_setting_failed);}
                    updateAdvanced();d.dismiss();
                }).setNegativeButton(android.R.string.cancel,null));
        });
        row(p.column,"▶",R.string.subsystem_open_os,getString(R.string.subsystem_open_os_summary),()->advancedLaunch("OS"));
        row(p.column,"▶",R.string.subsystem_open_init,getString(R.string.subsystem_open_init_summary),()->advancedLaunch("INIT"));
        advancedNote=secondary("",12);p.column.addView(advancedNote,lp(-1,-2,0,8,0,0));
        updateAdvanced();
    }
    private int exitHoldIndex() {int index=Arrays.asList(EXIT_HOLD_VALUES).indexOf(get(EXIT_HOLD));return index<0?0:index;}
    private void updateAdvanced() {
        advancedImage.subtitle(advancedRootfs.isEmpty()?getString(R.string.subsystem_automatic_image):advancedRootfs);
        advancedDisplay.subtitle(getString(advancedHandoff?R.string.subsystem_full_handoff:R.string.subsystem_keep_android));
        advancedHold.subtitle(getString(EXIT_HOLD_LABELS[exitHoldIndex()]));
        setText(advancedNote,getString(advancedHandoff?R.string.subsystem_handoff_explainer:R.string.subsystem_headless_explainer)
                +"\n\n"+getString(R.string.subsystem_exit_hold_note));
    }
    private void advancedLaunch(String target) {
        if(isBusy())return;
        showDialog(new AlertDialog.Builder(this).setTitle(R.string.subsystem_launch)
            .setMessage(getString(advancedHandoff?R.string.subsystem_handoff_explainer:R.string.subsystem_headless_explainer))
            .setNegativeButton(android.R.string.cancel,null).setPositiveButton(android.R.string.ok,(d,w)->{
                final String rootfs=advancedRootfs;final boolean handoff=advancedHandoff;
                io.execute(()->{
                    final boolean valid=rootfs.isEmpty()||SubsystemBackend.eligible(new File(rootfs),backend.storageRoots());
                    handler.post(()->{
                        if(isDestroyed())return;
                        if(!valid){toast(R.string.subsystem_image_invalid);return;}
                        try{put(SubsystemBackend.ROOTFS,rootfs);put(SubsystemBackend.HANDOFF,handoff?"1":"0");put(SubsystemBackend.PORT,target);request("run");}
                        catch(RuntimeException e){toast(R.string.subsystem_launch_failed);}
                    });
                });
            }));
    }
    private void buildPicker() {
        Page p=new Page(Screen.PICKER,true);p.heading(R.string.subsystem_choose_image,0);
        pickerWhere=secondary("",12);pickerWhere.setTextColor(color(android.R.attr.colorAccent));p.column.addView(pickerWhere,lp(-1,-2,0,0,0,8));
        pickerList=column();p.column.addView(pickerList,new LinearLayout.LayoutParams(-1,-2));
        pickerMessage=secondary("",13);p.column.addView(pickerMessage,lp(-1,-2,0,8,0,0));
    }
    private void pickerUp() {
        File current=new File(pickerPath);
        pickerPath=pickerRoots.contains(current)||current.getParentFile()==null?"":current.getParent();
        loadPicker();
    }
    /** One row per folder or eligible image, read off the main thread; stale results are dropped. */
    private void loadPicker() {
        final int generation=++pickerGeneration;final String path=pickerPath;
        pickerList.removeAllViews();setText(pickerWhere,path);setText(pickerMessage,getString(R.string.subsystem_checking));
        io.execute(()->{
            final List<File> roots=backend.storageRoots(),entries=new ArrayList<>();
            final List<String> names=new ArrayList<>(),notes=new ArrayList<>();
            boolean failed=false,limited=false;
            try {
                if(path.isEmpty()) {for(File root:roots){entries.add(root);names.add(backend.storageLabel(root));}}
                else {
                    File directory=new File(path).getCanonicalFile();
                    File[] files=SubsystemBackend.inside(directory,roots)?directory.listFiles():null;
                    if(files==null)throw new java.io.IOException(path);
                    Arrays.sort(files,java.util.Comparator.comparing((File f)->!f.isDirectory()).thenComparing(File::getName,String.CASE_INSENSITIVE_ORDER));
                    for(File file:files) {
                        if(file.isHidden()||!SubsystemBackend.inside(file,roots))continue;
                        if(!(file.isDirectory()&&file.canRead())&&!(pickerForContainer?SubsystemBackend.rootFile(file,roots):SubsystemBackend.eligible(file,roots)))continue;
                        if(entries.size()==500){limited=true;break;}
                        entries.add(file.getCanonicalFile());names.add(file.getName());
                    }
                }
            } catch(java.io.IOException|SecurityException e){failed=true;}
            final List<Boolean> folders=new ArrayList<>();
            for(File file:entries){boolean folder=file.isDirectory();folders.add(folder);notes.add(folder?file.getAbsolutePath():android.text.format.Formatter.formatFileSize(this,file.length()));}
            final boolean error=failed,truncated=limited;
            handler.post(()->{
                if(isDestroyed()||generation!=pickerGeneration)return;
                pickerRoots=roots;
                for(int i=0;i<entries.size();i++) {
                    final File file=entries.get(i);final boolean folder=folders.get(i);
                    Row row=new Row(folder?"▸":"▣",names.get(i),notes.get(i),()->{
                        if(folder){pickerPath=file.getAbsolutePath();loadPicker();}
                        else if(pickerForContainer){confirmRootImport(file);}
                        else {advancedRootfs=file.getAbsolutePath();updateAdvanced();onBackPressedFromPicker();}
                    });
                    row.setContentDescription(getString(folder?R.string.subsystem_picker_folder:R.string.subsystem_picker_image,file.getAbsolutePath()));
                    if(folder)row.chevron();
                    pickerList.addView(row,lp(-1,dp(52),0,0,0,4));
                }
                setText(pickerMessage,getString(error?R.string.subsystem_picker_unavailable:truncated?R.string.subsystem_picker_limited
                        :entries.isEmpty()?(path.isEmpty()?R.string.subsystem_picker_no_storage:R.string.subsystem_picker_empty):R.string.subsystem_picker_body));
                if(screen==Screen.PICKER)focusFirst(pages.get(Screen.PICKER).root);
            });
        });
    }
    private void onBackPressedFromPicker() {
        pickerGeneration++;
        if(pickerForContainer){pickerForContainer=false;if(!history.isEmpty()&&history.peek()==Screen.ADD)history.pop();switchScreen(Screen.ADD);return;}
        if(!history.isEmpty()&&history.peek()==Screen.ADVANCED){history.pop();}
        switchScreen(Screen.ADVANCED);
    }
    private void select(Image image) {
        if(isBusy()||!image.container.usable)return;
        try{put(P+"container_edit","");put(P+"select_id",image.id);put(P+"select_keep","1");request("select");}
        catch(RuntimeException error){toast(R.string.asl_failed);}
    }
    private void launch(String target,boolean confirm) {
        if(confirm) {
            showDialog(new AlertDialog.Builder(this).setTitle(R.string.subsystem_launch)
                .setMessage(getString(R.string.ss_handoff_warning)+"\n\n"+getString(R.string.asl_launch_confirm)+"\n\n"+getString(R.string.asl_perf_note))
                .setNegativeButton(android.R.string.cancel,null).setPositiveButton(android.R.string.ok,(d,w)->launch(target,false)));return;
        }
        try {
            String queued=target;
            if(!portLaunch&&"RACORE".equals(target))queued=SubsystemBackend.retroArchRequest(this,getIntent().getStringExtra("CORE"),getIntent().getStringExtra("ROM"));
            Image launchImage=selected();for(Image image:images)if(image.id.equals(onceContainer)){launchImage=image;break;}
            if(launchImage!=null&&!launchImage.container.usable){toast(R.string.ct_unusable);return;}
            startingContainerName=launchImage==null?"":launchImage.name;
            handoverOffline=!backend.online();
            put(P+"once_id",onceContainer);onceContainer="";
            String source=portLaunch?getIntent().getStringExtra(EXTRA_PORT_SOURCE):null;
            put(P+"port_source",source==null?"":source);
            put(SubsystemBackend.ROOTFS,"");put(SubsystemBackend.HANDOFF,!portLaunch&&"SETUP".equals(target)?"0":"1");put(SubsystemBackend.PORT,queued);
            launchLabel=LaunchResult.label(target,getIntent().getStringExtra("ROM"),startingContainerName);
            launchAskedAt=System.currentTimeMillis();awaitingLaunch=false;failedAttempt="";
            getSharedPreferences("subsystem_setup",MODE_PRIVATE).edit().putString("failure_label",launchLabel).putLong("failure_asked_at",launchAskedAt).apply();
            request("run");portLaunch=false;
        }catch(java.io.IOException|RuntimeException e){toast(R.string.subsystem_launch_failed);}
    }
    private void retryScan() {scanWaiting=false;requestScan();}
    private void requestScan() {
        if(isBusy()||scanWaiting)return;
        scanAttempted=true;
        scanBaseline=get(P+"resolve_seq");scanAt=SystemClock.elapsedRealtime();
        try {put(SubsystemBackend.REQUEST,"scan");scanWaiting=true;setText(splashMessage,getString(R.string.ss_phase_scan));splashActions.setVisibility(View.GONE);}
        catch(RuntimeException e){scanWaiting=true;setText(splashMessage,getString(R.string.ss_loading_retry));splashActions.setVisibility(View.VISIBLE);}
    }
    private void retryScanIfTimedOut() {
        if(!scanWaiting||isBusy()||SystemClock.elapsedRealtime()-scanAt<=30000)return;
        scanWaiting=false;
        if(cachedSnapshot!=null&&!snapshot.settled()&&!cachedSnapshot.working()) {
            applySnapshot(cachedSnapshot,new ArrayList<>(images),log,optLog,version,overlays);
        }
        // Keep the cached screen usable. With no publication, keep checking and
        // expose Logs / Retry while automatically reissuing the scan.
        requestScan();
        setText(splashMessage,getString(R.string.ss_loading_retry));splashActions.setVisibility(View.VISIBLE);
    }
    private void request(String verb) {
        if(pending)return;
        requestDone=get(P+"done_seq");
        pending=true;pendingVerb=verb;requestedAt=SystemClock.elapsedRealtime();
        initialResolved=true;wasBusy=true;history.clear();updateProgress();switchScreen(Screen.PROGRESS);
        deferredRequest=verb;
        postBrokerRequest(verb);
    }
    private void postBrokerRequest(String verb) {
        // Let the branded screen and handoff warning draw before waking init.
        // Preserve this small pre-trigger interval across activity recreation.
        host.postOnAnimation(()->handler.post(()->sendBrokerRequest(verb)));
    }
    private void sendBrokerRequest(String verb) {
        if(isDestroyed()||!pending||!verb.equals(deferredRequest))return;
        // A background scan owns the broker's storage lock. Keep Progress on
        // screen until it releases the lock, then send the original trigger.
        if(("run".equals(verb)||"optimize".equals(verb)||"select".equals(verb)||"unpack".equals(verb))&&
                ("scan".equals(get(P+"operation"))||"scan".equals(get(P+"request")))) {
            handler.postDelayed(()->sendBrokerRequest(verb),250);return;
        }
        try{put(SubsystemBackend.REQUEST,verb);}
        catch(RuntimeException e){pending=false;wasBusy=false;toast(R.string.asl_failed);open(Screen.LOGS);}
        finally{deferredRequest="";}
    }
    /** Dialog windows do not dispatch through Activity's gamepad key handler. */
    private void showDialog(AlertDialog.Builder builder) {showDialog(builder,false);}
    /** keepSafe: the focus starts on the negative button (stopping an install is never one A press away by accident). */
    private void showDialog(AlertDialog.Builder builder,boolean keepSafe) {
        AlertDialog dialog=builder.create();
        if(keepSafe)dialog.setOnShowListener(d->{android.widget.Button safe=dialog.getButton(AlertDialog.BUTTON_NEGATIVE);if(safe!=null)safe.requestFocus();});
        dialog.setOnKeyListener((d,key,event)->{
            if(key==KeyEvent.KEYCODE_BUTTON_B) {if(event.getAction()==KeyEvent.ACTION_UP)dialog.cancel();return true;}
            if(key!=KeyEvent.KEYCODE_BUTTON_A)return false;
            dialog.dispatchKeyEvent(new KeyEvent(event.getDownTime(),event.getEventTime(),
                    event.getAction(),KeyEvent.KEYCODE_DPAD_CENTER,event.getRepeatCount(),event.getMetaState(),
                    event.getDeviceId(),event.getScanCode(),event.getFlags(),event.getSource()));
            return true;
        });
        dialog.show();
    }
    @Override public boolean dispatchKeyEvent(KeyEvent event) {
        int key=event.getKeyCode();boolean up=event.getAction()==KeyEvent.ACTION_UP;
        if(key==KeyEvent.KEYCODE_BUTTON_B) {if(up)onBackPressed();return true;}
        if(screen==Screen.HISTORY||screen==Screen.HISTORY_DETAIL) {
            if(key==KeyEvent.KEYCODE_BUTTON_Y){if(up)open(Screen.LOGS);return true;}
            if(key==KeyEvent.KEYCODE_BUTTON_X){if(up)saveAttemptReport();return true;}
        }
        if(screen==Screen.LOGS) {
            boolean pageUp=key==KeyEvent.KEYCODE_BUTTON_L1||key==KeyEvent.KEYCODE_BUTTON_L2||key==KeyEvent.KEYCODE_PAGE_UP||key==KeyEvent.KEYCODE_DPAD_UP;
            boolean pageDown=key==KeyEvent.KEYCODE_BUTTON_R1||key==KeyEvent.KEYCODE_BUTTON_R2||key==KeyEvent.KEYCODE_PAGE_DOWN||key==KeyEvent.KEYCODE_DPAD_DOWN;
            if(pageUp||pageDown) {if(!up)pageLog(pageDown);return true;}
            if(key==KeyEvent.KEYCODE_BUTTON_X) {if(up)setFollowLog(true);return true;}
            if(key==KeyEvent.KEYCODE_BUTTON_A||key==KeyEvent.KEYCODE_DPAD_CENTER||key==KeyEvent.KEYCODE_ENTER) {
                if(up){if(recoverRow.hasFocus())recoverRow.performClick();else copySaveLog();}return true;
            }
            // Left/right moves between the console and recovery, when it is offered.
            if(recoverRow.isShown()&&(key==KeyEvent.KEYCODE_DPAD_LEFT||key==KeyEvent.KEYCODE_DPAD_RIGHT)) {
                if(!up){if(logScroll.hasFocus())recoverRow.requestFocus();else logScroll.requestFocus();}return true;
            }
        }
        if(screen==Screen.IMAGES&&key==KeyEvent.KEYCODE_BUTTON_X) {
            if(up){View focus=getCurrentFocus();for(Map.Entry<String,Row> row:imageRows.entrySet())if(row.getValue()==focus){for(Image image:images)if(image.id.equals(row.getKey())){startOnce(image);break;}break;}}
            return true;
        }
        if(key==KeyEvent.KEYCODE_BUTTON_A) {
            View focus=getCurrentFocus();
            // A row with a hold action (Remove) gets it when A stays down; a short press is a click as before.
            if(!up){if(event.getRepeatCount()==0){handler.removeCallbacks(holdFire);holdFired=false;
                holdTarget=focus!=null&&focus.isEnabled()&&focus.isLongClickable()?focus:null;if(holdTarget!=null)handler.postDelayed(holdFire,HOLD_MS);}return true;}
            handler.removeCallbacks(holdFire);boolean held=holdFired;holdFired=false;holdTarget=null;
            if(!held&&focus!=null&&focus.isEnabled())focus.performClick();return true;
        }
        return super.dispatchKeyEvent(event);
    }
    private static final long HOLD_MS=600;
    private View holdTarget;private boolean holdFired;
    private final Runnable holdFire=()->{View v=holdTarget;holdTarget=null;if(v!=null&&v.hasFocus()&&v.isEnabled()){holdFired=true;v.performLongClick();}};
    private Row row(LinearLayout parent,String glyph,int title,String subtitle,Runnable action) {
        Row row=new Row(glyph,getString(title),subtitle,action);parent.addView(row,lp(-1,dp(52),0,0,0,4));return row;
    }
    /** A single focus target, with stable children and a system-accent selection rail. */
    private final class Row extends LinearLayout {
        final TextView heading,detail,glyphView,arrow;final View rail;
        Row(String glyph,String title,String subtitle,Runnable action) {
            super(SubsystemSetupActivity.this);setOrientation(HORIZONTAL);setGravity(Gravity.CENTER_VERTICAL);
            setFocusable(true);setClickable(true);setBackgroundResource(R.drawable.subsystem_row);setPadding(dp(2),dp(4),dp(12),dp(4));
            rail=new View(SubsystemSetupActivity.this);rail.setBackgroundTintList(accent());rail.setBackgroundColor(color(android.R.attr.colorAccent));rail.setVisibility(View.INVISIBLE);
            addView(rail,new LinearLayout.LayoutParams(dp(3),dp(30)));
            glyphView=text(glyph,20,true);glyphView.setTextColor(color(android.R.attr.colorAccent));glyphView.setGravity(Gravity.CENTER);
            addView(glyphView,new LinearLayout.LayoutParams(dp(44),-1));
            LinearLayout labels=column();labels.setGravity(Gravity.CENTER_VERTICAL);addView(labels,new LinearLayout.LayoutParams(0,-1,1));
            heading=text(title,15,true);heading.setSingleLine(true);heading.setEllipsize(TextUtils.TruncateAt.END);
            labels.addView(heading,new LinearLayout.LayoutParams(-1,-2));
            detail=secondary(subtitle,12);detail.setSingleLine(true);detail.setEllipsize(TextUtils.TruncateAt.END);labels.addView(detail,new LinearLayout.LayoutParams(-1,-2));
            arrow=secondary("›",22);arrow.setGravity(Gravity.CENTER);arrow.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);arrow.setVisibility(View.GONE);
            addView(arrow,new LinearLayout.LayoutParams(dp(20),-1));glyphView.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
            setOnFocusChangeListener((v,focused)->updateRail());
            setOnClickListener(v->{try{action.run();}catch(RuntimeException e){toast(R.string.asl_failed);}});
        }
        void title(int value){title(getString(value));}
        void title(String value){setText(heading,value);}
        void subtitle(String value){setText(detail,value);}
        @Override public void setSelected(boolean selected){super.setSelected(selected);if(rail!=null)updateRail();}
        @Override public void setEnabled(boolean enabled){
            // Android clears the focus of a view it disables and the window then starts again from the top:
            // the focus goes to the next row instead (or the one above at the end of a page).
            if(!enabled&&isEnabled()&&isFocused()){View next=focusSearch(View.FOCUS_DOWN);if(next==null||next==this)next=focusSearch(View.FOCUS_UP);if(next!=null&&next!=this)next.requestFocus();}
            super.setEnabled(enabled);setAlpha(enabled?1f:0.45f);}
        // The accent bar is the focus only; a selected row (the default container, an option that is on) keeps a grey frame.
        void updateRail(){rail.setVisibility(hasFocus()?View.VISIBLE:View.INVISIBLE);}
        void tag(String value){setText(arrow,value);arrow.setTextSize(12);arrow.setLayoutParams(new LinearLayout.LayoutParams(-2,-1));arrow.setVisibility(value.isEmpty()?View.GONE:View.VISIBLE);}
        Row chevron(){arrow.setVisibility(View.VISIBLE);return this;}
    }
    private Button button(int label,Runnable action,boolean primary) {
        Button button=new Button(this);button.setText(label);button.setAllCaps(false);button.setTextSize(14);button.setMinHeight(dp(48));
        if(primary){button.setBackgroundResource(R.drawable.subsystem_primary);button.setTextColor(Color.luminance(color(android.R.attr.colorAccent))>0.179?Color.BLACK:Color.WHITE);}
        else {button.setTextColor(color(android.R.attr.colorAccent));button.setForeground(getDrawable(R.drawable.subsystem_console_focus));}
        button.setOnClickListener(v->{try{action.run();}catch(RuntimeException e){toast(R.string.asl_failed);}});return button;
    }
    private void showControl(View control,boolean visible,View fallback) {
        int visibility=visible?View.VISIBLE:View.GONE;if(control.getVisibility()==visibility)return;
        boolean focused=control.hasFocus();control.setVisibility(visibility);if(focused)focusFirst(fallback);
        // A control that went away earlier (Stop once writing starts) can leave the focus on the scroll page itself,
        // where A does nothing; the next control to appear takes it.
        if(visible){View f=getCurrentFocus();if(f==null||!f.isShown()||f instanceof android.widget.ScrollView)focusFirst(control);}
    }
    private LinearLayout column(){LinearLayout v=new LinearLayout(this);v.setOrientation(LinearLayout.VERTICAL);return v;}
    private TextView text(String value,float size,boolean medium) {
        TextView v=new TextView(this);v.setText(value);v.setTextSize(size);v.setTextColor(color(android.R.attr.textColorPrimary));
        v.setTypeface(Typeface.create(medium?"sans-serif-medium":"sans-serif",Typeface.NORMAL));return v;
    }
    private TextView secondary(String value,float size){TextView v=text(value,size,false);v.setTextColor(color(android.R.attr.textColorSecondary));return v;}
    private int color(int attribute) {TypedValue value=new TypedValue();getTheme().resolveAttribute(attribute,value,true);return value.resourceId!=0?getColorStateList(value.resourceId).getDefaultColor():value.data;}
    private ColorStateList accent(){return ColorStateList.valueOf(color(android.R.attr.colorAccent));}
    private LinearLayout.LayoutParams lp(int width,int height,int left,int top,int right,int bottom) {
        LinearLayout.LayoutParams p=new LinearLayout.LayoutParams(width,height);p.setMargins(dp(left),dp(top),dp(right),dp(bottom));return p;
    }
    private static void setText(TextView view,CharSequence value){if(!value.toString().contentEquals(view.getText()))view.setText(value);}
    private void toast(int id){Toast.makeText(this,id,Toast.LENGTH_LONG).show();}
    private int dp(int value){return Math.round(value*getResources().getDisplayMetrics().density);}
}
