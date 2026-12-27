package com.antunes.app;

import org.json.JSONArray;
import org.json.JSONObject;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Locale;
import java.util.Random;
import java.util.regex.Pattern;

/** The seed is independent of the current player item. Only the radio worker advances the cursor. */
final class SimilarStyleRadio {
    final String seedJSON;
    final String title;
    private JSONObject reference;
    private boolean checkedReference;
    private int artistPage;
    private int playlistCursor;
    private List<Long> relatedIDs = new ArrayList<>();
    private final List<JSONObject> heard = new ArrayList<>();
    private final HashSet<Long> explored = new HashSet<>();
    private final List<Long> recentIDs = new ArrayList<>();
    private final List<String> recentTitles = new ArrayList<>();
    private final long originalID;
    private long lastHeard;
    private JSONObject heardSeed;
    private boolean rejectedSeed;
    private record TaggedList(HashSet<Long> ids,HashSet<String> tags) {}
    private final List<TaggedList> relatedTags=new ArrayList<>();
    private final HashSet<Long> rootPlaylistIDs = new HashSet<>();
    private final List<String> spacing = new ArrayList<>();
    private final List<JSONObject> qqPool = new ArrayList<>();
    private boolean checkedQQ;
    boolean checkedLocalSeed;
    boolean hasSeedSound() { return sounds.containsKey(originalID); }
    private int pending;
    private List<JSONObject> recentHistory;
    private java.io.File lyricDir,offlineDir;
    private final java.util.concurrent.ConcurrentHashMap<Long,Sound> sounds = new java.util.concurrent.ConcurrentHashMap<>();
    private final java.util.concurrent.ConcurrentHashMap<Long,Rated> ratings = new java.util.concurrent.ConcurrentHashMap<>();
    private volatile Profile root;
    private String rootGenre="",rootMood="";
    private JSONObject seedMetadata;
    private record Rated(Profile profile,double evidence,double score) {}
    private record Sound(double bpm,double energy) {}

    void observeAudio(long id,double bpm,double energy) {
        sounds.put(id,new Sound(bpm,energy));
    }

    boolean eligible(JSONObject track) {
        if(track==null)return false;
        long id=track.optLong("id");
        Rated rating=ratings.get(id);
        Profile base=root;
        return rating==null || base==null || base.affinity(rating.profile(),rating.evidence(),
                sounds.get(originalID),sounds.get(id))>=70;
    }

    private String cachedMood(JSONObject track) {
        String mid=track.optString("mid");
        String key=mid.isEmpty()?Long.toString(track.optLong("id")):"qq-"+mid;
        if (!key.matches("[a-zA-Z0-9_-]+")) return "";
        for (java.io.File dir:new java.io.File[]{lyricDir,offlineDir}) {
            if (dir==null) continue;
            java.io.File file=new java.io.File(dir,key+".txt");
            if (!file.isFile() || file.length()>512000) continue;
            try (java.io.FileInputStream input=new java.io.FileInputStream(file)) {
                JSONObject lyrics=new JSONObject(new String(Compat.readAllBytes(input),java.nio.charset.StandardCharsets.UTF_8));
                JSONObject lrc=lyrics.optJSONObject("lrc");
                if (lrc!=null) return Profile.lyricMood(lrc.optString("lyric"));
            } catch(Exception ignored) {}
        }
        return "";
    }

    private final HashSet<Long> offeredIDs = new HashSet<>();
    private final HashSet<String> offeredTitles = new HashSet<>();
    private final Random random = new Random();
    boolean loading;
    int retrySeconds = 5;
    int retryTicket;

    SimilarStyleRadio(JSONObject seed) {
        seed.remove("preferActiveOfficial");
        originalID = seed.optLong("id");
        seedJSON = seed.toString();
        title = seed.optString("name");
    }

