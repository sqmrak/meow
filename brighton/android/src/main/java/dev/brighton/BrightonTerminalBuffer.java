package dev.brighton;

import java.nio.charset.StandardCharsets;
import java.util.ArrayDeque;
import java.util.Arrays;

/* screen model of an xterm compatible terminal for the ios shell: cursor
   movement, erase, scroll regions, sgr colors, the alternate screen that vi
   and top switch to, and dec line drawing for ncurses frames. wide
   characters take one cell. every method that touches the grid is
   synchronized, so the reader thread can feed while the view draws */
final class BrightonTerminalBuffer {
    interface Reply { void send(byte[] bytes); }

    /* color value meaning the theme foreground or background */
    static final int DEFAULT = 0;
    static final int BOLD = 1, UNDERLINE = 2, REVERSE = 4, ITALIC = 8, DIM = 16, STRIKE = 32;
    static final int SCROLLBACK = 2000;
    private static final int MAX_PARAMETER = 65535, PARAMETERS = 16, STRING_LIMIT = 1024;
    private static final int GROUND = 0, ESCAPE = 1, CSI = 2, OSC = 3, STRING = 4, DESIGNATE = 5, STRING_ESCAPE = 6;
    private static final int[] ANSI = {
        0xFF000000, 0xFFCD3131, 0xFF0DBC79, 0xFFE5E510, 0xFF2472C8, 0xFFBC3FBC, 0xFF11A8CD, 0xFFE5E5E5,
        0xFF666666, 0xFFF14C4C, 0xFF23D18B, 0xFFF5F543, 0xFF3B8EEA, 0xFFD670D6, 0xFF29B8DB, 0xFFFFFFFF};
    /* dec special graphics for the bytes 0x60 to 0x7e */
    private static final char[] LINE_DRAWING = "◆▒␉␌␍␊°±␤␋┘┐┌└┼⎺⎻─⎼⎽├┤┴┬│≤≥π≠£·".toCharArray();

    private static final class Screen {
        final int[] ch, fg, bg, flags;
        Screen(int cells) {
            ch = new int[cells]; fg = new int[cells]; bg = new int[cells]; flags = new int[cells];
            Arrays.fill(ch, ' ');
        }
    }

    private static final class Line {
        final int[] ch, fg, bg, flags;
        Line(Screen screen, int row, int cols) {
            ch = Arrays.copyOfRange(screen.ch, row * cols, row * cols + cols);
            fg = Arrays.copyOfRange(screen.fg, row * cols, row * cols + cols);
            bg = Arrays.copyOfRange(screen.bg, row * cols, row * cols + cols);
            flags = Arrays.copyOfRange(screen.flags, row * cols, row * cols + cols);
        }
    }

    private final Reply reply;
    private final ArrayDeque<Line> scrollback = new ArrayDeque<>();
    private int cols, rows;
    private Screen main, alt, screen;
    private boolean alternate;
    private int cx, cy, top, bottom;
    private boolean wrapNext;
    private int fg = DEFAULT, bg = DEFAULT, flags;
    private boolean drawing;
    private int savedX, savedY, savedFg, savedBg, savedFlags;
    private boolean savedDrawing;
    private boolean autowrap = true, insert, applicationCursor, bracketedPaste, cursorVisible = true;
    private String title = "";

    private int state = GROUND;
    private boolean stringIsOsc, designateG0;
    private final int[] params = new int[PARAMETERS];
    private int paramCount;
    private boolean paramSeen, privateMode, intermediateSeen;
    private int utf8Left, utf8Value;
    private final StringBuilder text = new StringBuilder();

    BrightonTerminalBuffer(int cols, int rows, Reply reply) {
        if (cols < 1 || rows < 1) throw new IllegalArgumentException("terminal size " + cols + "x" + rows);
        this.cols = cols;
        this.rows = rows;
        this.reply = reply;
        main = new Screen(cols * rows);
        alt = new Screen(cols * rows);
        screen = main;
        bottom = rows - 1;
    }

