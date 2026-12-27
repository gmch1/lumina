package io.lumina.client;

import android.app.AlertDialog;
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
    private java.util.List<androidx.media3.common.text.Cue> lastCues = Collections.emptyList();
    private boolean disabled;
    private int version;
    private AlertDialog picker;

    Captions(MainActivity host, Server.Film item) {
        this.host = host;
        server = host.server;
        path = "subtitles/" + item.id;
        view = new SubtitleView(host);
        view.setFixedTextSize(android.util.TypedValue.COMPLEX_UNIT_SP,19);
    }

    void choose() {
        int ticket = ++version;
        host.io.execute(() -> {
            try {
                var subtitles = server.request(path,null).getJSONArray("subtitles");
                var labels = new ArrayList<String>();
                var ids = new ArrayList<Integer>();
                labels.add("关闭字幕");
                for (int i = 0; i < subtitles.length(); i++) {
                    var sub = subtitles.getJSONObject(i);
                    labels.add(sub.getString("label"));
                    ids.add(sub.getInt("index"));
                }
                host.runOnUiThread(() -> {
                    if (ticket != version || server != host.server) return;
                    picker = new AlertDialog.Builder(host).setTitle(ids.isEmpty() ? "未找到外挂字幕" : "外挂字幕")
                            .setItems(labels.toArray(new String[0]),(d,i) -> {
                                track = null;
                                disabled = (i == 0);
                                lastCues = Collections.emptyList();
                                view.setCues(Collections.emptyList());
                                if (i > 0) select(ids.get(i-1));
                            }).create();
                    host.present(picker);
                });
            } catch (Exception e) { fail(ticket); }
        });
    }

    private void select(int index) {
        int ticket = ++version;
        host.io.execute(() -> {
            try {
                byte[] bytes = server.bytes(path + "/" + index + ".vtt",4 << 20);
                Subtitle parsed = new WebvttParser().parseToLegacySubtitle(bytes,0,bytes.length);
                host.runOnUiThread(() -> {
                    if (ticket == version && server == host.server) {
                        disabled = false;
                        lastCues = Collections.emptyList();
                        track = parsed;
                    }
                });
            } catch (Exception e) { fail(ticket); }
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

    void update(long positionMs) {
        if (disabled || track == null) return;
        var cues = track.getCues(positionMs * 1000);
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
        dismissPicker();
        disabled = false;
        track = null;
        lastCues = Collections.emptyList();
        view.setCues(Collections.emptyList());
    }
}