    private JSONObject resolve(MusicApi api) throws Exception {
        if (reference != null) return reference;
        JSONObject seed = new JSONObject(seedJSON);
        if (seed.optLong("id") > 0 && seed.isNull("pc") && "netease".equals(PlaybackSources.originalPlatform(seed))) return seed;
        List<String> artists = PlaybackSources.artistNames(seed);
        if (artists.isEmpty()) return null;
        JSONObject result = api.styleCatalog("/cloudsearch/pc", new JSONObject()
                .put("s", title + " " + artists.get(0)).put("type",1).put("limit",15)
                .put("offset",0).put("total",true)).optJSONObject("result");
        JSONArray hits = result == null ? null : result.optJSONArray("songs");
        for (int i=0; hits != null && i<hits.length(); i++) {
            JSONObject hit = hits.optJSONObject(i);
            if (hit != null && hit.optLong("id") > 0 && !PlaybackSources.artistNames(hit).isEmpty()
                    && PlaybackSources.matches(seed,hit) && edition(title)==edition(hit.optString("name"))) return hit;
        }
        return null;
    }

    // Main thread only. Give the worker a snapshot, never the changing player queue.
    void didPlay(JSONObject track) {
        if (track == null) return;
        retrySeconds=5;
        long id = track.optLong("id");
        if (id==originalID) { heardSeed=track; return; }
        if (id<=0 || id==lastHeard) return;
        lastHeard=id;
        heard.removeIf(row -> row.optLong("id")==id);
        heard.add(track);
        if (heard.size()>120) heard.remove(0);
    }

    void unavailable(JSONObject track) {
        if (track==null) return;
        long id=track.optLong("id");
        if (id==lastHeard) lastHeard=0;
        if (id==originalID) heardSeed=null;
        heard.removeIf(item -> item.optLong("id")==id);
    }

    boolean replayable(JSONObject track) {
        return ratings.containsKey(track.optLong("id")) && eligible(track);
    }

    void rejectSeedIfCurrent(JSONObject track) {
        if (track.optLong("id")==originalID) rejectedSeed=true;
    }

    JSONObject replaySeed(JSONObject current) {
        return heard.isEmpty() || rejectedSeed || (current!=null && current.optLong("id")==originalID) ? null : heardSeed;
    }

    List<JSONObject> history() { return new ArrayList<>(heard); }

    private List<JSONObject> qqCandidates(QQMusicAuth qq, List<JSONObject> recent) throws Exception {
        if (!checkedQQ) {
            checkedQQ=true;
            List<String> names=PlaybackSources.artistNames(new JSONObject(seedJSON));
            String query=title+" "+(names.isEmpty()?"":names.get(0));
            JSONArray lists=qq.search(query,1000,3).getJSONObject("result").getJSONArray("playlists");
            HashSet<String> checked=new HashSet<>();
            HashMap<Long,Integer> counts=new HashMap<>();
            HashMap<Long,JSONObject> songs=new HashMap<>();
            for (int i=0;i<Math.min(3,lists.length());i++) {
                String id=lists.getJSONObject(i).optString("id");
                if (id.isEmpty() || !checked.add(id)) continue;
                JSONArray rows;
                try { rows=qq.fetchPlaylistDetail(id,"",true).getJSONObject("playlist").getJSONArray("tracks"); }
                catch (Exception ignored) { continue; }
                boolean contains=false;
                JSONObject seed=new JSONObject(seedJSON);
                for (int j=0;j<rows.length();j++) {
                    JSONObject track=rows.optJSONObject(j);
                    if (track!=null && PlaybackSources.matches(seed,track) && edition(track.optString("name"))==edition(title)) {
                        contains=true;break;
                    }
                }
                if (!contains) continue;
                HashSet<Long> unique=new HashSet<>();
                for (int j=0;j<Math.min(500,rows.length());j++) {
                    JSONObject track=rows.optJSONObject(j);
                    if (track==null || !unique.add(track.optLong("id"))) continue;
                    counts.merge(track.optLong("id"),1,Integer::sum);
                    songs.put(track.optLong("id"),track);
                }
            }
            for (long id:counts.keySet()) if (counts.get(id)>=2) qqPool.add(songs.get(id));
            Collections.shuffle(qqPool,random);
        }
        JSONArray rows=new JSONArray();
        while (rows.length()<32 && !qqPool.isEmpty()) rows.put(qqPool.remove(qqPool.size()-1));
        return rank(rows,new HashMap<>(),83,recent,10);
    }

