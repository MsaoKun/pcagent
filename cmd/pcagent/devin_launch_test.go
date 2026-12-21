package main

import "testing"

func TestDevinExecutableDoesNotReuseProductionBasename(t *testing.T) {
	for _, name := range []string{"pcagent.exe", "pcctl.exe", "pcagent-devin-files.exe.bak"} {
		if devinExecutableName(name) {
			t.Fatal("unexpected executable name accepted:", name)
		}
	}
	if !devinExecutableName("PcAgent-Devin-Files.exe") {
		t.Fatal("dedicated process name not accepted")
	}
}
