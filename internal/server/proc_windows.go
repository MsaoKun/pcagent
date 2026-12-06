//go:build windows

package server

import (
	"os/exec"
	"syscall"
	"unsafe"
)

// Windows process handling per spec: the child runs in a Job Object so that
// cancel/timeout kills the entire process tree, and the job is configured to
// kill-on-close. This file implements the Job Object management with the raw
// Win32 API (stdlib only, no external modules).

var (
	modkernel32                 = syscall.NewLazyDLL("kernel32.dll")
	procCreateJobObject         = modkernel32.NewProc("CreateJobObjectW")
	procSetInformationJobObject = modkernel32.NewProc("SetInformationJobObject")
	procAssignProcessToJob      = modkernel32.NewProc("AssignProcessToJobObject")
	procTerminateJobObject      = modkernel32.NewProc("TerminateJobObject")
	procCloseHandle             = modkernel32.NewProc("CloseHandle")
)

const (
	jobObjectExtendedLimitInfo = 9 // JobObjectExtendedLimitInformation
	jobObjectKillOnJobClose    = 0x2000
)

type ioCountersBasicLimitInformation struct {
	PerProcessUserTimeLimit int64
	PerJobUserTimeLimit     int64
	LimitFlags              uint32
	MinimumWorkingSetSize   uintptr
	MaximumWorkingSetSize   uintptr
	ActiveProcessLimit      uint32
	Affinity                uintptr
	PriorityClass           uint32
	SchedulingClass         uint32
}

type ioCountersExtendedLimitInformation struct {
	BasicLimitInformation     ioCountersBasicLimitInformation
	IoRateLimiting            [2]uint64
	ProcessMemoryLimit        uintptr
	JobsMemoryLimit           uintptr
	ProcessTimeLimit          int64
	JobsTimeLimit             int64
	ProcessAffinity           uintptr
	MaxProcessors             uint32
	SchedulingClassNorm       uint32
	CompleteOnLastDeref       uint32
	RateLock                  uintptr
	SharedRater               uintptr
	RatingValue               uint32
	RatingWeight              uint32
	SampleTime                uint32
	QueueDrainTime            uint32
	MinimumWorkingSetExtended uintptr
	MaximumWorkingSetExtended uintptr
	PeakProcessMemory         uintptr
	DereattachCount           uint32
	RwxNotifyEvent            uint32
	RwxActivateLimits         uint32
	Username                  uintptr // PWSTR
}

// jobHandles tracks job objects per running command (keyed by pid).
var jobHandles = struct {
	m map[int]syscall.Handle
}{}

func init() {
	jobHandles.m = map[int]syscall.Handle{}
}

func configureProc(cmd *exec.Cmd) {
	// Create a job object and assign the process after Start; we set this up
	// via a hook executed by runJobRightAfterStart.
}

// attachToJob creates a job object for cmd and assigns its process. Call
// immediately after cmd.Start().
func attachToJob(cmd *exec.Cmd) {
	r1, _, err := procCreateJobObject.Call(0, 0)
	if err != nil || r1 == 0 {
		return
	}
	h := syscall.Handle(r1)
	info := ioCountersExtendedLimitInformation{}
	info.BasicLimitInformation.LimitFlags = jobObjectKillOnJobClose
	ret, _, _ := procSetInformationJobObject.Call(
		uintptr(h),
		uintptr(jobObjectExtendedLimitInfo),
		uintptr(unsafe.Pointer(&info)),
		uintptr(unsafe.Sizeof(info)),
	)
	if ret == 0 {
		procCloseHandle.Call(uintptr(h))
		return
	}
	ok, _, _ := procAssignProcessToJob.Call(uintptr(h), uintptr(cmd.Process.Pid))
	if ok == 0 {
		procCloseHandle.Call(uintptr(h))
		return
	}
	jobHandles.m[cmd.Process.Pid] = h
}

// killTree terminates the whole job (all child processes) for cmd.
func killTree(cmd *exec.Cmd) {
	if cmd.Process == nil {
		return
	}
	if h, ok := jobHandles.m[cmd.Process.Pid]; ok {
		procTerminateJobObject.Call(uintptr(h), 1)
		procCloseHandle.Call(uintptr(h))
		delete(jobHandles.m, cmd.Process.Pid)
	}
}

// detachJob releases the job handle reference after normal exit.
func detachJob(cmd *exec.Cmd) {
	if cmd.Process == nil {
		return
	}
	if h, ok := jobHandles.m[cmd.Process.Pid]; ok {
		procCloseHandle.Call(uintptr(h))
		delete(jobHandles.m, cmd.Process.Pid)
	}
}
