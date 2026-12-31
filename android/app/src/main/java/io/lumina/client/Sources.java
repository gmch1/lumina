package io.lumina.client;

import android.content.res.ColorStateList;
import android.view.View;
import com.google.android.material.chip.Chip;
import com.google.android.material.chip.ChipGroup;
import com.google.android.material.textfield.TextInputLayout;
import static io.lumina.client.Ui.*;
import android.text.InputType;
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
        var sheet=new Sheet(host,"媒体库管理");
        int count=0;
        for (int i=0;i<server.sources.length();i++) {
            var src=server.sources.optJSONObject(i);
            if (src==null || !src.optString("id").matches("[0-9a-fA-F-]{36}")) continue;
            count++;
            var kind=src.optString("kind");
            String caption=src.optString("contentTypeLabel","媒体库")+"  ·  "+src.optInt("itemCount")+" 项";
            sheet.action("local".equals(src.optString("kindRaw"))?R.drawable.ic_hard_drive:R.drawable.ic_server,
                    src.optString("name")+(kind.isEmpty()?"":" · "+kind),caption,()->actions(src));
        }
        if(count==0) sheet.note("还没有媒体库。可以连接网络存储，或在 Mac 上添加本地文件夹。");
        if(count>0) sheet.button("全部扫描",false,()->{
            sheet.dialog.dismiss();
            send("scan",new JSONObject());
        });
        sheet.button("添加网络库",true,()->{
            sheet.dialog.dismiss();
            edit(new JSONObject());
        }).setIconResource(R.drawable.ic_plus);
        sheet.show();
    }

    private void actions(JSONObject source) {
        String name = source.optString("name");
        String path = "sources/" + source.optString("id") + "/";
        var sheet=new Sheet(host,name);
        sheet.action(R.drawable.ic_scan_line,"重新扫描","查找新增和已下载完成的影片",()->send(path+"scan",new JSONObject()));
        sheet.action(R.drawable.ic_refresh_cw,"更新媒体信息","重试未解析的影片和缺失的封面",()->send(path+"scrape",new JSONObject()));
        sheet.divider();
        sheet.action(R.drawable.ic_pencil,"重命名",null,()->rename(path,name));
        if (Arrays.asList(KINDS).contains(source.optString("kindRaw")))
            sheet.action(R.drawable.ic_settings_2,"编辑连接",null,()->edit(source));
        sheet.danger(R.drawable.ic_trash_2,"移除媒体库",()->Sheet.confirm(host,"移除媒体库",
                "将从 Mac 移除「"+name+"」的索引和观看记录，原文件会保留。","移除",()->send(path+"delete",new JSONObject())));
        sheet.show();
    }

    private void rename(String path,String name) {
        var sheet=new Sheet(host,"重命名");
        var field=ui.field("媒体库名称",name);
        sheet.add(field,4);
        form(sheet,path+"rename",()->{
            String value=text(field);
            if(value.isEmpty()){ invalid(field,"请输入名称");return null; }
            return new JSONObject(Collections.singletonMap("name",value));
        });
    }

    private ChipGroup choose(Sheet sheet,String title,String[] labels,int selected,boolean enabled) {
        var group=new ChipGroup(host);
        group.setSingleSelection(true);
        group.setSelectionRequired(true);
        group.setChipSpacingHorizontal(ui.dp(5));
        group.setChipSpacingVertical(0);
        var colors=new int[][]{{android.R.attr.state_checked},{}};
        for(int i=0;i<labels.length;i++) {
            var choice=new Chip(host);
            choice.setId(View.generateViewId());
            choice.setText(labels[i]);
            choice.setTextSize(ui.tv?15:13);
            choice.setTag(i);
            choice.setCheckable(true);
            choice.setCheckedIconVisible(false);
            choice.setChipBackgroundColor(new ColorStateList(colors,new int[]{TINT,PANEL}));
            choice.setChipStrokeColor(new ColorStateList(colors,new int[]{ACCENT,BORDER}));
            choice.setChipStrokeWidth(ui.dp(1));
            choice.setTextColor(new ColorStateList(colors,new int[]{ACCENT,TEXT}));
            choice.setTextStartPadding(ui.dp(3));
            choice.setTextEndPadding(ui.dp(3));
            choice.setChipMinHeight(ui.dp(38));
            choice.setEnabled(enabled);
            ui.focusStyle(choice);
            group.addView(choice);
            if (i==Math.max(0,selected)) group.check(choice.getId());
        }
        sheet.add(ui.section(title),0);
        sheet.add(group,0);
        return group;
    }

    private static int selected(ChipGroup group) {
        return (Integer)group.findViewById(group.getCheckedChipId()).getTag();
    }

    private TextInputLayout field(Sheet sheet,String hint,String value) {
        var field=ui.field(hint,value);
        sheet.add(field,10);
        return field;
    }

    private static String text(TextInputLayout field) {
        return field.getEditText().getText().toString().trim();
    }

    private static void invalid(TextInputLayout field,String message) {
        field.setError(message);
        field.getEditText().requestFocus();
        // The error text lives below the EditText and affects the next layout.
        androidx.core.view.OneShotPreDrawListener.add(field,()->field.requestRectangleOnScreen(
                new android.graphics.Rect(0,0,field.getWidth(),field.getHeight()),true));
    }

    private static int defaultPort(String proto,boolean tls) {
        return switch(proto) {
            case "smb" -> 445;
            case "nfs" -> 2049;
            case "webdav" -> tls?5006:5005;
            default -> 21;
        };
    }

    private void edit(JSONObject src) {
        boolean edit=src.has("id");
        var sheet=new Sheet(host,edit?"编辑连接":"添加网络库");
        sheet.secure();
        var kind=choose(sheet,"连接协议",new String[]{"SMB","NFS","WebDAV","FTP","FTPS"},
                Arrays.asList(KINDS).indexOf(src.optString("kindRaw")),!edit);
        var type=choose(sheet,"内容类型",new String[]{"混合影视","电影","剧集","家庭媒体"},
                Arrays.asList(TYPES).indexOf(src.optString("contentType")),true);
        var name=field(sheet,"媒体库名称（可选）",src.optString("name"));
        var address=field(sheet,"主机或 IP",src.optString("host"));
        address.getEditText().setInputType(InputType.TYPE_CLASS_TEXT|InputType.TYPE_TEXT_VARIATION_URI);
        int existingPort=src.optInt("port");
        var port=field(sheet,"端口（可选）",existingPort>0?String.valueOf(existingPort):"");
        port.getEditText().setInputType(InputType.TYPE_CLASS_NUMBER);
        var share=field(sheet,"共享名称",src.optString("share"));
        var path=field(sheet,"子路径（可选）",src.optString("subpath"));
        var user=field(sheet,"用户名",src.optString("username"));
        boolean saved=src.optBoolean("hasPassword");
        var password=field(sheet,saved?"密码（连接不变时可留空）":"密码","");
        boolean[] retryPassword={false};
        password.getEditText().setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD);
        password.getEditText().setSaveEnabled(false);
        password.setEndIconMode(TextInputLayout.END_ICON_PASSWORD_TOGGLE);
        var tls=ui.toggle(host.getString(R.string.webdav_https),src.optBoolean("useTLS",true));
        var insecureTls=ui.toggle(host.getString(R.string.skip_tls_verification),src.optBoolean("allowInsecureTLS",false));
        sheet.add(tls,6);
        sheet.add(insecureTls,0);
        var warning=ui.caption("密码通过明文 HTTP 发往 Mac，请仅在可信网络连接。"+
                (edit?"更改地址可能清除旧索引和进度。":""));
        warning.setPadding(ui.dp(6),ui.dp(6),ui.dp(6),ui.dp(6));
        sheet.add(warning,8);
        Runnable fields=()->{
            String proto=KINDS[selected(kind)];
            boolean nfs=proto.equals("nfs"), smb=proto.equals("smb"), dav=proto.equals("webdav");
            share.setVisibility(nfs||smb?View.VISIBLE:View.GONE);
            share.setHint(nfs?"NFS 导出路径":"SMB 共享名称");
            user.setVisibility(nfs?View.GONE:View.VISIBLE);
            password.setVisibility(nfs?View.GONE:View.VISIBLE);
            tls.setVisibility(dav?View.VISIBLE:View.GONE);
            boolean secure=proto.equals("ftps") || (dav&&tls.isChecked());
            insecureTls.setVisibility(secure?View.VISIBLE:View.GONE);
            if(!secure) insecureTls.setChecked(false);
            port.setPlaceholderText("默认 "+defaultPort(proto,secure));
        };
        kind.setOnCheckedStateChangeListener((group,ids)->{
            if(ids.isEmpty())return;
            insecureTls.setChecked(false);
            retryPassword[0]=false;
            password.getEditText().setText("");
            password.setHint("密码");
            fields.run();
        });
        tls.setOnCheckedChangeListener((v,checked)->fields.run());
        fields.run();
        sheet.dialog.setOnCancelListener(d->password.getEditText().setText(""));
        form(sheet,edit ? "sources/"+src.optString("id")+"/update" : "sources",()->{
            String proto = KINDS[selected(kind)];
            boolean needsShare=proto.equals("smb") || proto.equals("nfs");
            address.setError(null); share.setError(null); port.setError(null);
            if (text(address).isEmpty()) {invalid(address,"请输入主机名或 IP");return null;}
            if (needsShare && text(share).isEmpty()) {invalid(share,"请填写"+share.getHint());return null;}
            password.setError(null);
            Map<String,Object> values = new HashMap<>();
            values.put("kind",proto);
            values.put("contentType",TYPES[selected(type)]);
            values.put("name",text(name));
            values.put("host",text(address));
            if (!text(port).isEmpty()) {
                if (!text(port).matches("[0-9]{1,5}") || Integer.parseInt(text(port)) < 1 ||
                        Integer.parseInt(text(port)) > 65535) { invalid(port,"端口范围为 1–65535"); return null; }
                values.put("port",text(port));
            }
            values.put("shareOrExport",needsShare?text(share):"");
            values.put("subpath",text(path));
            values.put("username",proto.equals("nfs")?"":text(user));
            String secret=proto.equals("nfs")?"":password.getEditText().getText().toString();
            boolean useTls=proto.equals("ftps") || (proto.equals("webdav") && tls.isChecked());
            int effectivePort=text(port).isEmpty()?defaultPort(proto,useTls):Integer.parseInt(text(port));
            boolean changed=saved && (!text(address).equals(src.optString("host"))
                    || !text(user).equals(src.optString("username")) || effectivePort!=existingPort
                    || (proto.equals("webdav") && useTls!=src.optBoolean("useTLS",true))
                    || (insecureTls.isChecked() && !src.optBoolean("allowInsecureTLS")));
            if (!proto.equals("nfs") && secret.isEmpty() && (retryPassword[0] || changed)) {
                invalid(password,"请重新输入密码");
                return null;
            }
            retryPassword[0]=!secret.isEmpty();
            values.put("password",secret);
            values.put("useTLS",useTls);
            values.put("allowInsecureTLS",insecureTls.isChecked());
            password.getEditText().setText("");
            if (retryPassword[0]) password.setHint("请重新输入密码");
            return new JSONObject(values);
        });
    }

    // Keep the user's non-secret fields in the same sheet when validation
    // on the Mac fails. Closing while busy explicitly leaves the job running.
    private void form(Sheet sheet,String path,java.util.function.Supplier<JSONObject> validate) {
        var notice=ui.caption("");
        notice.setVisibility(View.GONE);
        notice.setTextColor(DANGER);
        notice.setMaxLines(3);
        sheet.status(notice);
        var cancel=sheet.cancel("取消");
        var save=sheet.button("保存",true,null);
        save.setOnClickListener(v->{
            var payload=validate.get();
            if(payload==null || host.server!=server) return;
            host.getSystemService(android.view.inputmethod.InputMethodManager.class)
                    .hideSoftInputFromWindow(v.getWindowToken(),0);
            sheet.body().setVisibility(View.GONE);
            notice.setVisibility(View.VISIBLE);
            notice.setTextColor(DIM);
            notice.setText(R.string.connecting_mac);
            save.setVisibility(View.GONE);
            cancel.setText("在后台继续");
            request(path,payload,error->{
                if (error==null) { sheet.dialog.dismiss(); return; }
                if (!sheet.dialog.isShowing()) { host.toast(server.privateSpace?"隐私媒体库保存失败":error); return; }
                notice.setTextColor(DANGER);
                notice.setText(error);
                sheet.body().setVisibility(View.VISIBLE);
                save.setVisibility(View.VISIBLE);
                cancel.setText("取消");
            });
        });
        sheet.show();
    }

    private void send(String path, JSONObject payload) {
        if (host.server != server) return;
        var sheet=new Sheet(host,"正在连接 Mac");
        var waiting=sheet.dialog;
        var bar=ui.progress();
        bar.setIndeterminate(true);
        sheet.add(bar,6);
        sheet.cancel("在后台继续");
        if (!sheet.show()) return;
        request(path,payload,error->{
            waiting.dismiss();
            if(error!=null) host.toast(error);
        });
    }

    private void request(String path,JSONObject payload,java.util.function.Consumer<String> done) {
        host.transfers.execute(() -> {
            try {
                server.request(path,payload);
                host.runOnUiThread(() -> {
                    if (host.server != server || host.isDestroyed()) return;
                    done.accept(null);
                    if (path.endsWith("scan") || path.endsWith("scrape")) host.toast("已提交任务，完成后请刷新");
                    else { host.toast("已更新媒体库"); host.refresh(); }
                });
            } catch (Exception error) {
                host.runOnUiThread(() -> {
                    if (host.server != server || host.isDestroyed()) return;
                    done.accept(error instanceof Server.Failure ? error.getMessage() : "连接失败，请检查 Mac 后重试");
                });
            }
        });
    }
}
