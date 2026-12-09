package dev.brighton;

import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;

public final class BrightonTerminalTest {
    private static int failures;
    private static final ByteArrayOutputStream replies = new ByteArrayOutputStream();

    private static void check(boolean condition, String what) {
        if (!condition) { System.err.println("check failed: " + what); failures++; }
    }

    private static BrightonTerminalBuffer terminal(int cols, int rows) {
        replies.reset();
        return new BrightonTerminalBuffer(cols, rows, bytes -> replies.write(bytes, 0, bytes.length));
    }

    private static void feed(BrightonTerminalBuffer buffer, String text) {
        byte[] bytes = text.getBytes(StandardCharsets.UTF_8);
        buffer.feed(bytes, 0, bytes.length);
    }

    private static String row(BrightonTerminalBuffer buffer, int row) {
        return buffer.text(buffer.scrollbackSize() + row, buffer.scrollbackSize() + row);
    }

    static void text() {
        BrightonTerminalBuffer b = terminal(10, 3);
        feed(b, "hello\r\nworld");
        check(row(b, 0).equals("hello") && row(b, 1).equals("world"), "two lines");
        check(b.cursorRow() == 1 && b.cursorColumn() == 5, "cursor after text");
        feed(b, "\b\bXY");
        check(row(b, 1).equals("worXY"), "backspace overwrites: " + row(b, 1));
        feed(b, "\r\tA");
        check(row(b, 1).charAt(8) == 'A', "tab stop at column 8");
        BrightonTerminalBuffer wrapped = terminal(4, 3);
        feed(wrapped, "abcdef");
        check(row(wrapped, 0).equals("abcd") && row(wrapped, 1).equals("ef"), "autowrap");
        feed(wrapped, "\u001b[?7l\r\nxxxxxxx");
        check(row(wrapped, 2).equals("xxxx") && wrapped.cursorColumn() == 3, "autowrap off keeps the last cell: " + row(wrapped, 2));
    }

    static void utf8() {
        BrightonTerminalBuffer b = terminal(10, 2);
        feed(b, "привет € 😀");
        check(row(b, 0).equals("привет € 😀"), "multibyte text: " + row(b, 0));
        BrightonTerminalBuffer split = terminal(10, 2);
        byte[] euro = "€".getBytes(StandardCharsets.UTF_8);
        split.feed(euro, 0, 1);
        split.feed(euro, 1, 2);
        check(row(split, 0).equals("€"), "a character split across reads");
        BrightonTerminalBuffer bad = terminal(10, 2);
        bad.feed(new byte[] {(byte) 0xFF, 'a', (byte) 0xC3, 'b', (byte) 0x80}, 0, 5);
        check(row(bad, 0).equals("�a�b�"), "invalid utf-8 becomes replacement characters: " + row(bad, 0));
    }

    static void cursorAndErase() {
        BrightonTerminalBuffer b = terminal(10, 4);
        feed(b, "\u001b[2;3Hx\u001b[1A\u001b[2Dy\u001b[3B\u001b[5Cz");
        check(row(b, 1).equals("  x") && row(b, 0).equals(" y") && row(b, 3).charAt(7) == 'z', "cursor movement: " + row(b, 0));
        feed(b, "\u001b[2J\u001b[Habc\u001b[K");
        check(row(b, 0).equals("abc") && row(b, 1).isEmpty(), "erase display");
        feed(b, "\u001b[1;2H\u001b[K");
        check(row(b, 0).equals("a"), "erase to end of line");
        feed(b, "\u001b[1;1Hxyz\u001b[1;2H\u001b[1K");
        check(row(b, 0).equals("  z"), "erase to start of line: " + row(b, 0));
        feed(b, "\u001b[1;1H\u001b[2P");
        check(row(b, 0).equals("z"), "delete characters: " + row(b, 0));
        feed(b, "\u001b[1;1H\u001b[2@q");
        check(row(b, 0).equals("q z"), "insert characters: " + row(b, 0));
        feed(b, "\u001b[1;1H\u001b[3X");
        check(row(b, 0).isEmpty(), "erase characters: " + row(b, 0));
        feed(b, "\u001b[999;999H");
        check(b.cursorRow() == 3 && b.cursorColumn() == 9, "cursor clamps to the screen");
    }

