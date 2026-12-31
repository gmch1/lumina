package io.lumina.client;

import android.app.*;
import com.google.zxing.integration.android.IntentIntegrator;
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
    private int refreshing=-1;
    private Nearby nearby;
    private LinearLayout devices;
    private EditText connectionAddress;
    private TextView connectionMessage;
    private final Handler reconnect = new Handler(Looper.getMainLooper());
    private int retryDelay = 2;

    private void discover() {
        if (started && server == null && devices != null && nearby == null) {
            nearby = new Nearby(this, devices, address -> {
                connectionAddress.setText(address);
                connectionMessage.setText("正在连接…");
                connect(address,connectionMessage);
            });
            nearby.start();
        }
    }

    private void stopDiscovery() {
        if (nearby != null) nearby.stop();
        nearby = null;
    }

    private void retry(int token, Runnable action) {
        if (!started || token != attempt) return;
        reconnect.removeCallbacksAndMessages(null);
        reconnect.postDelayed(() -> {
            if (started && token == attempt && playback == null) action.run();
        }, retryDelay * 1000L);
        retryDelay = Math.min(30, retryDelay * 2);
    }

    @Override protected void onActivityResult(int code, int result, android.content.Intent data) {
        var scan = IntentIntegrator.parseActivityResult(code,result,data);
        if (scan == null) { super.onActivityResult(code,result,data); return; }
        if (scan.getContents() == null || connectionAddress == null || server != null) return;
        try {
            var target = new Server(scan.getContents());
            connectionAddress.setText(target.base);
            connectionMessage.setText("请核对 Mac 地址，再点连接媒体库");
            target.close();
        } catch (IllegalArgumentException e) {
            connectionMessage.setText("请扫描 Lumina 网页服务的局域网地址二维码");
        }
    }
    private static final int LIBRARY = -1;
    private int category;
    private ScrollView libraryPage;
    private LinearLayout catalog;
    private String query = "";
    private final List<Film> visible = new ArrayList<>();
    private Film selected;
    private GridView grid;
    private LinearLayout details;
    private LinearLayout nav;
    private TextView count;
    private LinearLayout resumeSlot, emptySlot;
    private int sort;
    private String sourceId = "";
    private static final String[] SORTS = {"最近添加","名称","时长","未看优先"};
    private Playback playback;
    private int layout = -1;
    private boolean tallLayout;
    private LinearLayout warningSlot;
    private static final String[] CATEGORIES = {"全部","继续观看","电影","剧集","家庭视频","照片","继续追剧","收藏","稍后观看"};
    private boolean searching;
    private int beforeSearch;
    private String sourceBeforeSearch = "";
    private EditText searchField;
    private LinearLayout bottomNav;
    private TextView pageTitle;
    private final Map<String,Integer> positions = new HashMap<>();
    private String positionKey() { return category+"/"+sourceId; }
    private void resetNavigation() {
        searching=false;
        beforeSearch=0;
        sourceBeforeSearch="";
        searchField=null;
        bottomNav=null;
        libraryPage=null;
        catalog=null;
        pageTitle=null;
        positions.clear();
    }

    private int windowMode() {
        int width = root.getWidth() - root.getPaddingLeft() - root.getPaddingRight();
        if (ui.tv) return 1;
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
            if (Build.VERSION.SDK_INT >= 30) {
                var pad = insets.getInsets(android.view.WindowInsets.Type.systemBars()
                        | android.view.WindowInsets.Type.displayCutout());
                v.setPadding(pad.left, pad.top, pad.right, pad.bottom);
            } else if (Build.VERSION.SDK_INT >= 28) {
                var cut = insets.getDisplayCutout();
                v.setPadding(Math.max(insets.getSystemWindowInsetLeft(), cut == null ? 0 : cut.getSafeInsetLeft()),
                        Math.max(insets.getSystemWindowInsetTop(), cut == null ? 0 : cut.getSafeInsetTop()),
                        Math.max(insets.getSystemWindowInsetRight(), cut == null ? 0 : cut.getSafeInsetRight()),
                        Math.max(insets.getSystemWindowInsetBottom(), cut == null ? 0 : cut.getSafeInsetBottom()));
            } else {
                v.setPadding(insets.getSystemWindowInsetLeft(), insets.getSystemWindowInsetTop(),
                        insets.getSystemWindowInsetRight(), insets.getSystemWindowInsetBottom());
            }
            return insets;
        });
        root.addOnLayoutChangeListener((v,l,t,r,b,ol,ot,or,ob) -> {
            if (server == null || playback != null) return;
            int nextMode = windowMode();
            boolean nextTall = root.getHeight() >= ui.dp(660);
            if (nextMode != layout) v.post(() -> {
                if (server != null && playback == null && !isDestroyed() && windowMode() != layout) render(windowMode());
            });
            else if (nextTall != tallLayout) v.post(() -> {
                if (server != null && playback == null && !isDestroyed() && grid != null && windowMode() == layout) {
                    tallLayout = root.getHeight() >= ui.dp(660);
                    filter(false);
                }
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
        stopDiscovery();
        retryDelay = 2;
        if (server != null) server.close();
        server = null;
        selected = null;
        visible.clear();
        layout = -1;
        resetNavigation();
        category = 0;
        query = "";
        sourceId = "";
        grid = null;
        details = null;
        nav = null;
        resumeSlot = null;
        warningSlot = null;
        count = null;
        root.removeAllViews();
        ScrollView scroll = new ScrollView(this);
        scroll.setFillViewport(true);
        LinearLayout card = ui.stack(true);
        card.setGravity(Gravity.TOP);
        int pad = ui.dp(24);
        card.setPadding(pad,pad,pad,pad);
        scroll.setBackground(ui.fade(android.graphics.drawable.GradientDrawable.Orientation.TL_BR,0xff10292f,BG));
        var brand = ui.stack(false);
        brand.addView(ui.brand(),ui.dp(38),ui.dp(38));
        brand.addView(ui.label("  Lumina",24,TEXT));
        card.addView(brand,FULL,ui.dp(70));
        card.addView(ui.label("连接 Mac", 28, TEXT), FULL, ui.dp(66));
        TextView help = ui.label("连接同一网络后，在 Mac 的 Lumina 中打开「设置 → 网页服务」。", 15, DIM);
        help.setMaxLines(5);
        help.setLineSpacing(ui.dp(4),1);
        help.setPadding(0,0,0,pad);
        card.addView(help);
        devices = ui.stack(true);
        card.addView(devices,FULL,WRAP);
        card.addView(ui.label(ui.tv?"选择附近的 Mac 或输入地址":"输入地址或扫码",14,DIM),FULL,ui.dp(44));
        EditText address = ui.input("例如 192.168.1.10:8096");

        address.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_URI);
        address.setText(saved);
        address.setSelectAllOnFocus(true);
        card.addView(address, FULL, WRAP);
        TextView message = ui.label("默认端口 8096，请在可信网络中连接", 13, DIM);
        message.setMaxLines(4);
        message.setPadding(0,ui.dp(12),0,ui.dp(18));
        card.addView(message);
        connectionAddress = address;
        connectionMessage = message;
        address.addTextChangedListener(new TextWatcher() {
            public void beforeTextChanged(CharSequence s,int start,int count,int after) {}
            public void onTextChanged(CharSequence s,int start,int before,int count) {}
            public void afterTextChanged(Editable s) {
                attempt++;
                retryDelay = 2;
                reconnect.removeCallbacksAndMessages(null);
                message.setText("请在可信网络中连接");
            }
        });
        TextView connect = ui.button("连接媒体库", true, () -> {
            message.setText("正在连接…");
            connect(address.getText().toString(), message);
        });
        var actions = ui.stack(false);
        var manual = new LinearLayout.LayoutParams(0, WRAP, 1);
        manual.setMarginEnd(ui.dp(10));
        actions.addView(connect,manual);
        if (!ui.tv) actions.addView(ui.button("扫码连接", false, () -> {
            attempt++;
            new IntentIntegrator(this).setDesiredBarcodeFormats(IntentIntegrator.QR_CODE)
                    .setPrompt("扫描 Lumina 网页服务二维码").setBeepEnabled(false)
                    .setBarcodeImageEnabled(false).initiateScan();
        }),new LinearLayout.LayoutParams(0, WRAP, 1));
        card.addView(actions,FULL,WRAP);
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

        discover();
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
                    stopDiscovery();
                    devices = null;
                    connectionMessage = null;
                    connectionAddress = null;
                    retryDelay = 2;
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
                    if (server == null) {
                        message.setText(reason);
                        if (error instanceof java.io.IOException && !(error instanceof Server.Failure)
                                && address.equals(connectionAddress.getText().toString())) {
                            message.setText(reason + "，" + retryDelay + " 秒后重试");
                            retry(token, () -> connect(address,message));
                        }
                    }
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
                    if (ui.tv && grid!=null) {
                        var currentGrid=grid;
                        int index=visible.indexOf(selected);
                        currentGrid.post(()->{
                            if (currentGrid!=grid || playback!=null || !currentGrid.isShown()) return;
                            currentGrid.requestFocus();
                            if (index>=0 && index<visible.size()) currentGrid.setSelection(index);
                        });
                    }
                    if (started && server.progressSessions) refresh();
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
        resetNavigation();
        query = "";
        sourceId = "";
        selected = null;
        category = 0;
        grid = null;
        render(windowMode());
    }

    void refresh() {
        int token = ++attempt;
        refreshing=token;
        Server current = server;
        current.afterWrites(() -> runOnUiThread(() -> {
            if (token != attempt || server != current || !started) return;
            loadLibrary(token, current);
        }));
    }

    private void loadLibrary(int token, Server current) {
        io.execute(() -> {
            try {
                var install = current.load();
                runOnUiThread(() -> {
                    if (token != attempt || server != current || playback != null) return;
                    refreshing=-1;
                    retryDelay = 2;
                    if (install==null) return;
                    install.run();
                    if (install.rebuild() || layout!=windowMode()) render(windowMode());
                    else filter(false);
                });
            } catch (Exception error) {
                runOnUiThread(() -> {
                    if (token != attempt || !started) return;
                    refreshing=-1;
                    if (retryDelay == 2) toast("刷新失败，正在尝试重连");
                    if (!current.privateSpace) retry(token,this::refresh);
                });
            }
        });
    }

    private void menu() {
        List<String> labels = new ArrayList<>();
        List<Runnable> actions = new ArrayList<>();
        if (!server.privateSpace && (ui.tv || layout>0)) {
            labels.add(ui.tv?"退出电视布局":"切换到电视布局");
            actions.add(()->{
                getSharedPreferences("layout",0).edit().putBoolean("tv",!ui.tv).apply();
                ui=new Ui(this);
                render(windowMode());
            });
        }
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
        if (mode>0) searching=false;
        else if (layout>0) {
            // Saved lists on phones are global. A tablet search becomes a phone search.
            if (category==7 || category==8) sourceId="";
            if (!query.isEmpty()) {
                beforeSearch=category;
                sourceBeforeSearch=sourceId;
                searching=true;
                category=0;
                sourceId="";
            }
        }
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
            row.addView(rail, ui.dp(ui.tv ? 174 : 144), FULL);
        }
        row.addView(body, new LinearLayout.LayoutParams(0,FULL,1));
        if (ui.tv) row.setPadding(ui.dp(22),ui.dp(12),ui.dp(22),ui.dp(12));
        int margin = ui.dp(mode==0 ? 16 : 20);
        if (mode>0) body.setPadding(margin,0,margin,0);
        LinearLayout header = ui.stack(false);
        header.addView(ui.brand(),ui.dp(28),ui.dp(28));
        pageTitle=ui.label(server.privateSpace ? "  隐私空间" : "  Lumina",22,TEXT);
        header.addView(pageTitle,flex());
        if (server.canCast) header.addView(ui.icon(R.drawable.ic_cast,"投屏遥控器",
                () -> new Cast(this,null,0,()->{}).show()));

        if (server.privateSpace) header.addView(ui.button("锁定",true,privacy::lock));
        header.addView(ui.icon(R.drawable.ic_refresh,"刷新",() -> {
            toast("正在刷新媒体库");
            refresh();
        }));
        if (mode > 0) header.addView(ui.icon(R.drawable.ic_more,"更多",this::menu));
        body.addView(header,FULL,ui.dp(66));
        warningSlot = ui.stack(true);
        body.addView(warningSlot,FULL,WRAP);
        libraryPage = new ScrollView(this);
        body.addView(libraryPage,fill());
        catalog = ui.stack(true);
        if (mode==0) {
            for (View section:new View[]{header,warningSlot,libraryPage,catalog})
                section.setPadding(margin,0,margin,0);
        }
        body.addView(catalog,fill());
        EditText search = ui.input(mode==0 ? "搜索全部影片、剧集和照片" : "搜索当前分类");
        searchField=search;
        search.setVisibility(mode==0 && !searching && query.isEmpty() ? View.GONE : View.VISIBLE);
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
            public void afterTextChanged(Editable s) {
                if (searchField!=search || query.contentEquals(s)) return;
                query = s.toString();
                filter(true);
            }
        });
        catalog.addView(search,FULL,WRAP);
        if (mode == 0) catalog.addView(nav,FULL,WRAP);
        resumeSlot = ui.stack(true);
        catalog.addView(resumeSlot,FULL,WRAP);
        var summary = ui.stack(false);
        count = ui.label("",13,DIM);
        summary.addView(count,flex());
        if (mode > 0 && server.sources.length() > 1) {
            var selectSource = ui.tool("媒体库 ▾",this::selectSource);
            summary.addView(selectSource);
        }
        var order = ui.tool(SORTS[sort] + "  ▾",() -> {
            present(new AlertDialog.Builder(this).setTitle("排序方式").setSingleChoiceItems(SORTS,sort,(d,index) -> {
                sort = index;
                d.dismiss();
                render(windowMode());
                grid.setSelection(0);
            }).create());
        });
        order.setTextColor(ACCENT);
        summary.addView(order);
        catalog.addView(summary,FULL,ui.dp(48));
        emptySlot=ui.stack(true);
        catalog.addView(emptySlot,FULL,WRAP);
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
                int columns = Math.max(1, (MeasureSpec.getSize(w) + ui.dp(12)) / ui.dp(ui.tv?232:150));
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
        if (ui.tv) {
            grid.setSelector(ui.focusRing());
            grid.setDrawSelectorOnTop(true);
            final boolean[] longPressed = {false};
            grid.setOnKeyListener((v,code,event)->{
                int index=grid.getSelectedItemPosition();
                if (code==KeyEvent.KEYCODE_DPAD_CENTER || code==KeyEvent.KEYCODE_ENTER || code==KeyEvent.KEYCODE_BUTTON_A) {
                    if (event.getAction()==KeyEvent.ACTION_DOWN) {
                        if (event.getRepeatCount()==0) {
                            longPressed[0]=false;
                        } else if (!longPressed[0]) {
                            longPressed[0]=true;
                            if (index<0) index=grid.getFirstVisiblePosition();
                            if (index>=0 && index<visible.size()) {
                                var item=visible.get(index);
                                if (grouped(item)) Episodes.show(this,item,this::play);
                                else actions(item);
                            }
                        }
                        return true;
                    }
                    if (event.getAction()==KeyEvent.ACTION_UP) {
                        boolean consumed=longPressed[0];
                        longPressed[0]=false;
                        if (!consumed && !event.isCanceled()) {
                            if (index<0) index=grid.getFirstVisiblePosition();
                            if (index>=0 && index<visible.size())
                                grid.performItemClick(grid.getChildAt(index-grid.getFirstVisiblePosition()),index,index);
                        }
                        return true;
                    }
                    return true;
                }
                if (code!=KeyEvent.KEYCODE_MENU && code!=KeyEvent.KEYCODE_BUTTON_Y) return false;
                if (event.getAction()==KeyEvent.ACTION_DOWN && event.getRepeatCount()==0 && index>=0 && index<visible.size()) {
                    var item=visible.get(index);
                    if (grouped(item)) Episodes.show(this,item,this::play);
                    else actions(item);
                }
                return true;
            });
            grid.setOnFocusChangeListener((v,focused)->grid.setSelector(focused?ui.focusRing():ui.box(0,0)));
        }
        grid.setAdapter(new Covers());
        grid.setOnItemClickListener((parent,v,i,id) -> {
            selected = visible.get(i);
            if (details != null) {
                showSelection();
                ((Covers)grid.getAdapter()).notifyDataSetChanged();
            } else if (grouped(selected)) {
                Episodes.show(this,selected,this::play);
            } else {
                play(selected);
            }
        });
        grid.setOnItemLongClickListener((parent,v,i,id) -> {
            if (grouped(visible.get(i))) Episodes.show(this,visible.get(i),this::play);
            else actions(visible.get(i));
            return true;
        });
        catalog.addView(grid,fill());
        bottomNav = mode == 0 ? ui.stack(false) : null;
        if (bottomNav != null) {
            bottomNav.setBackgroundColor(0xff101924);
            body.addView(bottomNav,FULL,WRAP);
        }
        tabs();
        filter(false);
        grid.setSelection(first);
        if (ui.tv && category!=LIBRARY && !visible.isEmpty()) grid.requestFocus();
    }

    private void actions(Film film) {
        if (film.downloading) { toast("下载尚未完成"); return; }
        if (film.photo) { play(film); return; }
        List<String> options = new ArrayList<>();
        options.add(film.position > 0 ? "继续播放" : "播放");
        if (film.position > 0) options.add("从头播放");
        options.add("影片详情");
        if (server.canCast) options.add("投屏");
        if (!server.privateSpace) {
            options.add(film.favorite ? "移出收藏" : "加入收藏");
            options.add(film.later ? "移出稍后观看" : "加入稍后观看");
        }
        if (!server.privateSpace) options.add("下载原画");
        options.add(film.watched ? "标为未看" : "标为已看");
        if (film.position > 0) options.add("重置进度");
        present(new AlertDialog.Builder(this).setTitle(film.title)
                .setItems(options.toArray(new String[0]),(d,which) -> {
                    switch (options.get(which)) {
                        case "加入收藏","移出收藏" -> saveToList(film,"favorites",!film.favorite);
                        case "加入稍后观看","移出稍后观看" -> saveToList(film,"later",!film.later);
                        case "投屏" -> new Cast(this,film,film.position,()->{}).show();
                        case "下载原画" -> offline.save(film);
                        case "标为已看","标为未看" -> updateHistory(film,"watched");
                        case "重置进度" -> updateHistory(film,"reset-progress");
                        case "影片详情" -> filmDetails(film);
                        case "从头播放" -> play(film,0);
                        default -> play(film);
                    }
                }).create());
    }

    private void filmDetails(Film film) {
        var column = ui.stack(true);
        int pad = ui.dp(18);
        column.setPadding(pad,pad,pad,pad);
        var image = ui.image();
        server.cover(film,image);
        column.addView(image,FULL,ui.dp(160));
        var title=ui.label(film.title,20,TEXT);
        title.setMaxLines(3);
        title.setPadding(0,pad,0,ui.dp(8));
        column.addView(title);
        var meta=ui.label(film.source.isEmpty()?film.details:film.source+(film.details.isEmpty()?"":"  ·  "+film.details),14,DIM);
        meta.setMaxLines(3);
        column.addView(meta);
        if (film.position>0) column.addView(ui.label("上次看到 "+time(film.position),14,ACCENT),FULL,ui.dp(40));
        var scroll = new ScrollView(this);
        scroll.addView(column);
        var dialog=new AlertDialog.Builder(this).setView(scroll).setNegativeButton("关闭",null)
                .setPositiveButton(film.position>0?"继续播放":"播放",(v,i)->play(film));
        if(server.canCast)dialog.setNeutralButton("投屏",(v,i)->new Cast(this,film,film.position,()->{}).show());
        present(dialog.create());
    }

    private void saveToList(Film film, String key, boolean saved) {
        Server current = server;
        if (current.privateSpace) return;
        current.afterWrites(() -> {
            try {
                current.request("saved",new org.json.JSONObject().put("item",film.id).put("list",key).put("saved",saved));
                runOnUiThread(() -> { if (server==current && started) refresh(); });
            } catch (Exception error) {
                runOnUiThread(() -> { if (server==current && started) toast("列表更新失败，请检查 Mac 连接和版本"); });
            }
        });
    }

    private void updateHistory(Film film,String action) {
        Server current = server;
        current.updateHistory(film,action,success -> runOnUiThread(() -> {
            if (server != current || isDestroyed()) return;
            if (success) refresh();
            else toast("观看状态更新失败，请刷新媒体库");
        }));
    }

    private void go(int next, String source, boolean search) {
        if (searching && search) {
            searchField.requestFocus();
            getSystemService(InputMethodManager.class).showSoftInput(searchField,InputMethodManager.SHOW_IMPLICIT);
            return;
        }
        if (search) { beforeSearch=category; sourceBeforeSearch=sourceId; }
        if (!searching) positions.put(positionKey(),grid.getFirstVisiblePosition());
        category = next;
        sourceId = source;
        searching = search;
        query="";
        if (searchField.length()>0) searchField.setText("");
        tabs();
        searchField.setVisibility(layout > 0 || search ? View.VISIBLE : View.GONE);
        if (search) {
            searchField.requestFocus();
            searchField.post(() -> {
                if (searchField!=null && searching) getSystemService(InputMethodManager.class)
                        .showSoftInput(searchField,InputMethodManager.SHOW_IMPLICIT);
            });
        } else getSystemService(InputMethodManager.class).hideSoftInputFromWindow(root.getWindowToken(),0);
        filter(false);
        grid.setSelection(search ? 0 : positions.getOrDefault(positionKey(),0));
        if (ui.tv && !search) {
            if (category==LIBRARY) libraryPage.requestFocus(View.FOCUS_DOWN);
            else if (!visible.isEmpty()) grid.requestFocus();
            else nav.requestFocus(View.FOCUS_DOWN);
        }
    }

    private void showLibrary() {
        if (libraryPage.getChildCount()>0) return;
        var content = ui.stack(true);
        libraryPage.addView(content);
        int gap = ui.dp(GAP);
        content.setPadding(0,0,0,3*gap);
        var heading = ui.stack(false);
        heading.addView(ui.label("我的媒体库",18,TEXT),flex());
        var manage = ui.tool("管理",()->new Sources(this).show());
        manage.setTextColor(ACCENT);
        heading.addView(manage);
        content.addView(heading);
        Map<String,Film> covers = new HashMap<>();
        Map<String,Integer> counts = new HashMap<>();
        for (Film film:server.films) {
            counts.merge(film.sourceId,1,Integer::sum);
            if (!film.thumb.isEmpty()) covers.putIfAbsent(film.sourceId,film);
        }
        if (server.sources.length()==0)
            content.addView(ui.button("添加媒体库",true,()->new Sources(this).show()),FULL,WRAP);
        for (int i=0;i<server.sources.length();i++) {
            var source=server.sources.optJSONObject(i);
            if (source==null || source.optString("id").isEmpty()) continue;
            String id=source.optString("id"), kind=source.optString("kind");
            var row = new Ui.MediaRow(this);
            row.setBackground(ui.box(PANEL,CORNER));
            row.title.setText(source.optString("name"));
            String caption = (kind.isEmpty()?"":kind+"  ·  ")+counts.getOrDefault(id,0)+" 项媒体";
            row.caption.setText(caption);
            Film cover=covers.get(id);
            if (cover!=null) server.cover(cover,row.cover);
            else {
                row.cover.setImageResource(R.drawable.ic_library);
                row.cover.setScaleType(ImageView.ScaleType.CENTER);
                row.cover.setColorFilter(ACCENT);
            }
            ui.ripple(row);
            row.setOnClickListener(v->go(0,id,false));
            row.setFocusable(true);
            var params = new LinearLayout.LayoutParams(FULL,WRAP);
            params.bottomMargin=gap;
            content.addView(row,params);
        }
        content.addView(ui.label("按分类浏览",18,TEXT),FULL,ui.dp(CONTROL));
        LinearLayout pair = null;
        for (int index : new int[]{0,1,2,3,4,5,6,8}) {
            if (pair==null || pair.getChildCount()==2) {
                pair=ui.stack(false);
                content.addView(pair,FULL,WRAP);
            }
            var params=flex();
            params.bottomMargin=gap;
            if (pair.getChildCount()==1) params.setMarginStart(gap);
            if (index==8 && server.privateSpace) pair.addView(new View(this),params);
            else pair.addView(ui.button(index==0?"全部媒体库":CATEGORIES[index],false,
                    ()->go(index,"",false)),params);
        }
    }

    private void tabs() {
        nav.removeAllViews();
        int pad = ui.dp(GAP);
        nav.setPadding(layout>0 ? pad : 0,layout>0 ? ui.dp(32) : 0,0,0);
        boolean library = category==LIBRARY;
        libraryPage.setVisibility(library ? View.VISIBLE : View.GONE);
        catalog.setVisibility(library ? View.GONE : View.VISIBLE);
        if (details!=null) ((View)details.getParent()).setVisibility(library ? View.GONE : View.VISIBLE);
        if (library) showLibrary();
        boolean home = !library && !searching && category < 4 && sourceId.isEmpty();
        nav.setVisibility(layout>0 || home ? View.VISIBLE : View.GONE);
        for (int i = layout>0 ? LIBRARY : 0; i < (layout==0?4:CATEGORIES.length); i++) {
            if (i >= 7 && server.privateSpace) break;
            int index = i;
            var tab = ui.button(index==LIBRARY?"媒体库":CATEGORIES[index],false,
                    () -> go(index,index==LIBRARY?"":sourceId,false));
            ui.styleTab(tab, category == i);
            if (layout > 0) {
                var params = new LinearLayout.LayoutParams(FULL,WRAP);
                params.setMargins(0,0,pad,pad);
                tab.setGravity(Gravity.START | Gravity.CENTER_VERTICAL);
                nav.addView(tab,params);
            } else {
                tab.setPadding(0,0,0,0);
                nav.addView(tab,new LinearLayout.LayoutParams(0,ui.dp(CONTROL),i==1?1.45f:1));
            }
        }
        if (bottomNav==null) return;
        String title=searching?"搜索":home?"Lumina":library?"媒体库":CATEGORIES[category];
        if (!sourceId.isEmpty()) title="媒体库";
        String heading = "  "+(server.privateSpace ? "隐私空间" : title);
        pageTitle.setText(heading);
        bottomNav.removeAllViews();
        ui.navItem(bottomNav,R.drawable.ic_home,"首页",home,()->go(0,"",false));
        ui.navItem(bottomNav,R.drawable.ic_library,"媒体库",!home && !searching && category!=7,()->go(LIBRARY,"",false));
        ui.navItem(bottomNav,R.drawable.ic_search,"搜索",searching,()->go(0,"",true));
        if (!server.privateSpace) ui.navItem(bottomNav,R.drawable.ic_heart,"收藏",category==7,()->go(7,"",false));
        ui.navItem(bottomNav,R.drawable.ic_more,"更多",false,this::menu);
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

    private boolean grouped(Film item) {
        return (category == 0 || category == 3) && query.trim().isEmpty() && item.episodes.size()>1;
    }

    private void filter(boolean reset) {
        if (category==LIBRARY) return;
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
            if (!found) { sourceId = ""; location = server.name; tabs(); }
        }
        String key = query.trim().toLowerCase(Locale.ROOT);
        visible.clear();
        Set<Film> upcoming = new HashSet<>();
        if (category == 6 || category == 0) {
            for (Film first : server.films) {
                if (first.episodes.isEmpty() || first.episodes.get(0) != first) continue;
                Film latest = Collections.max(first.episodes, Comparator.comparingDouble(ep -> ep.lastPlayed));
                if (!latest.watched || latest.lastPlayed <= 0) continue;
                for (int i=first.episodes.indexOf(latest)+1; i<first.episodes.size(); i++) {
                    Film next = first.episodes.get(i);
                    if (!next.downloading && !next.watched && next.position == 0) {
                        upcoming.add(next);
                        break;
                    }
                }
            }
        }
        for (Film f : category == 1 ? server.resume : server.films) {
            if (!sourceId.isEmpty() && !sourceId.equals(f.sourceId)) continue;
            if (grouped(f) && f.episodes.get(0) != f) continue;
            boolean include = switch (category) {
                case 2 -> f.kind.equals("movie");
                case 3 -> f.kind.equals("episode");
                case 4 -> f.kind.equals("video");
                case 5 -> f.photo;
                case 6 -> upcoming.contains(f);
                case 7 -> f.favorite;
                case 8 -> f.later;
                default -> true;
            };
            if (include && f.keywords.contains(key)) visible.add(f);
        }
        if (warningSlot != null) {
            warningSlot.removeAllViews();
            if (!server.privateSpace && server.scanWarnings != null) {
                for (int i=0; i<server.sources.length(); i++) {
                    var source=server.sources.optJSONObject(i);
                    if (source==null || source.optString("id").isEmpty()) continue;
                    String id=source.optString("id");
                    if (!sourceId.isEmpty() && !sourceId.equals(id)) continue;
                    String warning=server.scanWarnings.optString(id);
                    if (warning.isEmpty()) continue;
                    var notice=ui.label(source.optString("name")+" · "+warning,13,0xffffcb89);
                    notice.setMaxLines(2);
                    notice.setPadding(0,0,0,ui.dp(8));
                    notice.setOnClickListener(v -> new Sources(this).show());
                    warningSlot.addView(notice,FULL,WRAP);
                    break;
                }
            }
        }
        switch (sort) {
            case 0 -> {
                if (category == 6) visible.sort(Comparator.comparingDouble((Film f) ->
                        f.episodes.stream().mapToDouble(e -> e.lastPlayed).max().orElse(f.lastPlayed)).reversed());
                else if (category == 7) visible.sort(Comparator.comparingInt(f -> f.favoriteRank));
                else if (category == 8) visible.sort(Comparator.comparingInt(f -> f.laterRank));
            }
            case 1 -> visible.sort(Comparator.comparing(f -> grouped(f) ? Episodes.name(f) : f.title,String.CASE_INSENSITIVE_ORDER));
            case 2 -> visible.sort(Comparator.comparingLong((Film f) -> f.duration).reversed());
            case 3 -> visible.sort(Comparator.comparing(f -> f.watched));
        }
        tallLayout = root.getHeight() >= ui.dp(660);
        resumeSlot.removeAllViews();
        emptySlot.removeAllViews();
        int resultCount = visible.size();
        if (!searching && !ui.tv && layout != 2 && sourceId.isEmpty() && key.isEmpty() && category == 0 && tallLayout) {
            var film = server.resume.stream().filter(f -> !f.downloading).findFirst().orElse(null);
            if (film == null && !upcoming.isEmpty()) film = Collections.max(upcoming,
                    Comparator.comparingDouble(ep -> ep.episodes.stream().mapToDouble(e -> e.lastPlayed).max().orElse(0)));
            if (film != null) {
                showResume(film);
                if (!grouped(film)) visible.remove(film);
            }
        }
        if (!visible.contains(selected)) selected = visible.isEmpty() ? null : visible.get(0);
        boolean photos = category == 5 || visible.stream().anyMatch(f -> f.photo);
        String summary = resultCount == 0 ? (category==6 ? "暂无待追剧集" : category==7 ? "暂无收藏" : category==8 ? "暂无稍后观看的影片" : photos ? "暂无匹配的照片" : "暂无匹配的视频")
                : resultCount + (photos ? " 项媒体" : " 部视频");
        String caption = location + "   /   " + summary;
        count.setText(caption);
        if (resultCount==0 && key.isEmpty()) {
            String tip = switch(category) {
                case 7 -> "点影片旁的「…」，选择「加入收藏」";
                case 8 -> "点影片旁的「…」，选择「加入稍后观看」";
                case 6 -> "看完一集后，下一集会出现在这里";
                case 1 -> "播放过但没看完的影片会出现在这里";
                default -> server.sources.length()==0?"在 Mac 上添加文件夹，或添加网络媒体库":"这个分类里还没有内容";
            };
            TextView hint=ui.label(tip,15,DIM);
            hint.setMaxLines(3);
            hint.setGravity(Gravity.CENTER);
            hint.setPadding(0,ui.dp(18),0,ui.dp(16));
            emptySlot.addView(hint,FULL,WRAP);
            if(server.sources.length()==0)emptySlot.addView(ui.button("管理媒体库",true,()->new Sources(this).show()),FULL,WRAP);
        }
        ((Covers)grid.getAdapter()).notifyDataSetChanged();
        if (reset) grid.setSelection(0);
        showSelection();
    }

    private void showResume(Film film) {
        var card = ui.stack(false);
        card.setPadding(ui.dp(12),ui.dp(12),ui.dp(10),ui.dp(12));
        var fade = ui.fade(android.graphics.drawable.GradientDrawable.Orientation.LEFT_RIGHT,0xff1c363e,0xff12232d);
        fade.setCornerRadius(ui.dp(18));
        card.setBackground(fade);
        var image = ui.image();
        server.cover(film,image);
        image.setBackground(ui.box(BG,10));
        image.setClipToOutline(true);
        card.addView(image,ui.dp(104),ui.dp(64));
        var info = ui.stack(true);
        info.setPadding(ui.dp(12),0,0,0);
        String remaining = film.duration > film.position ? "还剩 " + time(film.duration-film.position) : "已看 " + time(film.position);
        info.addView(ui.label(film.position==0 ? "继续追剧" : "上次播放  ·  "+remaining,12,ACCENT));
        info.addView(ui.label(film.title,16,TEXT),FULL,ui.dp(32));
        card.addView(info,flex());
        var arrow = ui.icon(R.drawable.ic_play,"继续播放",() -> play(film));
        arrow.setColorFilter(BG);
        arrow.setBackground(ui.box(ACCENT,24));
        card.addView(arrow,ui.dp(CONTROL),ui.dp(CONTROL));
        card.setOnClickListener(v -> play(film));
        card.setOnLongClickListener(v -> { actions(film); return true; });
        var params = new LinearLayout.LayoutParams(FULL,WRAP);
        params.topMargin = ui.dp(12);
        resumeSlot.addView(card,params);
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
        if (grouped(f)) {
            title.setText(Episodes.name(f));
            details.addView(ui.button("选集 · 共 "+f.episodes.size()+" 集",true,
                    ()->Episodes.show(this,f,this::play)),FULL,WRAP);
            return;
        }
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
        if (!server.privateSpace) {
            addSecondary.accept(f.favorite ? "移出收藏" : "加入收藏", () -> saveToList(f,"favorites",!f.favorite));
            addSecondary.accept(f.later ? "移出稍后观看" : "加入稍后观看", () -> saveToList(f,"later",!f.later));
            addSecondary.accept("下载原画", () -> offline.save(f));
        }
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
            title.setTypeface(android.graphics.Typeface.create("sans-serif-medium",android.graphics.Typeface.NORMAL));
            text.addView(title,FULL,ui.dp(30));
            text.addView(meta,FULL,ui.dp(18));
            line.addView(text,flex());
            more = ui.icon(R.drawable.ic_more,"影片操作",() -> actions(film));
            more.setFocusable(false);
            more.setColorFilter(DIM);
            line.addView(more,ui.dp(CONTROL),ui.dp(CONTROL));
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
            title.setText(grouped(f)?Episodes.name(f):f.title);
            title.setTextColor(chosen ? ACCENT : TEXT);
            if (chosen) {
                var border = ui.box(0,12);
                border.setStroke(ui.dp(2),ACCENT);
                poster.setForeground(border);
            } else poster.setForeground(null);
            String tag = f.downloading ? "下载中" : f.watched ? "已看" :
                    f.duration > 0 ? time(f.duration) : "";
            if (grouped(f)) tag=f.episodes.size()+" 集";
            boolean watched = f.watched && !grouped(f) && !f.downloading;
            badge.setTextColor(watched ? ACCENT : TEXT);
            badge.setText(tag);
            badge.setVisibility(tag.isEmpty() ? GONE : VISIBLE);
            progress.setVisibility(!watched && !grouped(f) && f.duration > 0 && f.position > 0 ? VISIBLE : GONE);
            progress.setProgress(f.duration > 0 ? (int)(100.0*f.position/f.duration) : 0);
            more.setVisibility(ui.tv || f.photo || grouped(f) ? GONE : VISIBLE);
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
        if (server != null && searching) { go(beforeSearch,sourceBeforeSearch,false); return; }
        if (server != null && !sourceId.isEmpty() && category==0 && query.isEmpty()) {
            go(LIBRARY,"",false);
            return;
        }
        if (server != null && (!query.isEmpty() || !sourceId.isEmpty() || category != 0)) {
            go(0,"",false);
        } else if (server != null && server.privateSpace) privacy.lock();
        else finish();
    }

    // Android 13+ uses the OnBackInvokedCallback registered in onCreate.
    @android.annotation.SuppressLint("GestureBackNavigation")
    @Override public void onBackPressed() { back(); }
    @Override public void onTrimMemory(int level) {
        super.onTrimMemory(level);
        if (server!=null && level>=TRIM_MEMORY_RUNNING_LOW) server.covers.trim();
    }

    @Override protected void onStop() {
        started = false;
        root.removeCallbacks(syncProgress);
        stopDiscovery();
        reconnect.removeCallbacksAndMessages(null);
        privacy.lock();
        offline.cancel();
        if (playback != null) playback.suspend();
        for (Dialog dialog : new ArrayList<>(overlays)) if (dialog != playback) dialog.dismiss();
        super.onStop();
    }
    private final Runnable syncProgress = new Runnable() {
        @Override public void run() {
            if (!started) return;
            if (server!=null && server.progressSessions && !server.privateSpace && playback==null
                    && refreshing!=attempt && overlays.isEmpty() && retryDelay==2 && hasWindowFocus()) refresh();
            root.postDelayed(this,15000);
        }
    };
    @Override protected void onStart() {
        super.onStart();
        started = true;
        root.postDelayed(syncProgress,15000);
        if (playback != null) playback.restore();
        else if (server != null) refresh();
        else {
            discover();
            if (connectionAddress != null && retryDelay > 2)
                connect(connectionAddress.getText().toString(),connectionMessage);
        }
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
