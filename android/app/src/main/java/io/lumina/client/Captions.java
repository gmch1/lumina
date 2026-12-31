package io.lumina.client;

import android.app.AlertDialog;
import android.widget.ArrayAdapter;
import androidx.media3.common.C;
import androidx.media3.common.Player;
import androidx.media3.common.TrackSelectionOverride;
import androidx.media3.extractor.text.Subtitle;
import androidx.media3.extractor.text.webvtt.WebvttParser;
import androidx.media3.ui.SubtitleView;
import java.util.Collections;
import java.util.ArrayList;

@androidx.annotation.OptIn(markerClass = androidx.media3.common.util.UnstableApi.class)
final class Captions {
    final SubtitleView view;
    private final MainActivity host;
    private final Server server;
    private final String path;
    private Subtitle track;
    private int delayMs;
    private java.util.List<androidx.media3.common.text.Cue> lastCues = Collections.emptyList();
    private boolean disabled;
    private int size;
    private final android.content.SharedPreferences prefs;
    private boolean remember() { return server==null || !server.privateSpace; }
    private void applySize(int index) {
        size=Math.max(0,Math.min(index,3));
        int sp=new int[]{16,19,23,28}[size]+(host.ui.tv?4:0);
        view.setFixedTextSize(android.util.TypedValue.COMPLEX_UNIT_SP,sp);
    }

    void chooseSize() {
        host.present(new AlertDialog.Builder(host).setTitle("字幕字号")
                .setSingleChoiceItems(new String[]{"小","标准","大","特大"},size,(d,i)->{
                    applySize(i);
                    if (remember()) prefs.edit().putInt("captionSize",size).apply();
                    d.dismiss();
                }).create());
    }

    static String language(String raw) {
        String code=raw.toLowerCase(java.util.Locale.ROOT).split("[-_]",2)[0];
        return switch(code) {
            case "chi","zho","chs","cht" -> "zh";
            case "eng" -> "en";
            case "jpn" -> "ja";
            case "kor" -> "ko";
            default -> code;
        };
    }

    private int version;
    private volatile okhttp3.Call activeCall;
    private AlertDialog picker;

    Captions(MainActivity host, Server.Film item) {
        this.host = host;
        server = item.local == null ? host.server : null;
        path = "subtitles/" + item.id;
        view = new SubtitleView(host);
        prefs=host.getSharedPreferences("player",0);
        disabled=remember() && prefs.getBoolean("subtitleOff",false);
        applySize(remember()?prefs.getInt("captionSize",1):1);
        if (server!=null && !server.privateSpace && !disabled) {
            String wanted=prefs.getString("externalLanguage","");
            if (!wanted.isEmpty()) restoreExternal(wanted);
        }
    }

    private void restoreExternal(String wanted) {
        int ticket=version;
        var call=server.readCall(path);
        activeCall=call;
        host.io.execute(()->{
            try {
                byte[] body=server.bytes(call,1 << 20);
                var subs=new org.json.JSONObject(new String(body,java.nio.charset.StandardCharsets.UTF_8)).getJSONArray("subtitles");
                for(int i=0;i<subs.length();i++) {
                    var entry=subs.getJSONObject(i);
                    if (entry.optBoolean("embedded") || !language(entry.optString("language")).equals(wanted)) continue;
                    int index=entry.getInt("index");
                    host.runOnUiThread(()->{
                        if (activeCall==call) activeCall=null;
                        if (version==ticket && host.server==server && !server.isClosed()) select(index,wanted,true);
                    });
                    return;
                }
                if (activeCall==call) activeCall=null;
            } catch(Exception ignored) {
                if (activeCall==call) activeCall=null;
                /* Native tracks remain available. */
            }
        });
    }

