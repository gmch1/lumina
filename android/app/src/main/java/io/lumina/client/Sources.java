package io.lumina.client;

import android.app.AlertDialog;
import android.text.InputType;
import android.view.WindowManager;
import android.widget.*;
import org.json.JSONObject;
import java.util.*;

final class Sources {
    private final MainActivity host;
    private final Server server;
    private final Ui ui;
    private static final String[] KINDS = {"smb","nfs","webdav","ftp","ftps"};
    private static final String[] TYPES = {"mixed","movies","shows","homeMedia"};

    Sources(MainActivity host) {
        this.host = host;
        server = host.server;
        ui = host.ui;
    }

    void show() {
        List<JSONObject> sources = new ArrayList<>();
        List<String> names = new ArrayList<>();
        for (int i = 0; i < server.sources.length(); i++) {
            var source = server.sources.optJSONObject(i);
            if (source == null || !source.optString("id").matches("[0-9a-fA-F-]{36}")) continue;
            sources.add(source);
            names.add(source.optString("name") + " · " + source.optString("kind"));
        }
        host.present(new AlertDialog.Builder(host).setTitle("媒体库管理")
                .setItems(names.toArray(new String[0]),(d,i) -> actions(sources.get(i)))
                .setNeutralButton("添加网络库",(d,i) -> edit(new JSONObject()))
                .setPositiveButton("全部扫描",(d,i) -> send("scan",new JSONObject()))
                .setNegativeButton("关闭",null).create());
    }

    private void actions(JSONObject source) {
        String name = source.optString("name");
        String path = "sources/" + source.optString("id") + "/";
        var options = new ArrayList<>(Arrays.asList("重新扫描","更新媒体信息","重命名"));
        if (Arrays.asList(KINDS).contains(source.optString("kindRaw"))) options.add("编辑连接");
        options.add("移除媒体库");
        host.present(new AlertDialog.Builder(host).setTitle(name)
                .setItems(options.toArray(new String[0]),(d,i) -> {
                    switch (options.get(i)) {
                        case "重新扫描" -> send(path+"scan",new JSONObject());
                        case "更新媒体信息" -> send(path+"scrape",new JSONObject());
                        case "编辑连接" -> edit(source);
                        case "重命名" -> {
                            EditText input = ui.input("名称");
                            input.setText(name);
                            host.present(new AlertDialog.Builder(host).setTitle("重命名").setView(input)
                                    .setPositiveButton("保存",(v,n) -> send(path+"rename",
                                            new JSONObject(Collections.singletonMap("name",text(input)))))
                                    .setNegativeButton("取消",null).create());
                        }
                        case "移除媒体库" -> host.present(new AlertDialog.Builder(host)
                                .setMessage("从 Mac 移除「" + name + "」的索引和观看记录？原文件将保留。")
                                .setPositiveButton("移除",(v,n) -> send(path+"delete",new JSONObject()))
                                .setNegativeButton("取消",null).create());
                    }
                }).create());
    }

    private Spinner choose(LinearLayout form, String[] titles, int selected) {
        Spinner picker = new Spinner(host);
        picker.setAdapter(new ArrayAdapter<>(host,android.R.layout.simple_spinner_dropdown_item,titles));
        picker.setSelection(Math.max(selected,0));
        form.addView(picker,Ui.FULL,ui.dp(52));
        return picker;
    }

    private EditText field(LinearLayout form, String hint, String value) {
        var input = ui.input(hint);
        input.setText(value);
        var params = new LinearLayout.LayoutParams(Ui.FULL, Ui.WRAP);
        params.topMargin = ui.dp(8);
        form.addView(input, params);
        return input;
    }

    private static String text(EditText field) { return field.getText().toString().trim(); }

