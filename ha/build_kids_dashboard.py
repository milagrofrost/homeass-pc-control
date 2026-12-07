import json
def press(e, confirm=None):
    a={"action":"perform-action","perform_action":"button.press","target":{"entity_id":e}}
    if confirm: a["confirmation"]={"text":confirm}
    return a
def tile(e,name,cols=6,icon=None,vertical=False,tap=None,color=None):
    t={"type":"tile","entity":e,"name":name,"grid_options":{"columns":cols}}
    if icon: t["icon"]=icon
    if vertical: t["vertical"]=True; t["grid_options"]["rows"]=2
    if tap: t["tap_action"]=tap; t["icon_tap_action"]=tap
    if color: t["color"]=color
    return t
def btn(pc,key,name,icon,confirm=None,color=None):
    e=f"button.{pc}_{key}"
    return tile(e,name,3,icon,True,press(e,confirm),color)
def head(text,icon,sub=False,badges=None):
    h={"type":"heading","heading":text,"icon":icon,"heading_style":"subtitle" if sub else "title"}
    if badges: h["badges"]=[{"type":"entity","entity":b,"show_state":True,"show_icon":True} for b in badges]
    return h
def view(kid,pc,path):
    P=lambda k:f"{k.split('.')[0]}.{pc}_{k.split('.')[1]}"
    overview={"type":"grid","cards":[
        head(f"{kid}'s PC ({pc})","mdi:account-circle",badges=[P("sensor.session_state")]),
        tile(P("sensor.session_state"),"Session"),
        tile(P("binary_sensor.playing"),"Playing now",color="green"),
        tile(P("sensor.playing_today"),"Playing today",4,vertical=True),
        tile(P("sensor.active_today"),"Active today",4,vertical=True),
        tile(P("sensor.unlocked_today"),"Unlocked today",4,vertical=True),
        tile(P("sensor.input_idle"),"Input idle"),
        tile(P("event.session_event"),"Last lock/unlock"),
        head("Controls","mdi:gesture-tap-button",sub=True),
        btn(pc,"wake","Wake","mdi:power",color="green"),
        btn(pc,"lock","Lock","mdi:lock",f"Lock {pc}? {kid} will need to sign in again.",color="amber"),
        btn(pc,"sleep","Sleep","mdi:power-sleep",f"Put {pc} to sleep now?",color="blue"),
        btn(pc,"restart","Restart","mdi:restart",f"Restart {pc}? Anyone using it gets a 60-second warning, then it restarts.",color="red"),
    ]}
    fortnite={"type":"grid","cards":[
        head("Fortnite","mdi:gamepad-variant",badges=[P("binary_sensor.fortnite_update_pending")]),
        tile(P("sensor.fortnite_version"),"Installed"),
        tile("sensor.fortnite_latest_version","Latest release"),
        tile(P("binary_sensor.fortnite_update_pending"),"Update pending"),
        tile(P("sensor.fortnite_update_seen"),"Last update seen"),
        tile(P("binary_sensor.update_window"),"Update window"),
        tile(P("button.run_update_window_now"),"Run update now",6,"mdi:download-circle",
             tap=press(P("button.run_update_window_now"),f"Start the update window on {pc} now? If {kid}'s screen is locked, Fortnite closes so it can update.")),
    ]}
    windows={"type":"grid","cards":[
        head("Windows Update","mdi:microsoft-windows",badges=[P("binary_sensor.restart_required")]),
        tile(P("sensor.windows_update"),"Status"),
        tile(P("sensor.windows_updates_pending"),"Pending"),
        tile(P("binary_sensor.restart_required"),"Restart required"),
        tile(P("sensor.windows_update_last_run"),"Last run"),
        tile(P("sensor.windows_updates_installed_last_run"),"Installed last run"),
        tile(P("button.run_windows_update_now"),"Run Windows Update",6,"mdi:microsoft-windows",
             tap=press(P("button.run_windows_update_now"),f"Download and install Windows updates on {pc} now? It won't restart by itself.")),
        {"type":"markdown","grid_options":{"columns":12},
         "content":"Nightly: Fortnite window **03:00–05:00**, Windows updates **04:00**, restart if needed **04:45** (only if the screen isn't unlocked). Drivers are skipped."},
    ]}
    system={"type":"grid","cards":[
        head("System","mdi:desktop-tower-monitor"),
        tile(P("sensor.cpu_load"),"CPU",4,vertical=True),
        tile(P("sensor.memory_used"),"Memory",4,vertical=True),
        tile(P("sensor.disk_c_used"),"Disk C",4,vertical=True),
        tile(P("sensor.disk_c_free"),"Disk free"),
        tile(P("sensor.uptime"),"Uptime"),
        {"type":"history-graph","title":"Last 24 hours","hours_to_show":24,"grid_options":{"columns":12},
         "entities":[{"entity":P("binary_sensor.screen_unlocked"),"name":"Unlocked"},
                     {"entity":P("binary_sensor.in_use"),"name":"In use"},
                     {"entity":P("binary_sensor.game_running"),"name":"Game running"},
                     {"entity":P("binary_sensor.playing"),"name":"Playing"}]},
    ]}
    return {"title":kid,"path":path,"icon":"mdi:account","type":"sections","max_columns":4,
            "badges":[{"type":"entity","entity":P("binary_sensor.playing"),"show_state":True},
                      {"type":"entity","entity":P("sensor.playing_today"),"show_state":True},
                      {"type":"entity","entity":P("binary_sensor.fortnite_update_pending"),"show_state":True},
                      {"type":"entity","entity":P("sensor.windows_updates_pending"),"show_state":True}],
            "sections":[overview,fortnite,windows,system]}
cfg={"title":"Kids PCs","views":[view("Kid A","battlenet","kid-a"),view("Kid B","envy","kid-b")]}
json.dump(cfg,open('kids_dash.json','w'),indent=1)
# every entity referenced must exist
ents=set()
def walk(o):
    if isinstance(o,dict):
        for k,v in o.items():
            if k=="entity" and isinstance(v,str): ents.add(v)
            walk(v)
    elif isinstance(o,list): [walk(x) for x in o]
walk(cfg); print(len(ents),"entities referenced")
json.dump(sorted(ents),open('kids_dash_ents.json','w'))
