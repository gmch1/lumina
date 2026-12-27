package io.lumina.client;

import android.content.Context;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.text.TextUtils;
import android.view.*;
import android.widget.*;

class Ui {
    static final int BG = 0xff090e16, PANEL = 0xff17212e, TEXT = 0xfff5f7fc,
            DIM = 0xff9aabc0, ACCENT = 0xff55e6cb;
    static final int FULL = -1, WRAP = -2;
    final Context context;
    Ui(Context context) { this.context = context; }
    int dp(int value) { return Math.round(value * context.getResources().getDisplayMetrics().density); }

    LinearLayout stack(boolean vertical) {
        var view = new LinearLayout(context);
        view.setOrientation(vertical ? LinearLayout.VERTICAL : LinearLayout.HORIZONTAL);
        view.setGravity(vertical ? Gravity.START : Gravity.CENTER_VERTICAL);
        return view;
    }

    GradientDrawable box(int color, int radius) {
        var box = new GradientDrawable();
        box.setColor(color);
        box.setCornerRadius(dp(radius));
        return box;
    }

    TextView label(String text, int size, int color) {
        var label = new TextView(context);
        label.setText(text);
        label.setTextSize(size);
        label.setTextColor(color);
        label.setGravity(Gravity.CENTER_VERTICAL);
        label.setEllipsize(TextUtils.TruncateAt.END);
        label.setMaxLines(1);
        if (size >= 18) label.setTypeface(Typeface.DEFAULT_BOLD);
        return label;
    }

    TextView button(String title, boolean primary, Runnable action) {
        var button = label(title, 14, primary ? BG : TEXT);
        button.setTypeface(Typeface.DEFAULT_BOLD);
        button.setGravity(Gravity.CENTER);
        button.setPadding(dp(12), 0, dp(12), 0);
        button.setMinHeight(dp(48));
        button.setMinWidth(dp(48));
        button.setBackground(box(primary ? ACCENT : PANEL, 14));
        button.setOnClickListener(v -> action.run());
        button.setFocusable(true);
        var typed = context.obtainStyledAttributes(new int[]{android.R.attr.selectableItemBackground});
        button.setForeground(typed.getDrawable(0));
        typed.recycle();
        return button;
    }

    ImageButton icon(int resource, String description, Runnable action) {
        var button = new ImageButton(context);
        button.setImageResource(resource);
        button.setContentDescription(description);
        button.setScaleType(ImageView.ScaleType.FIT_CENTER);
        button.setMinimumWidth(dp(48));
        button.setMinimumHeight(dp(48));
        int pad = dp(12);
        button.setPadding(pad,pad,pad,pad);
        button.setBackground(new android.graphics.drawable.RippleDrawable(
                android.content.res.ColorStateList.valueOf(0x48ffffff), null, box(TEXT,32)));
        button.setOnClickListener(v -> action.run());
        return button;
    }

    ImageView brand() {
        var mark = new ImageView(context);
        mark.setImageResource(R.drawable.ic_mark);
        mark.setColorFilter(ACCENT);
        return mark;
    }

    GradientDrawable fade(GradientDrawable.Orientation direction, int from, int to) {
        return new GradientDrawable(direction, new int[]{from,to});
    }

    EditText input(String hint) {
        var input = new EditText(context);
        input.setHint(hint);
        input.setHintTextColor(DIM);
        input.setTextColor(TEXT);
        input.setTextSize(16);
        input.setSingleLine(true);
        input.setBackground(box(PANEL, 14));
        input.setPadding(dp(16), 0, dp(16), 0);
        input.setMinHeight(dp(50));
        input.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        return input;
    }

    ImageView image() {
        ImageView image = new ImageView(context);
        image.setScaleType(ImageView.ScaleType.CENTER_CROP);
        image.setClipToOutline(true);
        image.setBackground(box(0xff243448, 12));
        return image;
    }

    static LinearLayout.LayoutParams flex() { return new LinearLayout.LayoutParams(0, WRAP, 1); }
    static LinearLayout.LayoutParams fill() { return new LinearLayout.LayoutParams(FULL, 0, 1); }
    static String time(long ms) {
        long seconds = ms / 1000;
        return String.format(java.util.Locale.ROOT, "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60);
    }
}
