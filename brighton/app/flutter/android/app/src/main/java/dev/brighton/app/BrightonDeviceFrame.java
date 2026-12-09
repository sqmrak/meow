package dev.brighton.app;

import android.content.Context;
import android.graphics.Canvas;
import android.graphics.LinearGradient;
import android.graphics.Paint;
import android.graphics.Path;
import android.graphics.RectF;
import android.graphics.Shader;
import android.view.MotionEvent;
import android.widget.FrameLayout;
import dev.brighton.BrightonSession;

public final class BrightonDeviceFrame extends FrameLayout {
    private final BrightonDisplay display;
    private final BrightonSession session;
    private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private boolean light;
    private BrightonDeviceLayout geometry;
    private boolean immersive;
    private int turns;
    private int[] screen;
    private int held;
    private int pointer = -1;

    public BrightonDeviceFrame(Context context, BrightonSession session) {
        super(context);
        this.session = session;
        geometry = BrightonDeviceLayout.fit(0, 0, session.guest());
        light = context.getSharedPreferences("appearance", 0).getBoolean("light", false);
        setWillNotDraw(false);
        display = new BrightonDisplay(context, session);
        addView(display);
    }

    public void showPreview() {
        display.setVisibility(INVISIBLE);
    }

    public void setLight(boolean light) {
        if (this.light == light) return;
        this.light = light;
        invalidate();
    }

    public void presentation(boolean immersive, int turns) {
        if (this.immersive == immersive && this.turns == turns) return;
        display.rotation(turns);
        if (this.immersive != immersive) {
            releaseButton();
            this.immersive = immersive;
            setWillNotDraw(immersive);
            setBackgroundColor(immersive ? 0xFF000000 : 0x00000000);
        }
        this.turns = turns;
        requestLayout();
    }

    @Override protected void onMeasure(int widthSpec, int heightSpec) {
        int width = MeasureSpec.getSize(widthSpec), height = MeasureSpec.getSize(heightSpec);
        var guest = session.guest();
        geometry = BrightonDeviceLayout.fit(width, height, guest);
        // flutter can briefly keep the old view bounds after changing presentation
        screen = immersive ? BrightonDeviceLayout.fullscreenScreen(width, height, guest, turns) : geometry.screen();
        display.measure(MeasureSpec.makeMeasureSpec(screen[2], MeasureSpec.EXACTLY),
            MeasureSpec.makeMeasureSpec(screen[3], MeasureSpec.EXACTLY));
        setMeasuredDimension(width, height);
    }

    @Override protected void onLayout(boolean changed, int left, int top, int right, int bottom) {
        display.layout(screen[0], screen[1], screen[0] + screen[2], screen[1] + screen[3]);
        // flutter can keep the previous texture bounds when the guest image is idle
        display.postInvalidateOnAnimation();
        postInvalidateOnAnimation();
    }

    @Override protected void onDraw(Canvas canvas) {
        super.onDraw(canvas);
        if (geometry.scale <= 0) return;
        drawBody(canvas);
        paint.setColor(0xFF000000);
        canvas.drawRect(display.getLeft(), display.getTop(), display.getRight(), display.getBottom(), paint);
    }

    private void rounded(Canvas canvas, double left, double top, double right, double bottom,
        double radius, int color) {
        paint.setColor(color);
        canvas.drawRoundRect(new RectF(geometry.x(left), geometry.y(top), geometry.x(right), geometry.y(bottom)),
            (float)(radius * geometry.scale), (float)(radius * geometry.scale), paint);
    }

