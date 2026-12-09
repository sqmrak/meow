package dev.brighton;

import android.media.AudioAttributes;
import android.media.AudioFormat;
import android.media.AudioTrack;
import android.util.Log;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.concurrent.Executor;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.ScheduledFuture;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.ExecutionException;
import java.util.function.Consumer;

final class BrightonAudio {
    /* ios sounds mix with android music without taking its audio focus */
    private final AudioAttributes attributes = new AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_GAME).setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build();
    private final ByteBuffer buffer = ByteBuffer.allocateDirect(8192 * 4).order(ByteOrder.nativeOrder());
    private final float[] samples = new float[8192];
    private final long[] values = new long[3];
    /* samples the ios produced that the host queue had no room for, all runs since the process started */
    private volatile long dropped;
    private final BrightonAudioPacer pacer = new BrightonAudioPacer();
    /* underruns of tracks already released, the live track reports its own */
    private volatile long underrunsBefore;
    private volatile int underrunsNow;
    private AudioTrack track;
    private long framesWritten;
    private int rate, count, offset;
    private boolean active;
    private final ScheduledExecutorService output = Executors.newSingleThreadScheduledExecutor(task -> new Thread(task, "brighton-audio"));
    private final Consumer<RuntimeException> report;
    private ScheduledFuture<?> pulse;
    private long token;

    BrightonAudio(Executor worker, Consumer<RuntimeException> failure) {
        report = error -> worker.execute(() -> failure.accept(error));
    }

    void start(long sessionToken) {
        invoke(() -> {
            token = sessionToken;
            active = true;
            if (pulse == null) pulse = output.schedule(this::tick, 0, TimeUnit.MILLISECONDS);
        });
    }

    private void tick() {
        pulse = null;
        try {
            if (!active) return;
            if (offset == count) {
                int ready = BrightonNative.waitAudio(token, 250);
                if (ready < 0) throw new IllegalStateException("Ожидание PCM гостя: " + ready);
                if (ready == 0) { pulse = output.schedule(this::tick, 0, TimeUnit.MILLISECONDS); return; }
            }
            pump(token);
            if (active) pulse = output.schedule(this::tick, offset < count ? 5 : 0, TimeUnit.MILLISECONDS);
        } catch (RuntimeException | LinkageError error) {
            fail(error instanceof RuntimeException ? (RuntimeException)error : new IllegalStateException("Ошибка native audio", error));
        }
    }

    private void fail(RuntimeException error) {
        try { end(); }
        catch (RuntimeException cleanup) { error.addSuppressed(cleanup); }
        report.accept(error);
    }

    private void invoke(Runnable action) {
        try { output.submit(action).get(); }
        catch (InterruptedException error) {
            Thread.currentThread().interrupt();
            throw new IllegalStateException("Ожидание аудиопотока прервано", error);
        } catch (ExecutionException error) {
            Throwable cause = error.getCause();
            if (cause instanceof RuntimeException) throw (RuntimeException)cause;
            throw new IllegalStateException("Ошибка аудиопотока", cause);
        }
    }

    private void pump(long token) {
        if (offset == count) {
            int result = BrightonNative.audio(token, buffer, values);
            if (result != 0) throw new IllegalStateException("Ошибка PCM гостя: " + result);
            if (values[2] != 0) { dropped += values[2]; Log.w("Brighton", "ios audio queue dropped " + values[2] + " samples"); }
            count = (int)values[1];
            offset = 0;
            if (count == 0) return;
            if (!active) { count = 0; return; }
            int sampleRate = (int)values[0];
            if (track == null || rate != sampleRate) {
                releaseTrack();
                int minimum = AudioTrack.getMinBufferSize(sampleRate, AudioFormat.CHANNEL_OUT_STEREO,
                    AudioFormat.ENCODING_PCM_FLOAT);
                if (minimum <= 0) throw new IllegalStateException("AudioTrack не поддерживает частоту " + sampleRate);
                track = new AudioTrack.Builder().setAudioAttributes(attributes)
                    .setAudioFormat(new AudioFormat.Builder().setSampleRate(sampleRate)
                        .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO).setEncoding(AudioFormat.ENCODING_PCM_FLOAT).build())
                    .setTransferMode(AudioTrack.MODE_STREAM).setBufferSizeInBytes(Math.max(minimum * 2, sampleRate / 4 * 8)).build();
                if (track.getState() != AudioTrack.STATE_INITIALIZED) throw new IllegalStateException("AudioTrack не инициализирован");
                rate = sampleRate;
                framesWritten = 0;
                pacer.reset();
                track.play();
                Log.i("Brighton", "ios audio: " + rate + " Hz, stereo float PCM");
            }
            buffer.asFloatBuffer().get(samples, 0, count);
        }
        int accepted = track.write(samples, offset, count - offset, AudioTrack.WRITE_NON_BLOCKING);
        if (accepted < 0) throw new IllegalStateException("Запись AudioTrack: " + accepted);
        offset += accepted;
        framesWritten += accepted / 2;
        /* the head is a 32 bit frame counter that wraps */
        long queued = framesWritten - (track.getPlaybackHeadPosition() & 0xFFFFFFFFL);
        if (track.setPlaybackRate(pacer.next(queued, rate)) < 0) throw new IllegalStateException("Скорость AudioTrack");
        underrunsNow = track.getUnderrunCount();
    }

    private void releaseTrack() {
        if (track == null) return;
        underrunsBefore += track.getUnderrunCount();
        underrunsNow = 0;
        track.release();
        track = null;
    }

    long dropped() { return dropped; }
    long underruns() { return underrunsBefore + underrunsNow; }

    void stop() {
        invoke(this::end);
    }
    private void end() {
        active = false;
        if (pulse != null) { pulse.cancel(false); pulse = null; }
        count = offset = 0;
        releaseTrack();
    }
}
