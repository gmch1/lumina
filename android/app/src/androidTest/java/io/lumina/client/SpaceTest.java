package io.lumina.client;

import android.graphics.Bitmap;
import android.os.SystemClock;
import android.view.WindowManager;
import android.widget.*;
import androidx.test.core.app.ActivityScenario;
import androidx.test.platform.app.InstrumentationRegistry;
import okhttp3.mockwebserver.*;
import okio.Buffer;
import static androidx.test.espresso.matcher.RootMatchers.isDialog;
import org.junit.*;
import java.io.*;
import java.util.*;
import java.util.concurrent.*;
import java.util.concurrent.atomic.AtomicBoolean;
import static androidx.test.espresso.Espresso.onView;
import static androidx.test.espresso.action.ViewActions.*;
import static androidx.test.espresso.matcher.ViewMatchers.*;
import static androidx.test.espresso.assertion.ViewAssertions.matches;
import static androidx.test.espresso.assertion.ViewAssertions.doesNotExist;
import static org.junit.Assert.*;

public class SpaceTest {
    private final android.app.Instrumentation inst = InstrumentationRegistry.getInstrumentation();
    private final android.content.SharedPreferences prefs =
            inst.getTargetContext().getSharedPreferences("connection",0);
    private final String previous = prefs.getString("server",null);
    private final MockWebServer mac = new MockWebServer();
    private final String id = "12345678-0000-0000-0000-000000000012";
    private final CountDownLatch revoked = new CountDownLatch(1), scanned = new CountDownLatch(1);
    private final AtomicBoolean leaked = new AtomicBoolean();
    private volatile boolean slow, disconnect;
    private final BlockingQueue<Integer> streamErrors=new LinkedBlockingQueue<>();
    private final BlockingQueue<String> covers=new LinkedBlockingQueue<>();
    private final CountDownLatch allowFirstCover=new CountDownLatch(1);
    private final BlockingQueue<String> streams=new LinkedBlockingQueue<>();
    private final CountDownLatch requested = new CountDownLatch(1);
    private final CountDownLatch writing = new CountDownLatch(1), unblock = new CountDownLatch(1);
    private final CountDownLatch casting = new CountDownLatch(1);
    private final Buffer video = new Buffer();
    private ActivityScenario<MainActivity> scene;
    private boolean wide;