    private void drawBody(Canvas canvas) {
        if (geometry.ipad) { drawTablet(canvas); return; }
        if (geometry.ipod3) { drawIPod3(canvas); return; }
        float scale = geometry.scale;
        paint.setShader(new LinearGradient(geometry.x(37), 0, geometry.x(47), 0,
            held == 4 ? new int[] {0xFF4B5668, 0xFF9EADCA, 0xFF364252}
                : light ? new int[] {0xFFB9BDC4, 0xFFFFFFFF, 0xFF9DA2AA} : new int[] {0xFF73777C, 0xFFE6E9ED, 0xFF565B62}, null, Shader.TileMode.CLAMP));
        rounded(canvas, 37, -1.4, 47, 1, 0.6, held == 4 ? 0xFF9CA6B8 : 0xFFFFFFFF);
        paint.setShader(null);
        volumeButtons(canvas);
        paint.setShader(new LinearGradient(geometry.left, geometry.top, geometry.x(58.9), geometry.y(111),
            light ? new int[] {0xFFFDFDFE, 0xFFE5E7EB, 0xFFC9CDD4}
                : new int[] {0xFFF4F5F7, 0xFF757C85, 0xFFE1E4E8, 0xFF4D535C, 0xFFD7DADE},
            null, Shader.TileMode.CLAMP));
        rounded(canvas, 0, 0, 58.9, 111, 8.6, 0xFFFFFFFF);
        paint.setShader(null);
        if (!light) rounded(canvas, 0.8, 0.8, 58.1, 110.2, 7.8, 0xFF050608);
        double front = light ? 0.65 : 1.4;
        paint.setShader(new LinearGradient(0, geometry.top, 0, geometry.y(111),
            light ? new int[] {0xFFFFFFFF, 0xFFF6F6F4, 0xFFEAEBEE} : new int[] {0xFF24262A, 0xFF090A0C, 0xFF010203}, null, Shader.TileMode.CLAMP));
        rounded(canvas, front, front, 58.9 - front, 111 - front, 8.6 - front, 0xFFFFFFFF);
        paint.setShader(null);
        paint.setColor(light ? 0xFFB9BDC4 : 0xFF3B3F47);
        canvas.drawCircle(geometry.x(29.45), geometry.y(9), 1.15f * scale, paint);
        paint.setColor(light ? 0xFF3A3F4A : 0xFF050810);
        canvas.drawCircle(geometry.x(29.45), geometry.y(9), 0.8f * scale, paint);
        paint.setColor(0xFF253E60);
        canvas.drawCircle(geometry.x(29.2), geometry.y(8.8), 0.25f * scale, paint);
        drawHome(canvas);
    }

    private void drawHome(Canvas canvas) {
        float scale = geometry.scale;
        float hx = geometry.homeX(), hy = geometry.homeY(), radius = geometry.homeRadius();
        paint.setColor(held == 3 ? 0xFF828C9C : light ? 0xFFC4C8CF : 0xFF42464D);
        canvas.drawCircle(hx, hy, radius, paint);
        paint.setShader(new LinearGradient(hx, hy - radius, hx, hy + radius,
            held == 3 ? (light ? 0xFFDADDE3 : 0xFF353B45) : (light ? 0xFFFFFFFF : 0xFF08090B),
            light ? 0xFFF0F1F4 : 0xFF22252B, Shader.TileMode.CLAMP));
        canvas.drawCircle(hx, hy, radius - 0.35f * scale, paint);
        paint.setShader(null);
        paint.setColor(light ? (session.currentStatus().running ? 0xFF7C828C : 0xFFA9ADB5) : (session.currentStatus().running ? 0xFF9DA1A8 : 0xFF62666D));
        paint.setStyle(Paint.Style.STROKE);
        paint.setStrokeWidth(0.35f * scale);
        float half = 1.8f * scale;
        canvas.drawRoundRect(new RectF(hx - half, hy - half, hx + half, hy + half),
            0.65f * scale, 0.65f * scale, paint);
        paint.setStyle(Paint.Style.FILL);
    }