    static void scrolling() {
        BrightonTerminalBuffer b = terminal(6, 3);
        feed(b, "one\r\ntwo\r\nthree\r\nfour");
        check(b.scrollbackSize() == 1 && b.text(0, 0).equals("one"), "a scrolled line goes to the history");
        check(row(b, 0).equals("two") && row(b, 2).equals("four"), "screen after scroll");
        feed(b, "\u001b[2;3r\u001b[3;1H\r\nX");
        check(b.scrollbackSize() == 1, "a partial scroll region keeps no history");
        check(row(b, 0).equals("two") && row(b, 1).equals("") == false, "region leaves line 1 alone: " + row(b, 0));
        BrightonTerminalBuffer r = terminal(6, 3);
        feed(r, "a\r\nb\r\nc\u001b[H\u001bMtop");
        check(row(r, 0).equals("top") && row(r, 1).equals("a") && row(r, 2).equals("b"), "reverse index scrolls down");
        BrightonTerminalBuffer l = terminal(6, 4);
        feed(l, "1\r\n2\r\n3\r\n4\u001b[2;1H\u001b[L");
        check(row(l, 0).equals("1") && row(l, 1).isEmpty() && row(l, 2).equals("2") && row(l, 3).equals("3"), "insert line");
        feed(l, "\u001b[1M");
        check(row(l, 1).equals("2") && row(l, 2).equals("3") && row(l, 3).isEmpty(), "delete line");
        BrightonTerminalBuffer history = terminal(4, 2);
        for (int i = 0; i < BrightonTerminalBuffer.SCROLLBACK + 50; i++) feed(history, "x\r\n");
        check(history.scrollbackSize() == BrightonTerminalBuffer.SCROLLBACK, "history is bounded");
    }

    static void colors() {
        BrightonTerminalBuffer b = terminal(10, 2);
        feed(b, "\u001b[1;31mR\u001b[0mN\u001b[38;5;196mP\u001b[48;2;1;2;3mT\u001b[39;49mD\u001b[7mV");
        int line = b.scrollbackSize();
        check(b.foregroundAt(line, 0) == 0xFFCD3131 && (b.flagsAt(line, 0) & BrightonTerminalBuffer.BOLD) != 0, "bold red");
        check(b.foregroundAt(line, 1) == BrightonTerminalBuffer.DEFAULT && b.flagsAt(line, 1) == 0, "reset");
        check(b.foregroundAt(line, 2) == 0xFFFF0000, "256 color cube: " + Integer.toHexString(b.foregroundAt(line, 2)));
        check(b.backgroundAt(line, 3) == 0xFF010203, "true color background");
        check(b.foregroundAt(line, 4) == BrightonTerminalBuffer.DEFAULT && b.backgroundAt(line, 4) == BrightonTerminalBuffer.DEFAULT, "default colors");
        check((b.flagsAt(line, 5) & BrightonTerminalBuffer.REVERSE) != 0, "reverse video");
        feed(b, "\u001b[38;5;250mG");
        check(b.foregroundAt(line, 6) == 0xFFBCBCBC, "gray ramp: " + Integer.toHexString(b.foregroundAt(line, 6)));
    }

    static void screens() {
        BrightonTerminalBuffer b = terminal(10, 3);
        feed(b, "main\u001b[?1049h");
        check(b.alternateScreen() && row(b, 0).isEmpty(), "alternate screen starts empty");
        feed(b, "vi");
        check(b.scrollbackSize() == 0, "no history on the alternate screen");
        feed(b, "\u001b[?1049l");
        check(!b.alternateScreen() && row(b, 0).equals("main") && b.cursorColumn() == 4, "main screen and cursor come back");
        feed(b, "\u001b[?1h\u001b[?2004h\u001b[?25l");
        check(b.applicationCursorKeys() && b.bracketedPaste() && !b.cursorVisible(), "private modes");
        feed(b, "\u001b[?1l\u001b[?2004l\u001b[?25h");
        check(!b.applicationCursorKeys() && !b.bracketedPaste() && b.cursorVisible(), "private modes off");
        feed(b, "\u001b(0lqk\u001b(Bq");
        check(row(b, 0).startsWith("main┌─┐q") || row(b, 0).contains("┌─┐q"), "dec line drawing: " + row(b, 0));
    }

    static void strings() {
        BrightonTerminalBuffer b = terminal(20, 2);
        feed(b, "\u001b]0;ios привет\u0007ok");
        check(b.title().equals("ios привет") && row(b, 0).equals("ok"), "osc title ended by bel: " + b.title());
        feed(b, "\u001b]2;second\u001b\\!");
        check(b.title().equals("second") && row(b, 0).equals("ok!"), "osc title ended by st");
        feed(b, "\u001bPq#0;2;0;0;0\u001b\\?");
        check(row(b, 0).equals("ok!?"), "dcs is skipped");
        StringBuilder huge = new StringBuilder("\u001b]0;");
        for (int i = 0; i < 100000; i++) huge.append('a');
        feed(b, huge + "\u0007z");
        check(b.title().length() <= 1024 && row(b, 0).endsWith("z"), "an oversized title is cut");
    }

    static void replies() {
        BrightonTerminalBuffer b = terminal(10, 5);
        feed(b, "\u001b[3;4H\u001b[6n");
        check(replies.toString().equals("\u001b[3;4R"), "cursor position report: " + replies);
        replies.reset();
        feed(b, "\u001b[c");
        check(replies.toString().equals("\u001b[?1;2c"), "primary device attributes");
        replies.reset();
        feed(b, "\u001b[5n");
        check(replies.toString().equals("\u001b[0n"), "status report");
    }