    @Before public void start() throws Exception {
        try (var input = inst.getContext().getAssets().open("test.mp4")) { video.readFrom(input); }
        Buffer photo = new Buffer();
        Bitmap.createBitmap(40,20,Bitmap.Config.ARGB_8888).compress(Bitmap.CompressFormat.JPEG,90,photo.outputStream());
        mac.setDispatcher(new Dispatcher() {
            @Override public MockResponse dispatch(RecordedRequest r) {
                var res = new MockResponse();
                String path = r.getPath();
                String token = r.getHeader("X-Lumina-Private-Token");
                if (path.contains("secret-test") || (token != null && !path.startsWith("/api/private/"))) leaked.set(true);
                if (path.equals("/api/sources/"+id+"/update"))
                    return res.setResponseCode(409).setBody("{\"error\":\"测试库名无效\"}");
                if (path.equals("/api/info"))
                    return res.setBody("{\"name\":\"Lumina\",\"hostName\":\"Mac\",\"webPrivateEnabled\":true,\"castEnabled\":true}");
                if (path.equals("/api/library"))
                    return res.setBody("{\"sources\":[{\"id\":\""+id+"\",\"name\":\"家庭\",\"kind\":\"SMB\",\"kindRaw\":\"smb\"}],"+
                        "\"allItems\":[{\"id\":\""+id+"\",\"sourceId\":\""+id+"\",\"title\":\"普通影片\",\"fingerprint\":\"a\",\"mediaKind\":\"movie\",\"fileSize\":"+video.size()+"}]}");
                if (path.equals("/api/sources/"+id+"/scan") && "POST".equals(r.getMethod())) {
                    scanned.countDown();
                    return res.setBody("{\"ok\":true}");
                }
                if (path.equals("/api/sources") && "POST".equals(r.getMethod()))
                    return res.setResponseCode(400).setBody("{\"error\":\"测试共享不可用\"}");
                if (path.startsWith("/api/thumb/")) {
                    covers.add(path);
                    if (path.endsWith(id)) {
                        try { allowFirstCover.await(4,TimeUnit.SECONDS); }
                        catch (InterruptedException e) { Thread.currentThread().interrupt(); }
                    }
                    return res.setBody(photo.clone());
                }
                if (path.startsWith("/api/transcode/")) streams.add("transcode");
                if (path.equals("/api/direct/"+id+".mp4")) {
                    streams.add("direct");
                    var error=streamErrors.poll();
                    if (error!=null) return res.setResponseCode(error);
                    requested.countDown();
                    res.setBody(video.clone());
                    if (slow) res.throttleBody(32,100,TimeUnit.MILLISECONDS);
                    if (disconnect) res.setSocketPolicy(SocketPolicy.DISCONNECT_DURING_RESPONSE_BODY);
                    return res;
                }
                if (path.endsWith("/progress") || path.equals("/api/cast")) {
                    if (path.equals("/api/cast")) {
                        if (!r.getBody().readUtf8().contains("\"action\":\"cast\""))
                            return res.setBody("{\"devices\":[{\"id\":\"tv\",\"name\":\"测试投影\"}]}");
                        casting.countDown();
                    } else {
                        writing.countDown();
                    }
                    try { unblock.await(10,TimeUnit.SECONDS); }
                    catch (InterruptedException e) { Thread.currentThread().interrupt(); }
                    return res.setBody("{\"ok\":true,\"active\":\"tv\"}");
                }
                if (path.equals("/api/private/status")) return res.setBody("{\"configured\":true,\"unlocked\":true}");
                if (path.equals("/api/private/unlock") && r.getBody().readUtf8().contains("1234"))
                    return res.setBody("{\"token\":\"secret-test\"}");
                if (!"secret-test".equals(token)) return res.setResponseCode(401);
                if (path.equals("/api/private/library"))
                    return res.setBody("{\"allItems\":[{\"id\":\""+id+"\",\"title\":\"私密相片\",\"fingerprint\":\"b\",\"mediaKind\":\"photo\"}]}");
                if (path.equals("/api/private/photo/"+id)) return res.setBody(photo.clone());
                if (path.equals("/api/private/lock")) {
                    revoked.countDown();
                    return res.setBody("{\"ok\":true}");
                }
                return res.setResponseCode(404);
            }
        });
        var ip = ClientTest.lan();
        mac.start(ip,0);
        prefs.edit().putString("server","http://" + ip.getHostAddress() + ":" + mac.getPort()).commit();
        scene = ActivityScenario.launch(MainActivity.class);
        awaitSpace(false);
    }

    @After public void finish() throws Exception {
        unblock.countDown();
        allowFirstCover.countDown();
        if (scene != null) scene.close();
        prefs.edit().putString("server",previous).commit();
        mac.shutdown();
        assertFalse(leaked.get());
    }

    private void awaitSpace(boolean privateSpace) {
        for (int i=0;i<80;i++) {
            boolean[] ready = {false};
            scene.onActivity(a -> {
                ready[0] = a.server != null && a.server.privateSpace == privateSpace
                        && a.root.hasWindowFocus() && a.root.isLaidOut() && !a.root.isLayoutRequested();
                wide = a.root.getWidth() - a.root.getPaddingLeft() - a.root.getPaddingRight() >= a.ui.dp(960);
                if (ready[0] && privateSpace) {
                    assertFalse(a.server.canCast);
                    assertTrue((a.getWindow().getAttributes().flags & WindowManager.LayoutParams.FLAG_SECURE) != 0);
                }
            });
            if (ready[0]) return;
            SystemClock.sleep(100);
        }
        fail("Space switch timeout");
    }

    @Test public void sharedCoverSurvivesRebindAndVersionChange() throws Exception {
        String next=UUID.randomUUID().toString();
        var obj=new org.json.JSONObject().put("id",id).put("mediaKind","movie")
                .put("fingerprint","v1").put("hasThumbnail",true);
        var first=new Server.Film(obj.put("thumbUrl","/api/thumb/"+id+"?v="+id));
        var second=new Server.Film(obj.put("thumbUrl","/api/thumb/"+id+"?v="+next));
        ImageView[] views=new ImageView[2];
        scene.onActivity(a -> {
            for(int i=0;i<2;i++){
                views[i]=a.ui.image();
                a.server.cover(first,views[i]);
                a.root.addView(views[i],60,60);
            }
        });
        assertEquals("/api/thumb/"+id+"?v="+id,covers.poll(3,TimeUnit.SECONDS));
        scene.onActivity(a -> a.server.cover(second,views[0]));
        assertEquals("/api/thumb/"+id+"?v="+next,covers.poll(3,TimeUnit.SECONDS));
        awaitCover(views[0]);
        allowFirstCover.countDown();
        awaitCover(views[1]);
        scene.onActivity(a -> {
            var old=((android.graphics.drawable.BitmapDrawable)views[1].getDrawable()).getBitmap();
            var latest=((android.graphics.drawable.BitmapDrawable)views[0].getDrawable()).getBitmap();
            assertNotSame(old,latest);
            a.server.cover(second,views[1]);
            assertSame(latest,((android.graphics.drawable.BitmapDrawable)views[1].getDrawable()).getBitmap());
            a.server.covers.trim();
            a.server.cover(second,views[1]);
            assertSame(latest,((android.graphics.drawable.BitmapDrawable)views[1].getDrawable()).getBitmap());
        });
        assertNull(covers.poll(300,TimeUnit.MILLISECONDS));
    }

