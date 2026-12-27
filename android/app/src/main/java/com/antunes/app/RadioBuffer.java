package com.antunes.app;

import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.List;
import java.util.Deque;
import java.util.LinkedHashSet;
import java.util.function.ToLongFunction;

/** A station supplies batches; only the one selected item is handed to the player. */
final class RadioBuffer<T> {
    private final ToLongFunction<T> id;
    private final Deque<T> pending = new ArrayDeque<>();
    private final LinkedHashSet<Long> recent = new LinkedHashSet<>();
    private final LinkedHashSet<Long> rejected = new LinkedHashSet<>();
    // 只把用户点播的歌放进可见队列，不消耗电台预取。
    final List<T> inserted = new ArrayList<>();
    private boolean playingInsertion;
    private long current;

    boolean playingInsertion() { return playingInsertion; }

    RadioBuffer(ToLongFunction<T> id) { this.id = id; }

    boolean accepts(T item, boolean allowRepeat) {
        long key = id.applyAsLong(item);
        if (key <= 0 || key == current || rejected.contains(key) || (!allowRepeat && recent.contains(key))) return false;
        for (T queued : pending) if (id.applyAsLong(queued) == key) return false;
        return true;
    }

    void offer(T item, boolean allowRepeat) {
        if (pending.size() < 30 && accepts(item, allowRepeat)) pending.addLast(item);
    }

    int pendingCount() { return pending.size(); }

    void filterPending(java.util.function.Predicate<T> allowed) {
        pending.removeIf(item -> !allowed.test(item));
    }

    T peek() { return peek(0); }
    T peek(int offset) {
        if (offset < 0) return null;
        if (offset < inserted.size()) return inserted.get(offset);
        int skip = offset - inserted.size();
        for (T item : pending) if (skip-- == 0) return item;
        return null;
    }

    T next() {
        if (!inserted.isEmpty()) {
            playingInsertion = true;
            return inserted.remove(0);
        }
        T item = pending.pollFirst();
        if (item != null) {
            playingInsertion = false;
            current = id.applyAsLong(item);
            remember(recent, current, 64);
        }
        return item;
    }

    // A style station can replay its original song outside the catalog queue.
    void useSeed() {
        current = 0;
        playingInsertion = false;
    }

    void rejectCurrent() { if (!playingInsertion && current > 0) remember(rejected, current, 256); }

    private static void remember(LinkedHashSet<Long> values, long key, int limit) {
        values.remove(key);
        values.add(key);
        if (values.size() > limit) values.remove(values.iterator().next());
    }
}