    List<JSONObject> nextBatch(MusicApi api, QQMusicAuth qq, List<JSONObject> history,int queued,
                               java.io.File lyrics,java.io.File downloads) throws Exception {
        pending=queued;
        history.removeIf(item -> !replayable(item));
        recentHistory=history;
        lyricDir=lyrics;
        offlineDir=downloads;
        if (!checkedReference) {
            try { reference = resolve(api); checkedReference = true; }
            catch (Exception unavailable) { /* Artist lookup can still work. */ }
        }
        List<JSONObject> recent = history.subList(Math.max(0,history.size()-6),history.size());
        if (pending>0 && (!checkedQQ || !qqPool.isEmpty())) {
            try {
                List<JSONObject> batch=qqCandidates(qq,recent);
                if (!batch.isEmpty()) return batch;
            } catch(Exception ignored) {}
        }
        List<Long> anchors = new ArrayList<>();
        if (reference!=null) anchors.add(reference.getLong("id"));
        for (int i=history.size()-1;i>=Math.max(0,history.size()-12);i--) {
            JSONObject track=history.get(i);
            if ("netease".equals(PlaybackSources.originalPlatform(track))) anchors.add(track.getLong("id"));
        }
        if (!anchors.isEmpty()) {
            try {
                List<JSONObject> batch=discover(api,recent,anchors);
                if (!batch.isEmpty()) return batch;
            } catch (Exception unavailable) { /* Try other recordings by credited artists below. */ }
        }
        List<JSONObject> artistSongs=artistBatch(api,qq,recent);
        if (!artistSongs.isEmpty()) return artistSongs;
        return qqCandidates(qq,recent);
    }

    private List<JSONObject> artistBatch(MusicApi api, QQMusicAuth qq, List<JSONObject> recent) throws Exception {
        java.util.LinkedHashSet<String> artists = new java.util.LinkedHashSet<>(PlaybackSources.artistNames(new JSONObject(seedJSON)));
        for (int i=recent.size()-1;i>=0;i--) artists.addAll(PlaybackSources.artistNames(recent.get(i)));
        boolean responded=false;
        int attempts=0;
        for (String artist : artists) {
            if (++attempts>3) break;
            for (boolean fromQQ : new boolean[]{artistPage%2!=0,artistPage%2==0}) {
                JSONObject result;
                try {
                    JSONObject response = fromQQ ? qq.search(artist,1,40) :
                            api.styleCatalog("/cloudsearch/pc",new JSONObject().put("s",artist).put("type",1)
                                    .put("limit",40).put("offset",artistPage*40).put("total",true));
                    result=response.optJSONObject("result");
                    responded=true;
                } catch (Exception unavailable) { continue; }
                JSONArray hits=result==null ? null : result.optJSONArray("songs");
                JSONArray matches=new JSONArray();
                for (int i=0;hits!=null && i<hits.length();i++) {
                    JSONObject row=hits.optJSONObject(i);
                    if (row!=null && PlaybackSources.artistNames(row).contains(artist)) matches.put(row);
                }
                List<JSONObject> batch=rank(matches,new HashMap<>(),PlaybackSources.artistNames(new JSONObject(seedJSON)).contains(artist)?74:48,recent,4);
                if (!batch.isEmpty()) return batch;
            }
        }
        if (recent.isEmpty()) checkedReference=false;
        artistPage=(artistPage+1)%4;
        if (!responded && !artists.isEmpty()) checkedReference=false;
        return new ArrayList<>();
    }

