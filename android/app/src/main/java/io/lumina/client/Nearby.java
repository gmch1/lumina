package io.lumina.client;

import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.widget.LinearLayout;
import android.widget.TextView;
import java.util.ArrayDeque;
import java.util.LinkedHashMap;
import java.net.Inet4Address;
import java.util.function.Consumer;

/** Discover only while the connection page is visible. Older Android versions
 * allow only one pending resolution per NsdManager. */
@SuppressWarnings("deprecation")
final class Nearby implements NsdManager.DiscoveryListener {
    private final MainActivity host;
    private final LinearLayout list;
    private final NsdManager manager;
    private final Consumer<String> choose;
    private final ArrayDeque<NsdServiceInfo> queue = new ArrayDeque<>();
    private final LinkedHashMap<String,TextView> devices = new LinkedHashMap<>();
    private boolean stopped, resolving;

    Nearby(MainActivity host, LinearLayout list, Consumer<String> choose) {
        this.host = host;
        this.list = list;
        this.choose = choose;
        manager = host.getSystemService(NsdManager.class);
    }

    void start() {
        list.removeAllViews();
        try { manager.discoverServices("_lumina._tcp.", NsdManager.PROTOCOL_DNS_SD, this); }
        catch (RuntimeException unavailable) { stopped = true; }
    }

    void stop() {
        if (stopped) return;
        stopped = true;
        queue.clear();
        try { manager.stopServiceDiscovery(this); } catch (RuntimeException ignored) {}
    }

    public void onDiscoveryStarted(String type) {}
    public void onDiscoveryStopped(String type) {}
    public void onStopDiscoveryFailed(String type, int code) {}
    public void onStartDiscoveryFailed(String type, int code) { host.runOnUiThread(this::stop); }

    public void onServiceLost(NsdServiceInfo service) {
        host.runOnUiThread(() -> {
            if (stopped) return;
            String name = service.getServiceName();
            queue.removeIf(s -> s.getServiceName().equals(name));
            TextView row = devices.remove(name);
            if (row != null) {
                list.removeView(row);
                if (list.getChildCount() == 1) list.removeAllViews();
            }
        });
    }

    public void onServiceFound(NsdServiceInfo service) {
        host.runOnUiThread(() -> {
            if (stopped || devices.containsKey(service.getServiceName())) return;
            devices.put(service.getServiceName(),null);
            queue.add(service);
            resolveNext();
        });
    }

    private void resolveNext() {
        if (stopped || resolving || queue.isEmpty()) return;
        resolving = true;
        var current = queue.remove();
        String name = current.getServiceName();
        NsdManager.ResolveListener listener = new NsdManager.ResolveListener() {
            public void onResolveFailed(NsdServiceInfo info,int code) { finish(null); }
            public void onServiceResolved(NsdServiceInfo info) { finish(info); }
            private void finish(NsdServiceInfo info) {
                host.runOnUiThread(() -> {
                    if (stopped) return;
                    resolving = false;
                    if (devices.containsKey(name)) {
                        devices.remove(name);
                        if (info != null && info.getHost() instanceof Inet4Address ip && ip.isSiteLocalAddress()
                                && info.getPort() >= 1024 && info.getPort() <= 65535) {
                            String address = ip.getHostAddress()+":"+info.getPort();
                            var button = host.ui.button(name+"  ·  "+address,false,()->choose.accept(address));
                            devices.put(name,button);
                            if (list.getChildCount() == 0)
                                list.addView(host.ui.label("附近的 Mac",15,Ui.ACCENT),Ui.FULL,host.ui.dp(46));
                            list.addView(button, Ui.FULL, Ui.WRAP);
                        }
                    }
                    resolveNext();
                });
            }
        };
        try { manager.resolveService(current,listener); }
        catch (RuntimeException e) { listener.onResolveFailed(current,0); }
    }
}
