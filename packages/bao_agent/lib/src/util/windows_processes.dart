import 'dart:ffi';

import 'process_tree.dart';

/// Windows' processes of the ids [roots], and those started under them, asked
/// of the system itself: `taskkill` and the like are programs to start, which
/// holds up the isolate that starts them.
///
/// Those that may not be looked into (the system's own) are left out.
List<ProcessEntry> windowsProcesses(Iterable<int> roots) {
  final snapshot = _createSnapshot(_snapProcess, 0);
  if (snapshot == 0 || snapshot == -1) return const [];
  final heap = _getProcessHeap();
  final size = sizeOf<_ProcessEntry32>();
  final entry = _heapAlloc(heap, _zeroed, size).cast<_ProcessEntry32>();
  final parents = <int, int>{};
  final startedBy = <int, List<int>>{};
  try {
    if (entry == nullptr) return const [];
    entry.ref.size = size;
    for (
      var more = _firstProcess(snapshot, entry);
      more != 0;
      more = _nextProcess(snapshot, entry)
    ) {
      final (pid, parent) = (entry.ref.pid, entry.ref.parent);
      parents[pid] = parent;
      (startedBy[parent] ??= []).add(pid);
    }
  } finally {
    if (entry != nullptr) _heapFree(heap, 0, entry.cast());
    _closeHandle(snapshot);
  }
  final entries = <ProcessEntry>[];
  final asked = {...roots};
  final queue = [...asked];
  for (var i = 0; i < queue.length; i++) {
    final pid = queue[i];
    queue.addAll((startedBy[pid] ?? const []).where(asked.add));
    final parent = parents[pid];
    final handle = parent == null || pid == 0
        ? 0
        : _openProcess(_queryLimited, 0, pid);
    if (handle == 0) continue;
    final started = _started(handle);
    _closeHandle(handle);
    if (started == null) continue;
    entries.add((pid: pid, parent: parent!, started: started));
  }
  return entries;
}

/// Ends [process], unless its id is another's by now.
bool windowsTerminate(ProcessEntry process) {
  final handle = _openProcess(_terminate | _queryLimited, 0, process.pid);
  if (handle == 0) return false;
  try {
    return _started(handle) == process.started &&
        _terminateProcess(handle, 1) != 0;
  } finally {
    _closeHandle(handle);
  }
}

/// When the process of [handle] started; null for one that ended, there only
/// while someone holds on to it.
int? _started(int handle) {
  final heap = _getProcessHeap();
  // Started, ended, in the kernel, in its own code.
  final times = _heapAlloc(heap, _zeroed, 4 * 8).cast<Uint64>();
  if (times == nullptr) return null;
  try {
    if (_exitCode(handle, times.cast()) == 0 ||
        times.cast<Uint32>().value != _stillActive ||
        _processTimes(handle, times, times + 1, times + 2, times + 3) == 0) {
      return null;
    }
    return times.value;
  } finally {
    _heapFree(heap, 0, times.cast());
  }
}

// kernel32, by hand: handles are pointer-sized integers, BOOL an Int32.

const _snapProcess = 0x00000002;
const _zeroed = 0x00000008;
const _terminate = 0x0001;
const _queryLimited = 0x1000;
const _stillActive = 259;

final class _ProcessEntry32 extends Struct {
  @Uint32()
  external int size;

  @Uint32()
  external int usage;

  @Uint32()
  external int pid;

  @IntPtr()
  external int defaultHeap;

  @Uint32()
  external int module;

  @Uint32()
  external int threads;

  @Uint32()
  external int parent;

  @Int32()
  external int priority;

  @Uint32()
  external int flags;

  @Array(260)
  external Array<Uint16> name;
}

final _kernel32 = DynamicLibrary.open('kernel32.dll');

final _getProcessHeap = _kernel32
    .lookupFunction<IntPtr Function(), int Function()>(
      'GetProcessHeap',
      isLeaf: true,
    );

final _heapAlloc = _kernel32
    .lookupFunction<
      Pointer<Void> Function(IntPtr, Uint32, IntPtr),
      Pointer<Void> Function(int, int, int)
    >('HeapAlloc', isLeaf: true);

final _heapFree = _kernel32
    .lookupFunction<
      Int32 Function(IntPtr, Uint32, Pointer<Void>),
      int Function(int, int, Pointer<Void>)
    >('HeapFree', isLeaf: true);

final _closeHandle = _kernel32
    .lookupFunction<Int32 Function(IntPtr), int Function(int)>(
      'CloseHandle',
      isLeaf: true,
    );

final _openProcess = _kernel32
    .lookupFunction<
      IntPtr Function(Uint32, Int32, Uint32),
      int Function(int, int, int)
    >('OpenProcess', isLeaf: true);

final _terminateProcess = _kernel32
    .lookupFunction<Int32 Function(IntPtr, Uint32), int Function(int, int)>(
      'TerminateProcess',
      isLeaf: true,
    );

final _exitCode = _kernel32
    .lookupFunction<
      Int32 Function(IntPtr, Pointer<Uint32>),
      int Function(int, Pointer<Uint32>)
    >('GetExitCodeProcess', isLeaf: true);

final _processTimes = _kernel32
    .lookupFunction<
      Int32 Function(
        IntPtr,
        Pointer<Uint64>,
        Pointer<Uint64>,
        Pointer<Uint64>,
        Pointer<Uint64>,
      ),
      int Function(
        int,
        Pointer<Uint64>,
        Pointer<Uint64>,
        Pointer<Uint64>,
        Pointer<Uint64>,
      )
    >('GetProcessTimes', isLeaf: true);

final _createSnapshot = _kernel32
    .lookupFunction<IntPtr Function(Uint32, Uint32), int Function(int, int)>(
      'CreateToolhelp32Snapshot',
      isLeaf: true,
    );

final _firstProcess = _kernel32
    .lookupFunction<
      Int32 Function(IntPtr, Pointer<_ProcessEntry32>),
      int Function(int, Pointer<_ProcessEntry32>)
    >('Process32FirstW', isLeaf: true);

final _nextProcess = _kernel32
    .lookupFunction<
      Int32 Function(IntPtr, Pointer<_ProcessEntry32>),
      int Function(int, Pointer<_ProcessEntry32>)
    >('Process32NextW', isLeaf: true);
