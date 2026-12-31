package io.lumina.client;

import android.app.Dialog;
import android.content.res.ColorStateList;
import android.view.*;
import android.widget.*;
import androidx.appcompat.app.AppCompatDialog;
import androidx.core.widget.NestedScrollView;
import com.google.android.material.bottomsheet.BottomSheetBehavior;
import com.google.android.material.bottomsheet.BottomSheetDialog;
import com.google.android.material.button.MaterialButton;

import java.util.List;
import java.util.function.IntConsumer;
import static io.lumina.client.Ui.*;

/** The activity owns dismissal, privacy and lifetime. Keep the title and actions
 * outside the scroll area so the IME and small landscape windows can't bury Save. */
final class Sheet {
    final Dialog dialog;
    private final MainActivity host;
    private final Ui ui;
    private final LinearLayout column, footer;
    private final TextView heading;
    private final ImageButton close;
    private final boolean floating;
    private LinearLayout body;
    private Choices choices;
    private View content;
    private LinearLayout pair;
    private boolean paired;

    void pairActions() { paired=floating; }

    Sheet(MainActivity host,String title) {
        this.host=host;
        ui=host.ui;
        int width=availableWidth();
        floating=ui.tv || width>=ui.dp(640);
        dialog=floating ? new AppCompatDialog(host,R.style.LuminaWideSheet) : new BottomSheetDialog(host);
        dialog.setCanceledOnTouchOutside(true);
        column=new LinearLayout(host) {
            private int lastHostWidth = -1;
            private final OnLayoutChangeListener hostLayout = (v, l, t, r, b, ol, ot, or, ob) -> {
                int avail = availableWidth();
                if (avail != lastHostWidth || r - l != or - ol || b - t != ob - ot) {
                    lastHostWidth = avail;
                    requestLayout();
                }
            };
            @Override protected void onAttachedToWindow() {
                super.onAttachedToWindow();
                lastHostWidth = availableWidth();
                host.root.addOnLayoutChangeListener(hostLayout);
                requestLayout();
            }
            @Override protected void onDetachedFromWindow() {
                host.root.removeOnLayoutChangeListener(hostLayout);
                super.onDetachedFromWindow();
            }
            @Override protected void onMeasure(int w,int h) {
                int height=host.root.getHeight();
                int limit=height>0 ? height-ui.dp(floating?36:28) : MeasureSpec.getSize(h);
                if (MeasureSpec.getMode(h)!=MeasureSpec.UNSPECIFIED) limit=Math.min(limit,MeasureSpec.getSize(h));
                if (floating) {
                    int max=Math.min(ui.dp(ui.tv?600:520),Math.max(1,availableWidth()-ui.dp(40)));
                    if (MeasureSpec.getMode(w)!=MeasureSpec.UNSPECIFIED) max=Math.min(max,MeasureSpec.getSize(w));
                    w=MeasureSpec.makeMeasureSpec(max,MeasureSpec.EXACTLY);
                }
                super.onMeasure(w,MeasureSpec.makeMeasureSpec(Math.max(0,limit),MeasureSpec.AT_MOST));
            }
        };
        column.setOrientation(LinearLayout.VERTICAL);
        int edge=ui.dp(ui.tv?24:18);
        column.setPadding(edge,floating?edge:ui.dp(9),edge,ui.dp(18));
        if (!floating) {
            var handle=new View(host);
            handle.setBackground(ui.box(0x4dffffff,4));
            var hp=new LinearLayout.LayoutParams(ui.dp(38),ui.dp(4));
            hp.gravity=Gravity.CENTER_HORIZONTAL;
            hp.bottomMargin=ui.dp(5);
            column.addView(handle,hp);
        } else {
            var surface=ui.box(SURFACE,24);
            surface.setStroke(ui.dp(1),BORDER);
            column.setBackground(surface);
        }
        var header=ui.stack(false);
        heading=ui.label(title,20,TEXT);
        heading.setMaxLines(2);
        heading.setPadding(ui.dp(4),0,ui.dp(8),0);
        androidx.core.view.ViewCompat.setAccessibilityHeading(heading,true);
        header.addView(heading,flex());
        close=ui.icon(R.drawable.ic_x,"关闭",dialog::cancel);
        close.setColorFilter(DIM);
        if (ui.tv) close.setVisibility(View.GONE);
        header.addView(close,ui.dp(CONTROL),ui.dp(CONTROL));
        header.setMinimumHeight(ui.dp(CONTROL));
        header.setPadding(0,0,0,ui.dp(8));
        column.addView(header,FULL,WRAP);
        footer=ui.stack(false);
        footer.setPadding(0,ui.dp(14),0,0);
        footer.setVisibility(View.GONE);
        column.addView(footer,FULL,WRAP);
    }

