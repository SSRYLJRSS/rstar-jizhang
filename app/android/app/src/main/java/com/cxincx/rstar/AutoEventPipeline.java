package com.cxincx.rstar;

import android.os.Handler;
import android.os.HandlerThread;
import android.os.SystemClock;
import android.util.Log;
import android.view.accessibility.AccessibilityEvent;
import android.view.accessibility.AccessibilityNodeInfo;
import java.util.ArrayList;
import java.util.Calendar;
import java.util.List;
import java.util.Map;
import java.util.TreeMap;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;
import java.util.regex.Pattern;

/**
 * 无障碍事件流水线：节流、取树、采集、支付宝延迟、JNI 调用。
 *
 * <p>主线程只做 {@code getSource()} 与投递；遍历/兜底/重试全在 worker 线程，
 * 避免整棵子树的遍历阻塞无障碍主线程。支付宝首次事件先缓冲 600ms，页面稳定后
 * 只调用一次 {@code nativeOnEvent}——不能「先解析再重试」，否则首条错误草稿会被
 * {@code precheck} 落指纹，重试永远被吞掉。
 */
final class AutoEventPipeline {

    private static final String TAG = "RstarAutoDiag";
    private static final long THROTTLE_MS = 300;
    private static final long ALI_FIRST_DELAY_MS = 600;
    private static final long ALI_RETRY_DELAY_MS = 400;
    private static final long ALI_MAX_WAIT_MS = 1800;
    /** 微信红包详情页的采集深度：金额/状态节点在默认深度之外。 */
    static final int RP_MAX_DEPTH = 24;
    private static final Pattern AMOUNT = Pattern.compile("\\d+\\.\\d{2}");
    private static final String[] KEYWORDS = {
        "支付成功", "付款成功", "收款成功", "账单详情", "交易方式",
        "付款方式", "单号", "完成", "转账", "提现",
    };

    private HandlerThread thread;
    private Handler worker;
    // 主线程（事件回调）与 worker（延迟 flush）都会读写；用并发容器避免损坏。
    private final Map<String, Long> lastEventAt = new ConcurrentHashMap<>();
    private final Map<String, String> activityByPkg = new ConcurrentHashMap<>();
    private final Map<String, Integer> genByPkg = new ConcurrentHashMap<>();
    private final Map<String, Pending> pending = new ConcurrentHashMap<>();

    /**
     * 每包累计统计（进程内，不落库）。诊断页回答「刚才那笔为什么没记」：
     * 事件数、最后事件时刻、最后一次处置结果码。用静态表是为了服务重建后
     * 仍能看到上一次连接期间的数据；进程重启即清空，符合诊断的临时性。
     */
    private static final Map<String, Stat> STATS = new ConcurrentHashMap<>();

    /**
     * 暂停哨兵：不进入 {@link AutoResult} 0–5 的跨语言契约，也绝不能让支付宝
     * 缓冲把暂停当成「未识别」重试。
     */
    static final int DISPATCH_PAUSED = -1;

    /** 当前连接期间的活动流水线；暂停广播需要在任意线程清掉它的在途缓冲。 */
    private static volatile AutoEventPipeline sActive;

    /**
     * 服务连接时先加载动态白名单快照，保证后续无障碍事件守卫与通知/OCR
     * 入口读取同一份版本化集合。
     */
    AutoEventPipeline(android.content.Context context) {
        WatchedPackages.ensureLoaded(context);
    }

    /** 开发者采样读取线上缓存的前台 Activity；无连接/未命中返回空串。 */
    static String activityFor(String pkg) {
        AutoEventPipeline p = sActive;
        if (p == null || pkg == null || pkg.isEmpty()) {
            return "";
        }
        String activity = p.activityByPkg.get(pkg);
        return activity == null ? "" : activity;
    }

    void start() {
        if (worker != null) {
            sActive = this;
            return; // onServiceConnected 可能被系统重复回调，复用线程
        }
        thread = new HandlerThread("rstar-auto");
        thread.start();
        worker = new Handler(thread.getLooper());
        sActive = this;
    }

