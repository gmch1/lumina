package io.lumina.client;

import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.os.Handler;
import android.os.Looper;
import android.util.LruCache;
import android.view.View;
import android.widget.ImageView;
import java.io.IOException;
import java.util.*;
import java.util.concurrent.*;
import okhttp3.Call;

/** Each server session owns its jobs and decoded covers. Only the main thread
 * binds views and publishes results. Worker threads never touch the views. */
final class CoverLoader {
    private final Server server;
    private final Handler main = new Handler(Looper.getMainLooper());
    private final ThreadPoolExecutor workers = new ThreadPoolExecutor(4,4,15,TimeUnit.SECONDS,
            new LinkedBlockingQueue<>());
    private final Map<String,Job> jobs = new HashMap<>();
    private final LruCache<String,Bitmap> cache;

    CoverLoader(Server server) {
        this.server = server;
        workers.allowCoreThreadTimeOut(true);
        int budget = (int)Math.min(16L << 20, Runtime.getRuntime().maxMemory()/12);
        cache = new LruCache<>(budget) {
            @Override protected int sizeOf(String key, Bitmap image) { return image.getAllocationByteCount(); }
        };
    }

    void bind(Server.Film film, ImageView view) {
        if (view.getTag() instanceof Binding old) {
            if (old.loader()==this && old.key.equals(film.coverKey) && !server.isClosed()) {
                if (view.isAttachedToWindow()) old.onViewAttachedToWindow(view);
                return;
            }
            view.removeOnAttachStateChangeListener(old);
            old.onViewDetachedFromWindow(view);
            view.setTag(null);
        }
        view.setImageResource(R.drawable.placeholder);
        if (film.thumb.isEmpty() || server.isClosed()) return;
        var binding = new Binding(film);
        view.setTag(binding);
        view.addOnAttachStateChangeListener(binding);
        if (view.isAttachedToWindow()) binding.onViewAttachedToWindow(view);
    }

    private final class Binding implements View.OnAttachStateChangeListener {
        final String key, path;
        boolean displayed;
        Binding(Server.Film film) { key=film.coverKey; path=film.thumb; }
        CoverLoader loader() { return CoverLoader.this; }

        @Override public void onViewAttachedToWindow(View v) {
            if (server.isClosed() || displayed) return;
            var target = (ImageView)v;
            var image = cache.get(key);
            if (image!=null) { show(target,image); return; }
            var existing = jobs.get(key);
            if (existing!=null) { existing.targets.add(target); return; }
            var job = new Job(key,server.readCall(path));
            job.targets.add(target);
            jobs.put(key,job);
            workers.execute(job);
        }

        private void show(ImageView target, Bitmap image) {
            displayed=true;
            target.setImageBitmap(image);
        }

        @Override public void onViewDetachedFromWindow(View v) {
            displayed=false;
            var job = jobs.get(key);
            if (job!=null && job.targets.remove(v) && job.targets.isEmpty()) {
                jobs.remove(key);
                if (!workers.remove(job)) job.call.cancel();
            }
            ((ImageView)v).setImageResource(R.drawable.placeholder);
        }
    }

    private final class Job implements Runnable {
        final String key;
        final Call call;
        final Set<ImageView> targets = new HashSet<>();
        Job(String key, Call call) { this.key=key; this.call=call; }

        @Override public void run() {
            Bitmap image=null;
            try {
                if (!call.isCanceled() && !server.isClosed()) {
                    byte[] data = server.bytes(call,4 << 20);
                    if (!call.isCanceled() && !server.isClosed()) image=decode(data);
                }
            } catch (IOException | OutOfMemoryError ignored) { /* Retain placeholder. */ }
            Bitmap result=image;
            main.post(()->{
                if (!jobs.remove(key,this) || result==null || server.isClosed()) return;
                cache.put(key,result);
                for (var target:targets) {
                    if (target.getTag() instanceof Binding binding && binding.loader()==CoverLoader.this
                            && binding.key.equals(key)) binding.show(target,result);
                }
            });
        }
    }

    private static Bitmap decode(byte[] bytes) {
        var options = new BitmapFactory.Options();
        options.inJustDecodeBounds=true;
        BitmapFactory.decodeByteArray(bytes,0,bytes.length,options);
        if (options.outWidth<=0 || options.outHeight<=0) return null;
        options.inJustDecodeBounds=false;
        options.inSampleSize=1;
        while (Math.max(options.outWidth,options.outHeight)/options.inSampleSize>800)
            options.inSampleSize*=2;
        return BitmapFactory.decodeByteArray(bytes,0,bytes.length,options);
    }

    private boolean current(String key, Map<String,Server.Film> items) {
        var film=items.get(key.substring(0,key.indexOf('/')));
        return !key.endsWith("/") && film!=null && film.coverKey.equals(key);
    }

    void retain(Map<String,Server.Film> items) {
        if (Looper.myLooper()!=Looper.getMainLooper()) {
            var snapshot=new HashMap<>(items);
            main.post(()->retain(snapshot));
            return;
        }
        for (String key:cache.snapshot().keySet()) if (!current(key,items)) cache.remove(key);
        for (var job:new ArrayList<>(jobs.values())) {
            if (current(job.key,items)) continue;
            jobs.remove(job.key);
            if (!workers.remove(job)) job.call.cancel();
            job.targets.clear();
        }
    }

    void trim() { cache.evictAll(); }

    void close() {
        if (Looper.myLooper()!=Looper.getMainLooper()) { main.post(this::close); return; }
        for (var job:jobs.values()) {
            job.call.cancel();
            job.targets.clear();
        }
        jobs.clear();
        workers.shutdownNow();
        trim();
    }
}
