package io.lumina.client;

import android.os.Handler;
import android.os.Looper;
import android.text.InputFilter;
import android.text.InputType;
import android.view.WindowManager;
import android.widget.EditText;
import org.json.JSONObject;

final class Privacy {
    private final MainActivity host;
    private final Handler timer = new Handler(Looper.getMainLooper());
    private Server normal;
    private int generation, checkFailures;
    private Server pending;

    Privacy(MainActivity activity) { host = activity; }

    private EditText field(String hint) {
        EditText edit = host.ui.input(hint);
        edit.setInputType(InputType.TYPE_CLASS_NUMBER | InputType.TYPE_NUMBER_VARIATION_PASSWORD);
        edit.setFilters(new InputFilter[]{new InputFilter.LengthFilter(4)});
        edit.setSaveEnabled(false);
        return edit;
    }

    void open() {
        int ticket = ++generation;
        Server current = host.server;
        host.io.execute(() -> {
            try {
                JSONObject status = current.request("private/status", null);
                host.runOnUiThread(() -> {
                    if (ticket != generation || host.server != current) return;
                    int seconds = status.optInt("cooldownSeconds");
                    if (seconds > 0) host.toast("请等待 " + seconds + " 秒再试");
                    else if (!status.optBoolean("configured",true)) host.toast("请先在 Mac 上设置隐私空间密码");
                    else prompt(current);
                });
            } catch (Exception e) {
                host.runOnUiThread(() -> {
                    if (ticket == generation) host.toast("请检查 Mac 是否允许网页访问隐私空间");
                });
            }
        });
    }

    private void prompt(Server current) {
        var sheet = new Sheet(host,"解锁隐私空间");
        sheet.secure();
        sheet.note(current.name+"  ·  "+current.base+"\n密码和媒体通过明文 HTTP 传输，请确认地址并只在可信网络使用。");
        var ui=host.ui;
        EditText pin=field("4 位数字密码");
        pin.setGravity(android.view.Gravity.CENTER);
        pin.setTextSize(20);
        pin.setImeOptions(android.view.inputmethod.EditorInfo.IME_ACTION_DONE |
                android.view.inputmethod.EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING);
        sheet.add(pin,6);
        var error=ui.caption("");
        error.setTextColor(Ui.DANGER);
        error.setVisibility(android.view.View.GONE);
        sheet.add(error,6);
        sheet.cancel("取消");
        var dialog=sheet.dialog;
        var submit=sheet.button("解锁",true,null);
        dialog.setOnCancelListener(d->pin.setText(""));
        if (!sheet.show()) return;
        pin.setOnEditorActionListener((v,id,e)->submit.isEnabled() && submit.performClick());
        submit.setOnClickListener(v -> {
            String value = pin.getText().toString();
            if (!value.matches("[0-9]{4}")) {
                error.setText("请输入 4 位数字");
                error.setVisibility(android.view.View.VISIBLE);
                return;
            }
            error.setVisibility(android.view.View.GONE);
            pin.setText("");
            submit.setEnabled(false);
            submit.setText("正在连接…");
            int ticket = ++generation;
            host.io.execute(() -> {
                Server session = null;
                try {
                    session = current.unlock(value);
                    Server next = session;
                    host.runOnUiThread(() -> {
                        if (ticket != generation || current != host.server || !dialog.isShowing()) next.close();
                        else pending = next;
                    });
                    Runnable install = next.load();
                    host.runOnUiThread(() -> {
                        if (pending == next) pending = null;
                        if (ticket != generation || current != host.server || !dialog.isShowing()) {
                            next.close();
                            return;
                        }
                        dialog.dismiss();
                        install.run();
                        normal = current;
                        host.getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
                        next.expired = () -> host.runOnUiThread(() -> {
                            if (host.server == next) lock();
                        });
                        host.switchSpace(next);
                        timer.postDelayed(this::check,15000);
                    });
                } catch (Exception failure) {
                    if (session != null) session.close();
                    host.runOnUiThread(() -> {
                        if (ticket != generation || !dialog.isShowing()) return;
                        pending = null;
                        submit.setEnabled(true);
                        submit.setText("重试");
                        error.setText(failure instanceof Server.Failure ? failure.getMessage() : "无法进入隐私空间");
                        error.setVisibility(android.view.View.VISIBLE);
                    });
                }
            });
        });
    }

    private void check() {
        Server session = host.server;
        if (normal == null) return;
        host.io.execute(() -> {
            int outcome; // 1 = ok, 0 = locked/unauthorized, -1 = transient network error
            try {
                outcome = session.request("status",null).optBoolean("unlocked") ? 1 : 0;
            } catch (Server.Failure e) {
                outcome = 0;
            } catch (Exception e) {
                outcome = -1;
            }
            int result = outcome;
            host.runOnUiThread(() -> {
                if (session != host.server) return;
                if (result == 1) {
                    checkFailures = 0;
                    timer.postDelayed(this::check,15000);
                } else if (result == -1 && ++checkFailures < 3) {
                    timer.postDelayed(this::check,15000);
                } else {
                    lock();
                }
            });
        });
    }

    void lock() {
        generation++;
        checkFailures = 0;
        timer.removeCallbacksAndMessages(null);
        if (pending != null) {
            pending.close();
            pending = null;
        }
        if (normal == null) return;
        Server session = host.server;
        host.dismissOverlays();
        host.switchSpace(normal);
        normal = null;
        session.close();
        host.getWindow().clearFlags(WindowManager.LayoutParams.FLAG_SECURE);
    }
}
