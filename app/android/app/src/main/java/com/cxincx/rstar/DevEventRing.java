package com.cxincx.rstar;

import java.util.ArrayDeque;
import java.util.ArrayList;

/**
 * 开发者通道的事件环形队列（纯 Java，纯内存，不落盘）。
 */
final class DevEventRing {

    private final int capacity;
    private final ArrayDeque<String> items;

    DevEventRing(int capacity) {
        this.capacity = Math.max(1, capacity);
        this.items = new ArrayDeque<>(this.capacity);
    }

    synchronized void add(String event) {
        if (event == null) {
            return;
        }
        if (items.size() >= capacity) {
            items.pollFirst();
        }
        items.addLast(event);
    }

    synchronized ArrayList<String> snapshot() {
        return new ArrayList<>(items);
    }

    synchronized int size() {
        return items.size();
    }

    synchronized void clear() {
        items.clear();
    }
}
