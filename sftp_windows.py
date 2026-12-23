"""Windows-only ACL and child-lifetime helpers; no external dependencies."""

import ctypes
from ctypes import wintypes
import msvcrt
import threading

kernel = ctypes.WinDLL("kernel32", use_last_error=True)
advapi = ctypes.WinDLL("advapi32", use_last_error=True)
kernel.GetCurrentProcess.restype = wintypes.HANDLE
kernel.CloseHandle.argtypes = [wintypes.HANDLE]
kernel.LocalFree.argtypes = [ctypes.c_void_p]
advapi.OpenProcessToken.argtypes = [wintypes.HANDLE, wintypes.DWORD, ctypes.POINTER(wintypes.HANDLE)]
advapi.GetTokenInformation.argtypes = [wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p, wintypes.DWORD, ctypes.POINTER(wintypes.DWORD)]
advapi.ConvertSidToStringSidW.argtypes = [ctypes.c_void_p, ctypes.POINTER(wintypes.LPWSTR)]
advapi.ConvertStringSecurityDescriptorToSecurityDescriptorW.argtypes = [wintypes.LPCWSTR, wintypes.DWORD, ctypes.POINTER(ctypes.c_void_p), ctypes.c_void_p]
advapi.SetFileSecurityW.argtypes = [wintypes.LPCWSTR, wintypes.DWORD, ctypes.c_void_p]


def check(ok):
    if not ok:
        raise ctypes.WinError(ctypes.get_last_error())


def current_sid():
    token = wintypes.HANDLE()
    check(advapi.OpenProcessToken(kernel.GetCurrentProcess(), 8, ctypes.byref(token)))
    try:
        size = wintypes.DWORD()
        advapi.GetTokenInformation(token, 1, None, 0, ctypes.byref(size))
        info = ctypes.create_string_buffer(size.value)
        check(advapi.GetTokenInformation(token, 1, info, size, ctypes.byref(size)))
        sid = ctypes.cast(info, ctypes.POINTER(ctypes.c_void_p))[0]
        text = wintypes.LPWSTR()
        check(advapi.ConvertSidToStringSidW(sid, ctypes.byref(text)))
        try:
            return text.value
        finally:
            kernel.LocalFree(ctypes.cast(text, ctypes.c_void_p))
    finally:
        kernel.CloseHandle(token)


_SID = None


def protect(path, directory=False):
    """Replace (rather than merely add to) the DACL with the current user's ACE."""
    global _SID
    if _SID is None:
        _SID = current_sid()
    inheritance = "OICI" if directory else ""
    descriptor = ctypes.c_void_p()
    check(advapi.ConvertStringSecurityDescriptorToSecurityDescriptorW(
        "D:P(A;" + inheritance + ";FA;;;" + _SID + ")", 1, ctypes.byref(descriptor), None,
    ))
    try:
        check(advapi.SetFileSecurityW(str(path), 0x80000004, descriptor))
    finally:
        kernel.LocalFree(descriptor)


class BasicLimits(ctypes.Structure):
    _fields_ = [
        ("process_time", ctypes.c_longlong), ("job_time", ctypes.c_longlong),
        ("flags", wintypes.DWORD), ("minimum_ws", ctypes.c_size_t),
        ("maximum_ws", ctypes.c_size_t), ("active_processes", wintypes.DWORD),
        ("affinity", ctypes.c_size_t), ("priority", wintypes.DWORD),
        ("scheduling", wintypes.DWORD),
    ]


class ExtendedLimits(ctypes.Structure):
    _fields_ = [
        ("basic", BasicLimits), ("io", ctypes.c_ulonglong * 6),
        ("process_memory", ctypes.c_size_t), ("job_memory", ctypes.c_size_t),
        ("peak_process_memory", ctypes.c_size_t), ("peak_job_memory", ctypes.c_size_t),
    ]


kernel.CreateJobObjectW.argtypes = [ctypes.c_void_p, wintypes.LPCWSTR]
kernel.CreateJobObjectW.restype = wintypes.HANDLE
kernel.SetInformationJobObject.argtypes = [wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p, wintypes.DWORD]
kernel.AssignProcessToJobObject.argtypes = [wintypes.HANDLE, wintypes.HANDLE]
kernel.TerminateJobObject.argtypes = [wintypes.HANDLE, wintypes.UINT]


class ChildJob:
    def __init__(self, process):
        self._lock = threading.Lock()
        self.handle = kernel.CreateJobObjectW(None, None)
        check(self.handle)
        try:
            limits = ExtendedLimits()
            limits.basic.flags = 0x2000  # JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
            check(kernel.SetInformationJobObject(self.handle, 9, ctypes.byref(limits), ctypes.sizeof(limits)))
            check(kernel.AssignProcessToJobObject(self.handle, wintypes.HANDLE(process._handle)))
        except BaseException:
            self.close()
            raise

    def terminate(self):
        with self._lock:
            if self.handle:
                kernel.TerminateJobObject(self.handle, 1)

    def close(self):
        with self._lock:
            if self.handle:
                handle, self.handle = self.handle, None
                kernel.CloseHandle(handle)


kernel.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
kernel.OpenProcess.restype = wintypes.HANDLE
kernel.WaitForSingleObject.argtypes = [wintypes.HANDLE, wintypes.DWORD]
kernel.GetFileType.argtypes = [wintypes.HANDLE]
kernel.GetFileType.restype = wintypes.DWORD
kernel.PeekNamedPipe.argtypes = [
    wintypes.HANDLE, ctypes.c_void_p, wintypes.DWORD,
    ctypes.POINTER(wintypes.DWORD), ctypes.POINTER(wintypes.DWORD), ctypes.POINTER(wintypes.DWORD),
]
kernel.PeekNamedPipe.restype = wintypes.BOOL


def pipe_read_status(fd):
    """Return 1 if fd is readable (or non-pipe), 0 if an open pipe has no data, -1 on pipe EOF."""
    handle = wintypes.HANDLE(msvcrt.get_osfhandle(fd))
    if kernel.GetFileType(handle) != 3:  # FILE_TYPE_PIPE
        return 1
    avail = wintypes.DWORD(0)
    if kernel.PeekNamedPipe(handle, None, 0, None, ctypes.byref(avail), None):
        return 1 if avail.value > 0 else 0
    if ctypes.get_last_error() in (109, 232, 233):  # ERROR_BROKEN_PIPE, ERROR_NO_DATA, ERROR_PIPE_NOT_CONNECTED
        return -1
    return 1


class ParentProcess:
    """Keep a handle to the original parent, avoiding PID-reuse ambiguity."""
    def __init__(self, pid):
        self._lock = threading.Lock()
        self.handle = kernel.OpenProcess(0x00100000, False, pid)  # SYNCHRONIZE
        check(self.handle)

    def alive(self):
        with self._lock:
            if not self.handle:
                return False
            return kernel.WaitForSingleObject(self.handle, 0) == 258  # WAIT_TIMEOUT

    def close(self):
        with self._lock:
            if self.handle:
                handle, self.handle = self.handle, None
                kernel.CloseHandle(handle)