    private List<JSONObject> discover(MusicApi api,List<JSONObject> recent,List<Long> anchors) throws Exception {
        long seedID = reference==null ? originalID : reference.getLong("id");
        explored.retainAll(anchors);
        List<Long> queries = new ArrayList<>(anchors);
        queries.removeAll(explored);
        if (queries.isEmpty()) { queries.addAll(anchors); Collections.shuffle(queries,random); }
        Exception failure = null;
        for (Long anchor : queries.subList(0,Math.min(3,queries.size()))) {
            try {
                JSONArray rows = api.styleCatalog("/v1/discovery/simiSong", new JSONObject()
                        .put("songid",anchor).put("limit",30).put("offset",0)).optJSONArray("songs");
                explored.add(anchor);
                List<Long> ids = new ArrayList<>();
                for (int i=0; rows!=null && i<rows.length(); i++) {
                    JSONObject row = rows.optJSONObject(i);
                    if (row!=null && row.optLong("id")>0 && row.optLong("id")!=seedID
                            && !offeredIDs.contains(row.optLong("id"))) ids.add(row.optLong("id"));
                }
                if (ids.isEmpty()) continue;
                HashMap<Long,JSONObject> details;
                try { details = enrich(api,anchors,ids); }
                catch (Exception ignored) { details = new HashMap<>(); }
                List<JSONObject> batch = rank(rows,details,reference!=null && anchor==seedID ? 89 : 48,recent,26);
                if (!batch.isEmpty()) return batch;
            } catch (Exception e) { failure = e; }
        }
        for (int i=0;i<Math.min(3,anchors.size());i++) {
            if (relatedIDs.isEmpty()) {
                long anchor = anchors.get(playlistCursor++ % anchors.size());
                try { relatedIDs = cooccurrences(api,anchor); }
                catch (Exception e) { failure = e; continue; }
            }
            relatedIDs.removeIf(id -> id==seedID || offeredIDs.contains(id));
            if (relatedIDs.isEmpty()) continue;
            List<Long> ids = relatedIDs.subList(0,Math.min(30-pending,Math.min(16,relatedIDs.size())));
            HashMap<Long,JSONObject> details = enrich(api,anchors,ids);
            JSONArray rows = new JSONArray();
            for (Long id : ids) if (details.containsKey(id)) rows.put(details.get(id));
            ids.clear();
            List<JSONObject> batch = rank(rows,details,48,recent,26);
            if (!batch.isEmpty()) return batch;
        }
        if (failure!=null) throw failure;
        return new ArrayList<>();
    }

    private List<Long> cooccurrences(MusicApi api,long seedID) throws Exception {
        JSONArray lists = api.styleCatalog("/discovery/simiPlaylist",new JSONObject()
                .put("songid",seedID).put("limit",10).put("offset",0)).optJSONArray("playlists");
        HashSet<Long> checked = new HashSet<>();
        HashMap<String,Integer> tags=new HashMap<>();
        relatedTags.clear();
        HashMap<Long,Integer> counts = new HashMap<>();
        Exception failure = null;
        for (int i=0; lists!=null && i<Math.min(5,lists.length()); i++) {
            long pid = lists.getJSONObject(i).optLong("id");
            if (pid<=0 || !checked.add(pid)) continue;
            try {
                JSONObject playlist = api.styleCatalog("/v6/playlist/detail",new JSONObject()
                        .put("id",pid).put("n",10).put("s",0)).getJSONObject("playlist");
                JSONArray rows=playlist.getJSONArray("trackIds");
                HashSet<Long> ids = new HashSet<>();
                for (int j=0;j<rows.length();j++) ids.add(rows.getJSONObject(j).optLong("id"));
                if (!ids.remove(seedID)) continue;
                JSONArray labels=playlist.optJSONArray("tags");
                HashSet<String> distinct=new HashSet<>();
                for (int n=0;labels!=null && n<labels.length();n++) {
                    String tag=labels.optString(n);
                    if (distinct.add(tag)) tags.merge(tag,1,Integer::sum);
                }
                relatedTags.add(new TaggedList(ids,distinct));
                for (Long id : ids) if (id>0 && !offeredIDs.contains(id)) counts.merge(id,1,Integer::sum);
            } catch (Exception e) { failure = e; }
        }
        List<Long> matches = new ArrayList<>();
        for (Long id : counts.keySet()) if (counts.get(id)>=2) matches.add(id);
        if (reference!=null && reference.optLong("id")==seedID) {
            rootPlaylistIDs.clear();
            rootPlaylistIDs.addAll(matches);
            int g=1,m=1;
            for (String tag:tags.keySet()) {
                int count=tags.get(tag);
                if (count>g && tag.matches("流行|摇滚|民谣|电子|说唱|古典|爵士|乡村|古风")) {rootGenre=tag;g=count;}
                if (count>m && tag.matches("伤感|怀旧|治愈|快乐|兴奋|安静|抒情|浪漫|思念")) {rootMood=tag;m=count;}
            }
        }
        if (matches.isEmpty() && failure!=null) throw failure;
        Collections.shuffle(matches,random);
        matches.sort((a,b) -> Integer.compare(counts.get(b),counts.get(a)));
        return matches;
    }

