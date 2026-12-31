package io.lumina.client;

import android.widget.*;
import java.util.*;
import java.util.function.Consumer;
import static io.lumina.client.Ui.*;

final class Episodes {
    static String name(Server.Film item) {
        return item.seriesName.isEmpty() ? item.title : item.seriesName;
    }

    static Server.Film next(Server.Film item) {
        int index = item.episodes.indexOf(item);
        if (index < 0) return null;
        for (int i=index+1; i<item.episodes.size(); i++) {
            var candidate = item.episodes.get(i);
            if (!candidate.downloading) return candidate;
        }
        return null;
    }

    static void show(MainActivity host,Server.Film item,Consumer<Server.Film> play) {
        show(host,item,null,play);
    }

    static void show(MainActivity host,Server.Film item,Server.Film playing,Consumer<Server.Film> play) {
        Map<Integer,List<Server.Film>> seasons = new LinkedHashMap<>();
        for (var episode : item.episodes)
            seasons.computeIfAbsent(episode.season,k->new ArrayList<>()).add(episode);
        var server = host.server;
        var column = host.ui.stack(true);
        var tabs = host.ui.stack(false);
        var scroll = new HorizontalScrollView(host);
        scroll.setHorizontalScrollBarEnabled(false);
        tabs.setPadding(0,0,0,host.ui.dp(GAP));
        scroll.addView(tabs);
        column.addView(scroll,FULL,WRAP);
        var episodes = Sheet.list(host);
        column.addView(episodes,new LinearLayout.LayoutParams(FULL,WRAP,1));
        var sheet=new Sheet(host,name(item));
        sheet.content(column);
        Server.Film resume = host.server.resume.stream().filter(item.episodes::contains).findFirst().orElse(item);
        Server.Film current = resume;
        if (resume.position == 0) {
            current = item.episodes.stream().filter(f -> !f.watched && !f.downloading).findFirst().orElse(item);
        }
        final Server.Film next = playing != null ? playing : current;
        for (var entry : seasons.entrySet()) {
            int season = entry.getKey();
            var rows = entry.getValue();
            TextView tab = host.ui.button(season==0?"特别篇":"第 "+season+" 季",false,()->{
                for(int i=0;i<tabs.getChildCount();i++){
                    var button=(TextView)tabs.getChildAt(i);
                    host.ui.styleTab(button,Integer.valueOf(season).equals(button.getTag()));
                }
                episodes.setAdapter(new BaseAdapter() {
                    public int getCount() {return rows.size();}
                    public Server.Film getItem(int i) {return rows.get(i);}
                    public long getItemId(int i) {return i;}
                    @Override public android.view.View getView(int pos,android.view.View recycled,android.view.ViewGroup parent) {
                        var film = rows.get(pos);
                        var line = recycled instanceof MediaRow row ? row : new MediaRow(host);
                        server.cover(film,line.cover);
                        line.title.setText(film.title);
                        line.title.setTextColor(film==next ? ACCENT : TEXT);
                        line.setBackground(host.ui.box(film==next?TINT:0,CORNER));
                        String state=film==playing?"正在播放":film.downloading?"下载中":film.watched?"已看":film.position>0?"已看 "+time(film.position):"未看";
                        String caption = state+(film.duration>0?"  ·  "+time(film.duration):"");
                        line.caption.setText(caption);
                        return line;
                    }
                });
                episodes.setSelection(Math.max(0,rows.indexOf(next)));
                episodes.setOnItemClickListener((parent,v,i,id)->{
                    var selected=rows.get(i);
                    if(selected.downloading){host.toast("下载尚未完成");return;}
                    sheet.dialog.dismiss();
                    play.accept(selected);
                });
            });
            tab.setTag(season);
            var params = new LinearLayout.LayoutParams(WRAP,WRAP);
            params.setMarginEnd(host.ui.dp(GAP));
            tabs.addView(tab,params);
        }
        var chosen=tabs.findViewWithTag(next.season);
        chosen.performClick();
        scroll.post(()->scroll.scrollTo(Math.max(0,chosen.getLeft()-(scroll.getWidth()-chosen.getWidth())/2),0));
        sheet.show();
    }
}
