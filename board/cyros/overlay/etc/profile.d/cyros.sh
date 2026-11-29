# Open the CyrOS menu when logging in on a console, if enabled in
# /etc/cyros/cyros.conf (MENU_ON_LOGIN=yes). Exit the menu with 0 to
# get a shell.
if [ -z "$CYROS_MENU_STARTED" ] && [ -t 0 ]; then
    MENU_ON_LOGIN=yes
    [ -r /etc/cyros/cyros.conf ] && . /etc/cyros/cyros.conf
    if [ "$MENU_ON_LOGIN" = yes ]; then
        export CYROS_MENU_STARTED=1
        cyros-menu
    fi
fi