    private void awaitCover(ImageView view) {
        for(int i=0;i<60;i++) {
            boolean[] ready={false};
            scene.onActivity(a->ready[0]=view.getDrawable() instanceof android.graphics.drawable.BitmapDrawable);
            if(ready[0]) return;
            SystemClock.sleep(50);
        }
        fail("Cover not displayed");
    }

    @Test public void obsoleteCoverCannotRefillCache() throws Exception {
        var film=new Server.Film(new org.json.JSONObject().put("id",id).put("mediaKind","movie")
                .put("fingerprint","v1").put("hasThumbnail",true).put("thumbUrl","/api/thumb/"+id+"?v="+id));
        ImageView[] views=new ImageView[2];
        scene.onActivity(a -> {
            views[0]=a.ui.image();
            a.server.cover(film,views[0]);
            a.root.addView(views[0],60,60);
        });
        assertNotNull(covers.poll(3,TimeUnit.SECONDS));
        scene.onActivity(a -> a.server.covers.retain(Collections.emptyMap()));
        allowFirstCover.countDown();
        SystemClock.sleep(200);
        scene.onActivity(a -> {
            assertFalse(views[0].getDrawable() instanceof android.graphics.drawable.BitmapDrawable);
            views[1]=a.ui.image();
            a.server.cover(film,views[1]);
            a.root.addView(views[1],60,60);
        });
        assertNotNull(covers.poll(3,TimeUnit.SECONDS));
        awaitCover(views[1]);
    }

    @Test public void transientStreamErrorRetriesOriginal() throws Exception {
        streamErrors.add(503);
        scene.onActivity(a -> a.play(a.server.films.get(0)));
        assertEquals("direct",streams.poll(4,TimeUnit.SECONDS));
        assertEquals("direct",streams.poll(4,TimeUnit.SECONDS));
        assertTrue(requested.await(3,TimeUnit.SECONDS));
        onView(withText("原画")).check(matches(isDisplayed()));
    }

    @Test public void manualSeekSupersedesScheduledRecovery() throws Exception {
        streamErrors.add(503);
        Playback[] active = new Playback[1];
        scene.onActivity(a -> {
            var film=a.server.films.get(0);
            film.duration=12000;
            active[0]=new Playback(a,film,0);
            assertTrue(a.present(active[0]));
        });
        assertEquals("direct",streams.poll(4,TimeUnit.SECONDS));
        var pending=Playback.class.getDeclaredField("recovery");
        pending.setAccessible(true);
        var seek=Playback.class.getDeclaredMethod("seekTo",long.class);
        seek.setAccessible(true);
        var checkpoint=Playback.class.getDeclaredField("checkpoint");
        checkpoint.setAccessible(true);
        var loadStart=Playback.class.getDeclaredField("loadStart");
        loadStart.setAccessible(true);
        long[] manualStart={0};
        boolean[] jumped={false};
        for(int i=0;i<80 && !jumped[0];i++){
            scene.onActivity(a -> {
                try {
                    if (pending.get(active[0])==null) return;
                    seek.invoke(active[0],4000L);
                    assertNull(pending.get(active[0]));
                    assertEquals(4000L,checkpoint.getLong(active[0]));
                    manualStart[0]=loadStart.getLong(active[0]);
                    jumped[0]=true;
                } catch (ReflectiveOperationException e) { throw new AssertionError(e); }
            });
            SystemClock.sleep(25);
        }
        assertTrue(jumped[0]);
        assertEquals("direct",streams.poll(3,TimeUnit.SECONDS));
        // Media3 can issue multiple Range reads for one non-zero seek. Ensure
        // the old timer did not prepare another source after its 700 ms deadline.
        SystemClock.sleep(1100);
        assertFalse(streams.contains("transcode"));
        scene.onActivity(a -> {
            try {
                assertNull(pending.get(active[0]));
                assertEquals(manualStart[0],loadStart.getLong(active[0]));
                assertEquals(4000L,checkpoint.getLong(active[0]));
            } catch (ReflectiveOperationException e) { throw new AssertionError(e); }
            active[0].dismiss();
        });
    }

