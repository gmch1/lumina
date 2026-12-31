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
    // Shared sizes in dp. Layouts decide spacing, controls own their hit targets.
    static final int CONTROL = 48, GLYPH = 24, TRANSPORT = 56, GAP = 8, CORNER = 12;
    final Context context;
    final boolean tv;
    Ui(Context context) {
        this.context=context;
        int mode=context.getResources().getConfiguration().uiMode & android.content.res.Configuration.UI_MODE_TYPE_MASK;
        tv=context.getSharedPreferences("layout",0).getBoolean("tv",
                mode==android.content.res.Configuration.UI_MODE_TYPE_TELEVISION ||
                context.getPackageManager().hasSystemFeature("android.software.leanback"));
    }
    GradientDrawable focusRing() {
        var outline=box(0x1255e6cb,CORNER);
        outline.setStroke(dp(3),ACCENT);
        return outline;
    }
    void focusStyle(View v) {
        if (!tv) return;
        var states=new android.graphics.drawable.StateListDrawable();
        states.addState(new int[]{android.R.attr.state_focused},focusRing());
        if(v.getForeground()!=null) states.addState(new int[]{},v.getForeground());
        v.setForeground(states);
        v.setFocusable(true);
    }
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
        label.setTextSize(tv ? size+2 : size);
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
        button.setMinHeight(dp(CONTROL));
        button.setMinWidth(dp(CONTROL));
        button.setBackground(box(primary ? ACCENT : PANEL, CORNER));
        button.setOnClickListener(v -> action.run());
        button.setFocusable(true);
        ripple(button);
        return button;
    }

    void ripple(View button) {
        var typed = context.obtainStyledAttributes(new int[]{android.R.attr.selectableItemBackground});
        button.setForeground(typed.getDrawable(0));
        typed.recycle();
        focusStyle(button);
    }

    ImageButton icon(int resource, String description, Runnable action) {
        var button = new ImageButton(context);
        button.setImageResource(resource);
        button.setContentDescription(description);
        button.setScaleType(ImageView.ScaleType.FIT_CENTER);
        button.setMinimumWidth(dp(CONTROL));
        button.setMinimumHeight(dp(CONTROL));
        int pad = dp((CONTROL - GLYPH) / 2);
        button.setPadding(pad,pad,pad,pad);
        button.setBackground(new android.graphics.drawable.RippleDrawable(
                android.content.res.ColorStateList.valueOf(0x48ffffff), null, box(TEXT,32)));
        button.setOnClickListener(v -> action.run());
        focusStyle(button);
        return button;
    }

    TextView tool(String title, Runnable action) {
        var view = button(title, false, action);
        view.setBackgroundColor(0);
        view.setPadding(dp(GAP),0,dp(GAP),0);
        return view;
    }

    void styleTab(TextView tab, boolean selected) {
        tab.setSelected(selected);
        tab.setTextColor(selected ? ACCENT : DIM);
        tab.setBackground(box(selected ? 0xff153833 : 0, CORNER));
    }

    // Equal thirds on phones, capped on tablets and landscape screens.
    View transportRow(View back, View play, View forward) {
        var row = new LinearLayout(context) {
            @Override protected void onMeasure(int width, int height) {
                int available = Math.min(MeasureSpec.getSize(width), dp(456));
                super.onMeasure(MeasureSpec.makeMeasureSpec(available, MeasureSpec.EXACTLY),height);
            }
        };
        row.setLayoutDirection(View.LAYOUT_DIRECTION_LTR);
        for (View action : new View[]{back,play,forward}) {
            var slot = new FrameLayout(context);
            slot.addView(action,new FrameLayout.LayoutParams(dp(TRANSPORT),dp(TRANSPORT),Gravity.CENTER));
            row.addView(slot,new LinearLayout.LayoutParams(0,dp(TRANSPORT),1));
        }
        var outer = new FrameLayout(context);
        outer.addView(row,new FrameLayout.LayoutParams(FULL,WRAP,Gravity.CENTER));
        return outer;
    }

    void navItem(LinearLayout bar, int icon, String title, boolean active, Runnable open) {
        int color = active ? ACCENT : DIM;
        var tab = stack(true);
        tab.setGravity(Gravity.CENTER);
        var image = new ImageView(context);
        image.setImageResource(icon);
        image.setColorFilter(color);
        tab.addView(image,dp(22),dp(22));
        var caption = label(title,12,color);
        caption.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        var params = new LinearLayout.LayoutParams(WRAP,WRAP);
        params.topMargin=dp(4);
        tab.addView(caption,params);
        tab.setSelected(active);
        tab.setFocusable(true);
        ripple(tab);
        tab.setOnClickListener(v->open.run());
        tab.setContentDescription(title);
        bar.addView(tab,new LinearLayout.LayoutParams(0,dp(60),1));
    }

    static final class MediaRow extends LinearLayout {
        final ImageView cover;
        final TextView title, caption;
        public MediaRow(Context context) {
            super(context);
            Ui ui = new Ui(context);
            setGravity(Gravity.CENTER_VERTICAL);
            int gap = ui.dp(GAP);
            setPadding(gap,gap,gap,gap);
            cover = ui.image();
            addView(cover,ui.dp(84),ui.dp(52));
            var info = ui.stack(true);
            info.setPadding(ui.dp(12),0,0,0);
            title = ui.label("",15,TEXT);
            caption = ui.label("",12,DIM);
            caption.setPadding(0,ui.dp(4),0,0);
            info.addView(title);
            info.addView(caption);
            addView(info,flex());
        }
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
        input.setBackground(box(PANEL, CORNER));
        input.setPadding(dp(16), 0, dp(16), 0);
        input.setMinHeight(dp(CONTROL));
        input.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        focusStyle(input);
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
