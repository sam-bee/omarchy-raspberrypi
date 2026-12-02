-- Pi sessions reveal the shell after their splash and monitor setup.
if _G.omarchy_autostart_minimal ~= true then
  require("default.hypr.startup-cursor")
end

hl.on("hyprland.start", function()
  -- Applications inherit the user's cursor; only the compositor starts blank.
  if omarchy_startup_cursor_pending then
    hl.env("XCURSOR_PATH", omarchy_startup_cursor.path)
    hl.env("XCURSOR_THEME", omarchy_startup_cursor.xcursor)
  end

  -- Slow app launch fix -- set systemd and D-Bus activation vars before
  -- starting session services.
  if _G.omarchy_autostart_minimal == true then
    hl.exec_cmd("systemctl --user import-environment $(env | cut -d'=' -f 1)")
  end
  hl.exec_cmd("dbus-update-activation-environment --systemd --all")

  -- A staged session can run the shell after output creation without invoking
  -- first-run helpers or system integration. Normal Omarchy is unchanged.
  if _G.omarchy_autostart_minimal == true then
    local path = (os.getenv("OMARCHY_PATH") or "/usr/share/omarchy") .. "/install/arm64/session/start-shell.sh"
    hl.exec_cmd("bash " .. o.shell_quote(path))
    return
  end

  hl.exec_cmd("omarchy-launch-shell")
  hl.exec_cmd("omarchy-provision-first-run")
  hl.exec_cmd("omarchy-powerprofiles-init")
  hl.exec_cmd(o.launch("omarchy-hyprland-monitor-watch"))
  hl.exec_cmd(o.launch("udiskie --automount --no-notify --no-tray"))

  -- Start the herdr server inside the graphical session so its panes inherit
  -- WAYLAND_DISPLAY. Otherwise the first SSH login from a remote herdr starts
  -- it with a tty environment, and agents in its panes can't read the clipboard.
  hl.exec_cmd(o.launch("herdr server"))

  -- Run post-boot hooks after startup config has loaded.
  hl.exec_cmd("sleep 2 && omarchy-hook post-boot")
end)
