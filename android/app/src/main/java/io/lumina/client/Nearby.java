package io.lumina.client;

import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.os.Build;
import android.widget.LinearLayout;
import android.view.View;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.util.ArrayDeque;
import java.util.LinkedHashMap;
import java.util.function.Consumer;

/** Discover only while the connection page is visible. Older Android versions
 * allow only one pending resolution per NsdManager. */
@SuppressWarnings("deprecation")
final class Nearby implements NsdManager.DiscoveryListener {
    private static final class Queued {
        final NsdServiceInfo service;
        final int token;
        Queued(NsdServiceInfo service, int token) { this.service = service; this.token = token; }
    }
    private static final class Entry {
        final int token;
        View row;
        Entry(int token) { this.token = token; }
    }

    private final MainActivity host;
    private final LinearLayout list;
    private final NsdManager manager;
    private final Consumer<String> choose;
    private final ArrayDeque<Queued> queue = new ArrayDeque<>();
    private final LinkedHashMap<String,Entry> devices = new LinkedHashMap<>();
    private boolean stopped, resolving;
    private int seq;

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
            queue.removeIf(q -> q.service.getServiceName().equals(name));
            Entry entry = devices.remove(name);
            if (entry != null && entry.row != null) {
                list.removeView(entry.row);
                if (list.getChildCount() == 1) list.removeAllViews();
            }
        });
    }

    public void onServiceFound(NsdServiceInfo service) {
        host.runOnUiThread(() -> {
            if (stopped || devices.containsKey(service.getServiceName())) return;
            int token = ++seq;
            devices.put(service.getServiceName(), new Entry(token));
            queue.add(new Queued(service, token));
            resolveNext();
        });
    }

    private static Inet4Address pickSiteLocalIPv4(NsdServiceInfo info) {
        if (info == null) return null;
        if (Build.VERSION.SDK_INT >= 34) {
            for (InetAddress addr : info.getHostAddresses()) {
                if (addr instanceof Inet4Address ip && ip.isSiteLocalAddress()) return ip;
            }
        }
        InetAddress hostAddr = info.getHost();
        return (hostAddr instanceof Inet4Address ip && ip.isSiteLocalAddress()) ? ip : null;
    }

    private void resolveNext() {
        if (stopped || resolving || queue.isEmpty()) return;
        resolving = true;
        var current = queue.remove();
        String name = current.service.getServiceName();
        int token = current.token;
        NsdManager.ResolveListener listener = new NsdManager.ResolveListener() {
            public void onResolveFailed(NsdServiceInfo info,int code) { finish(null); }
            public void onServiceResolved(NsdServiceInfo info) { finish(info); }
            private void finish(NsdServiceInfo info) {
                host.runOnUiThread(() -> {
                    if (stopped) return;
                    resolving = false;
                    Entry entry = devices.get(name);
                    if (entry != null && entry.token == token) {
                        if (entry.row != null) {
                            list.removeView(entry.row);
                            entry.row = null;
                        }
                        Inet4Address ip = pickSiteLocalIPv4(info);
                        if (ip != null && info.getPort() >= 1024 && info.getPort() <= 65535) {
                            String address = ip.getHostAddress()+":"+info.getPort();
                            var button = host.ui.row(io.lumina.client.R.drawable.ic_wifi,name,address,false,()->choose.accept(address));
                            entry.row = button;
                            if (list.getChildCount() == 0)
                                list.addView(host.ui.label("附近的 Mac",15,Ui.ACCENT),Ui.FULL,host.ui.dp(46));
                            var rowParams=new LinearLayout.LayoutParams(Ui.FULL,Ui.WRAP);
                            rowParams.bottomMargin=host.ui.dp(10);
                            button.setBackground(host.ui.box(Ui.PANEL,14));
                            list.addView(button,rowParams);
                        } else {
                            devices.remove(name);
                        }
                    }
                    resolveNext();
                });
            }
        };
        try { manager.resolveService(current.service,listener); }
        catch (RuntimeException e) { listener.onResolveFailed(current.service,0); }
    }
}
