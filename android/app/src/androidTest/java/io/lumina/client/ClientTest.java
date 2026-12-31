package io.lumina.client;

import android.os.SystemClock;
import android.widget.EditText;
import android.widget.GridView;
import androidx.test.core.app.ActivityScenario;
import androidx.test.platform.app.InstrumentationRegistry;
import okhttp3.mockwebserver.*;
import okio.Buffer;
import org.json.JSONObject;
import org.junit.Test;
import java.net.*;
import java.util.Collections;
import java.util.concurrent.*;
import static androidx.test.espresso.Espresso.onView;
import static androidx.test.espresso.action.ViewActions.*;
import static androidx.test.espresso.matcher.ViewMatchers.*;
import static androidx.test.espresso.assertion.ViewAssertions.matches;
import static org.junit.Assert.*;

public class ClientTest {
    @Test public void refreshKeepsIndexUntilInstalled() throws Exception {
        String id="AABBCCDD-0102-0304-0506-010203040506";
        String first="\"lib-v8-index-1\"", second="\"lib-v8-index-2\"";
        String info="{\"name\":\"Lumina\"}";
        String saved="{\"name\":\"Lumina\",\"saved\":{\"favorites\":[\""+id+"\"]}}";
        var film=new JSONObject().put("id",id).put("mediaKind","movie").put("title","电影")
                .put("fingerprint","v1").put("duration",120);
        String full="{\"allItems\":["+film+"],\"series\":[{\"ignored\":[1,2]}]}";
        film.put("isInProgress",true).put("playbackPosition",12.5);
        String patch="{\"progressItems\":["+film+"],\"continueWatchingIds\":[\""+id+"\"]}";
        try (var mac=new MockWebServer()) {
            var ip=lan();
            mac.start(ip,0);
            var server=new Server("http://"+ip.getHostAddress()+":"+mac.getPort());
            try {
                mac.enqueue(new MockResponse().setBody(info));
                mac.enqueue(new MockResponse().setHeader("ETag",first).setBody(full));
                server.load().run();
                var original=server.films.get(0);
                mac.enqueue(new MockResponse().setBody(info));
                mac.enqueue(new MockResponse().setResponseCode(304));
                assertNull(server.load());
                mac.enqueue(new MockResponse().setBody(saved));
                mac.enqueue(new MockResponse().setResponseCode(304));
                server.load().run();
                assertTrue(original.favorite);
                for(int i=0;i<2;i++) {
                    mac.enqueue(new MockResponse().setBody(saved));
                    mac.enqueue(new MockResponse().setHeader("ETag",second).setBody(patch));
                    var result=server.load();
                    assertFalse(result.rebuild());
                    assertEquals(0,original.position);
                    if (i==1) result.run(); // Drop the first response as if navigation cancelled it.
                }
                assertSame(original,server.resume.get(0));
                assertEquals(12500,original.position);
                mac.enqueue(new MockResponse().setBody(info));
                mac.enqueue(new MockResponse().setBody(full));
                server.load().run();
                assertNotSame(original,server.films.get(0));
                for(int i=0;i<6;i++) {
                    assertEquals("/api/info",mac.takeRequest().getPath());
                    var req=mac.takeRequest();
                    assertEquals(i==0?"/api/library":"/api/library?delta=1",req.getPath());
                    assertEquals(i==0?null:i==5?second:first,req.getHeader("If-None-Match"));
                }
            } finally { server.close(); }
        }
    }

