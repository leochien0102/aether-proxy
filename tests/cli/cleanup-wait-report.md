# T9.25 cleanup tick fixture repair

Baseline: 3ec71317. No product changes; fixed entry `tests/cli/t925-quick.sh` is unchanged.

## Evidence and cause

The main session supplied a controlled reproduction using the matching original cache: delaying CLI startup by 300ms left the old holder releasing at invoke + 0.200116s, before any CLI flock attempt. Cleanup correctly succeeded, but invoke-to-completion 0.525252s failed the tick assertion. The stale prefix was an unrelated negative control. These are supplied host observations, not runs performed by this task runner.

The old readiness signal proved holder acquisition, not CLI contention. Consequently that case could assert a retry without having caused a refused flock. The full-suite 224/1 failure and five independent passes alone did not establish this cause.

Actual `run.sh` predecessors are log-clear.py, components.py, aether-xray.py, data-status.py, and lazy-subcommands.py, after the shell CLI scenarios. The fixed sandbox entry runs only cleanup-wait.py, so host whole-suite validation remains separate. The host wrapper ultimately execs prefix/bin/ucode and prepends its library path; the test records its wrapper command and inherited relevant environment rather than attributing failure to a stale prefix.

## Repair

The fixture generates a private copy of the current sys.uc with exactly one guarded replacement around its real nonblocking flock. The copy captures the result and CLOCK_MONOTONIC timestamp, preserves the original error before writing its trace, and otherwise retains the real lock implementation. Only the two tick scenarios use this module override. No production hook, simulated lock result, or replacement retry policy is introduced.

The holder signals acquisition and then waits for a release command. The parent observes an actual failed flock before sending that command; holder records timestamps immediately before and after unlock. Polling at 1ms is observation, not a timed release or a workaround sleep. The CLI's own retry loop continues unmodified. The 300ms sleep is solely the requested controlled startup-delay regression.

The unchanged 0.9 <= elapsed < 1.9 bound now measures first refused flock to successful retry, not process launch to cleanup completion. Assertions additionally require exactly two attempts, refusal after launch and before release, and unlock before success. Exit code, stdout/stderr, empty BUSY events, and all existing cleanup predicates remain checked. Other scenarios still use the original uninstrumented CLI.

## Runner measurements

Fixed runner passed after correcting a nested Python string escape and then correcting integer division in the observer timestamp. The intermediate pass with truncated timestamps was not accepted as sufficient evidence; cross-clock ordering assertions now also guard against that mistake.

Observed high-resolution run (seconds, shared monotonic clock):

| Component | Normal startup | Injected 300ms startup delay |
| --- | ---: | ---: |
| holder PID / CLI PID | 38 / 39 | 73 / 74 |
| hold-ready | 549941.595954703 | 549942.836497753 |
| invoke | 549941.596085636 | 549942.836613935 |
| first refused flock | 549941.73341138 | 549943.27557019 |
| release command | 549941.734548462 | 549943.275858875 |
| unlock before | 549941.734624367 | 549943.275950355 |
| unlock after | 549941.734638457 | 549943.275964315 |
| successful retry | 549942.73477171 | 549944.27688882 |
| completion | 549942.813537847 | 549944.368199861 |
| startup elapsed | 0.137325744 | 0.438956255 |
| retry elapsed | 1.001360330 | 1.001318630 |
| invoke-to-completion | 1.217452211 | 1.531585926 |
| rc / BUSY / cleaned | 0 / [] / true | 0 / [] / true |

Both stdout values were `cleanup: ok\n`; both stderr values were empty. Runner PID/PPID: 2/1; Python: /usr/bin/python3; cwd: task worktree; PATH: /usr/bin:/bin; inherited LD_LIBRARY_PATH, LC_ALL, TZ, SYSROOT, STUB_LOG: unset. Python clock: clock_gettime(CLOCK_MONOTONIC), non-adjustable, 1ns advertised resolution. Each run prints these components anew for host comparison.

No push or device operation. The sandbox result is not a claim that the full host `tests/cli/run.sh` ran. Severe scheduling stalls can still violate the strict bound or unlock ordering; the fixture reports and fails them rather than widening the bound or rerunning to green.
