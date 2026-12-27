package io.lumina.client;

import android.app.Dialog;
import android.app.AlertDialog;
import android.content.pm.ActivityInfo;
import android.graphics.drawable.GradientDrawable;
import android.content.res.ColorStateList;
import android.os.*;
import android.view.*;
import android.widget.*;
import androidx.media3.common.*;
import androidx.media3.datasource.okhttp.OkHttpDataSource;
import androidx.media3.exoplayer.ExoPlayer;
import androidx.media3.exoplayer.source.ProgressiveMediaSource;
import java.util.UUID;
import static io.lumina.client.Ui.*;

final class Playback extends Dialog implements Player.Listener {
    private final MainActivity host;
    private final Server server;
    private final Captions captions;
    private final Server.Film film;
    private final String sid = UUID.randomUUID().toString();
    private final Handler handler = new Handler(Looper.getMainLooper());
    private final TextureView surface;
    private final FrameLayout stage;
    private final LinearLayout controls;
    private final TextView clock, mode, status, speed;
    private final ImageButton play, fullscreen, fit;
    private final int originalOrientation;
    private boolean expanded, crop;
    private float rate = 1f;
    private final SeekBar seek;
    private ExoPlayer player;
    private boolean compat, dragging, ready, warned, handedOff;
    private long offset, checkpoint, lastSaved = -1;
    private float aspect = 16f / 9;
    private final Runnable clearHint = this::clearHint;
    private void clearHint() {
        if (player != null && player.getPlaybackState() == Player.STATE_READY) status.setText("");
    }
    private final Runnable hide = () -> hideControls();

