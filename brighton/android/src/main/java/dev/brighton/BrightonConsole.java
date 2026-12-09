package dev.brighton;

import java.util.ArrayDeque;

/* the ios kernel's messages as a boot screen shows them: the newest lines,
   without brighton's own diagnostics, which stay in the log panel */
final class BrightonConsole {
    private final int capacity;
    private final ArrayDeque<String> lines = new ArrayDeque<>();
    private String partial = "";

    private static final int MAXIMUM_LINE = 4096;
    private boolean truncated;

    BrightonConsole(int capacity) {
        if (capacity < 1) throw new IllegalArgumentException("console capacity must be positive");
        this.capacity = capacity;
    }

    void append(String received) {
        if (received == null || received.isEmpty()) return;
        int start = 0;
        while (start < received.length()) {
            int end = received.indexOf('\n', start);
            int limit = end < 0 ? received.length() : end;
            int count = Math.min(MAXIMUM_LINE - partial.length(), limit - start);
            partial += received.substring(start, start + count);
            if (count < limit - start) truncated = true;
            if (end < 0) break;
            add(partial + (truncated ? " [truncated]" : ""));
            partial = "";
            truncated = false;
            start = end + 1;
        }
    }

    private void add(String line) {
        if (line.isEmpty() || line.startsWith("[brighton]")) return;
        lines.addLast(line);
        while (lines.size() > capacity) lines.removeFirst();
    }

    void clear() {
        lines.clear();
        partial = "";
        truncated = false;
    }

    @Override public String toString() { return String.join("\n", lines); }
}
