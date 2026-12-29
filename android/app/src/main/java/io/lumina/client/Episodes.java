package io.lumina.client;

import android.app.AlertDialog;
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
        Map<Integer,List<Server.Film>> seasons = new LinkedHashMap<>();
        for (var episode : item.episodes)
            seasons.computeIfAbsent(episode.season,k->new ArrayList<>()).add(episode);
        var column = host.ui.stack(true);
        var tabs = host.ui.stack(false);
        var scroll = new HorizontalScrollView(host);
        scroll.addView(tabs);
        column.addView(scroll,FULL,WRAP);
        var episodes = new ListView(host);
        column.addView(episodes,FULL,WRAP);
        var dialog = new AlertDialog.Builder(host).setTitle(name(item)).setView(column)
                .setNegativeButton("关闭",null).create();
        Server.Film resume = host.server.resume.stream().filter(item.episodes::contains).findFirst().orElse(item);
        for (var entry : seasons.entrySet()) {
            int season = entry.getKey();
            var rows = entry.getValue();
            TextView tab = host.ui.button("第 "+season+" 季",false,()->{
                for(int i=0;i<tabs.getChildCount();i++){
                    var button=(TextView)tabs.getChildAt(i);
                    host.ui.styleTab(button,Integer.valueOf(season).equals(button.getTag()));
                }
                List<String> labels=new ArrayList<>();
                for(var film:rows) {
                    String prefix=film.downloading?"下载中":film.watched?"已看":film.position>0?time(film.position):"";
                    labels.add(prefix.isEmpty()?film.title:prefix+"  ·  "+film.title);
                }
                episodes.setAdapter(new ArrayAdapter<>(host,android.R.layout.simple_list_item_1,labels));
                episodes.setSelection(Math.max(0,rows.indexOf(resume)));
                episodes.setOnItemClickListener((parent,v,i,id)->{
                    var selected=rows.get(i);
                    if(selected.downloading){host.toast("下载尚未完成");return;}
                    dialog.dismiss();
                    play.accept(selected);
                });
            });
            tab.setTag(season);
            var params = new LinearLayout.LayoutParams(WRAP,WRAP);
            params.setMarginEnd(host.ui.dp(GAP));
            tabs.addView(tab,params);
        }
        tabs.findViewWithTag(resume.season).performClick();
        host.present(dialog);
    }
}
