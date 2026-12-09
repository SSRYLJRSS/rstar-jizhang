package com.cxincx.rstar;

import android.os.Handler;
import android.os.HandlerThread;

/**
 * 通知监听的后台线程（独立成类，服务只留系统回调与投递）。
 *
 * <p>系统回调在主线程，JNI/入库必须在后台串行执行；{@link #start()} 幂等，因为
 * {@code onListenerConnected} 可能多次回调。
 */
final class NotifThread {

    private final String name;
    private HandlerThread thread;
    private Handler handler;

    NotifThread(String name) {
        this.name = name;
    }

    synchronized void start() {
        if (handler != null) {
            return;
        }
        thread = new HandlerThread(name);
        thread.start();
        handler = new Handler(thread.getLooper());
    }

    /** 先拒绝新任务再清回调：退出过程中不要再往已停止的线程投递。 */
    synchronized void quit() {
        Handler h = handler;
        HandlerThread t = thread;
        handler = null;
        thread = null;
        if (h != null) {
            h.removeCallbacksAndMessages(null);
        }
        if (t != null) {
            t.quitSafely();
        }
    }

    synchronized void post(Runnable r) {
        Handler h = handler;
        if (h != null) {
            h.post(r);
        }
    }

    synchronized void postDelayed(Runnable r, long delayMs) {
        Handler h = handler;
        if (h != null) {
            h.postDelayed(r, delayMs);
        }
    }
}
