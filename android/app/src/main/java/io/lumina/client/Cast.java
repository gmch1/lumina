package io.lumina.client;

import android.app.Dialog;
import android.view.View;
import com.google.android.material.slider.Slider;
import com.google.android.material.materialswitch.MaterialSwitch;
import com.google.android.material.progressindicator.LinearProgressIndicator;
import android.widget.*;
import org.json.*;
import static io.lumina.client.Ui.*;

final class Cast {
    private final MainActivity host;
    private final Server.Film item;
    private final long ms;
    private final Runnable onCast;
    private final Sheet sheet;
    private final Dialog dialog;
    private final LinearProgressIndicator loading;
    private final LinearLayout list;
    private final MaterialSwitch compat;
    private final android.os.Handler handler = new android.os.Handler(android.os.Looper.getMainLooper());
    private int requestSeq;
    private boolean sending;

    Cast(MainActivity host, Server.Film item, long ms, Runnable onCast) {
        this.host = host;
        this.item = item;
        this.ms = ms;
        this.onCast = onCast;
        sheet=new Sheet(host,item==null?"投屏遥控器":"投屏");
        dialog=sheet.dialog;
        compat=host.ui.toggle("兼容模式",false);
        loading=host.ui.progress();
        loading.setIndeterminate(true);
        sheet.add(loading,0);
        list=host.ui.stack(true);
        sheet.add(list,6);
    }

    void show() {
        if (!sheet.show()) return;
        list.addView(host.ui.caption(item==null?"正在获取投屏状态…":"正在搜索设备…"));
        send(item==null?"list":"refresh","");
    }

    private void send(String action, String device) {
        send(action,device,ms / 1000.0);
    }

