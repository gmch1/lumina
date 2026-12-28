package io.lumina.client;

import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.util.LruCache;
import android.widget.ImageView;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.IOException;
import java.net.Proxy;
import java.util.*;
import java.util.concurrent.*;
import java.util.regex.Pattern;
import okhttp3.*;

final class Server {
    // One endpoint per session. No redirects, proxy, cookies or server-provided URLs.
    final String base;
    final String api;
    final boolean privateSpace;
    final OkHttpClient http;
    private volatile boolean closed, revoked;
    volatile Runnable expired;
    boolean isClosed() { return closed; }
    OkHttpClient streamHttp() {
        return http.newBuilder().retryOnConnectionFailure(true).readTimeout(60, TimeUnit.SECONDS).build();
    }
    private static OkHttpClient.Builder client() {
        return new OkHttpClient.Builder().proxy(Proxy.NO_PROXY)
            .followRedirects(false).retryOnConnectionFailure(false)
            .connectTimeout(5, TimeUnit.SECONDS).readTimeout(25, TimeUnit.SECONDS);
    }
    private static final Pattern ADDRESS = Pattern.compile(
            "(?:http://)?(\\d{1,3})\\.(\\d{1,3})\\.(\\d{1,3})\\.(\\d{1,3})(?::(\\d{1,5}))?/?");
    private static final Pattern ID = Pattern.compile("[a-fA-F0-9]{8}-(?:[a-fA-F0-9]{4}-){3}[a-fA-F0-9]{12}");
    private final ExecutorService writes = Executors.newSingleThreadExecutor();
    private final ThreadPoolExecutor images = new ThreadPoolExecutor(4, 4, 0, TimeUnit.SECONDS,
            new ArrayBlockingQueue<>(64), new ThreadPoolExecutor.DiscardOldestPolicy());
    private final LruCache<String, Bitmap> cache = new LruCache<>(16 * 1024 * 1024) {
        protected int sizeOf(String key, Bitmap image) { return image.getByteCount(); }
    };

    Server(String address) { this(address, null); }

    private Server(String address, String token) {
        var match = ADDRESS.matcher(address.trim());
        if (!match.matches()) throw new IllegalArgumentException();
        int a = Integer.parseInt(match.group(1)), b = Integer.parseInt(match.group(2));
        int c = Integer.parseInt(match.group(3)), d = Integer.parseInt(match.group(4));
        int port = match.group(5) == null ? 8096 : Integer.parseInt(match.group(5));
        if (!(a == 10 || a == 192 && b == 168 || a == 172 && b >= 16 && b <= 31)
                || b > 255 || c > 255 || d > 255 || port < 1024 || port > 65535)
            throw new IllegalArgumentException();
        base = "http://" + a + "." + b + "." + c + "." + d + ":" + port;
        privateSpace = token != null;
        api = base + (privateSpace ? "/api/private/" : "/api/");
        http = client().addInterceptor(chain -> {
            var req = chain.request();
            if (!req.url().toString().startsWith(api)) throw new IOException("地址不匹配");
            if (privateSpace) {
                String url = req.url().toString();
                boolean isLock = url.equals(api + "lock");
                boolean isProgress = url.endsWith("/progress");
                if (!isLock && (revoked || (closed && !isProgress)))
                    throw new IOException("已锁定");
                req = req.newBuilder().header("X-Lumina-Private-Token", token).build();
            }
            var response = chain.proceed(req);
            Runnable invalid = expired;
            if (privateSpace && invalid != null && (response.code() == 401 || response.code() == 403))
                invalid.run();
            return response;
        }).build();
    }

    Server unlock(String pin) throws IOException, JSONException {
        if (privateSpace) throw new IOException("已解锁");
        String token = request("private/unlock",
                new JSONObject().put("pin", pin)).getString("token");
        if (token.isEmpty()) throw new IOException("会话无效");
        Server session = new Server(base, token);
        session.name = "隐私空间";
        return session;
    }

