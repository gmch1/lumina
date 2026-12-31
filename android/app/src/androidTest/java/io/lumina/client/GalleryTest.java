package io.lumina.client;

import android.graphics.*;
import android.os.SystemClock;
import android.view.View;
import android.widget.*;
import androidx.test.core.app.ActivityScenario;
import androidx.test.platform.app.InstrumentationRegistry;
import java.io.*;
import java.util.*;
import okhttp3.mockwebserver.*;
import okio.Buffer;
import org.json.*;
import org.junit.Test;
import static androidx.test.espresso.Espresso.*;
import static androidx.test.espresso.action.ViewActions.*;
import static androidx.test.espresso.matcher.ViewMatchers.*;
import static androidx.test.espresso.assertion.ViewAssertions.matches;
import static androidx.test.espresso.matcher.RootMatchers.isDialog;
import static org.junit.Assert.*;

/** Deterministic, non-private library. Device captures are opt-in in the debug app's cache. */
public class GalleryTest {
    private final android.app.Instrumentation inst = InstrumentationRegistry.getInstrumentation();
    private final File gallery = new File(inst.getTargetContext().getCacheDir(),"lumina-gallery");
    private final String library = UUID.randomUUID().toString();
    private final String other = UUID.randomUUID().toString();
    private final Map<String,Buffer> thumbs = new HashMap<>();

    static void captureIfEnabled(String name) throws Exception {
        new GalleryTest().capture(name);
    }

    private void capture(String name) throws Exception {
        if (!gallery.isDirectory() || android.os.Build.VERSION.SDK_INT<29) return;
        SystemClock.sleep(550);
        inst.waitForIdleSync();
        var nearby=new ArrayList<View>();
        inst.runOnMainSync(()->{
            var window=android.view.inspector.WindowInspector.getGlobalWindowViews().stream()
                    .filter(View::hasWindowFocus).findFirst().orElseThrow(AssertionError::new);
            assertEquals(inst.getTargetContext().getPackageName(),window.getContext().getPackageName());
            assertEquals(0,((android.view.WindowManager.LayoutParams)window.getLayoutParams()).flags
                    & android.view.WindowManager.LayoutParams.FLAG_SECURE);
            if ("connect".equals(name)) window.findViewsWithText(nearby,"附近的 Mac",View.FIND_VIEWS_WITH_TEXT);
        });
        if (!nearby.isEmpty()) return;
        var shot=inst.getUiAutomation().takeScreenshot();
        assertNotNull(shot);
        try(var out=new FileOutputStream(new File(gallery,name+".png"))) {
            assertTrue(shot.compress(Bitmap.CompressFormat.PNG,100,out));
        } finally {shot.recycle();}
    }

    private static Buffer cover(int i) throws Exception {
        int[][] colors={{0xff17304b,0xfffdad6e},{0xff164248,0xffaff5e2},{0xff502749,0xffff8764},
                {0xff101935,0xff6880cf},{0xffcb6335,0xffffdd8e},{0xff12475c,0xff70c8ed},{0xff271f26,0xffd4bb8a}};
        int[] pair=colors[i%colors.length];
        var bitmap=Bitmap.createBitmap(720,405,Bitmap.Config.ARGB_8888);
        var canvas=new Canvas(bitmap);
        var paint=new Paint(Paint.ANTI_ALIAS_FLAG);
        paint.setShader(new LinearGradient(0,0,50,310,pair[0],pair[1],Shader.TileMode.CLAMP));
        canvas.drawPaint(paint);
        paint.setShader(null);
        paint.setColor(0xfffff1c0);
        canvas.drawCircle(i%2==0?516:185,100+i%4*21,55+i%3*18,paint);
        var rng=new Random(i);
        for(int j=0;j<4;j++) {
            paint.setColor(pair[0]);paint.setAlpha(100+j*44);
            Path ridge=new Path();ridge.moveTo(0,405);
            for(int x=0;x<=720;x+=60) ridge.lineTo(x,145+j*51+rng.nextInt(80));
            ridge.lineTo(720,405);
            canvas.drawPath(ridge,paint);
        }
        var out=new ByteArrayOutputStream();
        bitmap.compress(Bitmap.CompressFormat.JPEG,88,out);
        bitmap.recycle();
        return new Buffer().write(out.toByteArray());
    }