    synchronized int cols() { return cols; }
    synchronized int rows() { return rows; }
    synchronized int cursorRow() { return cy; }
    synchronized int cursorColumn() { return cx; }
    synchronized boolean cursorVisible() { return cursorVisible; }
    synchronized boolean applicationCursorKeys() { return applicationCursor; }
    synchronized boolean bracketedPaste() { return bracketedPaste; }
    synchronized String title() { return title; }
    synchronized boolean alternateScreen() { return alternate; }

    /* lines the view can scroll through: the history, then the screen */
    synchronized int scrollbackSize() { return alternate ? 0 : scrollback.size(); }
    synchronized int lineCount() { return scrollbackSize() + rows; }

    private Line history(int line) {
        int index = 0;
        for (Line candidate : scrollback) if (index++ == line) return candidate;
        throw new IndexOutOfBoundsException("history line " + line);
    }

    synchronized int charAt(int line, int column) {
        int history = scrollbackSize();
        if (line >= history) return screen.ch[(line - history) * cols + column];
        Line old = history(line);
        return column < old.ch.length ? old.ch[column] : ' ';
    }

    synchronized int foregroundAt(int line, int column) {
        int history = scrollbackSize();
        if (line >= history) return screen.fg[(line - history) * cols + column];
        Line old = history(line);
        return column < old.fg.length ? old.fg[column] : DEFAULT;
    }

    synchronized int backgroundAt(int line, int column) {
        int history = scrollbackSize();
        if (line >= history) return screen.bg[(line - history) * cols + column];
        Line old = history(line);
        return column < old.bg.length ? old.bg[column] : DEFAULT;
    }

    synchronized int flagsAt(int line, int column) {
        int history = scrollbackSize();
        if (line >= history) return screen.flags[(line - history) * cols + column];
        Line old = history(line);
        return column < old.flags.length ? old.flags[column] : 0;
    }

    /* the text of lines from..to inclusive, without trailing blanks */
    synchronized String text(int from, int to) {
        StringBuilder out = new StringBuilder();
        int last = Math.min(to, lineCount() - 1);
        for (int line = Math.max(from, 0); line <= last; line++) {
            int end = cols;
            while (end > 0 && charAt(line, end - 1) == ' ') end--;
            for (int column = 0; column < end; column++) out.appendCodePoint(charAt(line, column));
            if (line < last) out.append('\n');
        }
        return out.toString();
    }

    synchronized void resize(int newCols, int newRows) {
        if (newCols < 1 || newRows < 1) throw new IllegalArgumentException("terminal size " + newCols + "x" + newRows);
        if (newCols == cols && newRows == rows) return;
        int drop = Math.max(0, cy + 1 - newRows);
        main = resized(main, newCols, newRows, drop, !alternate);
        alt = resized(alt, newCols, newRows, drop, false);
        screen = alternate ? alt : main;
        cols = newCols;
        rows = newRows;
        top = 0;
        bottom = rows - 1;
        cx = Math.min(cx, cols - 1);
        cy = Math.max(0, Math.min(cy - drop, rows - 1));
        wrapNext = false;
    }

    /* keeps the lines nearest the cursor, the rest of a shorter screen goes to the history */
    private Screen resized(Screen old, int newCols, int newRows, int drop, boolean keepHistory) {
        Screen next = new Screen(newCols * newRows);
        if (drop > 0 && keepHistory) for (int row = 0; row < drop; row++) pushHistory(new Line(old, row, cols));
        int copyRows = Math.min(rows - drop, newRows), copyCols = Math.min(cols, newCols);
        for (int row = 0; row < copyRows; row++) {
            int from = (row + drop) * cols, to = row * newCols;
            System.arraycopy(old.ch, from, next.ch, to, copyCols);
            System.arraycopy(old.fg, from, next.fg, to, copyCols);
            System.arraycopy(old.bg, from, next.bg, to, copyCols);
            System.arraycopy(old.flags, from, next.flags, to, copyCols);
        }
        return next;
    }

    private void pushHistory(Line line) {
        if (scrollback.size() == SCROLLBACK) scrollback.removeFirst();
        scrollback.addLast(line);
    }

    synchronized void feed(byte[] data, int offset, int length) {
        if (offset < 0 || length < 0 || offset > data.length - length) throw new IndexOutOfBoundsException();
        for (int i = offset; i < offset + length; i++) accept(data[i] & 0xFF);
    }