    static final class Failure extends IOException {
        Failure(String message) { super(message); }
    }

    JSONObject request(String path, JSONObject payload) throws IOException, JSONException {
        var request = new Request.Builder().url(api + path);
        if (payload != null) request.header("Origin", base).post(RequestBody.create(
                payload.toString(), MediaType.get("application/json; charset=utf-8")));
        var client = path.startsWith("sources") ? http.newBuilder().readTimeout(5, TimeUnit.MINUTES).build() : http;
        try (Response res = client.newCall(request.build()).execute()) {
            var body = res.body();
            long limit = path.equals("library") ? 32L << 20 : 512L << 10;
            if (body == null || body.contentLength() > limit || body.source().request(limit + 1))
                throw new IOException("服务器响应过大");
            String text = body.string();
            if (!res.isSuccessful()) {
                String message = "请求失败（HTTP " + res.code() + "）";
                try {
                    String parsed = new JSONObject(text).optString("error");
                    if (!parsed.isEmpty()) message = parsed;
                } catch (JSONException ignored) {}
                throw new Failure(message);
            }
            return new JSONObject(text);
        }
    }

    static final class Film {
        final String id, title, kind, fingerprint, source, sourceId, details, cardInfo, thumb, keywords;
        final boolean downloading, needsFix, photo;
        final String seriesName, seriesKey;
        final int season, episodeNumber;
        List<Film> episodes = Collections.emptyList();
        final long size;
        long duration, position;
        java.io.File local;
        boolean watched, favorite, later;
        int favoriteRank = Integer.MAX_VALUE, laterRank = Integer.MAX_VALUE;
        double lastPlayed;
        Film(JSONObject obj) throws JSONException {
            id = obj.getString("id");
            if (!ID.matcher(id).matches()) throw new JSONException("无效的媒体编号");
            kind = obj.getString("mediaKind");
            photo = "photo".equals(kind);
            size = obj.optLong("fileSize");
            fingerprint = obj.getString("fingerprint");
            source = obj.optString("sourceName");
            sourceId = obj.optString("sourceId");
            seriesName = obj.optString("seriesName");
            seriesKey = obj.optString("seriesKey",seriesName);
            season = obj.optInt("seasonNumber",1);
            episodeNumber = obj.optInt("episodeNumber",Integer.MAX_VALUE);
            String episode = obj.optString("episodeCode");
            String label = obj.optString("title");
            title = episode.isEmpty() || label.contains(episode) ? label : label + " · " + episode;
            keywords = (title + " " + obj.optString("seriesName") + " " + source).toLowerCase(Locale.ROOT);
            cardInfo = photo ? obj.optString("formattedFileSize") :
                    String.join("  ",obj.optString("resolutionBadge"),obj.optString("videoCodec")).trim();
            details = photo ? cardInfo : (cardInfo + "  " + obj.optString("formattedDuration")).trim();
            duration = (long)(obj.optDouble("duration", 0) * 1000);
            position = obj.optBoolean("isInProgress") ? (long)(obj.optDouble("playbackPosition", 0) * 1000) : 0;
            lastPlayed = obj.optDouble("lastPlayedAt",0);
            watched = obj.optBoolean("isWatched");
            downloading = obj.optBoolean("isDownloading");
            needsFix = obj.optBoolean("needsTimelineFix");
            thumb = obj.optBoolean("hasThumbnail") ? "thumb/" + id : "";
        }
    }

    String name;
    boolean canCast, canUnlock;
    JSONObject scanWarnings;
    JSONArray sources = new JSONArray();
    final List<Film> films = new ArrayList<>();
    final List<Film> resume = new ArrayList<>();

