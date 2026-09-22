# ADR-001: Use a persistent C# monitor control worker

## Status and date

Accepted September 17, 2026; recorded September 21. Implemented in `14cbfe3`.

## Context

The WinForms tray started PowerShell and compiled embedded native interop for every action. Saves and diagnostics could block hotkey dispatch; overlapping scans competed with switches. The application also needs to recover when a monitor driver call stalls, without replaying a switch whose outcome is unknown.

## Decision

Keep the existing C# WinForms UI and use a separate, persistent C# child process for tray control. Compile with the existing .NET Framework toolchain. Communicate over private redirected standard input/output, with one request in flight and profile priority over waiting maintenance requests.

Use Windows DDC/CI for control. Add active Windows display-topology metadata for GPU/connection diagnostics while retaining the existing EDID identity rules. Acquire and release physical handles for every operation. Measurements showed approximately 2.8 ms warm inventory on the tested desk, so cross-operation identity caching is deferred.

## Alternatives considered

- **Precompiled interop loaded by fresh PowerShell:** reduces compilation overhead but retains process startup and requires additional UI/scheduling work.
- **Persistent PowerShell host:** could retain script logic, but keeps a scripting runtime in the tray's regular control path.
- **Native calls inside the tray:** fewer process boundaries, but a stalled driver call is harder to isolate and recover from.
- **Rust or C++ rewrite:** viable native integration options, but adds migration/toolchain work without evidence that language overhead limits visible switching speed.
- **NVIDIA NVAPI or AMD APIs:** retain as possible backends if desk-specific testing establishes a benefit. Twingo has monitors connected to both vendors; selection must follow the actual driving adapter.
- **Kernel driver or Windows service:** adds deployment/lifetime complexity without a demonstrated requirement for privileged control.

## Consequences

The tray stays responsive during worker actions. Timeouts terminate the child and cancel pending work; unanswered switches are never automatically replayed. Already-running native operations are not preempted for queue priority.

PowerShell remains the command-line and setup-calibration engine. Both engines must preserve input aliases, tested raw values, IDs, validation, bounded retries, mutex coordination, and partial-result semantics. A successful setup return test does not validate the compiled tray path.

The worker is packaged and stopped with the tray during upgrades/uninstall. API acceptance remains distinct from user-observed physical verification. See the [architecture](../WORKER-ARCHITECTURE.md) for mechanics and [session handoff](../SESSION-HANDOFF.md) for validation status and outstanding work.