    private String fixture() throws Exception {
        var sources=new JSONArray().put(new JSONObject().put("name","家庭影院").put("kind","SMB")
                .put("kindRaw","smb").put("itemCount",9).put("contentTypeLabel","电影").put("id",library))
                .put(new JSONObject().put("name","旅行日记").put("itemCount",3).put("contentTypeLabel","家庭媒体")
                .put("kind","WebDAV").put("kindRaw","webdav").put("id",other));
        var movies=new JSONArray();
        String[] names={"长夜与星辰","潮汐之间","黄昏旅店","星际漫游指南","越过山丘","夏天的风","无人区的来信","追光者","时间回廊","落日飞车","群岛","航海日志"};
        for(int i=0;i<names.length;i++) {
            String id=UUID.randomUUID().toString();
            thumbs.put("/api/thumb/"+id,cover(i));
            movies.put(new JSONObject().put("title",names[i]).put("sourceName",i%4==1?"旅行日记":"家庭影院")
                    .put("sourceId",i%4==1?other:library).put("id",id).put("fingerprint","v1").put("mediaKind","movie")
                    .put("duration",6730-i*173).put("resolutionBadge",i%3==0?"1080p":"4K")
                    .put("videoCodec",i%3==0?"H.264":"HEVC").put("hasThumbnail",true).put("thumbUrl","/api/thumb/"+id+"?v="+id)
                    .put("isWatched",i==3).put("isInProgress",i==0 || i==2).put("playbackPosition",i==0?2350:1230));
        }
        return new JSONObject().put("sources",sources).put("allItems",movies).toString();
    }

    private static void awaitDialogText(String label) {
        long deadline=SystemClock.uptimeMillis()+5000;
        do {
            boolean[] visible={false};
            onView(isRoot()).inRoot(isDialog()).check((root,error)->{
                if (error!=null) throw error;
                var hits=new ArrayList<View>();
                root.findViewsWithText(hits,label,View.FIND_VIEWS_WITH_TEXT);
                visible[0]=hits.stream().anyMatch(v->withText(label).matches(v) && isDisplayed().matches(v));
            });
            if(visible[0]) return;
            SystemClock.sleep(60);
        } while (SystemClock.uptimeMillis()<deadline);
        onView(withText(label)).inRoot(isDialog()).check(matches(isDisplayed()));
    }

    static void checkLastRow() {
        onView(isAssignableFrom(ListView.class)).inRoot(isDialog()).check((v,error)->{
            if (error!=null) throw error;
            var list=(ListView)v;
            assertTrue(list.getCount()>0);
            list.setSelection(list.getCount()-1);
        });
        onView(isAssignableFrom(ListView.class)).inRoot(isDialog()).check((v,error)->{
            if (error!=null) throw error;
            var list=(ListView)v;
            assertEquals(list.getCount()-1,list.getLastVisiblePosition());
            View last=list.getChildAt(list.getChildCount()-1);
            assertTrue("Last row must fit within the visible sheet",isDisplayingAtLeast(98).matches(last));
        });
    }

