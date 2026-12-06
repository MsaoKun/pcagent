//go:build windows

package server

import (
	"fmt"
	"os/exec"
	"sync"
	"syscall"
	"unsafe"
)

var (
	kernel32 = syscall.NewLazyDLL("kernel32.dll")
	createJobObject = kernel32.NewProc("CreateJobObjectW")
	setJobInformation = kernel32.NewProc("SetInformationJobObject")
	assignProcessToJob = kernel32.NewProc("AssignProcessToJobObject")
	terminateJobObject = kernel32.NewProc("TerminateJobObject")
	thread32First = kernel32.NewProc("Thread32First")
	thread32Next = kernel32.NewProc("Thread32Next")
	openThread = kernel32.NewProc("OpenThread")
	resumeThread = kernel32.NewProc("ResumeThread")
)

// JOBOBJECT_EXTENDED_LIMIT_INFORMATION, with pointer-sized SIZE_T fields.
type basicLimitInformation struct {
	PerProcessUserTimeLimit int64
	PerJobUserTimeLimit int64
	LimitFlags uint32
	MinimumWorkingSetSize uintptr
	MaximumWorkingSetSize uintptr
	ActiveProcessLimit uint32
	Affinity uintptr
	PriorityClass uint32
	SchedulingClass uint32
}
type extendedLimitInformation struct {
	BasicLimitInformation basicLimitInformation
	IoCounters [6]uint64
	ProcessMemoryLimit uintptr
	JobMemoryLimit uintptr
	PeakProcessMemoryUsed uintptr
	PeakJobMemoryUsed uintptr
}
type threadEntry struct {
	Size, Usage, ID, OwnerPID uint32
	BasePriority, DeltaPriority int32
	Flags uint32
}

var jobHandles = struct {
	sync.Mutex
	m map[int]syscall.Handle
}{m: make(map[int]syscall.Handle)}

func configureProc(cmd *exec.Cmd) {
	// Start suspended so no child can escape before assignment.
	cmd.SysProcAttr = &syscall.SysProcAttr{CreationFlags: 0x00000004}
}

// Resume the initial thread of the just-created, suspended process.
func resumeInitialThread(pid uint32) error {
	snapshot, err := syscall.CreateToolhelp32Snapshot(0x00000004, 0)
	if err != nil {
		return err
	}
	defer syscall.CloseHandle(snapshot)
	entry := threadEntry{Size: uint32(unsafe.Sizeof(threadEntry{}))}
	ok, _, callErr := thread32First.Call(uintptr(snapshot), uintptr(unsafe.Pointer(&entry)))
	for ok != 0 {
		if entry.OwnerPID == pid {
			h, _, e := openThread.Call(0x0002, 0, uintptr(entry.ID))
			if h == 0 {
				return fmt.Errorf("OpenThread: %w", e)
			}
			defer syscall.CloseHandle(syscall.Handle(h))
			previous, _, e := resumeThread.Call(h)
			if uint32(previous) == 0xffffffff {
				return fmt.Errorf("ResumeThread: %w", e)
			}
			if previous != 1 {
				return fmt.Errorf("unexpected suspend count: %d", previous)
			}
			return nil
		}
		entry.Size = uint32(unsafe.Sizeof(entry))
		ok, _, callErr = thread32Next.Call(uintptr(snapshot), uintptr(unsafe.Pointer(&entry)))
	}
	return fmt.Errorf("initial thread not found: %w", callErr)
}

// On failure the caller must kill and reap the suspended process.
func attachToJob(cmd *exec.Cmd) error {
	h, _, e := createJobObject.Call(0, 0)
	if h == 0 {
		return fmt.Errorf("CreateJobObject: %w", e)
	}
	job := syscall.Handle(h)
	keep := false
	defer func() {
		if !keep {
			syscall.CloseHandle(job)
		}
	}()
	info := extendedLimitInformation{}
	info.BasicLimitInformation.LimitFlags = 0x2000 // KILL_ON_JOB_CLOSE
	ok, _, e := setJobInformation.Call(h, 9, uintptr(unsafe.Pointer(&info)), unsafe.Sizeof(info))
	if ok == 0 {
		return fmt.Errorf("SetInformationJobObject: %w", e)
	}
	// PROCESS_SET_QUOTA | PROCESS_TERMINATE; AssignProcessToJobObject needs
	// a HANDLE, not the integer PID.
	process, err := syscall.OpenProcess(0x0100|0x0001, false, uint32(cmd.Process.Pid))
	if err != nil {
		return err
	}
	defer syscall.CloseHandle(process)
	ok, _, e = assignProcessToJob.Call(h, uintptr(process))
	if ok == 0 {
		return fmt.Errorf("AssignProcessToJobObject: %w", e)
	}
	if err := resumeInitialThread(uint32(cmd.Process.Pid)); err != nil {
		return err
	}
	jobHandles.Lock()
	jobHandles.m[cmd.Process.Pid] = job
	jobHandles.Unlock()
	keep = true
	return nil
}

func takeJob(cmd *exec.Cmd) (syscall.Handle, bool) {
	if cmd.Process == nil {
		return 0, false
	}
	jobHandles.Lock()
	defer jobHandles.Unlock()
	h, ok := jobHandles.m[cmd.Process.Pid]
	delete(jobHandles.m, cmd.Process.Pid)
	return h, ok
}

func killTree(cmd *exec.Cmd) {
	if h, ok := takeJob(cmd); ok {
		terminateJobObject.Call(uintptr(h), 1)
		syscall.CloseHandle(h) // kill-on-close remains the fallback
	}
	if cmd.Process != nil {
		_ = cmd.Process.Kill()
	}
}

func detachJob(cmd *exec.Cmd) {
	if h, ok := takeJob(cmd); ok {
		syscall.CloseHandle(h)
	}
}