    @Test public void missingFileDoesNotRetryOrTranscode() throws Exception {
        streamErrors.add(404);
        scene.onActivity(a -> a.play(a.server.films.get(0)));
        assertEquals("direct",streams.poll(4,TimeUnit.SECONDS));
        assertNull(streams.poll(1300,TimeUnit.MILLISECONDS));
        onView(withText(org.hamcrest.Matchers.startsWith("未找到文件"))).check(matches(isDisplayed()));
    }

    @Test public void closeCancelsScheduledStreamRetry() throws Exception {
        streamErrors.add(503);
        scene.onActivity(a -> a.play(a.server.films.get(0)));
        assertEquals("direct",streams.poll(4,TimeUnit.SECONDS));
        SystemClock.sleep(150);
        androidx.test.espresso.Espresso.pressBack();
        assertNull(streams.poll(1200,TimeUnit.MILLISECONDS));
    }

    @Test public void televisionRemotePlaysAndPauses() throws Exception {
        var layout=inst.getTargetContext().getSharedPreferences("layout",0);
        var previous=layout.getAll().get("tv");
        try {
            scene.onActivity(a->a.setRequestedOrientation(android.content.pm.ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE));
            for (int i=0;i<40;i++) {
                if (inst.getTargetContext().getResources().getConfiguration().orientation==
                        android.content.res.Configuration.ORIENTATION_LANDSCAPE) break;
                SystemClock.sleep(100);
            }
            SystemClock.sleep(500);
            boolean[] alreadyTv = {false}, canToggle = {false};
            scene.onActivity(a->{
                alreadyTv[0] = a.ui.tv;
                int contentDp = Math.round((a.root.getWidth() - a.root.getPaddingLeft() - a.root.getPaddingRight())
                        / a.getResources().getDisplayMetrics().density);
                canToggle[0] = alreadyTv[0] || contentDp >= 640;
            });
            org.junit.Assume.assumeTrue("TV layout requires >=640dp landscape or TV device", canToggle[0]);
            if (!alreadyTv[0]) {
                onView(withContentDescription("更多")).perform(click());
                onView(withText("切换到电视布局")).perform(click());
            }
            scene.onActivity(a->assertTrue(a.ui.tv));
            // Switch out of touch mode and send real remote keys to the focused grid.
            inst.setInTouchMode(false);
            onView(isAssignableFrom(GridView.class)).perform(new androidx.test.espresso.ViewAction() {
                public org.hamcrest.Matcher<android.view.View> getConstraints(){return isDisplayed();}
                public String getDescription(){return "focus the first TV poster";}
                public void perform(androidx.test.espresso.UiController c,android.view.View view){
                    assertTrue(view.requestFocus());
                    ((GridView)view).setSelection(0);
                }
            });
            inst.sendKeyDownUpSync(android.view.KeyEvent.KEYCODE_DPAD_CENTER);
            assertTrue(requested.await(4,TimeUnit.SECONDS));
            SystemClock.sleep(800);
            inst.sendKeyDownUpSync(android.view.KeyEvent.KEYCODE_DPAD_CENTER);
            onView(withContentDescription("播放")).check(matches(isDisplayed()));
            inst.sendKeyDownUpSync(android.view.KeyEvent.KEYCODE_DPAD_UP);
            onView(withContentDescription("播放设置")).check(matches(hasFocus()));
            inst.sendKeyDownUpSync(android.view.KeyEvent.KEYCODE_DPAD_CENTER);
            SystemClock.sleep(350);
            onView(withText("字幕字号")).inRoot(isDialog()).check(matches(isDisplayed()));
            onView(withText("选择音轨")).inRoot(isDialog()).check((v,error)->{
                if (error!=null) throw error;
                var focused=v.getRootView().findFocus();
                assertNotNull(focused);
                assertTrue(focused==v || isDescendantOfA(org.hamcrest.Matchers.sameInstance(focused)).matches(v));
            });
            androidx.test.espresso.Espresso.pressBack();
            inst.sendKeyDownUpSync(android.view.KeyEvent.KEYCODE_DPAD_DOWN);
            inst.sendKeyDownUpSync(android.view.KeyEvent.KEYCODE_DPAD_CENTER);
            onView(withContentDescription("暂停")).check(matches(isDisplayed()));
            androidx.test.espresso.Espresso.pressBack();
            androidx.test.espresso.Espresso.pressBack();
            onView(isAssignableFrom(GridView.class)).check(matches(hasFocus()));
        } finally {
            unblock.countDown();
            if(previous==null)layout.edit().remove("tv").commit();
            else layout.edit().putBoolean("tv",(Boolean)previous).commit();
            inst.setInTouchMode(true);
            scene.onActivity(a->a.setRequestedOrientation(android.content.pm.ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED));
        }
    }