    private int availableWidth() {
        int width=host.root.getWidth()-host.root.getPaddingLeft()-host.root.getPaddingRight();
        return width>0 ? width : ui.dp(host.getResources().getConfiguration().screenWidthDp);
    }

    void title(String text) { heading.setText(text); }

    // Pass a ListView (or a column with its own scrollable list) directly.
    void content(View view) {
        content=view;
        column.addView(view,column.getChildCount()-1,new LinearLayout.LayoutParams(FULL,WRAP,1));
    }

    LinearLayout body() {
        if (body==null) {
            var scroll=new NestedScrollView(host);
            scroll.setVerticalScrollBarEnabled(false);
            if (ui.tv) scroll.setFocusable(false);
            body=ui.stack(true);
            scroll.addView(body,new FrameLayout.LayoutParams(FULL,WRAP));
            content(scroll);
        }
        return body;
    }

    void add(View child,int gap) {
        var params=new LinearLayout.LayoutParams(FULL,WRAP);
        params.topMargin=ui.dp(gap);
        body().addView(child,params);
    }

    void note(String text) {
        var note=ui.caption(text);
        note.setPadding(ui.dp(4),0,ui.dp(4),ui.dp(10));
        note.setMaxLines(Integer.MAX_VALUE);
        add(note,0);
    }

    void action(int icon,String title,String note,Runnable click) {
        var row=ui.row(icon,title,note,false,()->{dialog.dismiss();click.run();});
        if (!paired) { add(row,0); return; }
        if (pair==null || pair.getChildCount()==2) {
            pair=ui.stack(false);
            add(pair,2);
        }
        pair.addView(row,flex());
    }

    void danger(int icon,String title,Runnable click) {
        add(ui.row(icon,title,null,true,()->{dialog.dismiss();click.run();}),0);
    }

    void divider() {
        if (paired) return;
        var line=new View(host);
        line.setBackgroundColor(BORDER);
        var params=new LinearLayout.LayoutParams(FULL,ui.dp(1));
        int gap=ui.dp(8);
        params.setMargins(gap,gap,gap,gap);
        body().addView(line,params);
    }

    MaterialButton button(String label,boolean primary,Runnable action) {
        var button=ui.button(label,primary,action);
        button.setIconTint(ColorStateList.valueOf(primary?ON_ACCENT:TEXT));
        button.setIconSize(ui.dp(19));
        button.setIconGravity(MaterialButton.ICON_GRAVITY_TEXT_START);
        var params=flex();
        if (footer.getChildCount()>0) params.setMarginStart(ui.dp(10));
        footer.setVisibility(View.VISIBLE);
        footer.addView(button,params);
        return button;
    }

    MaterialButton cancel(String label) {
        close.setVisibility(View.GONE);
        return button(label,false,dialog::cancel);
    }

    void status(View view) {
        column.addView(view,column.indexOfChild(footer),new LinearLayout.LayoutParams(FULL,WRAP));
    }

    void secure() {
        dialog.getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
    }