    /* the 3rd generation: a polished steel rim, a thin black gap, then the glossy front. the front is
       black, or white in the light theme with the black glass window of a white phone around the panel */
    private void drawIPod3(Canvas canvas) {
        double width = geometry.bodyWidth, height = geometry.bodyHeight, corner = BrightonDeviceLayout.IPOD3_CORNER;
        double sleep = BrightonDeviceLayout.IPOD3_SLEEP_LEFT, sleepRight = sleep + BrightonDeviceLayout.SLEEP_WIDTH;
        paint.setShader(new LinearGradient(geometry.x(sleep), 0, geometry.x(sleepRight), 0,
            held == 4 ? new int[] {0xFF4B5668, 0xFF9EADCA, 0xFF364252} : new int[] {0xFF8D939B, 0xFFF4F5F7, 0xFF6B7179}, null, Shader.TileMode.CLAMP));
        rounded(canvas, sleep, -1.3, sleepRight, 1.2, 0.6, 0xFFFFFFFF);
        paint.setShader(new LinearGradient(geometry.left, geometry.top, geometry.x(width), geometry.y(height),
            light ? new int[] {0xFFFDFDFE, 0xFFE5E7EB, 0xFFC9CDD4}
                : new int[] {0xFFFAFAFB, 0xFF8A9098, 0xFFEBEDF0, 0xFF565C65, 0xFFE0E3E7, 0xFF9CA2AA},
            null, Shader.TileMode.CLAMP));
        rounded(canvas, 0, 0, width, height, corner, 0xFFFFFFFF);
        paint.setShader(null);
        if (!light) rounded(canvas, 0.7, 0.7, width - 0.7, height - 0.7, corner - 0.7, 0xFF050608);
        double front = light ? 0.65 : 1.2;
        paint.setShader(new LinearGradient(0, geometry.y(front), 0, geometry.y(height - front),
            light ? new int[] {0xFFFFFFFF, 0xFFF5F5F3, 0xFFE4E5E8} : new int[] {0xFF2D2F34, 0xFF0D0E10, 0xFF030304}, null, Shader.TileMode.CLAMP));
        rounded(canvas, front, front, width - front, height - front, corner - front, 0xFFFFFFFF);
        paint.setShader(null);
        /* the gloss of the glass lies on the upper left of the front, the panel is drawn over it */
        Path glass = new Path();
        float round = (float)((corner - front) * geometry.scale);
        glass.addRoundRect(new RectF(geometry.x(front), geometry.y(front), geometry.x(width - front), geometry.y(height - front)),
            round, round, Path.Direction.CW);
        canvas.save();
        canvas.clipPath(glass);
        Path streak = new Path();
        streak.moveTo(geometry.x(front), geometry.y(front));
        streak.lineTo(geometry.x(width * 0.8), geometry.y(front));
        streak.lineTo(geometry.x(front), geometry.y(height * 0.46));
        streak.close();
        paint.setShader(new LinearGradient(geometry.x(front), geometry.y(front), geometry.x(width * 0.4), geometry.y(height * 0.2),
            light ? 0xB0FFFFFF : 0x30FFFFFF, 0x00FFFFFF, Shader.TileMode.CLAMP));
        canvas.drawPath(streak, paint);
        paint.setShader(null);
        canvas.restore();
        double panelLeft = (width - geometry.screenWidth) / 2, panelRight = panelLeft + geometry.screenWidth;
        double panelTop = geometry.screenTop, panelBottom = panelTop + geometry.screenHeight, pad = 0.5;
        rounded(canvas, panelLeft - pad, panelTop - pad, panelRight + pad, panelBottom + pad, 0.5, light ? 0xFFB6BAC1 : 0xFF2B2E33);
        rounded(canvas, panelLeft - pad + 0.2, panelTop - pad + 0.2, panelRight + pad - 0.2, panelBottom + pad - 0.2, 0.3, 0xFF000000);
        drawHome(canvas);
    }

    private void drawTablet(Canvas canvas) {
        double width = geometry.bodyWidth, height = geometry.bodyHeight;
        double sleep = width - 26;
        rounded(canvas, sleep, -BrightonDeviceLayout.SLEEP_HEIGHT, sleep + BrightonDeviceLayout.SLEEP_WIDTH, 1, 0.6, held == 4 ? 0xFF828C9C : 0xFFB8BDC6);
        for (int kind = 5; kind <= 6; kind++) {
            double top = kind == 5 ? 38 : 51;
            rounded(canvas, width - 1, top, width + 1.3, top + 11, 1, held == kind ? 0xFF828C9C : 0xFFB8BDC6);
        }
        paint.setShader(new LinearGradient(geometry.left, geometry.top, geometry.x(width), geometry.y(height),
            new int[] {0xFFF4F5F7, 0xFF757C85, 0xFFE1E4E8}, null, Shader.TileMode.CLAMP));
        rounded(canvas, 0, 0, width, height, 10, 0xFFFFFFFF);
        paint.setShader(null);
        rounded(canvas, 1, 1, width - 1, height - 1, 9, 0xFF050608);
        paint.setShader(new LinearGradient(0, geometry.top, 0, geometry.y(height),
            0xFF24262A, 0xFF010203, Shader.TileMode.CLAMP));
        rounded(canvas, 1.5, 1.5, width - 1.5, height - 1.5, 8.5, 0xFFFFFFFF);
        paint.setShader(null);
        float hx = geometry.homeX(), hy = geometry.homeY(), radius = geometry.homeRadius();
        paint.setColor(held == 3 ? 0xFF828C9C : 0xFF42464D);
        canvas.drawCircle(hx, hy, radius, paint);
        paint.setColor(0xFF08090B);
        canvas.drawCircle(hx, hy, radius - 0.35f * geometry.scale, paint);
        paint.setColor(session.currentStatus().running ? 0xFF9DA1A8 : 0xFF62666D);
        paint.setStyle(Paint.Style.STROKE);
        paint.setStrokeWidth(0.35f * geometry.scale);
        float half = 1.8f * geometry.scale;
        canvas.drawRoundRect(new RectF(hx - half, hy - half, hx + half, hy + half), 0.65f * geometry.scale, 0.65f * geometry.scale, paint);
        paint.setStyle(Paint.Style.FILL);
    }

