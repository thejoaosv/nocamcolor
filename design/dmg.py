# dmgbuild layout for NoCamColor.dmg (used by release.sh): app on the left, Applications on the right, arrow between
import os.path
app = defines.get("app", "NoCam Color.app")      # paths are relative to the project folder, where release.sh runs
files = [app]
symlinks = {"Applications": "/Applications"}
icon_locations = {os.path.basename(app): (150, 178), "Applications": (390, 178)}   # must match dmg-background.swift
background = "design/dmg-background.tiff"       # 1x + 2x, drawn by dmg-background.swift
window_rect = ((240, 240), (540, 392))          # 360 of background + the 32pt title bar
icon_size = 112
text_size = 13
show_status_bar = show_tab_view = show_toolbar = show_pathbar = show_sidebar = False
default_view = "icon-view"
format = "UDZO"
filesystem = "HFS+"
