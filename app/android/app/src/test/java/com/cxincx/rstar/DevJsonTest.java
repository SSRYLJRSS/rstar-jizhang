package com.cxincx.rstar;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.Map;

/** DevJson 纯 JVM 回归：快照用到的类型与转义。 */
public final class DevJsonTest {

    private static int checks = 0;

    private static void check(boolean condition, String message) {
        checks++;
        if (!condition) {
            throw new AssertionError(message);
        }
    }

    public static void main(String[] args) {
        check("null".equals(DevJson.quote(null)), "null quote");
        check("\"a\\\"b\"".equals(DevJson.quote("a\"b")), "quote escape");
        check("\"a\\\\b\"".equals(DevJson.quote("a\\b")), "backslash escape");
        check("\"a\\nb\"".equals(DevJson.quote("a\nb")), "newline escape");
        check("\"\\u0001\"".equals(DevJson.quote("\u0001")), "control char escape");
        check("\"中文\"".equals(DevJson.quote("中文")), "unicode preserved");

        Map<String, Object> root = new LinkedHashMap<>();
        root.put("ok", true);
        root.put("n", 7);
        root.put("text", null);
        root.put("bounds", new int[] {1, 2, 3, 4});
        ArrayList<Object> list = new ArrayList<>();
        list.add("x");
        list.add(false);
        root.put("list", list);
        String json = DevJson.stringify(root);
        check(
                "{\"ok\":true,\"n\":7,\"text\":null,\"bounds\":[1,2,3,4],\"list\":[\"x\",false]}"
                        .equals(json),
                "canonical serialization: " + json);
        System.out.println("DevJsonTest PASS (" + checks + " checks)");
    }
}