    private void accept(int b) {
        if (state == GROUND && b >= 0x80) {
            utf8(b);
            return;
        }
        if (utf8Left != 0) put(0xFFFD);
        utf8Left = 0;
        if (b == 0x18 || b == 0x1A) { state = GROUND; return; }
        if (b == 0x1B && state != STRING && state != OSC) { state = ESCAPE; return; }
        switch (state) {
            case GROUND: ground(b); break;
            case ESCAPE: escape(b); break;
            case CSI: csi(b); break;
            case DESIGNATE: designate(b); break;
            case OSC: case STRING: stringByte(b); break;
            case STRING_ESCAPE:
                if (b == '\\') endString();
                else { state = ESCAPE; escape(b); }
                break;
            default: state = GROUND;
        }
    }

    private void utf8(int b) {
        if ((b & 0xC0) == 0x80) {
            if (utf8Left == 0) { put(0xFFFD); return; }
            utf8Value = utf8Value << 6 | (b & 0x3F);
            if (--utf8Left == 0) put(valid(utf8Value) ? utf8Value : 0xFFFD);
            return;
        }
        if (utf8Left != 0) put(0xFFFD);
        if ((b & 0xE0) == 0xC0) { utf8Left = 1; utf8Value = b & 0x1F; }
        else if ((b & 0xF0) == 0xE0) { utf8Left = 2; utf8Value = b & 0x0F; }
        else if ((b & 0xF8) == 0xF0) { utf8Left = 3; utf8Value = b & 0x07; }
        else { utf8Left = 0; put(0xFFFD); }
    }

    private static boolean valid(int codePoint) {
        return codePoint >= 0x80 && codePoint <= 0x10FFFF && (codePoint < 0xD800 || codePoint > 0xDFFF);
    }

    private void ground(int b) {
        switch (b) {
            case 0x08: if (cx > 0) cx--; wrapNext = false; break;
            case 0x09: tab(); break;
            case 0x0A: case 0x0B: case 0x0C: lineFeed(); break;
            case 0x0D: cx = 0; wrapNext = false; break;
            default: if (b >= 0x20 && b < 0x7F) put(b);
        }
    }

    private void escape(int b) {
        state = GROUND;
        switch (b) {
            case '[': state = CSI; paramCount = 0; paramSeen = false; privateMode = false; intermediateSeen = false;
                Arrays.fill(params, 0); break;
            case ']': state = OSC; text.setLength(0); break;
            case 'P': case 'X': case '^': case '_': state = STRING; text.setLength(0); break;
            case '(': case ')': case '*': case '+': case '#': case '%': state = DESIGNATE; designateG0 = b == '('; break;
            case '7': saveCursor(); break;
            case '8': restoreCursor(); break;
            case 'D': lineFeed(); break;
            case 'E': cx = 0; lineFeed(); break;
            case 'M': reverseIndex(); break;
            case 'c': reset(); break;
            default: break;
        }
    }

    private void designate(int b) {
        state = GROUND;
        if (designateG0) drawing = b == '0';
    }

    private void stringByte(int b) {
        if (b == 0x07 && state == OSC) { endString(); return; }
        if (b == 0x1B) { stringIsOsc = state == OSC; state = STRING_ESCAPE; return; }
        if (text.length() < STRING_LIMIT) text.append((char) b);
    }

    private void endString() {
        boolean osc = state == OSC || (state == STRING_ESCAPE && stringIsOsc);
        String value = text.toString();
        if (osc && (value.startsWith("0;") || value.startsWith("2;")))
            title = new String(value.substring(2).getBytes(StandardCharsets.ISO_8859_1), StandardCharsets.UTF_8);
        state = GROUND;
    }

    private void csi(int b) {
        if (b >= '0' && b <= '9') {
            if (paramCount == 0) paramCount = 1;
            params[paramCount - 1] = Math.min(MAX_PARAMETER, params[paramCount - 1] * 10 + b - '0');
            paramSeen = true;
        } else if (b == ';' || b == ':') {
            if (paramCount == 0) paramCount = 1;
            if (paramCount < PARAMETERS) paramCount++;
            paramSeen = true;
        } else if (b == '?' || b == '>' || b == '<' || b == '=') {
            privateMode = b == '?';
            intermediateSeen |= b != '?';
        } else if (b >= 0x20 && b <= 0x2F) {
            intermediateSeen = true;
        } else if (b >= 0x40 && b <= 0x7E) {
            state = GROUND;
            if (!intermediateSeen) dispatch(b);
            else if (b == 'c' && !privateMode) reply.send("\u001b[>0;0;0c".getBytes(StandardCharsets.US_ASCII));
        } else {
            state = GROUND;
        }
    }