    /** 清掉当前流水线的定时器与支付宝 pending（暂停时调用）。 */
    static void clearActivePending() {
        AutoEventPipeline p = sActive;
        if (p != null) {
            p.clearPending();
        }
    }

    void shutdown() {
        Handler w = worker;
        worker = null; // 先拒绝新任务，再清回调，避免运行中的 flush 继续 post
        if (w != null) {
            w.removeCallbacksAndMessages(null);
        }
        pending.clear();
        if (sActive == this) {
            sActive = null;
        }
        if (thread != null) {
            thread.quitSafely();
            thread = null;
        }
    }

    void clearPending() {
        Handler w = worker;
        if (w != null) {
            w.removeCallbacksAndMessages(null);
        }
        pending.clear();
    }

    void onEvent(RstarAccessibilityService svc, AccessibilityEvent ev, String pkg, int type) {
        long now = SystemClock.uptimeMillis();
        String cls = safeClassName(ev);
        if (type == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED) {
            // 弹窗/嵌套窗口也会发 WINDOW_STATE_CHANGED，类名是 View（RelativeLayout/
            // RecyclerView 等）。只有像 Activity 的类名才更新缓存，否则会把上一页的
            // Activity 覆盖掉，导致 MMWebViewUI/RemittanceUI 等规则永远不命中。
            if (looksLikeActivity(cls)) {
                String prev = activityByPkg.put(pkg, cls);
                if (!cls.equals(prev)) {
                    genByPkg.put(pkg, genByPkg.getOrDefault(pkg, 0) + 1);
                }
                pending.remove(pkg);
            }
        } else {
            // 内容事件的 getClassName() 是发生变化的 View，不是 Activity；
            // 沿用最近一次 WINDOW_STATE_CHANGED 的 Activity，否则 activity 规则永远不命中。
            cls = activityByPkg.getOrDefault(pkg, "");
            Long last = lastEventAt.get(pkg);
            if (last != null && now - last < THROTTLE_MS) {
                return;
            }
            lastEventAt.put(pkg, now);
        }

        noteEvent(pkg);
        AccessibilityNodeInfo src = null;
        try {
            src = ev.getSource(); // 只能在回调内同步取；事件对象不能跨线程/跨时间持有
        } catch (RuntimeException e) {
            src = null;
        }
        // 事件对象不能跨线程；支付宝专项诊断只同步取计数，文本绝不落盘
        int evTexts = 0;
        boolean evCd = false;
        if (isAli(pkg)) {
            try {
                List<CharSequence> t = ev.getText();
                evTexts = t == null ? 0 : t.size();
            } catch (RuntimeException e) {
                evTexts = 0;
            }
            try {
                evCd = ev.getContentDescription() != null;
            } catch (RuntimeException e) {
                evCd = false;
            }
        }
        Handler w = worker;
        if (w == null) {
            if (src != null) {
                src.recycle();
            }
            return;
        }
        final String act = cls;
        final int gen = genByPkg.getOrDefault(pkg, 0);
        final AccessibilityNodeInfo node = src;
        final int fType = type;
        final int fEvTexts = evTexts;
        final boolean fEvCd = evCd;
        final boolean fSrcNull = src == null;
        w.post(
                () ->
                        handle(
                                svc,
                                pkg,
                                act,
                                gen,
                                node,
                                fType,
                                fEvTexts,
                                fEvCd,
                                fSrcNull));
    }

