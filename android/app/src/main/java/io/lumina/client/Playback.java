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
    private Captions captions;
    private Server.Film film;
    private Server.ProgressSession progressSession;
    private boolean allowResume, takeoverShown, suspended;
    private long resumeDeadline;
    private void startSession(boolean resumeAllowed) {
        if (server==null) return;
        progressSession=server.beginPlayback(film);
        takeoverShown=false;
        allowResume=resumeAllowed;
        resumeDeadline=ready ? SystemClock.elapsedRealtime()+3000 : 0;
    }
    private final TextView title;
    private final android.content.SharedPreferences preferences;
    private boolean autoNext;
    private final String sid = UUID.randomUUID().toString();
    private final Handler handler = new Handler(Looper.getMainLooper());
    private final TextureView surface;
    private final FrameLayout stage;
    private final LinearLayout controls;
    private final TextView clock, mode, status, speed;
    private final ImageButton play, fullscreen, fit, settingsButton;
    private final int originalOrientation;
    private boolean expanded, crop, boosted, locked;
    private long swipeTarget=-1;
    private float zoom=1;
    private ImageButton unlock;
    private float rate = 1f;
    private float volume = 1f;
    private TrackSelectionParameters savedTracks;
    private final SeekBar seek;
    private ExoPlayer player;
    private boolean compat, dragging, ready, warned, handedOff;
    private long offset, checkpoint, lastSaved = -1;
    private long pendingSkip = -1;
    private long loadStart, firstFrameMs = -1;
    private static final long[] RETRY_MS = {700, 1600, 3200};
    private int retries;
    private String failureMessage;
    private Runnable recovery;
    private final Runnable clearRetries = () -> retries=0;
    private final Runnable commitSkip = () -> {
        if (player != null && pendingSkip >= 0) seekTo(pendingSkip);
    };

    private void cancelSkip() {
        handler.removeCallbacks(commitSkip);
        pendingSkip = -1;
    }
    private float aspect = 16f / 9;
    private final Runnable clearHint = this::clearHint;
    private void clearHint() {
        if (player != null && player.getPlaybackState() == Player.STATE_READY) status.setText("");
    }
    private final Runnable hide = this::autoHide;

    @android.annotation.SuppressLint("ClickableViewAccessibility")
    Playback(MainActivity activity, Server.Film item, long start) {
        super(activity, android.R.style.Theme_Material_NoActionBar_Fullscreen);
        host = activity;
        preferences = host.getSharedPreferences("player",0);
        rate = preferences.getFloat("speed",1f);
        crop = preferences.getBoolean("crop",false);
        autoNext = preferences.getBoolean("autoNext",false);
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
                // Keep surface allocation strictly bounded to viewport; apply crop and pinch zoom via View scale
                // to avoid exceeding GL_MAX_TEXTURE_SIZE or causing GPU OOM.
                setMeasuredDimension(Math.max(1, Math.min(width, scaledWidth)),
                        Math.max(1, Math.min(height, scaledHeight)));
            }
            @Override protected void onSizeChanged(int w, int h, int ow, int oh) {
                super.onSizeChanged(w, h, ow, oh);
                applyScale();
            }
        };
        stage.addView(surface,new FrameLayout.LayoutParams(FULL,FULL, Gravity.CENTER));
        captions.view.setPadding(ui.dp(16), 0, ui.dp(16), ui.dp(64));
        stage.addView(captions.view);
        var upperSpace = new View(host);
        status = ui.label("",14,TEXT);
        controls = new LinearLayout(host) {
            @Override protected void onMeasure(int width, int height) {
                var space = (LayoutParams)upperSpace.getLayoutParams();
                space.weight = isTall(MeasureSpec.getSize(width), MeasureSpec.getSize(height)) ? 4f : 1f;
                super.onMeasure(width, height);
            }
        };
        controls.setOrientation(LinearLayout.VERTICAL);
        var top = ui.stack(false);
        top.setBackground(ui.fade(GradientDrawable.Orientation.TOP_BOTTOM,0xcf000000,0));
        top.setPadding(ui.dp(4),ui.dp(6),ui.dp(6),ui.dp(14));
        top.addView(ui.icon(R.drawable.ic_back,"返回",this::exit));
        title = ui.label("  " + film.title,16,TEXT);
        top.addView(title,flex());
        settingsButton=ui.icon(R.drawable.ic_more,"播放设置",this::options);
        top.addView(settingsButton);
        top.addView(ui.icon(R.drawable.ic_subs,"字幕",() -> captions.choose(player)));
        if (server != null && server.canCast) top.addView(ui.icon(R.drawable.ic_cast,"投屏",() -> {
            ExoPlayer original = player;
            var castFilm = film;
            new Cast(host,film,pendingSkip>=0 ? pendingSkip : position(),() -> {
                if (!isShowing() || player == null || player != original || film != castFilm) return;
                cancelRecovery();
                cancelSkip();
                failureMessage=null;
                status.setText("");
                handedOff = true;
                player.pause();
            }).show();
        }));
        controls.addView(top,FULL,WRAP);
        fit = ui.icon(R.drawable.ic_fit,"铺满画面",() -> toggleCrop());
        fit.setColorFilter(crop ? ACCENT : TEXT);
        fit.setContentDescription(crop ? "适应画面" : "铺满画面");
        top.addView(fit);
        controls.addView(upperSpace, fill());
        play = ui.icon(R.drawable.ic_pause,"暂停",() -> {
            if (player == null) return;
            if (player.getPlayerError() != null) {
                handedOff = false;
                suspended = false;
                if (server != null) startSession(false);
                load(position(),true);
            } else if (player.getPlaybackState() == Player.STATE_ENDED) {
                handedOff = false;
                suspended = false;
                if (server != null) startSession(false);
                load(0,true);
            } else if (player.getPlayWhenReady()) {
                player.pause();
            } else {
                boolean shouldSync = handedOff || suspended;
                boolean reacquire = shouldSync || (progressSession != null && progressSession.superseded);
                handedOff = false;
                suspended = false;
                if (server != null && reacquire) startSession(shouldSync);
                player.play();
            }
        });
        play.setBackground(ui.box(0xeeffffff,TRANSPORT/2));
        play.setColorFilter(BG);
        int playPad = ui.dp((TRANSPORT - 28)/2);
        play.setPadding(playPad,playPad,playPad,playPad);
        var transport = ui.transportRow(skipButton(-10),play,skipButton(10));
        controls.addView(transport,FULL,WRAP);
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
        speed = ui.tool((rate==Math.floor(rate)?Integer.toString((int)rate):Float.toString(rate))+"×",this::chooseSpeed);
        row.addView(speed);
        mode = ui.tool("",() -> {
            if (player == null) return;
            long ms = position();
            boolean autoplay = player.getPlayWhenReady() || player.getPlayerError() != null;
            compat = !compat;
            load(ms,autoplay);
        });
        if (server != null) row.addView(mode);
        fullscreen = ui.icon(R.drawable.ic_expand,"全屏",() -> setExpanded(!expanded));
        row.addView(fullscreen);
        if (ui.tv) fullscreen.setVisibility(View.GONE);
        seek = new SeekBar(host);
        seek.setMax(10000);
        seek.setProgressTintList(ColorStateList.valueOf(ACCENT));
        seek.setThumbTintList(ColorStateList.valueOf(ACCENT));
        seek.setContentDescription("播放进度");
        ui.focusStyle(seek);
        seek.setOnSeekBarChangeListener(new SeekBar.OnSeekBarChangeListener() {
            public void onStartTrackingTouch(SeekBar bar) { allowResume = false; cancelSkip(); dragging = true; handler.removeCallbacks(hide); }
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
        // SubtitleView is a sibling of controls. Apply its safe area after the
        // current layout pass, including inset changes with unchanged window bounds.
        Runnable placeCaptions = () -> {
            View view = captions.view;
            if (!view.isAttachedToWindow()) return;
            int height = controls.getHeight();
            int lowerEdge = isTall(controls.getWidth(), height) ? transport.getTop() : bottom.getTop();
            int left = bottom.getPaddingLeft()+ui.dp(10);
            int right = bottom.getPaddingRight()+ui.dp(10);
            int avoid = Math.max(0, height-lowerEdge);
            if (view.getPaddingLeft()!=left || view.getPaddingRight()!=right || view.getPaddingBottom()!=avoid)
                view.setPadding(left,0,right,avoid);
        };
        View.OnLayoutChangeListener changed = (v,l,t,r,b,ol,ot,or,ob) -> {
            controls.removeCallbacks(placeCaptions);
            controls.post(placeCaptions);
        };
        transport.addOnLayoutChangeListener(changed);
        bottom.addOnLayoutChangeListener(changed);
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
            transport.setPadding(left,0,right,0);
            return insets;
        });
        stage.addView(controls);
        unlock = ui.icon(R.drawable.ic_lock,"解除触摸锁定",()->{
            locked=false;
            unlock.setVisibility(View.GONE);
            showControls();
        });
        unlock.setBackground(ui.box(0x99000000,24));
        unlock.setVisibility(View.GONE);
        var params=new FrameLayout.LayoutParams(ui.dp(48),ui.dp(48),Gravity.CENTER_VERTICAL|Gravity.END);
        params.rightMargin=ui.dp(24);
        stage.addView(unlock,params);
        stage.setOnClickListener(v -> {
            if (controls.isShown()) hideControls(); else showControls();
        });
        var taps = new GestureDetector(host,new GestureDetector.SimpleOnGestureListener() {
            private float initialLight,initialVolume;
            private long initialMs;
            private boolean horizontal, moving;
            @Override public boolean onDown(MotionEvent e) {
                moving=false;
                initialMs=position();
                initialVolume=player==null?1:player.getVolume();
                initialLight=getWindow().getAttributes().screenBrightness;
                if(initialLight<0)initialLight=android.provider.Settings.System.getInt(
                        host.getContentResolver(),android.provider.Settings.System.SCREEN_BRIGHTNESS,128)/255f;
                return true;
            }
            @Override public void onLongPress(MotionEvent e){
                if(player==null||!player.isPlaying()||locked)return;
                boosted=true;
                player.setPlaybackSpeed(2f);
                host.toast("松手恢复原倍速");
            }
            @Override public boolean onScroll(MotionEvent a,MotionEvent b,float dx,float dy){
                if(a==null||player==null||boosted||!ready)return false;
                float x=b.getX()-a.getX(), y=a.getY()-b.getY();
                if(!moving){horizontal=Math.abs(x)>Math.abs(y);moving=true;}
                showControls();
                handler.removeCallbacks(hide);
                if(horizontal && film.duration>0){
                    swipeTarget=Math.max(0,Math.min(film.duration,initialMs+(long)(x/Math.max(1,stage.getWidth())*
                            Math.min(film.duration,180000L))));
                    status.setText(time(swipeTarget));
                }else if(!horizontal){
                    float change=y/Math.max(1,stage.getHeight());
                    if(a.getX()<stage.getWidth()/2f){
                        var attrs=getWindow().getAttributes();
                        attrs.screenBrightness=Math.min(1f,Math.max(.02f,initialLight+change));
                        getWindow().setAttributes(attrs);
                        status.setText("亮度 "+Math.round(attrs.screenBrightness*100)+"%");
                    }else{
                        player.setVolume(Math.min(1f,Math.max(0f,initialVolume+change)));
                        status.setText("播放器音量 "+Math.round(player.getVolume()*100)+"%");
                    }
                }
                return true;
            }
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
        var scale=new ScaleGestureDetector(host,new ScaleGestureDetector.SimpleOnScaleGestureListener(){
            @Override public boolean onScale(ScaleGestureDetector detector){
                zoom=Math.max(1,Math.min(3,zoom*detector.getScaleFactor()));
                applyScale();
                return true;
            }
        });
        scale.setQuickScaleEnabled(false);
        stage.setOnTouchListener((v,e)->{
            if(locked)return true;
            scale.onTouchEvent(e);
            int action=e.getActionMasked();
            if(action==MotionEvent.ACTION_POINTER_DOWN){
                multiTouch=true;
                var cancel=MotionEvent.obtain(e);
                cancel.setAction(MotionEvent.ACTION_CANCEL);
                taps.onTouchEvent(cancel);
                cancel.recycle();
                swipeTarget=-1;
            }
            if(!multiTouch && e.getPointerCount()==1)taps.onTouchEvent(e);
            if(action==MotionEvent.ACTION_CANCEL||action==MotionEvent.ACTION_UP){
                multiTouch=false;
                if(boosted&&player!=null)player.setPlaybackSpeed(rate);
                boosted=false;
                if(swipeTarget>=0&&action==MotionEvent.ACTION_UP&&player!=null)seekTo(swipeTarget);
                swipeTarget=-1;
                handler.removeCallbacks(clearHint);
                handler.postDelayed(clearHint,600);
                handler.removeCallbacks(hide);
                if(controls.isShown() && player!=null && player.isPlaying())handler.postDelayed(hide,3500);
            }
            return true;
        });
        setContentView(stage);
    }

    static boolean isTall(int width, int height) {
        return height >= width * 1.35f;
    }

    private boolean multiTouch;
    private int compatAudioIndex = -1;

    private void applyScale() {
        int sw = stage.getWidth(), sh = stage.getHeight();
        int vw = surface.getWidth(), vh = surface.getHeight();
        float cropScale = 1f;
        if (crop && sw > 0 && sh > 0 && vw > 0 && vh > 0) {
            cropScale = Math.max((float) sw / vw, (float) sh / vh);
        }
        float total = cropScale * zoom;
        surface.setScaleX(total);
        surface.setScaleY(total);
    }

    private View skipButton(int seconds) {
        var box = new FrameLayout(host);
        var icon = host.ui.icon(R.drawable.ic_forward,seconds < 0 ? "后退 10 秒" : "快进 10 秒",() -> skip(seconds));
        if (seconds < 0) icon.setScaleX(-1);
        icon.setBackground(host.ui.box(0x88000000,TRANSPORT/2));
        int pad = host.ui.dp((TRANSPORT - 36)/2);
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
        long target = clampPosition((pendingSkip >= 0 ? pendingSkip : position()) + seconds * 1000L);
        if (server == null || (!compat && player.isCurrentMediaItemSeekable()
                && target >= position() && target < player.getBufferedPosition())) {
            seekTo(target);
        } else {
            // Accumulate remote skips without restarting the transcoder on each tap.
            pendingSkip = target;
            updateClock(target);
            handler.removeCallbacks(commitSkip);
            handler.postDelayed(commitSkip, compat ? 160 : 120);
        }
        showControls();
    }

    private void updateClock(long ms) {
        String label = time(ms) + " / " + time(film.duration);
        clock.setText(label);
    }

    private long clampPosition(long target) {
        return Math.max(0,film.duration > 0 ? Math.min(target,film.duration - 500) : target);
    }

    private void seekTo(long target) {
        allowResume=false;
        cancelSkip();
        long ms = clampPosition(target);
        if (server!=null && (failureMessage!=null || player.getPlayerError()!=null || recovery!=null)) {
            handedOff=false;
            load(ms,player.getPlayWhenReady());
        } else if (!compat && player.isCurrentMediaItemSeekable()) player.seekTo(ms);
        else if (server == null) host.toast("此文件无法跳转");
        else {
            compat = true;
            load(ms,player.getPlayWhenReady());
        }
    }

    private void options() {
        var options = host.ui.stack(true);
        int pad = host.ui.dp(16);
        options.setPadding(pad,pad,pad,pad);
        var scroll = new ScrollView(host);
        scroll.addView(options);
        var dialog = new AlertDialog.Builder(host).setTitle("播放设置").setView(scroll)
                .setNegativeButton("关闭",null).create();
        if (!film.episodes.isEmpty()) {
            options.addView(host.ui.button("选集",false,()->{
                dialog.dismiss();
                Episodes.show(host,film,film,this::switchTo);
            }),FULL,WRAP);
            var auto = new CheckBox(host);
            auto.setText("自动连播下一集");
            auto.setChecked(autoNext);
            host.ui.focusStyle(auto);
            auto.setOnCheckedChangeListener((v,value)->{
                autoNext=value;
                if (server == null || !server.privateSpace) preferences.edit().putBoolean("autoNext",value).apply();
            });
            options.addView(auto);
        }
        options.addView(host.ui.button("选择音轨",false,()->{dialog.dismiss();chooseAudio();}),FULL,WRAP);
        options.addView(host.ui.button("字幕字号",false,()->{dialog.dismiss();captions.chooseSize();}),FULL,WRAP);
        options.addView(host.ui.button("字幕时间调整",false,()->{dialog.dismiss();captions.timing();}),FULL,WRAP);
        if (!host.ui.tv) options.addView(host.ui.button("锁定触摸",false,()->{
            dialog.dismiss();
            locked=true;
            hideControls();
            unlock.setVisibility(View.VISIBLE);
        }),FULL,WRAP);
        if (firstFrameMs>=0) {
            var metric = host.ui.label("首帧耗时  "+firstFrameMs+" ms",12,DIM);
            metric.setGravity(Gravity.CENTER);
            options.addView(metric,FULL,host.ui.dp(32));
        }
        host.present(dialog);
    }

    @androidx.annotation.OptIn(markerClass = androidx.media3.common.util.UnstableApi.class)
    private void chooseAudio() {
        if (player==null) return;
        var original=film;
        if (compat && server != null) {
            var currentServer = server;
            host.io.execute(() -> {
                try {
                    var arr = currentServer.request("audio-tracks/" + original.id, null).getJSONArray("tracks");
                    var names = new java.util.ArrayList<String>();
                    var indices = new java.util.ArrayList<Integer>();
                    var langs = new java.util.ArrayList<String>();
                    for (int i = 0; i < arr.length(); i++) {
                        var obj = arr.getJSONObject(i);
                        names.add(obj.optString("label", "音轨 " + (i + 1)));
                        indices.add(obj.optInt("index", i));
                        langs.add(obj.optString("language", ""));
                    }
                    host.runOnUiThread(() -> {
                        if (player == null || film != original || server != currentServer || !isShowing()) return;
                        if (names.isEmpty()) { host.toast("未找到可用音轨"); return; }
                        int sel = compatAudioIndex >= 0 ? indices.indexOf(compatAudioIndex) : 0;
                        host.present(new AlertDialog.Builder(host).setTitle("兼容模式音轨")
                                .setSingleChoiceItems(names.toArray(new String[0]), Math.max(0, sel), (d, i) -> {
                                    if (player != null && film == original) {
                                        compatAudioIndex = indices.get(i);
                                        String lang = langs.get(i);
                                        if (!lang.isEmpty() && !C.LANGUAGE_UNDETERMINED.equalsIgnoreCase(lang)
                                                && !currentServer.privateSpace) {
                                            preferences.edit().putString("audioLanguage", lang).apply();
                                        }
                                        load(position(), player.getPlayWhenReady());
                                    }
                                    d.dismiss();
                                }).create());
                    });
                } catch (Exception e) {
                    host.runOnUiThread(() -> {
                        if (film == original && isShowing()) host.toast("音轨列表加载失败");
                    });
                }
            });
            return;
        }
        var names=new java.util.ArrayList<String>();
        var tracks=new java.util.ArrayList<TrackSelectionOverride>();
        int selected=-1;
        for (var group:player.getCurrentTracks().getGroups()) {
            if(group.getType()!=C.TRACK_TYPE_AUDIO)continue;
            for(int i=0;i<group.length;i++){
                if(!group.isTrackSupported(i))continue;
                var format=group.getTrackFormat(i);
                if(group.isTrackSelected(i))selected=names.size();
                tracks.add(new TrackSelectionOverride(group.getMediaTrackGroup(),i));
                names.add("音轨 "+tracks.size()+" · "+(format.label!=null?format.label:
                        format.language!=null?format.language:"默认")+" · "+Math.max(1,format.channelCount)+" 声道");
            }
        }
        if(tracks.isEmpty()){host.toast("未找到可用音轨");return;}
        host.present(new AlertDialog.Builder(host).setTitle("音轨")
                .setSingleChoiceItems(names.toArray(new String[0]),selected,(d,i)->{
                    if(player!=null && film==original) {
                        var selectedTrack=tracks.get(i);
                        var params=player.getTrackSelectionParameters().buildUpon().setOverrideForType(selectedTrack);
                        String language=selectedTrack.mediaTrackGroup.getFormat(selectedTrack.trackIndices.get(0)).language;
                        if (language!=null && !language.isEmpty()
                                && !C.LANGUAGE_UNDETERMINED.equalsIgnoreCase(language)
                                && (server==null || !server.privateSpace)) {
                            preferences.edit().putString("audioLanguage",language).apply();
                            params.setPreferredAudioLanguage(language);
                        }
                        player.setTrackSelectionParameters(params.build());
                    }
                    d.dismiss();
                }).create());
    }

    private void switchTo(Server.Film next) {
        if(player==null || next==film || next.downloading || server!=host.server)return;
        save();
        dragging = false;
        compatAudioIndex = -1;
        View oldCaptionView = captions.view;
        captions.close();
        stage.removeView(captions.view);
        film=next;
        // Numeric overrides belong to the previous media source only.
        player.setTrackSelectionParameters(player.getTrackSelectionParameters().buildUpon()
                .clearOverridesOfType(C.TRACK_TYPE_AUDIO).clearOverridesOfType(C.TRACK_TYPE_TEXT)
                .setTrackTypeDisabled(C.TRACK_TYPE_TEXT,(server==null || !server.privateSpace) && preferences.getBoolean("subtitleOff",false))
                .build());
        checkpoint=next.position;
        startSession(true);
        title.setText("  "+film.title);
        captions=new Captions(host,film);
        captions.view.setPadding(oldCaptionView.getPaddingLeft(),0,oldCaptionView.getPaddingRight(),oldCaptionView.getPaddingBottom());
        stage.addView(captions.view,1);
        controls.requestApplyInsets();
        compat=film.needsFix;
        lastSaved=-1;
        handedOff=false;
        warned=false;
        load(film.position,true);
    }

    private void chooseSpeed() {
        float[] rates = {.5f,.75f,1f,1.25f,1.5f,1.75f,2f};
        String[] labels = {"0.5×","0.75×","1×","1.25×","1.5×","1.75×","2×"};
        int selected = 2;
        for (int i=0; i<rates.length; i++) if (rates[i]==rate) selected=i;
        host.present(new AlertDialog.Builder(host).setTitle("播放速度")
                .setSingleChoiceItems(labels,selected,(dialog,i) -> {
                    rate = rates[i];
                    if (server == null || !server.privateSpace) preferences.edit().putFloat("speed",rate).apply();
                    speed.setText(labels[i]);
                    if (player != null) player.setPlaybackSpeed(rate);
                    dialog.dismiss();
                    showControls();
                }).create());
    }

    private void toggleCrop() {
        zoom=1;
        crop = !crop;
        if (server == null || !server.privateSpace) preferences.edit().putBoolean("crop",crop).apply();
        fit.setColorFilter(crop ? ACCENT : TEXT);
        fit.setContentDescription(crop ? "适应画面" : "铺满画面");
        applyScale();
        status.setText(crop ? "铺满屏幕 · 裁切边缘" : "适应屏幕 · 保留完整画面");
        handler.removeCallbacks(clearHint);
        handler.postDelayed(clearHint,1200);
        showControls();
    }

    @Override public boolean dispatchKeyEvent(KeyEvent event) {
        if (!host.ui.tv) return super.dispatchKeyEvent(event);
        int code=event.getKeyCode();
        boolean down=event.getAction()==KeyEvent.ACTION_DOWN;
        boolean first=down && event.getRepeatCount()==0;
        switch(code) {
            case KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE -> { if (first) play.performClick(); return true; }
            case KeyEvent.KEYCODE_MEDIA_PLAY, KeyEvent.KEYCODE_MEDIA_PAUSE -> {
                if (first && player!=null && player.getPlayWhenReady()!=(code==KeyEvent.KEYCODE_MEDIA_PLAY))
                    play.performClick();
                return true;
            }
            case KeyEvent.KEYCODE_MEDIA_NEXT -> {
                var next=Episodes.next(film);
                if (first && next!=null) switchTo(next);
                return true;
            }
            case KeyEvent.KEYCODE_MEDIA_FAST_FORWARD, KeyEvent.KEYCODE_MEDIA_REWIND -> {
                if (down) skip(code==KeyEvent.KEYCODE_MEDIA_FAST_FORWARD?10:-10);
                return true;
            }
            case KeyEvent.KEYCODE_MENU -> { if (first) options(); return true; }
            case KeyEvent.KEYCODE_CAPTIONS -> { if (first) captions.choose(player); return true; }
            case KeyEvent.KEYCODE_DPAD_LEFT, KeyEvent.KEYCODE_DPAD_RIGHT -> {
                if (!controls.isShown() || play.hasFocus() || seek.hasFocus()) {
                    if (down) {
                        if (!controls.isShown()) { showControls(); play.requestFocus(); }
                        skip(code==KeyEvent.KEYCODE_DPAD_RIGHT?10:-10);
                    }
                    return true;
                }
            }
            case KeyEvent.KEYCODE_ENTER, KeyEvent.KEYCODE_DPAD_CENTER, KeyEvent.KEYCODE_BUTTON_A -> {
                if (!controls.isShown() || play.hasFocus() || controls.findFocus() == null) {
                    if (first) { play.performClick(); showControls(); play.requestFocus(); }
                    return true;
                }
            }
            case KeyEvent.KEYCODE_DPAD_UP, KeyEvent.KEYCODE_DPAD_DOWN -> {
                if (down) {
                    showControls();
                    if (code==KeyEvent.KEYCODE_DPAD_UP && play.hasFocus()) { settingsButton.requestFocus(); return true; }
                    if (code==KeyEvent.KEYCODE_DPAD_DOWN && settingsButton.hasFocus()) { play.requestFocus(); return true; }
                    if (controls.findFocus()==null) { play.requestFocus(); return true; }
                }
            }
        }
        if (down && code!=KeyEvent.KEYCODE_BACK) showControls();
        return super.dispatchKeyEvent(event);
    }

    private void exit() {
        if (expanded) setExpanded(false);
        else dismiss();
    }

    private void back() {
        if (host.ui.tv && controls.isShown()) hideControls();
        else exit();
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
        if (host.ui.tv) hideBars=true;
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
        startSession(checkpoint == film.position);
        init(true);
        if (host.ui.tv) play.requestFocus();
    }

    void restore() { if (player == null) init(false); }

    private void init(boolean autoplay) {
        player = new ExoPlayer.Builder(host).build();
        player.setPlaybackSpeed(rate);
        player.setVolume(volume);
        if (savedTracks != null) player.setTrackSelectionParameters(savedTracks);
        else if (server==null || !server.privateSpace) {
            player.setTrackSelectionParameters(player.getTrackSelectionParameters().buildUpon()
                    .setPreferredAudioLanguage(preferences.getString("audioLanguage",null))
                    .setPreferredTextLanguage(preferences.getString("subtitleLanguage",null))
                    .setTrackTypeDisabled(C.TRACK_TYPE_TEXT,preferences.getBoolean("subtitleOff",false)).build());
        }
        player.setAudioAttributes(AudioAttributes.DEFAULT,true);
        player.setHandleAudioBecomingNoisy(true);
        player.setVideoTextureView(surface);
        player.addListener(this);
        load(checkpoint,autoplay);
        handler.post(tick);
    }

    private long position() {
        return player==null || !ready || failureMessage!=null ? checkpoint : offset+player.getCurrentPosition();
    }

    private void cancelRecovery() {
        if (recovery!=null) handler.removeCallbacks(recovery);
        recovery=null;
        handler.removeCallbacks(clearRetries);
    }

    private void load(long ms, boolean autoplay) {
        retries=0;
        prepare(ms,autoplay);
    }

    @androidx.annotation.OptIn(markerClass = androidx.media3.common.util.UnstableApi.class)
    private void prepare(long ms, boolean autoplay) {
        cancelRecovery();
        cancelSkip();
        checkpoint=ms;
        failureMessage=null;
        loadStart = SystemClock.elapsedRealtime();
        firstFrameMs = -1;
        ready = false;
        offset = compat ? ms : 0;
        mode.setText(compat ? "兼容" : "原画");
        String audioParam = compatAudioIndex >= 0 ? "&audio=" + compatAudioIndex : "";
        String path = compat ? "transcode/" + film.id + ".mp4?ss=" + ms / 1000.0 + "&q=1080p_6m&sid=" + sid + audioParam
                : "direct/" + film.id + ".mp4";
        // Always use a progressive extractor, including for MKV and fragmented MP4.
        androidx.media3.datasource.DataSource.Factory factory = server == null
                ? new androidx.media3.datasource.FileDataSource.Factory()
                : new OkHttpDataSource.Factory(server.streamHttp());
        var uri = server == null ? android.net.Uri.fromFile(film.local) : android.net.Uri.parse(server.api + path);
        var progressive = new ProgressiveMediaSource.Factory(factory);
        // Own the retry budget here. A live transcode must restart at a time,
        // not at a byte offset in a new ffmpeg output.
        if (server!=null) progressive.setLoadErrorHandlingPolicy(
                new androidx.media3.exoplayer.upstream.DefaultLoadErrorHandlingPolicy() {
                    @Override public long getRetryDelayMsFor(LoadErrorInfo info) { return C.TIME_UNSET; }
                });
        var source = progressive.createMediaSource(MediaItem.fromUri(uri));
        player.setMediaSource(source, ms - offset);
        player.prepare();
        player.setPlayWhenReady(autoplay);
        showControls();
    }

    private void autoHide() {
        if (host.ui.tv && controls.hasFocus() && !play.hasFocus()) return;
        hideControls();
    }

    private void hideControls() {
        if (player != null && !dragging) {
            if (host.ui.tv) play.requestFocus();
            controls.setVisibility(View.INVISIBLE);
            systemBars(true);
        }
    }

    private void showControls() {
        if(locked)return;
        controls.setVisibility(View.VISIBLE);
        systemBars(expanded);
        handler.removeCallbacks(hide);
        if (player != null && player.isPlaying()) handler.postDelayed(hide,3500);
    }

    @Override public void onRenderedFirstFrame() {
        if (firstFrameMs<0) firstFrameMs=SystemClock.elapsedRealtime()-loadStart;
    }

    @androidx.annotation.OptIn(markerClass = androidx.media3.common.util.UnstableApi.class)
    @Override public void onPlayerError(PlaybackException error) {
        if (player==null || handedOff) return;
        cancelRecovery();
        checkpoint=pendingSkip>=0 ? pendingSkip : position();
        ready=false;
        if (!dragging) seek.setEnabled(false);
        cancelSkip();
        int http=0;
        for (Throwable cause=error; cause!=null; cause=cause.getCause()) {
            if (cause instanceof androidx.media3.datasource.HttpDataSource.InvalidResponseCodeException response) {
                http=response.responseCode;
                break;
            }
        }
        boolean format = switch (error.errorCode) {
            case PlaybackException.ERROR_CODE_PARSING_CONTAINER_UNSUPPORTED,
                 PlaybackException.ERROR_CODE_DECODER_INIT_FAILED,
                 PlaybackException.ERROR_CODE_DECODING_FAILED,
                 PlaybackException.ERROR_CODE_DECODING_FORMAT_EXCEEDS_CAPABILITIES,
                 PlaybackException.ERROR_CODE_DECODING_FORMAT_UNSUPPORTED,
                 PlaybackException.ERROR_CODE_AUDIO_TRACK_INIT_FAILED -> true;
            default -> false;
        };
        boolean transientFailure = http!=0 ? http==408 || http==429 || http>=500 : switch (error.errorCode) {
            case PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_FAILED,
                 PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_TIMEOUT,
                 PlaybackException.ERROR_CODE_IO_UNSPECIFIED,
                 PlaybackException.ERROR_CODE_TIMEOUT -> true;
            default -> false;
        };
        if (http==401 || http==403) failureMessage="无权访问，请检查媒体库权限";
        else if (http==404 || http==410 || error.errorCode==PlaybackException.ERROR_CODE_IO_FILE_NOT_FOUND)
            failureMessage="未找到文件，请刷新媒体库或检查存储设备";
        else if (server==null) failureMessage="无法播放本地文件，请检查文件和格式";
        else if (transientFailure) failureMessage="连接中断，请检查 Mac 和网络后重试";
        else failureMessage="播放失败，请检查文件或切换播放模式";

        // A drag already in progress owns the next position; its release restarts playback.
        if (server==null || server.isClosed() || dragging) return;
        boolean useCompat=http==0 && format && !compat;
        if (!useCompat && (!transientFailure || retries>=RETRY_MS.length)) return;
        long delay=useCompat ? 0 : RETRY_MS[retries++];
        failureMessage=useCompat ? "正在切换兼容模式…" : "连接中断，正在重试（"+retries+"/"+RETRY_MS.length+"）";
        recovery=() -> {
            if (player==null || !host.started || host.server!=server || server.isClosed() || handedOff) return;
            if (useCompat) compat=true;
            prepare(checkpoint, player.getPlayWhenReady());
        };
        handler.postDelayed(recovery,delay);
    }

    @Override public void onIsPlayingChanged(boolean playing) {
        handler.removeCallbacks(clearRetries);
        if (playing && retries>0) handler.postDelayed(clearRetries,10000);
    }

    @Override public void onCues(androidx.media3.common.text.CueGroup cueGroup) {
        captions.setEmbeddedCues(cueGroup.cues);
    }

    @Override public void onEvents(Player p, Player.Events events) {
        if (player == null) return;
        int state = p.getPlaybackState();
        if (state == Player.STATE_READY) {
            ready = true;
            if (allowResume && resumeDeadline == 0) resumeDeadline = SystemClock.elapsedRealtime() + 3000;
            if (p.getDuration() > 0 && (!compat || film.duration <= 0)) film.duration = p.getDuration();
        }
        boolean failed = p.getPlayerError() != null;
        boolean ended = state == Player.STATE_ENDED;
        if (ended || !p.getPlayWhenReady()) save();
        if (ended && pendingSkip < 0 && autoNext && events.contains(Player.EVENT_PLAYBACK_STATE_CHANGED)) {
            var current = film;
            var next = Episodes.next(current);
            if (next != null) handler.post(()->{
                if (film==current && player!=null && player.getPlaybackState()==Player.STATE_ENDED) switchTo(next);
            });
        }
        play.setContentDescription(failed ? "重试" : ended ? "重播" : p.getPlayWhenReady() ? "暂停" : "播放");
        play.setImageResource(failed || ended ? R.drawable.ic_replay :
                p.getPlayWhenReady() ? R.drawable.ic_pause : R.drawable.ic_play);
        status.setText(failed ? failureMessage :
                state == Player.STATE_BUFFERING ? "正在加载…" : "");
        stage.setKeepScreenOn(p.isPlaying() || state == Player.STATE_BUFFERING);
        if (events.contains(Player.EVENT_IS_PLAYING_CHANGED) || failed || ended) showControls();
    }

    private final Runnable tick = new Runnable() {
        public void run() {
            if (player == null) return;
            long ms = position();
            if (allowResume && progressSession!=null && progressSession.resumeMs>=0 && ready && !dragging && pendingSkip<0) {
                allowResume=false;
                if ((resumeDeadline==0 || SystemClock.elapsedRealtime()<=resumeDeadline) && Math.abs(ms-progressSession.resumeMs)>3000)
                    seekTo(progressSession.resumeMs);
            }
            if (!takeoverShown && progressSession!=null && progressSession.superseded) {
                takeoverShown=true;
                host.toast("其他设备已接管进度，本次播放不会覆盖记录");
            }
            captions.update(ms);
            if (!dragging) {
                if (pendingSkip >= 0) ms = pendingSkip;
                seek.setEnabled(film.duration > 0 && ready);
                seek.setProgress(film.duration > 0 ? (int)(ms * 10000 / film.duration) : 0);
                updateClock(ms);
            }
            if (pendingSkip < 0 && player.isPlaying() && Math.abs(ms - lastSaved) >= 10000) save();
            handler.postDelayed(this,200);
        }
    };

    private void save() {
        long ms = position();
        if (server == null || failureMessage!=null || !ready || ms < 2000 || ms == lastSaved || handedOff) return;
        lastSaved = ms;
        server.save(film,ms,progressSession,() -> host.runOnUiThread(() -> {
            if (!warned && !host.isDestroyed() && !server.isClosed())
                host.toast("进度同步失败，请检查网络或刷新媒体库");
            warned = true;
        }));
    }

    void suspend() {
        captions.dismissPicker();
        if (player == null) return;
        suspended = true;
        dragging = false;
        multiTouch = false;
        boosted=false;
        swipeTarget=-1;
        checkpoint = pendingSkip>=0 ? pendingSkip : position();
        volume = player.getVolume();
        savedTracks = player.getTrackSelectionParameters();
        save();
        cancelSkip();
        cancelRecovery();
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