    private HashMap<Long,JSONObject> enrich(MusicApi api,List<Long> anchors,List<Long> ids) throws Exception {
        JSONArray query = new JSONArray();
        for (Long id : anchors.subList(0,Math.min(7,anchors.size()))) query.put(new JSONObject().put("id",id));
        for (Long id : ids) query.put(new JSONObject().put("id",id));
        JSONArray songs = api.styleCatalog("/v3/song/detail",new JSONObject().put("c",query.toString())).getJSONArray("songs");
        HashMap<Long,JSONObject> details = new HashMap<>();
        for (int i=0;i<songs.length();i++) {
            JSONObject song = songs.optJSONObject(i);
            if (song != null) details.put(song.optLong("id"),song);
        }
        return details;
    }

    private double context(List<JSONObject> group, Profile candidate,long id,double fallback,boolean trusted) {
        double sum=0;
        int n=0;
        for (int i=group.size()-1;i>=Math.max(0,group.size()-40) && n<8;i--) {
            JSONObject row=group.get(i);
            long key=row.optLong("id");
            Rated rating=ratings.get(key);
            if (rating==null || (trusted && (rating.score()<80 || !eligible(row)))) continue;
            sum+=rating.profile().affinity(candidate,fallback,sounds.get(key),sounds.get(id));
            n++;
        }
        return n==0 ? fallback : sum/n;
    }

    private List<JSONObject> rank(JSONArray rows,HashMap<Long,JSONObject> details,double link,List<JSONObject> history,int limit) throws Exception {
        long seedID=reference==null?originalID:reference.getLong("id");
        List<JSONObject> batch=new ArrayList<>();
        JSONObject original=new JSONObject(seedJSON);
        if (reference!=null && details.containsKey(seedID)) seedMetadata=details.get(seedID);
        String mood=cachedMood(original);
        if (seedMetadata!=null) original=new JSONObject(seedMetadata.toString()).put("name",title);
        if (!mood.isEmpty()) original.put("mood",mood);
        else if (original.isNull("mood")) original.put("mood",rootMood);
        if (original.isNull("genre")) original.put("genre",rootGenre);
        Profile base=new Profile(original,null);
        root=base;
        limit=Math.min(limit,30-pending);
        List<Choice> pool = new ArrayList<>();
        for (int i=0;i<rows.length();i++) {
            JSONObject row = rows.optJSONObject(i);
            if (row==null || row.optLong("id")<=0 || row.optLong("id")==seedID || !row.isNull("pc")
                    || row.optLong("id")==originalID || offeredIDs.contains(row.optLong("id"))) continue;
            JSONObject detail = details.get(row.optLong("id"));
            if ((detail==null ? row : detail).optInt("originCoverType")==2
                    && (!details.containsKey(seedID) || details.get(seedID).optInt("originCoverType")!=2)) continue;
            long candidateID=row.optLong("id");
            String hint=cachedMood(row);
            if (!hint.isEmpty()) row.put("mood",hint);
            if (link==48 && "netease".equals(PlaybackSources.originalPlatform(row))) {
                HashSet<String> common=null;
                int matches=0;
                for (TaggedList list:relatedTags) if (list.ids().contains(candidateID)) {
                    if (common==null) common=new HashSet<>(list.tags());
                    else common.retainAll(list.tags());
                    matches++;
                }
                if (matches>=2 && common!=null) for (String tag:common) {
                    if (row.isNull("genre") && tag.matches("流行|摇滚|民谣|电子|说唱|古典|爵士|乡村|古风")) row.put("genre",tag);
                    if (row.isNull("mood") && tag.matches("伤感|怀旧|治愈|快乐|兴奋|安静|抒情|浪漫|思念")) row.put("mood",tag);
                }
            }
            Profile other=new Profile(row,detail);
            double evidence=link==48 && rootPlaylistIDs.contains(candidateID) && "netease".equals(PlaybackSources.originalPlatform(row))?84:link;
            double initial=base.affinity(other,evidence,sounds.get(originalID),sounds.get(candidateID));
            if (initial<70 || offeredTitles.contains(other.title)) continue;
            double score=.60*initial+.25*context(recentHistory,other,candidateID,initial,true)
                    +.15*context(history,other,candidateID,initial,false);
            if (score<70 || (score<75 && pending>=3) || (score<80 && pending>=10)) continue;
            double weight=Math.exp((score-75)/7)/(1+i/20.0);
            String origin = PlaybackSources.originalPlatform(row);
            JSONObject song = PlaybackService.Engine.radioSongMetadata(row,origin);
            song.remove("preferActiveOfficial");
            if (song.isNull("album")) song.put("album",song.optJSONObject("al"));
            pool.add(new Choice(song,other.artist,weight,other.title,new Rated(other,evidence,initial)));
        }
        List<String> recent = spacing;
        while (!pool.isEmpty() && batch.size()<limit) {
            boolean canSpace=false;
            for (Choice c:pool) if (!recent.contains(c.artist())) { canSpace=true;break; }
            double total = 0;
            for (Choice c : pool) total += c.adjusted(recent,canSpace);
            double draw = random.nextDouble()*total;
            int index=0;
            while (index<pool.size()-1 && (draw-=pool.get(index).adjusted(recent,canSpace))>=0) index++;
            Choice choice = pool.remove(index);
            long id=choice.song().getLong("id");
            if (offeredIDs.contains(id) || !offeredTitles.add(choice.title())) continue;
            ratings.put(id,choice.rating());
            offeredIDs.add(id);
            recentIDs.add(id);
            recentTitles.add(choice.title());
            if (recentIDs.size()>256) {
                Long expired=recentIDs.remove(0);
                offeredIDs.remove(expired);
                ratings.remove(expired);
                sounds.remove(expired);
                offeredTitles.remove(recentTitles.remove(0));
            }
            batch.add(choice.song());
            recent.add(choice.artist());
            if (recent.size()>5) recent.remove(0);
        }
        return batch;
    }

