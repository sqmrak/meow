package dev.brighton;

import android.content.ActivityNotFoundException;
import android.content.Context;
import android.content.Intent;
import android.content.res.Configuration;
import android.net.Uri;
import android.view.KeyEvent;
import android.view.View;
import android.os.Build;
import android.view.WindowInsets;
import android.view.WindowInsetsController;
import dev.brighton.app.BrightonDeviceFrame;
import dev.brighton.app.BrightonDeviceLayout;
import dev.brighton.app.BuildConfig;
import io.flutter.embedding.android.FlutterActivity;
import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.plugin.common.EventChannel;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.plugin.common.StandardMessageCodec;
import io.flutter.plugin.platform.PlatformView;
import io.flutter.plugin.platform.PlatformViewFactory;
import java.util.HashMap;
import java.util.Map;

public final class BrightonActivity extends FlutterActivity {
    private static final String CHANNEL = "dev.brighton.app";
    private BrightonSession session;
    private MethodChannel commands;
    private EventChannel events;
    private BrightonSession.Listener listener;
    private BrightonToolsBridge tools;
    private boolean immersive;
    private BrightonDeviceFrame liveDisplay;
    private BrightonHostMetrics hostMetrics;
    private BrightonMotion motion;
    private int heldVolume;

    @Override public void configureFlutterEngine(FlutterEngine engine) {
        super.configureFlutterEngine(engine);
        session = BrightonSession.get(this);
        hostMetrics = new BrightonHostMetrics();
        var messenger = engine.getDartExecutor().getBinaryMessenger();
        motion = new BrightonMotion(this, session);
        tools = new BrightonToolsBridge(this, session, messenger, this::sendStatus);
        commands = new MethodChannel(messenger, CHANNEL + "/commands");
        commands.setMethodCallHandler((call, result) -> {
            switch (call.method) {
                case "prepare":
                    var preparation = session.profiles.preparation(session.profiles.selected());
                    var guest = BrightonGuest.at(preparation.getInt("guest", 0));
                    int flags = preparation.getInt("flags", BrightonPreparationOptions.ALL);
                    var options = new BrightonPreparationOptions(
                        preparation.getLong("disk_bytes", BrightonPreparationOptions.DEFAULT_BYTES),
                        flags & guest.supportedOptions(), guest);
                    session.requestPreparation(Boolean.TRUE.equals(call.arguments), options);
                    break;
                case "start": session.requestStart(); break;
                case "stop": session.stop(); break;
                case "immersive":
                    immersive = supportsFullscreen() && Boolean.TRUE.equals(call.arguments);
                    applyImmersive();
                    updateDisplay();
                    break;
                case "hostMetrics": hostMetrics.sample(result); return;
                case "home": session.tapButton(3); break;
                case "power": session.tapButton(4); break;
                case "volumeUp": session.tapButton(5); break;
                case "volumeDown": session.tapButton(6); break;
                case "about": result.success(about()); return;
                case "github":
                    try {
                        startActivity(new Intent(Intent.ACTION_VIEW, Uri.parse("https://github.com/sqmrak")));
                    } catch (ActivityNotFoundException failure) {
                        result.error("link_unavailable", null, null);
                        return;
                    }
                    break;
                case "telegram":
                    try {
                        startActivity(new Intent(Intent.ACTION_VIEW, Uri.parse("https://t.me/sqmrakdev")));
                    } catch (ActivityNotFoundException failure) {
                        result.error("link_unavailable", getString(R.string.brighton_telegram_unavailable), null);
                        return;
                    }
                    break;
                case "log": result.success(session.journalText()); return;
                default: tools.call(call, result); return;
            }
            result.success(null);
        });
        events = new EventChannel(messenger, CHANNEL + "/status");
        events.setStreamHandler(new EventChannel.StreamHandler() {
            @Override public void onListen(Object arguments, EventChannel.EventSink sink) {
                detach();
                listener = status -> {
                    Map<String, Object> values = new HashMap<>();
                    values.put("message", visibleStatusMessage(status.message));
                    values.put("profile", session.profiles.selected());
                    values.put("running", status.running);
                    values.put("hasSession", status.hasSession);
                    values.put("busy", status.busy);
                    values.put("fileMask", status.fileMask);
                    values.put("percent", status.percent);
                    values.put("preparing", status.step != 0);
                    values.put("step", status.step);
                    values.put("installingFiles", tools.installingFiles());
                    values.put("installIcon", tools.installIcon());
                    values.put("installError", tools.installError());
                    values.put("installKeyChanged", tools.installKeyChanged());
                    values.put("terminal", status.terminalPort > 0);
                    values.put("terminalFont", getSharedPreferences("emulator", 0).getInt("terminalFont", 14));
                    BrightonGuest guest = session.guest();
                    values.put("frameAspect", BrightonDeviceLayout.frameAspect(guest));
                    values.put("volumeKeys", guest != BrightonGuest.IPOD3);
                    values.put("panelAspect", (double) guest.width / guest.height);
                    values.put("mips", status.mips);
                    values.put("targetMips", BrightonPerformance.INSTRUCTIONS_PER_TICK * 24.0);
                    String panelResolution = guest.width + " × " + guest.height;
                    values.put("panelResolution", panelResolution);
                    String guestRelease = guest.release() + " (" + guest.build + ")";
                    values.put("guestRelease", guestRelease);
                    values.put("guestInfo", guestRelease + " · " + panelResolution + " · armv7");
                    values.put("turns", turns());
                    values.put("supportsFullscreen", supportsFullscreen());
                    values.put("fullscreen", getSharedPreferences("emulator", 0).getBoolean("fullscreen", false));
                    values.put("light", getSharedPreferences("appearance", 0).getBoolean("light", false));
                    values.put("reduceMotion", getSharedPreferences("appearance", 0).getBoolean("reduceMotion", false));
                    values.put("deviceScale", getSharedPreferences("emulator", 0).getInt("deviceScale", 100));
                    sink.success(values);
                };
                session.attach(listener);
            }

            @Override public void onCancel(Object arguments) { detach(); }
        });
        engine.getPlatformViewsController().getRegistry().registerViewFactory(
            CHANNEL + "/display", new PlatformViewFactory(StandardMessageCodec.INSTANCE) {
                @Override public PlatformView create(Context context, int id, Object args) {
                    BrightonDeviceFrame frame = new BrightonDeviceFrame(context, session);
                    if ("preview".equals(args)) {
                        frame.showPreview();
                    } else {
                        liveDisplay = frame;
                        updateDisplay();
                    }
                    return new PlatformView() {
                        @Override public View getView() { return frame; }
                        @Override public void dispose() {
                            if (liveDisplay == frame) liveDisplay = null;
                            frame.dispose();
                        }
                    };
                }
            });
    }