    private void handle(
            RstarAccessibilityService svc,
            String pkg,
            String act,
            int gen,
            AccessibilityNodeInfo src,
            int evType,
            int evTexts,
            boolean evCd,
            boolean srcNull) {
        long start = SystemClock.uptimeMillis();
        ArrayList<String> texts = new ArrayList<>();
        AccessibilityNodeInfo root = null;
        String rootKind = "none";
        boolean truncated = false;
        final boolean luckyMoney = isWechatLuckyMoney(pkg, act);
        try {
            if (luckyMoney) {
                // 红包详情页的金额/状态在深层，事件源常常只是局部容器（读不到金额），
                // 直接从活动窗口根按深树采集；不改全局 MAX_DEPTH，避免所有页面指纹失配。
                root = AccessibilityTree.activeRoot(svc, pkg);
                if (root != null) {
                    rootKind = "ok+rp";
                    truncated = AccessibilityTexts.collect(root, texts, 0, RP_MAX_DEPTH);
                }
            } else {
                boolean[] usedSource = new boolean[] {false};
                root = AccessibilityTree.resolve(svc, src, pkg, usedSource);
                src = null; // 所有权已交给 resolve
                if (root != null) {
                    rootKind = "ok";
                    truncated = AccessibilityTexts.collect(root, texts, 0);
                }
                // 事件源是叶子/局部容器时只采到一两条文本（金额、商户常在兄弟节点），
                // 再补采活动窗口根并去重合并；源为 null 时 resolve 已用过窗口根，不重复。
                if (usedSource[0] && texts.size() < 3) {
                    recycle(root);
                    root = AccessibilityTree.activeRoot(svc, pkg);
                    if (root != null) {
                        rootKind = "ok+root";
                        ArrayList<String> more = new ArrayList<>();
                        truncated |= AccessibilityTexts.collect(root, more, 0);
                        for (String s : more) {
                            if (!texts.contains(s)) {
                                texts.add(s);
                            }
                        }
                    }
                }
            }
        } catch (RuntimeException e) {
            // 保留已采到的部分
        } finally {
            recycle(root);
            recycle(src);
        }
        if (truncated) {
            // 只进 logcat：采集上限是否截断了支付页关键文本，靠真机日志判断。
            android.util.Log.d("RstarAutoDiag", "texts truncated pkg=" + pkg + " n=" + texts.size());
        }
        if (isAli(pkg)) {
            DiagProbe.aliEvent(svc, pkg, act, evType, evTexts, evCd, srcNull, rootKind, texts.size());
            onAliEvent(svc, pkg, act, gen, texts, rootKind, start);
        } else {
            dispatch(svc, pkg, act, texts, rootKind, 0, start);
        }
    }

    private void onAliEvent(
            RstarAccessibilityService svc,
            String pkg,
            String act,
            int gen,
            ArrayList<String> texts,
            String rootKind,
            long start) {
        Pending p = pending.get(pkg);
        if (p == null || p.gen != gen) {
            Pending fresh = new Pending(act, gen, start);
            pending.put(pkg, fresh);
            Handler w = worker;
            if (w != null) {
                w.postDelayed(() -> flushAli(svc, pkg, fresh), ALI_FIRST_DELAY_MS);
            }
            p = fresh;
        }
        p.lastCount = texts.size();
        p.lastTexts = new ArrayList<>(texts);
        p.rootKind = rootKind;
    }

    private void flushAli(RstarAccessibilityService svc, String pkg, Pending expected) {
        // 定时器绑定具体 Pending：页面已切换/被替换时旧定时器直接失效，
        // 不能按“当前 gen”判断（那会把新页面的缓冲提前 flush）。
        if (pending.get(pkg) != expected) {
            return;
        }
        Pending p = expected;
        Handler w = worker;
        if (w == null) {
            return;
        }
        ArrayList<String> texts = new ArrayList<>();
        AccessibilityNodeInfo root = null;
        try {
            root = svc.getRootInActiveWindow();
            if (root != null) {
                CharSequence pk = root.getPackageName();
                if (pk == null || pkg.contentEquals(pk)) {
                    AccessibilityTexts.collect(root, texts, 0);
                }
            }
        } catch (RuntimeException e) {
            // 用缓冲文本兜底
        } finally {
            recycle(root);
        }
        if (texts.isEmpty()) {
            texts = p.lastTexts;
        }
        long elapsed = SystemClock.uptimeMillis() - p.firstMs;
        boolean stable = texts.size() == p.lastCount;
        if (!stable && elapsed < ALI_MAX_WAIT_MS && p.attempts < 3) {
            p.lastCount = texts.size();
            p.lastTexts = new ArrayList<>(texts);
            p.attempts++;
            w.postDelayed(() -> flushAli(svc, pkg, p), ALI_RETRY_DELAY_MS);
            return;
        }
        pending.remove(pkg);
        int code = dispatch(svc, pkg, p.activity, texts, p.rootKind, p.attempts, p.firstMs);
        // 只有未识别值得重试：已入账/草稿/判重/禁用再试一次都不会改变结果。
        if (code == AutoResult.NOT_RECOGNIZED && elapsed < ALI_MAX_WAIT_MS && p.attempts < 3) {
            p.attempts++;
            // 期间可能已有新页面事件创建了新的 Pending：不要覆盖、也不重复排定时器。
            if (pending.putIfAbsent(pkg, p) == null) {
                w.postDelayed(() -> flushAli(svc, pkg, p), 500);
            }
        }
    }

