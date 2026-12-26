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
    private int index, revision;
    private Future<?> fetch;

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
            v.setPadding(i.getSystemWindowInsetLeft(),i.getSystemWindowInsetTop(),
                    i.getSystemWindowInsetRight(),i.getSystemWindowInsetBottom());
            return i;
        });
        var top = ui.stack(false);
        top.addView(ui.button("返回",false,this::dismiss));
        caption = ui.label("",15,TEXT);
        top.addView(caption,flex());
        column.addView(top);
        image = new ImageView(host);
        image.setContentDescription("照片");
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
                if (image.getScaleX() == 1 && Math.abs(vx) > Math.max(Math.abs(vy),500)) move(vx < 0 ? 1 : -1);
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
        float x = image.getWidth()*(image.getScaleX()-1)/2, y = image.getHeight()*(image.getScaleY()-1)/2;
        image.setTranslationX(Math.max(-x,Math.min(x,image.getTranslationX()+dx)));
        image.setTranslationY(Math.max(-y,Math.min(y,image.getTranslationY()+dy)));
    }

    @Override protected void onStart() {
        super.onStart();
        getWindow().setLayout(FULL,FULL);
        move(0);
    }

    private void move(int delta) {
        if (fetch != null) fetch.cancel(true);
        int ticket = ++revision;
        index = Math.floorMod(index + delta, photos.size());
        var film = photos.get(index);
        zoom(1);
        image.setImageDrawable(null);
        caption.setText("  加载中…");
        String title = "  " + (index+1) + " / " + photos.size() + "   " + film.title;
        fetch = host.io.submit(() -> {
            try {
                Bitmap bitmap = decode(server.bytes("photo/" + film.id,32 << 20));
                host.runOnUiThread(() -> {
                    if (ticket != revision || server != host.server) return;
                    image.setImageBitmap(bitmap);
                    caption.setText(title);
                });
            } catch (IOException | RuntimeException e) {
                host.runOnUiThread(() -> {
                    if (ticket == revision) caption.setText("  照片过大或无法读取");
                });
            }
        });
    }

    private static Bitmap decode(byte[] bytes) throws IOException {
        var options = new BitmapFactory.Options();
        options.inJustDecodeBounds = true;
        BitmapFactory.decodeByteArray(bytes,0,bytes.length,options);
        options.inJustDecodeBounds = false;
        options.inSampleSize = 1;
        while (Math.max(options.outWidth,options.outHeight)/options.inSampleSize > 2560)
            options.inSampleSize *= 2;
        Bitmap original = BitmapFactory.decodeByteArray(bytes,0,bytes.length,options);
        if (original == null) throw new IOException();
        var exif = new ExifInterface(new ByteArrayInputStream(bytes));
        Matrix matrix = new Matrix();
        if (exif.isFlipped()) matrix.setScale(-1,1);
        matrix.postRotate(exif.getRotationDegrees());
        return Bitmap.createBitmap(original,0,0,original.getWidth(),original.getHeight(),matrix,true);
    }

    @Override protected void onStop() {
        revision++;
        if (fetch != null) fetch.cancel(true);
        image.setImageDrawable(null);
        super.onStop();
    }
}
