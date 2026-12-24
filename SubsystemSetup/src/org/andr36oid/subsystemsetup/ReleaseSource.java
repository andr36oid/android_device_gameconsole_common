package org.andr36oid.subsystemsetup;

/** Public distribution sources. Release metadata remains authoritative. */
enum ReleaseSource {
    DARKOS("darkos","dArkOS","andr36oid/dArkOS-erofs"),
    DARKOSRE("darkosre","dArkOSRE","andr36oid/dArkOSRE-erofs"),
    DARKOSEN("darkosen","dArkOSen","andr36oid/dArkOSen-erofs"),
    ARKOS4CLONE("arkos4clone","ArkOS4Clone","andr36oid/arkos4clone-erofs"),
    DARKOS4CLONE("darkos4clone","dArkOS4Clone","andr36oid/arkos4clone-erofs"),
    ARKOS("arkos","ArkOS","andr36oid/ArkOS-erofs"),
    MUSTARDOS("mustardos","MustardOS","andr36oid/MustardOS-erofs"),
    DEBIAN("debian","Debian","andr36oid/debian-erofs");
    final String system,label,repository,downloads;
    ReleaseSource(String system,String label,String repository){this.system=system;this.label=label;this.repository=repository;this.downloads="https://github.com/"+repository+"/releases/download/";}
    static ReleaseSource forSystem(String system){for(ReleaseSource source:values())if(source.system.equalsIgnoreCase(system))return source;return null;}
    static boolean explicitDefaultOnly(String system){return "arkos".equals(system)||"arkos4clone".equals(system)||"mustardos".equals(system);}
    static String label(String system){if("davos".equals(system))return "DavOS";ReleaseSource source=forSystem(system);return source==null?("openwrt".equals(system)?"OpenWrt":system):source.label;}
}