    @android.annotation.SuppressLint("ClickableViewAccessibility")
    Playback(MainActivity activity, Server.Film item, long start) {
        super(activity, android.R.style.Theme_Material_NoActionBar_Fullscreen);
        host = activity;
        Window window = getWindow();
        window.setNavigationBarColor(0xff000000);
        if (Build.VERSION.SDK_INT >= 28) {
            var attributes = window.getAttributes();
            attributes.layoutInDisplayCutoutMode = Build.VERSION.SDK_INT >= 30
                    ? WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
                    : WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES;
            window.setAttributes(attributes);
        }
        if (Build.VERSION.SDK_INT >= 30) window.setDecorFitsSystemWindows(false);
        originalOrientation = host.getRequestedOrientation();
        host.getWindow().setBackgroundDrawable(new android.graphics.drawable.ColorDrawable(0xff000000));
        film = item;
        server = item.local == null ? host.server : null;
        captions = new Captions(host,item);
        checkpoint = start;
        compat = server != null && film.needsFix;
        Ui ui = host.ui;
        stage = new FrameLayout(host);
        stage.setBackgroundColor(0xff000000);
        surface = new TextureView(host) {
            @Override protected void onMeasure(int w, int h) {
                int width = MeasureSpec.getSize(w), height = MeasureSpec.getSize(h);
                int scaledWidth = Math.round(height * aspect), scaledHeight = Math.round(width / aspect);
                setMeasuredDimension(crop ? Math.max(width,scaledWidth) : Math.min(width,scaledWidth),
                        crop ? Math.max(height,scaledHeight) : Math.min(height,scaledHeight));
            }
        };
        stage.addView(surface,new FrameLayout.LayoutParams(FULL,FULL, Gravity.CENTER));
        captions.view.setPadding(ui.dp(16), 0, ui.dp(16), ui.dp(64));
        stage.addView(captions.view);
        controls = ui.stack(true);
        var top = ui.stack(false);
        top.setBackground(ui.fade(GradientDrawable.Orientation.TOP_BOTTOM,0xcf000000,0));
        top.setPadding(ui.dp(4),ui.dp(6),ui.dp(6),ui.dp(14));
        top.addView(ui.icon(R.drawable.ic_back,"返回",this::back));
        var title = ui.label("  " + film.title,16,TEXT);
        top.addView(title,flex());
        top.addView(ui.icon(R.drawable.ic_subs,"字幕",() -> captions.choose(player)));
        if (server != null && server.canCast) top.addView(ui.icon(R.drawable.ic_cast,"投屏",() -> {
            ExoPlayer original = player;
            new Cast(host,film,position(),() -> {
                if (!isShowing() || player == null || player != original) return;
                handedOff = true;
                player.pause();
            }).show();
        }));
        controls.addView(top,FULL,WRAP);
        fit = ui.icon(R.drawable.ic_fit,"铺满画面",() -> toggleCrop());
        top.addView(fit);
        controls.addView(new View(host), fill());
        var transport = ui.stack(false);
        transport.setGravity(Gravity.CENTER);
        transport.addView(skipButton(-10),ui.dp(60),ui.dp(60));
        play = ui.icon(R.drawable.ic_pause,"暂停",() -> {
            if (player == null) return;
            if (player.getPlayerError() != null) load(position(),true);
            else if (player.getPlaybackState() == Player.STATE_ENDED) load(0,true);
            else if (player.getPlayWhenReady()) player.pause();
            else { handedOff = false; player.play(); }
        });
        play.setBackground(ui.box(0xeeffffff,40));
        play.setColorFilter(BG);
        play.setPadding(ui.dp(17),ui.dp(17),ui.dp(17),ui.dp(17));
        var playParams = new LinearLayout.LayoutParams(ui.dp(64),ui.dp(64));
        playParams.setMargins(ui.dp(28),0,ui.dp(28),0);
        transport.addView(play,playParams);
        transport.addView(skipButton(10),ui.dp(60),ui.dp(60));
        controls.addView(transport,FULL,WRAP);
        status = ui.label("",14,TEXT);
        status.setGravity(Gravity.CENTER);
        status.setMaxLines(2);
        controls.addView(status,fill());
        var bottom = ui.stack(true);
        bottom.setPadding(ui.dp(6),ui.dp(8),ui.dp(6),ui.dp(4));
        bottom.setBackground(ui.fade(GradientDrawable.Orientation.TOP_BOTTOM,0,0xdf000000));
        var row = ui.stack(false);
        clock = ui.label("",13,TEXT);
        clock.setPadding(ui.dp(10),0,0,0);
        row.addView(clock,flex());
        speed = ui.button("1×",false,this::chooseSpeed);
        speed.setBackgroundColor(0);
        row.addView(speed);
        mode = ui.button("",false,() -> {
            if (player == null) return;
            long ms = position();
            boolean autoplay = player.getPlayWhenReady() || player.getPlayerError() != null;
            compat = !compat;
            load(ms,autoplay);
        });
        mode.setBackgroundColor(0);
        if (server != null) row.addView(mode);
        fullscreen = ui.icon(R.drawable.ic_expand,"全屏",() -> setExpanded(!expanded));
        row.addView(fullscreen);
        seek = new SeekBar(host);
        seek.setMax(10000);
        seek.setProgressTintList(ColorStateList.valueOf(ACCENT));
        seek.setThumbTintList(ColorStateList.valueOf(ACCENT));
        seek.setContentDescription("播放进度");
        seek.setOnSeekBarChangeListener(new SeekBar.OnSeekBarChangeListener() {
            public void onStartTrackingTouch(SeekBar bar) { dragging = true; handler.removeCallbacks(hide); }
            public void onProgressChanged(SeekBar bar,int value,boolean fromUser) {
                if (fromUser) clock.setText(time(film.duration * value / 10000));
            }
            public void onStopTrackingTouch(SeekBar bar) {
                dragging = false;
                if (player == null) return;
                long ms = film.duration * bar.getProgress() / 10000;
                seekTo(ms);
                showControls();
            }
        });
        bottom.addView(seek,FULL,ui.dp(38));
        bottom.addView(row,FULL,WRAP);
        controls.addView(bottom,FULL,WRAP);
        controls.setOnApplyWindowInsetsListener((v, insets) -> {
            int left = insets.getSystemWindowInsetLeft(), right = insets.getSystemWindowInsetRight();
            int topInset = insets.getSystemWindowInsetTop(), bottomInset = insets.getSystemWindowInsetBottom();
            if (Build.VERSION.SDK_INT >= 28 && insets.getDisplayCutout() != null) {
                var cutout = insets.getDisplayCutout();
                left = Math.max(left,cutout.getSafeInsetLeft());
                right = Math.max(right,cutout.getSafeInsetRight());
                topInset = Math.max(topInset,cutout.getSafeInsetTop());
                bottomInset = Math.max(bottomInset,cutout.getSafeInsetBottom());
            }
            top.setPadding(left+ui.dp(4),topInset+ui.dp(6),right+ui.dp(6),ui.dp(14));
            bottom.setPadding(left+ui.dp(6),ui.dp(8),right+ui.dp(6),bottomInset+ui.dp(4));
            captions.view.setPadding(left + ui.dp(16),0,right + ui.dp(16),bottomInset + ui.dp(64));
            return insets;
        });
        stage.addView(controls);
        stage.setOnClickListener(v -> {
            if (controls.isShown()) hideControls(); else showControls();
        });
        var taps = new GestureDetector(host,new GestureDetector.SimpleOnGestureListener() {
            @Override public boolean onDown(MotionEvent e) { return true; }
            @Override public boolean onSingleTapConfirmed(MotionEvent e) { return stage.performClick(); }
            @Override public boolean onDoubleTap(MotionEvent e) {
                float fraction = e.getX() / Math.max(1, stage.getWidth());
                if (fraction < .35f) skip(-10);
                else if (fraction > .65f) skip(10);
                else play.performClick();
                return true;
            }
        });
        // GestureDetector forwards confirmed taps to performClick above.
        stage.setOnTouchListener((v,e) -> taps.onTouchEvent(e));
        setContentView(stage);
    }

