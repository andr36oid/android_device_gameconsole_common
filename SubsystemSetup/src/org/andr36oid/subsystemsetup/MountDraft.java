package org.andr36oid.subsystemsetup;

import android.content.res.Resources;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

/** Main-thread editor state. Only explicit rules enter a request, in their original order. */
final class MountDraft {
    static final String PRIMARY="/roms", SECONDARY="/roms2";
    static final int CHANGED=R.string.games_changed;
    private final Resources res;
    private JSONArray rules=new JSONArray(), inventory=new JSONArray(), resolved=new JSONArray();
    private String saved="[]", savedList, problems="", previous="", summary;
    String revision="";

    MountDraft(Resources res) {
        this.res=res;
        savedList=res.getString(R.string.games_automatic);
        summary=res.getString(R.string.subsystem_checking);
    }

    // Copy only the three wire fields, in a fixed order for comparison. Missing rules
    // are not equivalent to a successful read of an empty array.
    private static JSONArray copy(JSONArray input) throws JSONException {
        JSONArray result=new JSONArray();
        for(int i=0;i<input.length();i++) {
            JSONObject item=input.getJSONObject(i);
            if(!(item.opt("cardId") instanceof String)||!(item.opt("folder") instanceof String)
                    ||!(item.opt("target") instanceof String))throw new JSONException("Invalid rule");
            result.put(rule(item.getString("cardId"),item.getString("folder"),item.getString("target")));
        }
        return result;
    }

    private static JSONObject rule(String id,String folder,String target) {
        try {return new JSONObject().put("cardId",id).put("folder",folder).put("target",target);}
        catch(JSONException impossible){throw new AssertionError(impossible);}
    }

    /** The worker never observes later edits. Individual rule objects are replaced, never mutated. */
    JSONArray snapshot() {
        JSONArray result=new JSONArray();
        for(int i=0;i<rules.length();i++)result.put(rules.optJSONObject(i));
        return result;
    }
    void restore(String draft) {
        try {rules=copy(new JSONArray(draft));}
        catch(JSONException ignored) {return;}
    }
    void edit(int index,String id,String folder,String target) {
        if(index<0)rules.put(rule(id,folder,target));
        else try {rules.put(index,rule(id,folder,target));}
        catch(JSONException impossible){throw new AssertionError(impossible);}
    }
    void clear() {rules=new JSONArray();}
    void remove(int index) {if(index>=0)rules.remove(index);}
    int size() {return rules.length();}
    String target(int index) {return rules.optJSONObject(index).optString("target");}
    boolean dirty() {return !rules.toString().equals(saved);}
    String summary() {return summary;}
    String savedList() {return savedList;}
    String issues() {return problems;}
    String lastStart() {return previous;}

    boolean read(JSONObject reply,boolean keep) {
        String status=reply.optString("status");
        if(!"ok".equals(status)&&!"invalid".equals(status)&&!"saved".equals(status))return false;
        JSONArray list=reply.optJSONArray("rules");
        if(list==null||!(reply.opt("revision") instanceof String)||reply.optString("revision").isEmpty())return false;
        try {list=copy(list);}catch(JSONException malformed){return false;}
        revision=reply.optString("revision");
        saved=list.toString();
        if(!keep)rules=list;
        summary="invalid".equals(status)||nonempty(reply.optJSONArray("issues"))?res.getString(R.string.games_attention):
                list.length()==0?res.getString(R.string.games_automatic):
                res.getQuantityString(R.plurals.games_custom,list.length(),list.length());
        preview(reply);
        StringBuilder lines=new StringBuilder();
        for(int i=0;i<list.length();i++) {
            JSONObject item=list.optJSONObject(i);
            String id=item.optString("cardId");
            JSONObject card=find(inventory,"cardId",id);
            if(i>0)lines.append('\n');
            lines.append(line(title(item.optString("target")),
                    (card==null?id:label(card))+"/"+item.optString("folder")));
        }
        savedList=list.length()==0?res.getString(R.string.games_automatic):lines.toString();
        if(keep&&dirty())problems=""; // The read describes the saved list. Preview the retained draft next.
        return true;
    }
    boolean saved(JSONObject reply) {
        return "saved".equals(reply.optString("status"))&&read(reply,false);
    }
    static boolean reread(JSONObject reply) {
        String status=reply.optString("status");
        return "stale".equals(status)||"io".equals(status);
    }
    void preview(JSONObject reply) {
        if(reply.optJSONArray("cards")!=null)inventory=reply.optJSONArray("cards");
        if(reply.optJSONArray("resolved")!=null)resolved=reply.optJSONArray("resolved");
        JSONObject failure=reply.optJSONObject("lastFailure");
        previous=failure==null?"":res.getString(R.string.games_last_start,reason(failure.optString("reason")));
        JSONArray issues=reply.optJSONArray("issues");
        problems="";
        if(nonempty(issues)) {
            StringBuilder lines=new StringBuilder();
            for(int i=0;i<issues.length();i++) {
                JSONObject issue=issues.optJSONObject(i);
                if(issue==null)continue;
                int index=issueIndex(issue);
                if(lines.length()>0)lines.append('\n');
                String why=reason(issue.optString("reason"));
                lines.append(index>=0&&index<size()?line(title(target(index)),why):why);
            }
            problems=lines.toString();
        } else if("invalid".equals(reply.optString("status")))problems=error(reply);
    }

