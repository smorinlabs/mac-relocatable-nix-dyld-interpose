# mac-relocatable-nix-dyld-interpose

Runtime `/nix/store` path virtualization on macOS via `DYLD_INSERT_LIBRARIES` and Mach-O `__DATA,__interpose`.

Part of the [`smorinlabs/mac-relocatable-nix`](https://github.com/smorinlabs/mac-relocatable-nix) experiment series.

## Inspiration

On Linux, unprivileged mount namespaces (`CLONE_NEWUSER` + `CLONE_NEWNS`) or syscall interception (`PRoot` / `seccomp_unotify`) let unmodified `/nix/store` binaries run from another root directory—preserving not just dynamic library loading, but also hardcoded `/nix/store/...` data files, `dlopen` plugins, and child `execve` calls.

Farid Zakaria highlights why Linux namespaces break inside nested sandboxes like Bazel and Buck2 ([*Nix needs relocatable binaries*](https://fzakaria.com/2026/06/21/nix-needs-relocatable-binaries), [*One store, two frontends*](https://fzakaria.com/2026/10/17/one-store-two-frontends)). On macOS, **unprivileged mount namespaces do not exist at all**, and `PRoot` does not exist. This experiment tests macOS's closest unprivileged userspace analog: `dyld` symbol interposition via `DYLD_INSERT_LIBRARIES`.

## Approach

`src/store_interpose.c` compiles to `libstore_interpose.dylib`, registering `__DATA,__interpose` hooks for `open`, `openat`, `fopen`, `stat`, `lstat`, `access`, `opendir`, `dlopen`, `execve`, `execv`, and `posix_spawn`. Any path beginning with `$NIX_RELOC_ORIG` (default `/nix/store`) is rewritten in memory to `$NIX_RELOC_ROOT` before forwarding to the real `libSystem` call.

An optional flag (`NIX_RELOC_INTERPOSE_SHEBANG=1`) also inspects `#!` lines inside interposed `execve`/`execv` calls so scripts launched from an interposed process rewrite their `/nix/store` interpreter path in userspace before invoking the kernel.

All real-Nix tests run under macOS Seatbelt (`sandbox-exec`) denying both `file-read*` and `process-exec*` on `/nix/store`.

## Running the Experiment

```bash
./run_all.sh
```

Or run each harness individually:

```bash
./synthetic/run_synthetic.sh   # Requires only Xcode Command Line Tools (no Nix needed)
./real-nix/run_real_nix.sh     # Copies jq and bash closures from local /nix/store
```

## Observed Results

Measured on **macOS 27.2.1** (`Darwin 27.2.0`, Apple Silicon `arm64`, `Nix 2.31.6`):

| Test Case | Outcome | Observed Detail |
|---|---|---|
| Synthetic baked `access`/`stat`/`fopen`, `dlopen`, and `execv` after deleting original store (no interposition) | **FAIL** | All three failed (`access=-1`, `dlopen=FAILED`, `child_exit=127`). |
| Synthetic baked paths WITH `DYLD_INSERT_LIBRARIES` | **PASS** (`exit=0`) | Unmodified binary read its baked config (`secret_setting=relocated-ok`), `dlopen`ed its plugin, and `execv`ed its helper from the relocated store. |
| Real `/nix/store` `jq` with `DYLD_INSERT_LIBRARIES` **alone** (no `DYLD_LIBRARY_PATH`) under `sandbox-exec` | **FAIL** (`exit=134`) | `dyld` resolves `LC_LOAD_DYLIB` before `__DATA,__interpose` hooks take effect, so initial library loading still requires `DYLD_LIBRARY_PATH` or `@loader_path`. |
| Real `/nix/store` unmodified `bash` reading hardcoded `/nix/store/<jq>/reloc-marker.txt` AND executing hardcoded `/nix/store/<jq>/bin/jq` under `sandbox-exec` | **PASS** (`exit=0`) | Returned `{"marker":"hello-from-relocated-data-file"}` while `/nix/store` reads and execs were kernel-blocked. |
| SIP boundary (`/bin/sh` child process) | **STRIPPED** | `/bin/sh` immediately cleared both `DYLD_INSERT_LIBRARIES` and `DYLD_LIBRARY_PATH` (`INSERT=STRIPPED LIB=STRIPPED`). |
| Real `#!` script invoked from interposed `bash` (raw `execve` rewrite) under `sandbox-exec` | **FAIL** (`exit=126`) | XNU's kernel `#!` parser tried to exec `/nix/store/.../bin/bash` and hit `Operation not permitted`. |
| Real `#!` script invoked from interposed `bash` with `NIX_RELOC_INTERPOSE_SHEBANG=1` under `sandbox-exec` | **PASS** (`exit=0`) | Userspace `#!` rewrite redirected interpreter to relocated `bash` (`shebang-worked`). Still does not cover `#!` scripts launched directly from an uninterposed or SIP parent. |

## Takeaways

- **Unique strength:** This is the **only** unprivileged macOS approach in the series that fixes hardcoded `/nix/store/...` **data files, `dlopen` paths, and internal `execve` calls** inside unmodified binaries—something neither `@loader_path` nor launchers alone can fix.
- **Hard limits on macOS:**
  1. Cannot replace `LC_LOAD_DYLIB` loading by itself—must be paired with `@loader_path` (Experiment 1) or `DYLD_LIBRARY_PATH` (Experiment 2).
  2. Stripped immediately when crossing any SIP-protected binary (`/bin/sh`, `/usr/bin/env`, `/usr/bin/python3`) or hardened-runtime binary without `com.apple.security.cs.allow-dyld-environment-variables`.
  3. Direct syscalls bypassing `libSystem` (e.g., Go binaries using raw `syscall` assembly rather than `libSystem` wrappers) bypass `DYLD_INSERT_LIBRARIES` interposition entirely.