    /* two separate flat buttons like the real ipod touch 4: low metal capsules that barely stand out
       of the edge, with a highlight along the top and a shadow under */
    private void volumeButtons(Canvas canvas) {
        int pressed = held;
        float scale = geometry.scale;
        for (int kind = 5; kind <= 6; kind++) {
            double top = kind == 5 ? BrightonDeviceLayout.VOLUME_UP_TOP : BrightonDeviceLayout.VOLUME_DOWN_TOP;
            boolean down = pressed == kind;
            double bottom = top + BrightonDeviceLayout.VOLUME_HEIGHT, left = down ? -0.6 : -1.3;
            RectF body = new RectF(geometry.x(left), geometry.y(top), geometry.x(1.5), geometry.y(bottom));
            float round = 1.0f * scale;
            paint.setColor(light ? 0x40303642 : 0x80000000);
            canvas.drawRoundRect(new RectF(body.left - 0.2f * scale, body.top + 0.3f * scale, body.right,
                body.bottom + 0.4f * scale), round, round, paint);
            int[] metal = down
                ? (light ? new int[] {0xFFC9CDD4, 0xFFA9AEB6, 0xFF868B94} : new int[] {0xFF6E747D, 0xFF4A4F57, 0xFF30343A})
                : (light ? new int[] {0xFFFFFFFF, 0xFFD3D7DE, 0xFF9CA2AB} : new int[] {0xFFE6E9ED, 0xFF9BA2AC, 0xFF4A4F57});
            paint.setShader(new LinearGradient(0, body.top, 0, body.bottom, metal, new float[] {0f, 0.45f, 1f}, Shader.TileMode.CLAMP));
            canvas.drawRoundRect(body, round, round, paint);
            paint.setShader(null);
            paint.setStyle(Paint.Style.STROKE);
            paint.setStrokeWidth(0.22f * scale);
            paint.setColor(light ? 0xCCFFFFFF : 0x80FFFFFF);
            canvas.drawLine(body.left + round, body.top + 0.2f * scale, body.right, body.top + 0.2f * scale, paint);
            paint.setStyle(Paint.Style.FILL);
        }
    }

    @Override public boolean onTouchEvent(MotionEvent event) {
        if (immersive) return false;
        int action = event.getActionMasked();
        if (action == MotionEvent.ACTION_DOWN && session.currentStatus().running) {
            float x = event.getX(), y = event.getY();
            held = geometry.onHome(x, y) ? 3 : geometry.onSleep(x, y) ? 4 : geometry.volumeButton(x, y);
            if (held == 0) return false;
            pointer = event.getPointerId(0);
            session.buttonFeedback();
            session.send(held, 0, 0, 0, 1);
            invalidate();
            return true;
        }

        if (held == 0) return false;
        if (action == MotionEvent.ACTION_CANCEL || action == MotionEvent.ACTION_UP
            || (action == MotionEvent.ACTION_POINTER_UP && event.getPointerId(event.getActionIndex()) == pointer)) {
            releaseButton();
            if (action == MotionEvent.ACTION_UP) performClick();
        }
        return true;
    }

    @Override public boolean performClick() {
        return super.performClick();
    }

    private void releaseButton() {
        if (held == 0) return;
        session.send(held, 0, 0, 0, 0);
        held = 0;
        pointer = -1;
        invalidate();
    }

    @Override protected void onDetachedFromWindow() {
        releaseButton();
        super.onDetachedFromWindow();
    }

    public void dispose() {
        releaseButton();
        display.dispose();
    }
}
