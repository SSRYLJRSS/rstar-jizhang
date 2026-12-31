package com.cxincx.rstar;

import java.util.ArrayList;

/** DevEventRing 纯 JVM 回归：容量 20、先进先出淘汰、清空。 */
public final class DevEventRingTest {

    private static int checks = 0;

    private static void check(boolean condition, String message) {
        checks++;
        if (!condition) {
            throw new AssertionError(message);
        }
    }

    private static void keepsLatestTwenty() {
        check(DevCaptureConfig.RING_CAPACITY == 20, "ring capacity constant is 20");
        DevEventRing ring = new DevEventRing(DevCaptureConfig.RING_CAPACITY);
        for (int i = 1; i <= 25; i++) {
            ring.add("event-" + i);
        }
        check(ring.size() == 20, "ring size capped at 20");
        ArrayList<String> events = ring.snapshot();
        check(events.size() == 20, "snapshot size 20");
        check("event-6".equals(events.get(0)), "oldest retained is event-6");
        check("event-25".equals(events.get(19)), "newest retained is event-25");
        for (int i = 0; i < events.size(); i++) {
            check(("event-" + (i + 6)).equals(events.get(i)), "FIFO order at " + i);
        }
    }

    private static void clearAndNull() {
        DevEventRing ring = new DevEventRing(20);
        ring.add(null);
        check(ring.size() == 0, "null event ignored");
        ring.add("a");
        ring.clear();
        check(ring.size() == 0, "clear empties ring");
        check(ring.snapshot().isEmpty(), "snapshot empty after clear");
    }

    public static void main(String[] args) {
        keepsLatestTwenty();
        clearAndNull();
        System.out.println("DevEventRingTest PASS (" + checks + " checks)");
    }
}
