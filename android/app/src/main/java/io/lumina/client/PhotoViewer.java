package io.lumina.client;

import android.app.Dialog;
import android.graphics.*;
import android.view.*;
import android.widget.*;
import androidx.exifinterface.media.ExifInterface;
import java.io.*;
import java.util.List;
import java.util.concurrent.Future;
import static io.lumina.client.Ui.*;

final class PhotoViewer extends Dialog {
    private final MainActivity host;
    private final Server server;
    private final List<Server.Film> photos;
    private final ImageView image;
    private final TextView caption;
    private int index;
    private volatile int revision;
    private Future<?> fetch;
    private okhttp3.Call activeCall;
    private long lastScaleEndMs;

    @android.annotation.SuppressLint("ClickableViewAccessibility")
    PhotoViewer(MainActivity activity, List<Server.Film> list, Server.Film first) {
        super(activity, android.R.style.Theme_Material_NoActionBar);
        host = activity;
        server = host.server;
        photos = list;
        index = list.indexOf(first);
        var ui = host.ui;
        var column = ui.stack(true);
        column.setBackgroundColor(Color.BLACK);
        column.setOnApplyWindowInsetsListener((v,i) -> {
            if (android.os.Build.VERSION.SDK_INT >= 30) {
                var pad = i.getInsets(android.view.WindowInsets.Type.systemBars()
                        | android.view.WindowInsets.Type.displayCutout());
                v.setPadding(pad.left, pad.top, pad.right, pad.bottom);
            } else if (android.os.Build.VERSION.SDK_INT >= 28) {
                var cut = i.getDisplayCutout();
                v.setPadding(Math.max(i.getSystemWindowInsetLeft(), cut == null ? 0 : cut.getSafeInsetLeft()),
                        Math.max(i.getSystemWindowInsetTop(), cut == null ? 0 : cut.getSafeInsetTop()),
                        Math.max(i.getSystemWindowInsetRight(), cut == null ? 0 : cut.getSafeInsetRight()),
                        Math.max(i.getSystemWindowInsetBottom(), cut == null ? 0 : cut.getSafeInsetBottom()));
            } else {
                v.setPadding(i.getSystemWindowInsetLeft(), i.getSystemWindowInsetTop(),
                        i.getSystemWindowInsetRight(), i.getSystemWindowInsetBottom());
            }
            return i;
        });
        var top = ui.stack(false);
        top.addView(ui.button("返回",false,this::dismiss));
        caption = ui.label("",15,TEXT);
        top.addView(caption,flex());
        column.addView(top);
        image = new ImageView(host);
        image.setContentDescription("照片");
        if(host.ui.tv) image.setFocusable(true);
        var viewport = new FrameLayout(host);
        viewport.addView(image);
        column.addView(viewport,fill());
        var tools = ui.stack(false);
        tools.addView(ui.button("上一张",false,() -> move(-1)),flex());
        tools.addView(ui.button("还原",false,() -> zoom(1)),flex());
        tools.addView(ui.button("下一张",false,() -> move(1)),flex());
        column.addView(tools);
        var scale = new ScaleGestureDetector(host,new ScaleGestureDetector.SimpleOnScaleGestureListener() {
            @Override public boolean onScale(ScaleGestureDetector detector) {
                zoom(image.getScaleX()*detector.getScaleFactor());
                return true;
            }
            @Override public void onScaleEnd(ScaleGestureDetector detector) {
                lastScaleEndMs = android.os.SystemClock.uptimeMillis();
            }
        });
        var gestures = new GestureDetector(host,new GestureDetector.SimpleOnGestureListener() {
            @Override public boolean onDown(MotionEvent e) { return true; }
            @Override public boolean onDoubleTap(MotionEvent e) {
                zoom(image.getScaleX() > 1 ? 1 : 2.5f);
                return true;
            }
            @Override public boolean onScroll(MotionEvent a, MotionEvent b, float dx, float dy) {
                if (!scale.isInProgress()) pan(-dx,-dy);
                return true;
            }
            @Override public boolean onFling(MotionEvent a, MotionEvent b, float vx, float vy) {
                boolean recentZoom = android.os.SystemClock.uptimeMillis() - lastScaleEndMs < 350;
                if (!recentZoom && image.getScaleX() <= 1.01f && Math.abs(vx) > Math.max(Math.abs(vy),500))
                    move(vx < 0 ? 1 : -1);
                return true;
            }
        });
        viewport.setOnTouchListener((v,event) -> {
            scale.onTouchEvent(event);
            gestures.onTouchEvent(event);
            return true;
        });
        setContentView(column);
    }

