package dev.brighton;

import java.io.ByteArrayInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.util.ArrayList;
import java.util.List;

public final class BrightonImportProgressTest {
    private record Sample(long transferred, long length, int percent) {}

    private static void check(boolean value) {
        if (!value) throw new AssertionError();
    }

    public static void main(String[] args) throws IOException {
        List<Sample> samples = new ArrayList<>();
        BrightonImport.Progress progress = (bytes, length, percent) -> samples.add(new Sample(bytes, length, percent));
        try (InputStream stream = BrightonImport.track(new ByteArrayInputStream(new byte[5]), 4, progress)) {
            check(stream.read() == 0);
            check(stream.read(new byte[3]) == 3);
            check(stream.read() == 0);
            check(stream.read() == -1);
        }
        check(samples.equals(List.of(new Sample(1, 4, 25), new Sample(4, 4, 99), new Sample(5, -1, -1))));

        samples.clear();
        try (InputStream stream = BrightonImport.track(new ByteArrayInputStream(new byte[1 << 20]), -1, progress)) {
            byte[] buffer = new byte[1 << 19];
            check(stream.read(buffer) == buffer.length);
            check(samples.isEmpty());
            check(stream.read(buffer) == buffer.length);
            check(stream.read(buffer) == -1);
        }
        check(samples.equals(List.of(new Sample(1 << 20, -1, -1))));
        System.out.println("import progress counts bytes, handles unknown sizes and reserves completion for commit");
    }
}
