package io.lumina.client;

import android.app.Dialog;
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
    private final TextView clock, play, mode, status;
    private final SeekBar seek;
    private ExoPlayer player;
    private boolean compat, dragging, ready, warned, handedOff;
    private long offset, checkpoint, lastSaved = -1;
    private float aspect = 16f / 9;
    private final Runnable hide = () -> hideControls();

    Playback(MainActivity activity, Server.Film item, long start) {
        super(activity, android.R.style.Theme_Material_NoActionBar_Fullscreen);
        host = activity;
        host.getWindow().setBackgroundDrawable(new android.graphics.drawable.ColorDrawable(0xff000000));
        film = item;
        server = item.local == null ? host.server : null;
        captions = server == null ? null : new Captions(host,item);
        checkpoint = start;
        compat = server != null && film.needsFix;
        Ui ui = host.ui;
        stage = new FrameLayout(host);
        stage.setBackgroundColor(0xff000000);
        surface = new TextureView(host) {
            @Override protected void onMeasure(int w, int h) {
                int width = MeasureSpec.getSize(w), height = MeasureSpec.getSize(h);
                setMeasuredDimension(Math.min(width, Math.round(height * aspect)),
                        Math.min(height, Math.round(width / aspect)));
            }
        };
        stage.addView(surface,new FrameLayout.LayoutParams(FULL,FULL, Gravity.CENTER));
        if (captions != null) {
            captions.view.setPadding(ui.dp(16), 0, ui.dp(16), ui.dp(64));
            stage.addView(captions.view);
        }
        controls = ui.stack(true);
        controls.setOnApplyWindowInsetsListener((v, insets) -> {
            v.setPadding(insets.getSystemWindowInsetLeft(),insets.getSystemWindowInsetTop(),
                    insets.getSystemWindowInsetRight(),insets.getSystemWindowInsetBottom());
            if (captions != null) {
                captions.view.setPadding(insets.getSystemWindowInsetLeft() + ui.dp(16), 0,
                        insets.getSystemWindowInsetRight() + ui.dp(16),
                        insets.getSystemWindowInsetBottom() + ui.dp(64));
            }
            return insets;
        });
        var top = ui.stack(false);
        top.setBackgroundColor(0xaa000000);
        top.addView(ui.button("返回",false,this::dismiss));
        var title = ui.label("  " + film.title,16,TEXT);
        top.addView(title,flex());
        if (captions != null) top.addView(ui.button("字幕",false,captions::choose));
        if (server != null && server.canCast) top.addView(ui.button("投屏",false,() -> {
            new Cast(host,film,position(),() -> {
                handedOff = true;
                if (player != null) player.pause();
            }).show();
        }));
        controls.addView(top,FULL,WRAP);
        status = ui.label("",15,TEXT);
        status.setGravity(Gravity.CENTER);
        status.setMaxLines(3);
        controls.addView(status,fill());
        var bottom = ui.stack(true);
        bottom.setBackgroundColor(0xbb000000);
        var row = ui.stack(false);
        play = ui.button("暂停",false,() -> {
            if (player == null) return;
            if (player.getPlayerError() != null) load(position(),true);
            else if (player.getPlaybackState() == Player.STATE_ENDED) load(0,true);
            else if (player.getPlayWhenReady()) player.pause();
            else { handedOff = false; player.play(); }
        });
        row.addView(play);
        clock = ui.label("",13,TEXT);
        clock.setGravity(Gravity.CENTER);
        row.addView(clock,flex());
        mode = ui.button("",false,() -> {
            if (player == null) return;
            long ms = position();
            boolean autoplay = player.getPlayWhenReady() || player.getPlayerError() != null;
            compat = !compat;
            load(ms,autoplay);
        });
        if (server != null) row.addView(mode);
        seek = new SeekBar(host);
        seek.setMax(10000);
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
                if (server == null && !player.isCurrentMediaItemSeekable()) {
                    host.toast("此文件无法跳转");
                } else if (compat || !player.isCurrentMediaItemSeekable()) {
                    compat = true;
                    long safeMs = film.duration > 1000 ? Math.min(ms, film.duration - 1000) : ms;
                    load(safeMs,player.getPlayWhenReady());
                } else player.seekTo(ms);
                showControls();
            }
        });
        bottom.addView(seek,FULL,ui.dp(48));
        bottom.addView(row,FULL,WRAP);
        controls.addView(bottom,FULL,WRAP);
        stage.addView(controls);
        stage.setOnClickListener(v -> {
            if (controls.isShown()) hideControls(); else showControls();
        });
        setContentView(stage);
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
        host.root.setVisibility(View.INVISIBLE);
        init(true);
    }

    void restore() { if (player == null) init(false); }

    private void init(boolean autoplay) {
        player = new ExoPlayer.Builder(host).build();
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
            stage.setSystemUiVisibility(View.SYSTEM_UI_FLAG_FULLSCREEN | View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
                    | View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY);
        }
    }

    private void showControls() {
        controls.setVisibility(View.VISIBLE);
        stage.setSystemUiVisibility(View.SYSTEM_UI_FLAG_VISIBLE);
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
        if (captions != null) captions.setEmbeddedCues(cueGroup.cues);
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
        play.setText(failed ? "重试" : ended ? "重播" : p.getPlayWhenReady() ? "暂停" : "播放");
        status.setText(failed ? (server == null ? "本机无法解码此文件" : "播放失败，请检查 Mac 连接或切换播放模式") :
                state == Player.STATE_BUFFERING ? "正在加载…" : "");
        stage.setKeepScreenOn(p.isPlaying() || state == Player.STATE_BUFFERING);
        if (events.contains(Player.EVENT_IS_PLAYING_CHANGED) || failed || ended) showControls();
    }

    private final Runnable tick = new Runnable() {
        public void run() {
            if (player == null) return;
            long ms = position();
            if (captions != null) captions.update(ms);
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
        if (captions != null) captions.dismissPicker();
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
        if (captions != null) captions.close();
        host.getWindow().setBackgroundDrawable(new android.graphics.drawable.ColorDrawable(BG));
        host.root.setVisibility(View.VISIBLE);
        super.onStop();
    }
}
