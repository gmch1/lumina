package io.lumina.client;

import android.app.AlertDialog;
import android.widget.ProgressBar;
import okhttp3.Request;
import org.json.JSONObject;
import java.io.*;
import java.nio.file.*;
import java.util.*;

final class Offline {
    private final MainActivity host;
    private final File folder;
    private okhttp3.Call download;
    private static final Set<String> active = java.util.concurrent.ConcurrentHashMap.newKeySet();

    Offline(MainActivity host) {
        this.host = host;
        folder = new File(host.getNoBackupFilesDir(),"videos");
        host.io.execute(() -> prune(folder,System.currentTimeMillis()));
    }

    static void prune(File folder, long now) {
        File[] files = folder.listFiles((dir,name) -> name.endsWith(".part") || name.endsWith(".video"));
        if (files == null) return;
        for (File file : files) {
            if (file.lastModified() >= now - 60000L) continue;
            String name = file.getName();
            String key = name.substring(0,name.lastIndexOf('.'));
            if (active.contains(key)) continue;
            // A download can finish between listing and pruning. Its index is
            // published before the process-wide active marker is removed.
            if (name.endsWith(".video") && new File(folder,key + ".json").exists()) continue;
            file.delete();
        }
    }

    void save(Server.Film item) {
        Server server = host.server;
        if (server == null || server.privateSpace || item.photo || item.downloading || download != null) return;
        if (item.size <= 0 || item.size > host.getFilesDir().getUsableSpace() - (64L << 20)) {
            host.toast("无法确认文件大小或本机空间不足");
            return;
        }
        var call = server.http.newCall(new Request.Builder().url(server.api + "direct/" + item.id + ".mp4").build());
        var bar = new ProgressBar(host,null,android.R.attr.progressBarStyleHorizontal);
        bar.setKeepScreenOn(true);
        var dialog = new AlertDialog.Builder(host).setTitle("下载原画 · " + item.title)
                .setMessage("请保持应用在前台，离线播放需要设备支持原片格式。")
                .setView(bar).setNegativeButton("取消",(d,w) -> call.cancel()).create();
        dialog.setOnCancelListener(d -> call.cancel());
        if (!host.present(dialog)) return;
        if (dialog.getWindow() != null)
            dialog.getWindow().addFlags(android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        download = call;
        String key = UUID.randomUUID().toString();
        host.transfers.execute(() -> {
            File[] existing = folder.listFiles((d,n) -> n.endsWith(".json"));
            if (existing != null) for (File meta : existing) {
                try {
                    var obj = new JSONObject(new String(Files.readAllBytes(meta.toPath()),
                            java.nio.charset.StandardCharsets.UTF_8));
                    if (item.id.equals(obj.optString("id")) && item.fingerprint.equals(obj.optString("fingerprint"))
                            && new File(folder, meta.getName().replace(".json",".video")).isFile()) {
                        host.runOnUiThread(() -> {
                            if (download == call) download = null;
                            if (dialog.isShowing()) dialog.dismiss();
                            host.toast("该视频已在离线列表中");
                        });
                        return;
                    }
                } catch (Exception ignored) {}
            }
            File data = new File(folder,key + ".video");
            File meta = new File(folder,key + ".json");
            File pending = new File(folder,key + ".part");
            active.add(key);
            boolean finished = false;
            try (var response = call.execute()) {
                if (!response.isSuccessful() || response.body() == null || response.body().contentLength() != item.size)
                    throw new IOException();
                Files.createDirectories(folder.toPath());
                long total = 0;
                try (var out = new BufferedOutputStream(new FileOutputStream(data))) {
                    InputStream in = response.body().byteStream();
                    byte[] block = new byte[65536];
                    int n, previous = -1;
                    while ((n = in.read(block)) != -1) {
                        total += n;
                        if (total > item.size || call.isCanceled()) throw new IOException();
                        out.write(block,0,n);
                        int percent = (int)(100.0*total/item.size);
                        if (percent != previous) {
                            previous = percent;
                            host.runOnUiThread(() -> bar.setProgress(percent));
                        }
                    }
                }
                if (total != item.size || call.isCanceled()) throw new IOException();
                var json = new JSONObject().put("id",item.id).put("fingerprint",item.fingerprint)
                        .put("title",item.title).put("mediaKind",item.kind).put("duration",item.duration/1000.0);
                Files.write(pending.toPath(),json.toString().getBytes(java.nio.charset.StandardCharsets.UTF_8));
                if (call.isCanceled()) throw new IOException();
                Files.move(pending.toPath(),meta.toPath(),StandardCopyOption.ATOMIC_MOVE);
                finished = true;
            } catch (Exception e) {
                data.delete();
                pending.delete();
                meta.delete();
            } finally {
                active.remove(key);
            }
            boolean ok = finished;
            host.runOnUiThread(() -> {
                if (download == call) download = null;
                if (!dialog.isShowing()) return;
                dialog.dismiss();
                host.toast(ok ? "已保存到离线视频" : "下载未完成，请检查网络和本机空间");
            });
        });
    }

    void cancel() {
        okhttp3.Call current = download;
        download = null;
        if (current != null) current.cancel();
    }

    void show() {
        if (host.server != null && host.server.privateSpace) return;
        Server current = host.server;
        host.io.execute(() -> {
            File[] files = folder.listFiles((dir,name) -> name.endsWith(".json"));
            var entries = new ArrayList<Server.Film>();
            var names = new ArrayList<String>();
            if (files != null) for (File file : files) {
                try {
                    var film = new Server.Film(new JSONObject(new String(Files.readAllBytes(file.toPath()),
                            java.nio.charset.StandardCharsets.UTF_8)));
                    film.local = new File(folder,file.getName().replace(".json",".video"));
                    if (!film.local.isFile()) continue;
                    entries.add(film);
                    names.add(film.title + "  ·  " + film.local.length()/1048576 + " MB");
                } catch (Exception ignored) { /* Incomplete download. */ }
            }
            host.runOnUiThread(() -> {
                if (host.isDestroyed() || host.server != current || host.isFinishing() || !host.started) return;
                if (names.isEmpty()) { host.toast("长按普通视频可下载原画"); return; }
                host.present(new AlertDialog.Builder(host).setTitle("离线视频")
                        .setItems(names.toArray(new String[0]),(d,i) -> actions(entries.get(i)))
                        .setNegativeButton("关闭",null).create());
            });
        });
    }

    private void actions(Server.Film film) {
        host.present(new AlertDialog.Builder(host).setTitle(film.title)
                .setItems(new String[]{"离线播放","删除本机副本"},(d,i) -> {
                    if (i == 0) host.play(film);
                    else host.present(new AlertDialog.Builder(host).setMessage("删除本机副本？Mac 原文件将保留。")
                            .setPositiveButton("删除",(dialog,w) -> {
                                if (film.local.delete()) {
                                    new File(folder,film.local.getName().replace(".video",".json")).delete();
                                    host.toast("本机副本已删除");
                                } else host.toast("删除失败");
                            }).setNegativeButton("取消",null).create());
                }).create());
    }
}
