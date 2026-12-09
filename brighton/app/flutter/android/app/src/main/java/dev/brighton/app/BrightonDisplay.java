package dev.brighton.app;

import android.content.Context;
import android.graphics.SurfaceTexture;
import android.view.MotionEvent;
import android.view.Surface;
import android.view.TextureView;
import dev.brighton.BrightonSession;

public final class BrightonDisplay extends TextureView implements TextureView.SurfaceTextureListener {
    private static final int TOUCH_LIMIT = 16;
    private final BrightonSession session;
    private int turns;
    private final double[] touchX = new double[TOUCH_LIMIT];
    private final double[] touchY = new double[TOUCH_LIMIT];
    private int activeTouches;
    private Surface surface;

    public BrightonDisplay(Context context, BrightonSession session) {
        super(context);
        this.session = session;
        setSurfaceTextureListener(this);
    }

    public void rotation(int turns) {
        if (this.turns == turns) return;
        finishTouches();
        this.turns = turns;
    }

    private void bufferSize(SurfaceTexture texture) {
        int panelWidth = session.guest().width, panelHeight = session.guest().height;
        texture.setDefaultBufferSize((turns & 1) == 0 ? panelWidth : panelHeight,
            (turns & 1) == 0 ? panelHeight : panelWidth);
    }

    @Override public void onSurfaceTextureAvailable(SurfaceTexture texture, int width, int height) {
        bufferSize(texture);
        surface = new Surface(texture);
        session.surface(surface);
    }

    @Override public void onSurfaceTextureSizeChanged(SurfaceTexture texture, int width, int height) {}

    @Override public void onSurfaceTextureUpdated(SurfaceTexture texture) {
        // flutter composites the parent view into a texture after the guest swaps buffers
        if (getParent() instanceof android.view.View parent) parent.invalidate();
    }

    @Override public boolean onSurfaceTextureDestroyed(SurfaceTexture texture) {
        dispose();
        return true;
    }

    public void dispose() {
        finishTouches();
        if (surface == null) return;
        session.clearSurface(surface);
        surface.release();
        surface = null;
    }

    private void finishTouches() {
        for (int id = 0; id < TOUCH_LIMIT; id++) {
            if ((activeTouches & (1 << id)) != 0) session.send(2, id, touchX[id], touchY[id], 0);
        }
        activeTouches = 0;
    }

    @Override public boolean onTouchEvent(MotionEvent event) {
        if (surface == null || !session.currentStatus().running) return false;
        int index = event.getActionIndex();
        switch (event.getActionMasked()) {
            case MotionEvent.ACTION_DOWN:
            case MotionEvent.ACTION_POINTER_DOWN:
                sendTouch(event, index, 0);
                break;
            case MotionEvent.ACTION_MOVE:
                for (int i = 0; i < event.getPointerCount(); i++) sendTouch(event, i, 1);
                break;
            case MotionEvent.ACTION_UP:
            case MotionEvent.ACTION_POINTER_UP:
                sendTouch(event, index, 2);
                break;
            case MotionEvent.ACTION_CANCEL:
                finishTouches();
                break;
        }
        return true;
    }

    private static double clamp(double coordinate, int extent) {
        return Math.max(0, Math.min(extent - 1, coordinate));
    }

    private void sendTouch(MotionEvent event, int index, int kind) {
        int id = event.getPointerId(index);
        if (id >= TOUCH_LIMIT || getWidth() == 0 || getHeight() == 0) return;
        int bit = 1 << id;
        if (kind != 0 && (activeTouches & bit) == 0) return;
        int width = session.guest().width;
        int height = session.guest().height;
        double x = (double) event.getX(index) / getWidth();
        double y = (double) event.getY(index) / getHeight();
        touchX[id] = clamp((turns == 1 ? 1 - y : turns == 2 ? 1 - x : turns == 3 ? y : x) * width, width);
        touchY[id] = clamp((turns == 1 ? x : turns == 2 ? 1 - y : turns == 3 ? 1 - x : y) * height, height);
        session.send(kind, id, touchX[id], touchY[id], 0);
        if (kind == 0) activeTouches |= bit;
        if (kind == 2) activeTouches &= ~bit;
    }
}
