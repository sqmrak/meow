package dev.brighton;

final class BrightonLog {
    static final int CAPACITY = 32768;
    private final StringBuilder text = new StringBuilder();
    void append(String message) {
        if (message == null || message.isEmpty()) return;
        text.append(message);
        if (text.charAt(text.length() - 1) != '\n') text.append('\n');
        if (text.length() > CAPACITY) {
            int start = text.length() - CAPACITY;
            int newline = text.indexOf("\n", start);
            text.delete(0, newline >= 0 ? newline + 1 : start);
        }
    }
    @Override public String toString() { return text.toString(); }
}
