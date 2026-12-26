#!/system/bin/sh
# Nabu Global Auto-Switch & Display Helper — Installation Script
# Compatible with KernelSU, Magisk, APatch, and recovery installers.

if [ -z "$MODID" ] && [ -f "$MODPATH/module.prop" ]; then
  MODID=$(sed -n 's/^id=//p' "$MODPATH/module.prop" 2>/dev/null | tr -d '\r')
fi
MODID="${MODID:-nabu-global-helper}"

VERSION=""
if [ -f "$MODPATH/module.prop" ]; then
  VERSION=$(sed -n 's/^version=//p' "$MODPATH/module.prop" 2>/dev/null | tr -d '\r')
fi

ui_print "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
ui_print "  Nabu Global Auto-Switch & Display"
if [ -n "$VERSION" ]; then
  ui_print "  Version: $VERSION"
fi
ui_print "  by Ian Perdiansah"
ui_print "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
ui_print ""
ui_print "  Features included:"
ui_print "  1. Secondary-user auto-switch & verified stop (Scenario A/B)"
ui_print "  2. Display refresh-rate lock (60Hz)"
ui_print "  3. Dynamic CPU/GPU thermal profile with safe restoration"
ui_print "  4. Dynamic Family Link profile-owner supervision fix"
ui_print "  5. User-editable config.conf & rotating event logs"
ui_print ""

# Preserve existing user configuration on upgrade while keeping new template defaults
EXISTING_CONF="/data/adb/modules/$MODID/config.conf"
if [ -f "$MODPATH/config.conf" ]; then
  cp -f "$MODPATH/config.conf" "$MODPATH/config.conf.default"
fi
if [ -f "$EXISTING_CONF" ]; then
  if [ "$EXISTING_CONF" != "$MODPATH/config.conf" ]; then
    cp -f "$EXISTING_CONF" "$MODPATH/config.conf"
  fi
  ui_print "  * Preserved existing config.conf"
  ui_print "    (new defaults saved as config.conf.default)"
  ui_print ""
fi

# Set executable permissions for root scripts and shared libraries
set_perm "$MODPATH/post-fs-data.sh" 0 0 0755
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/auto_switch.sh" 0 0 0755

if [ -d "$MODPATH/lib" ]; then
  set_perm_recursive "$MODPATH/lib" 0 0 0755 0755
fi

if [ -f "$MODPATH/config.conf" ]; then
  set_perm "$MODPATH/config.conf" 0 0 0644
fi
if [ -f "$MODPATH/config.conf.default" ]; then
  set_perm "$MODPATH/config.conf.default" 0 0 0644
fi

ui_print "  Installation complete. Reboot to activate."
ui_print ""