    private int param(int index, int fallback) {
        if (index >= paramCount || (index == 0 && !paramSeen)) return fallback;
        return params[index] == 0 ? fallback : params[index];
    }

    private void dispatch(int command) {
        int n = param(0, 1);
        switch (command) {
            case 'A': cy = Math.max(cy - n, cy >= top ? top : 0); wrapNext = false; break;
            case 'B': cy = Math.min(cy + n, cy <= bottom ? bottom : rows - 1); wrapNext = false; break;
            case 'C': cx = Math.min(cx + n, cols - 1); wrapNext = false; break;
            case 'D': cx = Math.max(cx - n, 0); wrapNext = false; break;
            case 'E': cx = 0; cy = Math.min(cy + n, rows - 1); wrapNext = false; break;
            case 'F': cx = 0; cy = Math.max(cy - n, 0); wrapNext = false; break;
            case 'G': case '`': cx = Math.min(n, cols) - 1; wrapNext = false; break;
            case 'd': cy = Math.min(n, rows) - 1; wrapNext = false; break;
            case 'H': case 'f': cy = Math.min(param(0, 1), rows) - 1; cx = Math.min(param(1, 1), cols) - 1; wrapNext = false; break;
            case 'J': eraseDisplay(paramSeen ? params[0] : 0); break;
            case 'K': eraseLine(paramSeen ? params[0] : 0); break;
            case 'L': insertLines(n); break;
            case 'M': deleteLines(n); break;
            case '@': insertCharacters(n); break;
            case 'P': deleteCharacters(n); break;
            case 'X': eraseCharacters(n); break;
            case 'S': for (int i = 0; i < n; i++) scrollUp(); break;
            case 'T': for (int i = 0; i < n; i++) scrollDown(); break;
            case 'm': sgr(); break;
            case 'r': region(); break;
            case 's': saveCursor(); break;
            case 'u': restoreCursor(); break;
            case 'h': mode(true); break;
            case 'l': mode(false); break;
            case 'n': report(); break;
            case 'c': if (!privateMode) reply.send("\u001b[?1;2c".getBytes(StandardCharsets.US_ASCII)); break;
            default: break;
        }
    }

    private void report() {
        int what = paramSeen ? params[0] : 0;
        if (what == 5) reply.send("\u001b[0n".getBytes(StandardCharsets.US_ASCII));
        else if (what == 6) reply.send(("\u001b[" + (cy + 1) + ";" + (cx + 1) + "R").getBytes(StandardCharsets.US_ASCII));
    }

    private void mode(boolean set) {
        for (int i = 0; i < Math.max(paramCount, 1); i++) {
            int mode = params[i];
            if (!privateMode) {
                if (mode == 4) insert = set;
                continue;
            }
            switch (mode) {
                case 1: applicationCursor = set; break;
                case 7: autowrap = set; break;
                case 25: cursorVisible = set; break;
                case 47: case 1047: switchScreen(set, false); break;
                case 1049: switchScreen(set, true); break;
                case 2004: bracketedPaste = set; break;
                default: break;
            }
        }
    }

    private void switchScreen(boolean toAlternate, boolean saveRestore) {
        if (toAlternate == alternate) return;
        if (toAlternate) {
            if (saveRestore) saveCursor();
            alternate = true;
            screen = alt;
            Arrays.fill(alt.ch, ' ');
            Arrays.fill(alt.fg, DEFAULT);
            Arrays.fill(alt.bg, DEFAULT);
            Arrays.fill(alt.flags, 0);
            top = 0;
            bottom = rows - 1;
        } else {
            alternate = false;
            screen = main;
            top = 0;
            bottom = rows - 1;
            if (saveRestore) restoreCursor();
        }
        wrapNext = false;
    }

