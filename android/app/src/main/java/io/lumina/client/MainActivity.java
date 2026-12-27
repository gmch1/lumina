package io.lumina.client;

import android.app.*;
import android.os.*;
import android.text.*;
import android.view.*;
import android.view.inputmethod.*;
import android.widget.*;
import java.util.*;
import java.util.concurrent.*;
import static io.lumina.client.Ui.*;
import io.lumina.client.Server.Film;

public final class MainActivity extends Activity {
    final ExecutorService io = Executors.newFixedThreadPool(4);
    final ExecutorService transfers = Executors.newFixedThreadPool(2);
    Ui ui;
    Server server;
    boolean started;
    FrameLayout root;
    private final Privacy privacy = new Privacy(this);
    private final Set<Dialog> overlays = new HashSet<>();
    private Offline offline;
    private int attempt;
    private int category;
    private String query = "";
    private final List<Film> visible = new ArrayList<>();
    private Film selected;
    private GridView grid;
    private LinearLayout details;
    private LinearLayout nav;
    private TextView count;
    private LinearLayout resumeSlot;
    private int sort;
    private String sourceId = "";
    private static final String[] SORTS = {"最近添加","名称","时长","未看优先"};
    private Playback playback;
    private int layout = -1;

    private int windowMode() {
        int width = root.getWidth() - root.getPaddingLeft() - root.getPaddingRight();
        return width >= ui.dp(960) ? 2 : width >= ui.dp(640) ? 1 : 0;
    }

    @Override public void onCreate(Bundle saved) {
        super.onCreate(saved);
        ui = new Ui(this);
        offline = new Offline(this);
        root = new FrameLayout(this);
        root.setBackgroundColor(BG);
        getWindow().setNavigationBarColor(BG);
        root.setOnApplyWindowInsetsListener((v, insets) -> {
            v.setPadding(insets.getSystemWindowInsetLeft(), insets.getSystemWindowInsetTop(),
                    insets.getSystemWindowInsetRight(), insets.getSystemWindowInsetBottom());
            return insets;
        });
        root.addOnLayoutChangeListener((v,l,t,r,b,ol,ot,or,ob) -> {
            if (server != null && playback == null && windowMode() != layout) v.post(() -> {
                if (server != null && playback == null && !isDestroyed() && windowMode() != layout) render(windowMode());
            });
        });
        setContentView(root);
        String savedAddress = getSharedPreferences("connection",MODE_PRIVATE).getString("server", "");
        connectPage(savedAddress, !savedAddress.isEmpty());
        if (Build.VERSION.SDK_INT >= 33)
            getOnBackInvokedDispatcher().registerOnBackInvokedCallback(0, this::back);
    }