    private int dispatch(
            RstarAccessibilityService svc,
            String pkg,
            String act,
            List<String> texts,
            String rootKind,
            int retry,
            long startMs) {
        if (AutoPrefs.paused(svc)) {
            // 暂停只挡新识别；返回本地哨兵而不是 NOT_RECOGNIZED，避免支付宝缓冲重试。
            DiagLog.line(svc, "auto paused, skip pkg=" + pkg);
            return DISPATCH_PAUSED;
        }
        long ms = SystemClock.uptimeMillis() - startMs;
        if (texts.isEmpty()) {
            noteResult(pkg, AutoResult.NOT_RECOGNIZED);
            logDiag(svc, pkg, act, 0, rootKind, retry, AutoResult.NOT_RECOGNIZED, ms, texts);
            return AutoResult.NOT_RECOGNIZED;
        }
        AppVersion.Version version = AppVersion.lookup(svc, pkg);
        long nowMs = System.currentTimeMillis();
        int hour = Calendar.getInstance().get(Calendar.HOUR_OF_DAY);
        String[] payload = texts.toArray(new String[0]);
        int code = AutoResult.NOT_RECOGNIZED;
        try {
            code = svc.nativeOnEvent(
                    pkg, act, version.versionName, version.versionCode, nowMs, hour, payload);
        } catch (RuntimeException e) {
            Log.w(TAG, "nativeOnEvent failed pkg=" + pkg, e);
        }
        logDiag(svc, pkg, act, texts.size(), rootKind, retry, code, ms, texts);
        noteResult(pkg, code);
        return code;
    }

    /**
     * 只有支付宝需要首事件缓冲：它的支付页会先给出半截节点树，600ms 后才是完整页面；
     * 其它应用走即时 dispatch，套用这段延迟只会把首事件推迟到页面切换之后。
     */
    private static boolean isAli(String pkg) {
        return "com.eg.android.AlipayGphone".equals(pkg);
    }

    /** 微信红包页面：需要更深采集（金额/状态节点在默认深度之外）。 */
    static boolean isWechatLuckyMoney(String pkg, String act) {
        return "com.tencent.mm".equals(pkg)
                && act != null
                && act.startsWith("com.tencent.mm.plugin.luckymoney.");
    }

    private static String safeClassName(AccessibilityEvent ev) {
        try {
            CharSequence c = ev.getClassName();
            return c == null ? "" : c.toString();
        } catch (RuntimeException e) {
            return "";
        }
    }

    /**
     * 是否是真正的 Activity 类名（而不是事件里的 View/弹窗类名）。
     *
     * <p>不能只看“有包名”：WeChat 的 RecyclerView 也是 com.tencent.mm.*。
     * 这里排除框架包与常见 View 后缀；误判最多是少缓存一次，下一页状态变化会补上。
     */
    static boolean looksLikeActivity(String cls) {
        if (cls == null || cls.isEmpty() || cls.indexOf('.') <= 0) {
            return false;
        }
        if (cls.startsWith("android.")
                || cls.startsWith("androidx.")
                || cls.startsWith("android.support.")
                || cls.startsWith("com.android.")
                || cls.startsWith("com.miui.")) {
            return false;
        }
        if (cls.contains(".widget.")) {
            return false;
        }
        String simple = cls.substring(cls.lastIndexOf('.') + 1);
        return !(simple.endsWith("Layout")
                || simple.endsWith("View")
                || simple.endsWith("ViewGroup")
                || simple.endsWith("Dialog")
                || simple.endsWith("PopupWindow")
                || simple.endsWith("Adapter"));
    }

