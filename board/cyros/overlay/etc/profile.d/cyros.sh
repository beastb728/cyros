# Start CyrOS when logging in on a console, if MENU_ON_LOGIN=yes in
# /etc/cyros/cyros.conf: the graphical launcher (cyros-ui) on the built-in
# display, the text menu (cyros-menu) on a serial console or when there
# is no framebuffer. Leaving either one drops to a shell.
if [ -z "$CYROS_MENU_STARTED" ] && [ -t 0 ]; then
    MENU_ON_LOGIN=yes
    [ -r /etc/cyros/cyros.conf ] && . /etc/cyros/cyros.conf
    if [ "$MENU_ON_LOGIN" = yes ]; then
        export CYROS_MENU_STARTED=1
        case "$(tty)" in
            /dev/tty[0-9]*)
                if command -v cyros-ui >/dev/null 2>&1 && [ -e /dev/fb0 ]; then
                    cyros-ui
                    [ $? -eq 2 ] && cyros-menu
                else
                    cyros-menu
                fi
                ;;
            *) cyros-menu ;;
        esac
    fi
fi
