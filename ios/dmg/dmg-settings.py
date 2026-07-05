# dmgbuild settings for the Eleven install DMG. Icon coordinates match
# background.tiff (see genbg.py): the app icon and Applications sit either side
# of the "1 … 10 →" count, on the same line at y=208. APP_PATH and BG_TIFF are
# exported by ios/release-mac.sh.
import os

app = os.environ["APP_PATH"]
appname = os.path.basename(app)   # "Eleven.app"

format = "UDZO"                    # compressed, read-only
files = [app]
symlinks = {"Applications": "/Applications"}
background = os.environ["BG_TIFF"]

# ((window x, y), (width, height)) — width/height match the background.
window_rect = ((240, 140), (640, 400))
default_view = "icon-view"
icon_size = 128
text_size = 13
icon_locations = {
    appname: (160, 208),
    "Applications": (480, 208),
}

# Clean, chrome-free install window.
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