    @Test public void browseSingleSourceAndReturn() {
        onView(withText("媒体库")).perform(click());
        onView(withText("家庭")).perform(click());
        boolean[] phone={false};
        scene.onActivity(a -> phone[0]=a.root.getWidth()-a.root.getPaddingLeft()-a.root.getPaddingRight()<a.ui.dp(640));
        onView(withText((phone[0]?"Mac":"家庭")+"  ·  1 部视频")).check(matches(isDisplayed()));
        if (phone[0]) onView(withContentDescription("返回媒体库")).check(matches(isDisplayed()));
        androidx.test.espresso.Espresso.pressBack();
        onView(withText("我的媒体库")).check(matches(isDisplayed()));
    }

    private void openMore() throws Exception {
        // MIUI can still be animating the previous Activity after the new
        // window gains focus. Wait for the launch transition before tapping.
        inst.getUiAutomation().waitForIdle(900,4000);
        onView(withContentDescription("更多")).perform(click());
    }

    @Test public void episodeListCanRevealLastEntry() throws Exception {
        var films=new ArrayList<Server.Film>();
        for(int i=1;i<=40;i++) {
            var film=new Server.Film(new org.json.JSONObject().put("id",UUID.randomUUID().toString())
                    .put("title","第"+i+"集").put("fingerprint","v1").put("mediaKind","episode").put("seasonNumber",1));
            film.episodes=films;
            films.add(film);
        }
        scene.onActivity(a->Episodes.show(a,films.get(0),f->{}));
        GalleryTest.checkLastRow();
        onView(withText("第40集")).inRoot(isDialog()).check(matches(isDisplayed()));
    }

    @Test public void editorDismissalClearsSecret() throws Exception {
        openMore();
        onView(withText("媒体库管理")).inRoot(isDialog()).perform(click());
        onView(withText("添加网络库")).inRoot(isDialog()).perform(click());
        EditText[] edit={null};
        onView(withHint("主机或 IP")).inRoot(isDialog()).check((v,error)->{
            if(error!=null) throw error;
            assertTrue((((EditText)v).getImeOptions() & android.view.inputmethod.EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING)!=0);
        });
        onView(withHint("密码")).inRoot(isDialog()).check((v,error)->{
            if(error!=null) throw error;
            edit[0]=(EditText)v;
            edit[0].setText("fixture");
        });
        scene.onActivity(MainActivity::dismissOverlays);
        inst.waitForIdleSync();
        scene.onActivity(a->assertEquals(0,edit[0].length()));
    }

    @Test public void sheetBackgroundIncludesNavigationPadding() throws Exception {
        boolean[] phone={false};
        scene.onActivity(a->phone[0]=!a.ui.tv && a.root.getWidth()<a.ui.dp(640));
        org.junit.Assume.assumeTrue(phone[0]);
        openMore();
        onView(withId(com.google.android.material.R.id.design_bottom_sheet)).inRoot(isDialog()).check((v,error)->{
            if(error!=null) throw error;
            // Draw just the container background, including the navigation inset.
            Bitmap sample=Bitmap.createBitmap(1,1,Bitmap.Config.ARGB_8888);
            var canvas=new android.graphics.Canvas(sample);
            canvas.translate(-v.getWidth()/2f,1-v.getHeight());
            assertNotNull(v.getBackground());
            v.getBackground().draw(canvas);
            assertEquals(255,android.graphics.Color.alpha(sample.getPixel(0,0)));
            sample.recycle();
        });
    }