    private View skipButton(int seconds) {
        var box = new FrameLayout(host);
        var icon = host.ui.icon(R.drawable.ic_forward,seconds < 0 ? "后退 10 秒" : "快进 10 秒",() -> skip(seconds));
        if (seconds < 0) icon.setScaleX(-1);
        icon.setBackground(host.ui.box(0x76000000,32));
        int pad = host.ui.dp(8);
        icon.setPadding(pad,pad,pad,pad);
        box.addView(icon);
        var text = host.ui.label("10",12,TEXT);
        text.setGravity(Gravity.CENTER);
        text.setPadding(0,host.ui.dp(4),0,0);
        text.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        box.addView(text);
        return box;
    }

    private void skip(int seconds) {
        if (player == null || !ready) return;
        seekTo(position() + seconds * 1000L);
        showControls();
    }

    private void seekTo(long target) {
        long ms = Math.max(0, target);
        if (film.duration > 0) ms = Math.min(ms, Math.max(0,film.duration - 500));
        if (!compat && player.isCurrentMediaItemSeekable()) player.seekTo(ms);
        else if (server == null) host.toast("此文件无法跳转");
        else {
            compat = true;
            load(ms,player.getPlayWhenReady());
        }
    }

    private void chooseSpeed() {
        float[] rates = {.5f,.75f,1f,1.25f,1.5f,1.75f,2f};
        String[] labels = {"0.5×","0.75×","1×","1.25×","1.5×","1.75×","2×"};
        int selected = 2;
        for (int i=0; i<rates.length; i++) if (rates[i]==rate) selected=i;
        host.present(new AlertDialog.Builder(host).setTitle("播放速度")
                .setSingleChoiceItems(labels,selected,(dialog,i) -> {
                    rate = rates[i];
                    speed.setText(labels[i]);
                    if (player != null) player.setPlaybackSpeed(rate);
                    dialog.dismiss();
                    showControls();
                }).create());
    }

    private void toggleCrop() {
        crop = !crop;
        fit.setColorFilter(crop ? ACCENT : TEXT);
        fit.setContentDescription(crop ? "适应画面" : "铺满画面");
        surface.requestLayout();
        status.setText(crop ? "铺满屏幕 · 裁切边缘" : "适应屏幕 · 保留完整画面");
        handler.removeCallbacks(clearHint);
        handler.postDelayed(clearHint,1200);
        showControls();
    }

    private void back() {
        if (expanded) setExpanded(false);
        else dismiss();
    }

    // Older devices dispatch Back through Dialog, newer ones through the window.
    @android.annotation.SuppressLint("GestureBackNavigation")
    @Override public void onBackPressed() { back(); }

    private void setExpanded(boolean value) {
        expanded = value;
        fullscreen.setContentDescription(value ? "退出全屏" : "全屏");
        fullscreen.setImageResource(value ? R.drawable.ic_collapse : R.drawable.ic_expand);
        host.setRequestedOrientation(value ? ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE : originalOrientation);
        showControls();
    }

    private void systemBars(boolean hideBars) {
        if (Build.VERSION.SDK_INT >= 30) {
            WindowInsetsController bars = getWindow().getInsetsController();
            if (bars == null) return;
            bars.setSystemBarsBehavior(WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE);
            if (hideBars) bars.hide(WindowInsets.Type.systemBars());
            else bars.show(WindowInsets.Type.systemBars());
        } else {
            stage.setSystemUiVisibility(hideBars ? View.SYSTEM_UI_FLAG_FULLSCREEN
                    | View.SYSTEM_UI_FLAG_HIDE_NAVIGATION | View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY : 0);
        }
    }

    @Override public void onVideoSizeChanged(VideoSize size) {
        if (size.width > 0 && size.height > 0) {
            aspect = size.width * size.pixelWidthHeightRatio / size.height;
            surface.requestLayout();
        }
    }

    @Override protected void onStart() {
        super.onStart();
        getWindow().setLayout(FULL,FULL);
        if (Build.VERSION.SDK_INT >= 33)
            getOnBackInvokedDispatcher().registerOnBackInvokedCallback(0,this::back);
        host.root.setVisibility(View.INVISIBLE);
        init(true);
    }

    void restore() { if (player == null) init(false); }

    private void init(boolean autoplay) {
        player = new ExoPlayer.Builder(host).build();
        player.setPlaybackSpeed(rate);
        player.setAudioAttributes(AudioAttributes.DEFAULT,true);
        player.setHandleAudioBecomingNoisy(true);
        player.setVideoTextureView(surface);
        player.addListener(this);
        load(checkpoint,autoplay);
        handler.post(tick);
    }