    private void zoom(float level) {
        float z = Math.min(5,Math.max(1,level));
        image.setScaleX(z);
        image.setScaleY(z);
        pan(0,0);
    }

    private void pan(float dx, float dy) {
        float vw = image.getWidth(), vh = image.getHeight();
        float contentW = vw, contentH = vh;
        var d = image.getDrawable();
        if (d != null && d.getIntrinsicWidth() > 0 && d.getIntrinsicHeight() > 0 && vw > 0 && vh > 0) {
            float fit = Math.min(vw / d.getIntrinsicWidth(), vh / d.getIntrinsicHeight());
            contentW = d.getIntrinsicWidth() * fit;
            contentH = d.getIntrinsicHeight() * fit;
        }
        float x = Math.max(0, (contentW * image.getScaleX() - vw) / 2f);
        float y = Math.max(0, (contentH * image.getScaleY() - vh) / 2f);
        image.setTranslationX(Math.max(-x,Math.min(x,image.getTranslationX()+dx)));
        image.setTranslationY(Math.max(-y,Math.min(y,image.getTranslationY()+dy)));
    }

    @Override protected void onStart() {
        super.onStart();
        getWindow().setLayout(FULL,FULL);
        move(0);
        if(host.ui.tv) image.requestFocus();
    }

    private void cancelFetch() {
        okhttp3.Call call = activeCall;
        activeCall = null;
        if (call != null) call.cancel();
        if (fetch != null) fetch.cancel(true);
    }

    @Override public boolean onKeyDown(int code, android.view.KeyEvent event) {
        if (host.ui.tv && (getCurrentFocus()==null || image.hasFocus())) {
            if (code==android.view.KeyEvent.KEYCODE_DPAD_LEFT) { move(-1); return true; }
            if (code==android.view.KeyEvent.KEYCODE_DPAD_RIGHT) { move(1); return true; }
        }
        return super.onKeyDown(code,event);
    }

    private void move(int delta) {
        int ticket = ++revision;
        cancelFetch();
        index = Math.floorMod(index + delta, photos.size());
        var film = photos.get(index);
        zoom(1);
        image.setImageDrawable(null);
        caption.setText("  加载中…");
        String title = "  " + (index+1) + " / " + photos.size() + "   " + film.title;
        // Register on the UI thread before starting the worker so a stale task
        // cannot replace the next photo's cancellation handle.
        var call = server.readCall("photo/" + film.id);
        activeCall = call;
        fetch = host.io.submit(() -> {
            try {
                if (ticket != revision) return;
                byte[] raw = server.bytes(call, 50 << 20);
                if (ticket != revision) return;
                Bitmap bitmap = decode(raw);
                host.runOnUiThread(() -> {
                    if (ticket != revision || server != host.server) {
                        bitmap.recycle();
                        return;
                    }
                    image.setImageBitmap(bitmap);
                    caption.setText(title);
                });
            } catch (IOException | RuntimeException | OutOfMemoryError e) {
                host.runOnUiThread(() -> {
                    if (ticket == revision) caption.setText("  照片过大或无法读取");
                });
            }
        });
    }

    private static Bitmap decode(byte[] bytes) throws IOException {
        var exif = new ExifInterface(new ByteArrayInputStream(bytes));
        boolean flipped = exif.isFlipped();
        int rotation = exif.getRotationDegrees();
        var options = new BitmapFactory.Options();
        options.inJustDecodeBounds = true;
        BitmapFactory.decodeByteArray(bytes,0,bytes.length,options);
        options.inJustDecodeBounds = false;
        options.inSampleSize = 1;
        while (Math.max(options.outWidth,options.outHeight)/options.inSampleSize > 2560)
            options.inSampleSize *= 2;
        Bitmap original = BitmapFactory.decodeByteArray(bytes,0,bytes.length,options);
        if (original == null) throw new IOException();
        if (!flipped && rotation == 0) return original;
        Matrix matrix = new Matrix();
        if (flipped) matrix.setScale(-1,1);
        matrix.postRotate(rotation);
        try {
            Bitmap transformed = Bitmap.createBitmap(original,0,0,original.getWidth(),original.getHeight(),matrix,true);
            if (transformed != original) original.recycle();
            return transformed;
        } catch (OutOfMemoryError oom) {
            original.recycle();
            throw oom;
        }
    }

    @Override protected void onStop() {
        revision++;
        cancelFetch();
        image.setImageDrawable(null);
        super.onStop();
    }
}