    @Test public void failedProgressInvalidatesOutstandingRefresh() throws Exception {
        String id="AABBCCDD-0102-0304-0506-010203040506";
        String meta="{\"name\":\"Lumina\",\"saved\":{\"later\":[],\"favorites\":[]},\"scanWarnings\":{\"a\":\"a\",\"b\":\"b\"}}";
        String reordered="{\"name\":\"Lumina\",\"saved\":{\"favorites\":[],\"later\":[]},\"scanWarnings\":{\"b\":\"b\",\"a\":\"a\"}}";
        String film=new JSONObject().put("id",id).put("mediaKind","movie").put("title","节选")
                .put("fingerprint","v1").put("duration",120).toString();
        try (var mac=new MockWebServer()) {
            var ip=lan();
            mac.start(ip,0);
            var server=new Server("http://"+ip.getHostAddress()+":"+mac.getPort());
            try {
                mac.enqueue(new MockResponse().setBody(meta));
                mac.enqueue(new MockResponse().setHeader("ETag","\"lib-v8-test-1\"").setBody("{\"allItems\":["+film+"]}"));
                server.load().run();
                mac.enqueue(new MockResponse().setBody(reordered));
                mac.enqueue(new MockResponse().setResponseCode(304));
                assertNull(server.load());
                mac.enqueue(new MockResponse().setBody(meta));
                mac.enqueue(new MockResponse().setHeader("ETag","\"lib-v8-test-2\"").setBody("{\"progressItems\":["+film+"]}"));
                var stale=server.load();
                mac.enqueue(new MockResponse().setResponseCode(409));
                CountDownLatch failed=new CountDownLatch(1);
                server.save(server.films.get(0),15000,failed::countDown);
                assertTrue(failed.await(4,TimeUnit.SECONDS));
                stale.run();
                assertEquals(15000,server.films.get(0).position);
                mac.enqueue(new MockResponse().setBody(meta));
                mac.enqueue(new MockResponse().setBody("{\"allItems\":["+film+"]}"));
                server.load().run();
                for(int i=0;i<8;i++) assertNotNull(mac.takeRequest(1,TimeUnit.SECONDS));
                var fresh=mac.takeRequest(1,TimeUnit.SECONDS);
                assertEquals("/api/library",fresh.getPath());
                assertNull(fresh.getHeader("If-None-Match"));
            } finally { server.close(); }
        }
    }

    @Test public void preferredLanguagesAndProgressTicketRetry() throws Exception {
        assertEquals("zh",Captions.language("zh-Hans"));
        assertEquals("zh",Captions.language("CHI"));
        assertEquals("ja",Captions.language("jpn"));
        var item = new Server.Film(new JSONObject().put("id",java.util.UUID.randomUUID().toString())
                .put("fingerprint","fp").put("mediaKind","movie").put("duration",200));
        try(var mac=new MockWebServer()) {
            var ip=lan();
            mac.start(ip,0);
            var server=new Server("http://"+ip.getHostAddress()+":"+mac.getPort());
            try {
                server.progressSessions=true;
                mac.enqueue(new MockResponse().setResponseCode(503));
                mac.enqueue(new MockResponse().setBody("{\"ticket\":\"owner\"}"));
                mac.enqueue(new MockResponse().setBody("{\"superseded\":true}"));
                var ticket=server.beginPlayback(item);
                var done=new CountDownLatch(1);
                server.save(item,12000,ticket,()->{});
                server.afterWrites(done::countDown);
                assertTrue(done.await(5,TimeUnit.SECONDS));
                assertTrue(ticket.superseded);
                var first=new JSONObject(mac.takeRequest().getBody().readUtf8());
                var retry=new JSONObject(mac.takeRequest().getBody().readUtf8());
                assertTrue(retry.getBoolean("retry"));
                assertEquals(first.getString("request"),retry.getString("request"));
                assertEquals("owner",new JSONObject(mac.takeRequest().getBody().readUtf8()).getString("ticket"));
            } finally { server.close(); }
        }
    }

    @Test public void launcherUsesAdaptiveIcon() {
        var context=InstrumentationRegistry.getInstrumentation().getTargetContext();
        var drawable=context.getDrawable(R.mipmap.icon);
        assertTrue(drawable instanceof android.graphics.drawable.AdaptiveIconDrawable);
        if (android.os.Build.VERSION.SDK_INT>=33)
            assertNotNull(((android.graphics.drawable.AdaptiveIconDrawable)drawable).getMonochrome());
    }