    @Test public void browseScreens() throws Exception {
        var prefs=inst.getTargetContext().getSharedPreferences("connection",0);
        String previous=prefs.getString("server",null);
        String data=fixture();
        var onlyOne=new JSONObject(data);
        onlyOne.put("allItems",new JSONArray().put(onlyOne.getJSONArray("allItems").getJSONObject(0)));
        var shrink=new java.util.concurrent.atomic.AtomicBoolean();
        try(var mac=new MockWebServer()){
            mac.setDispatcher(new Dispatcher(){
                @Override public MockResponse dispatch(RecordedRequest req) {
                    String path=req.getRequestUrl().encodedPath();
                    var res=new MockResponse();
                    if (thumbs.containsKey(path)) return res.setHeader("Content-Type","image/jpeg").setBody(thumbs.get(path).clone());
                    if (path.equals("/api/info"))return res.setBody("{\"name\":\"Lumina\",\"hostName\":\"书房 Mac\",\"castEnabled\":true,\"webPrivateEnabled\":true}");
                    if (path.equals("/api/library")) return res.setBody(shrink.get()?onlyOne.toString():data);
                    if (path.equals("/api/cast"))return res.setBody("{\"devices\":[{\"id\":\"a\",\"name\":\"客厅投影仪\"},{\"id\":\"b\",\"name\":\"书房电视\"}],\"recentDevice\":\"a\"}");
                    return res.setResponseCode(404);
                }
            });
            var ip=ClientTest.lan();
            mac.start(ip,0);
            prefs.edit().putString("server","http://"+ip.getHostAddress()+":"+mac.getPort()).commit();
            try(var scene=ActivityScenario.launch(MainActivity.class)){
                boolean[] ready={false}, phone={false};
                for (int i=0;i<100 && !ready[0];i++) {
                    scene.onActivity(a->{
                        ready[0]=a.server!=null && a.root.hasWindowFocus() && a.root.isLaidOut();
                        phone[0]=a.root.getWidth()-a.root.getPaddingLeft()-a.root.getPaddingRight()<a.ui.dp(640);
                    });
                    SystemClock.sleep(70);
                }
                assertTrue(ready[0]);
                onView(withText("潮汐之间")).check(matches(isDisplayed()));
                capture("home");
                onView(withText("最近添加")).perform(click());
                onView(withText("名称")).inRoot(isDialog()).check(matches(isDisplayed()));
                capture("order");
                androidx.test.espresso.Espresso.pressBack();
                onView(withContentDescription("更多")).perform(click());
                onView(withText("媒体库管理")).inRoot(isDialog()).check(matches(isDisplayed()));
                capture("more");
                onView(withText("媒体库管理")).inRoot(isDialog()).perform(click());
                capture("sources");
                androidx.test.espresso.Espresso.pressBack();
                if (!phone[0]) {
                    onView(withText("媒体库")).perform(click());
                    onView(org.hamcrest.Matchers.allOf(withText("家庭影院"),isDisplayed())).check(matches(isDisplayed()));
                    capture("library");
                } else {
                    onView(withContentDescription("媒体库")).perform(click());
                    capture("library");
                    onView(withContentDescription("首页")).perform(click());
                    onView(withText("潮汐之间")).perform(longClick());
                    capture("film");
                    onView(withText("影片详情")).inRoot(isDialog()).perform(click());
                    capture("details");
                    onView(withText("投屏")).inRoot(isDialog()).perform(click());
                    awaitDialogText("客厅投影仪");
                    capture("cast");
                    androidx.test.espresso.Espresso.pressBack();
                    onView(withContentDescription("收藏")).perform(click());
                    capture("empty");
                    onView(withContentDescription("投屏遥控器")).perform(click());
                    awaitDialogText("选择影片投屏");
                    capture("remote");
                    onView(withText("选择影片投屏")).inRoot(isDialog()).perform(click());
                    capture("picker");
                    checkLastRow();
                    onView(withHint("搜索影片或剧集")).inRoot(isDialog()).perform(click());
                    inst.getUiAutomation().waitForIdle(500,4000);
                    checkLastRow();
                    androidx.test.espresso.Espresso.closeSoftKeyboard();
                    androidx.test.espresso.Espresso.pressBack();
                    onView(withContentDescription("首页")).perform(click());
                    boolean[] hero={false};
                    scene.onActivity(a->hero[0]=a.root.getHeight()>=a.ui.dp(660));
                    if (hero[0]) {
                        onView(withText("上次播放")).check(matches(isDisplayed()));
                        onView(isAssignableFrom(androidx.coordinatorlayout.widget.CoordinatorLayout.class)).perform(swipeUp());
                        onView(withText("上次播放")).check(matches(org.hamcrest.Matchers.not(isDisplayed())));
                        onView(withText("最近添加")).check(matches(isDisplayed()));
                        capture("browsing");
                        shrink.set(true);
                        onView(withContentDescription("刷新")).perform(click());
                        boolean[] refreshed={false};
                        for(int i=0;i<60 && !refreshed[0];i++){
                            scene.onActivity(a->refreshed[0]=a.server.films.size()==1 && !a.root.isLayoutRequested());
                            SystemClock.sleep(50);
                        }
                        assertTrue(refreshed[0]);
                        onView(withText("书房 Mac  ·  1 部视频")).check(matches(isDisplayed()));
                        onView(withText("上次播放")).check(matches(isDisplayed()));
                    }
                }
            }
        } finally {
            prefs.edit().putString("server",previous).commit();
        }
    }
}