    void choose(Player player) {
        if (player == null) return;
        int ticket = ++version;
        var labels = new ArrayAdapter<String>(host, android.R.layout.simple_list_item_1);
        var actions = new ArrayList<Runnable>();
        labels.add("关闭字幕");
        actions.add(() -> {
            version++;
            cancelCall();
            disabled = true;
            track = null;
            clearCues();
            if (server == null || !server.privateSpace) {
                prefs.edit().putBoolean("subtitleOff",true).remove("externalLanguage").apply();
            }
            player.setTrackSelectionParameters(player.getTrackSelectionParameters().buildUpon()
                    .setPreferredTextLanguage(null)
                    .clearOverridesOfType(C.TRACK_TYPE_TEXT)
                    .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, true).build());
        });
        int number = 0;
        for (var group : player.getCurrentTracks().getGroups()) {
            if (group.getType() != C.TRACK_TYPE_TEXT) continue;
            for (int i = 0; i < group.length; i++) {
                if (!group.isTrackSupported(i)) continue;
                var format = group.getTrackFormat(i);
                String name = format.label != null ? format.label : format.language;
                labels.add("内嵌字幕 " + (++number) + (name == null ? "" : " · " + name));
                var override = new TrackSelectionOverride(group.getMediaTrackGroup(), i);
                actions.add(() -> {
                    version++;
                    cancelCall();
                    disabled = false;
                    track = null;
                    clearCues();
                    if (remember()) prefs.edit().putBoolean("subtitleOff",false).remove("externalLanguage").apply();
                    var params = player.getTrackSelectionParameters().buildUpon()
                            .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, false).setOverrideForType(override);
                    if (format.language != null && !format.language.isEmpty()
                            && !C.LANGUAGE_UNDETERMINED.equalsIgnoreCase(format.language)
                            && (server == null || !server.privateSpace)) {
                        prefs.edit().putString("subtitleLanguage",format.language).apply();
                        params.setPreferredTextLanguage(format.language);
                    }
                    player.setTrackSelectionParameters(params.build());
                    setEmbeddedCues(player.getCurrentCues().cues);
                });
            }
        }
        picker = new AlertDialog.Builder(host).setTitle(server == null ? "字幕" : "字幕 · 正在查找外挂字幕…")
                .setAdapter(labels,(d,i) -> actions.get(i).run()).create();
        if (!host.present(picker) || server == null) return;
        host.io.execute(() -> {
            try {
                var subtitles = server.request(path,null).getJSONArray("subtitles");
                var names = new ArrayList<String>();
                var ids = new ArrayList<Integer>();
                var languages = new ArrayList<String>();
                for (int i = 0; i < subtitles.length(); i++) {
                    var sub = subtitles.getJSONObject(i);
                    // Embedded MKV tracks are already exposed natively by ExoPlayer; fetching them over HTTP
                    // from large NAS files would block on throttled live VTT streams.
                    if (sub.optBoolean("embedded", false)) continue;
                    names.add(sub.getString("label"));
                    ids.add(sub.getInt("index"));
                    languages.add(language(sub.optString("language")));
                }
                host.runOnUiThread(() -> {
                    if (ticket != version || server != host.server || !picker.isShowing()) return;
                    for (int i=0; i<ids.size(); i++) {
                        int id=ids.get(i);
                        String lang=languages.get(i);
                        actions.add(()->select(id,lang,false));
                    }
                    labels.addAll(names);
                    picker.setTitle(ids.isEmpty() ? "未找到外挂字幕" : "字幕");
                });
            } catch (Exception e) {
                host.runOnUiThread(() -> {
                    if (ticket == version && picker.isShowing()) picker.setTitle("外挂字幕列表加载失败");
                });
            }
        });
    }

    private void clearCues() {
        lastCues = Collections.emptyList();
        view.setCues(lastCues);
    }

    private void cancelCall() {
        var call = activeCall;
        activeCall = null;
        if (call != null) call.cancel();
    }

    private void select(int index,String lang,boolean silent) {
        int ticket = ++version;
        cancelCall();
        var call = server.readCall(path + "/" + index + ".vtt");
        activeCall = call;
        host.io.execute(() -> {
            try {
                byte[] bytes = server.bytes(call,4 << 20);
                Subtitle parsed = new WebvttParser().parseToLegacySubtitle(bytes,0,bytes.length);
                host.runOnUiThread(() -> {
                    if (activeCall == call) activeCall = null;
                    if (ticket == version && server == host.server) {
                        disabled = false;
                        clearCues();
                        track = parsed;
                        if (remember()) prefs.edit().putBoolean("subtitleOff",false)
                                .putString("externalLanguage",lang.matches("[a-z]{2,3}") && !lang.equals("und") ? lang : "").apply();
                    }
                });
            } catch (Exception e) {
                if (activeCall == call) activeCall = null;
                if (!silent && !call.isCanceled()) fail(ticket);
            }
        });
    }

    private void fail(int ticket) {
        host.runOnUiThread(() -> {
            if (ticket == version && server == host.server) host.toast("字幕加载失败");
        });
    }

    void setEmbeddedCues(java.util.List<androidx.media3.common.text.Cue> cues) {
        if (disabled || track != null) return;
        if (!cues.equals(lastCues)) {
            lastCues = cues;
            view.setCues(cues);
        }
    }

    void timing() {
        if(track==null){host.toast("请先选择 Mac 提供的外挂字幕");return;}
        var column=host.ui.stack(true);
        var label=host.ui.label("偏移 "+(delayMs/1000.0)+" 秒（正值延后）",16,Ui.TEXT);
        label.setPadding(host.ui.dp(16),0,0,0);
        var slider=new android.widget.SeekBar(host);
        slider.setMax(120);
        slider.setOnSeekBarChangeListener(new android.widget.SeekBar.OnSeekBarChangeListener() {
            public void onStartTrackingTouch(android.widget.SeekBar bar){}
            public void onStopTrackingTouch(android.widget.SeekBar bar){}
            public void onProgressChanged(android.widget.SeekBar bar,int value,boolean fromUser){
                delayMs=(value-60)*500;
                label.setText("偏移 "+(delayMs/1000.0)+" 秒（正值延后）");
            }
        });
        slider.setProgress(delayMs/500+60);
        column.addView(label);
        column.addView(slider,Ui.FULL,host.ui.dp(54));
        host.present(new AlertDialog.Builder(host).setTitle("外挂字幕时间").setView(column)
                .setNeutralButton("重置",(d,i)->delayMs=0).setPositiveButton("完成",null).create());
    }

    void update(long positionMs) {
        if (disabled || track == null) return;
        var cues = track.getCues((positionMs-delayMs) * 1000);
        if (!cues.equals(lastCues)) {
            lastCues = cues;
            view.setCues(cues);
        }
    }

    void dismissPicker() {
        if (picker != null && picker.isShowing()) picker.dismiss();
    }

    void close() {
        version++;
        cancelCall();
        dismissPicker();
        disabled = false;
        track = null;
        clearCues();
    }
}
