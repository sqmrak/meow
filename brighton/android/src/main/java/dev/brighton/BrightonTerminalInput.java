package dev.brighton;

import java.nio.charset.StandardCharsets;

/* what a key sends to the ios shell. key codes are android.view.KeyEvent
   values, spelled as numbers so the encoding runs in host tests */
final class BrightonTerminalInput {
    static final int ENTER = 66, TAB = 61, DEL = 67, FORWARD_DEL = 112, ESCAPE = 111, INSERT = 124,
        DPAD_UP = 19, DPAD_DOWN = 20, DPAD_LEFT = 21, DPAD_RIGHT = 22,
        HOME = 122, END = 123, PAGE_UP = 92, PAGE_DOWN = 93, F1 = 131, F12 = 142;
    private static final String[] FUNCTION = {"OP", "OQ", "OR", "OS", "[15~", "[17~", "[18~", "[19~", "[20~", "[21~", "[23~", "[24~"};

    private BrightonTerminalInput() {}

    /* null for a key that sends no sequence of its own */
    static byte[] key(int keyCode, boolean applicationCursor) {
        String prefix = applicationCursor ? "\u001bO" : "\u001b[";
        switch (keyCode) {
            case ENTER: return new byte[] {'\r'};
            case TAB: return new byte[] {'\t'};
            case DEL: return new byte[] {0x7F};
            case ESCAPE: return new byte[] {0x1B};
            case FORWARD_DEL: return ascii("\u001b[3~");
            case INSERT: return ascii("\u001b[2~");
            case PAGE_UP: return ascii("\u001b[5~");
            case PAGE_DOWN: return ascii("\u001b[6~");
            case DPAD_UP: return ascii(prefix + "A");
            case DPAD_DOWN: return ascii(prefix + "B");
            case DPAD_RIGHT: return ascii(prefix + "C");
            case DPAD_LEFT: return ascii(prefix + "D");
            case HOME: return ascii(prefix + "H");
            case END: return ascii(prefix + "F");
            default:
                if (keyCode >= F1 && keyCode <= F12) return ascii("\u001b" + FUNCTION[keyCode - F1]);
                return null;
        }
    }

    /* typed text, with control applied to a single character */
    static byte[] text(CharSequence typed, boolean control) {
        if (control && typed.length() == 1) {
            int code = controlCode(typed.charAt(0));
            if (code >= 0) return new byte[] {(byte) code};
        }
        return typed.toString().getBytes(StandardCharsets.UTF_8);
    }

    static int controlCode(char c) {
        if (c >= 'a' && c <= 'z') return c - 'a' + 1;
        if (c >= 'A' && c <= 'Z') return c - 'A' + 1;
        if (c >= '[' && c <= '_') return c - '@';
        if (c == ' ' || c == '@') return 0;
        if (c == '?') return 0x7F;
        return -1;
    }

    /* pasted text, with newlines as the enter key sends them */
    static byte[] paste(String pasted, boolean bracketed) {
        byte[] body = pasted.replace("\r\n", "\r").replace('\n', '\r').getBytes(StandardCharsets.UTF_8);
        if (!bracketed) return body;
        byte[] start = ascii("\u001b[200~"), end = ascii("\u001b[201~");
        byte[] out = new byte[start.length + body.length + end.length];
        System.arraycopy(start, 0, out, 0, start.length);
        System.arraycopy(body, 0, out, start.length, body.length);
        System.arraycopy(end, 0, out, start.length + body.length, end.length);
        return out;
    }

    private static byte[] ascii(String value) {
        return value.getBytes(StandardCharsets.US_ASCII);
    }
}
