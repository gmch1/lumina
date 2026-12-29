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
                if (path.equals("/api/info"))
                    return res.setBody("{\"name\":\"Lumina\",\"hostName\":\"Mac\",\"webPrivateEnabled\":true,\"castEnabled\":true}");
                if (path.equals("/api/library"))
                    return res.setBody("{\"sources\":[{\"id\":\""+id+"\",\"name\":\"家庭\",\"kind\":\"SMB\",\"kindRaw\":\"smb\"}],"+
                        "\"allItems\":[{\"id\":\""+id+"\",\"sourceId\":\""+id+"\",\"title\":\"普通影片\",\"fingerprint\":\"a\",\"mediaKind\":\"movie\",\"fileSize\":"+video.size()+"}]}");
                if (path.equals("/api/sources/"+id+"/scan") && "POST".equals(r.getMethod())) {
                    scanned.countDown();
                    return res.setBody("{\"ok\":true}");
                }
                if (path.equals("/api/direct/"+id+".mp4")) {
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
        if (scene != null) scene.close();
        prefs.edit().putString("server",previous).commit();
        mac.shutdown();
        assertFalse(leaked.get());
    }

    private void awaitSpace(boolean privateSpace) {
        for (int i=0;i<80;i++) {
            boolean[] ready = {false};
            scene.onActivity(a -> {
                ready[0] = a.server != null && a.server.privateSpace == privateSpace;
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

    @Test public void browseSingleSourceAndReturn() {
        onView(withText("媒体库")).perform(click());
        onView(withText("家庭")).perform(click());
        onView(withText("家庭   /   1 部视频")).check(matches(isDisplayed()));
        androidx.test.espresso.Espresso.pressBack();
        onView(withText("我的媒体库")).check(matches(isDisplayed()));
    }

    @Test public void newSourceUsesCertificateVerification() {
        onView(withContentDescription("更多")).perform(click());
        onView(withText("媒体库管理")).perform(click());
        onView(withText("添加网络库")).perform(click());
        onView(withText(R.string.skip_tls_verification)).inRoot(isDialog()).check(matches(isNotChecked()));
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
        onView(withText("关闭")).inRoot(isDialog()).perform(click());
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

    @Test public void unlockPhotoAndBackgroundLock() throws Exception {
        onView(withContentDescription("更多")).perform(click());
        onView(withText("隐私空间")).perform(click());
        SystemClock.sleep(500);
        onView(withHint("4 位数字密码")).perform(replaceText("1234"),closeSoftKeyboard());
        onView(withText("解锁")).perform(click());
        awaitSpace(true);
        onView(withText("收藏")).check(androidx.test.espresso.assertion.ViewAssertions.doesNotExist());
        onView(withText("媒体库")).perform(click());
        onView(withText("稍后观看")).check(androidx.test.espresso.assertion.ViewAssertions.doesNotExist());
        androidx.test.espresso.Espresso.pressBack();
        onView(isAssignableFrom(GridView.class)).perform(ClientTest.clickOnFirst());
        if (wide) onView(withText("查看照片")).perform(click());
        SystemClock.sleep(700);
        onView(withText("  1 / 1   私密相片")).check(matches(isDisplayed()));
        scene.moveToState(androidx.lifecycle.Lifecycle.State.CREATED);
        assertTrue(revoked.await(6,TimeUnit.SECONDS));
        scene.moveToState(androidx.lifecycle.Lifecycle.State.RESUMED);
        awaitSpace(false);
        onView(withText("Mac   /   1 部视频")).check(matches(isDisplayed()));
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