    private record Choice(JSONObject song, String artist, double weight, String title, Rated rating) {
        double adjusted(List<String> recent,boolean canSpace) { return canSpace && recent.contains(artist) ? 0 : weight; }
    }

    private static final String[] VERSIONS = {
        "\\b(?:dj|remix|mix)\\b|混音|电音版", "\\blive\\b|现场|演唱会", "\\bcover\\b|翻唱|翻自",
        "伴奏|纯音乐|\\binstrumental\\b", "加速|变速|倍速|sped up|slowed|慢速版"
    };
    static int edition(String name) {
        int flags=0;
        for(int i=0;i<VERSIONS.length;i++)
            if (Pattern.compile(VERSIONS[i]).matcher(name.toLowerCase(Locale.ROOT)).find()) flags |= 1<<i;
        return flags;
    }

    static final class Profile {
        final String title,artist,genre,mood,language,voice,script,arrangement;
        final int version;
        final double bpm,year,energy;

        Profile(JSONObject song, JSONObject detail) {
            String name = song.optString("name");
            title = name.toLowerCase(Locale.ROOT).replaceAll("[（(\\[【][^）)\\]】]*[）)\\]】]","")
                    .replaceAll("\\s*-\\s*(?:live|remaster(?:ed)?(?:\\s*\\d*)?|acoustic|ver\\.|version|专辑版|现场版|伴奏|纯音乐).*$","")
                    .replaceAll("[\\s\\p{P}\\p{S}]+","");
            List<String> names=PlaybackSources.artistNames(song);
            artist = names.isEmpty() ? "" : names.get(0).toLowerCase(Locale.ROOT).replace(" ","");
            version = edition(name);
            String text = name+String.join(" ",names);
            String found = "";
            for (String pattern : new String[]{"[ぁ-ヿ]","[가-힣]","[一-鿿]","[a-zA-Z]"}) {
                if (Pattern.compile(pattern).matcher(text).find()) { found=pattern; break; }
            }
            script=found;
            genre=tag(detail,song,"genre","style");
            mood=tag(detail,song,"mood","emotion");
            language=tag(detail,song,"language","lang");
            voice=tag(detail,song,"vocalType","voiceType");
            arrangement=tag(detail,song,"instrumentation","arrangement","instrument");
            energy=number(detail,song,"energy");
            bpm=number(detail,song,"bpm");
            double date=number(detail,song,"publishTime");
            year=date>0 ? 1970+date/31556952000.0 : number(detail,song,"year");
        }
        private static String tag(JSONObject detail,JSONObject song,String... keys) {
            for(String key:keys) for(JSONObject row:new JSONObject[]{detail,song}) {
                if(row==null)continue;
                JSONObject album=row.optJSONObject("al");
                if(album==null)album=row.optJSONObject("album");
                Object value=row.opt(key);
                if(value==null && album!=null)value=album.opt(key);
                if(value instanceof String s && !s.isEmpty())return s.toLowerCase(Locale.ROOT);
                if(value instanceof Number n && n.doubleValue()>0)return n.toString();
            }
            return "";
        }
        private static double number(JSONObject detail,JSONObject song,String key) {
            try{return Double.parseDouble(tag(detail,song,key));}catch(NumberFormatException e){return 0;}
        }
        static String lyricMood(String text) {
            String[][] groups={
                {"伤感","遗憾","失去","眼泪","悲伤","分手","心痛","难过","孤独","寂寞","泪水","goodbye","tears","broken heart"},
                {"思念","想念","思念","回忆","从前","曾经","往事","怀念","想你","miss you","memories"},
                {"快乐","快乐","开心","欢笑","微笑","幸福","甜蜜","happy","sunshine"},
                {"兴奋","狂欢","派对","舞池","跳舞","摇摆","沸腾","party","dance"}
            };
            String input=text.substring(0,Math.min(8000,text.length())).toLowerCase(Locale.ROOT);
            String result="";
            int best=1;
            for (String[] group:groups) {
                int count=0;
                for (int i=1;i<group.length;i++) if (input.contains(group[i])) count++;
                if (count>best) {best=count;result=group[0];}
                else if (count==best) result="";
            }
            return result;
        }