    @Test public void floatingSheetShrinksAfterRotation() throws Exception {
        try {
            scene.onActivity(a->a.setRequestedOrientation(android.content.pm.ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE));
            inst.getUiAutomation().waitForIdle(900,5000);
            int[] margin={0};
            scene.onActivity(a->{
                margin[0]=a.ui.dp(40);
                org.junit.Assume.assumeTrue(a.root.getWidth()-a.root.getPaddingLeft()-a.root.getPaddingRight()>=a.ui.dp(640));
                Sheet.choose(a,"选择",Arrays.asList("第一项","第二项"),0,i->{});
            });
            onView(withText("第一项")).inRoot(isDialog()).check(matches(isDisplayed()));
            scene.onActivity(a->a.setRequestedOrientation(android.content.pm.ActivityInfo.SCREEN_ORIENTATION_PORTRAIT));
            inst.getUiAutomation().waitForIdle(900,5000);
            onView(withText("第一项")).inRoot(isDialog()).check((v,error)->{
                if(error!=null) throw error;
                int width=v.getRootView().getWidth();
                assertTrue(width>0 && width<=v.getResources().getDisplayMetrics().widthPixels-margin[0]);
            });
        } finally {
            scene.onActivity(a->a.setRequestedOrientation(android.content.pm.ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED));
        }
    }

    @Test public void landscapeFormRevealsValidationError() throws Exception {
        openMore();
        onView(withText("媒体库管理")).inRoot(isDialog()).perform(click());
        onView(withText("添加网络库")).inRoot(isDialog()).perform(click());
        try {
            scene.onActivity(a->a.setRequestedOrientation(android.content.pm.ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE));
            inst.getUiAutomation().waitForIdle(800,5000);
            onView(withText("保存")).inRoot(isDialog()).perform(click());
            onView(withText("请输入主机名或 IP")).inRoot(isDialog()).check(matches(isDisplayed()));
        } finally {
            scene.onActivity(a->a.setRequestedOrientation(android.content.pm.ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED));
        }
    }

    @Test public void newSourceUsesCertificateVerification() throws Exception {
        openMore();
        onView(withText("媒体库管理")).inRoot(isDialog()).perform(click());
        onView(withText("添加网络库")).inRoot(isDialog()).perform(click());
        assertProtectedSheet("连接协议");
        onView(withText("WebDAV")).inRoot(isDialog()).perform(click());
        onView(withText(R.string.skip_tls_verification)).inRoot(isDialog()).check(matches(isNotChecked()));
        onView(withText("NFS")).inRoot(isDialog()).perform(click());
        onView(withText(R.string.skip_tls_verification)).inRoot(isDialog()).check(matches(withEffectiveVisibility(Visibility.GONE)));
        onView(withHint("用户名")).inRoot(isDialog()).check(matches(withEffectiveVisibility(Visibility.GONE)));
        onView(withText("SMB")).inRoot(isDialog()).perform(click());
        onView(withText("保存")).inRoot(isDialog()).perform(click());
        onView(withText("请输入主机名或 IP")).inRoot(isDialog()).check(matches(isDisplayed()));
        onView(withHint("主机或 IP")).inRoot(isDialog()).perform(replaceText("nas.local"),closeSoftKeyboard());
        onView(withHint("SMB 共享名称")).inRoot(isDialog()).perform(replaceText("Films"),closeSoftKeyboard());
        onView(withText("保存")).inRoot(isDialog()).perform(click());
        inst.getUiAutomation().waitForIdle(400,4000);
        onView(withText("测试共享不可用")).inRoot(isDialog()).check(matches(isDisplayed()));
        onView(withHint("主机或 IP")).inRoot(isDialog()).check(matches(withText("nas.local")));
        onView(withHint("SMB 共享名称")).inRoot(isDialog()).check(matches(withText("Films")));
        assertProtectedSheet("连接协议");
        onView(withText("取消")).inRoot(isDialog()).perform(click());
    }

    @Test public void lockWaitsForBriefFinalProgress() throws Exception {
        var normal = new Server(prefs.getString("server",""));
        var session = normal.unlock("1234");
        try {
            var item = new Server.Film(new org.json.JSONObject().put("id",id)
                    .put("mediaKind","movie").put("fingerprint","a"));
            session.save(item,5000,()->{});
            session.close();
            assertTrue(writing.await(2,TimeUnit.SECONDS));
            assertFalse(revoked.await(200,TimeUnit.MILLISECONDS));
            unblock.countDown();
            assertTrue(revoked.await(1,TimeUnit.SECONDS));
        } finally {
            unblock.countDown();
            session.close();
            normal.close();
        }
    }

    @Test public void lockDoesNotQueueBehindAnotherSession() throws Exception {
        checkLockDeadline(false);
    }

    @Test public void stalledFinalProgressCannotBlockLock() throws Exception {
        checkLockDeadline(true);
    }