    private void edit(JSONObject src) {
        boolean edit = src.has("id");
        ScrollView container = new ScrollView(host);
        LinearLayout form = ui.stack(true);
        container.addView(form);
        int pad = ui.dp(14);
        form.setPadding(pad,pad,pad,pad);
        var warning = ui.label("密码将通过明文 HTTP 发给 Mac。请只在可信网络使用。更改地址可能清除旧索引与进度。",14,Ui.DIM);
        warning.setMaxLines(5);
        form.addView(warning);
        var kind = choose(form,new String[]{"SMB","NFS","WebDAV","FTP","FTPS"},
                Arrays.asList(KINDS).indexOf(src.optString("kindRaw")));
        kind.setEnabled(!edit);
        var type = choose(form,new String[]{"混合影视","电影","剧集","家庭媒体"},
                Arrays.asList(TYPES).indexOf(src.optString("contentType")));
        var name = field(form,"名称（可选）",src.optString("name"));
        var address = field(form,"主机或 IP",src.optString("host"));
        int existingPort = src.optInt("port", 0);
        var port = field(form,"端口（留空使用默认值）",existingPort > 0 ? String.valueOf(existingPort) : "");
        port.setInputType(InputType.TYPE_CLASS_NUMBER);
        var share = field(form,"SMB 共享名 / NFS 导出路径",src.optString("share"));
        var path = field(form,"子路径",src.optString("subpath"));
        var user = field(form,"用户名",src.optString("username"));
        var password = field(form,edit ? "密码（留空保留原密码）" : "密码","");
        password.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD);
        password.setSaveEnabled(false);
        var tls = new CheckBox(host);
        tls.setText(R.string.webdav_https);
        tls.setChecked(src.optBoolean("useTLS",true));
        form.addView(tls);
        var insecureTls = new CheckBox(host);
        insecureTls.setText(R.string.skip_tls_verification);
        insecureTls.setChecked(src.optBoolean("allowInsecureTLS",false));
        form.addView(insecureTls);
        var dialog = new AlertDialog.Builder(host).setTitle(edit ? "编辑连接" : "添加网络库")
                .setView(container).setNegativeButton("取消",null).setPositiveButton("保存",null).create();
        dialog.getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        if (!host.present(dialog)) return;
        dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(v -> {
            String proto = KINDS[kind.getSelectedItemPosition()];
            if (text(address).isEmpty() || ((proto.equals("smb") || proto.equals("nfs")) && text(share).isEmpty())) {
                host.toast("请填写主机和协议所需的共享或导出路径");
                return;
            }
            Map<String,Object> values = new HashMap<>();
            values.put("kind",proto);
            values.put("contentType",TYPES[type.getSelectedItemPosition()]);
            values.put("name",text(name));
            values.put("host",text(address));
            if (!text(port).isEmpty()) {
                if (!text(port).matches("[0-9]{1,5}") || Integer.parseInt(text(port)) < 1 ||
                        Integer.parseInt(text(port)) > 65535) { host.toast("端口范围为 1–65535"); return; }
                values.put("port",text(port));
            }
            values.put("shareOrExport",text(share));
            values.put("subpath",text(path));
            values.put("username",text(user));
            values.put("password",password.getText().toString());
            values.put("useTLS",proto.equals("ftps") || (proto.equals("webdav") && tls.isChecked()));
            values.put("allowInsecureTLS",insecureTls.isChecked());
            password.setText("");
            dialog.dismiss();
            send(edit ? "sources/"+src.optString("id")+"/update" : "sources",new JSONObject(values));
        });
    }

    private void send(String path, JSONObject payload) {
        if (host.server != server) return;
        var waiting = new AlertDialog.Builder(host).setMessage("正在请求 Mac…")
                .setNegativeButton("隐藏",null).create();
        if (!host.present(waiting)) return;
        host.transfers.execute(() -> {
            try {
                server.request(path,payload);
                host.runOnUiThread(() -> {
                    if (host.server != server || host.isDestroyed()) return;
                    waiting.dismiss();
                    if (path.endsWith("scan") || path.endsWith("scrape")) host.toast("已提交任务，完成后请刷新");
                    else { host.toast("已更新媒体库"); host.refresh(); }
                });
            } catch (Exception error) {
                host.runOnUiThread(() -> {
                    if (host.server != server || host.isDestroyed()) return;
                    waiting.dismiss();
                    host.toast(error instanceof Server.Failure ? error.getMessage() : "连接失败，请刷新后检查结果");
                });
            }
        });
    }
}