    private void saveCursor() {
        savedX = cx; savedY = cy; savedFg = fg; savedBg = bg; savedFlags = flags; savedDrawing = drawing;
    }

    private void restoreCursor() {
        cx = Math.min(savedX, cols - 1); cy = Math.min(savedY, rows - 1);
        fg = savedFg; bg = savedBg; flags = savedFlags; drawing = savedDrawing;
        wrapNext = false;
    }

    synchronized void clear() {
        reset();
        scrollback.clear();
        state = GROUND;
        utf8Left = 0;
        title = "";
        text.setLength(0);
    }

    private void reset() {
        Arrays.fill(main.ch, ' '); Arrays.fill(main.fg, DEFAULT); Arrays.fill(main.bg, DEFAULT); Arrays.fill(main.flags, 0);
        alternate = false;
        screen = main;
        cx = cy = top = 0;
        bottom = rows - 1;
        fg = bg = flags = DEFAULT;
        drawing = false;
        autowrap = true; insert = false; applicationCursor = false; bracketedPaste = false; cursorVisible = true;
        wrapNext = false;
        savedX = savedY = 0; savedFg = savedBg = savedFlags = 0; savedDrawing = false;
    }

    private void region() {
        int first = param(0, 1), last = param(1, rows);
        if (first < last && last <= rows) { top = first - 1; bottom = last - 1; }
        else { top = 0; bottom = rows - 1; }
        cx = 0;
        cy = 0;
        wrapNext = false;
    }

    private void put(int codePoint) {
        if (drawing && codePoint >= 0x60 && codePoint <= 0x7E) codePoint = LINE_DRAWING[codePoint - 0x60];
        if (codePoint >= 0x0300 && codePoint <= 0x036F) return;
        if (wrapNext && autowrap) {
            cx = 0;
            lineFeed();
        }
        wrapNext = false;
        if (insert) insertCharacters(1);
        int cell = cy * cols + cx;
        screen.ch[cell] = codePoint;
        screen.fg[cell] = fg;
        screen.bg[cell] = bg;
        screen.flags[cell] = flags;
        if (cx == cols - 1) wrapNext = true;
        else cx++;
    }

    private void tab() {
        cx = Math.min(((cx / 8) + 1) * 8, cols - 1);
        wrapNext = false;
    }

    private void lineFeed() {
        if (cy == bottom) scrollUp();
        else if (cy < rows - 1) cy++;
    }

    private void reverseIndex() {
        if (cy == top) scrollDown();
        else if (cy > 0) cy--;
    }

    private void clearRow(int row) {
        fill(row * cols, row * cols + cols);
    }

    private void fill(int from, int to) {
        Arrays.fill(screen.ch, from, to, ' ');
        Arrays.fill(screen.fg, from, to, DEFAULT);
        Arrays.fill(screen.bg, from, to, bg);
        Arrays.fill(screen.flags, from, to, 0);
    }

    private void moveRows(int from, int to, int count) {
        int length = count * cols;
        System.arraycopy(screen.ch, from * cols, screen.ch, to * cols, length);
        System.arraycopy(screen.fg, from * cols, screen.fg, to * cols, length);
        System.arraycopy(screen.bg, from * cols, screen.bg, to * cols, length);
        System.arraycopy(screen.flags, from * cols, screen.flags, to * cols, length);
    }

    private void scrollUp() {
        if (!alternate && top == 0 && bottom == rows - 1) pushHistory(new Line(screen, 0, cols));
        moveRows(top + 1, top, bottom - top);
        clearRow(bottom);
    }

    private void scrollDown() {
        moveRows(top, top + 1, bottom - top);
        clearRow(top);
    }

    private void insertLines(int n) {
        if (cy < top || cy > bottom) return;
        n = Math.min(n, bottom - cy + 1);
        moveRows(cy, cy + n, bottom - cy + 1 - n);
        for (int row = cy; row < cy + n; row++) clearRow(row);
        cx = 0;
        wrapNext = false;
    }

    private void deleteLines(int n) {
        if (cy < top || cy > bottom) return;
        n = Math.min(n, bottom - cy + 1);
        moveRows(cy + n, cy, bottom - cy + 1 - n);
        for (int row = bottom - n + 1; row <= bottom; row++) clearRow(row);
        cx = 0;
        wrapNext = false;
    }

