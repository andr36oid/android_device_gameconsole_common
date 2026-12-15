package org.andr36oid.subsystemsetup;

import java.io.File;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.LinkedHashMap;
import java.util.Map;

/** Fresh root-published snapshot. This never authorizes a privileged action. */
final class BackgroundContainerStatus {
    final String id, state, init, network, address, error;
    final boolean fresh, autostart, pidsEnforced;
    final int memoryMb, cpuShares, pidsLimit, cpuPercent;
    private BackgroundContainerStatus(String wanted) {
        id=wanted; state="unknown"; init=""; network="none"; address=""; error="";
        fresh=false; autostart=false; pidsEnforced=false; memoryMb=256; cpuShares=256; pidsLimit=256; cpuPercent=50;
    }
    static BackgroundContainerStatus unknown(String id) { return new BackgroundContainerStatus(id); }
    private BackgroundContainerStatus(Map<String,String> fields) {
        id=fields.get("id"); state=fields.get("status"); init=fields.getOrDefault("init", "");
        network=fields.get("network"); address=fields.getOrDefault("address", "");
        error=fields.getOrDefault("error", ""); fresh=true;
        autostart="1".equals(fields.get("autostart")); pidsEnforced="1".equals(fields.get("pids_enforced"));
        memoryMb=(int) number(fields.get("memory_mb")); cpuShares=(int) number(fields.get("cpu_shares"));
        pidsLimit=(int) number(fields.get("pids_limit"));
        cpuPercent=(int) number(fields.getOrDefault("cpu_percent", "50"));
    }
    boolean busy() { return fresh && ("running".equals(state)||"starting".equals(state)||"stopping".equals(state)||"orphaned".equals(state)); }
    boolean shellAvailable() { return fresh && "running".equals(state); }
    static BackgroundContainerStatus read(File file,String id,String boot,long elapsedMs) {
        try {
            if (!file.isFile()||file.length()>16384||file.length()==0) return unknown(id);
            byte[] bytes=Files.readAllBytes(file.toPath());
            if(bytes.length>16384) return unknown(id);
            String text=StandardCharsets.UTF_8.newDecoder().decode(java.nio.ByteBuffer.wrap(bytes)).toString();
            return parse(text,id,boot,elapsedMs);
        } catch(IOException|RuntimeException error) { return unknown(id); }
    }
    static BackgroundContainerStatus parse(String text,String id,String boot,long elapsedMs) {
        if(id==null||!id.matches("[0-9a-f]{64}")||text==null||text.length()>16384) return unknown(id);
        try {
            Map<String,String> fields=new LinkedHashMap<>();
            for(String line:text.split("\n",-1)) {
                if(line.isEmpty()) continue;
                int at=line.indexOf('='); if(at<=0) return unknown(id);
                String key=line.substring(0,at),value=line.substring(at+1);
                if(!key.matches("[a-z][a-z0-9_]*")||value.indexOf('\0')>=0||value.indexOf('\r')>=0||fields.put(key,value)!=null) return unknown(id);
            }
            if(!"1".equals(fields.get("format"))||!id.equals(fields.get("id"))||boot==null||!boot.equals(fields.get("boot"))||!boot.matches("[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")) return unknown(id);
            long observed=number(fields.get("observed_elapsed_ms"));
            if(elapsedMs<observed||(!"stopped".equals(fields.get("status"))&&elapsedMs-observed>10000)) return unknown(id);
            String state=fields.get("status"), network=fields.get("network");
            if(state==null||!state.matches("stopped|starting|running|stopping|orphaned|failed|unknown")||network==null||!network.matches("host|nat|none")) return unknown(id);
            if(!bit(fields.get("autostart"))||!bit(fields.get("pids_enforced"))) return unknown(id);
            long memory=number(fields.get("memory_mb")),cpu=number(fields.get("cpu_shares")),pids=number(fields.get("pids_limit"));
            if(memory<16||memory>768||cpu<2||cpu>10240||pids<1||pids>2048) return unknown(id);
            long percent=number(fields.getOrDefault("cpu_percent", "50"));
            if(percent!=10&&percent!=25&&percent!=50&&percent!=100&&percent!=200)return unknown(id);
            if(state.matches("starting|running|stopping|orphaned")) {
                if(number(fields.get("pid"))<=1||number(fields.get("process_start"))==0) return unknown(id);
                if(!"orphaned".equals(state)&&(number(fields.get("supervisor"))<=1||number(fields.get("supervisor_start"))==0)) return unknown(id);
            }
            String address=fields.getOrDefault("address","");
            if(!address.isEmpty()&&!ipv4(address)) return unknown(id);
            return new BackgroundContainerStatus(fields);
        } catch(RuntimeException error) { return unknown(id); }
    }
    private static boolean ipv4(String value) {
        String[] parts=value.split("\\.",-1); if(parts.length!=4) return false;
        for(String part:parts) { if(!part.matches("[0-9]{1,3}")||Integer.parseInt(part)>255) return false; }
        return true;
    }
    private static boolean bit(String value) { return "0".equals(value)||"1".equals(value); }
    private static long number(String value) {
        if(value==null||!value.matches("[0-9]{1,19}")) throw new IllegalArgumentException("number");
        long result=Long.parseLong(value); if(result<0) throw new IllegalArgumentException("number"); return result;
    }
}
