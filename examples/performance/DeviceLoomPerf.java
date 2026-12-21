package example.performance;

import android.content.Context;
import android.content.pm.ApplicationInfo;
import android.os.SystemClock;
import java.io.File;
import java.io.FileOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import org.json.JSONObject;

/** Add to src/debug/java/example/performance. Call begin once in Application.onCreate. */
public final class DeviceLoomPerf {
    private static final ExecutorService WRITER = Executors.newSingleThreadExecutor();
    private static volatile File target;
    private static long started;

    private DeviceLoomPerf() {}

    public static void begin(Context app) {
        if ((app.getApplicationInfo().flags & ApplicationInfo.FLAG_DEBUGGABLE) == 0) return;
        started = SystemClock.elapsedRealtime();
        target = new File(app.getFilesDir(), "DeviceLoomPerf.jsonl");
    }

    public static void milestone(String event) {
        record(event, SystemClock.elapsedRealtime() - started);
    }

    public static void record(String event, double value) {
        File file = target;
        if (file == null || Double.isNaN(value) || Double.isInfinite(value) || value < 0) return;
        double time = System.currentTimeMillis() / 1000.0;
        long sequence = SystemClock.elapsedRealtimeNanos();
        WRITER.execute(() -> {
            try (FileOutputStream out = new FileOutputStream(file, file.length() < 262144)) {
                JSONObject json = new JSONObject().put("seq", sequence).put("event", event).put("time", time).put("value", value);
                out.write((json.toString() + "\n").getBytes(StandardCharsets.UTF_8));
            } catch (java.io.IOException | org.json.JSONException ignored) {
                // Never interrupt a debug scenario for missing telemetry.
            }
        });
    }
}
