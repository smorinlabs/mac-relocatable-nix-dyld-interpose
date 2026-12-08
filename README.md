# mac-relocatable-nix-dyld-interpose

**Outcome:** Preloading a `__DATA,__interpose` shared library via `DYLD_INSERT_LIBRARIES` is the only unprivileged mechanism in this series that transparently redirects hardcoded `/nix/store` data-file reads, `dlopen` plugin loads, and internal `execv`/`execve` calls inside unmodified macOS binaries. However, it cannot work alone: `dyld` loads `LC_LOAD_DYLIB` dependencies before interposition hooks run, SIP-protected binaries such as `/bin/sh` strip `DYLD_INSERT_LIBRARIES` immediately, and XNU's kernel `#!` parser bypasses interposition unless `execve` rewrites `#!` lines in userspace.

This repository is Experiment 3 of five in the [`smorinlabs/mac-relocatable-nix`](https://github.com/smorinlabs/mac-relocatable-nix) series, which tests whether Linux relocatable-Nix strategies work on macOS.

## Inspiration and Context

On Linux, unprivileged user and mount namespaces (`CLONE_NEWUSER` and `CLONE_NEWNS`) or syscall virtualization (`PRoot` via `ptrace`, or `seccomp` user notifications) virtualize the entire `/nix/store` path prefix. That fixes not only dynamic library loading, but also hardcoded `/nix/store/...` config files, plugin paths, and subprocess invocations inside unmodified binaries.

Farid Zakaria explains in [*Nix needs relocatable binaries*](https://fzakaria.com/2026/06/21/nix-needs-relocatable-binaries) and [*One store, two frontends*](https://fzakaria.com/2026/10/17/one-store-two-frontends) why Linux namespaces break inside nested sandboxes such as Bazel and Buck2. On macOS, unprivileged mount namespaces and `PRoot` do not exist at all. This experiment evaluates macOS's closest unprivileged userspace analog: `dyld` (the macOS dynamic linker) symbol interposition via `DYLD_INSERT_LIBRARIES` (the environment variable that forces `dyld` to preload a `.dylib` into non-SIP processes).

## How the Experiment Works

`src/store_interpose.c` compiles into `libstore_interpose.dylib`, which declares Mach-O `__DATA,__interpose` entries (the Darwin linker table that redirects imported `libSystem` calls at load time) for `open`, `openat`, `fopen`, `stat`, `lstat`, `access`, `opendir`, `dlopen`, `execve`, `execv`, and `posix_spawn`.

Whenever an interposed function receives a path beginning with `NIX_RELOC_ORIG` (an environment variable defaulting to `/nix/store`), the hook replaces that prefix with `NIX_RELOC_ROOT` (the relocated store path) before forwarding the call to `libSystem`. When `NIX_RELOC_INTERPOSE_SHEBANG=1` is also set, the `execve` and `execv` hooks inspect the target file for a `#!` header and rewrite any store-prefixed interpreter path in userspace before calling the kernel.

The diagram below shows where `DYLD_INSERT_LIBRARIES` intercepts paths and where it executes too late or gets stripped.

```text
Process launch
  |
  +--(1) Kernel #! parse (XNU) --------------> BYPASSES interposition (unless parent rewrote execve)
  |
  +--(2) SIP check (for /bin/sh, /usr/bin/*) -> STRIPS DYLD_INSERT_LIBRARIES & DYLD_LIBRARY_PATH
  |
  +--(3) dyld maps LC_LOAD_DYLIB -------------> RUNS BEFORE interposition (needs DYLD_LIBRARY_PATH or @loader_path)
  |
  +--(4) Runtime open/stat/dlopen/execve -----> INTERCEPTED by __DATA,__interpose -> rewritten to NIX_RELOC_ROOT
```

Reading: interposition covers stage 4 cleanly, but stages 1 through 3 remain outside its reach without additional mechanisms.

## Prerequisites and Verification

The experiment includes two test harnesses:

- **Synthetic store fixture (`synthetic/run_synthetic.sh`):** Requires only macOS Xcode Command Line Tools (`clang`). It compiles a C binary with three hardcoded paths pointing into a deleted original store: a config file (`access`, `stat`, `fopen`), a runtime plugin (`dlopen`), and a helper executable (`execv`).
- **Real Nix closure fixture (`real-nix/run_real_nix.sh`):** Additionally requires Nix and existing `jq` and `bash-interactive` packages in `/nix/store`. Every check runs under `sandbox-exec` (the macOS Seatbelt sandbox CLI) denying both `file-read*` and `process-exec*` on `/nix/store`.

Run both harnesses with one command, or run either harness individually:

```bash
./run_all.sh
./synthetic/run_synthetic.sh
./real-nix/run_real_nix.sh
```

How success is observed: the command exits with status `0`, the baseline synthetic run fails all three hardcoded lookups, the interposed synthetic run passes all three, the `DYLD_INSERT_LIBRARIES`-only real `jq` check fails with `exit=134`, and the combined `DYLD_INSERT_LIBRARIES` plus `DYLD_LIBRARY_PATH` real `bash` and `jq` check prints `{"marker":"hello-from-relocated-data-file"}`.

## Observed Results

All measurements below were observed on **macOS 27.2.1** (`Darwin 27.2.0`, Apple Silicon `arm64`, System Integrity Protection enabled, `Nix 2.31.6`). The table answers which path lookups `DYLD_INSERT_LIBRARIES` can and cannot virtualize on stock macOS.

| Test case | Expected | Observed outcome | Key evidence |
|---|---|---|---|
| Synthetic baked `access`/`stat`/`fopen`, `dlopen`, and `execv` after deleting original store (no interposition) | Fail | Fail | `access=-1`, `stat=-1`, `config_contents=FAILED`, `dlopen_result=FAILED`, `child_exit=127`. |
| Synthetic baked paths with `DYLD_INSERT_LIBRARIES` | Pass | Pass (`exit=0`) | Unmodified binary read `secret_setting=relocated-ok`, loaded `loaded-via-interposed-dlopen`, and ran `child_helper=ok`. |
| Real `/nix/store` `jq` with `DYLD_INSERT_LIBRARIES` alone (no `DYLD_LIBRARY_PATH`) under `sandbox-exec` | Fail | Fail (`exit=134`) | `dyld` attempted to map `/nix/store/.../libjq.1.dylib` before `__DATA,__interpose` hooks ran and aborted when Seatbelt blocked the read. |
| Real `/nix/store` unmodified `bash` reading hardcoded `/nix/store/<jq>/reloc-marker.txt` and executing hardcoded `/nix/store/<jq>/bin/jq` under `sandbox-exec` (paired with `DYLD_LIBRARY_PATH`) | Pass | Pass (`exit=0`) | Printed `{"marker":"hello-from-relocated-data-file"}` while Seatbelt blocked all reads and execs on `/nix/store`. |
| SIP boundary (`/bin/sh` spawned from interposed `bash`) | Stripped | Stripped | `/bin/sh` cleared both `DYLD_INSERT_LIBRARIES` and `DYLD_LIBRARY_PATH` (`INSERT=STRIPPED LIB=STRIPPED`). |
| Real `#!` script invoked from interposed `bash` without userspace `#!` rewrite under `sandbox-exec` | Fail | Fail (`exit=126`) | XNU parsed `#!/nix/store/.../bin/bash` inside the kernel and returned `bad interpreter: Operation not permitted`. |
| Real `#!` script invoked from interposed `bash` with `NIX_RELOC_INTERPOSE_SHEBANG=1` under `sandbox-exec` | Pass | Pass (`exit=0`) | Userspace `#!` rewrite redirected the interpreter to relocated `bash` and printed `shebang-worked`. |

Reading: `DYLD_INSERT_LIBRARIES` uniquely solves hardcoded `/nix/store` data, `dlopen`, and child `execve` paths inside non-SIP processes, but cannot serve as a standalone relocation mechanism.

## Hard Limits and What Was Not Tested

- **SIP and hardened runtime:** Any transition through a SIP-protected system binary (`/bin/sh`, `/usr/bin/env`, `/usr/bin/python3`) or a Hardened Runtime binary without the `com.apple.security.cs.allow-dyld-environment-variables` entitlement strips `DYLD_INSERT_LIBRARIES` permanently for that subtree.
- **Direct syscalls:** Programs that issue raw kernel syscalls instead of calling `libSystem` wrappers (such as Go binaries using direct syscall assembly) bypass `__DATA,__interpose` completely; this was not tested directly with a Go binary here.
- **Incomplete syscall surface:** `src/store_interpose.c` hooks 11 common calls (`open`, `openat`, `fopen`, `stat`, `lstat`, `access`, `opendir`, `dlopen`, `execve`, `execv`, `posix_spawn`); production virtualization would also need `readlink`, `realpath`, `chdir`, `faccessat`, and `fstatat`.
- **Entry from outside the interposed tree:** `NIX_RELOC_INTERPOSE_SHEBANG=1` only helps when a `#!` script is launched by a parent that already has `libstore_interpose.dylib` loaded.
