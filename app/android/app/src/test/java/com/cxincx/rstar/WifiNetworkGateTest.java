package com.cxincx.rstar;

/**
 * {@link WifiNetworkGate} 纯 JVM 回归（无 Android 运行时/JUnit 依赖）。
 *
 * <pre>
 * javac -d out WifiNetworkGate.java WifiNetworkGateTest.java
 * java -cp out com.cxincx.rstar.WifiNetworkGateTest
 * </pre>
 */
public final class WifiNetworkGateTest {

    private static int checks = 0;

    private static void check(boolean condition, String message) {
        checks++;
        if (!condition) {
            throw new AssertionError(message);
        }
    }

    public static void main(String[] args) {
        check(WifiNetworkGate.isUnmetered(24, true, true, true), "wifi+notMetered => true");
        check(!WifiNetworkGate.isUnmetered(24, true, true, false), "wifi+metered => false");
        check(!WifiNetworkGate.isUnmetered(24, true, false, true), "cellular+notMetered => false");
        check(!WifiNetworkGate.isUnmetered(24, true, false, false), "cellular+metered => false");
        check(!WifiNetworkGate.isUnmetered(24, false, true, true), "no active network => false");
        check(!WifiNetworkGate.isUnmetered(24, false, false, false), "no network => false");
        check(!WifiNetworkGate.isUnmetered(23, true, true, true), "below API 24 => false");
        check(!WifiNetworkGate.isUnmetered(0, true, true, true), "unknown API => false");
        System.out.println("WifiNetworkGateTest OK (" + checks + " checks)");
    }
}