    @Test public void restrictServerAddress() {
        assertEquals("http://192.168.1.2:8096",new Server("192.168.1.2").base);
        assertEquals("http://172.31.0.8:9000",new Server("http://172.31.0.8:9000/").base);
        for (String s : new String[]{"https://10.1.1.2","127.0.0.1","172.32.0.1","10.1.1.2@evil",
                "10.9.0.2:65536","192.168.2.256","10.0.0.1/path","8.8.8.8"}) {
            try { new Server(s); fail(s); } catch (IllegalArgumentException expected) {}
        }
    }

    static InetAddress lan() throws Exception {
        for (var iface : Collections.list(NetworkInterface.getNetworkInterfaces()))
            for (var addr : Collections.list(iface.getInetAddresses()))
                if (addr instanceof Inet4Address && addr.isSiteLocalAddress()) return addr;
        throw new AssertionError("Connect test device to Wi-Fi");
    }

    // The fixture has no audio. Exercise Media3's explicit audio override across
    // player recreation without relying on a particular device's decoder.
    @androidx.annotation.OptIn(markerClass = androidx.media3.common.util.UnstableApi.class)
    private static void verifyPlayerRestore(MainActivity activity) {
        try {
            var dialogField = MainActivity.class.getDeclaredField("playback");
            dialogField.setAccessible(true);
            Playback dialog = (Playback)dialogField.get(activity);
            var field = Playback.class.getDeclaredField("player");
            field.setAccessible(true);
            var before = (androidx.media3.common.Player)field.get(dialog);
            var group = new androidx.media3.common.TrackGroup(
                    new androidx.media3.common.Format.Builder().setSampleMimeType("audio/mp4a-latm").build());
            var choice = new androidx.media3.common.TrackSelectionOverride(group,0);
            before.setVolume(.35f);
            before.setTrackSelectionParameters(before.getTrackSelectionParameters().buildUpon()
                    .setOverrideForType(choice).build());
            dialog.suspend();
            dialog.restore();
            var after = (androidx.media3.common.Player)field.get(dialog);
            assertNotSame(before,after);
            assertEquals(.35f,after.getVolume(),.001f);
            assertEquals(choice,after.getTrackSelectionParameters().overrides.get(group));
        } catch (ReflectiveOperationException e) {
            throw new AssertionError(e);
        }
    }

    private static void checkTransportPosition() {
        onView(withContentDescription("播放")).check((view, error) -> {
            if (error != null) throw error;
            android.view.View stage = view.getRootView();
            int[] location = new int[2];
            view.getLocationInWindow(location);
            float center = (location[1]+view.getHeight()/2f)/stage.getHeight();
            if (Playback.isTall(stage.getWidth(),stage.getHeight())) {
                assertTrue("Portrait transport must be below the center",center > .60f && center < .86f);
            } else {
                assertTrue("Landscape transport should stay centered",center > .32f && center < .62f);
            }
        });
    }

