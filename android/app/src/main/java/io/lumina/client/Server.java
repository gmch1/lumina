package io.lumina.client;

import android.widget.ImageView;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.IOException;
import java.net.Proxy;
import java.util.*;
import java.util.concurrent.*;
import java.util.regex.Pattern;
import java.util.concurrent.atomic.AtomicReference;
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
    final CoverLoader covers = new CoverLoader(this);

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
                boolean isProgress = url.endsWith("/progress") || url.endsWith("/session");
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
            long limit = 512L << 10;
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
        final String id, title, kind, fingerprint, source, sourceId, cardInfo, thumb, coverKey, keywords;
        final boolean downloading, needsFix, photo;
        final String seriesName, seriesKey;
        final int season, episodeNumber;
        List<Film> episodes = Collections.emptyList();
        final long size;
        String details;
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
            // Only accept the version UUID. Never use a server-supplied URL or token as a cache key.
            String url=obj.optString("thumbUrl");
            int start=url.lastIndexOf("v=");
            String version=start<0 ? "" : url.substring(start+2);
            if (!ID.matcher(version).matches()) version="";
            thumb = obj.optBoolean("hasThumbnail") ? "thumb/"+id+(version.isEmpty()?"":"?v="+version) : "";
            coverKey = thumb.isEmpty() ? "" : id+"/"+fingerprint+"/"+version;
        }
    }

    String name;
    boolean canCast, canUnlock, progressSessions;
    JSONObject scanWarnings;
    JSONArray sources = new JSONArray();
    final List<Film> films = new ArrayList<>();
    final List<Film> resume = new ArrayList<>();

    // Publish the validator only when the UI accepts this exact result. A cancelled
    // request must never advance the version of the displayed library.
    private static final class Index {
        final String tag, settings, lists;
        final Map<String,Film> items;
        Index(String tag, Map<String,Film> items, String settings, String lists) {
            this.tag=tag;
            this.items=items;
            this.settings=settings;
            this.lists=lists;
        }
    }
    private final AtomicReference<Index> installed=new AtomicReference<>();

    // The keys in saved and scanWarnings are unordered, but list order matters.
    private static String dictionaryKey(JSONObject data) {
        if (data==null) return "{}";
        Map<String,Object> fields=new TreeMap<>();
        for (var keys=data.keys(); keys.hasNext();) {
            String key=keys.next();
            fields.put(key,data.opt(key));
        }
        return new JSONObject(fields).toString();
    }

    static final class Update implements Runnable {
        private final Runnable apply;
        private final boolean rebuild;
        Update(Runnable apply, boolean rebuild) {
            this.apply=apply;
            this.rebuild=rebuild;
        }
        boolean rebuild() { return rebuild; }
        public void run() { apply.run(); }
    }

    Update load() throws IOException, JSONException {
        var info = privateSpace ? null : request("info", null);
        if (info != null && !"Lumina".equals(info.getString("name"))) throw new IOException("这不是 Lumina 服务");
        var base = installed.get();
        LibraryResponse library=null;
        String tag=null;
        var req = new Request.Builder().url(api + (base==null ? "library" : "library?delta=1"));
        if (base!=null) req.header("If-None-Match",base.tag);
        try (var res=http.newCall(req.build()).execute()) {
            if (res.code()!=304 || base==null) {
                if (!res.isSuccessful() || res.body()==null) throw new IOException("读取媒体库失败（HTTP "+res.code()+"）");
                library=LibraryResponse.read(res.body());
                tag=res.header("ETag");
                if (privateSpace || tag==null || !tag.startsWith("\"lib-v8-")) tag=null;
            }
        }
        if (library!=null && library.delta) {
            if (base==null) throw new IOException("缺少完整媒体库");
            for (Film change:library.items.values()) {
                var old=base.items.get(change.id);
                if (old==null || !old.fingerprint.equals(change.fingerprint) || !old.sourceId.equals(change.sourceId)) {
                    try (var res=readCall("library").execute()) {
                        if (!res.isSuccessful() || res.body()==null) throw new IOException("无法刷新媒体库");
                        library=LibraryResponse.read(res.body());
                        if (library.delta) throw new IOException("缺少完整媒体库");
                        tag=null;
                    }
                    break;
                }
            }
        }
        var saved = info==null ? null : info.optJSONObject("saved");
        String settings = info==null ? "" : Arrays.asList(info.optString("hostName"),info.optBoolean("castEnabled"),
                info.optBoolean("webPrivateEnabled"),dictionaryKey(info.optJSONObject("scanWarnings"))).toString();
        String lists = dictionaryKey(saved);
        if (library==null || library.delta) {
            boolean rebuild=!settings.equals(base.settings);
            boolean savedChanged=!lists.equals(base.lists);
            if (!rebuild && !savedChanged && library==null) return null;
            var patch=library;
            String nextTag=patch==null ? base.tag : tag;
            return new Update(() -> {
                if (installed.get()!=base) return;
                installInfo(info);
                if (savedChanged) {
                    for (var film:films) {
                        film.favorite=film.later=false;
                        film.favoriteRank=film.laterRank=Integer.MAX_VALUE;
                    }
                    applySaved(saved,base.items);
                }
                if (patch!=null) {
                    for (Film change:patch.items.values()) {
                        var film=base.items.get(change.id);
                        film.position=change.position;
                        film.watched=change.watched;
                        film.lastPlayed=change.lastPlayed;
                        film.duration=change.duration;
                        film.details=change.details;
                        resume.remove(film);
                        if (film.position>0 && !film.photo) resume.add(film);
                    }
                    sortResume(resume,patch.continuing);
                }
                installed.compareAndSet(base,nextTag==null ? null : new Index(nextTag,base.items,settings,lists));
            },rebuild);
        }
        var byId=library.items;
        applySaved(saved,byId);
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
        List<Film> films = new ArrayList<>(), resume = new ArrayList<>();
        Set<String> recent = new LinkedHashSet<>(library.recent);
        for (String id:recent) {
            var film=byId.get(id);
            if (film!=null) films.add(film);
        }
        for (var film:byId.values()) if (!recent.contains(film.id)) films.add(film);
        for (Film item : films) if (!item.photo && item.position > 0) resume.add(item);
        sortResume(resume,library.continuing);
        var sourceList=library.sources;
        boolean sessions=library.progressSessions;
        var next=tag==null ? null : new Index(tag,byId,settings,lists);
        return new Update(() -> {
            installInfo(info);
            progressSessions=sessions;
            sources=sourceList;
            this.films.clear();
            this.films.addAll(films);
            this.resume.clear();
            this.resume.addAll(resume);
            covers.retain(byId);
            installed.compareAndSet(base,next);
        },true);
    }

    private void installInfo(JSONObject info) {
        if (info==null) return;
        name=info.optString("hostName","Mac");
        scanWarnings=info.optJSONObject("scanWarnings");
        canCast=info.optBoolean("castEnabled");
        canUnlock=info.optBoolean("webPrivateEnabled");
    }

    private static void sortResume(List<Film> resume,List<String> ids) {
        Map<String,Integer> rank=new HashMap<>();
        for (int i=0;i<ids.size();i++) rank.put(ids.get(i),i);
        resume.sort(Comparator.comparingInt(f -> rank.getOrDefault(f.id,Integer.MAX_VALUE)));
    }

    private static void applySaved(JSONObject saved, Map<String,Film> byId) {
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

    static final class ProgressSession {
        final String requestID=UUID.randomUUID().toString();
        String ticket;
        int sequence;
        volatile long resumeMs=-1;
        volatile boolean superseded;
    }

    synchronized ProgressSession beginPlayback(Film film) {
        if (!progressSessions || closed) return null;
        var session=new ProgressSession();
        writes.execute(()->{
            try {
                claim(film,session,false);
            } catch (IOException | JSONException ignored) { /* Never write unowned progress. */ }
        });
        return session;
    }

    private void claim(Film film, ProgressSession session, boolean retry) throws IOException,JSONException {
        var result=request("items/"+film.id+"/session",new JSONObject()
                .put("fingerprint",film.fingerprint).put("request",session.requestID).put("retry",retry));
        session.superseded=result.optBoolean("superseded");
        if (!session.superseded) {
            session.ticket=result.getString("ticket");
            if (!retry && result.has("resume")) session.resumeMs=(long)(result.optDouble("resume",0)*1000);
        }
    }

    void save(Film film,long ms,Runnable failure) { save(film,ms,null,failure); }

    synchronized void save(Film film, long ms, ProgressSession session, Runnable failure) {
        if (closed || (session!=null && session.superseded)) return;
        long duration = film.duration;
        film.lastPlayed = System.currentTimeMillis()/1000.0;
        film.watched = duration > 10000 && ms >= duration * .94;
        film.position = film.watched ? 0 : ms;
        resume.remove(film);
        if (!film.watched) resume.add(0, film);
        writes.execute(() -> {
            int sequence=session==null ? 0 : ++session.sequence;
            boolean reacquired = false;
            for (int attempt = 0; ; attempt++) {
                try {
                    if (session!=null && session.ticket==null) claim(film,session,true);
                    if (session!=null && session.superseded) { installed.set(null); return; }
                    var result=request("items/" + film.id + "/progress", new JSONObject()
                            .put("position", ms / 1000.0).put("duration", duration / 1000.0)
                            .put("sequence",sequence).put("ticket",session==null?null:session.ticket).put("fingerprint", film.fingerprint));
                    if (session!=null && result.optBoolean("expired")) {
                        session.ticket=null;
                        installed.set(null);
                        if (!reacquired) { reacquired = true; continue; }
                    }
                    if (session!=null && result.optBoolean("superseded")) {
                        session.superseded=true;
                        installed.set(null);
                    }
                    return;
                } catch (Exception e) {
                    if (privateSpace || closed || attempt >= 2 || !(e instanceof IOException) || e instanceof Failure) {
                        installed.set(null); // Local optimistic progress no longer matches the server.
                        if (!revoked) failure.run();
                        return;
                    }
                    try { Thread.sleep(500L << attempt); }
                    catch (InterruptedException interrupted) { Thread.currentThread().interrupt(); return; }
                }
            }
        });
    }

    void cover(Film item, ImageView view) { covers.bind(item,view); }

    private void cancelNonWriteCalls() {
        for (Call c : http.dispatcher().queuedCalls()) {
            String url = c.request().url().toString();
            if (!url.endsWith("/progress") && !url.endsWith("/session") && !url.endsWith("/lock")) c.cancel();
        }
        for (Call c : http.dispatcher().runningCalls()) {
            String url = c.request().url().toString();
            if (!url.endsWith("/progress") && !url.endsWith("/session") && !url.endsWith("/lock")) c.cancel();
        }
    }

    synchronized void close() {
        if (closed) return;
        closed = true;
        expired = null;
        covers.close();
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