    private Map<String, Object> about() {
        Map<String, Object> values = new HashMap<>();
        values.put("name", BuildConfig.VERSION_NAME);
        values.put("build", BuildConfig.VERSION_CODE);
        return values;
    }

    private void detach() {
        if (listener == null) return;
        session.detach(listener);
        listener = null;
    }

    @Override protected void onResume() {
        super.onResume();
        if (session != null) {
            session.foreground(true);
            session.liveMotion(motion.start());
        }
        applyImmersive();
    }

    @Override protected void onPause() {
        if (session != null) {
            if (heldVolume != 0) session.send(heldVolume, 0, 0, 0, 0);
            heldVolume = 0;
            motion.stop();
            session.liveMotion(false);
            session.foreground(false);
        }
        super.onPause();
    }

    @Override public boolean dispatchKeyEvent(KeyEvent event) {
        int kind = event.getKeyCode() == KeyEvent.KEYCODE_VOLUME_UP ? 5
            : event.getKeyCode() == KeyEvent.KEYCODE_VOLUME_DOWN ? 6 : 0;
        if (kind == 0 || session == null || !session.currentStatus().running || session.guest() == BrightonGuest.IPOD3)
            return super.dispatchKeyEvent(event);
        if (event.getAction() == KeyEvent.ACTION_DOWN && event.getRepeatCount() == 0) {
            if (heldVolume != 0) session.send(heldVolume, 0, 0, 0, 0);
            heldVolume = kind;
            session.send(kind, 0, 0, 0, 1);
        } else if (event.getAction() == KeyEvent.ACTION_UP && heldVolume == kind) {
            session.send(kind, 0, 0, 0, 0);
            heldVolume = 0;
        }
        return true;
    }

    private void sendStatus() {
        if (liveDisplay != null) {
            liveDisplay.setLight(getSharedPreferences("appearance", 0).getBoolean("light", false));
        }
        if (listener != null) listener.changed(session.currentStatus());
    }

    private int turns() { return getWindowManager().getDefaultDisplay().getRotation(); }

    private void updateDisplay() {
        int rotation = immersive ? BrightonRotation.turns(turns()) : 0;
        session.orientation(rotation);
        if (liveDisplay != null) liveDisplay.presentation(immersive, rotation);
    }

    String visibleStatusMessage(String message) {
        if (getString(R.string.brighton_device_stopped).equals(message)
            || getString(R.string.brighton_files_ready).equals(message)
            || getString(R.string.brighton_ios_ready).equals(message)) return null;
        return message;
    }

    boolean supportsFullscreen() {
        return getResources().getConfiguration().smallestScreenWidthDp < 600;
    }

    private void applyImmersive() {
        if (Build.VERSION.SDK_INT >= 30 && getWindow().getInsetsController() != null) {
            WindowInsetsController controller = getWindow().getInsetsController();
            controller.setSystemBarsBehavior(WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE);
            if (immersive) controller.hide(WindowInsets.Type.systemBars());
            else controller.show(WindowInsets.Type.systemBars());
        } else {
            // android 9 and 10 only expose immersive mode through decor flags
            getWindow().getDecorView().setSystemUiVisibility(immersive
                ? View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY | View.SYSTEM_UI_FLAG_FULLSCREEN | View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
                : 0);
        }
    }

    @Override public void onConfigurationChanged(Configuration configuration) {
        super.onConfigurationChanged(configuration);
        if (immersive && !supportsFullscreen()) {
            immersive = false;
            applyImmersive();
        }
        updateDisplay();
        sendStatus();
    }

    @Override protected void onActivityResult(int request, int resultCode, Intent data) {
        super.onActivityResult(request, resultCode, data);
        if (tools != null) tools.activityResult(request, resultCode, data);
    }

    @Override public void cleanUpFlutterEngine(FlutterEngine engine) {
        detach();
        tools.dispose();
        hostMetrics.close();
        commands.setMethodCallHandler(null);
        events.setStreamHandler(null);
        super.cleanUpFlutterEngine(engine);
    }
}
