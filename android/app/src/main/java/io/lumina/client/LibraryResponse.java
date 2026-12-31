package io.lumina.client;

import android.util.JsonReader;
import android.util.JsonToken;
import java.io.IOException;
import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import java.util.*;
import okhttp3.ResponseBody;
import okio.Buffer;
import okio.ForwardingSource;
import okio.Okio;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

// Stream the index one record at a time. Do not retain the raw body, ignored
// Web fields or the full JSON tree alongside the Android model.
final class LibraryResponse {
    private static final long LIMIT = 96L << 20;
    final Map<String,Server.Film> items = new LinkedHashMap<>();
    final JSONArray sources = new JSONArray();
    final List<String> recent = new ArrayList<>(), continuing = new ArrayList<>();
    boolean delta, progressSessions;

    static LibraryResponse read(ResponseBody body) throws IOException, JSONException {
        if (body.contentLength()>LIMIT) throw new IOException("媒体库响应过大");
        var limited = new ForwardingSource(body.source()) {
            long remaining = LIMIT;
            @Override public long read(Buffer sink,long count) throws IOException {
                long n=super.read(sink,Math.min(remaining+1,count));
                if (n>remaining) throw new IOException("媒体库响应过大");
                if (n>0) remaining-=n;
                return n;
            }
        };
        try (var reader = new JsonReader(new InputStreamReader(
                Okio.buffer(limited).inputStream(),StandardCharsets.UTF_8))) {
            var result = new LibraryResponse();
            result.parse(reader);
            if (reader.peek()!=JsonToken.END_DOCUMENT) throw new IOException("媒体库响应格式异常");
            return result;
        }
    }

    private void parse(JsonReader reader) throws IOException, JSONException {
        boolean found=false;
        reader.beginObject();
        while (reader.hasNext()) {
            String key=reader.nextName();
            switch (key) {
                case "allItems", "progressItems" -> {
                    if (found) throw new IOException("重复的媒体列表");
                    found=true;
                    delta=key.equals("progressItems");
                    reader.beginArray();
                    while (reader.hasNext()) {
                        if (items.size()>=(delta ? 256 : 100000)) throw new IOException("媒体条目过多");
                        var item=new Server.Film(record(reader));
                        items.put(item.id,item);
                    }
                    reader.endArray();
                }
                case "progressSessions" -> progressSessions=reader.nextBoolean();
                case "sources" -> {
                    reader.beginArray();
                    while (reader.hasNext()) {
                        if (sources.length()>=10000) throw new IOException("媒体库数量过多");
                        sources.put(record(reader));
                    }
                    reader.endArray();
                }
                case "continueWatchingIds", "recentlyAddedIds" -> {
                    var ids=key.equals("continueWatchingIds") ? continuing : recent;
                    reader.beginArray();
                    while (reader.hasNext()) {
                        if (ids.size()>=100000) throw new IOException("媒体索引过大");
                        ids.add(reader.nextString());
                    }
                    reader.endArray();
                }
                default -> reader.skipValue();
            }
        }
        reader.endObject();
        if (!found) throw new IOException("缺少媒体列表");
    }

    private static JSONObject record(JsonReader reader) throws IOException, JSONException {
        var obj=new JSONObject();
        reader.beginObject();
        while (reader.hasNext()) {
            String field=reader.nextName();
            switch (reader.peek()) {
                case BOOLEAN -> obj.put(field,reader.nextBoolean());
                case STRING, NUMBER -> obj.put(field,reader.nextString());
                default -> reader.skipValue();
            }
        }
        reader.endObject();
        return obj;
    }
}