    private void checkLockDeadline(boolean stallPrivate) throws Exception {
        var normal = new Server(prefs.getString("server",""));
        var session = normal.unlock("1234");
        try {
            var item = new Server.Film(new org.json.JSONObject().put("id",id)
                    .put("mediaKind","movie").put("fingerprint","a"));
            (stallPrivate ? session : normal).save(item,5000,()->{});
            assertTrue(writing.await(4,TimeUnit.SECONDS));
            session.close();
            assertTrue(revoked.await(stallPrivate ? 4 : 1,TimeUnit.SECONDS));
        } finally {
            unblock.countDown();
            session.close();
            normal.close();
        }
    }

    @Test public void castSuccessAfterDismissStillHandsOff() throws Exception {
        CountDownLatch handedOff = new CountDownLatch(1);
        scene.onActivity(a -> new Cast(a,a.server.films.get(0),0,handedOff::countDown).show());
        SystemClock.sleep(500);
        onView(withText("测试投影")).inRoot(isDialog()).perform(click());
        assertTrue(casting.await(4,TimeUnit.SECONDS));
        onView(withText("测试投影")).inRoot(isDialog()).check(matches(org.hamcrest.Matchers.not(isEnabled())));
        onView(withContentDescription("关闭")).inRoot(isDialog()).perform(click());
        unblock.countDown();
        assertTrue(handedOff.await(3,TimeUnit.SECONDS));
    }

    @Test public void pruneOnlyOldUnindexedFiles() throws Exception {
        var folder = java.nio.file.Files.createTempDirectory(inst.getTargetContext().getCacheDir().toPath(),"prune").toFile();
        try {
            var old = new File(folder,"stale.video");
            var partial = new File(folder,"stale.part");
            var complete = new File(folder,"complete.video");
            var index = new File(folder,"complete.json");
            var recent = new File(folder,"recent.video");
            long now = System.currentTimeMillis();
            for (File f : new File[]{old,partial,complete,index,recent}) {
                assertTrue(f.createNewFile());
                if (f != recent) assertTrue(f.setLastModified(now-120000));
            }
            Offline.prune(folder,now);
            assertTrue(complete.exists() && index.exists() && recent.exists());
            assertFalse(old.exists() || partial.exists());
        } finally {
            for (File file : folder.listFiles()) file.delete();
            folder.delete();
        }
    }

    private static void assertProtectedSheet(String title) {
        onView(withText(title)).inRoot(isDialog()).check((v,error)->{
            if (error!=null) throw error;
            var params=(WindowManager.LayoutParams)v.getRootView().getLayoutParams();
            assertTrue((params.flags & WindowManager.LayoutParams.FLAG_SECURE)!=0);
        });
    }

    @Test public void playbackFeedbackStaysWithThePlayer() throws Exception {
        scene.onActivity(a->a.play(a.server.films.get(0)));
        assertTrue(requested.await(6,TimeUnit.SECONDS));
        onView(withContentDescription("播放设置")).perform(click());
        onView(withText("字幕时间调整")).inRoot(isDialog()).perform(click());
        onView(withText("请先选择 Mac 提供的外挂字幕")).inRoot(isDialog()).check(matches(isDisplayed()));
        onView(withContentDescription("返回")).perform(click());
        onView(withText("请先选择 Mac 提供的外挂字幕")).check(doesNotExist());
    }

    @Test public void failedCredentialEditRequiresNewPasswordOnRetry() throws Exception {
        openMore();
        onView(withText("媒体库管理")).inRoot(isDialog()).perform(click());
        onView(withText("家庭 · SMB")).inRoot(isDialog()).perform(click());
        onView(withText("编辑连接")).inRoot(isDialog()).perform(click());
        onView(withHint("主机或 IP")).perform(replaceText("changed.invalid"),closeSoftKeyboard());
        onView(withHint("SMB 共享名称")).perform(replaceText("Mock"),closeSoftKeyboard());
        onView(withHint("密码")).perform(replaceText("fixture"),closeSoftKeyboard());
        onView(withText("保存")).perform(click());
        inst.getUiAutomation().waitForIdle(400,4000);
        onView(withText("测试库名无效")).check(matches(isDisplayed()));
        onView(withText("保存")).perform(click());
        onView(withHint("请重新输入密码")).check(matches(hasFocus()));
        onView(withText("取消")).perform(click());
    }

