package io.lumina.client;

import android.app.AlertDialog;
import android.widget.*;
import org.json.*;
import static io.lumina.client.Ui.*;

final class Cast {
    private final MainActivity host;
    private final Server.Film item;
    private final long ms;
    private final Runnable onCast;
    private final AlertDialog dialog;
    private final LinearLayout list;
    private final CheckBox compat;

    Cast(MainActivity host, Server.Film item, long ms, Runnable onCast) {
        this.host = host;
        this.item = item;
        this.ms = ms;
        this.onCast = onCast;
        var scroll = new ScrollView(host);
        list = host.ui.stack(true);
        compat = new CheckBox(host);
        compat.setText("兼容转码（从头播放）");
        int pad = host.ui.dp(16);
        list.setPadding(pad,pad,pad,pad);
        scroll.addView(list);
        dialog = new AlertDialog.Builder(host).setTitle("投屏到设备").setView(scroll)
                .setNegativeButton("关闭",null).create();
    }

    void show() {
        host.present(dialog);
        send("refresh","");
    }

    private void send(String action, String device) {
        send(action,device,ms / 1000.0);
    }

    private void send(String action, String device, double seconds) {
        list.removeAllViews();
        list.addView(host.ui.label("正在连接…",15,DIM));
        boolean transcode = compat.isChecked();
        Server server = host.server;
        host.io.execute(() -> {
            try {
                var payload = new JSONObject().put("action",action).put("device",device)
                        .put("mode",transcode ? "compat" : "auto").put("seconds",seconds)
                        .put("item",item.id).put("fingerprint",item.fingerprint);
                JSONObject result = server.request("cast",payload);
                if ("refresh".equals(action) && result.getJSONArray("devices").length() == 0) {
                    Thread.sleep(2200);
                    result = server.request("cast",null);
                }
                JSONObject data = result;
                host.runOnUiThread(() -> {
                    if (host.server != server || host.isDestroyed()) return;
                    if ("cast".equals(action)) onCast.run();
                    if (dialog.isShowing()) render(data);
                });
            } catch (Exception e) {
                host.runOnUiThread(() -> {
                    if (!dialog.isShowing()) return;
                    list.removeAllViews();
                    var error = host.ui.label("投屏失败，确认 Mac 已共享该媒体库并开启网页控制。",15,TEXT);
                    error.setMaxLines(4);
                    list.addView(error);
                    refresh();
                });
            }
        });
    }

    private void refresh() { list.addView(host.ui.button("重新搜索",false,() -> send("refresh","")),FULL,WRAP); }
    private void render(JSONObject data) {
        list.removeAllViews();
        String active = data.optString("active");
        if (!active.isEmpty()) {
            list.addView(host.ui.label(data.optString("activeDeviceName") + " · " + data.optString("title"),16,TEXT));
            int duration = data.optInt("duration");
            if (duration > 0 && !data.optBoolean("compatible")) {
                SeekBar slider = new SeekBar(host);
                slider.setContentDescription("投屏进度");
                slider.setMax(duration);
                slider.setProgress(data.optInt("position"));
                var clock = host.ui.label("",14,DIM);
                slider.setOnSeekBarChangeListener(new SeekBar.OnSeekBarChangeListener() {
                    public void onStartTrackingTouch(SeekBar bar) {}
                    public void onProgressChanged(SeekBar bar,int value,boolean fromUser) {
                        clock.setText(time(value*1000L) + " / " + time(duration*1000L));
                    }
                    public void onStopTrackingTouch(SeekBar bar) { send("seek",active,bar.getProgress()); }
                });
                clock.setText(time(slider.getProgress()*1000L) + " / " + time(duration*1000L));
                list.addView(clock);
                list.addView(slider,FULL,host.ui.dp(48));
            }
            boolean paused = data.optBoolean("paused");
            list.addView(host.ui.button(paused ? "继续" : "暂停",true,
                    () -> send(paused ? "play" : "pause",active)),FULL,WRAP);
            list.addView(host.ui.button("停止投屏",false,() -> send("stop",active)),FULL,WRAP);
        }
        list.addView(compat);
        JSONArray devices = data.optJSONArray("devices");
        if (devices == null || devices.length() == 0) list.addView(host.ui.label("暂未发现设备",15,DIM));
        else for (int i = 0; i < devices.length(); i++) {
            var device = devices.optJSONObject(i);
            if (device != null) list.addView(host.ui.button(device.optString("name"),false,
                    () -> send("cast",device.optString("id"))),FULL,WRAP);
        }
        refresh();
    }
}
