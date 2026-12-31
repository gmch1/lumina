package io.lumina.client;

import android.app.Activity;
import android.app.Dialog;
import com.google.android.material.appbar.AppBarLayout;
import androidx.coordinatorlayout.widget.CoordinatorLayout;
import com.google.zxing.integration.android.IntentIntegrator;
import android.os.*;
import android.graphics.drawable.GradientDrawable;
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
    private final List<Dialog> overlays = new ArrayList<>();
    private TextView notice;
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
            connectionMessage.setText(R.string.verify_scanned_mac);
            target.close();
        } catch (IllegalArgumentException e) {
            connectionMessage.setText(R.string.invalid_scan);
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
    private AppBarLayout feature;
    private int sort;
    private String sourceId = "";
    private static final String[] SORTS = {"最近添加","名称","时长","未看优先"};
    private Playback playback;
    private int layout = -1;
    private boolean tallLayout;
    private LinearLayout warningSlot;
    private static final String[] CATEGORIES = {"全部","继续观看","电影","剧集","家庭视频","照片","继续追剧","收藏","稍后观看"};
    private static final int[] CATEGORY_ICONS = {R.drawable.ic_layers,R.drawable.ic_history,
            R.drawable.ic_film,R.drawable.ic_list_video,R.drawable.ic_video,R.drawable.ic_image,
            R.drawable.ic_clapperboard,R.drawable.ic_heart,R.drawable.ic_bookmark};
    private boolean searching;
    private int beforeSearch;
    private String sourceBeforeSearch = "";
    private EditText searchField;
    private LinearLayout bottomNav;
    private TextView pageTitle;
    private ImageView headerMark;
    private ImageButton libraryBack;
    private final Map<String,Integer> positions = new HashMap<>();
    private String positionKey() { return category+"/"+sourceId; }
    private void resetNavigation() {
        clearNotice();
        searching=false;
        beforeSearch=0;
        sourceBeforeSearch="";
        searchField=null;
        bottomNav=null;
        libraryPage=null;
        catalog=null;
        pageTitle=null;
        headerMark=null;
        libraryBack=null;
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
        Ui.padSystemBars(root,true);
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
        feature = null;
        resumeSlot = null;
        warningSlot = null;
        count = null;
        root.removeAllViews();
        var glow=new GradientDrawable(GradientDrawable.Orientation.TOP_BOTTOM,new int[]{0xff124037,0xff0e2429,BG});
        glow.setGradientType(GradientDrawable.RADIAL_GRADIENT);
        glow.setGradientCenter(.5f,.14f);
        glow.setGradientRadius(ui.dp(410));
        root.setBackground(glow);
        ScrollView scroll = new ScrollView(this);
        scroll.setVerticalScrollBarEnabled(false);
        scroll.setFillViewport(true);
        LinearLayout card = ui.stack(true);
        card.setGravity(Gravity.CENTER_VERTICAL);
        int pad = ui.dp(24);
        card.setPadding(pad,pad,pad,pad);
        var brand=ui.stack(false);
        brand.setGravity(Gravity.CENTER);
        brand.addView(ui.brand(),ui.dp(40),ui.dp(40));
        brand.addView(ui.label(" Lumina",28,TEXT));
        card.addView(brand,FULL,ui.dp(78));
        var panel=ui.stack(true);
        var surface=ui.box(0xf3141d27,24);
        surface.setStroke(ui.dp(1),BORDER);
        panel.setBackground(surface);
        panel.setPadding(ui.dp(20),pad,ui.dp(20),ui.dp(20));
        panel.addView(ui.label("连接 Mac",23,TEXT),FULL,WRAP);
        var help=ui.caption("请连接同一局域网，在 Mac 的 Lumina 中打开「设置 → 网页服务」。");
        help.setPadding(0,ui.dp(8),0,ui.dp(16));
        panel.addView(help,FULL,WRAP);
        devices=ui.stack(true);
        panel.addView(devices,FULL,WRAP);
        var input=ui.field("Mac 地址",saved);
        input.setStartIconDrawable(R.drawable.ic_monitor);
        input.setPlaceholderText("例如 192.168.1.10:8096");
        input.setEndIconMode(com.google.android.material.textfield.TextInputLayout.END_ICON_CLEAR_TEXT);
        EditText address=input.getEditText();
        address.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_URI);
        address.setSelectAllOnFocus(true);
        panel.addView(input,FULL,WRAP);
        TextView message=ui.caption("默认端口 8096，请在可信网络中连接");
        message.setPadding(ui.dp(3),ui.dp(10),0,ui.dp(18));
        panel.addView(message,FULL,WRAP);
        card.addView(panel,FULL,WRAP);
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
        panel.addView(connect,FULL,ui.dp(52));
        if (!ui.tv) {
            var scan=ui.button(R.drawable.ic_qr_code,"扫码连接",false,()->{
                attempt++;
                new IntentIntegrator(this).setDesiredBarcodeFormats(IntentIntegrator.QR_CODE)
                        .setPrompt("扫描 Lumina 网页服务二维码").setBeepEnabled(false)
                        .setBarcodeImageEnabled(false).initiateScan();
            });
            var params=new LinearLayout.LayoutParams(FULL,ui.dp(52));
            params.topMargin=ui.dp(10);
            panel.addView(scan,params);
        }
        var offlineButton=ui.tool("离线视频",offline::show);
        offlineButton.setCompoundDrawablesRelative(ui.drawable(R.drawable.ic_download,DIM,18),null,null,null);
        offlineButton.setCompoundDrawablePadding(ui.dp(6));
        offlineButton.setTextColor(DIM);
        var offlineParams=new LinearLayout.LayoutParams(WRAP,WRAP);
        offlineParams.topMargin=ui.dp(16);
        offlineParams.gravity=Gravity.CENTER_HORIZONTAL;
        card.addView(offlineButton,offlineParams);
        address.setImeOptions(EditorInfo.IME_ACTION_GO);
        address.setOnEditorActionListener((v,id,e) -> connect.performClick());
        if (!saved.isEmpty()) {
            var forgetParams = new LinearLayout.LayoutParams(FULL, WRAP);
            forgetParams.topMargin = ui.dp(10);
            card.addView(ui.tool("忘记此地址", () -> {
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
            message.setText(R.string.invalid_mac_address);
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
                            message.setText(getString(R.string.connection_retry,reason,retryDelay));
                            retry(token, () -> connect(address,message));
                        }
                    }
                    else toast(reason);
                });
            }
        });
    }

    private void clearNotice() {
        if (notice!=null && notice.getParent() instanceof ViewGroup parent) parent.removeView(notice);
        notice=null;
    }

    // A single notice belongs to the current screen. Window focus lags behind
    // dialog dismissal, so use presentation order and never queue across spaces.
    void toast(String text) {
        if (!started || isFinishing() || isDestroyed()) return;
        clearNotice();
        FrameLayout parent=root;
        for (int i=overlays.size()-1;i>=0;i--) {
            var dialog=overlays.get(i);
            if (dialog.isShowing() && dialog.findViewById(android.R.id.content) instanceof FrameLayout content) {
                parent=content;
                break;
            }
        }
        var message=ui.caption(text);
        message.setTextColor(TEXT);
        message.setBackground(ui.box(RAISED,14));
        message.setElevation(ui.dp(8));
        message.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        int gap=ui.dp(16);
        message.setPadding(gap,ui.dp(12),gap,ui.dp(12));
        var lp=new FrameLayout.LayoutParams(WRAP,WRAP,Gravity.BOTTOM|Gravity.CENTER_HORIZONTAL);
        int bottom=parent==root && bottomNav!=null && bottomNav.isShown()?bottomNav.getHeight():0;
        lp.setMargins(gap,0,gap,bottom+gap);
        notice=message;
        parent.addView(message,lp);
        message.postDelayed(()->{ if (notice==message) clearNotice(); },3500);
    }

    boolean present(Dialog dialog) {
        if (isFinishing() || isDestroyed() || !started) return false;
        if (server != null && server.privateSpace && dialog.getWindow() != null)
            dialog.getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        overlays.add(dialog);
        dialog.setOnDismissListener(d -> {
            overlays.remove(dialog);
            if (notice!=null && notice.getParent()==dialog.findViewById(android.R.id.content)) clearNotice();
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
        boolean shortWindow=root.getHeight()<ui.dp(520);
        var sheet=new Sheet(this,shortWindow?server.name:"更多");
        if (shortWindow) sheet.pairActions();
        else {
            var connection=ui.stack(false);
            connection.setBackground(ui.box(PANEL,16));
            connection.setPadding(ui.dp(16),ui.dp(14),ui.dp(14),ui.dp(14));
            connection.addView(ui.glyph(R.drawable.ic_monitor,ACCENT,28),ui.dp(28),ui.dp(28));
            var info=ui.stack(true);
            info.setPadding(ui.dp(14),0,ui.dp(8),0);
            info.addView(ui.label(server.name,17,TEXT));
            info.addView(ui.caption(server.privateSpace?"隐私空间":retryDelay>2?"连接中断，正在重试":"当前服务器"));
            connection.addView(info,flex());
            sheet.add(connection,0);
        }
        sheet.action(R.drawable.ic_folder_cog,"媒体库管理",null,()->new Sources(this).show());
        if (!server.privateSpace) {
            if (server.canUnlock) sheet.action(R.drawable.ic_lock_keyhole,"隐私空间",null,privacy::open);
            sheet.action(R.drawable.ic_download,"离线视频",null,offline::show);
            sheet.divider();
            if (ui.tv || layout>0) {
                sheet.action(R.drawable.ic_tv,ui.tv?"退出电视布局":"切换到电视布局",null,()->{
                    getSharedPreferences("layout",0).edit().putBoolean("tv",!ui.tv).apply();
                    ui=new Ui(this);
                    render(windowMode());
                });
            }
            sheet.action(R.drawable.ic_refresh_cw,"切换 Mac",null,()->connectPage(server.base,false));
        } else sheet.action(R.drawable.ic_lock_keyhole,"锁定隐私空间",null,privacy::lock);
        sheet.show();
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
        root.setBackgroundColor(BG);
        LinearLayout row = ui.stack(false);
        root.addView(row);
        nav = ui.stack(mode > 0);
        LinearLayout body = ui.stack(true);
        if (mode > 0) {
            ScrollView rail = new ScrollView(this);
            rail.setBackgroundColor(0xff101921);
            rail.addView(nav);
            row.addView(rail, ui.dp(ui.tv ? 184 : 152), FULL);
        }
        row.addView(body, new LinearLayout.LayoutParams(0,FULL,1));
        if (ui.tv) row.setPadding(ui.dp(22),ui.dp(12),ui.dp(22),ui.dp(12));
        int margin = ui.dp(mode==0 ? 16 : 20);
        if (mode>0) body.setPadding(margin,0,margin,0);
        LinearLayout header = ui.stack(false);
        headerMark=ui.brand();
        header.addView(headerMark,ui.dp(31),ui.dp(31));
        libraryBack=ui.icon(R.drawable.ic_back,"返回媒体库",()->go(LIBRARY,"",false));
        libraryBack.setVisibility(View.GONE);
        header.addView(libraryBack,ui.dp(CONTROL),ui.dp(CONTROL));
        pageTitle=ui.label(server.privateSpace ? "隐私空间" : "Lumina",22,TEXT);
        pageTitle.setPadding(ui.dp(10),0,ui.dp(4),0);
        header.addView(pageTitle,flex());
        if (server.canCast) header.addView(ui.topIcon(R.drawable.ic_cast,"投屏遥控器",
                () -> new Cast(this,null,0,()->{}).show()));

        if (server.privateSpace) header.addView(ui.button("锁定",true,privacy::lock));
        header.addView(ui.topIcon(R.drawable.ic_refresh,"刷新",() -> {
            toast("正在刷新媒体库");
            refresh();
        }));
        if (mode > 0) header.addView(ui.topIcon(R.drawable.ic_more,"更多",this::menu));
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
        var glass = ui.drawable(R.drawable.ic_search,DIM,20);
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
        // The hero scrolls away, keeping the filters, sort and navigation within reach.
        var viewport=new CoordinatorLayout(this);
        feature=new AppBarLayout(this);
        feature.setStateListAnimator(null);
        feature.setBackgroundColor(BG);
        var heroParams=new AppBarLayout.LayoutParams(FULL,WRAP);
        heroParams.setScrollFlags(AppBarLayout.LayoutParams.SCROLL_FLAG_SCROLL |
                AppBarLayout.LayoutParams.SCROLL_FLAG_SNAP);
        feature.addView(resumeSlot,heroParams);
        viewport.addView(feature,new CoordinatorLayout.LayoutParams(FULL,WRAP));
        var results=ui.stack(true);
        var resultsParams=new CoordinatorLayout.LayoutParams(FULL,FULL);
        resultsParams.setBehavior(new AppBarLayout.ScrollingViewBehavior());
        viewport.addView(results,resultsParams);
        catalog.addView(viewport,fill());
        var summary = ui.stack(false);
        count = ui.label("",13,DIM);
        summary.addView(count,flex());
        if (mode > 0 && server.sources.length() > 1) {
            var selectSource = ui.tool("筛选",this::selectSource);
            selectSource.setCompoundDrawablesRelative(ui.drawable(R.drawable.ic_list_filter,DIM,17),null,null,null);
            selectSource.setCompoundDrawablePadding(ui.dp(5));
            summary.addView(selectSource);
        }
        var order = ui.tool(SORTS[sort],null);
        order.setOnClickListener(v->Sheet.choose(this,"排序方式",Arrays.asList(SORTS),sort,index->{
            sort=index;
            order.setText(SORTS[sort]);
            filter(true);
        }));
        order.setTextColor(TEXT);
        order.setCompoundDrawablesRelative(ui.drawable(R.drawable.ic_arrow_up_down,ACCENT,16),null,null,null);
        order.setCompoundDrawablePadding(ui.dp(6));
        summary.addView(order);
        results.addView(summary,FULL,ui.dp(54));
        var area=new FrameLayout(this);
        results.addView(area,fill());
        var emptyPage=new ScrollView(this);
        emptyPage.setFillViewport(true);
        emptySlot=ui.stack(true);
        emptySlot.setGravity(Gravity.CENTER);
        emptySlot.setPadding(ui.dp(12),ui.dp(8),ui.dp(12),ui.dp(28));
        emptyPage.addView(emptySlot,FULL,WRAP);
        area.addView(emptyPage,FULL,FULL);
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
        grid.setVerticalSpacing(ui.dp(16));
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
        grid.setNestedScrollingEnabled(true);
        grid.setEmptyView(emptyPage);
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
        area.addView(grid,FULL,FULL);
        bottomNav = mode == 0 ? ui.stack(false) : null;
        if (bottomNav != null) {
            bottomNav.setBackgroundColor(0xff101921);
            body.addView(bottomNav,FULL,WRAP);
        }
        tabs();
        filter(false);
        restorePosition(first);
        if (ui.tv && category!=LIBRARY && !visible.isEmpty()) grid.requestFocus();
    }

    private void actions(Film film) {
        if (film.downloading) { toast("下载尚未完成"); return; }
        if (film.photo) { play(film); return; }
        var sheet = new Sheet(this,film.title);
        var summary = new Ui.MediaRow(this);
        server.cover(film,summary.cover);
        summary.title.setText(film.source.isEmpty() ? "媒体库" : film.source);
        summary.caption.setText(film.position>0 ? "上次看到 "+time(film.position) : film.details);
        summary.setBackground(ui.box(PANEL,14));
        sheet.add(summary,0);
        sheet.action(R.drawable.ic_info,"影片详情",null,()->filmDetails(film));
        if (film.position>0) sheet.action(R.drawable.ic_rotate_ccw,"从头播放",null,()->play(film,0));
        if (!server.privateSpace) {
            sheet.action(R.drawable.ic_heart,film.favorite ? "移出收藏" : "加入收藏",null,
                    ()->saveToList(film,"favorites",!film.favorite));
            sheet.action(R.drawable.ic_bookmark,film.later ? "移出稍后观看" : "加入稍后观看",null,
                    ()->saveToList(film,"later",!film.later));
            sheet.action(R.drawable.ic_download,"下载原画",null,()->offline.save(film));
        }
        sheet.divider();
        sheet.action(film.watched?R.drawable.ic_eye_off:R.drawable.ic_eye,
                film.watched ? "标为未看":"标为已看",null,()->updateHistory(film,"watched"));
        if (film.position>0) sheet.action(R.drawable.ic_history,"重置进度",null,()->updateHistory(film,"reset-progress"));
        playbackActions(sheet,film);
        sheet.show();
    }

    private void playbackActions(Sheet sheet,Film film) {
        if (server.canCast) sheet.button("投屏",false,()->{
            sheet.dialog.dismiss();
            new Cast(this,film,film.position,()->{}).show();
        }).setIconResource(R.drawable.ic_cast);
        sheet.button(film.position>0?"继续播放":"播放",true,()->{
            sheet.dialog.dismiss();
            play(film);
        }).setIconResource(R.drawable.ic_play);
    }

    private void filmDetails(Film film) {
        var sheet = new Sheet(this,"影片详情");
        var image = ui.image();
        server.cover(film,image);
        sheet.body().addView(image,FULL,ui.dp(ui.tv?212:180));
        var title=ui.label(film.title,22,TEXT);
        title.setMaxLines(3);
        sheet.add(title,16);
        String info=String.join("   ·   ", java.util.stream.Stream.of(film.source,film.cardInfo,
                film.duration>0?time(film.duration):"").filter(x->!x.isEmpty()).toArray(String[]::new));
        if (!info.isEmpty()) sheet.add(ui.caption(info),6);
        if (film.position>0) {
            sheet.add(ui.label("上次看到 "+time(film.position),14,ACCENT),14);
            if (film.duration>0) {
                var progress=ui.progress();
                progress.setProgress((int)(100.0*film.position/film.duration));
                sheet.add(progress,8);
            }
        }
        playbackActions(sheet,film);
        sheet.show();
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
        int savedPosition=search ? 0 : positions.getOrDefault(positionKey(),0);
        restorePosition(savedPosition);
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
        manage.setCompoundDrawablesRelative(ui.drawable(R.drawable.ic_settings_2,ACCENT,17),null,null,null);
        manage.setCompoundDrawablePadding(ui.dp(6));
        manage.setTextColor(ACCENT);
        heading.addView(manage);
        content.addView(heading);
        Map<String,Film> covers = new HashMap<>();
        Map<String,Integer> counts = new HashMap<>();
        for (Film film:server.films) {
            counts.merge(film.sourceId,1,Integer::sum);
            if (!film.thumb.isEmpty()) covers.putIfAbsent(film.sourceId,film);
        }
        if (server.sources.length()==0) {
            content.addView(ui.button("添加媒体库",true,()->new Sources(this).show()),FULL,WRAP);
            return;
        }
        int width=root.getWidth()-root.getPaddingLeft()-root.getPaddingRight()-ui.dp(ui.tv?268:192);
        int columns=layout==0?1:Math.max(2,Math.min(5,width/ui.dp(240)));
        int posterHeight=columns>1?Math.min(ui.dp(180),Math.max(ui.dp(96),(width/columns-3*gap)*9/16)):0;
        LinearLayout cards=null;
        for (int i=0;i<server.sources.length();i++) {
            var source=server.sources.optJSONObject(i);
            if (source==null || source.optString("id").isEmpty()) continue;
            String id=source.optString("id"), kind=source.optString("kind");
            if (cards==null || cards.getChildCount()==columns) {
                cards=ui.stack(false);
                cards.setWeightSum(columns);
                content.addView(cards,FULL,WRAP);
            }
            var row = new Ui.MediaRow(this,posterHeight);
            row.setBackground(ui.box(SURFACE,16));
            row.title.setTypeface(android.graphics.Typeface.DEFAULT_BOLD);
            row.title.setTextSize(ui.tv?18:16);
            if (columns==1) {
                row.setPadding(ui.dp(10),ui.dp(10),ui.dp(14),ui.dp(10));
                row.addView(ui.glyph(R.drawable.ic_chevron_right,DIM,18),ui.dp(18),ui.dp(18));
            }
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
            var params=flex();
            params.bottomMargin=gap;
            if(cards.getChildCount()>0) params.setMarginStart(gap);
            cards.addView(row,params);
        }
        if(layout>0) return; // All categories already have a dedicated entry in the rail.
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
            else {
                var categoryBtn=ui.button(CATEGORY_ICONS[index],index==0?"全部媒体库":CATEGORIES[index],false,
                        ()->go(index,"",false));
                categoryBtn.setIconGravity(com.google.android.material.button.MaterialButton.ICON_GRAVITY_START);
                categoryBtn.setIconTint(android.content.res.ColorStateList.valueOf(ACCENT));
                categoryBtn.setBackgroundTintList(android.content.res.ColorStateList.valueOf(SURFACE));
                categoryBtn.setGravity(Gravity.START|Gravity.CENTER_VERTICAL);
                categoryBtn.setPadding(ui.dp(14),0,ui.dp(8),0);
                categoryBtn.setMinHeight(ui.dp(58));
                categoryBtn.setIconPadding(ui.dp(10));
                pair.addView(categoryBtn,params);
            }
        }
    }

    private boolean librarySubpage() {
        return layout==0 && !searching && (!sourceId.isEmpty() || category==4 || category==5 || category==6 || category==8);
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
                tab.setIconResource(index==LIBRARY?R.drawable.ic_library:CATEGORY_ICONS[index]);
                tab.setIconSize(ui.dp(20));
                tab.setIconPadding(ui.dp(9));
                tab.setPadding(ui.dp(10),0,ui.dp(4),0);
                nav.addView(tab,params);
            } else {
                tab.setPadding(0,0,0,0);
                tab.setInsetTop(ui.dp(5));
                tab.setInsetBottom(ui.dp(5));
                tab.setCornerRadius(ui.dp(20));
                nav.addView(tab,new LinearLayout.LayoutParams(0,ui.dp(CONTROL),i==1?1.45f:1));
            }
        }
        if (bottomNav==null) return;
        boolean back=librarySubpage();
        headerMark.setVisibility(back?View.GONE:View.VISIBLE);
        libraryBack.setVisibility(back?View.VISIBLE:View.GONE);
        String title=searching?"搜索":home?"Lumina":library?"媒体库":CATEGORIES[category];
        if (!sourceId.isEmpty()) title="媒体库";
        pageTitle.setText(server.privateSpace ? "隐私空间" : title);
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
        Sheet.choose(this,"筛选媒体库",names,ids.indexOf(sourceId),i->{
            sourceId=ids.get(i);
            filter(true);
        });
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
            else if(layout==0 && !server.privateSpace) {
                pageTitle.setText(location);
                location=server.name;
            }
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
        String caption = location + "  ·  " + (resultCount==0 && key.isEmpty() && category>=6 ? "0 项" : summary);
        count.setText(caption);
        if (resultCount==0) {
            String tip = switch(category) {
                case 7 -> "点影片旁的「…」，选择「加入收藏」";
                case 8 -> "点影片旁的「…」，选择「加入稍后观看」";
                case 6 -> "看完一集后，下一集会出现在这里";
                case 1 -> "播放过但没看完的影片会出现在这里";
                default -> server.sources.length()==0?"在 Mac 上添加文件夹，或添加网络媒体库":"这个分类里还没有内容";
            };
            int icon=key.isEmpty()?CATEGORY_ICONS[category]:R.drawable.ic_search_x;
            var graphic=ui.glyph(icon,ACCENT,38);
            int inset=ui.dp(20);
            graphic.setPadding(inset,inset,inset,inset);
            graphic.setBackground(ui.box(TINT,44));
            emptySlot.addView(graphic,ui.dp(80),ui.dp(80));
            String reason=!key.isEmpty()?"没有匹配的内容":server.sources.length()==0?"连接第一个媒体库":summary;
            var headline=ui.label(reason,21,TEXT);
            headline.setGravity(Gravity.CENTER);
            headline.setPadding(0,ui.dp(20),0,ui.dp(6));
            emptySlot.addView(headline);
            var hint=ui.caption(!key.isEmpty()?"换个片名、剧名或媒体库名称试试":tip);
            hint.setGravity(Gravity.CENTER);
            hint.setPadding(0,0,0,ui.dp(20));
            emptySlot.addView(hint,FULL,WRAP);
            if (!key.isEmpty()) emptySlot.addView(ui.button("清空搜索",false,()->searchField.setText("")));
            else if(server.sources.length()==0) emptySlot.addView(ui.button(R.drawable.ic_plus,"管理媒体库",true,()->new Sources(this).show()));
            else if(category==7 || category==8 || category==1 || category==6)
                emptySlot.addView(ui.button("浏览全部影片",false,()->go(0,"",false)));
        }
        ((Covers)grid.getAdapter()).notifyDataSetChanged();
        if (visible.isEmpty() || reset) restorePosition(0);
        showSelection();
    }

    private void restorePosition(int index) {
        // A single in-progress film may be represented solely by the hero.
        if (index<0 || index>=visible.size()) index=0;
        grid.setSelection(index);
        feature.setExpanded(index==0,false);
    }

    private void showResume(Film film) {
        var card=new FrameLayout(this);
        card.setBackground(ui.box(PANEL,20));
        card.setClipToOutline(true);
        var image=ui.image();
        server.cover(film,image);
        card.addView(image,FULL,FULL);
        var shade=new View(this);
        shade.setBackground(new GradientDrawable(GradientDrawable.Orientation.TOP_BOTTOM,
                new int[]{0x44050b11,0x0d050b11,0xe8050b11}));
        card.addView(shade,FULL,FULL);

        var tag=ui.label(film.position>0?"上次播放":"下一集",12,TEXT);
        tag.setCompoundDrawablesRelative(ui.drawable(R.drawable.ic_history,ACCENT,15),null,null,null);
        tag.setCompoundDrawablePadding(ui.dp(5));
        tag.setPadding(ui.dp(10),ui.dp(5),ui.dp(10),ui.dp(5));
        tag.setBackground(ui.box(0xb60a1017,20));
        var tagParams=new FrameLayout.LayoutParams(WRAP,WRAP,Gravity.TOP|Gravity.START);
        tagParams.setMargins(ui.dp(15),ui.dp(14),ui.dp(15),0);
        card.addView(tag,tagParams);

        var row=ui.stack(false);
        var info=ui.stack(true);
        var name=ui.label(film.title,23,TEXT);
        name.setShadowLayer(ui.dp(3),0,ui.dp(1),0xaa000000);
        info.addView(name,FULL,WRAP);
        String status=film.position>0 && film.duration>film.position ? remaining(film.duration-film.position) : film.cardInfo;
        String caption=film.source.isEmpty()?status:status.isEmpty()?film.source:film.source+"  ·  "+status;
        var secondary=ui.label(caption,13,0xffe0e6ed);
        secondary.setPadding(0,ui.dp(4),0,0);
        info.addView(secondary,FULL,WRAP);
        row.addView(info,flex());
        var arrow=ui.glyph(R.drawable.ic_play,ON_ACCENT,24);
        int pad=ui.dp(12);
        arrow.setPadding(pad,pad,pad,pad);
        arrow.setBackground(ui.box(ACCENT,28));
        row.addView(arrow,ui.dp(50),ui.dp(50));
        var rowParams=new FrameLayout.LayoutParams(FULL,WRAP,Gravity.BOTTOM);
        rowParams.setMargins(ui.dp(18),0,ui.dp(18),ui.dp(27));
        card.addView(row,rowParams);
        if(film.position>0 && film.duration>0){
            var progress=ui.progress();
            progress.setProgress((int)(100*film.position/film.duration));
            var track=new FrameLayout.LayoutParams(FULL,ui.dp(4),Gravity.BOTTOM);
            track.setMargins(ui.dp(18),0,ui.dp(18),ui.dp(13));
            card.addView(progress,track);
        }
        card.setContentDescription("继续播放 "+film.title+"，"+caption);
        card.setFocusable(true);
        card.setOnClickListener(v -> play(film));
        card.setOnLongClickListener(v -> { actions(film); return true; });
        ui.ripple(card);
        var params=new LinearLayout.LayoutParams(FULL,Math.min(ui.dp(230),
                Math.max(ui.dp(152),Math.round(root.getHeight()*.222f))));
        params.topMargin=ui.dp(12);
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
        details.addView(ui.button(R.drawable.ic_play,f.position>0?"继续播放   "+time(f.position):"播放",
                true,()->play(f)),primaryParams);
        details.addView(new View(this),FULL,ui.dp(10));
        if(f.position>0) details.addView(ui.row(R.drawable.ic_rotate_ccw,"从头播放",null,false,()->play(f,0)));
        if(server.canCast) details.addView(ui.row(R.drawable.ic_cast,"投屏",null,false,
                ()->new Cast(this,f,f.position,()->{}).show()));
        if(!server.privateSpace) {
            details.addView(ui.row(R.drawable.ic_heart,f.favorite?"移出收藏":"加入收藏",null,false,
                    ()->saveToList(f,"favorites",!f.favorite)));
            details.addView(ui.row(R.drawable.ic_bookmark,f.later?"移出稍后观看":"加入稍后观看",null,false,
                    ()->saveToList(f,"later",!f.later)));
            details.addView(ui.row(R.drawable.ic_download,"下载原画",null,false,()->offline.save(f)));
        }
        details.addView(ui.row(f.watched?R.drawable.ic_eye_off:R.drawable.ic_eye,
                f.watched?"标为未看":"标为已看",null,false,()->updateHistory(f,"watched")));
        if(f.position>0) details.addView(ui.row(R.drawable.ic_history,"重置进度",null,false,()->updateHistory(f,"reset-progress")));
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
        final ProgressBar progress = ui.progress();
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
            poster.addView(progress,new FrameLayout.LayoutParams(FULL,ui.dp(4),Gravity.BOTTOM));
            addView(poster,FULL,ui.dp(90));
            var line = ui.stack(false);
            var text = ui.stack(true);
            title.setTypeface(android.graphics.Typeface.create("sans-serif-medium",android.graphics.Typeface.NORMAL));
            text.addView(title,FULL,ui.dp(30));
            text.addView(meta,FULL,ui.dp(18));
            line.addView(text,flex());
            more = ui.icon(R.drawable.ic_more,"影片操作",() -> actions(film));
            more.setPadding(ui.dp(12),ui.dp(12),0,ui.dp(12));
            more.setFocusable(false);
            more.setColorFilter(DIM);
            line.addView(more,ui.dp(40),ui.dp(CONTROL));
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
            meta.setText(f.cardInfo.isEmpty() ? f.source : f.cardInfo.replace("  ","  ·  "));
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
        if (server != null && (librarySubpage() || (!sourceId.isEmpty() && category==0 && query.isEmpty()))) {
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
        clearNotice();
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
