package io.lumina.client;

import android.app.AlertDialog;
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
                    else prompt(current, !status.optBoolean("configured",true));
                });
            } catch (Exception e) {
                host.runOnUiThread(() -> {
                    if (ticket == generation) host.toast("请检查 Mac 是否允许网页访问隐私空间");
                });
            }
        });
    }

    private void prompt(Server current, boolean setup) {
        var fields = host.ui.stack(true);
        int pad = host.ui.dp(20);
        fields.setPadding(pad,pad,pad,pad);
        EditText pin = field("4 位数字密码"), confirm = field("再次输入密码");
        fields.addView(pin);
        if (setup) fields.addView(confirm);
        AlertDialog dialog = new AlertDialog.Builder(host)
                .setTitle(setup ? "设置隐私空间密码" : "解锁隐私空间")
                .setMessage(current.base + "\n密码和媒体通过明文 HTTP 传输，请确认地址并只在可信网络使用。")
                .setView(fields).setPositiveButton(setup ? "设置并进入" : "解锁",null)
                .setNegativeButton("取消",null).create();
        dialog.getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        if (!host.present(dialog)) return;
        var submit = dialog.getButton(AlertDialog.BUTTON_POSITIVE);
        submit.setOnClickListener(v -> {
            String value = pin.getText().toString();
            if (!value.matches("[0-9]{4}") || setup && !value.contentEquals(confirm.getText())) {
                host.toast("请输入 4 位数字，设置时两次输入须一致");
                return;
            }
            pin.setText("");
            confirm.setText("");
            submit.setEnabled(false);
            submit.setText("正在连接…");
            int ticket = ++generation;
            host.io.execute(() -> {
                Server session = null;
                try {
                    session = current.unlock(value,setup);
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
                        host.toast(failure instanceof Server.Failure ? failure.getMessage() : "无法进入隐私空间");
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