    private void send(String action, String device, double seconds) {
        if (sending || !dialog.isShowing()) return;
        int seq = ++requestSeq;
        handler.removeCallbacksAndMessages(null);
        boolean silent = "list".equals(action);
        if (!silent) {
            sending=true;
            setEnabled(list,false);
            lastLayout=null;
            loading.setVisibility(View.VISIBLE);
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
                    sending=false;
                    if ("cast".equals(action)) onCast.run();
                    if (!dialog.isShowing()) return;
                    setEnabled(list,true);
                    loading.setVisibility(View.INVISIBLE);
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
                    if (seq != requestSeq || host.server != server || !dialog.isShowing()) return;
                    sending=false;
                    setEnabled(list,true);
                    loading.setVisibility(View.INVISIBLE);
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

    // Keep controls stable while a command is in flight. The close button lives
    // outside this list and the successful cast still hands playback to the TV.
    private static void setEnabled(View view,boolean enabled) {
        view.setEnabled(enabled);
        if (view instanceof LinearLayout row)
            for (int i=0;i<row.getChildCount();i++) setEnabled(row.getChildAt(i),enabled);
    }

    private LinearLayout.LayoutParams rowParams() {
        var p = new LinearLayout.LayoutParams(FULL, WRAP);
        p.topMargin = host.ui.dp(8);
        return p;
    }

    private void refresh() { list.addView(host.ui.button(R.drawable.ic_refresh_cw,"重新搜索",false,() -> send("refresh","")), rowParams()); }
    private void heading(String title) {
        var text = host.ui.label(title,14,ACCENT);
        text.setPadding(0,host.ui.dp(12),0,host.ui.dp(6));
        list.addView(text,FULL,WRAP);
    }

    private Slider progress;
    private String lastLayout;

    private static boolean shared(JSONArray sources, Server.Film film) {
        if (sources == null) return true; // Older servers omit the selection.
        for (int i=0; i<sources.length(); i++)
            if (!film.sourceId.isEmpty() && film.sourceId.equalsIgnoreCase(sources.optString(i))) return true;
        return false;
    }

    private void pickVideo(JSONArray sources) {
        var server = host.server;
        if (server==null || !server.canCast || server.privateSpace) return;
        var films = new java.util.ArrayList<Server.Film>();
        for (var film : server.films) if (!film.photo && !film.downloading && shared(sources,film)) films.add(film);
        if (films.isEmpty()) { host.toast("已共享的媒体库中没有可投屏的视频"); return; }
        dialog.dismiss();
        var column = host.ui.stack(true);
        int pad = host.ui.dp(8);
        var input = host.ui.input("搜索影片或剧集");
        column.addView(input,FULL,WRAP);
        var rows = Sheet.list(host);
        rows.setPadding(0,pad,0,0);
        column.addView(rows,new LinearLayout.LayoutParams(FULL,WRAP,1));
        var empty = host.ui.label("没有找到可投屏的影片",14,DIM);
        column.addView(empty,FULL,host.ui.dp(56));
        rows.setEmptyView(empty);
        var selection=new Sheet(host,"选择影片投屏");
        selection.content(column);
        var picker=selection.dialog;
        var matches = new java.util.ArrayList<Server.Film>();
        var adapter = new BaseAdapter() {
            public int getCount() { return matches.size(); }
            public Server.Film getItem(int position) { return matches.get(position); }
            public long getItemId(int position) { return position; }
            public android.view.View getView(int index, android.view.View recycled, android.view.ViewGroup parent) {
                var film = getItem(index);
                var row = recycled instanceof MediaRow previous ? previous : new MediaRow(host);
                server.cover(film,row.cover);
                row.title.setText(film.title);
                String seasonLabel = film.season <= 0 ? "特别篇" : "第 " + film.season + " 季";
                String info = film.seriesName.isEmpty() ? (film.duration>0 ? time(film.duration) : "影片")
                        : film.seriesName + " · " + seasonLabel;
                row.caption.setText(film.source.isEmpty() ? info : info+" · "+film.source);
                row.setContentDescription("投屏："+film.title);
                return row;
            }
        };
        rows.setAdapter(adapter);
        rows.setOnItemClickListener((parent,view,index,id) -> {
            if (host.server != server || !picker.isShowing()) return;
            var film = adapter.getItem(index);
            picker.dismiss();
            new Cast(host,film,film.position,()->{}).show();
        });
        java.util.function.Consumer<String> filter = query -> {
            matches.clear();
            for (var f:films) if (f.keywords.contains(query)) matches.add(f);
            adapter.notifyDataSetChanged();
        };
        input.addTextChangedListener(new android.text.TextWatcher() {
            public void beforeTextChanged(CharSequence s,int start,int count,int after) {}
            public void onTextChanged(CharSequence s,int start,int before,int count) {}
            public void afterTextChanged(android.text.Editable s) {
                filter.accept(s.toString().trim().toLowerCase(java.util.Locale.ROOT));
            }
        });
        filter.accept("");
        selection.show();
    }

    private void render(JSONObject data) {
        int position = data.optInt("position");
        data.remove("position");
        String layout = data.toString();
        if (layout.equals(lastLayout)) {
            if (progress!=null) progress.setValue(Math.max(0,Math.min(position,progress.getValueTo())));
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
                var slider = host.ui.slider("投屏进度",duration,position);
                progress = slider;
                var clock = host.ui.label(time(position*1000L)+" / "+time(duration*1000L),14,DIM);
                boolean[] touching={false};
                slider.addOnSliderTouchListener(new Slider.OnSliderTouchListener() {
                    @Override public void onStartTrackingTouch(Slider bar) {
                        touching[0]=true;
                        requestSeq++;
                        handler.removeCallbacksAndMessages(null);
                    }
                    @Override public void onStopTrackingTouch(Slider bar) {
                        touching[0]=false;
                        send("seek",active,Math.round(bar.getValue()));
                    }
                });
                slider.addOnChangeListener((bar,value,fromUser)->{
                    String positionText=time(Math.round(value)*1000L)+" / "+time(duration*1000L);
                    clock.setText(positionText);
                    if (fromUser && !touching[0]) {
                        requestSeq++;
                        handler.removeCallbacksAndMessages(null);
                        handler.postDelayed(()->{
                            if (dialog.isShowing()) send("seek",active,Math.round(value));
                        },220);
                    }
                });
                list.addView(clock);
                list.addView(slider,FULL,host.ui.dp(48));
            }
            var subs=data.optJSONArray("subtitles");
            if (subs!=null && subs.length()>0) {
                list.addView(host.ui.button("投屏字幕",false,()->{
                    String[] labels=new String[subs.length()+1];
                    labels[0]="关闭字幕";
                    for(int i=0;i<subs.length();i++)labels[i+1]=subs.optJSONObject(i).optString("label");
                    int selected=0;
                    for (int i=1;i<labels.length;i++)
                        if(subs.optJSONObject(i-1).optInt("index")==data.optInt("subtitle",-1)) selected=i;
                    Sheet.choose(host,"投屏字幕",java.util.Arrays.asList(labels),selected,
                            i->send("subtitle",active,i==0?-1:subs.optJSONObject(i-1).optInt("index")));
                }),rowParams());
            }
            if (!data.optString("nextTitle").isEmpty()) {
                var nextRow = host.ui.stack(false);
                var nextBtn = new LinearLayout.LayoutParams(0, WRAP, 1);
                nextBtn.setMarginEnd(host.ui.dp(10));
                nextRow.addView(host.ui.button("下一集",false,()->send("next",active)),nextBtn);
                var auto = host.ui.toggle("自动连播",data.optBoolean("autoNext"));
                auto.setOnClickListener(v->send(auto.isChecked()?"autoOn":"autoOff",active));
                nextRow.addView(auto,flex());
                list.addView(nextRow,rowParams());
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
        JSONArray sharedSources = data.optJSONArray("sources");
        if(item==null){
            if(active.isEmpty()) {
                var icon=host.ui.glyph(R.drawable.ic_cast,ACCENT,44);
                icon.setPadding(0,host.ui.dp(12),0,host.ui.dp(12));
                list.addView(icon,FULL,host.ui.dp(68));
                var message=host.ui.label("当前没有投屏",18,TEXT);
                message.setGravity(android.view.Gravity.CENTER);
                list.addView(message,FULL,host.ui.dp(44));
                if (sharedSources != null && sharedSources.length()==0) {
                    var hint = host.ui.label("请先在 Mac「设置 → 投屏」中选择要共享的媒体库",14,DIM);
                    hint.setMaxLines(3);
                    list.addView(hint,rowParams());
                } else list.addView(host.ui.button("选择影片投屏",true,()->pickVideo(sharedSources)),rowParams());
            }
            list.addView(host.ui.button("刷新状态",false,()->send("list","")),rowParams());
            return;
        }
        if (active.isEmpty() || !item.id.equals(data.optString("activeItem"))) {
            var film=new MediaRow(host);
            film.setBackground(host.ui.box(PANEL,14));
            host.server.cover(item,film.cover);
            film.title.setText(item.title);
            film.caption.setText(ms>0?"从 "+time(ms)+" 开始":item.details.isEmpty()?item.source:item.details);
            list.addView(film,FULL,WRAP);
        }
        heading(active.isEmpty()?"选择设备":"切换设备");
        boolean unshared = !shared(sharedSources,item);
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
            boolean playing=id.equals(active);
            String detail=playing?"正在投屏":id.equals(data.optString("recentDevice"))?"上次使用":null;
            var row=host.ui.row(R.drawable.ic_tv,device.optString("name"),detail,false,()->send("cast",id));
            row.setBackground(host.ui.box(playing?TINT:PANEL,14));
            list.addView(row,rowParams());
        }
        refresh();
        if (!unshared && devices != null && devices.length()>0) {
            list.addView(compat,rowParams());
            list.addView(host.ui.caption("如果黑屏或没有声音，请开启兼容模式后重新投屏。"));
        }
    }
}
