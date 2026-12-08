package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"syscall"
)

func startTaskbarHelper(root, launcher, exe string, p Profile) error {
	script := filepath.Join(root, "taskbar.ps1")
	if _, err := os.Stat(script); os.IsNotExist(err) {
		if err := extractAsset("windows/taskbar.ps1", script, 0600); err != nil {
			return err
		}
	} else if err != nil {
		return err
	}
	powershell := filepath.Join(os.Getenv("SystemRoot"), "System32", "WindowsPowerShell", "v1.0", "powershell.exe")
	cmd := exec.Command(powershell, "-NoProfile", "-NonInteractive", "-File", script,
		"-Exe", exe, "-Root", root, "-ProfileID", p.ID, "-ProfileName", launcherName(p.Name),
		"-UserData", p.UserDataDir, "-Icon", iconFile(root, p, "ico"), "-Launcher", launcher)
	const createNoWindow = 0x08000000
	cmd.SysProcAttr = &syscall.SysProcAttr{CreationFlags: createNoWindow}
	if err := cmd.Start(); err != nil {
		return err
	}
	go func() { _ = cmd.Wait() }()
	return nil
}
