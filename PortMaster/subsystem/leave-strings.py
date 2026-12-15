#!/usr/bin/env python3
"""Compile the native leave menu's Android resource strings; no framework needed."""
import argparse,json,re,xml.etree.ElementTree as ET
from pathlib import Path
p=argparse.ArgumentParser();p.add_argument('--out',required=True);p.add_argument('resources',nargs='+');a=p.parse_args()
keys=['native_leave_title','native_leave_android','native_leave_power_off','native_leave_countdown','native_leave_controls'];locales={}
for path in sorted(map(Path,a.resources)):
    folder=path.parent.name
    if folder=='values':locale='en'
    elif folder.startswith('values-'):
        locale=folder[7:].replace('-r','-').replace('b+','').replace('+','-')
        if not re.fullmatch(r'[A-Za-z]{2,3}(?:-[A-Za-z0-9]+)*',locale):continue
    else:continue
    for item in ET.parse(path).getroot():
        key=item.get('name')
        if item.tag=='string' and key in keys:
            text=''.join(item.itertext()).replace("\\'","'").replace('\\"','"')
            locales.setdefault(locale,{})[key]=text
base=locales.get('en',{})
if set(base)!=set(keys):raise SystemExit('Missing default native leave strings')
rows=[]
for locale,values in sorted(locales.items(),key=lambda x:(x[0]!='en',x[0])):
    fields=[locale]
    for key in keys:
        text=values.get(key,base[key])
        marker='%1$s' if key=='native_leave_title' else '%1$d' if key=='native_leave_countdown' else None
        if marker:
            if text.count(marker)!=1 or '%' in text.replace(marker,''):raise SystemExit('Invalid native format '+locale+':'+key)
            text=text.replace(marker,'%s' if marker.endswith('s') else '%d')
        elif '%' in text:raise SystemExit('Unexpected native format '+locale+':'+key)
        fields.append(text)
    rows.append('{'+','.join(json.dumps(s,ensure_ascii=False) for s in fields)+'}')
out='''#ifndef ANDR36OID_LEAVE_STRINGS_H
#define ANDR36OID_LEAVE_STRINGS_H
struct leave_strings {const char *locale,*title,*android,*power,*countdown,*controls;};
static const struct leave_strings leave_translations[]={
'''+',\n'.join(rows)+'\n};\n#endif\n'
Path(a.out).write_text(out)
