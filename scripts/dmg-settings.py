# dmgbuild settings for Bloodcast.dmg: Bloodcast.app and an Applications symlink over the
# Retina background in assets/dmg, which draws the Blood crimson header and arrow between them.

app = defines["app"]  # noqa: F821 (dmgbuild provides `defines`)
background = defines["background"]  # noqa: F821
icon = defines["icon"]  # noqa: F821

files = [app]
symlinks = {"Applications": "/Applications"}
# Let Finder choose how to display the extension. Setting it here writes
# com.apple.FinderInfo onto the signed app and breaks strict verification.

format = "ULFO"
filesystem = "HFS+"

# Height includes the 32 pt title bar so all 400 pt of the background render cleanly.
window_rect = ((200, 160), (640, 432))
default_view = "icon-view"
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
show_icon_preview = False
include_icon_view_settings = True
arrange_by = None
icon_size = 96
text_size = 13
label_pos = "bottom"
icon_locations = {"Bloodcast.app": (190, 265), "Applications": (450, 265)}