    Runnable load() throws IOException, JSONException {
        var info = privateSpace ? null : request("info", null);
        if (info != null && !"Lumina".equals(info.getString("name"))) throw new IOException("这不是 Lumina 服务");
        List<Film> films = new ArrayList<>(), resume = new ArrayList<>();
        var library = request("library", null);
        JSONArray all = library.getJSONArray("allItems");
        Map<String,Film> byId = new LinkedHashMap<>();
        for (int i = 0; i < all.length(); i++) {
            var obj = all.getJSONObject(i);
            Film item = new Film(obj);
            byId.put(item.id, item);
        }
        var saved = info == null ? null : info.optJSONObject("saved");
        if (saved != null) for (String key : Arrays.asList("favorites","later")) {
            var ids = saved.optJSONArray(key);
            if (ids == null) continue;
            for (int i=0;i<ids.length();i++) {
                var film = byId.get(ids.optString(i));
                if (film == null) continue;
                if (key.equals("favorites")) { film.favorite=true; film.favoriteRank=i; }
                else { film.later=true; film.laterRank=i; }
            }
        }
        // Keep editions on different shares separate, even when their show IDs match.
        Map<String,List<Film>> shows = new HashMap<>();
        for (Film film : byId.values()) {
            if (!film.kind.equals("episode") || film.seriesKey.isEmpty()) continue;
            shows.computeIfAbsent(film.sourceId + "/" + film.seriesKey,k->new ArrayList<>()).add(film);
        }
        for (var episodes : shows.values()) {
            episodes.sort(Comparator.comparingInt((Film f)->f.season)
                    .thenComparingInt(f->f.episodeNumber).thenComparing(f->f.title));
            for (Film ep : episodes) ep.episodes = episodes;
        }
        JSONArray recent = library.optJSONArray("recentlyAddedIds");
        if (recent != null) for (int i = 0; i < recent.length(); i++) {
            Film item = byId.remove(recent.optString(i));
            if (item != null) films.add(item);
        }
        films.addAll(byId.values());
        JSONArray progress = library.optJSONArray("continueWatchingIds");
        for (Film item : films) if (!item.photo && item.position > 0) resume.add(item);
        if (progress != null) {
            Map<String,Integer> rank = new HashMap<>();
            for (int i = 0; i < progress.length(); i++) rank.put(progress.optString(i), i);
            resume.sort(Comparator.comparingInt(f -> rank.getOrDefault(f.id, Integer.MAX_VALUE)));
        }
        JSONArray sourceList = library.optJSONArray("sources");
        return () -> {
            if (info != null) {
                name = info.optString("hostName","Mac");
                scanWarnings = info.optJSONObject("scanWarnings");
                canCast = info.optBoolean("castEnabled");
                canUnlock = info.optBoolean("webPrivateEnabled");
            }
            sources = sourceList == null ? new JSONArray() : sourceList;
            this.films.clear();
            this.films.addAll(films);
            this.resume.clear();
            this.resume.addAll(resume);
            cache.evictAll();
        };
    }

    byte[] bytes(String path, int limit) throws IOException {
        return bytes(readCall(path), limit);
    }

    Call readCall(String path) {
        return http.newCall(new Request.Builder().url(api + path).build());
    }

    byte[] bytes(Call call, int limit) throws IOException {
        try (var res = call.execute()) {
            var body = res.body();
            if (!res.isSuccessful() || body == null || body.contentLength() > limit ||
                    body.source().request(limit + 1L)) throw new IOException("无法读取文件或文件过大");
            return body.bytes();
        }
    }

    synchronized void afterWrites(Runnable action) {
        if (!closed) writes.execute(action);
    }

    synchronized void updateHistory(Film film,String action, java.util.function.Consumer<Boolean> done) {
        if (closed) { done.accept(false); return; }
        writes.execute(() -> {
            try {
                request("items/" + film.id + "/" + action, new JSONObject().put("fingerprint",film.fingerprint));
                done.accept(true);
            } catch (IOException | JSONException e) { done.accept(false); }
        });
    }

