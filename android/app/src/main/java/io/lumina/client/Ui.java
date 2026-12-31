package io.lumina.client;

import android.content.Context;
import androidx.core.view.ViewCompat;
import androidx.core.view.WindowInsetsCompat.Type;
import android.content.res.ColorStateList;
import android.graphics.drawable.Drawable;
import com.google.android.material.button.MaterialButton;
import com.google.android.material.materialswitch.MaterialSwitch;
import com.google.android.material.progressindicator.LinearProgressIndicator;
import com.google.android.material.textfield.TextInputEditText;
import com.google.android.material.textfield.TextInputLayout;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.text.TextUtils;
import android.view.*;
import android.widget.*;

class Ui {
    static final int BG = 0xff0a1017, SURFACE = 0xff141d27, PANEL = 0xff1c2733,
            RAISED = 0xff253341, TEXT = 0xfff3f6fb, DIM = 0xffa5b5c7,
            ACCENT = 0xff57e6c7, TINT = 0xff163c38, ON_ACCENT = 0xff08231d,
            DANGER = 0xffff918a, BORDER = 0x1affffff;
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
    static void padSystemBars(View view, boolean keyboard) {
        ViewCompat.setOnApplyWindowInsetsListener(view,(target,insets)->{
            var safe=insets.getInsets(Type.systemBars() | Type.displayCutout() | (keyboard?Type.ime():0));
            target.setPadding(safe.left,safe.top,safe.right,safe.bottom);
            return insets;
        });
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

    MaterialButton button(String title, boolean primary, Runnable action) {
        var button = new MaterialButton(context);
        button.setText(title);
        button.setTextSize(tv ? 16 : 14);
        button.setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL));
        button.setAllCaps(false);
        button.setMaxLines(1);
        button.setEllipsize(TextUtils.TruncateAt.END);
        button.setGravity(Gravity.CENTER);
        button.setPadding(dp(12),0,dp(12),0);
        button.setCornerRadius(dp(14));
        button.setMinHeight(dp(CONTROL));
        button.setMinWidth(dp(CONTROL));
        button.setTextColor(primary ? ON_ACCENT : TEXT);
        button.setBackgroundTintList(new ColorStateList(
                new int[][]{{-android.R.attr.state_enabled},{}},
                new int[]{primary ? 0xff469f90 : PANEL, primary ? ACCENT : RAISED}));
        button.setRippleColor(ColorStateList.valueOf(primary ? 0x33000000 : 0x24ffffff));
        if (action!=null) button.setOnClickListener(v->action.run());
        focusStyle(button);
        return button;
    }

    MaterialButton button(int icon, String title, boolean primary, Runnable action) {
        var button=button(title,primary,action);
        button.setIconResource(icon);
        button.setIconTint(ColorStateList.valueOf(primary ? ON_ACCENT : TEXT));
        button.setIconSize(dp(19));
        button.setIconGravity(MaterialButton.ICON_GRAVITY_TEXT_START);
        return button;
    }

    ImageView glyph(int resource,int color,int size) {
        var image=new ImageView(context);
        image.setImageDrawable(drawable(resource,color,size));
        image.setScaleType(ImageView.ScaleType.FIT_CENTER);
        return image;
    }

    Drawable drawable(int resource,int color,int size) {
        var icon=androidx.appcompat.content.res.AppCompatResources.getDrawable(context,resource).mutate();
        icon.setTint(color);
        icon.setBounds(0,0,dp(size),dp(size));
        return icon;
    }

    TextView caption(String text) {
        var view=label(text,13,DIM);
        view.setMaxLines(5);
        view.setLineSpacing(dp(3),1);
        return view;
    }

    TextView section(String text) {
        var view=label(text,14,DIM);
        view.setTypeface(Typeface.create("sans-serif-medium",Typeface.NORMAL));
        view.setPadding(dp(3),dp(16),0,dp(8));
        return view;
    }

    MaterialSwitch toggle(String title,boolean checked) {
        var control=new MaterialSwitch(context);
        control.setText(title);
        control.setTextColor(TEXT);
        control.setTextSize(tv?17:15);
        control.setSwitchPadding(dp(12));
        control.setMinHeight(dp(52));
        control.setPadding(dp(6),dp(6),dp(6),dp(6));
        control.setChecked(checked);
        focusStyle(control);
        return control;
    }

    com.google.android.material.slider.Slider slider(String label, int maximum, int initial) {
        var bar=new com.google.android.material.slider.Slider(context);
        bar.setContentDescription(label);
        bar.setValueTo(maximum);
        bar.setValue(Math.max(0,Math.min(maximum,initial)));
        bar.setTrackHeight(dp(5));
        bar.setTrackCornerSize(dp(3));
        bar.setThumbWidth(dp(15));
        bar.setThumbHeight(dp(15));
        bar.setThumbTrackGapSize(0);
        bar.setTrackStopIndicatorSize(0);
        bar.setHaloRadius(dp(17));
        bar.setHaloTintList(ColorStateList.valueOf(0x3357e6c7));
        bar.setTrackActiveTintList(ColorStateList.valueOf(ACCENT));
        bar.setThumbTintList(ColorStateList.valueOf(ACCENT));
        bar.setTrackInactiveTintList(ColorStateList.valueOf(0x50ffffff));
        bar.setLabelBehavior(com.google.android.material.slider.LabelFormatter.LABEL_GONE);
        focusStyle(bar);
        return bar;
    }

    LinearProgressIndicator progress() {
        var progress=new LinearProgressIndicator(context);
        progress.setIndicatorColor(ACCENT);
        progress.setTrackColor(0x44ffffff);
        progress.setTrackThickness(dp(4));
        progress.setIndicatorTrackGapSize(0);
        progress.setTrackStopIndicatorSize(0);
        progress.setTrackCornerRadius(dp(2));
        return progress;
    }

    // Entire row is one accessible, focusable hit target.
    LinearLayout row(int icon, String title, String note, boolean danger, Runnable action) {
        var row=stack(false);
        int color=danger?DANGER:TEXT;
        row.setMinimumHeight(dp(note==null?54:68));
        row.setPadding(dp(12),dp(8),dp(12),dp(8));
        row.setBackground(box(0,CORNER));
        if(icon!=0) {
            int tone = danger ? DANGER : ACCENT;
            var image=glyph(icon,tone,20);
            int pad=dp(8);
            image.setPadding(pad,pad,pad,pad);
            image.setBackground(box(danger?0x22ff918a:0x1557e6c7,11));
            row.addView(image,dp(36),dp(36));
        }
        var text=stack(true);
        text.setPadding(icon==0 ? 0:dp(12),0,dp(8),0);
        var heading=label(title,15,color);
        heading.setMaxLines(2);
        heading.setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL));
        text.addView(heading,FULL,WRAP);
        if(note!=null && !note.isEmpty()) {
            var sub=caption(note);
            sub.setMaxLines(2);
            sub.setPadding(0,dp(3),0,0);
            text.addView(sub,FULL,WRAP);
        }
        row.addView(text,flex());
        if(!danger)row.addView(glyph(R.drawable.ic_chevron_right,DIM,18),dp(18),dp(18));
        ripple(row);
        row.setOnClickListener(v->action.run());
        row.setFocusable(true);
        return row;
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
        button.setColorFilter(TEXT);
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
        view.setBackgroundTintList(ColorStateList.valueOf(0));
        view.setPadding(dp(GAP),0,dp(GAP),0);
        return view;
    }

    void styleTab(TextView tab, boolean selected) {
        tab.setSelected(selected);
        tab.setTextColor(selected ? ACCENT : DIM);
        if (tab instanceof MaterialButton button) {
            button.setBackgroundTintList(ColorStateList.valueOf(selected ? TINT : 0));
            button.setCornerRadius(dp(13));
            button.setIconTint(ColorStateList.valueOf(selected ? ACCENT : DIM));
        }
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

    ImageButton topIcon(int resource,String description,Runnable action) {
        var control=icon(resource,description,action);
        int gap=dp(5);
        var ripple=new android.graphics.drawable.RippleDrawable(
                ColorStateList.valueOf(0x24ffffff),box(PANEL,24),box(TEXT,24));
        control.setBackground(new android.graphics.drawable.InsetDrawable(ripple,gap));
        control.setPadding(dp(13),dp(13),dp(13),dp(13));
        return control;
    }

    void navItem(LinearLayout bar, int icon, String title, boolean active, Runnable open) {
        var tab = stack(true);
        tab.setGravity(Gravity.CENTER);
        var image=glyph(icon,active?ACCENT:DIM,22);
        image.setPadding(0,dp(4),0,dp(4));
        image.setScaleType(ImageView.ScaleType.FIT_CENTER);
        if (active) image.setBackground(box(TINT,18));
        tab.addView(image,dp(54),dp(30));
        var caption=label(title,12,active?ACCENT:DIM);
        caption.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        if (active) caption.setTypeface(Typeface.DEFAULT_BOLD);
        var params = new LinearLayout.LayoutParams(WRAP,WRAP);
        params.topMargin=dp(3);
        tab.addView(caption,params);
        tab.setSelected(active);
        tab.setFocusable(true);
        ripple(tab);
        tab.setOnClickListener(v->open.run());
        tab.setContentDescription(title);
        bar.addView(tab,new LinearLayout.LayoutParams(0,dp(68),1));
    }

    static String remaining(long ms) {
        long minutes=Math.max(1,(ms+59999)/60000);
        if (minutes<60) return "剩余 "+minutes+" 分钟";
        return "剩余 "+minutes/60+" 小时"+(minutes%60==0 ? "" : " "+minutes%60+" 分钟");
    }

    static final class MediaRow extends LinearLayout {
        final ImageView cover;
        final TextView title, caption;
        MediaRow(Context context) { this(context,0); }
        MediaRow(Context context,int posterHeight) {
            super(context);
            Ui ui = context instanceof MainActivity host ? host.ui : new Ui(context);
            boolean tile=posterHeight>0;
            if (tile) setOrientation(VERTICAL);
            setGravity(Gravity.CENTER_VERTICAL);
            int gap = ui.dp(GAP);
            setPadding(gap,gap,gap,gap);
            cover = ui.image();
            addView(cover,tile?FULL:ui.dp(84),tile?posterHeight:ui.dp(52));
            var info = ui.stack(true);
            if (tile) info.setPadding(ui.dp(6),ui.dp(12),ui.dp(6),ui.dp(6));
            else info.setPadding(ui.dp(12),0,0,0);
            title = ui.label("",15,TEXT);
            caption = ui.label("",12,DIM);
            caption.setPadding(0,ui.dp(4),0,0);
            info.addView(title);
            info.addView(caption);
            addView(info,tile?new LayoutParams(FULL,WRAP):flex());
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
        var input = new TextInputEditText(context);
        input.setHint(hint);
        input.setHintTextColor(DIM);
        input.setTextColor(TEXT);
        input.setTextSize(16);
        input.setSingleLine(true);
        var bg=box(PANEL,14);
        bg.setStroke(dp(1),BORDER);
        input.setBackground(bg);
        input.setBackgroundTintList(null);
        input.setPadding(dp(16), 0, dp(16), 0);
        input.setMinHeight(dp(CONTROL));
        input.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        focusStyle(input);
        return input;
    }

    static void clearOnDetach(EditText secret) {
        secret.setSaveEnabled(false);
        secret.addOnAttachStateChangeListener(new View.OnAttachStateChangeListener() {
            public void onViewAttachedToWindow(View v) {}
            public void onViewDetachedFromWindow(View v) { secret.getText().clear(); }
        });
    }

    TextInputLayout field(String hint,String value) {
        var field=new TextInputLayout(context);
        field.setBoxBackgroundMode(TextInputLayout.BOX_BACKGROUND_OUTLINE);
        float radius=dp(14);
        field.setBoxCornerRadii(radius,radius,radius,radius);
        field.setHint(hint);
        field.setHintTextColor(ColorStateList.valueOf(ACCENT));
        field.setBoxStrokeColor(ACCENT);
        var edit=new TextInputEditText(context);
        edit.setTextColor(TEXT);
        edit.setTextSize(tv?18:16);
        edit.setSingleLine(true);
        edit.setImeOptions(edit.getImeOptions() | android.view.inputmethod.EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING);
        edit.setText(value);
        edit.setPadding(dp(16),dp(16),dp(16),dp(16));
        edit.setMinHeight(dp(56));
        edit.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        field.addView(edit,FULL,WRAP);
        return field;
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