        private static int moodGroup(String value) {
            return switch(value) {
                case "伤感","思念","怀旧","安静","抒情","sad","calm" -> -1;
                case "兴奋","快乐","激昂","happy","energetic" -> 1;
                default -> 0;
            };
        }

        double affinity(Profile other,double link,Sound left,Sound right) {
            if (other.title.isEmpty() || other.title.equals(title) || version!=other.version) return 0;
            int relation=moodGroup(mood)*moodGroup(other.mood);
            if (relation<0) return 0;
            double sum=32*link,total=32,musical=0;
            if (!genre.isEmpty() && !other.genre.isEmpty()) {
                sum+=25*(genre.equals(other.genre)?100:5);total+=25;musical+=25;
            }
            if (!mood.isEmpty() && !other.mood.isEmpty()) {
                sum+=20*(mood.equals(other.mood)?100:relation>0?85:35);total+=20;musical+=20;
            }
            double a=left!=null && left.bpm()>0?left.bpm():bpm;
            double b=right!=null && right.bpm()>0?right.bpm():other.bpm;
            boolean tempoConflict=a>0 && b>0 && Math.abs(a-b)>=40;
            if (a>0 && b>0) {sum+=15*Math.max(0,100-Math.abs(a-b)*2.5);total+=15;musical+=15;}
            a=left!=null && left.energy()>0?left.energy():energy;
            b=right!=null && right.energy()>0?right.energy():other.energy;
            if (tempoConflict && a>0 && b>0 && Math.abs(a-b)>=.35) return 0;
            if (a>0 && b>0) {sum+=10*Math.max(0,100-Math.abs(a-b)*200);total+=10;musical+=10;}
            if (!arrangement.isEmpty() && !other.arrangement.isEmpty()) {
                sum+=10*(arrangement.equals(other.arrangement)?100:25);total+=10;musical+=10;
            }
            if (!language.isEmpty() && !other.language.isEmpty()) {
                sum+=10*(language.equals(other.language)?100:10);total+=10;
            } else if (!script.isEmpty() && !other.script.isEmpty()) {
                sum+=3*(script.equals(other.script)?85:25);total+=3;
            }
            if (year>0 && other.year>0) {sum+=5*Math.max(0,100-Math.abs(year-other.year)*4);total+=5;}
            if (!voice.isEmpty() && !other.voice.isEmpty()) {sum+=5*(voice.equals(other.voice)?100:35);total+=5;}
            if (link<70 && musical<30) return 0;
            return sum/total;
        }
    }
}