    static int issueIndex(JSONObject issue) {return issue.optInt("row")-1;}
    private static boolean nonempty(JSONArray list) {return list!=null&&list.length()>0;}
    int index(String target) {
        for(int i=0;i<size();i++)if(target.equals(target(i)))return i;
        return -1;
    }
    private static JSONObject find(JSONArray list,String key,String value) {
        for(int i=0;i<list.length();i++) {
            JSONObject item=list.optJSONObject(i);
            if(item!=null&&value.equalsIgnoreCase(item.optString(key)))return item;
        }
        return null;
    }
    private String line(String name,String value) {return res.getString(R.string.games_line,name,value);}
    String title(String target) {
        if(PRIMARY.equals(target))return res.getString(R.string.games_folder_primary);
        if(SECONDARY.equals(target))return res.getString(R.string.games_folder_secondary);
        return target;
    }
    String subtitle(int index,String target) {
        JSONObject item=index<0?find(resolved,"target",target):rules.optJSONObject(index);
        if(item==null||index<0&&!item.optBoolean("automatic"))
            return res.getString(SECONDARY.equals(target)?R.string.games_none_second:R.string.games_unavailable);
        String id=item.optString("cardId");
        JSONObject card=find(inventory,"cardId",id);
        String label=card==null?id:label(card);
        if(card==null||!card.optBoolean("available"))return res.getString(R.string.games_missing,label);
        return index<0?res.getString(R.string.games_card_automatic,label):label+"/"+item.optString("folder");
    }
    List<String> targets() {
        List<String> choices=new ArrayList<>();
        for(int i=3;i<=99&&choices.size()<5;i++) {
            String path="/roms"+i;
            if(index(path)<0&&find(resolved,"target",path)==null)choices.add(path);
        }
        return choices;
    }
    List<JSONObject> cards() {
        List<JSONObject> choices=new ArrayList<>();
        for(int i=0;i<inventory.length();i++) {
            JSONObject card=inventory.optJSONObject(i);
            if(card!=null&&card.optBoolean("available")&&card.optBoolean("selectable"))choices.add(card);
        }
        return choices;
    }
    String label(JSONObject card) {
        String label=card.optString("label");
        if(!label.isEmpty())return label;
        // The console's own storage has a fixed ID, which doubles as its name on screen.
        String id=card.optString("cardId");
        return "internal".equals(id)?res.getString(R.string.games_type_internal):id;
    }
    String cardText(JSONObject card) {
        long bytes=card.optLong("capacity");
        String type=card.optString("type");
        if("usb".equals(type)||"sd".equals(type))type=type.toUpperCase(Locale.US);
        else if("internal".equals(type))type=res.getString(R.string.games_type_internal);
        else if("other".equals(type))type=res.getString(R.string.games_type_other);
        String text=bytes>0?res.getString(R.string.games_card_info_size,label(card),type,
                String.format(Locale.US,"%.1f",bytes/1e9)):res.getString(R.string.games_card_info,label(card),type);
        return card.optBoolean("readOnly")?res.getString(R.string.games_card_read_only,text):text;
    }
    static List<String> folders(JSONObject reply) {
        List<String> names=new ArrayList<>();
        JSONArray entries=reply.optJSONArray("folders");
        if(entries!=null)for(int i=0;i<entries.length();i++)names.add(entries.optString(i));
        return names;
    }
    String error(JSONObject reply) {
        switch(reply.optString("status")) {
            case "busy":return res.getString(R.string.games_busy);
            case "stale":return res.getString(CHANGED);
            case "invalid":
                JSONArray issues=reply.optJSONArray("issues");
                if(nonempty(issues)&&issues.optJSONObject(0)!=null)return reason(issues.optJSONObject(0).optString("reason"));
                return res.getString(R.string.games_check_paths);
            default:return reason("io");
        }
    }
    String reason(String code) {
        switch(code) {
            case "missing_card":return res.getString(R.string.games_reason_missing_card);
            case "ambiguous_card":return res.getString(R.string.games_reason_ambiguous_card);
            case "invalid_card":return res.getString(R.string.games_reason_invalid_card);
            case "invalid_folder":case "missing_folder":return res.getString(R.string.games_reason_folder);
            case "unsafe_target":return res.getString(R.string.games_reason_reserved);
            case "duplicate_target":return res.getString(R.string.games_reason_duplicate);
            case "overlap":return res.getString(R.string.games_reason_overlap);
            case "missing_parent":case "missing_target":return res.getString(R.string.games_reason_missing_folder);
            case "recursive_bind":return res.getString(R.string.games_reason_inside_itself);
            case "too_many":return res.getString(R.string.games_reason_too_many);
            case "invalid_settings":return res.getString(R.string.games_reason_settings);
            case "storage_unavailable":return res.getString(R.string.games_reason_not_ready);
            case "mount_failed":return res.getString(R.string.games_reason_mount);
            case "io":return res.getString(R.string.games_reason_io);
            default:return res.getString(R.string.games_check_list);
        }
    }
}
