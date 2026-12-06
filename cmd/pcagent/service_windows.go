//go:build windows

package main

import (
	"context"
	"fmt"
	"os"
	"sync"
	"syscall"
	"unsafe"
)

const (
	serviceName = "pcagent"
	serviceStopped = 1
	serviceStartPending = 2
	serviceStopPending = 3
	serviceRunning = 4
)

type serviceStatus struct {
	ServiceType, CurrentState, ControlsAccepted uint32
	Win32ExitCode, ServiceSpecificExitCode uint32
	CheckPoint, WaitHint uint32
}
type serviceTableEntry struct {
	Name *uint16
	Main uintptr
}

// SCM entry point, using only the Go standard library and the Win32 API.
// Installation is deliberately an explicit local administrator operation;
// never install a remote command executor as LocalSystem by default.
func runService(args []string) error {
	advapi := syscall.NewLazyDLL("advapi32.dll")
	dispatch := advapi.NewProc("StartServiceCtrlDispatcherW")
	register := advapi.NewProc("RegisterServiceCtrlHandlerExW")
	setStatus := advapi.NewProc("SetServiceStatus")
	name, err := syscall.UTF16PtrFromString(serviceName)
	if err != nil {
		return err
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	var statusMu sync.Mutex
	var handle uintptr
	var status serviceStatus
	var result error
	report := func(state, exitCode uint32) {
		statusMu.Lock()
		defer statusMu.Unlock()
		if handle == 0 {
			return
		}
		status = serviceStatus{ServiceType: 0x10, CurrentState: state, Win32ExitCode: exitCode}
		switch state {
		case serviceRunning:
			status.ControlsAccepted = 0x1 | 0x4 // STOP | SHUTDOWN
		case serviceStartPending, serviceStopPending:
			status.CheckPoint = 1
			status.WaitHint = 20000
		}
		setStatus.Call(handle, uintptr(unsafe.Pointer(&status)))
	}
	handler := syscall.NewCallback(func(control, eventType, eventData, context uintptr) uintptr {
		switch control {
		case 1, 5: // STOP, SHUTDOWN
			cancel()
		case 4: // INTERROGATE
			statusMu.Lock()
			if handle != 0 {
				setStatus.Call(handle, uintptr(unsafe.Pointer(&status)))
			}
			statusMu.Unlock()
		default:
			return 120 // ERROR_CALL_NOT_IMPLEMENTED
		}
		return 0
	})
	mainCallback := syscall.NewCallback(func(argc, argv uintptr) uintptr {
		h, _, e := register.Call(uintptr(unsafe.Pointer(name)), handler, 0)
		if h == 0 {
			result = fmt.Errorf("RegisterServiceCtrlHandlerExW: %w", e)
			return 0
		}
		statusMu.Lock()
		handle = h
		statusMu.Unlock()
		report(serviceStartPending, 0)
		if err := os.Chdir(exeDir()); err != nil {
			result = err
		} else {
			result = serveWithContext(ctx, args, func() {
				report(serviceRunning, 0)
			}, func() {
				report(serviceStopPending, 0)
			})
		}
		if result != nil {
			report(serviceStopped, 31) // ERROR_GEN_FAILURE
		} else {
			report(serviceStopped, 0)
		}
		return 0
	})
	table := [2]serviceTableEntry{{Name: name, Main: mainCallback}, {}}
	ok, _, e := dispatch.Call(uintptr(unsafe.Pointer(&table[0])))
	if ok == 0 {
		return fmt.Errorf("StartServiceCtrlDispatcherW: %w (use serve for console mode)", e)
	}
	return result
}