    private static String keywordHits(List<String> texts) {
        StringBuilder sb = new StringBuilder();
        for (String k : KEYWORDS) {
            for (String t : texts) {
                if (t.contains(k)) {
                    if (sb.length() > 0) {
                        sb.append(',');
                    }
                    sb.append(k);
                    break;
                }
            }
        }
        return sb.toString();
    }

    /** 只打印计数/命中，绝不打印原始文本。 */
    private static void logDiag(
            RstarAccessibilityService svc,
            String pkg,
            String act,
            int n,
            String root,
            int retry,
            int result,
            long ms,
            List<String> texts) {
        String msg =
                "v=1|pkg="
                        + pkg
                        + "|act="
                        + act
                        + "|n="
                        + n
                        + "|root="
                        + root
                        + "|retry="
                        + retry
                        + "|result="
                        + result
                        + "|ms="
                        + ms
                        + "|kw="
                        + keywordHits(texts);
        Log.i(TAG, msg);
        DiagLog.line(svc, msg);
    }

    /**
     * 脱敏诊断统一落点（nativeOnEvent、nativeOnOcr 以及 AutoOcr/AutoOcrTileService 的 OCR 行）。
     *
     * <p>nativeOnEvent 行只含账本 id、分类/账户名与命中 id，不含昵称或页面原文；
     * OCR 行只含数值/枚举/包名/窗口结构白名单字段，不含页面正文与标题原文；写入与
     * `logDiag` 相同的 logcat 标签和 rstar_diag.log，不改变已有行格式。
     */
    static void diagResolution(android.content.Context ctx, String msg) {
        if (msg == null) {
            return;
        }
        Log.i(TAG, msg);
        DiagLog.line(ctx, msg);
    }

    private static void recycle(AccessibilityNodeInfo n) {
        if (n == null) {
            return;
        }
        try {
            n.recycle();
        } catch (RuntimeException e) {
            // 已回收/失效：忽略
        }
    }

    /** 包内只读快照：包名 → 累计统计（按包名排序，便于稳定展示）。 */
    static Map<String, Stats> snapshot() {
        Map<String, Stats> out = new TreeMap<>();
        for (Map.Entry<String, Stat> e : STATS.entrySet()) {
            Stat s = e.getValue();
            out.put(
                    e.getKey(),
                    new Stats(s.events.get(), s.lastEventMs.get(), s.lastResult.get()));
        }
        return out;
    }

    /** 一次事件的观测结果（不可变快照）。 */
    static final class Stats {
        final long events;
        final long lastEventMs;
        final int lastResult;

        Stats(long events, long lastEventMs, int lastResult) {
            this.events = events;
            this.lastEventMs = lastEventMs;
            this.lastResult = lastResult;
        }
    }

    private static void noteEvent(String pkg) {
        Stat s = STATS.computeIfAbsent(pkg, k -> new Stat());
        s.events.incrementAndGet();
        // 展示用墙钟；节流仍用 uptime，两者口径不同不能混用
        s.lastEventMs.set(System.currentTimeMillis());
    }

    private static void noteResult(String pkg, int code) {
        STATS.computeIfAbsent(pkg, k -> new Stat()).lastResult.set(code);
    }

    /** 可变计数器；三个字段各自原子，读写之间不要求整体一致。 */
    private static final class Stat {
        final AtomicLong events = new AtomicLong();
        final AtomicLong lastEventMs = new AtomicLong();
        final AtomicInteger lastResult = new AtomicInteger(-1);
    }

    private static final class Pending {
        final String activity;
        final int gen;
        final long firstMs;
        int attempts;
        int lastCount;
        ArrayList<String> lastTexts = new ArrayList<>();
        String rootKind = "none";

        Pending(String activity, int gen, long firstMs) {
            this.activity = activity;
            this.gen = gen;
            this.firstMs = firstMs;
        }
    }
}