    @Test public void lockImmediatelyRemovesPrivateNotice() throws Exception {
        openMore();
        onView(withText("隐私空间")).inRoot(isDialog()).perform(click());
        assertProtectedSheet("解锁隐私空间");
        onView(withHint("4 位数字密码")).perform(replaceText("1234"),closeSoftKeyboard());
        onView(withText("解锁")).perform(click());
        awaitSpace(true);
        scene.onActivity(a->a.toast("私密消息测试"));
        onView(withText("私密消息测试")).check(matches(isDisplayed()));
        onView(withText("锁定")).perform(click());
        awaitSpace(false);
        onView(withText("私密消息测试")).check(doesNotExist());
    }

    @Test public void unlockPhotoAndBackgroundLock() throws Exception {
        openMore();
        onView(withText("隐私空间")).inRoot(isDialog()).perform(click());
        assertProtectedSheet("解锁隐私空间");
        onView(withHint("4 位数字密码")).perform(replaceText("1234"),closeSoftKeyboard());
        onView(withText("解锁")).perform(click());
        awaitSpace(true);
        onView(withText("收藏")).check(doesNotExist());
        onView(withText("媒体库")).perform(click());
        onView(withText("稍后观看")).check(doesNotExist());
        androidx.test.espresso.Espresso.pressBack();
        onView(isAssignableFrom(GridView.class)).perform(ClientTest.clickOnFirst());
        if (wide) onView(withText("查看照片")).perform(click());
        SystemClock.sleep(700);
        onView(withText("私密相片")).inRoot(isDialog()).check(matches(isDisplayed()));
        onView(withContentDescription("下一张")).inRoot(isDialog()).check(doesNotExist());
        scene.moveToState(androidx.lifecycle.Lifecycle.State.CREATED);
        assertTrue(revoked.await(6,TimeUnit.SECONDS));
        scene.moveToState(androidx.lifecycle.Lifecycle.State.RESUMED);
        awaitSpace(false);
        onView(withText("Mac  ·  1 部视频")).check(matches(isDisplayed()));
    }

    private void download() {
        if (!wide) {
            androidx.test.espresso.Espresso.onData(org.hamcrest.Matchers.anything())
                    .inAdapterView(isAssignableFrom(GridView.class)).atPosition(0).perform(longClick());
            onView(withText("下载原画")).inRoot(isDialog()).perform(click());
        } else onView(withText("下载原画")).perform(click());
    }

    @Test public void interruptedDownloadsAreNotPublished() throws Exception {
        var folder = new File(inst.getTargetContext().getNoBackupFilesDir(),"videos");
        Set<File> old = new HashSet<>();
        if (folder.isDirectory()) Collections.addAll(old,folder.listFiles());
        slow = true;
        download();
        onView(withText("正在下载")).inRoot(isDialog()).check(matches(isDisplayed()));
        assertTrue(requested.await(5,TimeUnit.SECONDS));
        onView(withText("取消")).inRoot(isDialog()).perform(click());
        SystemClock.sleep(700);
        slow = false;
        disconnect = true;
        download();
        SystemClock.sleep(1000);
        if (folder.isDirectory()) for (File f : folder.listFiles()) assertTrue(old.contains(f));
    }

    @Test public void scanAndOffline() throws Exception {
        onView(withContentDescription("更多")).perform(click());
        onView(withText("媒体库管理")).perform(click());
        onView(withText("家庭 · SMB")).perform(click());
        onView(withText("重新扫描")).perform(click());
        assertTrue(scanned.await(6,TimeUnit.SECONDS));
        var folder = new File(inst.getTargetContext().getNoBackupFilesDir(),"videos");
        Set<File> old = new HashSet<>();
        if (folder.isDirectory()) Collections.addAll(old,folder.listFiles());
        try {
            download();
            SystemClock.sleep(800);
            File[] files = folder.listFiles(f -> !old.contains(f) && f.getName().endsWith(".video"));
            assertNotNull(files);
            assertEquals(1,files.length);
            assertEquals(video.size(),files[0].length());
            onView(withContentDescription("更多")).perform(click());
            onView(withText("离线视频")).perform(click());
            SystemClock.sleep(350);
            onView(withText("普通影片  ·  0 MB")).inRoot(isDialog()).perform(click());
            onView(withText("离线播放")).perform(click());
            SystemClock.sleep(1650);
            onView(withText(org.hamcrest.Matchers.anyOf(org.hamcrest.Matchers.startsWith("0:00:01 /"),org.hamcrest.Matchers.startsWith("0:00:02 /")))).check(matches(isDisplayed()));
            onView(withContentDescription("返回")).perform(click());
        } finally {
            if (folder.isDirectory()) for (File f : folder.listFiles()) if (!old.contains(f)) f.delete();
        }
    }

}