    private void connectPage(String saved, boolean auto) {
        attempt++;
        if (server != null) server.close();
        server = null;
        selected = null;
        visible.clear();
        layout = -1;
        category = 0;
        query = "";
        sourceId = "";
        grid = null;
        details = null;
        nav = null;
        resumeSlot = null;
        count = null;
        root.removeAllViews();
        ScrollView scroll = new ScrollView(this);
        scroll.setFillViewport(true);
        LinearLayout card = ui.stack(true);
        card.setGravity(Gravity.CENTER_VERTICAL);
        int pad = ui.dp(24);
        card.setPadding(pad,pad,pad,pad);
        scroll.setBackground(ui.fade(android.graphics.drawable.GradientDrawable.Orientation.TL_BR,0xff123338,BG));
        var brand = ui.stack(false);
        brand.addView(ui.brand(),ui.dp(38),ui.dp(38));
        brand.addView(ui.label("  Lumina",24,TEXT));
        card.addView(brand,FULL,ui.dp(92));
        card.addView(ui.label("连接你的 Mac", 31, TEXT), FULL, ui.dp(66));
        TextView help = ui.label("在 Mac 的 Lumina 中开启「局域网远程访问」，连接同一个 Wi-Fi，输入显示的地址。", 15, DIM);
        help.setMaxLines(5);
        help.setPadding(0,0,0,pad);
        card.addView(help);
        EditText address = ui.input("例如 192.168.1.10:8096");

        address.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_URI);
        address.setText(saved);
        address.setSelectAllOnFocus(true);
        card.addView(address, FULL, WRAP);
        TextView message = ui.label("默认端口 8096  ·  仅在可信家庭网络使用", 13, DIM);
        message.setMaxLines(4);
        message.setPadding(0,ui.dp(12),0,ui.dp(18));
        card.addView(message);
        TextView connect = ui.button("连接媒体库", true, () -> {
            message.setText("正在连接…");
            connect(address.getText().toString(), message);
        });
        card.addView(connect, FULL, WRAP);
        var gapParams = new LinearLayout.LayoutParams(FULL, WRAP);
        gapParams.topMargin = ui.dp(10);
        card.addView(ui.button("离线视频",false,offline::show), gapParams);
        address.setImeOptions(EditorInfo.IME_ACTION_GO);
        address.setOnEditorActionListener((v,id,e) -> connect.performClick());
        if (!saved.isEmpty()) {
            var forgetParams = new LinearLayout.LayoutParams(FULL, WRAP);
            forgetParams.topMargin = ui.dp(10);
            card.addView(ui.button("忘记此地址", false, () -> {
                getSharedPreferences("connection",MODE_PRIVATE).edit().remove("server").apply();
                connectPage("", false);
            }), forgetParams);
        }
        scroll.addView(card);
        var frame = new FrameLayout(this) {
            @Override protected void onMeasure(int w, int h) {
                super.onMeasure(MeasureSpec.makeMeasureSpec(Math.min(MeasureSpec.getSize(w),ui.dp(520)),
                        MeasureSpec.EXACTLY),h);
            }
        };
        frame.addView(scroll);
        root.addView(frame, new FrameLayout.LayoutParams(FULL,FULL,Gravity.CENTER));
        if (auto) connect.performClick();
    }

    private void connect(String address, TextView message) {
        int token = ++attempt;
        Server next;
        try { next = new Server(address); }
        catch (IllegalArgumentException e) {
            message.setText("请输入局域网 IPv4 地址，端口范围为 1024–65535");
            return;
        }
        getSystemService(InputMethodManager.class).hideSoftInputFromWindow(root.getWindowToken(), 0);
        io.execute(() -> {
            try {
                Runnable install = next.load();
                runOnUiThread(() -> {
                    if (token != attempt || playback != null) { next.close(); return; }
                    if (server != null) server.close();
                    install.run();
                    server = next;
                    selected = null;
                    getSharedPreferences("connection",MODE_PRIVATE).edit().putString("server", server.base).apply();
                    render(windowMode());
                });
            } catch (Exception error) {
                next.close();
                runOnUiThread(() -> {
                    if (token != attempt) return;
                    String reason = error instanceof org.json.JSONException ? "媒体数据格式异常，请确认 Mac 端版本" :
                            error instanceof java.net.SocketTimeoutException ? "连接超时，请检查 Wi-Fi 和 Mac 防火墙" :
                            "连接失败，请检查 Mac 地址、网页服务和 Wi-Fi";
                    android.util.Log.w("Lumina", "Library request failed: " + error.getClass().getSimpleName());
                    if (server == null) message.setText(reason);
                    else toast(reason);
                });
            }
        });
    }

    void toast(String text) { Toast.makeText(this,text,Toast.LENGTH_SHORT).show(); }

    boolean present(Dialog dialog) {
        if (isFinishing() || isDestroyed() || !started) return false;
        if (server != null && server.privateSpace && dialog.getWindow() != null)
            dialog.getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        if (dialog instanceof AlertDialog && dialog.getWindow() != null) {
            var panel = ui.box(0xff131e2b,22);
            panel.setStroke(ui.dp(1),0xff263547);
            dialog.getWindow().setBackgroundDrawable(new android.graphics.drawable.InsetDrawable(panel,ui.dp(12)));
            dialog.getWindow().setDimAmount(.68f);
        }
        overlays.add(dialog);
        dialog.setOnDismissListener(d -> {
            overlays.remove(dialog);
            if (playback == dialog) {
                playback = null;
                if (server != null && !isDestroyed()) {
                    if (windowMode() != layout) render(windowMode());
                    else filter(false);
                }
            }
        });
        dialog.show();
        return true;
    }

    void dismissOverlays() {
        offline.cancel();
        for (Dialog dialog : new ArrayList<>(overlays)) dialog.dismiss();
        overlays.clear();
        playback = null;
    }

    void switchSpace(Server next) {
        attempt++;
        server = next;
        query = "";
        sourceId = "";
        selected = null;
        category = 0;
        grid = null;
        render(windowMode());
    }

    void refresh() {
        int token = ++attempt;
        Server current = server;
        io.execute(() -> {
            try {
                Runnable install = current.load();
                runOnUiThread(() -> {
                    if (token != attempt || server != current || playback != null) return;
                    install.run();
                    render(windowMode());
                });
            } catch (Exception error) {
                runOnUiThread(() -> {
                    if (token == attempt) toast("刷新失败，请检查连接");
                });
            }
        });
    }

    private void menu() {
        List<String> labels = new ArrayList<>();
        List<Runnable> actions = new ArrayList<>();
        labels.add("媒体库管理"); actions.add(() -> new Sources(this).show());
        if (!server.privateSpace) {
            if (server.canUnlock) { labels.add("隐私空间"); actions.add(privacy::open); }
            labels.add("离线视频"); actions.add(offline::show);
            labels.add("切换 Mac"); actions.add(() -> connectPage(server.base,false));
        }
        present(new AlertDialog.Builder(this).setTitle(server.name)
                .setItems(labels.toArray(new String[0]),(d,i) -> actions.get(i).run()).create());
    }

    private void render(int mode) {
        int first = grid == null ? 0 : grid.getFirstVisiblePosition();
        layout = mode;
        root.removeAllViews();
        LinearLayout row = ui.stack(false);
        root.addView(row);
        nav = ui.stack(mode > 0);
        LinearLayout body = ui.stack(true);
        if (mode > 0) {
            ScrollView rail = new ScrollView(this);
            rail.setBackgroundColor(0xff101822);
            rail.addView(nav);
            row.addView(rail, ui.dp(144), FULL);
        }
        row.addView(body, new LinearLayout.LayoutParams(0,FULL,1));
        int margin = ui.dp(mode==0 ? 16 : 20);
        body.setPadding(margin,0,margin,0);
        LinearLayout header = ui.stack(false);
        header.addView(ui.brand(),ui.dp(28),ui.dp(28));
        header.addView(ui.label(server.privateSpace ? "  隐私空间" : "  Lumina", 23, TEXT), flex());
        if (!server.privateSpace) header.addView(ui.icon(R.drawable.ic_download,"离线视频",offline::show));
        if (server.privateSpace) header.addView(ui.button("锁定",true,privacy::lock));
        header.addView(ui.icon(R.drawable.ic_refresh,"刷新",() -> {
            toast("正在刷新媒体库");
            refresh();
        }));
        header.addView(ui.icon(R.drawable.ic_more,"更多",this::menu));
        body.addView(header,FULL,ui.dp(66));
        EditText search = ui.input("搜索标题、剧集或媒体库");
        var glass = getDrawable(R.drawable.ic_search).mutate();
        glass.setTint(DIM);
        glass.setBounds(0,0,ui.dp(20),ui.dp(20));
        search.setCompoundDrawables(glass,null,null,null);
        search.setCompoundDrawablePadding(ui.dp(10));
        search.setImeOptions(EditorInfo.IME_ACTION_SEARCH |
                (server.privateSpace ? EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING : 0));
        search.setText(query);
        search.setSelection(query.length());
        search.addTextChangedListener(new TextWatcher() {
            public void beforeTextChanged(CharSequence s,int start,int count,int after) {}
            public void onTextChanged(CharSequence s,int start,int before,int count) {}
            public void afterTextChanged(Editable s) { query = s.toString(); filter(true); }
        });
        body.addView(search,FULL,WRAP);
        if (mode == 0) {
            var tabs = new HorizontalScrollView(this);
            tabs.setHorizontalScrollBarEnabled(false);
            tabs.addView(nav);
            body.addView(tabs,FULL,WRAP);
        }
        resumeSlot = ui.stack(true);
        body.addView(resumeSlot,FULL,WRAP);
        var summary = ui.stack(false);
        count = ui.label("",13,DIM);
        summary.addView(count,flex());
        if (server.sources.length() > 1) {
            var selectSource = ui.button("媒体库 ▾",false,this::selectSource);
            selectSource.setBackgroundColor(0);
            summary.addView(selectSource);
        }
        var order = ui.button(SORTS[sort] + "  ▾",false,() -> {
            present(new AlertDialog.Builder(this).setTitle("排序方式").setSingleChoiceItems(SORTS,sort,(d,index) -> {
                sort = index;
                d.dismiss();
                render(windowMode());
                grid.setSelection(0);
            }).create());
        });
        order.setPadding(ui.dp(10),0,0,0);
        order.setBackgroundColor(0);
        order.setTextColor(ACCENT);
        summary.addView(order);
        body.addView(summary,FULL,ui.dp(48));
        details = null;
        if (mode == 2) {
            ScrollView side = new ScrollView(this);
            details = ui.stack(true);
            details.setPadding(margin,margin,margin,margin);
            side.addView(details);
            side.setBackgroundColor(0xff111b29);
            row.addView(side,ui.dp(304),FULL);
        }
        grid = new GridView(this) {
            int previousColumns;
            @Override protected void onMeasure(int w, int h) {
                int columns = Math.max(1, (MeasureSpec.getSize(w) + ui.dp(12)) / ui.dp(150));
                if (previousColumns != columns) {
                    previousColumns = columns;
                    setNumColumns(columns);
                }
                super.onMeasure(w,h);
            }
        };
        grid.setHorizontalSpacing(ui.dp(12));
        grid.setVerticalSpacing(ui.dp(17));
        grid.setVerticalScrollBarEnabled(false);
        grid.setPadding(0,0,0,ui.dp(24));
        grid.setClipToPadding(false);
        grid.setStretchMode(GridView.STRETCH_COLUMN_WIDTH);
        grid.setAdapter(new Covers());
        grid.setOnItemClickListener((parent,v,i,id) -> {
            selected = visible.get(i);
            if (details == null) play(selected);
            else { showSelection(); ((Covers)grid.getAdapter()).notifyDataSetChanged(); }
        });
        grid.setOnItemLongClickListener((parent,v,i,id) -> {
            actions(visible.get(i));
            return true;
        });
        body.addView(grid,fill());
        tabs();
        filter(false);
        grid.setSelection(first);
    }

    private void actions(Film film) {
        if (film.downloading) { toast("下载尚未完成"); return; }
        if (film.photo) { play(film); return; }
        List<String> options = new ArrayList<>(Arrays.asList("播放","从头播放"));
        if (server.canCast) options.add("投屏");
        if (!server.privateSpace) options.add("下载原画");
        options.add(film.watched ? "标为未看" : "标为已看");
        if (film.position > 0) options.add("重置进度");
        present(new AlertDialog.Builder(this).setTitle(film.title)
                .setItems(options.toArray(new String[0]),(d,which) -> {
                    switch (options.get(which)) {
                        case "投屏" -> new Cast(this,film,film.position,()->{}).show();
                        case "下载原画" -> offline.save(film);
                        case "标为已看","标为未看" -> updateHistory(film,"watched");
                        case "重置进度" -> updateHistory(film,"reset-progress");
                        default -> play(film, which == 1 ? 0 : film.position);
                    }
                }).create());
    }

    private void updateHistory(Film film,String action) {
        Server current = server;
        current.updateHistory(film,action,success -> runOnUiThread(() -> {
            if (server != current || isDestroyed()) return;
            if (success) refresh();
            else toast("观看状态更新失败，请刷新媒体库");
        }));
    }

    private void tabs() {
        nav.removeAllViews();
        int pad = ui.dp(8);
        nav.setPadding(layout>0 ? pad : 0,layout>0 ? ui.dp(32) : ui.dp(10),0,0);
        String[] titles = {"全部","继续观看","电影","剧集","家庭视频","照片"};
        for (int i = 0; i < titles.length; i++) {
            int index = i;
            var params = new LinearLayout.LayoutParams(layout > 0 ? FULL : WRAP, WRAP);
            params.setMargins(0,0,pad,layout > 0 ? pad : 0);
            var tab = ui.button(titles[i],false,() -> {
                category = index;
                tabs();
                filter(true);
            });
            tab.setMinHeight(ui.dp(layout > 0 ? 48 : 40));
            tab.setTextColor(category == i ? ACCENT : DIM);
            tab.setBackground(ui.box(category == i ? 0xff153833 : 0,18));
            tab.setSelected(category == i);
            if (layout > 0) tab.setGravity(Gravity.START | Gravity.CENTER_VERTICAL);
            nav.addView(tab,params);
        }
    }

    private void selectSource() {
        List<String> names = new ArrayList<>(), ids = new ArrayList<>();
        names.add("全部媒体库");
        ids.add("");
        for (int i=0; i<server.sources.length(); i++) {
            var source = server.sources.optJSONObject(i);
            if (source == null || source.optString("id").isEmpty()) continue;
            names.add(source.optString("name"));
            ids.add(source.optString("id"));
        }
        present(new AlertDialog.Builder(this).setTitle("筛选媒体库")
                .setSingleChoiceItems(names.toArray(new String[0]),ids.indexOf(sourceId),(dialog,i) -> {
                    sourceId = ids.get(i);
                    dialog.dismiss();
                    filter(true);
                }).create());
    }

    private void filter(boolean reset) {
        String location = server.name;
        if (!sourceId.isEmpty()) {
            boolean found = false;
            for (int i=0; i<server.sources.length(); i++) {
                var source = server.sources.optJSONObject(i);
                if (source != null && sourceId.equals(source.optString("id"))) {
                    location = source.optString("name");
                    found = true;
                    break;
                }
            }
            if (!found || server.sources.length() < 2) { sourceId = ""; location = server.name; }
        }
        String key = query.trim().toLowerCase(Locale.ROOT);
        visible.clear();
        for (Film f : category == 1 ? server.resume : server.films) {
            if (!sourceId.isEmpty() && !sourceId.equals(f.sourceId)) continue;
            boolean include = switch (category) {
                case 2 -> f.kind.equals("movie");
                case 3 -> f.kind.equals("episode");
                case 4 -> f.kind.equals("video");
                case 5 -> f.photo;
                default -> true;
            };
            if (include && f.keywords.contains(key)) visible.add(f);
        }
        switch (sort) {
            case 1 -> visible.sort(Comparator.comparing(f -> f.title,String.CASE_INSENSITIVE_ORDER));
            case 2 -> visible.sort(Comparator.comparingLong((Film f) -> f.duration).reversed());
            case 3 -> visible.sort(Comparator.comparing(f -> f.watched));
        }
        resumeSlot.removeAllViews();
        if (layout != 2 && sourceId.isEmpty() && key.isEmpty() && category == 0 && !server.resume.isEmpty()
                && root.getHeight() >= ui.dp(660)) {
            var film = server.resume.get(0);
            var card = ui.stack(false);
            card.setPadding(ui.dp(12),ui.dp(12),ui.dp(10),ui.dp(12));
            var fade = ui.fade(android.graphics.drawable.GradientDrawable.Orientation.LEFT_RIGHT,0xff1c363e,0xff12232d);
            fade.setCornerRadius(ui.dp(18));
            card.setBackground(fade);
            var image = ui.image();
            server.cover(film,image);
            card.addView(image,ui.dp(100),ui.dp(68));
            var info = ui.stack(true);
            info.setPadding(ui.dp(12),0,0,0);
            info.addView(ui.label("继续观看  ·  "+time(film.position),12,ACCENT));
            info.addView(ui.label(film.title,16,TEXT),FULL,ui.dp(32));
            card.addView(info,flex());
            var arrow = ui.icon(R.drawable.ic_play,"继续播放",() -> play(film));
            arrow.setColorFilter(ACCENT);
            card.addView(arrow);
            card.setOnClickListener(v -> play(film));
            var params = new LinearLayout.LayoutParams(FULL,WRAP);
            params.topMargin = ui.dp(12);
            resumeSlot.addView(card,params);
        }
        if (!visible.contains(selected)) selected = visible.isEmpty() ? null : visible.get(0);
        boolean photos = category == 5 || visible.stream().anyMatch(f -> f.photo);
        String summary = visible.isEmpty() ? (photos ? "暂无匹配的照片" : "暂无匹配的视频")
                : visible.size() + (photos ? " 项媒体" : " 部视频");
        count.setText(location + "   /   " + summary);
        ((Covers)grid.getAdapter()).notifyDataSetChanged();
        if (reset) grid.setSelection(0);
        showSelection();
    }

    private void showSelection() {
        if (details == null) return;
        details.removeAllViews();
        Film f = selected;
        if (f == null) return;
        var image = ui.image();
        server.cover(f,image);
        details.addView(image,FULL,ui.dp(160));
        var title = ui.label(f.title,22,TEXT);
        title.setMaxLines(4);
        title.setPadding(0,ui.dp(20),0,ui.dp(8));
        details.addView(title);
        details.addView(ui.label(f.source,14,ACCENT));
        details.addView(ui.label(f.details,14,DIM),FULL,ui.dp(54));
        if (f.downloading) { details.addView(ui.label("下载未完成",14,DIM)); return; }
        if (f.photo) {
            details.addView(ui.button("查看照片",true,() -> play(f)),FULL,WRAP);
            return;
        }
        var primaryParams = new LinearLayout.LayoutParams(FULL, WRAP);
        details.addView(ui.button(f.position > 0 ? "继续播放   " + time(f.position) : "播放",true,() -> play(f)), primaryParams);
        java.util.function.BiConsumer<String, Runnable> addSecondary = (label, act) -> {
            var p = new LinearLayout.LayoutParams(FULL, WRAP);
            p.topMargin = ui.dp(8);
            details.addView(ui.button(label, false, act), p);
        };
        if (f.position > 0) addSecondary.accept("从头播放", () -> play(f,0));
        if (server.canCast) addSecondary.accept("投屏", () -> new Cast(this,f,f.position,()->{}).show());
        if (!server.privateSpace) addSecondary.accept("下载原画", () -> offline.save(f));
        addSecondary.accept(f.watched ? "标为未看" : "标为已看", () -> updateHistory(f,"watched"));
        if (f.position > 0) addSecondary.accept("重置进度", () -> updateHistory(f,"reset-progress"));
    }

    private final class Covers extends BaseAdapter {
        public int getCount() { return visible.size(); }
        public Film getItem(int i) { return visible.get(i); }
        public long getItemId(int i) { return i; }
        public View getView(int i, View recycled, ViewGroup parent) {
            Tile tile = recycled == null ? new Tile() : (Tile)recycled;
            tile.bind(getItem(i),grid.getColumnWidth());
            return tile;
        }
    }

    private final class Tile extends LinearLayout {
        final FrameLayout poster = new FrameLayout(MainActivity.this);
        final ImageView image = ui.image();
        final TextView badge = ui.label("",11,TEXT);
        final TextView title = ui.label("",15,TEXT);
        final TextView meta = ui.label("",12,DIM);
        final ProgressBar progress = new ProgressBar(MainActivity.this,null,android.R.attr.progressBarStyleHorizontal);
        final ImageButton more;
        Film film;

        Tile() {
            super(MainActivity.this);
            setOrientation(VERTICAL);
            poster.setBackground(ui.box(PANEL,12));
            poster.setClipToOutline(true);
            poster.addView(image);
            badge.setBackground(ui.box(0xcc080c12,6));
            badge.setPadding(ui.dp(6),ui.dp(2),ui.dp(6),ui.dp(2));
            var badgeParams = new FrameLayout.LayoutParams(WRAP,WRAP,Gravity.END|Gravity.BOTTOM);
            badgeParams.setMargins(0,0,ui.dp(7),ui.dp(7));
            poster.addView(badge,badgeParams);
            progress.setProgressTintList(android.content.res.ColorStateList.valueOf(ACCENT));
            progress.setProgressBackgroundTintList(android.content.res.ColorStateList.valueOf(0x77ffffff));
            poster.addView(progress,new FrameLayout.LayoutParams(FULL,ui.dp(4),Gravity.BOTTOM));
            addView(poster,FULL,ui.dp(90));
            var line = ui.stack(false);
            var text = ui.stack(true);
            text.addView(title,FULL,ui.dp(28));
            text.addView(meta,FULL,ui.dp(18));
            line.addView(text,flex());
            more = ui.icon(R.drawable.ic_more,"影片操作",() -> actions(film));
            more.setFocusable(false);
            more.setColorFilter(DIM);
            more.setPadding(ui.dp(8),ui.dp(8),0,ui.dp(8));
            line.addView(more,ui.dp(32),ui.dp(46));
            addView(line,FULL,WRAP);
        }

        void bind(Film f,int width) {
            film = f;
            int h = Math.max(ui.dp(78),width*9/16);
            if (poster.getLayoutParams().height != h) {
                poster.getLayoutParams().height = h;
                poster.requestLayout();
            }
            server.cover(f,image);
            boolean chosen = details != null && selected == f;
            title.setText(f.title);
            title.setTextColor(chosen ? ACCENT : TEXT);
            if (chosen) {
                var border = ui.box(0,12);
                border.setStroke(ui.dp(2),ACCENT);
                poster.setForeground(border);
            } else poster.setForeground(null);
            String tag = f.downloading ? "下载中" : f.watched ? "已看" :
                    f.duration > 0 ? time(f.duration) : "";
            badge.setText(tag);
            badge.setVisibility(tag.isEmpty() ? GONE : VISIBLE);
            progress.setVisibility(f.duration > 0 && f.position > 0 ? VISIBLE : GONE);
            progress.setProgress(f.duration > 0 ? (int)(100.0*f.position/f.duration) : 0);
            more.setVisibility(f.photo ? GONE : VISIBLE);
            meta.setText(f.cardInfo.isEmpty() ? f.source : f.cardInfo);
        }
    }

    void play(Film f) { play(f,f.position); }
    private void play(Film f,long position) {
        if (f.downloading) { toast("下载尚未完成"); return; }
        if (playback != null) return;
        if (f.photo) {
            List<Film> photos = new ArrayList<>();
            for (Film item : visible) if (item.photo && !item.downloading) photos.add(item);
            if (photos.contains(f)) present(new PhotoViewer(this,photos,f));
            return;
        }
        if (isFinishing() || isDestroyed() || !started) return;
        attempt++;
        Playback next = new Playback(this,f,position);
        if (!present(next)) {
            getWindow().setBackgroundDrawable(new android.graphics.drawable.ColorDrawable(BG));
            return;
        }
        playback = next;
    }

    private void back() {
        if (server != null && (!query.isEmpty() || !sourceId.isEmpty() || category != 0)) {
            query = "";
            sourceId = "";
            category = 0;
            render(layout);
            grid.setSelection(0);
        } else if (server != null && server.privateSpace) privacy.lock();
        else finish();
    }

    // Android 13+ uses the OnBackInvokedCallback registered in onCreate.
    @android.annotation.SuppressLint("GestureBackNavigation")
    @Override public void onBackPressed() { back(); }
    @Override protected void onStop() {
        started = false;
        privacy.lock();
        offline.cancel();
        if (playback != null) playback.suspend();
        for (Dialog dialog : new ArrayList<>(overlays)) if (dialog != playback) dialog.dismiss();
        super.onStop();
    }
    @Override protected void onStart() {
        super.onStart();
        started = true;
        if (playback != null) playback.restore();
    }
    @Override protected void onDestroy() {
        attempt++;
        dismissOverlays();
        if (server != null) server.close();
        io.shutdownNow();
        transfers.shutdownNow();
        super.onDestroy();
    }
}
