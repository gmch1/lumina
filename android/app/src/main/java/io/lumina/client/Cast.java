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
    private final android.os.Handler handler = new android.os.Handler(android.os.Looper.getMainLooper());
    private int requestSeq;

    Cast(MainActivity host, Server.Film item, long ms, Runnable onCast) {
        this.host = host;
        this.item = item;
        this.ms = ms;
        this.onCast = onCast;
        var scroll = new ScrollView(host);
        list = host.ui.stack(true);
        compat = new CheckBox(host);
        compat.setText("兼容模式");
        int pad = host.ui.dp(16);
        list.setPadding(pad,pad/2,pad,pad/2);
        scroll.addView(list);
        dialog = new AlertDialog.Builder(host).setTitle(item==null?"投屏遥控器":"投屏").setView(scroll)
                .setNegativeButton("关闭",null).create();
    }

    void show() {
        if (!host.present(dialog)) return;
        send(item==null?"list":"refresh","");
    }

    private void send(String action, String device) {
        send(action,device,ms / 1000.0);
    }

    private void send(String action, String device, double seconds) {
        int seq = ++requestSeq;
        handler.removeCallbacksAndMessages(null);
        boolean silent = "list".equals(action);
        if (!silent) {
            lastLayout = null;
            list.removeAllViews();
            list.addView(host.ui.label("refresh".equals(action) ? "正在搜索设备…" : "正在连接…",15,DIM));
        }
        boolean transcode = compat.isChecked();
        Server server = host.server;
        host.io.execute(() -> {
            try {
                JSONObject result;
                if (silent) {
                    result = server.request("cast", null);
                } else {
                    var payload = new JSONObject().put("action",action).put("device",device)
                            .put("mode",transcode ? "compat" : "auto").put("seconds",seconds);
                    if (item!=null) payload.put("item",item.id).put("fingerprint",item.fingerprint);
                    if ("subtitle".equals(action)) payload.put("subtitle",(int)seconds).put("seconds",0);
                    result = server.request("cast",payload);
                }
                JSONObject data = result;
                host.runOnUiThread(() -> {
                    if (seq != requestSeq || host.server != server || host.isDestroyed()) return;
                    if ("cast".equals(action)) onCast.run();
                    if (!dialog.isShowing()) return;
                    render(data);
                    if (!data.optString("active").isEmpty() || ("refresh".equals(action)
                            && data.optJSONArray("devices")!=null && data.optJSONArray("devices").length()==0)) {
                        handler.postDelayed(() -> {
                            if (seq == requestSeq && dialog.isShowing()) send("list", "", 0);
                        }, 2200);
                    }
                });
            } catch (Exception e) {
                host.runOnUiThread(() -> {
                    if (seq != requestSeq || !dialog.isShowing()) return;
                    lastLayout = null;
                    list.removeAllViews();
                    String msg = e instanceof Server.Failure && e.getMessage() != null && !e.getMessage().isEmpty()
                            ? e.getMessage()
                            : "投屏失败，请确认 Mac「设置 → 投屏」已共享该媒体库并开启局域网网页控制";
                    var error = host.ui.label(msg,15,TEXT);
                    error.setMaxLines(4);
                    list.addView(error);
                    refresh();
                });
            }
        });
    }

    private LinearLayout.LayoutParams rowParams() {
        var p = new LinearLayout.LayoutParams(FULL, WRAP);
        p.topMargin = host.ui.dp(8);
        return p;
    }

    private void refresh() { list.addView(host.ui.button("重新搜索",false,() -> send("refresh","")), rowParams()); }
    private void heading(String title) {
        var text = host.ui.label(title,14,ACCENT);
        text.setPadding(0,host.ui.dp(12),0,host.ui.dp(6));
        list.addView(text,FULL,WRAP);
    }

    private SeekBar progress;
    private String lastLayout;

    private void render(JSONObject data) {
        int position = data.optInt("position");
        data.remove("position");
        String layout = data.toString();
        if (layout.equals(lastLayout)) {
            if (progress != null) progress.setProgress(position);
            return;
        }
        lastLayout = layout;
        progress = null;
        list.removeAllViews();
        String active = data.optString("active");
        if (!active.isEmpty()) {
            heading((data.optBoolean("reconnecting") ? "正在重连…" : data.optBoolean("paused") ? "已暂停" : "播放中")+"  ·  "+data.optString("activeDeviceName"));
            var title = host.ui.label(data.optString("title"),19,TEXT);
            title.setMaxLines(2);
            list.addView(title,FULL,WRAP);
            int duration = data.optInt("duration");
            if (duration > 0) {
                SeekBar slider = new SeekBar(host);
                slider.setContentDescription("投屏进度");
                slider.setMax(duration);
                progress = slider;
                slider.setProgress(position);
                var clock = host.ui.label("",14,DIM);
                slider.setOnSeekBarChangeListener(new SeekBar.OnSeekBarChangeListener() {
                    public void onStartTrackingTouch(SeekBar bar) {requestSeq++;handler.removeCallbacksAndMessages(null);}
                    public void onProgressChanged(SeekBar bar,int value,boolean fromUser) {
                        clock.setText(time(value*1000L) + " / " + time(duration*1000L));
                    }
                    public void onStopTrackingTouch(SeekBar bar) { send("seek",active,bar.getProgress()); }
                });
                clock.setText(time(slider.getProgress()*1000L) + " / " + time(duration*1000L));
                list.addView(clock);
                list.addView(slider,FULL,host.ui.dp(48));
            }
            var subs=data.optJSONArray("subtitles");
            if (subs!=null && subs.length()>0) {
                list.addView(host.ui.button("投屏字幕",false,()->{
                    String[] labels=new String[subs.length()+1];
                    labels[0]="关闭字幕";
                    for(int i=0;i<subs.length();i++)labels[i+1]=subs.optJSONObject(i).optString("label");
                    host.present(new AlertDialog.Builder(host).setTitle("投屏字幕").setItems(labels,
                        (d,i)->send("subtitle",active,i==0?-1:subs.optJSONObject(i-1).optInt("index"))).create());
                }),rowParams());
            }
            boolean paused = data.optBoolean("paused");
            var controls = host.ui.stack(false);
            var primary = new LinearLayout.LayoutParams(0,WRAP,1);
            primary.setMarginEnd(host.ui.dp(10));
            controls.addView(host.ui.button(paused ? "继续" : "暂停",true,
                    () -> send(paused ? "play" : "pause",active)),primary);
            controls.addView(host.ui.button("停止投屏",false,() -> send("stop",active)),new LinearLayout.LayoutParams(0,WRAP,1));
            list.addView(controls,rowParams());
        }
        if(item==null){
            if(active.isEmpty())list.addView(host.ui.label("当前没有投屏，请从影片发起",15,DIM));
            list.addView(host.ui.button("刷新状态",false,()->send("list","")),rowParams());
            return;
        }
        heading(active.isEmpty()?"选择设备":"切换设备");
        if (active.isEmpty() || !item.id.equals(data.optString("activeItem")))
            list.addView(host.ui.label(item.title,15,TEXT),FULL,WRAP);
        JSONArray sharedSources = data.optJSONArray("sources");
        boolean unshared = false;
        if (sharedSources != null && !item.sourceId.isEmpty()) {
            unshared = true;
            for (int i = 0; i < sharedSources.length(); i++) {
                if (item.sourceId.equals(sharedSources.optString(i))) { unshared = false; break; }
            }
        }
        JSONArray devices = data.optJSONArray("devices");
        if (unshared) {
            var hint = host.ui.label("请先在 Mac「设置 → 投屏」中勾选当前媒体库",14,DIM);
            hint.setMaxLines(3);
            list.addView(hint, rowParams());
        } else if (devices == null || devices.length() == 0) {
            var empty = host.ui.label("未找到设备，请确认电视或投影仪已开启投屏接收",14,DIM);
            empty.setMaxLines(3);
            list.addView(empty, rowParams());
        } else for (int i = 0; i < devices.length(); i++) {
            var device = devices.optJSONObject(i);
            if (device == null) continue;
            String id=device.optString("id");
            var row=host.ui.stack(false);
            boolean playing=id.equals(active);
            row.setBackground(host.ui.box(playing?0xff153833:PANEL,14));
            var name=host.ui.button(device.optString("name"),false,()->send("cast",id));
            name.setGravity(android.view.Gravity.START|android.view.Gravity.CENTER_VERTICAL);
            name.setBackgroundColor(0);
            row.addView(name,flex());
            var tag=host.ui.label(playing?"投屏中":id.equals(data.optString("recentDevice"))?"上次使用":"投屏  ›",13,ACCENT);
            tag.setPadding(0,0,host.ui.dp(14),0);
            row.addView(tag);
            row.setOnClickListener(v->name.performClick());
            list.addView(row,rowParams());
        }
        refresh();
        if (!unshared && devices != null && devices.length()>0) {
            list.addView(compat,rowParams());
            list.addView(host.ui.label("黑屏或没有声音时，开启后重新投屏",13,DIM));
        }
    }
}