    private long position() { return player == null ? checkpoint : offset + player.getCurrentPosition(); }

    @androidx.annotation.OptIn(markerClass = androidx.media3.common.util.UnstableApi.class)
    private void load(long ms, boolean autoplay) {
        ready = false;
        offset = compat ? ms : 0;
        mode.setText(compat ? "兼容" : "原画");
        String path = compat ? "transcode/" + film.id + ".mp4?ss=" + ms / 1000.0 + "&q=1080p_6m&sid=" + sid
                : "direct/" + film.id + ".mp4";
        // Always use a progressive extractor, including for MKV and fragmented MP4.
        androidx.media3.datasource.DataSource.Factory factory = server == null
                ? new androidx.media3.datasource.FileDataSource.Factory()
                : new OkHttpDataSource.Factory(server.streamHttp());
        var uri = server == null ? android.net.Uri.fromFile(film.local) : android.net.Uri.parse(server.api + path);
        var source = new ProgressiveMediaSource.Factory(factory).createMediaSource(MediaItem.fromUri(uri));
        player.setMediaSource(source, ms - offset);
        player.prepare();
        player.setPlayWhenReady(autoplay);
        showControls();
    }

    private void hideControls() {
        if (player != null && !dragging) {
            controls.setVisibility(View.INVISIBLE);
            systemBars(true);
        }
    }

    private void showControls() {
        controls.setVisibility(View.VISIBLE);
        systemBars(expanded);
        handler.removeCallbacks(hide);
        if (player != null && player.isPlaying()) handler.postDelayed(hide,3500);
    }

    @Override public void onPlayerError(PlaybackException error) {
        if (!compat && server != null) {
            compat = true;
            load(position(),player.getPlayWhenReady());
        }
    }

    @Override public void onCues(androidx.media3.common.text.CueGroup cueGroup) {
        captions.setEmbeddedCues(cueGroup.cues);
    }

    @Override public void onEvents(Player p, Player.Events events) {
        if (player == null) return;
        int state = p.getPlaybackState();
        if (state == Player.STATE_READY) {
            ready = true;
            if (p.getDuration() > 0 && (!compat || film.duration <= 0)) film.duration = p.getDuration();
        }
        boolean failed = p.getPlayerError() != null;
        boolean ended = state == Player.STATE_ENDED;
        if (ended || !p.getPlayWhenReady()) save();
        play.setContentDescription(failed ? "重试" : ended ? "重播" : p.getPlayWhenReady() ? "暂停" : "播放");
        play.setImageResource(failed || ended ? R.drawable.ic_replay :
                p.getPlayWhenReady() ? R.drawable.ic_pause : R.drawable.ic_play);
        status.setText(failed ? (server == null ? "本机无法解码此文件" : "播放失败，请检查 Mac 连接或切换播放模式") :
                state == Player.STATE_BUFFERING ? "正在加载…" : "");
        stage.setKeepScreenOn(p.isPlaying() || state == Player.STATE_BUFFERING);
        if (events.contains(Player.EVENT_IS_PLAYING_CHANGED) || failed || ended) showControls();
    }

    private final Runnable tick = new Runnable() {
        public void run() {
            if (player == null) return;
            long ms = position();
            captions.update(ms);
            if (!dragging) {
                seek.setEnabled(film.duration > 0 && ready);
                seek.setProgress(film.duration > 0 ? (int)(ms * 10000 / film.duration) : 0);
                clock.setText(time(ms) + " / " + time(film.duration));
            }
            if (player.isPlaying() && Math.abs(ms - lastSaved) >= 25000) save();
            handler.postDelayed(this,200);
        }
    };

    private void save() {
        long ms = position();
        if (server == null || !ready || ms < 2000 || ms == lastSaved || handedOff) return;
        lastSaved = ms;
        server.save(film,ms,() -> host.runOnUiThread(() -> {
            if (!warned && !host.isDestroyed() && !server.isClosed())
                host.toast("进度同步失败，请检查网络或刷新媒体库");
            warned = true;
        }));
    }

    void suspend() {
        captions.dismissPicker();
        if (player == null) return;
        checkpoint = position();
        save();
        handler.removeCallbacksAndMessages(null);
        player.removeListener(this);
        player.release();
        player = null;
    }
    @Override protected void onStop() {
        suspend();
        captions.close();
        if (expanded) host.setRequestedOrientation(originalOrientation);
        host.getWindow().setBackgroundDrawable(new android.graphics.drawable.ColorDrawable(BG));
        host.root.setVisibility(View.VISIBLE);
        super.onStop();
    }
}