    synchronized void save(Film film, long ms, Runnable failure) {
        if (closed) return;
        long duration = film.duration;
        film.lastPlayed = System.currentTimeMillis()/1000.0;
        film.watched = duration > 10000 && ms >= duration * .94;
        film.position = film.watched ? 0 : ms;
        resume.remove(film);
        if (!film.watched) resume.add(0, film);
        writes.execute(() -> {
            for (int attempt = 0; ; attempt++) {
                try {
                    request("items/" + film.id + "/progress", new JSONObject()
                            .put("position", ms / 1000.0).put("duration", duration / 1000.0)
                            .put("fingerprint", film.fingerprint));
                    return;
                } catch (Exception e) {
                    if (privateSpace || closed || attempt >= 2 || !(e instanceof IOException) || e instanceof Failure) {
                        if (!revoked) failure.run();
                        return;
                    }
                    try { Thread.sleep(500L << attempt); }
                    catch (InterruptedException interrupted) { Thread.currentThread().interrupt(); return; }
                }
            }
        });
    }

    private static final class CoverRequest {
        volatile boolean cancelled;
    }

    void cover(Film item, ImageView view) {
        if (view.getTag() instanceof CoverRequest previous) previous.cancelled = true;
        CoverRequest request = new CoverRequest();
        view.setTag(request);
        Bitmap cached = cache.get(item.id);
        if (cached != null) {
            view.setImageBitmap(cached);
            return;
        }
        view.setImageResource(R.drawable.placeholder);
        if (item.thumb.isEmpty() || closed) return;
        images.execute(() -> {
            if (closed || request.cancelled) return;
            Bitmap existing = cache.get(item.id);
            if (existing != null) {
                view.post(() -> { if (!closed && !request.cancelled) view.setImageBitmap(existing); });
                return;
            }
            try {
                byte[] data = bytes(item.thumb, 4 << 20);
                if (closed || request.cancelled) return;
                var options = new BitmapFactory.Options();
                options.inJustDecodeBounds = true;
                BitmapFactory.decodeByteArray(data, 0, data.length, options);
                options.inJustDecodeBounds = false;
                options.inSampleSize = 1;
                while (Math.max(options.outWidth, options.outHeight) / options.inSampleSize > 800)
                    options.inSampleSize *= 2;
                Bitmap image = BitmapFactory.decodeByteArray(data, 0, data.length, options);
                if (image == null || images.isShutdown()) return;
                cache.put(item.id, image);
                view.post(() -> { if (!closed && !request.cancelled) view.setImageBitmap(image); });
            } catch (IOException | OutOfMemoryError ignored) { /* Keep the placeholder. */ }
        });
    }

    private void cancelNonWriteCalls() {
        for (Call c : http.dispatcher().queuedCalls()) {
            String url = c.request().url().toString();
            if (!url.endsWith("/progress") && !url.endsWith("/lock")) c.cancel();
        }
        for (Call c : http.dispatcher().runningCalls()) {
            String url = c.request().url().toString();
            if (!url.endsWith("/progress") && !url.endsWith("/lock")) c.cancel();
        }
    }

    synchronized void close() {
        if (closed) return;
        closed = true;
        expired = null;
        images.shutdownNow();
        cache.evictAll();
        cancelNonWriteCalls();
        if (!privateSpace) writes.execute(() -> http.connectionPool().evictAll());
        writes.shutdown();
        if (!privateSpace) return;

        // Bound the entire flush, including any already blocked heartbeat.
        http.dispatcher().executorService().execute(() -> {
            try {
                writes.awaitTermination(2, TimeUnit.SECONDS);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
            revoked = true;
            if (!writes.isTerminated()) {
                writes.shutdownNow();
                http.dispatcher().cancelAll();
            }
            var revoke = new Request.Builder().url(api + "lock").header("Origin", base)
                    .post(RequestBody.create("{}", MediaType.get("application/json"))).build();
            try (Response res = http.newCall(revoke).execute()) {
            } catch (IOException ignored) { /* Local session is already gone. */ }
            http.connectionPool().evictAll();
        });
    }
}