    @Test public void browsePlayAndSync() throws Exception {
        var inst = InstrumentationRegistry.getInstrumentation();
        var prefs = inst.getTargetContext().getSharedPreferences("connection",0);
        var playbackPrefs = inst.getTargetContext().getSharedPreferences("player",0);
        var previousPlayer = playbackPrefs.getAll();
        playbackPrefs.edit().remove("speed").remove("crop").remove("subtitleLanguage").remove("audioLanguage").remove("subtitleOff").remove("externalLanguage").commit();
        String previous = prefs.getString("server",null);
        prefs.edit().remove("server").commit();
        String id = "AABBCCDD-0102-0304-0506-010203040506";
        var episodes = new StringBuilder();
        for (int n=1;n<=2;n++) {
            episodes.append(",").append(new JSONObject().put("sourceId","s3")
                    .put("id",id.substring(0,id.length()-1)+n).put("title","第"+n+"集")
                    .put("seriesName","季节").put("seriesKey","seasons").put("seasonNumber",n)
                    .put("episodeNumber",1).put("mediaKind","episode").put("fingerprint","v2").put("duration",12));
        }
        BlockingQueue<RecordedRequest> saves = new LinkedBlockingQueue<>();
        CountDownLatch subtitles = new CountDownLatch(1);
        CountDownLatch streamed = new CountDownLatch(1);
        BlockingQueue<RecordedRequest> transcodes = new LinkedBlockingQueue<>();
        try (var server = new MockWebServer(); var input = inst.getContext().getAssets().open("test.mp4")) {
            Buffer video = new Buffer();
            video.readFrom(input);
            server.setDispatcher(new Dispatcher() {
                @Override public MockResponse dispatch(RecordedRequest r) {
                    String path = r.getPath();
                    var res = new MockResponse();
                    if (path.equals("/api/info")) return res.setBody("{\"name\":\"Lumina\",\"hostName\":\"Studio\",\"castEnabled\":true}");
                    if (path.equals("/api/library")) return res.setBody("{\"sources\":[{\"id\":\"s1\",\"name\":\"客厅\"},{\"id\":\"s2\",\"name\":\"书房\"},{\"id\":\"s3\",\"name\":\"剧集库\"}]," +
                        "\"allItems\":[{\"sourceId\":\"s1\",\"id\":\"" + id +
                        "\",\"fingerprint\":\"v1\",\"title\":\"旅程\",\"duration\":12,\"mediaKind\":\"movie\"}"+episodes+"]}");
                    if (path.startsWith("/api/direct/")) {
                        if(path.contains(id)) streamed.countDown();
                        return res.setHeader("Content-Type","video/mp4").setBody(video.clone());
                    }
                    if (path.startsWith("/api/transcode/" + id + ".mp4?")) {
                        transcodes.add(r);
                        return res.setHeader("Content-Type","video/mp4").setBody(video.clone());
                    }
                    if (path.equals("/api/items/" + id + "/progress")) {
                        saves.add(r);
                        return res.setBody("{\"ok\":true}");
                    }
                    if (path.equals("/api/subtitles/" + id))
                        return res.setBody("{\"subtitles\":[{\"label\":\"简体中文\",\"index\":2,\"url\":\"https://example.invalid\"}]}");
                    if (path.equals("/api/subtitles/" + id + "/2.vtt")) {
                        subtitles.countDown();
                        return res.setBody("WEBVTT\n\n00:00:01.000 --> 00:00:10.000\n测试字幕\n");
                    }
                    if (path.equals("/api/cast")) return res.setBody("{\"sources\":[\"s1\"],\"devices\":[{\"name\":\"客厅投影\",\"id\":\"tv\"}]}");
                    return res.setResponseCode(404);
                }
            });
            var addr = lan();
            server.start(addr,0);
            String endpoint = "http://" + addr.getHostAddress() + ":" + server.getPort();
            try (var scene = ActivityScenario.launch(MainActivity.class)) {
                onView(withHint("Mac 地址")).check(matches(withText("")));
                GalleryTest.captureIfEnabled("connect");
                // Exercise scan results without capturing real camera images.
                scene.onActivity(a -> {
                    var result = new android.content.Intent().putExtra("SCAN_RESULT",endpoint);
                    a.onActivityResult(com.google.zxing.integration.android.IntentIntegrator.REQUEST_CODE,
                            android.app.Activity.RESULT_OK,result);
                });
                onView(isAssignableFrom(EditText.class)).check(matches(withText(endpoint)));
                scene.onActivity(a -> {
                    var result = new android.content.Intent().putExtra("SCAN_RESULT","http://example.org/");
                    a.onActivityResult(com.google.zxing.integration.android.IntentIntegrator.REQUEST_CODE,
                            android.app.Activity.RESULT_OK,result);
                });
                onView(isAssignableFrom(EditText.class)).check(matches(withText(endpoint)));
                onView(withText("连接媒体库")).perform(click());
                for (int i=0; i<80; i++) {
                    boolean[] loaded = {false};
                    scene.onActivity(a -> loaded[0] = a.server != null);
                    if (loaded[0]) break;
                    SystemClock.sleep(100);
                }
                boolean[] phone={false};
                scene.onActivity(a -> phone[0]=a.root.getWidth()-a.root.getPaddingLeft()-a.root.getPaddingRight()<a.ui.dp(640));
                if (phone[0]) {
                    onView(withContentDescription("收藏")).perform(click());
                    onView(withText(org.hamcrest.Matchers.containsString("加入收藏"))).check(matches(isDisplayed()));
                }
                onView(withText(phone[0]?"媒体库":"筛选")).perform(click());
                if (phone[0]) onView(withText("书房")).perform(click());
                else onView(withText(org.hamcrest.Matchers.startsWith("书房"))).inRoot(androidx.test.espresso.matcher.RootMatchers.isDialog()).perform(click());
                onView(withText((phone[0]?"Studio":"书房")+"  ·  暂无匹配的视频")).check(matches(isDisplayed()));
                if (phone[0]) onView(withContentDescription("返回媒体库")).perform(click());
                else onView(withText("筛选")).perform(click());
                if (phone[0]) {
                    onView(withContentDescription("搜索")).perform(click());
                    onView(isAssignableFrom(EditText.class)).check(matches(hasFocus())).perform(closeSoftKeyboard());
                    androidx.test.espresso.Espresso.pressBack();
                    onView(withText("全部媒体库")).perform(scrollTo(),click());
                } else onView(withText("全部媒体库")).perform(click());
                onView(withText("最近添加")).perform(click());
                onView(withText("未看优先")).perform(click());
                onView(org.hamcrest.Matchers.allOf(withText("剧集"),isDisplayed())).perform(click());
                onView(withText("季节")).check(matches(isDisplayed()));
                androidx.test.espresso.Espresso.onData(org.hamcrest.Matchers.anything())
                        .inAdapterView(isAssignableFrom(GridView.class)).atPosition(0).perform(click());
                GalleryTest.captureIfEnabled("episodes");
                onView(withText("第 2 季")).inRoot(androidx.test.espresso.matcher.RootMatchers.isDialog()).perform(click());
                onView(withText("第2集")).inRoot(androidx.test.espresso.matcher.RootMatchers.isDialog()).perform(click());
                onView(withContentDescription("播放设置")).perform(click());
                onView(withText("选集")).inRoot(androidx.test.espresso.matcher.RootMatchers.isDialog()).perform(click());
                onView(withText("第 2 季")).inRoot(androidx.test.espresso.matcher.RootMatchers.isDialog()).check(matches(isSelected()));
                onView(withText("第 1 季")).inRoot(androidx.test.espresso.matcher.RootMatchers.isDialog()).perform(click());
                onView(withText("第1集")).inRoot(androidx.test.espresso.matcher.RootMatchers.isDialog()).perform(click());
                scene.onActivity(ClientTest::verifyPlayerRestore);
                onView(withContentDescription("返回")).perform(click());
                onView(withContentDescription("投屏遥控器")).perform(click());
                SystemClock.sleep(400);
                onView(withText("选择影片投屏")).perform(click());
                onView(withHint("搜索影片或剧集")).perform(replaceText("季节"),closeSoftKeyboard());
                onView(withText("没有找到可投屏的影片")).check(matches(isDisplayed()));
                onView(withHint("搜索影片或剧集")).perform(replaceText("旅程"),closeSoftKeyboard());
                SystemClock.sleep(350);
                onView(withContentDescription("投屏：旅程")).inRoot(androidx.test.espresso.matcher.RootMatchers.isDialog()).perform(click());
                SystemClock.sleep(400);
                onView(withText("客厅投影")).inRoot(androidx.test.espresso.matcher.RootMatchers.isDialog()).check(matches(isDisplayed()));
                onView(withContentDescription("关闭")).perform(click());
                onView(org.hamcrest.Matchers.allOf(withText("电影"),isDisplayed())).perform(click());
                if (phone[0]) onView(withContentDescription("搜索")).perform(click());
                onView(isAssignableFrom(EditText.class)).perform(replaceText("missing"),closeSoftKeyboard());
                onView(withText("Studio  ·  暂无匹配的视频")).check(matches(isDisplayed()));
                onView(isAssignableFrom(EditText.class)).perform(replaceText("旅"),closeSoftKeyboard());
                androidx.test.espresso.Espresso.onData(org.hamcrest.Matchers.anything())
                        .inAdapterView(isAssignableFrom(GridView.class)).atPosition(0).perform(click());
                boolean[] wide = {false};
                scene.onActivity(a -> wide[0] = a.root.getWidth() - a.root.getPaddingLeft() - a.root.getPaddingRight() >= a.ui.dp(960));
                if (wide[0]) {
                    onView(withText("播放")).check(matches(isDisplayed()));
                    onView(withText("播放")).perform(click());
                }
                assertTrue(streamed.await(6,TimeUnit.SECONDS));
                SystemClock.sleep(5000);
                onView(isAssignableFrom(android.view.TextureView.class)).perform(click());
                SystemClock.sleep(android.view.ViewConfiguration.getDoubleTapTimeout()+150);
                onView(withContentDescription("暂停")).perform(click());
                checkTransportPosition();
                GalleryTest.captureIfEnabled("playing");
                onView(withContentDescription("播放设置")).perform(click());
                onView(withText(org.hamcrest.Matchers.startsWith("首帧耗时"))).inRoot(androidx.test.espresso.matcher.RootMatchers.isDialog()).check(matches(isDisplayed()));
                GalleryTest.captureIfEnabled("settings");
                onView(withText("锁定触摸")).inRoot(androidx.test.espresso.matcher.RootMatchers.isDialog()).perform(click());
                onView(withContentDescription("解除触摸锁定")).perform(click());
                onView(withContentDescription("全屏")).perform(click());
                SystemClock.sleep(900);
                scene.onActivity(a -> assertEquals(android.content.res.Configuration.ORIENTATION_LANDSCAPE,
                        a.getResources().getConfiguration().orientation));
                checkTransportPosition();
                onView(withContentDescription("铺满画面")).perform(click());
                SystemClock.sleep(500);
                onView(withContentDescription("适应画面")).perform(click());
                onView(withText("1×")).perform(click());
                onView(withText("0.5×")).check(matches(isDisplayed()));
                onView(withText("2×")).check(matches(isDisplayed()));
                GalleryTest.captureIfEnabled("speed");
                onView(withText("1.5×")).perform(click());
                onView(withContentDescription("退出全屏")).perform(click());
                SystemClock.sleep(900);
                onView(withContentDescription("播放")).check(matches(isDisplayed()));
                checkTransportPosition();
                var progress = saves.poll(6,TimeUnit.SECONDS);
                assertNotNull(progress);
                assertEquals(endpoint,progress.getHeader("Origin"));
                var body = new JSONObject(progress.getBody().readUtf8());
                assertEquals("v1",body.getString("fingerprint"));
                assertTrue(body.getDouble("position") >= 2);
                onView(withContentDescription("字幕")).perform(click());
                SystemClock.sleep(400);
                GalleryTest.captureIfEnabled("subtitles");
                onView(withText("简体中文")).perform(click());
                assertTrue(subtitles.await(5,TimeUnit.SECONDS));
                onView(withContentDescription("字幕")).perform(click());
                onView(withText("简体中文")).inRoot(androidx.test.espresso.matcher.RootMatchers.isDialog()).check((v,error)->{
                    if (error!=null) throw error;
                    assertTrue("Selected external track must remain marked when reopened",v.isActivated());
                });
                onView(withText(org.hamcrest.Matchers.startsWith("内嵌字幕 1"))).perform(click());
                onView(withContentDescription("字幕")).perform(click());
                onView(withText("关闭字幕")).perform(click());
                onView(withContentDescription("字幕")).perform(click());
                onView(withText(org.hamcrest.Matchers.startsWith("内嵌字幕 1"))).perform(click());
                onView(withText("原画")).perform(click());
                var stream = transcodes.poll(6,TimeUnit.SECONDS);
                assertNotNull(stream);
                assertTrue(Double.parseDouble(stream.getRequestUrl().queryParameter("ss")) >= 2);
                assertNotNull(stream.getRequestUrl().queryParameter("sid"));
                // A burst of relative skips should create a single new transcode at the final target.
                onView(withContentDescription("播放进度")).check(matches(isDisplayed()));
                for (int i=0; i<50; i++) {
                    boolean[] sent={false};
                    scene.onActivity(a -> {
                        try {
                            var field=MainActivity.class.getDeclaredField("playback");
                            field.setAccessible(true);
                            Playback dialog=(Playback)field.get(a);
                            var ready=Playback.class.getDeclaredField("ready");
                            ready.setAccessible(true);
                            if (!ready.getBoolean(dialog)) return;
                            var skip=Playback.class.getDeclaredMethod("skip",int.class);
                            skip.setAccessible(true);
                            // The fixture is 12s. Two skips always reach zero, even on slow devices.
                            skip.invoke(dialog,-10);
                            skip.invoke(dialog,-10);
                            skip.invoke(dialog,10);
                            sent[0]=true;
                        } catch (ReflectiveOperationException e) { throw new AssertionError(e); }
                    });
                    if (sent[0]) break;
                    SystemClock.sleep(100);
                }
                var jump=transcodes.poll(5,TimeUnit.SECONDS);
                assertNotNull(jump);
                assertEquals(10.0,Double.parseDouble(jump.getRequestUrl().queryParameter("ss")),0.05);
                assertNull(transcodes.poll(300,TimeUnit.MILLISECONDS));
                onView(withContentDescription("投屏")).perform(click());
                SystemClock.sleep(500);
                onView(withText("客厅投影")).check(matches(isDisplayed()));
                onView(withContentDescription("关闭")).perform(click());
                onView(withContentDescription("返回")).perform(click());
                if (phone[0]) onView(withContentDescription("首页")).perform(click());
                onView(org.hamcrest.Matchers.allOf(withText("继续观看"),isDisplayed())).perform(click());
                onView(withText("Studio  ·  1 部视频")).check(matches(isDisplayed()));
            }
        } finally {
            prefs.edit().putString("server",previous).commit();
            var restore = playbackPrefs.edit().remove("speed").remove("crop").remove("subtitleLanguage").remove("audioLanguage").remove("subtitleOff").remove("externalLanguage");
            if (previousPlayer.containsKey("speed")) restore.putFloat("speed",(Float)previousPlayer.get("speed"));
            if (previousPlayer.containsKey("crop")) restore.putBoolean("crop",(Boolean)previousPlayer.get("crop"));
            if (previousPlayer.containsKey("subtitleLanguage")) restore.putString("subtitleLanguage",(String)previousPlayer.get("subtitleLanguage"));
            if (previousPlayer.containsKey("audioLanguage")) restore.putString("audioLanguage",(String)previousPlayer.get("audioLanguage"));
            if(previousPlayer.containsKey("subtitleOff")) restore.putBoolean("subtitleOff",(Boolean)previousPlayer.get("subtitleOff"));
            if(previousPlayer.containsKey("externalLanguage")) restore.putString("externalLanguage",(String)previousPlayer.get("externalLanguage"));
            restore.commit();
        }
    }

    static androidx.test.espresso.ViewAction clickOnFirst() {
        return new androidx.test.espresso.ViewAction() {
            public org.hamcrest.Matcher<android.view.View> getConstraints() { return isDisplayed(); }
            public String getDescription() { return "select first video"; }
            public void perform(androidx.test.espresso.UiController controller, android.view.View view) {
                GridView grid = (GridView)view;
                assertTrue(grid.getNumColumns() >= 2);
                assertEquals(1,grid.getCount());
                grid.performItemClick(grid.getChildAt(0),0,0);
            }
        };
    }
}