    private void insertCharacters(int n) {
        n = Math.min(n, cols - cx);
        int row = cy * cols;
        int length = cols - cx - n;
        System.arraycopy(screen.ch, row + cx, screen.ch, row + cx + n, length);
        System.arraycopy(screen.fg, row + cx, screen.fg, row + cx + n, length);
        System.arraycopy(screen.bg, row + cx, screen.bg, row + cx + n, length);
        System.arraycopy(screen.flags, row + cx, screen.flags, row + cx + n, length);
        fill(row + cx, row + cx + n);
    }

    private void deleteCharacters(int n) {
        n = Math.min(n, cols - cx);
        int row = cy * cols;
        int length = cols - cx - n;
        System.arraycopy(screen.ch, row + cx + n, screen.ch, row + cx, length);
        System.arraycopy(screen.fg, row + cx + n, screen.fg, row + cx, length);
        System.arraycopy(screen.bg, row + cx + n, screen.bg, row + cx, length);
        System.arraycopy(screen.flags, row + cx + n, screen.flags, row + cx, length);
        fill(row + cols - n, row + cols);
    }

    private void eraseCharacters(int n) {
        fill(cy * cols + cx, cy * cols + Math.min(cx + n, cols));
    }

    private void eraseLine(int mode) {
        int row = cy * cols;
        if (mode == 0) fill(row + cx, row + cols);
        else if (mode == 1) fill(row, row + cx + 1);
        else if (mode == 2) fill(row, row + cols);
    }

    private void eraseDisplay(int mode) {
        if (mode == 0) {
            fill(cy * cols + cx, rows * cols);
        } else if (mode == 1) {
            fill(0, cy * cols + cx + 1);
        } else if (mode == 2) {
            fill(0, rows * cols);
        } else if (mode == 3) {
            scrollback.clear();
        }
    }

    private void sgr() {
        if (paramCount == 0) { fg = bg = flags = DEFAULT; return; }
        for (int i = 0; i < paramCount; i++) {
            int code = params[i];
            if (code == 0) { fg = bg = DEFAULT; flags = 0; }
            else if (code == 1) flags |= BOLD;
            else if (code == 2) flags |= DIM;
            else if (code == 3) flags |= ITALIC;
            else if (code == 4) flags |= UNDERLINE;
            else if (code == 7) flags |= REVERSE;
            else if (code == 9) flags |= STRIKE;
            else if (code == 22) flags &= ~(BOLD | DIM);
            else if (code == 23) flags &= ~ITALIC;
            else if (code == 24) flags &= ~UNDERLINE;
            else if (code == 27) flags &= ~REVERSE;
            else if (code == 29) flags &= ~STRIKE;
            else if (code >= 30 && code <= 37) fg = ANSI[code - 30];
            else if (code == 39) fg = DEFAULT;
            else if (code >= 40 && code <= 47) bg = ANSI[code - 40];
            else if (code == 49) bg = DEFAULT;
            else if (code >= 90 && code <= 97) fg = ANSI[code - 90 + 8];
            else if (code >= 100 && code <= 107) bg = ANSI[code - 100 + 8];
            else if (code == 38 || code == 48) {
                int color = DEFAULT, used = 0;
                if (i + 2 < paramCount && params[i + 1] == 5) { color = palette(params[i + 2]); used = 2; }
                else if (i + 4 < paramCount && params[i + 1] == 2) {
                    color = 0xFF000000 | (params[i + 2] & 0xFF) << 16 | (params[i + 3] & 0xFF) << 8 | (params[i + 4] & 0xFF);
                    used = 4;
                }
                if (used == 0) return;
                if (code == 38) fg = color; else bg = color;
                i += used;
            }
        }
    }

    private static int palette(int index) {
        if (index < 16) return ANSI[index];
        if (index < 232) {
            int cube = index - 16;
            int[] level = {0, 95, 135, 175, 215, 255};
            return 0xFF000000 | level[cube / 36] << 16 | level[cube / 6 % 6] << 8 | level[cube % 6];
        }
        int gray = 8 + (Math.min(index, 255) - 232) * 10;
        return 0xFF000000 | gray << 16 | gray << 8 | gray;
    }
}