    boolean show() {
        dialog.setContentView(column);
        var window=dialog.getWindow();
        window.setDimAmount(.64f);
        // Keep hit targets fixed from the first frame, including immediate taps
        // after a long-press. A translating window can select a different row.
        window.setWindowAnimations(R.style.LuminaPanelMotion);
        window.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE);
        if (dialog instanceof BottomSheetDialog bottom) {
            var behavior=bottom.getBehavior();
            behavior.setSkipCollapsed(true);
            behavior.setState(BottomSheetBehavior.STATE_EXPANDED);
        }
        if (!host.present(dialog)) return false;
        if (floating) window.setLayout(WRAP,WRAP);
        if (ui.tv) column.post(()->{
            if (!dialog.isShowing()) return;
            View target=body!=null?body:content;
            if (target==null || !target.requestFocus(View.FOCUS_DOWN)) footer.requestFocus(View.FOCUS_DOWN);
        });
        return true;
    }

    void choices(List<String> labels,int selected,IntConsumer pick) {
        var list=list(host);
        choices=new Choices(labels,selected);
        list.setAdapter(choices);
        list.setOnItemClickListener((parent,v,index,id)->{
            dialog.dismiss();
            pick.accept(index);
        });
        if (selected>=0) list.setSelection(selected);
        content(list);
    }

    void updateChoices(int selected) {
        if (selected>=0) choices.selected=selected;
        choices.notifyDataSetChanged();
    }

    static ListView list(MainActivity host) {
        var list=new ListView(host);
        list.setDivider(null);
        list.setSelector(host.ui.tv ? host.ui.focusRing() : host.ui.box(0x1cffffff,12));
        list.setDrawSelectorOnTop(true);
        list.setNestedScrollingEnabled(true);
        list.setVerticalScrollBarEnabled(false);
        return list;
    }

    static void choose(MainActivity host,String title,List<String> labels,int selected,IntConsumer callback) {
        var sheet=new Sheet(host,title);
        sheet.choices(labels,selected,callback);
        sheet.show();
    }

    /** Short fixed options, all visible together even in landscape playback. */
    static void presets(MainActivity host,String title,String[] labels,int selected,IntConsumer pick) {
        var sheet=new Sheet(host,title);
        var ui=host.ui;
        int first=labels.length>4 ? labels.length/2 : labels.length;
        LinearLayout row=null;
        for(int i=0;i<labels.length;i++) {
            if(i==0 || i==first) {
                row=ui.stack(false);
                sheet.add(row,i==0?0:10);
            }
            int index=i;
            var button=ui.button(labels[i],selected==i,()->{
                sheet.dialog.dismiss();
                pick.accept(index);
            });
            button.setSelected(i==selected);
            button.setPadding(ui.dp(3),0,ui.dp(3),0);
            var params=flex();
            if(row.getChildCount()>0) params.setMarginStart(ui.dp(8));
            row.addView(button,params);
        }
        sheet.show();
    }

    static void confirm(MainActivity host,String title,String message,String positive,Runnable confirmed) {
        var sheet=new Sheet(host,title);
        sheet.note(message);
        sheet.cancel("取消");
        var destructive=sheet.button(positive,true,()->{sheet.dialog.dismiss();confirmed.run();});
        destructive.setBackgroundTintList(ColorStateList.valueOf(DANGER));
        destructive.setTextColor(0xff380905);
        sheet.show();
    }

    private final class Choices extends BaseAdapter {
        private final List<String> labels;
        private int selected;
        Choices(List<String> labels,int selected) { this.labels=labels;this.selected=selected; }
        public int getCount() { return labels.size(); }
        public String getItem(int i) { return labels.get(i); }
        public long getItemId(int i) { return i; }
        public View getView(int i,View recycled,ViewGroup parent) {
            var label=recycled==null ? ui.label("",16,TEXT) : (TextView)recycled;
            boolean checked=i==selected;
            label.setText(getItem(i));
            // ListView owns selection for keyboard focus. Keep the chosen
            // value independent from the row currently focused by the remote.
            label.setActivated(checked);
            androidx.core.view.ViewCompat.setStateDescription(label,checked?"已选中":null);
            label.setTextColor(checked?ACCENT:TEXT);
            label.setMaxLines(3);
            label.setMinHeight(ui.dp(54));
            label.setBackground(ui.box(checked?TINT:0,CORNER));
            label.setPadding(ui.dp(16),ui.dp(10),ui.dp(16),ui.dp(10));
            label.setCompoundDrawablePadding(ui.dp(10));
            label.setCompoundDrawablesRelative(null,null,checked?ui.drawable(R.drawable.ic_check,ACCENT,22):null,null);
            return label;
        }
    }
}
