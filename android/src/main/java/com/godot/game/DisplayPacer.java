package com.godot.game;

import android.os.Handler;
import android.os.HandlerThread;
import android.os.Process;
import android.view.Choreographer;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

/** Display-paced release and watchdog callbacks, off the app loop. */
final class DisplayPacer implements Choreographer.FrameCallback {
    private final long token;
    private final long vsyncOffset;
    private final HandlerThread thread = new HandlerThread("Nightfall display pacing",
            Process.THREAD_PRIORITY_DEFAULT + Process.THREAD_PRIORITY_MORE_FAVORABLE);
    private final Handler handler;
    private volatile boolean closed;

    DisplayPacer(long token, long vsyncOffset) throws Exception {
        this.token = token;
        this.vsyncOffset = vsyncOffset;
        thread.start();
        handler = new Handler(thread.getLooper());
        CountDownLatch ready = new CountDownLatch(1);
        handler.post(() -> {
            Choreographer.getInstance().postFrameCallback(this);
            ready.countDown();
        });
        // A heartbeat also wakes the decoder's watchdog if display callbacks
        // stop during a pause; queued codec outputs must never be stranded.
        handler.post(new Runnable() {
            @Override public void run() {
                if (closed) return;
                GodotApp.displayPacingTick(token, 0);
                handler.postDelayed(this, 100);
            }
        });
        try {
            if (!ready.await(2, TimeUnit.SECONDS))
                throw new IllegalStateException("Display pacing Looper did not start");
        } catch (Exception error) {
            stop();
            throw error;
        }
    }

    @Override public void doFrame(long frameTimeNanos) {
        if (closed) return;
        GodotApp.displayPacingTick(token, frameTimeNanos - vsyncOffset);
        if (!closed) Choreographer.getInstance().postFrameCallback(this);
    }

    void stop() {
        closed = true;
        handler.post(() -> {
            Choreographer.getInstance().removeFrameCallback(this);
            thread.quitSafely();
        });
        if (Thread.currentThread() != thread) {
            try { thread.join(2000); }
            catch (InterruptedException error) { Thread.currentThread().interrupt(); }
        }
    }
}