    static void malformed() {
        BrightonTerminalBuffer b = terminal(10, 3);
        StringBuilder noise = new StringBuilder();
        for (int i = 0; i < 40; i++) noise.append("\u001b[").append(i).append(';');
        feed(b, noise + "m\u001b[999999999999H\u001b[?99999;;;;;;;;;;;;;;;;;;;;;h\u001b[\u0018ok");
        check(row(b, 0).endsWith("ok") || row(b, b.cursorRow()).contains("ok"), "garbage sequences do not break the parser");
        byte[] all = new byte[256];
        for (int i = 0; i < all.length; i++) all[i] = (byte) i;
        for (int round = 0; round < 50; round++) b.feed(all, 0, all.length);
        check(b.cursorRow() >= 0 && b.cursorRow() < 3 && b.cursorColumn() >= 0 && b.cursorColumn() < 10, "cursor stays on the screen");
        try { b.feed(all, 1, 256); check(false, "feed range"); } catch (IndexOutOfBoundsException expected) { }
    }

    static void resizing() {
        BrightonTerminalBuffer b = terminal(10, 4);
        feed(b, "1\r\n2\r\n3\r\n4\r\n5");
        b.resize(6, 3);
        check(b.cols() == 6 && b.rows() == 3 && b.cursorRow() == 2, "new size and cursor");
        check(row(b, 2).equals("5") && row(b, 0).equals("3"), "lines nearest the cursor stay: " + row(b, 0));
        check(b.scrollbackSize() >= 2 && b.text(0, 0).equals("1"), "dropped lines go to the history");
        b.resize(12, 5);
        feed(b, "\r\nabcdefghijkl");
        check(row(b, b.cursorRow()).equals("abcdefghijkl"), "wider screen");
        try { b.resize(0, 5); check(false, "zero columns"); } catch (IllegalArgumentException expected) { }
    }

    static void copy() {
        BrightonTerminalBuffer b = terminal(8, 3);
        feed(b, "ab  \r\n\r\ncd");
        check(b.text(0, 2).equals("ab\n\ncd"), "text drops trailing blanks: " + b.text(0, 2).replace("\n", "|"));
        check(b.text(5, 9).isEmpty() && b.text(-3, 0).equals("ab"), "ranges are clamped");
    }

    static void keys() {
        check(new String(BrightonTerminalInput.key(BrightonTerminalInput.DPAD_UP, false), StandardCharsets.US_ASCII).equals("\u001b[A"), "up");
        check(new String(BrightonTerminalInput.key(BrightonTerminalInput.DPAD_UP, true), StandardCharsets.US_ASCII).equals("\u001bOA"), "application up");
        check(BrightonTerminalInput.key(BrightonTerminalInput.DEL, false)[0] == 0x7F, "backspace sends del");
        check(BrightonTerminalInput.key(BrightonTerminalInput.ENTER, false)[0] == '\r', "enter");
        check(new String(BrightonTerminalInput.key(BrightonTerminalInput.F1 + 4, false), StandardCharsets.US_ASCII).equals("\u001b[15~"), "f5");
        check(new String(BrightonTerminalInput.key(BrightonTerminalInput.F1, false), StandardCharsets.US_ASCII).equals("\u001bOP"), "f1");
        check(BrightonTerminalInput.key(29, false) == null, "a letter key has no sequence of its own");
        check(BrightonTerminalInput.text("c", true)[0] == 3 && BrightonTerminalInput.text("C", true)[0] == 3, "ctrl c");
        check(BrightonTerminalInput.text("[", true)[0] == 27 && BrightonTerminalInput.text(" ", true)[0] == 0, "ctrl [ and ctrl space");
        check(new String(BrightonTerminalInput.text("1", true), StandardCharsets.UTF_8).equals("1"), "ctrl with no code sends the character");
        check(new String(BrightonTerminalInput.text("я", false), StandardCharsets.UTF_8).equals("я"), "utf-8 text");
        check(new String(BrightonTerminalInput.paste("a\nb\r\nc", false), StandardCharsets.UTF_8).equals("a\rb\rc"), "paste newlines");
        check(new String(BrightonTerminalInput.paste("x", true), StandardCharsets.UTF_8).equals("\u001b[200~x\u001b[201~"), "bracketed paste");
    }

    public static void main(String[] args) {
        text();
        utf8();
        cursorAndErase();
        scrolling();
        colors();
        screens();
        strings();
        replies();
        malformed();
        resizing();
        copy();
        keys();
        if (failures != 0) { System.err.println(failures + " terminal checks failed"); System.exit(1); }
        System.out.println("terminal checks passed");
    }
}
